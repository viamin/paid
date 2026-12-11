"""Isolated fixtures for an independent Paid self-adoption executor and journal.

The exercise runs against disposable fixtures only: no operating database, no
Temporal server, no worker process, no rollout. It records what the existing
executor, drain and journal machinery proves for a Paid self-adoption, and
where that machinery stops short of recovering the control plane it is
replacing.

Unresolved prerequisites recorded by this qualification:
- TEMPORAL-ORCHESTRATION-021 owns drain validity: a supported Temporal SDK and
  server matrix must prove the public slot-supplier contracts close poll and
  eager admission. These fixtures simulate admission markers only.
- TEMPORAL-ORCHESTRATION-021 owns legacy-worker rollout: each legacy worker
  needs its one-time admission upgrade before it can drain. Until then, the
  drain defers without cancelling its owner.
- DEVELOPMENT-ENVIRONMENT-UPDATE-016 owns recovery preflight: recovery needs
  the operating database to replay its database-backed preflight. The journal
  retains the transition; it does not replace that control-plane dependency.

@spec DEVELOPMENT-ENVIRONMENT-UPDATE-016 DEVELOPMENT-ENVIRONMENT-UPDATE-017 TEMPORAL-ORCHESTRATION-021
"""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest
import uuid
from unittest.mock import patch

from dev_executor_handoff import ExecutorHandoff, process_gone
from dev_worker_generations import Generations
from rolling_worker_handoff import HandoffError
from worker_admission import AdmissionError, Drain, read_json, write_json


class SelfAdoptionCases(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.editing = self.root / 'editing'
        self.target = self.root / 'accepted'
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
        self.readiness = self.target / 'tmp/executor'
        self.drains = []
        self.permits = []

    def tearDown(self):
        for drain in self.drains:
            drain.close()
        for permit in self.permits:
            os.close(permit)

    # -- executor transition fixtures -------------------------------------

    def recorded_transition(self, phase='stopped'):
        """Record an accepted-executor transition exactly as the coordinator does."""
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
                 'managed_generation': {'generation': 'owned', 'target': 'a' * 40,
                                       'source': str(self.root / 'snapshot'),
                                       'new_readiness': str(self.root / 'old-ready')},
                 'old': {'agent': {'pid': 4000001, 'service_identity': 'service',
                                    'slot_pool': {'directory': str(self.pool)}},
                         'poll': {'pid': 4000002, 'service_identity': 'service',
                                  'slot_pool': {'directory': str(self.pool)}}},
                 'primary_processes': {'web': {'pid': 4000003}}}
        write_json(self.executor.path, state)
        return state

    def preflight_result(self):
        return {'service_identity': 'service',
                'deployment_revision': 'development:' + self.revision + ':' + hashlib.sha256(b'').hexdigest(),
                'active_runs': 0, 'executing_jobs': 0, 'unknown_jobs': []}

    # -- drain fixtures ----------------------------------------------------

    def worker_markers(self):
        profile = {key: 4 for key in ('activity_slots', 'activity_task_polls', 'local_activity_slots',
                                      'workflow_slots', 'workflow_task_polls')}
        self.processes = {}
        self.expected = {}
        self.paths = {}
        for role, pid in (('agent', 4000001), ('poll', 4000002)):
            path = self.root / role
            self.paths[role] = path
            self.processes[pid] = {'start_ticks': pid + 100, 'workspace': str(self.root)}
            self.expected[role] = {'pid': pid, 'start_ticks': pid + 100}
            admission = {'protocol': 1, 'scope': 'paid-workflow-and-remote-activity', 'pid': pid,
                         'process_start_ticks': pid + 100, 'workspace': str(self.root),
                         'revision': 'a' * 40, 'boot_id': str(uuid.uuid4()),
                         'profiles': {role: profile}}
            write_json(path, {'pid': pid, 'revision': 'a' * 40, 'admission': admission})

    def start_ticks(self, pid):
        if pid not in self.processes:
            raise FileNotFoundError(pid)
        return self.processes[pid]['start_ticks']

    def drain(self, stopped=False):
        drain = Drain(self.root, self.paths, self.revision, {} if stopped else self.expected,
                      identity_reader=lambda pid: self.processes[pid],
                      original_process_reader=self.start_ticks, stopped=stopped)
        self.drains.append(drain)
        return drain

    def reserve(self, role):
        descriptor = os.open(str(self.paths[role]) + '.admission.lock', os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(descriptor, fcntl.LOCK_SH | fcntl.LOCK_NB)
        self.permits.append(descriptor)
        return descriptor

    # -- cases -------------------------------------------------------------

    def test_the_transition_journal_and_its_receipts_survive_the_loss_of_the_database_temporal_and_workers(self):
        state = self.recorded_transition('stopped')
        # No operating database, Temporal server or worker process exists in this fixture.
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

    def test_an_acknowledged_drain_recovers_from_its_own_receipt_after_the_workers_are_lost(self):
        self.worker_markers()
        drain = self.drain()
        acknowledgement = drain.acquire(1)
        self.assertTrue(acknowledgement['acknowledged'])
        drain.close()
        receipt = read_json(drain.journal)
        self.assertEqual(receipt['phase'], 'acknowledged')
        self.assertEqual(receipt['target_revision'], self.revision)
        self.assertEqual(receipt['expected_processes'], self.expected)
        # The workers are gone; the recorded receipt and its fence are not.
        self.processes.clear()
        recovery = self.drain(stopped=True)
        result = recovery.recover(1)
        self.assertEqual(result['cohort'], 'stopped')
        self.assertEqual(result['next_action'], 'setup-and-start-target')
        self.assertTrue(all(path.exists() for path in recovery.request_paths()))

    def test_a_busy_drain_defers_without_cancelling_owners(self):
        self.worker_markers()
        drain = self.drain()
        permit = self.reserve('poll')
        try:
            with self.assertRaises(AdmissionError):
                drain.acquire(0.05)
        finally:
            os.close(permit)
            self.permits.remove(permit)
        self.assertFalse(drain.acknowledged)
        receipt = read_json(drain.journal)
        self.assertEqual(receipt['phase'], 'aborted')
        self.assertEqual(receipt['update_phase'], 'draining')
        self.assertFalse(any(path.exists() for path in drain.request_paths()))

    def test_a_legacy_worker_without_admission_capability_blocks_the_drain(self):
        self.worker_markers()
        write_json(self.paths['poll'], {'pid': 4000002, 'active_activities': 0})
        drain = self.drain()
        with self.assertRaisesRegex(AdmissionError, 'admission capability'):
            drain.acquire(1)
        self.assertFalse(any(path.exists() for path in drain.request_paths()))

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
