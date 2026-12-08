"""@spec DEVELOPMENT-ENVIRONMENT-UPDATE-023"""
import json
import hashlib
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch

from dev_qualified_rolling import QualifiedGenerations, QualifiedRolling
from dev_worker_generations import Generations
from rolling_worker_handoff import HandoffError


class QualifiedRollingCases(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.manager = Generations(self.root)
        self.manager.directory.mkdir(mode=0o700, parents=True)
        self.controller = MagicMock()
        self.controller.snapshot.return_value = {}
        controller = patch.object(self.manager, 'controller', return_value=self.controller)
        controller.start()
        self.addCleanup(controller.stop)
        cohort = patch('dev_qualified_rolling.cohort_check')
        cohort.start()
        self.addCleanup(cohort.stop)
        self.rolling = QualifiedRolling(self.manager)
        self.generation = {
            'phase': 'starting', 'generation': 'b' * 32, 'target': 'c' * 40,
            'source': str(self.manager.directory / ('b' * 32) / 'source'),
            'new_readiness': str(self.manager.directory / ('b' * 32)),
        }
        self.old = {'phase': 'active', 'generation': 'a' * 32, 'target': 'a' * 40}
        self.journal = {'protocol': 1, 'kind': 'qualified-rolling',
                        'old_generation': self.old, 'generation_state': self.generation,
                        'qualification': {'target': self.generation['source'], 'revision': 'c' * 40}}
        self.rolling.save(self.journal)
        self.manager.save(self.generation)

    def test_replacement_serves_while_original_work_is_pending(self):
        events = []
        def start(state):
            events.append('start_standby')
            state['launch_requested'] = True
        with patch.object(self.rolling, 'validate', side_effect=lambda *args, **kw: events.append('validate')), \
                patch.object(self.manager, 'start', side_effect=start), \
                patch.object(self.manager, 'handoff', side_effect=lambda state: events.append('handoff') or 'draining'), \
                patch.object(self.manager, 'adopt_jobs') as jobs:
            self.assertEqual(self.rolling.resume(), 2)
        self.assertEqual(events, ['validate', 'start_standby', 'validate', 'handoff'])
        self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'handoff')
        jobs.assert_not_called()
        self.assertTrue(self.rolling.path.exists())

    def test_pending_recovery_does_not_launch_again_or_change_target(self):
        self.generation.update(phase='handoff', launch_requested=True, qualification_complete=True)
        self.manager.save(self.generation)
        with patch.object(self.rolling, 'validate'), patch.object(self.manager, 'start') as start, \
                patch.object(self.manager, 'handoff', return_value='draining'):
            self.assertEqual(self.rolling.resume(), 2)
        start.assert_not_called()
        self.assertEqual(json.loads(self.manager.state_path.read_text())['target'], 'c' * 40)

    def test_failed_qualification_does_not_launch_or_release_standby(self):
        with patch.object(self.rolling, 'validate', side_effect=HandoffError('replay failed')), \
                patch.object(self.manager, 'start') as start, patch.object(self.manager, 'handoff') as handoff:
            with self.assertRaisesRegex(HandoffError, 'replay failed'):
                self.rolling.resume()
        start.assert_not_called()
        handoff.assert_not_called()

    def test_failed_post_boot_qualification_keeps_standby_fenced(self):
        with patch.object(self.rolling, 'validate', side_effect=[None, HandoffError('schema changed')]), \
                patch.object(self.manager, 'start'), patch.object(self.manager, 'handoff') as handoff:
            with self.assertRaisesRegex(HandoffError, 'schema changed'):
                self.rolling.resume()
        handoff.assert_not_called()
        self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'handoff')

    def test_ordinary_updater_cannot_rollback_or_replace_a_qualified_handoff(self):
        for mode in ('rollback', 'snapshot', 'auto', 'recover'):
            with self.subTest(mode=mode), self.assertRaisesRegex(HandoffError, 'executor transition'):
                self.manager.run(mode)

    def test_target_drift_refuses_recovery(self):
        self.generation['target'] = 'd' * 40
        self.manager.save(self.generation)
        with patch.object(self.rolling, 'validate') as validate:
            with self.assertRaisesRegex(HandoffError, 'generation changed'):
                self.rolling.resume()
        validate.assert_not_called()

    def test_good_job_pending_retains_owned_journal_after_temporal_retirement(self):
        self.generation['phase'] = 'handoff'
        self.manager.save(self.generation)
        with patch.object(self.rolling, 'validate'), patch.object(self.manager, 'handoff', return_value='complete'), \
                patch.object(self.manager, 'adopt_jobs', return_value=False):
            self.assertEqual(self.rolling.resume(), 2)
        self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'active')
        self.assertTrue(self.rolling.path.exists())

    def test_completion_archives_the_qualified_journal_after_job_adoption(self):
        self.generation['phase'] = 'active'
        self.manager.save(self.generation)
        with patch.object(self.rolling, 'validate'), patch.object(self.manager, 'adopt_jobs', return_value=True):
            self.assertEqual(self.rolling.resume(), 0)
        self.assertFalse(self.rolling.path.exists())
        self.assertTrue((self.manager.directory / ('qualified-complete-' + 'b' * 32 + '.json')).exists())

    def test_prepare_does_not_replace_an_owned_transition(self):
        with self.assertRaisesRegex(HandoffError, 'transition already owns'):
            self.rolling.prepare('c' * 40, self.root / 'proof')

    def test_active_recovery_rejects_changed_worker_source_before_job_adoption(self):
        self.generation['phase'] = 'active'
        self.manager.save(self.generation)
        self.controller.snapshot.return_value = {'agent': {'revision': 'd' * 40, 'workspace': self.generation['source']}}
        with patch.object(self.manager, 'adopt_jobs') as jobs:
            with self.assertRaisesRegex(HandoffError, 'adopted worker source'):
                self.rolling.resume()
        jobs.assert_not_called()
        self.assertTrue(self.rolling.path.exists())

    def test_changed_admission_code_cannot_be_qualified(self):
        with patch.object(self.manager, 'git', return_value='bin/lib/worker_admission_slot_supplier.rb'):
            with self.assertRaisesRegex(HandoffError, 'admission implementation changed'):
                self.rolling.verify_protected_sources({'agent': {'revision': 'a' * 40}}, 'c' * 40)

    def test_changed_temporal_sdk_cannot_be_qualified(self):
        with patch.object(self.manager, 'git', side_effect=['', '    temporalio (1.12.0)', '    temporalio (1.13.0)']):
            with self.assertRaisesRegex(HandoffError, 'Temporal SDK changed'):
                self.rolling.verify_protected_sources({'agent': {'revision': 'a' * 40}}, 'c' * 40)

    def test_unchanged_admission_and_sdk_can_be_qualified(self):
        with patch.object(self.manager, 'git', side_effect=['', '    temporalio (1.12.0)', '    temporalio (1.12.0)']):
            self.rolling.verify_protected_sources({'agent': {'revision': 'a' * 40}}, 'c' * 40)

    def test_schema_check_requires_an_explicit_success_receipt(self):
        qualification = {'target': self.generation['source'], 'revision': 'c' * 40,
                         'readiness': str(self.root / 'ready'), 'configuration': {}, 'primary_signature': 'same'}
        with patch.object(self.rolling.executor, 'validate_target'), \
                patch.object(self.rolling.executor, 'primary_signature', return_value='same'), \
                patch.object(self.rolling.executor, 'verify_evidence'), \
                patch.object(self.rolling.executor, 'preflight'), \
                patch.object(self.rolling.executor, 'environment', return_value={}), \
                patch.object(self.manager, 'command', return_value='unavailable'):
            with self.assertRaisesRegex(HandoffError, 'schema qualification'):
                self.rolling.validate({'qualification': qualification})

    def test_pre_admission_source_drift_defers(self):
        qualification = {'target': self.generation['source'], 'revision': 'c' * 40,
                         'readiness': str(self.root / 'ready'), 'primary_signature': 'before'}
        with patch.object(self.rolling.executor, 'validate_target'), \
                patch.object(self.rolling.executor, 'primary_signature', return_value='after'), \
                patch.object(self.rolling.executor, 'verify_evidence') as proof:
            with self.assertRaisesRegex(HandoffError, 'editing source changed'):
                self.rolling.validate({'qualification': qualification})
        proof.assert_not_called()

    def test_crash_between_journal_writes_resumes_the_owned_target(self):
        self.manager.save(self.old)
        with patch.object(self.rolling, 'validate'), patch.object(self.manager, 'start'), \
                patch.object(self.manager, 'handoff', return_value='draining'):
            self.assertEqual(self.rolling.resume(), 2)
        self.assertEqual(json.loads(self.manager.state_path.read_text())['target'], 'c' * 40)

    def primary_environment_fixture(self):
        manager = QualifiedGenerations(self.root)
        manager.proc_root = self.root / 'proc'
        directory = manager.proc_root / '123'
        directory.mkdir(parents=True)
        command = b'overmind\0start\0--root\0recorded-source\0'
        fields = ['0'] * 20
        fields[0], fields[19] = 'S', '456'
        (directory / 'stat').write_text('123 (overmind) ' + ' '.join(fields))
        (directory / 'cmdline').write_bytes(command)
        (directory / 'cwd').symlink_to(self.root)
        (directory / 'environ').write_bytes(b'SECRET_KEY_BASE=fixture-key\0UNRELATED=do-not-inherit\0')
        manager.primary_controller = {'pid': 123, 'start_ticks': 456, 'workspace': str(self.root),
                                      'command_sha256': hashlib.sha256(command).hexdigest()}
        return manager, directory

    def test_signing_environment_is_read_only_from_the_bound_primary(self):
        manager, _directory = self.primary_environment_fixture()
        with patch.object(Generations, 'primary_supervisor_environment', return_value=None):
            self.assertEqual(manager.primary_supervisor_environment(), {'SECRET_KEY_BASE': 'fixture-key'})

    def test_changed_primary_process_refuses_signing_environment(self):
        manager, directory = self.primary_environment_fixture()
        (directory / 'cmdline').write_bytes(b'other-process\0')
        with patch.object(Generations, 'primary_supervisor_environment', return_value=None):
            with self.assertRaisesRegex(HandoffError, 'supervisor changed'):
                manager.primary_supervisor_environment()

    def test_prepare_captures_only_accepted_source_and_preserves_editing_files(self):
        self.rolling.path.unlink()
        def git(*arguments):
            return subprocess.check_output(['git', '-C', str(self.root), *arguments], stderr=subprocess.DEVNULL).decode().strip()
        git('init', '-b', 'main')
        git('config', 'user.name', 'Qualified fixture')
        git('config', 'user.email', 'qualified@example.test')
        (self.root / '.gitignore').write_text('tmp/\n')
        (self.root / 'app').mkdir()
        (self.root / 'app/code.rb').write_text('accepted\n')
        (self.root / 'Gemfile.lock').write_text('GEM\n    temporalio (1.12.0)\n')
        git('add', '.gitignore', 'app/code.rb', 'Gemfile.lock')
        git('commit', '-m', 'test: accepted fixture')
        revision = git('rev-parse', 'HEAD')
        original_source = self.root / 'tmp/original/source'
        git('worktree', 'add', '--detach', str(original_source), revision)
        self.old.update(target=revision, source=str(original_source), local_snapshot=True,
                        new_readiness=str(original_source.parent))
        self.manager.save(self.old)
        (self.root / 'app/code.rb').write_text('pending local edit\n')
        index = (self.root / '.git/index').read_bytes()
        old = {'workspace': str(original_source), 'revision': revision,
               'deployment_revision': 'development:' + revision + ':' + hashlib.sha256(b'').hexdigest(),
               'slot_pool': {'directory': str(self.root / 'pool')}}
        self.controller.snapshot.return_value = {'poll': old, 'agent': old}
        with patch.object(self.rolling.executor, 'verify_evidence'), \
                patch.object(self.rolling.executor, 'configure_target'), \
                patch.object(self.manager, 'check_headroom'), \
                patch.object(self.manager, 'check_database_headroom'), \
                patch.object(Generations, 'primary_supervisor_environment', return_value={}), \
                patch.object(self.rolling, 'resume', return_value=2):
            self.assertEqual(self.rolling.prepare(revision, self.root / 'proof'), 2)
        journal = self.rolling.read()
        target = Path(journal['generation_state']['source'])
        self.assertEqual((target / 'app/code.rb').read_text(), 'accepted\n')
        self.assertEqual((self.root / 'app/code.rb').read_text(), 'pending local edit\n')
        self.assertEqual((self.root / '.git/index').read_bytes(), index)
        self.assertEqual(journal['generation_state']['snapshot']['excluded_primary_changes'], ['app/code.rb'])
        self.assertEqual(json.loads(self.manager.state_path.read_text())['target'], revision)


if __name__ == '__main__':
    unittest.main()
