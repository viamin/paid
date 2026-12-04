"""@spec DEVELOPMENT-ENVIRONMENT-UPDATE-008"""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from dev_worker_generations import Generations, compatible_changes, readiness_paths
from rolling_worker_handoff import HandoffError


class GenerationCases(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.manager = Generations(self.root, readiness=self.root / 'ready')
        self.manager.environment['RAILS_ENV'] = 'development'
        self.manager.directory.mkdir(mode=0o700, parents=True)

    def test_only_known_compatible_paths_roll(self):
        self.assertTrue(compatible_changes(['app/services/containers/provision.rb',
                                           'app/temporal/activities/run_agent_activity.rb', 'docs/guide.md']))
        for path in ['app/temporal/workflows/agent.rb', 'config/database.yml', 'db/migrate/new.rb',
                     'Gemfile.lock', 'bin/dev-update', 'lib/paid/worker_admission.rb', 'unknown',
                     'Procfile.dev', 'app/services/new\nconfig/database.yml']:
            self.assertFalse(compatible_changes([path]), path)

    def test_pending_update_resumes_without_fetching_or_changing_checkout(self):
        self.manager.save({'phase': 'handoff', 'target': 'a' * 40})
        with patch.object(self.manager, 'resume', return_value=2) as resume, \
                patch.object(self.manager, 'prepare') as prepare:
            self.assertEqual(self.manager.run(), 2)
            resume.assert_called_once()
            prepare.assert_not_called()

    def test_legacy_bootstrap_can_use_original_drained_path(self):
        self.assertEqual(self.manager.run(), 3)

    def test_corrupt_owned_state_never_falls_back(self):
        self.manager.state_path.write_text('{')
        self.manager.state_path.chmod(0o600)
        with self.assertRaises(ValueError):
            self.manager.run()

    def test_failed_replacement_does_not_update_primary(self):
        state = {'phase': 'starting', 'target': 'a' * 40}
        with patch.object(self.manager, 'start', side_effect=HandoffError('startup failed')), \
                patch.object(self.manager, 'update_primary') as update:
            with self.assertRaises(HandoffError):
                self.manager.resume(state)
            update.assert_not_called()

    def test_pending_handoff_keeps_replacement_serving_without_restart(self):
        state = {'phase': 'handoff', 'target': 'a' * 40}
        with patch.object(self.manager, 'handoff', return_value='draining'), \
                patch.object(self.manager, 'update_primary') as update:
            self.assertEqual(self.manager.resume(state), 2)
            update.assert_not_called()

    def test_retirement_precedes_primary_pull_and_services(self):
        state = {'phase': 'handoff', 'target': 'a' * 40}
        events = []
        with patch.object(self.manager, 'handoff', side_effect=lambda *_: events.append('retired') or 'complete'), \
                patch.object(self.manager, 'update_primary', side_effect=lambda *_: events.append('primary')):
            self.assertEqual(self.manager.resume(state), 0)
        self.assertEqual(events, ['retired', 'primary'])
        self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'active')

    def test_primary_failure_retains_recoverable_adopted_generation(self):
        state = {'phase': 'adopted', 'target': 'a' * 40}
        self.manager.save(state)
        with patch.object(self.manager, 'update_primary', side_effect=HandoffError('restart failed')):
            with self.assertRaises(HandoffError):
                self.manager.resume(state)
        self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'adopted')

    def fixture(self):
        from rolling_worker_handoff_cases import HandoffCases
        fixture = HandoffCases()
        fixture.setUp()
        self.addCleanup(fixture.tearDown)
        return fixture

    def test_real_handoff_protocol_keeps_new_admission_open_while_old_lock_is_held(self):
        fixture = self.fixture()
        state = {'phase': 'handoff', 'target': 'a' * 40}
        with patch.object(self.manager, 'controller', side_effect=lambda *_: fixture.make()), \
                patch.object(self.manager, 'update_primary') as update:
            self.manager.timeout = 0.02
            with fixture.active(fixture.old):
                self.assertEqual(self.manager.resume(state), 2)
                self.assertEqual(fixture.signals, [])
                self.assertFalse(Path(str(fixture.new['agent']) + '.admission.request').exists())
                update.assert_not_called()
            self.manager.timeout = 2
            self.assertEqual(self.manager.resume(state), 0)
            self.assertEqual(set(fixture.signals), {100, 101})
            update.assert_called_once()

    def test_rollback_waits_for_new_activity_and_restores_original_admission(self):
        fixture = self.fixture()
        state = {'phase': 'handoff', 'target': 'a' * 40, 'old_revision': 'b' * 40,
                 'old_readiness': '/original', 'new_readiness': '/replacement'}
        with patch.object(self.manager, 'controller', side_effect=lambda *_: fixture.make()):
            self.manager.timeout = 0.02
            with fixture.active(fixture.old):
                self.assertEqual(self.manager.handoff(state), 'draining')
            self.manager.save(state)
            with fixture.active(fixture.new):
                self.assertEqual(self.manager.run('rollback'), 2)
                self.assertEqual(fixture.signals, [])
            self.manager.timeout = 2
            self.assertEqual(self.manager.run('rollback'), 0)
            self.assertEqual(set(fixture.signals), {110, 111})
            self.assertFalse(Path(str(fixture.old['agent']) + '.admission.request').exists())

    def test_retirement_recovery_does_not_repeat_termination(self):
        state = {'phase': 'maintenance', 'target': 'a' * 40, 'new_readiness': '/replacement',
                 'stop_requested': ['100:100'], 'maintenance_snapshots': {'agent': {'pid': 100}}}
        with patch.object(self.manager, 'controller') as controller, \
                patch('dev_worker_generations.stop_process') as stop:
            controller.return_value.live.return_value = True
            self.assertEqual(self.manager.drain(state), 2)
            stop.assert_not_called()
            controller.return_value.snapshot.assert_not_called()

    def test_managed_incompatible_changes_preserve_primary_and_require_maintenance(self):
        state = {'phase': 'active', 'new_readiness': str(self.root / 'old')}
        fixture = self.fixture()
        def git(*arguments):
            if arguments[0] == 'status':
                return ''
            if arguments == ('rev-parse', '--abbrev-ref', 'HEAD'):
                return 'main'
            if arguments[0] == 'diff':
                return 'db/migrate/change.rb\0'
            return 'a' * 40
        with patch.object(self.manager, 'git', side_effect=git) as calls, \
                patch('dev_worker_generations.Handoff') as handoff, \
                patch('dev_worker_generations.source_check'), patch('dev_worker_generations.cohort_check'):
            handoff.return_value.snapshot.return_value = fixture.handoff.snapshot(fixture.old)
            with self.assertRaisesRegex(HandoffError, '--drained'):
                self.manager.prepare(state)
            self.assertFalse(any(call.args[0] in ('merge', 'pull', 'worktree') for call in calls.call_args_list))

    def test_replacement_pins_operating_identity_without_persisting_secrets(self):
        generation = self.root / 'replacement'
        source = generation / 'source'
        source.mkdir(parents=True)
        for path in readiness_paths(generation).values():
            path.touch()
        state = {'source': str(source), 'target': 'a' * 40, 'new_readiness': str(generation)}
        state['pool'] = str(self.root / 'operating-pool')
        self.manager.environment['DATABASE_URL'] = 'postgres://example:private-password@localhost/paid'
        self.root.joinpath('.env').write_text('PRIVATE_TOKEN=private-token')
        def command(arguments, **_options):
            if arguments[0] == 'git':
                return 'a' * 40
            if arguments[0:3] == ['bundle', 'exec', 'ruby']:
                return '["operating_primary", "operating_cable"]'
            return ''
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'controller') as controller, \
                patch('dev_worker_generations.subprocess.run') as run, patch('dev_worker_generations.source_check'):
            run.return_value.returncode = 0
            controller.return_value.snapshot.return_value = {'agent': {'revision': 'a' * 40}}
            self.manager.start(state)
        procfile = generation.joinpath('Procfile').read_text()
        self.assertIn('PAID_DEV_UPDATE_WORKSPACE=' + str(self.root), procfile)
        self.assertIn('PAID_DEVELOPMENT_DATABASE=operating_primary', procfile)
        self.assertIn('PAID_WORKER_SLOT_POOL_DIRECTORY=' + state['pool'], procfile)
        self.assertIn('PAID_WORKER_STANDBY=1', procfile)
        self.assertNotIn('private-password', procfile)
        self.assertNotIn('private-token', procfile)
        self.assertTrue(source.joinpath('.env').is_symlink())

    def test_database_capacity_failure_defers_before_replacement_boot(self):
        profiles = {'agent': {'profiles': {'agent': {}}}, 'poll': {'profiles': {'poll': {}}}}
        with patch.object(self.manager, 'command', return_value='worker_capacity:{"available": 1, "required": 20}'):
            with self.assertRaisesRegex(HandoffError, 'headroom'):
                self.manager.check_database_headroom(profiles)

    def test_native_maintenance_acknowledgement_precedes_exact_instance_retirement(self):
        state = {'phase': 'active', 'target': 'a' * 40, 'new_readiness': str(self.root / 'old')}
        snapshots = {role: {'workspace': str(self.root), 'pid': 100 + index, 'process_start_ticks': 200 + index}
                     for index, role in enumerate(('poll', 'agent'))}
        events = []
        with patch.object(self.manager, 'controller') as controller, patch('dev_worker_generations.cohort_check'), \
                patch('dev_worker_generations.Drain') as drain, patch('dev_worker_generations.stop_process') as stop:
            controller.return_value.snapshot.return_value = snapshots
            controller.return_value.live.side_effect = [True, True, False, False]
            drain.return_value.journal.exists.return_value = False
            drain.return_value.acquire.side_effect = lambda *_: events.append('acknowledged')
            stop.side_effect = lambda value: events.append(value['pid'])
            self.assertEqual(self.manager.drain(state), 4)
            self.assertEqual(events, ['acknowledged', 100, 101])
            drain.return_value.checkpoint.assert_any_call('stopped')
            self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'stopped')

    def test_managed_stop_receipt_cannot_skip_live_originals(self):
        state = {'phase': 'stopped', 'maintenance_snapshots': {'agent': {'pid': 100}}}
        with patch.object(self.manager, 'controller') as controller, patch('dev_worker_generations.cohort_check'), \
                patch.object(self.manager, 'command') as command:
            controller.return_value.live.return_value = True
            with self.assertRaisesRegex(HandoffError, 'remains alive'):
                self.manager.verify_stopped(state)
            command.assert_not_called()

    def test_uncertain_launch_cannot_start_a_second_replacement_supervisor(self):
        generation = self.root / 'replacement'
        source = generation / 'source'
        source.mkdir(parents=True)
        state = {'source': str(source), 'target': 'a' * 40, 'new_readiness': str(generation),
                 'pool': str(self.root / 'pool'), 'launch_requested': True}
        def command(arguments, **_options):
            if arguments[0] == 'git':
                return 'a' * 40
            if arguments[0:3] == ['bundle', 'exec', 'ruby']:
                return '["operating_primary", "operating_cable"]'
            return ''
        with patch.object(self.manager, 'command', side_effect=command) as commands, \
                patch('dev_worker_generations.subprocess.run') as run:
            run.return_value.returncode = 1
            with self.assertRaisesRegex(HandoffError, 'launch is uncertain'):
                self.manager.start(state)
            self.assertFalse(any(call.args[0][0:2] == ['overmind', 'start'] for call in commands.call_args_list))

    def test_unchanged_managed_update_still_synchronizes_prompt_defaults(self):
        state = {'phase': 'active', 'new_readiness': str(self.root / 'old')}
        fixture = self.fixture()
        def git(*arguments):
            if arguments[0] in ('status', 'diff'):
                return ''
            if arguments == ('rev-parse', '--abbrev-ref', 'HEAD'):
                return 'main'
            return 'a' * 40
        with patch.object(self.manager, 'git', side_effect=git), \
                patch('dev_worker_generations.Handoff') as handoff, \
                patch('dev_worker_generations.source_check'), patch('dev_worker_generations.cohort_check'), \
                patch.object(self.manager, 'command') as command:
            handoff.return_value.snapshot.return_value = fixture.handoff.snapshot(fixture.old)
            self.assertEqual(self.manager.prepare(state), 0)
            command.assert_called_once_with(['bin/rails', 'prompts:sync_defaults'], timeout=60)


if __name__ == '__main__':
    unittest.main()
