"""@spec TEMPORAL-ORCHESTRATION-028"""
import fcntl
import hashlib
import json
import os
import subprocess
import shutil
import sys
import time
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import uuid

from rolling_worker_handoff import Handoff, HandoffError, cohort_check


def fixture_pool(directory, role):
    profile = {'workflow': 2, 'activity': 2, 'local': 2, 'workflow-nonsticky-poll': 1,
               'workflow-sticky-poll': 1, 'activity-poll': 2}
    identities = {}
    for name, count in profile.items():
        path = directory / (role + '-' + name + '.capacity')
        descriptor = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
        with os.fdopen(descriptor, 'r+') as stream:
            fcntl.flock(stream, fcntl.LOCK_EX)
            text = stream.read()
            if text:
                value = json.loads(text)
            else:
                leases = []
                for index in range(count):
                    lease = directory / (role + '-' + name + '-' + str(index) + '.lock')
                    descriptor = os.open(lease, os.O_RDWR | os.O_CREAT, 0o600)
                    info = os.fstat(descriptor)
                    leases.append([info.st_dev, info.st_ino])
                    os.close(descriptor)
                value = {'id': str(uuid.uuid4()), 'capacity': count, 'leases': leases}
                stream.write(json.dumps(value))
                stream.flush()
            info = os.fstat(stream.fileno())
            identities[name] = {'id': value['id'], 'device': info.st_dev, 'inode': info.st_ino}
    return {'protocol': 2, 'directory': str(directory), 'identities': {role: identities}}


class SimulatedHandoff(Handoff):
    """Pass simulated process observations to the Ruby controller during fixture tests."""

    def __init__(self, *args, **callbacks):
        super().__init__(*args, compatible_workflows=callbacks.pop("compatible_workflows"))
        self.__dict__.update(callbacks)
        self.check_gate_quiescence = lambda worker: False

    def release(self):
        pass

    def snapshot(self, paths):
        return self.fixture(paths=paths)

    def run(self, timeout, rollback=False):
        return self.fixture(timeout=timeout, rollback=rollback)

    def fixture(self, **options):
        script = Path(__file__).resolve().parents[1] / "fixtures/rolling_worker_handoff_fixture.rb"
        options.update(directory=self.directory, old=self.old_paths, new=self.new_paths,
                       compatible=self.compatible_workflows)
        interrupted = None
        with subprocess.Popen(["ruby", str(script)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:
            print(json.dumps(options, default=str), file=process.stdin, flush=True)
            for line in process.stdout:
                message = json.loads(line)
                if "event" not in message:
                    if interrupted:
                        raise interrupted
                    if message.get("type") == "Errno::ENOENT":
                        raise FileNotFoundError()
                    if "error" in message:
                        raise HandoffError(message["error"])
                    return message["result"]
                try:
                    result = getattr(self, message["event"])(*message["arguments"])
                    response = {"result": result}
                except (HandoffError, InterruptedError) as error:
                    if isinstance(error, InterruptedError):
                        interrupted = error
                    response = {"error": str(error)}
                print(json.dumps(response), file=process.stdin, flush=True)
        raise HandoffError("fixture controller exited unexpectedly")


class RecordingHandoff(SimulatedHandoff):
    """Records replacement admission releases so their ordering can be asserted."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.releases = 0

    def release(self):
        self.releases += 1


class HandoffCases(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.old = {role: self.root / ('old-' + role) for role in ('poll', 'agent')}
        self.new = {role: self.root / ('new-' + role) for role in ('poll', 'agent')}
        self.identities = {}
        self.signals = []
        for index, (paths, workspace) in enumerate(((self.old, 'old'), (self.new, 'new'))):
            for role_index, (role, path) in enumerate(paths.items()):
                pid = 100 + index * 10 + role_index
                admission = {'protocol': 1, 'scope': 'paid-workflow-and-remote-activity',
                             'workspace': workspace, 'revision': 'a' * 40, 'deployment_revision': 'source-' + workspace,
                             'boot_id': str(uuid.UUID(int=pid)), 'pid': pid, 'process_start_ticks': pid,
                             'profiles': {role: {'workflow_slots': 2, 'activity_slots': 2, 'local_activity_slots': 2,
                                                 'workflow_task_polls': 2, 'activity_task_polls': 2}},
                             'service_identity': 'b' * 64,
                             'slot_pool': fixture_pool(self.root, role)}
                gate = Path(str(path) + '.admission.lock')
                gate.touch(mode=0o600)
                info = gate.stat()
                admission['admission_gate'] = {'readiness_file': str(path), 'device': info.st_dev, 'inode': info.st_ino}
                path.write_text(json.dumps({'pid': pid, 'revision': 'a' * 40, 'admission': admission}))
                path.chmod(0o600)
                self.identities[pid] = {'start_ticks': pid, 'workspace': workspace}
                if workspace == 'new':
                    request = Path(str(path) + '.admission.request')
                    request.write_text(json.dumps({'kind': 'standby', 'boot_id': str(uuid.UUID(int=pid))}))
                    request.chmod(0o600)
        self.handoff = self.make()

    def tearDown(self):
        self.tmp.cleanup()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    def test_cohort_check_ignores_a_process_that_exits_during_proc_metadata_reading(self):
        vanished = type('ProcessDirectory', (), {'name': '123'})()
        with patch('rolling_worker_handoff.Path') as process_root, \
                patch('worker_admission_cohort.process_record', side_effect=ProcessLookupError):
            process_root.return_value.iterdir.return_value = [vanished]
            cohort_check([])

    def make(self, factory=SimulatedHandoff):
        return factory(self.root / 'state', self.old, self.new, compatible_workflows=True,
                       inspect_process=lambda pid: self.identities.get(pid),
                       check_source=lambda snapshot, **_options: None, check_services=lambda old, new: None,
                       check_cohort=lambda snapshots: None, stop_process=self.stop)

    def stop(self, snapshot):
        self.signals.append(snapshot['pid'])
        del self.identities[snapshot['pid']]

    def active(self, paths):
        lock = open(str(paths['agent']) + '.admission.lock', 'a+')
        fcntl.flock(lock, fcntl.LOCK_SH)
        return lock

    def gate_held(self, readiness):
        """True once the controller holds a victim's admission gate."""
        descriptor = os.open(str(readiness) + '.admission.lock', os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            fcntl.flock(descriptor, fcntl.LOCK_SH | fcntl.LOCK_NB)
            fcntl.flock(descriptor, fcntl.LOCK_UN)
            return False
        except BlockingIOError:
            return True
        finally:
            os.close(descriptor)

    def mutate(self, path, function):
        value = json.loads(path.read_text())
        function(value['admission'])
        path.write_text(json.dumps(value))

    def test_old_activity_survives_timeout_and_repeat_retires_only_after_release(self):
        with self.active(self.old):
            self.assertEqual(self.handoff.run(0.02), 'draining')
            self.assertEqual(self.signals, [])
            self.assertTrue(Path(str(self.old['agent']) + '.admission.request').exists())
            # Releasing the standby request is what reopens replacement admission.
            self.assertFalse(Path(str(self.new['agent']) + '.admission.request').exists())
        self.assertEqual(self.make().run(2), 'complete')
        self.assertEqual(set(self.signals), {100, 101})
        self.assertEqual(self.make().run(2), 'complete')

    def test_rollback_waits_for_new_activity_before_reopening_old(self):
        with self.active(self.old):
            self.assertEqual(self.handoff.run(0.02), 'draining')
        with self.active(self.new):
            self.assertEqual(self.make().run(0.02, rollback=True), 'rollback_draining')
            self.assertTrue(Path(str(self.old['agent']) + '.admission.request').exists())
            self.assertEqual(self.signals, [])
        self.assertEqual(self.make().run(2, rollback=True), 'rolled_back')
        self.assertFalse(Path(str(self.old['agent']) + '.admission.request').exists())
        self.assertEqual(set(self.signals), {110, 111})

    def test_legacy_workers_fail_before_any_request(self):
        self.mutate(self.old['agent'], lambda value: value.pop('slot_pool'))
        with self.assertRaises(HandoffError):
            self.handoff.run(2)
        self.assertFalse(Path(str(self.old['agent']) + '.admission.request').exists())

    def test_different_budgets_fail_before_any_request(self):
        self.mutate(self.new['agent'], lambda value: value['profiles']['agent'].update(activity_slots=3))
        with self.assertRaises(HandoffError):
            self.handoff.run(2)
        self.assertEqual(self.signals, [])

    def test_foreign_request_is_never_removed(self):
        path = Path(str(self.old['agent']) + '.admission.request')
        path.write_text('{"generation":"foreign"}')
        path.chmod(0o600)
        with self.assertRaises(HandoffError):
            self.handoff.run(2)
        self.assertEqual(json.loads(path.read_text())['generation'], 'foreign')

    def test_replacement_changed_after_request_does_not_authorize_stop(self):
        with self.active(self.old):
            self.handoff.run(0.02)
        self.mutate(self.new['agent'], lambda value: value.update(boot_id='replaced'))
        with self.assertRaises(HandoffError):
            self.make().run(2)
        self.assertEqual(self.signals, [])

    def test_source_failure_does_not_fence_old(self):
        def reject(_snapshot, **_options):
            raise HandoffError('source changed')
        self.handoff.check_source = reject
        with self.assertRaises(HandoffError):
            self.handoff.run(2)
        self.assertEqual(self.signals, [])
        self.assertFalse(Path(str(self.old['poll']) + '.admission.request').exists())

    def test_copied_readiness_cannot_authorize_retirement(self):
        copied = self.root / 'copied'
        copied.mkdir()
        paths = {}
        for role, path in self.old.items():
            paths[role] = copied / role
            shutil.copyfile(path, paths[role])
            paths[role].chmod(0o600)
        self.handoff.old_paths = paths
        with self.active(self.old):
            with self.assertRaises(HandoffError):
                self.handoff.run(2)
        self.assertEqual(self.signals, [])

    def test_replaced_gate_cannot_hide_an_active_admission_owner(self):
        with self.active(self.old):
            path = Path(str(self.old['agent']) + '.admission.lock')
            path.rename(str(path) + '.held')
            path.touch(mode=0o600)
            with self.assertRaises(HandoffError):
                self.handoff.run(2)
        self.assertEqual(self.signals, [])

    def replace_old_poll_gate(self):
        gate = Path(str(self.old['poll']) + '.admission.lock')
        gate.rename(str(gate) + '.held')
        gate.touch(mode=0o600)

    def restore_old_poll_gate(self):
        gate = Path(str(self.old['poll']) + '.admission.lock')
        Path(str(gate) + '.held').rename(str(gate))

    def test_changed_gate_preserves_old_owner_and_restores_verified_replacement(self):
        with self.active(self.old):
            self.handoff.run(.02)
            self.replace_old_poll_gate()
            before = json.loads(self.handoff.journal.read_text())
            resumed = self.make(RecordingHandoff)
            self.assertEqual(resumed.run(2), 'draining')
            after = json.loads(resumed.journal.read_text())
            self.assertEqual(after['retirement_blocker'], {'reason': 'admission_gate_changed', 'roles': ['poll']})
            self.assertEqual(after['old'], before['old'])
            self.assertEqual(after['new'], before['new'])
            self.assertEqual(after['generation'], before['generation'])
            # Replacement admission is released only after serving recovery validates.
            self.assertEqual(resumed.releases, 1)
            for path in self.new.values():
                self.assertFalse(Path(str(path) + '.admission.request').exists())
            for path in self.old.values():
                fence = json.loads(Path(str(path) + '.admission.request').read_text())
                self.assertEqual(fence, {'generation': after['generation'], 'kind': 'rolling'})
            self.assertEqual(self.signals, [])
            self.assertEqual(self.make().run(2), 'draining')
            self.assertTrue((self.root / 'rolling-handoff.json').exists())

    def test_restored_gate_clears_the_recorded_retirement_blocker(self):
        with self.active(self.old):
            self.handoff.run(.02)
            self.replace_old_poll_gate()
            self.assertEqual(self.make().run(2), 'draining')
            self.assertEqual(json.loads(self.handoff.journal.read_text())['retirement_blocker']['roles'], ['poll'])
            self.restore_old_poll_gate()
            self.assertEqual(self.make().run(.02), 'draining')
            self.assertNotIn('retirement_blocker', json.loads(self.handoff.journal.read_text()))
            self.assertEqual(self.signals, [])

    def test_changed_gate_with_changed_boot_fences_replacement(self):
        with self.active(self.old):
            self.handoff.run(.02)
            self.replace_old_poll_gate()
            self.mutate(self.old['poll'], lambda value: value.update(boot_id=str(uuid.uuid4())))
            with self.assertRaises(HandoffError):
                self.make().run(2)
            self.assertTrue(Path(str(self.new['agent']) + '.admission.request').exists())
            self.assertEqual(self.signals, [])

    def test_changed_gate_with_replaced_shared_lease_fences_replacement(self):
        with self.active(self.old):
            self.handoff.run(.02)
            self.replace_old_poll_gate()
            lease = self.root / 'poll-activity-0.lock'
            lease.rename(str(lease) + '.held')
            lease.touch(mode=0o600)
            with self.assertRaises(HandoffError):
                self.make().run(2)
            self.assertTrue(Path(str(self.new['agent']) + '.admission.request').exists())
            self.assertEqual(self.signals, [])

    def test_changed_gate_with_dead_original_fences_replacement(self):
        with self.active(self.old):
            self.handoff.run(.02)
            self.replace_old_poll_gate()
            del self.identities[100]
            with self.assertRaises(HandoffError):
                self.make().run(2)
            self.assertTrue(Path(str(self.new['agent']) + '.admission.request').exists())
            self.assertEqual(self.signals, [])

    def test_changed_gate_with_changed_original_source_fences_replacement(self):
        with self.active(self.old):
            self.handoff.run(.02)
            self.replace_old_poll_gate()
            recovery = self.make()
            def check_source(snapshot, **_options):
                if snapshot['workspace'] == 'old':
                    raise HandoffError('original source changed')
            recovery.check_source = check_source
            with self.assertRaisesRegex(HandoffError, 'original source changed'):
                recovery.run(2)
            self.assertTrue(Path(str(self.new['agent']) + '.admission.request').exists())
            self.assertEqual(self.signals, [])

    def test_changed_gate_cannot_resume_serving_after_retirement_began(self):
        with self.active(self.old):
            self.handoff.run(.02)
            self.replace_old_poll_gate()
            state = json.loads(self.handoff.journal.read_text())
            state['phase'] = 'retiring'
            self.handoff.journal.write_text(json.dumps(state))
            with self.assertRaises(HandoffError):
                self.make().run(2)
            self.assertTrue(Path(str(self.new['agent']) + '.admission.request').exists())
            self.assertEqual(self.signals, [])

    def test_unsafe_changed_gate_never_resumes_serving(self):
        with self.active(self.old):
            self.handoff.run(.02)
            self.replace_old_poll_gate()
            Path(str(self.old['poll']) + '.admission.lock').chmod(0o644)
            with self.assertRaisesRegex(HandoffError, 'unsafe'):
                self.make().run(2)
            self.assertTrue(Path(str(self.new['agent']) + '.admission.request').exists())
            self.assertEqual(self.signals, [])

    def test_replaced_gate_retires_only_after_kernel_lock_quiescence(self):
        with self.active(self.old):
            self.handoff.run(.02)
        self.replace_old_poll_gate()
        before = json.loads(self.handoff.journal.read_text())
        recovery = self.make()
        recovery.check_gate_quiescence = lambda snapshot: False
        self.assertEqual(recovery.run(.1), 'draining')
        self.assertEqual(self.signals, [])
        recovery.check_gate_quiescence = lambda snapshot, **_options: True
        self.assertEqual(recovery.run(2), 'complete')
        after = json.loads(self.handoff.journal.read_text())
        self.assertEqual(after['old'], before['old'])
        self.assertEqual(after['gate_recovery']['method'], 'linux_fdinfo_flocks')
        self.assertEqual(set(self.signals), {100, 101})
        self.assertFalse((self.root / 'rolling-handoff.json').exists())

    def test_unavailable_kernel_visibility_preserves_serving_without_retirement(self):
        with self.active(self.old):
            self.handoff.run(.02)
        self.replace_old_poll_gate()
        recovery = self.make()
        def unavailable(snapshot, **_options):
            raise HandoffError('kernel lock visibility is unavailable')
        recovery.check_gate_quiescence = unavailable
        self.assertEqual(recovery.run(2), 'draining')
        self.assertEqual(self.signals, [])
        for path in self.new.values():
            self.assertFalse(Path(str(path) + '.admission.request').exists())
        self.assertEqual(json.loads(recovery.journal.read_text())['retirement_blocker']['quiescence'], 'unavailable')

    def test_kernel_proved_retirement_resumes_without_repeating_stop(self):
        with self.active(self.old):
            self.handoff.run(.02)
        self.replace_old_poll_gate()
        recovery = self.make()
        recovery.check_gate_quiescence = lambda snapshot, **_options: True
        def interrupted(snapshot):
            self.stop(snapshot)
            raise HandoffError('controller interrupted')
        recovery.stop_process = interrupted
        with self.assertRaisesRegex(HandoffError, 'controller interrupted'):
            recovery.run(2)
        self.assertEqual(self.signals, [101])
        recovery = self.make()
        recovery.check_gate_quiescence = lambda snapshot, **_options: True
        self.assertEqual(recovery.run(2), 'complete')
        self.assertEqual(self.signals, [101, 100])

    def test_recovery_rejects_gate_replacement_during_kernel_observation(self):
        with self.active(self.old):
            self.handoff.run(.02)
        self.replace_old_poll_gate()
        recovery = self.make()
        def replaced(snapshot, **_options):
            path = Path(str(self.old['poll']) + '.admission.lock')
            path.rename(str(path) + '.again')
            path.touch(mode=0o600)
            return True
        recovery.check_gate_quiescence = replaced
        with self.assertRaises(HandoffError):
            recovery.run(2)
        self.assertEqual(self.signals, [])

    def test_recovery_rechecks_boot_after_kernel_observation(self):
        with self.active(self.old):
            self.handoff.run(.02)
        self.replace_old_poll_gate()
        recovery = self.make()
        def replaced(snapshot, **_options):
            self.mutate(self.old['poll'], lambda value: value.update(boot_id=str(uuid.uuid4())))
            return True
        recovery.check_gate_quiescence = replaced
        with self.assertRaisesRegex(HandoffError, 'boot metadata'):
            recovery.run(2)
        self.assertEqual(self.signals, [])

    def test_retirement_revalidates_gate_identity_after_drain(self):
        with self.active(self.old):
            self.handoff.run(.02)
        readiness = self.old['agent']
        gate = Path(str(readiness) + '.admission.lock')
        resumed = self.make()
        def replace_after_drain(_snapshot, **_options):
            if self.gate_held(readiness):
                gate.rename(str(gate) + '.replaced')
                gate.touch(mode=0o600)
        resumed.check_source = replace_after_drain
        with self.assertRaisesRegex(HandoffError, 'identity changed'):
            resumed.run(2)
        self.assertEqual(self.signals, [])
        self.assertNotIn('stop_requested', json.loads(resumed.journal.read_text()))

    def test_resume_revalidates_complete_process_cohort(self):
        with self.active(self.old):
            self.handoff.run(.02)
        resumed = self.make()
        def reject(_snapshots):
            raise HandoffError('uncovered worker appeared')
        resumed.check_cohort = reject
        with self.assertRaises(HandoffError):
            resumed.run(2)
        self.assertEqual(self.signals, [])

    def test_recovery_never_sends_a_second_term_to_a_shutting_down_worker(self):
        def begin_shutdown(snapshot):
            self.signals.append(snapshot['pid'])
            raise InterruptedError('controller died after sending TERM')
        self.handoff.stop_process = begin_shutdown
        with self.assertRaises(InterruptedError):
            self.handoff.run(2)
        self.assertEqual(len(self.signals), 1)
        first = self.signals[0]
        resumed = self.make()
        calls = []
        def observe(pid):
            if pid == first:
                calls.append(True)
                if len(calls) >= 2:
                    self.identities.pop(pid, None)
            return self.identities.get(pid)
        resumed.inspect_process = observe
        self.assertEqual(resumed.run(2), 'complete')
        self.assertEqual(self.signals.count(first), 1)

    def test_malformed_nested_readiness_fails_cleanly(self):
        self.new['poll'].write_text('{"admission":false}')
        with self.assertRaises(HandoffError):
            self.handoff.run(2)
        self.assertEqual(self.signals, [])

    def test_next_handoff_waits_for_durable_previous_generation_to_finish(self):
        third = {role: self.root / ('third-' + role) for role in ('poll', 'agent')}
        for role, path in third.items():
            value = json.loads(self.new[role].read_text())
            admission = value['admission']
            pid = admission['pid'] + 100
            admission.update(pid=pid, process_start_ticks=pid, boot_id=str(uuid.uuid4()), workspace='third')
            value['pid'] = pid
            gate = Path(str(path) + '.admission.lock')
            gate.touch(mode=0o600)
            info = gate.stat()
            admission['admission_gate'] = {'readiness_file': str(path), 'device': info.st_dev, 'inode': info.st_ino}
            path.write_text(json.dumps(value))
            path.chmod(0o600)
            request = Path(str(path) + '.admission.request')
            request.write_text(json.dumps({'kind':'standby','boot_id':admission['boot_id']}))
            request.chmod(0o600)
            self.identities[pid] = {'workspace':'third','start_ticks':pid}
        second = self.make()
        second.old_paths,second.new_paths = self.new,third
        second.directory = self.root / 'second-state'
        second.journal = second.directory / 'handoff.json'
        with self.active(self.old):
            self.handoff.run(.02)
            with self.assertRaises(HandoffError):
                second.run(2)
            self.assertEqual(self.signals, [])
        self.assertEqual(self.make().run(2), 'complete')
        self.assertEqual(second.run(2), 'complete')

    def test_unknown_journal_phase_cannot_authorize_retirement(self):
        with self.active(self.old):
            self.handoff.run(.02)
        value = json.loads(self.handoff.journal.read_text())
        value['phase'] = 'unknown'
        self.handoff.journal.write_text(json.dumps(value))
        with self.assertRaises(HandoffError):
            self.make().run(2)
        self.assertEqual(self.signals, [])

    def test_workflow_compatibility_requires_explicit_confirmation(self):
        self.handoff.compatible_workflows = False
        with self.assertRaises(HandoffError):
            self.handoff.run(2)
        self.assertFalse(self.handoff.journal.exists())

    def test_same_readiness_paths_are_rejected(self):
        self.handoff.new_paths = self.old
        with self.assertRaises(HandoffError):
            self.handoff.run(2)

    def test_partial_retirement_is_resumable(self):
        original = self.handoff.stop_process
        def interrupt(snapshot):
            original(snapshot)
            raise InterruptedError('controller interrupted')
        self.handoff.stop_process = interrupt
        with self.assertRaises(InterruptedError):
            self.handoff.run(2)
        self.assertEqual(self.make().run(2), 'complete')
        self.assertEqual(len(self.signals), 2)

    def test_replacement_must_start_fenced(self):
        Path(str(self.new['agent']) + '.admission.request').unlink()
        with self.assertRaises(FileNotFoundError):
            self.handoff.run(2)
        self.assertFalse(Path(str(self.old['agent']) + '.admission.request').exists())

    def test_changed_source_after_standby_release_prevents_retirement(self):
        calls = []
        def source(_snapshot, **_options):
            calls.append(True)
            if len(calls) >= 5:
                raise HandoffError('changed source')
        self.handoff.check_source = source
        with self.assertRaises(HandoffError):
            self.handoff.run(2)
        self.assertEqual(self.signals, [])

    def test_worker_disappearance_before_quiescence_is_not_a_success(self):
        with self.active(self.old):
            self.handoff.run(0.02)
        del self.identities[100]
        with self.assertRaises(HandoffError):
            self.make().run(2)
        self.assertEqual(self.signals, [])

    def test_metadata_must_not_be_world_readable(self):
        self.new['agent'].chmod(0o644)
        with self.assertRaises(HandoffError):
            self.handoff.run(2)
        self.assertEqual(self.signals, [])

    def test_foreign_old_fence_cannot_close_another_replacement(self):
        with self.active(self.old):
            self.handoff.run(.02)
        old = Path(str(self.old['agent']) + '.admission.request')
        old.write_text('{"generation":"another-owner"}')
        old.chmod(0o600)
        with self.assertRaises(HandoffError):
            self.make().run(2)
        self.assertFalse(Path(str(self.new['agent']) + '.admission.request').exists())


class SourceBinding(unittest.TestCase):
    def test_clean_tree_cannot_attest_code_loaded_from_a_dirty_boot(self):
        from rolling_worker_handoff import source_check
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            def git(*args):
                return subprocess.check_output(['git', '-C', str(root), *args], stderr=subprocess.DEVNULL).decode().strip()
            git('init', '-q')
            (root / 'file').write_text('source')
            git('add', 'file')
            git('-c', 'user.email=fixture@example.invalid', '-c', 'user.name=Fixture', 'commit', '-qm', 'fixture')
            snapshot = {'workspace': str(root), 'revision': git('rev-parse', 'HEAD'), 'deployment_revision': 'dirty-boot'}
            with self.assertRaises(HandoffError):
                source_check(snapshot)
            snapshot['deployment_revision'] = 'development:' + snapshot['revision'] + ':' + hashlib.sha256(b'').hexdigest()
            source_check(snapshot)
            (root / 'file').write_text('changed')
            with self.assertRaises(HandoffError):
                source_check(snapshot)


class RealProcessHandoff(unittest.TestCase):
    def test_real_admission_lock_preserves_owner_and_pidfd_retires_exact_processes(self):
        self.real_handoff(False)

    def test_real_changed_gate_keeps_old_process_and_lease_while_replacement_serves(self):
        self.real_handoff(True)

    def test_real_deleted_gate_retirement_waits_for_kernel_shared_lock_release(self):
        self.real_handoff(True, recover_gate=True)

    def real_handoff(self, replace_gate, recover_gate=False):
        from worker_admission import read_json
        program = r"""
import fcntl,json,os,sys,time,uuid
from pathlib import Path
from worker_admission import process_start_ticks,write_json
import hashlib,subprocess
from rolling_worker_handoff_cases import fixture_pool
revision=subprocess.check_output(['git','rev-parse','HEAD']).decode().strip()
role=os.environ['TEMPORAL_WORKER_MODE']
root=Path.cwd()
marker=Path(os.environ['MARKER'])
lock=open(str(marker)+'.admission.lock','a+')
os.chmod(str(marker)+'.admission.lock',0o600)
if os.environ['GENERATION']=='old' and (role=='agent' or os.environ.get('RECOVER_GATE')=='1'):
 fcntl.flock(lock,fcntl.LOCK_SH)
profile={'workflow_slots':2,'activity_slots':2,'local_activity_slots':2,'workflow_task_polls':2,'activity_task_polls':2}
a={'protocol':1,'scope':'paid-workflow-and-remote-activity','workspace':str(root),'revision':revision,
   'deployment_revision':'development:'+revision+':'+hashlib.sha256(b'').hexdigest(),'service_identity':'b'*64,'pid':os.getpid(),
   'boot_id':str(uuid.uuid4()),'process_start_ticks':process_start_ticks(os.getpid()),
   'profiles':{role:profile},'slot_pool':fixture_pool(Path(os.environ['POOL']),role),
   'admission_gate':{'readiness_file':str(marker),'device':os.fstat(lock.fileno()).st_dev,'inode':os.fstat(lock.fileno()).st_ino}}
lease=open(Path(os.environ['POOL'])/(role+'-activity-0.lock'),'r+')
if os.environ['GENERATION']=='old' and role=='agent':
 fcntl.flock(lease,fcntl.LOCK_EX)
if os.environ['GENERATION']=='new':
 write_json(Path(str(marker)+'.admission.request'),{'kind':'standby','boot_id':a['boot_id']})
write_json(marker,{'pid':os.getpid(),'revision':revision,'admission':a})
while True:
 if (root/'release').exists() or (role=='agent' and (root/'release-agent').exists()):
  fcntl.flock(lock,fcntl.LOCK_UN)
 time.sleep(.01)
"""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            processes = []
            paths = {}
            try:
                for generation in ('old', 'new'):
                    workspace = root / generation
                    (workspace / 'bin').mkdir(parents=True)
                    script = workspace / 'bin/temporal_worker'
                    script.write_text(program)
                    (workspace / '.gitignore').write_text('paid-worker-ready-*\nrelease*\n')
                    subprocess.run(['git', 'init', '-q'], cwd=workspace, check=True)
                    subprocess.run(['git', 'add', '.gitignore', 'bin/temporal_worker'], cwd=workspace, check=True)
                    subprocess.run(['git', '-c', 'user.email=fixture@example.invalid', '-c', 'user.name=Fixture',
                                    'commit', '-qm', 'fixture'], cwd=workspace, check=True)
                    paths[generation] = {}
                    for role in ('poll', 'agent'):
                        marker = workspace / ('paid-worker-ready-temporal_worker-' + role)
                        paths[generation][role] = marker
                        env = dict(os.environ, PYTHONPATH=os.environ['PYTHONPATH'] + os.pathsep + str(Path(__file__).parent), MARKER=str(marker), POOL=str(root), GENERATION=generation,
                                   TEMPORAL_WORKER_MODE=role, RECOVER_GATE='1' if recover_gate else '0')
                        processes.append(subprocess.Popen([sys.executable, 'bin/temporal_worker'], cwd=workspace, env=env))
                deadline = time.monotonic() + 5
                while not all(path.exists() for cohort in paths.values() for path in cohort.values()):
                    if time.monotonic() > deadline:
                        self.fail('fixture workers failed readiness')
                    time.sleep(.01)
                handoff = Handoff(root / 'state', paths['old'], paths['new'], compatible_workflows=True)
                self.assertEqual(handoff.run(2), 'draining')
                self.assertTrue(all(process.poll() is None for process in processes))
                if replace_gate:
                    gate = Path(str(paths['old']['poll']) + '.admission.lock')
                    gate.rename(str(gate) + '.held')
                    gate.touch(mode=0o600)
                    before = read_json(root / 'state/handoff.json')
                    self.assertEqual(handoff.run(3), 'draining')
                    self.assertTrue(all(process.poll() is None for process in processes))
                    for path in paths['new'].values():
                        self.assertFalse(Path(str(path) + '.admission.request').exists())
                    with (root / 'agent-activity-0.lock').open('r+') as lease:
                        with self.assertRaises(BlockingIOError):
                            fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    after = read_json(root / 'state/handoff.json')
                    self.assertEqual(after['old'], before['old'])
                    self.assertEqual(after['phase'], 'draining')
                    if recover_gate:
                        Path(str(gate) + '.held').unlink()
                        (root / 'old/release-agent').touch()
                        self.assertEqual(handoff.run(2), 'draining')
                        self.assertTrue(all(process.poll() is None for process in processes))
                        (root / 'old/release').touch()
                        self.assertEqual(handoff.run(3), 'complete')
                        self.assertTrue(all(process.poll() is not None for process in processes[:2]))
                        self.assertTrue(all(process.poll() is None for process in processes[2:]))
                    return
                (root / 'old/release').touch()
                self.assertEqual(handoff.run(3), 'complete')
                self.assertTrue(all(process.poll() is not None for process in processes[:2]))
                self.assertTrue(all(process.poll() is None for process in processes[2:]))
                self.assertEqual(read_json(root / 'state/handoff.json')['phase'], 'complete')
            finally:
                for process in processes:
                    if process.poll() is None:
                        process.terminate()
                for process in processes:
                    process.wait(timeout=5)


if __name__ == '__main__':
    unittest.main()
