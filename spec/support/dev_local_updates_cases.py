"""@spec DEVELOPMENT-ENVIRONMENT-UPDATE-024 DEVELOPMENT-ENVIRONMENT-UPDATE-025"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch, MagicMock

from dev_local_updates import LocalUpdates, automatic_snapshots_enabled
from dev_worker_generations import Generations
from rolling_worker_handoff import HandoffError


class LocalUpdateCases(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.env = patch.dict(os.environ, {'RAILS_ENV': 'development', 'PAID_EXECUTOR_REVISION': ''})
        self.env.start()
        self.addCleanup(self.env.stop)
        subprocess.run(['git', 'init', '-q', '-b', 'main', str(self.root)], check=True)
        self.watcher = LocalUpdates(self.root)
        self.fingerprint = 'a' * 64
        self.watcher.signature = lambda: self.fingerprint
        self.child = MagicMock(pid=1234)
        self.child.poll.return_value = None
        self.launch = patch('dev_local_updates.Popen', return_value=self.child)
        self.spawn = self.launch.start()
        self.addCleanup(self.launch.stop)

    def enable(self):
        self.watcher.configure(True)

    def test_default_off_and_development_only(self):
        self.assertFalse(automatic_snapshots_enabled(self.root))
        self.watcher.tick(0)
        self.spawn.assert_not_called()
        self.enable()
        self.assertTrue(automatic_snapshots_enabled(self.root))
        with patch.dict(os.environ, {'RAILS_ENV': 'production'}):
            self.assertFalse(automatic_snapshots_enabled(self.root))
            self.watcher.tick(20)
        self.spawn.assert_not_called()
        with patch.dict(os.environ, {'PAID_EXECUTOR_REVISION': 'pinned'}):
            self.assertFalse(automatic_snapshots_enabled(self.root))
        subprocess.run(['git', '-C', str(self.root), 'checkout', '-qb', 'feature'], check=True)
        self.watcher.tick(30)
        self.spawn.assert_not_called()
        self.assertEqual(self.watcher.status()['status'], 'deferred')

    def test_quiet_window_coalesces_edits_and_runs_existing_snapshot_command(self):
        self.enable()
        self.watcher.tick(0)
        self.fingerprint = 'b' * 64
        self.watcher.tick(9)
        self.watcher.tick(18)
        self.spawn.assert_not_called()
        self.watcher.tick(19)
        self.assertEqual(self.spawn.call_args.args[0], [str(self.root / 'bin/dev-update'), '--snapshot'])
        self.assertEqual(self.watcher.status()['status'], 'adopting')

    def test_edits_during_update_are_not_marked_adopted(self):
        self.enable()
        self.watcher.tick(0)
        self.watcher.tick(10)
        self.fingerprint = 'b' * 64
        self.watcher.tick(11)
        self.native_adoption('a' * 64)
        self.child.poll.return_value = 0
        self.watcher.tick(12)
        self.assertEqual(self.watcher.status()['status'], 'verified')
        self.assertEqual(self.watcher.status()['signature'], 'a' * 64)
        self.watcher.tick(22)
        self.assertEqual(self.spawn.call_count, 2)

    def test_verified_unchanged_source_is_suppressed_across_restart(self):
        self.enable()
        self.watcher.tick(0)
        self.watcher.tick(10)
        self.native_adoption('a' * 64)
        self.child.poll.return_value = 0
        self.watcher.tick(11)
        self.assertEqual(self.watcher.status()['status'], 'verified')
        replacement = LocalUpdates(self.root)
        replacement.signature = lambda: 'a' * 64
        replacement.tick(100)
        replacement.tick(110)
        self.assertEqual(self.spawn.call_count, 1)

    def test_failure_backoff_and_pending_recovery(self):
        self.enable()
        self.watcher.tick(0)
        self.watcher.tick(10)
        self.child.poll.return_value = 1
        self.watcher.tick(11)
        self.watcher.tick(310)
        self.assertEqual(self.spawn.call_count, 1)
        self.watcher.tick(311)
        self.assertEqual(self.spawn.call_count, 2)
        self.child.poll.return_value = 2
        self.watcher.tick(312)
        self.watcher.tick(341)
        self.assertEqual(self.spawn.call_count, 2)
        self.watcher.tick(342)
        self.assertEqual(self.spawn.call_count, 3)

    def test_disable_does_not_terminate_admitted_update(self):
        self.enable()
        self.watcher.tick(0)
        self.watcher.tick(10)
        self.watcher.configure(False)
        self.watcher.tick(11)
        self.child.kill.assert_not_called()
        self.child.terminate.assert_not_called()
        self.child.poll.return_value = 0
        self.watcher.tick(12)
        self.watcher.tick(30)
        self.assertEqual(self.spawn.call_count, 1)
        self.assertEqual(self.watcher.status()['status'], 'disabled')

    def test_unsafe_source_is_visible_without_spawning(self):
        self.enable()
        def unsafe():
            raise HandoffError('unsafe local snapshot path')
        self.watcher.signature = unsafe
        self.watcher.tick(0)
        self.assertEqual(self.watcher.status()['status'], 'deferred')
        self.spawn.assert_not_called()

    def test_opted_in_upstream_update_uses_snapshot_integration_check(self):
        self.enable()
        manager = Generations(self.root, readiness=self.root / "ready")
        with patch.object(manager, 'prepare_snapshot', return_value=0) as capture:
            self.assertEqual(manager.run('auto'), 0)
        capture.assert_called_once_with(None, local_only=False)
        self.watcher.configure(False)
        with patch.object(manager, 'prepare_snapshot') as capture:
            self.assertEqual(manager.run('auto'), 3)
        capture.assert_not_called()

    def test_opt_in_does_not_replace_pending_generation_target(self):
        self.enable()
        manager = Generations(self.root, readiness=self.root / "ready")
        manager.directory.mkdir(mode=0o700, exist_ok=True)
        state = {'phase': 'handoff', 'target': 'c' * 64}
        manager.save(state)
        with patch.object(manager, 'resume', return_value=2) as resume, patch.object(manager, 'prepare_snapshot') as capture:
            self.assertEqual(manager.run('auto'), 2)
        resume.assert_called_once_with(state)
        capture.assert_not_called()

    def test_disabled_active_snapshot_does_not_automatically_capture(self):
        manager = Generations(self.root, readiness=self.root / 'ready')
        manager.directory.mkdir(mode=0o700, exist_ok=True)
        manager.save({'phase': 'active', 'local_snapshot': True, 'target': 'a' * 40, 'good_job_adoption': {'status': 'adopted', 'target': 'a' * 40}})
        with patch.object(manager, 'prepare_snapshot') as capture:
            with self.assertRaisesRegex(HandoffError, 'disabled'):
                manager.run('auto')
        capture.assert_not_called()

    def test_pending_recovery_keeps_original_signature_despite_new_unsafe_edits(self):
        self.enable()
        self.watcher.publish('pending', result='pending', signature='c' * 64, next_attempt_at=0)
        manager = Generations(self.root, readiness=self.root / 'ready')
        manager.directory.mkdir(mode=0o700, exist_ok=True)
        manager.save({'phase': 'handoff', 'target': 'original-commit'})
        def unsafe():
            raise HandoffError('unsafe new edits')
        self.watcher.signature = unsafe
        self.watcher.tick(0)
        self.assertEqual(self.spawn.call_args.args[0][-1], '--recover')
        self.native_adoption('c' * 64)
        self.child.poll.return_value = 0
        self.watcher.tick(1)
        self.assertEqual(self.watcher.status()['status'], 'verified')
        self.assertEqual(self.watcher.status()['signature'], 'c' * 64)

    def test_maintenance_is_not_automatically_resumed(self):
        self.enable()
        manager = Generations(self.root, readiness=self.root / 'ready')
        manager.directory.mkdir(mode=0o700, exist_ok=True)
        manager.save({'phase': 'maintenance'})
        self.watcher.tick(0)
        self.watcher.tick(10)
        self.spawn.assert_not_called()
        self.assertIn('explicit operator recovery', self.watcher.status()['reason'])

    def test_malformed_setting_defers_instead_of_enabling(self):
        subprocess.run(['git', '-C', str(self.root), 'config', '--local',
                        'paid.autoLocalSnapshots', 'invalid'], check=True)
        self.watcher.tick(0)
        self.spawn.assert_not_called()
        self.assertEqual(json.loads(self.watcher.path.read_text())['status'], 'deferred')
        with self.assertRaisesRegex(HandoffError, 'setting is invalid'):
            self.watcher.status()

    def test_post_merge_snapshot_retains_upstream_integration_requirement(self):
        self.enable()
        manager = Generations(self.root, readiness=self.root / 'ready')
        with patch.object(manager, 'git', side_effect=['main', '', 'upstream', 'local']), \
                patch('dev_worker_generations.SourceSnapshot') as capture:
            with self.assertRaisesRegex(HandoffError, 'integrate upstream'):
                manager.run('auto')
        capture.assert_not_called()

    def test_real_child_process_completes_without_cancelling_or_relaunching(self):
        self.enable()
        executable = self.root / 'bin/dev-update'
        executable.parent.mkdir()
        executable.write_text('#!/usr/bin/env python3\nimport pathlib, sys\npathlib.Path("invoked").write_text(sys.argv[1])\n')
        executable.chmod(0o700)
        with patch('dev_local_updates.Popen', subprocess.Popen):
            self.watcher.tick(0)
            self.watcher.tick(10)
            self.watcher.child.wait(timeout=5)
            self.native_adoption('a' * 64)
            self.watcher.tick(11)
        self.assertEqual((self.root / 'invoked').read_text(), '--snapshot')
        self.assertEqual(self.watcher.status()['status'], 'verified')

    def test_watcher_lock_is_exclusive(self):
        from rolling_worker_handoff import Handoff
        lock = self.watcher.directory / 'watcher.lock'
        with Handoff.lock(lock):
            with self.assertRaises(BlockingIOError):
                with Handoff.lock(lock):
                    self.fail('a second watcher acquired the workspace')

    def native_adoption(self, signature='a' * 64, revision=None):
        source = self.root / 'snapshot-source'
        if not source.exists():
            subprocess.run(['git', 'init', '-q', str(source)], check=True)
            subprocess.run(['git', '-C', str(source), '-c', 'user.name=Fixture',
                            '-c', 'user.email=fixture@example.test', 'commit', '-q', '--allow-empty', '-m', 'test: snapshot'], check=True)
        revision = revision or subprocess.check_output(['git', '-C', str(source), 'rev-parse', 'HEAD'], text=True).strip()
        manager = Generations(self.root, readiness=self.root / 'ready')
        manager.directory.mkdir(mode=0o700, exist_ok=True)
        manager.save({'phase': 'active', 'local_snapshot': True, 'target': revision,
                      'source': str(self.root / 'snapshot-source'),
                      'snapshot': {'revision': revision, 'primary_signature': signature},
                      'good_job_adoption': {'status': 'adopted', 'target': revision}})

    def test_exit_zero_without_native_adoption_evidence_is_not_verified(self):
        self.enable()
        self.watcher.tick(0)
        self.watcher.tick(10)
        self.child.poll.return_value = 0
        self.watcher.tick(11)
        self.assertEqual(self.watcher.status()['status'], 'deferred')

    def test_success_records_captured_signature_rather_than_observation(self):
        self.enable()
        self.watcher.tick(0)
        self.watcher.tick(10)
        self.native_adoption('b' * 64)
        with patch('dev_local_updates.source_check'):
            self.child.poll.return_value = 0
            self.watcher.tick(11)
        self.assertEqual(self.watcher.status()['signature'], 'b' * 64)

    def test_cached_verified_source_does_not_hide_a_manual_rollback(self):
        self.enable()
        self.watcher.publish('verified', result='verified', signature='a' * 64, revision='a' * 40)
        self.native_adoption('d' * 64, revision='b' * 40)
        with patch('dev_local_updates.source_check'):
            self.watcher.tick(0)
            self.watcher.tick(10)
        self.spawn.assert_called_once()

    def test_pending_observation_does_not_recover_unrelated_active_target(self):
        self.enable()
        self.watcher.publish('pending', result='pending', signature='f' * 64, next_attempt_at=0)
        self.native_adoption('e' * 64)
        with patch('dev_local_updates.source_check'):
            self.watcher.tick(0)
            self.watcher.tick(10)
        self.assertEqual(self.spawn.call_args.args[0][-1], '--snapshot')

    def test_corrupt_status_does_not_prevent_disabling(self):
        self.enable()
        self.watcher.path.write_text('{broken')
        self.watcher.path.chmod(0o600)
        replacement = LocalUpdates(self.root)
        replacement.configure(False)
        self.assertFalse(automatic_snapshots_enabled(self.root))
        self.assertEqual(replacement.status()['status'], 'deferred')

    def test_status_distinguishes_running_watcher_from_saved_observation(self):
        self.assertFalse(self.watcher.status()['watcher_running'])
        from rolling_worker_handoff import Handoff
        with Handoff.lock(self.watcher.directory / 'watcher.lock'):
            self.assertTrue(self.watcher.status()['watcher_running'])
        self.assertFalse(self.watcher.status()['watcher_running'])

    def test_malformed_backoff_and_generation_metadata_fail_closed(self):
        self.enable()
        for delay in ('tomorrow', float('nan'), True, 10 ** 1000):
            with self.subTest(delay=delay):
                self.watcher.publish('deferred', next_attempt_at=delay)
                replacement = LocalUpdates(self.root)
                replacement.tick(0)
                self.assertEqual(replacement.status()['status'], 'deferred')
                self.spawn.assert_not_called()
        self.watcher.publish('waiting', next_attempt_at=0)
        manager = Generations(self.root, readiness=self.root / 'ready')
        manager.directory.mkdir(mode=0o700, exist_ok=True)
        manager.save({'phase': 'active', 'good_job_adoption': 'broken'})
        self.watcher.tick(0)
        self.assertIn('malformed GoodJob', self.watcher.status()['reason'])
        self.spawn.assert_not_called()

    def test_partial_pinned_snapshot_is_not_full_workspace_adoption(self):
        self.enable()
        self.watcher.tick(0)
        self.watcher.tick(10)
        self.native_adoption('a' * 64)
        path = self.root / 'tmp/dev-worker-generations/current.json'
        state = json.loads(path.read_text())
        state['snapshot']['capture_mode'] = 'commit'
        path.write_text(json.dumps(state))
        self.child.poll.return_value = 0
        self.watcher.tick(11)
        self.assertEqual(self.watcher.status()['status'], 'deferred')

    def test_snapshot_source_mutation_invalidates_cached_verification(self):
        self.enable()
        self.native_adoption('a' * 64)
        journal = json.loads((self.root / 'tmp/dev-worker-generations/current.json').read_text())
        self.watcher.publish('verified', result='verified', signature='a' * 64, revision=journal['target'])
        (self.root / 'snapshot-source/untracked').write_text('changed')
        self.watcher.tick(0)
        self.assertEqual(self.watcher.status()['status'], 'deferred')
        self.assertIn('clean, fixed revision', self.watcher.status()['reason'])
        self.spawn.assert_not_called()

    def test_disabled_watcher_does_not_rewrite_unchanged_status_every_poll(self):
        with patch('dev_local_updates.time.time', return_value=1):
            self.watcher.tick(0)
        before = self.watcher.path.read_bytes()
        with patch('dev_local_updates.time.time', return_value=6):
            self.watcher.tick(5)
        self.assertEqual(self.watcher.path.read_bytes(), before)


if __name__ == '__main__':
    unittest.main()
