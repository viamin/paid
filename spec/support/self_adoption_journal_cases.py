"""Isolated fixtures for an independent Paid self-adoption executor and journal.

The exercise runs against disposable fixtures only: no operating database, no
Temporal server, no rollout. It records what the existing executor, drain and
journal machinery proves for a Paid self-adoption, and where that machinery
stops short of recovering the control plane it is replacing.

Unresolved prerequisites recorded by this qualification:
- TEMPORAL-ORCHESTRATION-021 owns drain validity: a supported Temporal SDK and
  server matrix must prove the public slot-supplier contracts close poll and
  eager admission. These fixtures exercise the published admission markers
  only.
- TEMPORAL-ORCHESTRATION-021 owns legacy-worker rollout: each legacy worker
  needs its one-time admission upgrade before it can drain. Until then, the
  drain defers without cancelling its owner.
- DEVELOPMENT-ENVIRONMENT-UPDATE-016 owns recovery preflight: recovery needs
  the operating database to replay its database-backed preflight. The journal
  retains the transition; it does not replace that control-plane dependency.

EARS mapping for #6288. The UPGRADE-024 and UPGRADE-028 claims are not
merged into docs/intent/ yet, so they are named by clause here instead of
cited as spec IDs:
- UPGRADE-024 drain boundary: the executor drain refuses a changed running
  identity, defers on a legacy worker without its one-time admission upgrade,
  and defers on a bounded wait without cancelling owners.
- UPGRADE-024 legacy trigger: the accepted executor pins the legacy trigger
  to the executor revision before any worker signal.
- UPGRADE-028 recovery executor and journal: the transition journal and its
  receipts survive the loss of the operating database, the Temporal server and
  the workers; recovery replays the database-backed preflight and defers
  while the operating database is unavailable.

@spec DEVELOPMENT-ENVIRONMENT-UPDATE-016 TEMPORAL-ORCHESTRATION-021
"""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

from dev_executor_handoff import ExecutorHandoff, process_gone
from dev_worker_generations import Generations, readiness_paths
from rolling_worker_handoff import Handoff, HandoffError
from worker_admission import AdmissionError, process_start_ticks, read_json, write_json

REPOSITORY = Path(__file__).resolve().parents[2]

WORKER_PROGRAM = r"""
import os
import time
import uuid
from pathlib import Path

from rolling_worker_handoff_cases import fixture_pool
from worker_admission import process_start_ticks, write_json

role = os.environ['TEMPORAL_WORKER_MODE']
marker = Path(os.environ['MARKER'])
profile = {'workflow_slots': 2, 'activity_slots': 2, 'local_activity_slots': 2,
           'workflow_task_polls': 2, 'activity_task_polls': 2}
gate = open(str(marker) + '.admission.lock', 'a+')
os.chmod(str(marker) + '.admission.lock', 0o600)
admission = {'protocol': 1, 'scope': 'paid-workflow-and-remote-activity',
             'workspace': str(Path.cwd()), 'revision': os.environ['REVISION'],
             'deployment_revision': os.environ['DEPLOYMENT_REVISION'],
             'service_identity': os.environ['SERVICE_IDENTITY'], 'pid': os.getpid(),
             'boot_id': str(uuid.uuid4()), 'process_start_ticks': process_start_ticks(os.getpid()),
             'profiles': {role: profile}, 'slot_pool': fixture_pool(Path(os.environ['POOL']), role),
             'admission_gate': {'readiness_file': str(marker),
                                'device': os.fstat(gate.fileno()).st_dev,
                                'inode': os.fstat(gate.fileno()).st_ino}}
write_json(marker, {'pid': os.getpid(), 'revision': os.environ['REVISION'], 'admission': admission})
while True:
    time.sleep(0.05)
"""


class SelfAdoptionCases(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.editing = self.root / 'editing'
        self.target = self.root / 'accepted'
        self.source = self.root / 'snapshot'
        self.editing.mkdir()
        self.target.mkdir()
        self.pool = self.root / 'pool'
        self.pool.mkdir(mode=0o700)
        self.manager = Generations(self.editing)
        self.manager.environment['RAILS_ENV'] = 'development'
        self.manager.environment['PAID_DEVELOPMENT_DATABASE'] = 'paid_development'
        self.manager.environment['PAID_DEVELOPMENT_CABLE_DATABASE'] = 'paid_development_cable'
        self.manager.directory.mkdir(parents=True, mode=0o700)
        self.executor = ExecutorHandoff(self.manager)
        self.revision = 'b' * 40
        self.source_revision = 'a' * 40
        self.service_identity = 'c' * 64
        self.deployment_revision = 'development:' + self.source_revision + ':' + hashlib.sha256(b'').hexdigest()
        self.readiness = self.target / 'tmp/executor'
        self.old_readiness = self.root / 'old-ready'
        self.workers = {}
        self.permits = []
        self.start_workers()

    def tearDown(self):
        for permit in self.permits:
            os.close(permit)

    # -- worker cohort fixtures ------------------------------------------

    def start_workers(self):
        """Boot the recorded cohort the way a running generation publishes it."""
        self.source.mkdir()
        (self.source / 'bin').mkdir()
        (self.source / 'bin/temporal_worker').write_text(WORKER_PROGRAM)
        self.old_readiness.mkdir(mode=0o700)
        (self.root / 'original-ready').mkdir(mode=0o700)
        environment = {**os.environ, 'PYTHONDONTWRITEBYTECODE': '1',
                       'PYTHONPATH': os.pathsep.join([str(REPOSITORY / 'bin/lib'),
                                                     str(REPOSITORY / 'spec/support')])}
        for role in ('poll', 'agent'):
            environment.update(MARKER=str(self.marker(role)), POOL=str(self.pool),
                               TEMPORAL_WORKER_MODE=role, REVISION=self.source_revision,
                               SERVICE_IDENTITY=self.service_identity,
                               DEPLOYMENT_REVISION=self.deployment_revision)
            self.workers[role] = subprocess.Popen([sys.executable, 'bin/temporal_worker'],
                                                  cwd=self.source, env=environment)
        self.addCleanup(self.stop_workers)
        deadline = time.monotonic() + 10
        while not all(self.marker(role).exists() for role in self.workers):
            if time.monotonic() > deadline:
                self.fail('fixture workers did not publish their readiness markers')
            time.sleep(0.01)

    def stop_workers(self):
        for process in self.workers.values():
            process.terminate()
        for process in self.workers.values():
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)

    def marker(self, role):
        return self.old_readiness / ('paid-worker-ready-temporal_worker-' + role)

    def request_paths(self):
        return [Path(str(self.marker(role)) + '.admission.request') for role in self.workers]

    def running_identities(self):
        identities = {}
        for role, process in self.workers.items():
            try:
                identities[role] = process_start_ticks(process.pid)
            except (FileNotFoundError, ProcessLookupError):
                continue
        return identities

    def reserve(self, role):
        descriptor = os.open(str(self.marker(role)) + '.admission.lock', os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(descriptor, fcntl.LOCK_SH | fcntl.LOCK_NB)
        self.permits.append(descriptor)
        return descriptor

    # -- executor transition fixtures -------------------------------------

    def cohort(self):
        """Snapshot the running workers exactly as the coordinator records them."""
        coordinator = Handoff(self.root / 'coordinator', {}, readiness_paths(self.old_readiness),
                              compatible_workflows=True)
        return coordinator.snapshot(readiness_paths(self.old_readiness))

    def generation_record(self):
        return {'phase': 'active', 'local_snapshot': True, 'generation': 'owned',
                'target': self.source_revision, 'source': str(self.source),
                'new_readiness': str(self.old_readiness),
                'old_readiness': str(self.root / 'original-ready'),
                'handoff': str(self.root / 'handoff'), 'stop_requested': []}

    def recorded_transition(self, phase='stopped'):
        """Record an accepted-executor transition with the coordinator's own cohort."""
        cohort = self.cohort()
        state = {'protocol': 1, 'kind': 'accepted-executor', 'phase': phase, 'generation': 'owned',
                 'target': str(self.target), 'revision': self.revision, 'readiness': str(self.readiness),
                 'verification': str(self.root / 'proof.json'), 'primary_signature': 'unchanged',
                 'configuration': {},
                 'environment': {'PAID_DEVELOPMENT_DATABASE': 'paid_development',
                                 'PAID_DEVELOPMENT_CABLE_DATABASE': 'paid_development_cable',
                                 'PAID_EXECUTOR_REVISION': self.revision, 'TMPDIR': str(self.readiness),
                                 'PAID_WORKER_SLOT_POOL_DIRECTORY': str(self.pool),
                                 'PAID_DEV_UPDATE_WORKSPACE': str(self.target),
                                 'PAID_DEV_UPDATE_OVERMIND_SOCKET': str(self.target / '.overmind.sock'),
                                 'OVERMIND_SOCKET': str(self.target / '.overmind.sock'),
                                 'SKIP_DEV_CLEANUP': '1'},
                 'managed_generation': {'generation': 'owned', 'target': self.source_revision,
                                        'source': str(self.source), 'new_readiness': str(self.old_readiness)},
                 'old': cohort,
                 'primary_processes': {'web': {'pid': 4000003, 'start_ticks': 4000103}}}
        write_json(self.executor.path, state)
        self.manager.save(self.generation_record())
        return state

    def preflight_result(self):
        return {'service_identity': self.service_identity,
                'deployment_revision': 'development:' + self.revision + ':' + hashlib.sha256(b'').hexdigest(),
                'active_runs': 0, 'executing_jobs': 0, 'unknown_jobs': []}

    # -- cases -------------------------------------------------------------

    def test_the_transition_journal_and_its_receipts_survive_the_loss_of_the_database_temporal_and_workers(self):
        state = self.recorded_transition('stopped')
        self.stop_workers()
        # No operating database, Temporal server or worker process is required to read the receipt.
        with patch('dev_executor_handoff.process_start_ticks', side_effect=FileNotFoundError):
            self.assertTrue(process_gone({'pid': 4000001, 'start_ticks': 4000101}))
        receipt = read_json(self.executor.path)
        self.assertEqual(receipt['phase'], 'stopped')
        self.assertEqual(receipt['target'], str(self.target))
        self.assertEqual(receipt['revision'], self.revision)
        self.assertEqual(self.executor.read()['generation'], state['generation'])
        # The receipt is a private workspace file, not a control-plane database row.
        self.assertEqual(self.executor.path, self.manager.directory / 'executor-transition.json')
        self.assertEqual(self.executor.path.stat().st_mode & 0o777, 0o600)

    def test_the_recorded_cohort_is_the_coordinator_snapshot_of_the_running_workers(self):
        state = self.recorded_transition('prepared')
        coordinator = Handoff(self.root / 'coordinator', {}, readiness_paths(self.old_readiness),
                              compatible_workflows=True).snapshot(readiness_paths(self.old_readiness))
        self.assertEqual(state['old'], coordinator)
        for role, process in self.workers.items():
            record = state['old'][role]
            self.assertEqual(record['pid'], process.pid)
            self.assertEqual(record['process_start_ticks'], process_start_ticks(process.pid))
            self.assertEqual(record['workspace'], str(self.source))
            self.assertEqual(record['slot_pool']['protocol'], 2)
            self.assertEqual(record['slot_pool']['directory'], str(self.pool))
            self.assertEqual(record['admission_gate']['readiness_file'], str(self.marker(role)))
            self.assertEqual(record['service_identity'], self.service_identity)
            self.assertEqual(record['deployment_revision'], self.deployment_revision)

    def test_the_executor_drain_keeps_maintenance_ownership_when_its_pre_stop_revalidation_fails(self):
        state = self.recorded_transition('prepared')
        revalidations = []

        def validate_bound(*args, **kwargs):
            revalidations.append(True)
            if len(revalidations) > 1:
                raise HandoffError('editing source changed during the executor transition')

        with patch.object(self.executor, 'validate_bound', side_effect=validate_bound):
            with self.assertRaisesRegex(HandoffError, 'editing source changed'):
                self.executor.drain()
        # The drain reached its pre-stop boundary before the revalidation failed.
        self.assertEqual(len(revalidations), 2)
        current = read_json(self.manager.state_path)
        self.assertEqual(current['phase'], 'maintenance')
        self.assertEqual(current['maintenance_snapshots'], state['old'])
        self.assertEqual(current['stop_requested'], [])
        receipt = read_json(self.source / 'tmp/worker-admission.json')
        self.assertEqual(receipt['phase'], 'aborted')
        self.assertEqual(receipt['update_phase'], 'draining')
        self.assertFalse(any(path.exists() for path in self.request_paths()))
        self.assertEqual(self.running_identities(),
                         {role: value['process_start_ticks'] for role, value in state['old'].items()})

    def test_the_executor_drain_refuses_a_changed_running_identity(self):
        state = self.recorded_transition('prepared')
        marker = self.marker('agent')
        original = read_json(marker)
        mutations = (
            (lambda value: value['admission'].update(process_start_ticks=value['admission']['process_start_ticks'] + 1),
             'worker process identity changed'),
            (lambda value: value['admission'].update(boot_id='11111111-2222-3333-4444-555555555555'),
             'original worker instances changed before stop'),
        )
        for mutation, message in mutations:
            with self.subTest(message=message):
                write_json(marker, original)
                value = read_json(marker)
                mutation(value)
                write_json(marker, value)
                with patch.object(self.executor, 'validate_bound'):
                    with self.assertRaisesRegex(HandoffError, message):
                        self.executor.drain()
                current = read_json(self.manager.state_path)
                self.assertEqual(current['phase'], 'active')
                self.assertEqual(current['stop_requested'], [])
                self.assertFalse(any(path.exists() for path in self.request_paths()))
                # The journal keeps the identity that was observed while the worker ran.
                self.assertEqual(read_json(self.executor.path)['old'], state['old'])
                self.assertEqual(self.running_identities(),
                                 {role: value['process_start_ticks'] for role, value in state['old'].items()})

    def test_the_executor_drain_defers_on_a_legacy_worker_without_its_admission_upgrade(self):
        state = self.recorded_transition('prepared')
        marker = self.marker('agent')
        value = read_json(marker)
        value['admission']['slot_pool']['protocol'] = 1
        write_json(marker, value)
        with patch.object(self.executor, 'validate_bound'):
            with self.assertRaisesRegex(HandoffError, 'legacy worker requires a one-time drained upgrade'):
                self.executor.drain()
        current = read_json(self.manager.state_path)
        self.assertEqual(current['phase'], 'active')
        self.assertEqual(current['stop_requested'], [])
        self.assertFalse(any(path.exists() for path in self.request_paths()))
        self.assertEqual(read_json(self.executor.path)['old'], state['old'])
        self.assertEqual(self.running_identities(),
                         {role: value['process_start_ticks'] for role, value in state['old'].items()})

    def test_the_executor_drain_defers_while_a_worker_owns_its_admission_gate(self):
        state = self.recorded_transition('prepared')
        # The fixture bounds the observation budget; the executor reuses it unchanged.
        self.manager.timeout = 1
        permit = self.reserve('agent')
        try:
            with patch.object(self.executor, 'validate_bound'):
                with self.assertRaisesRegex(AdmissionError, 'exceeded the existing drain budget'):
                    self.executor.drain()
        finally:
            os.close(permit)
            self.permits.remove(permit)
        current = read_json(self.manager.state_path)
        self.assertEqual(current['phase'], 'maintenance')
        self.assertEqual(current['maintenance_snapshots'], state['old'])
        self.assertEqual(current['stop_requested'], [])
        receipt = read_json(self.source / 'tmp/worker-admission.json')
        self.assertEqual(receipt['phase'], 'aborted')
        self.assertEqual(receipt['update_phase'], 'draining')
        self.assertFalse(any(path.exists() for path in self.request_paths()))
        self.assertEqual(self.running_identities(),
                         {role: value['process_start_ticks'] for role, value in state['old'].items()})

    def test_recovery_of_a_recorded_transition_replays_the_database_backed_preflight(self):
        self.recorded_transition('prepared')
        commands = []

        def command(argv, **kwargs):
            commands.append(list(argv))
            if argv[:2] == ['bin/rails', 'runner']:
                return 'executor_preflight:' + json.dumps(self.preflight_result())
            return ''

        with patch.object(self.executor, 'validate_target'), \
                patch.object(self.executor, 'primary_signature', return_value='unchanged'), \
                patch.object(self.executor, 'verify_evidence'), \
                patch.object(self.executor, 'verify_workflow_compatibility', return_value=False), \
                patch.object(self.manager, 'command', side_effect=command):
            state = self.executor.recover()
        self.assertEqual(state['phase'], 'prepared')
        self.assertTrue(any(argv[:2] == ['bin/rails', 'runner'] for argv in commands))

    def test_recovery_defers_while_the_operating_database_is_unavailable(self):
        self.recorded_transition('prepared')

        def command(argv, **kwargs):
            if argv[:2] == ['bin/rails', 'runner']:
                raise HandoffError('generation operation failed: rails')
            return ''

        with patch.object(self.executor, 'validate_target'), \
                patch.object(self.executor, 'primary_signature', return_value='unchanged'), \
                patch.object(self.executor, 'verify_evidence'), \
                patch.object(self.executor, 'verify_workflow_compatibility', return_value=False), \
                patch.object(self.manager, 'command', side_effect=command):
            with self.assertRaisesRegex(HandoffError, 'generation operation failed'):
                self.executor.recover()

    def test_the_accepted_executor_target_pins_the_legacy_trigger(self):
        state = self.recorded_transition('preparing')
        with patch.object(self.executor, 'verify_shared_dependencies'), \
                patch.object(self.executor, 'preflight'), \
                patch.object(self.manager, 'command', return_value='configured'):
            self.executor.configure_target(state)
        self.assertEqual(state['environment']['PAID_EXECUTOR_REVISION'], self.revision)

    def test_the_executor_launch_plan_carries_the_pinned_executor_revision(self):
        self.recorded_transition('stopped')
        (self.target / 'Procfile.dev').write_text(
            'web: bin/dev-web\njobs: bin/dev-good-job-worker\n'
            'worker_poll: bin/dev-temporal-worker\nworker_agent: bin/dev-temporal-worker\n')
        self.readiness.mkdir(parents=True, mode=0o700)
        with patch.object(self.executor, 'validate_bound'), \
                patch.object(self.executor, 'verify_originals_gone'):
            plan = self.executor.launch_plan()
        self.assertEqual(plan['environment']['PAID_EXECUTOR_REVISION'], self.revision)
        self.assertIn('PAID_EXECUTOR_REVISION=' + self.revision, (self.readiness / 'Procfile').read_text())


if __name__ == '__main__':
    unittest.main(verbosity=2)
