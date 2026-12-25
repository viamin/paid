"""@spec DEVELOPMENT-ENVIRONMENT-UPDATE-010"""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from dev_worker_snapshot import SourceSnapshot
from rolling_worker_handoff import HandoffError


class SnapshotCases(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / 'repo'
        self.root.mkdir()
        self.git('init', '-b', 'main')
        self.git('config', 'user.name', 'Snapshot fixture')
        self.git('config', 'user.email', 'snapshot@example.test')
        (self.root / 'app').mkdir()
        (self.root / 'app/code.rb').write_text('original\n')
        (self.root / '.gitignore').write_text('.env\ntmp/\n')
        self.git('add', 'app/code.rb', '.gitignore')
        self.git('commit', '-m', 'test: initialize fixture')
        self.destination = Path(self.temp.name) / 'generation/source'

    def git(self, *args, cwd=None):
        return subprocess.check_output(['git', '-C', str(cwd or self.root), *args], stderr=subprocess.DEVNULL).decode().strip()

    def test_preserves_head_index_edits_modes_and_untracked_source(self):
        original_head = self.git('rev-parse', 'HEAD')
        (self.root / 'app/code.rb').write_text('staged\n')
        self.git('add', 'app/code.rb')
        (self.root / 'app/code.rb').write_text('effective\n')
        script = self.root / 'app/new.rb'
        script.write_text('new\n')
        script.chmod(0o755)
        (self.root / '.env').write_text('DO_NOT_COPY=secret\n')
        index = (self.root / '.git/index').read_bytes()
        result = SourceSnapshot(self.root).capture(self.destination)
        self.assertEqual((self.destination / 'app/code.rb').read_text(), 'effective\n')
        self.assertEqual((self.destination / 'app/new.rb').stat().st_mode & 0o777, 0o755)
        self.assertFalse((self.destination / '.env').exists())
        self.assertEqual(self.git('rev-parse', 'HEAD'), original_head)
        self.assertEqual((self.root / '.git/index').read_bytes(), index)
        self.assertEqual((self.root / 'app/code.rb').read_text(), 'effective\n')
        self.assertTrue(result['revision'])
        self.assertTrue(self.git('branch', '--show-current', cwd=self.destination).startswith('paid/local-snapshot/'))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_pinned_capture_preserves_dirty_primary_and_declares_partial_adoption(self):
        revision = self.git('rev-parse', 'HEAD')
        (self.root / 'app/code.rb').write_text('pending local change\n')
        self.git('add', 'app/code.rb')
        (self.root / 'config').mkdir()
        (self.root / 'config/pending.rb').write_text('unadopted configuration\n')
        index = (self.root / '.git/index').read_bytes()

        result = SourceSnapshot(self.root).capture_commit(self.destination, revision)

        self.assertEqual((self.destination / 'app/code.rb').read_text(), 'original\n')
        self.assertFalse((self.destination / 'config/pending.rb').exists())
        self.assertEqual(self.git('rev-parse', 'HEAD'), revision)
        self.assertEqual((self.root / '.git/index').read_bytes(), index)
        self.assertEqual(result['revision'], revision)
        self.assertEqual(result['capture_mode'], 'commit')
        self.assertIsNone(result['primary_deployment_revision'])
        self.assertEqual(set(result['excluded_primary_changes']), {'app/code.rb', 'config/pending.rb'})

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_pinned_capture_rejects_unpinned_or_missing_commit_before_worktree_creation(self):
        for revision in ('HEAD', '--help', 'a' * 40, 'bad'):
            with self.subTest(revision=revision), self.assertRaises(HandoffError):
                SourceSnapshot(self.root).capture_commit(self.destination, revision)
            self.assertFalse(self.destination.exists())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_pinned_capture_rejects_primary_changes_during_checkout_hooks(self):
        revision = self.git('rev-parse', 'HEAD')
        hook = self.root / '.git/hooks/post-checkout'
        hook.write_text('#!/bin/sh\nprintf changed > ' + str(self.root / 'app/code.rb') + '\n')
        hook.chmod(0o755)
        with self.assertRaisesRegex(HandoffError, 'changed'):
            SourceSnapshot(self.root).capture_commit(self.destination, revision)
        self.assert_pinned_snapshot_was_discarded()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_pinned_capture_rejects_a_hook_mutated_source_tree(self):
        revision = self.git('rev-parse', 'HEAD')
        hook = self.root / '.git/hooks/post-checkout'
        hook.write_text('#!/bin/sh\nprintf changed > "$PWD/app/code.rb"\n')
        hook.chmod(0o755)
        with self.assertRaisesRegex(HandoffError, 'changed'):
            SourceSnapshot(self.root).capture_commit(self.destination, revision)
        self.assert_pinned_snapshot_was_discarded()

    def assert_pinned_snapshot_was_discarded(self):
        self.assertFalse(self.destination.exists())
        self.assertNotIn(str(self.destination), self.git('worktree', 'list', '--porcelain'))
        self.assertEqual(self.git('branch', '--list', 'paid/local-snapshot/*'), '')

    def test_deletions_are_captured(self):
        (self.root / 'app/code.rb').unlink()
        SourceSnapshot(self.root).capture(self.destination)
        self.assertFalse((self.destination / 'app/code.rb').exists())

    def test_discard_removes_the_registered_worktree_and_private_branch(self):
        snapshot = SourceSnapshot(self.root)
        snapshot.capture(self.destination)
        branch = self.git('branch', '--show-current', cwd=self.destination)

        snapshot.discard(self.destination)

        self.assertFalse(self.destination.exists())
        self.assertNotIn(str(self.destination), self.git('worktree', 'list', '--porcelain'))
        self.assertNotIn(branch, self.git('branch', '--list', 'paid/local-snapshot/*'))

    def test_normal_commit_hook_failure_prevents_capture(self):
        hook = self.root / '.git/hooks/pre-commit'
        hook.write_text('#!/bin/sh\nexit 1\n')
        hook.chmod(0o755)
        (self.root / 'app/code.rb').write_text('changed\n')
        with self.assertRaises(HandoffError):
            SourceSnapshot(self.root).capture(self.destination)
        self.assert_pinned_snapshot_was_discarded()

    def test_source_race_is_detected_after_hooks(self):
        hook = self.root / '.git/hooks/pre-commit'
        hook.write_text('#!/bin/sh\nprintf changed > ' + str(self.root / 'app/code.rb') + '\n')
        hook.chmod(0o755)
        (self.root / 'app/new.rb').write_text('new\n')
        with self.assertRaisesRegex(HandoffError, 'changed'):
            SourceSnapshot(self.root).capture(self.destination)
        self.assert_pinned_snapshot_was_discarded()

    def test_secret_looking_untracked_file_is_rejected(self):
        (self.root / 'app/private.key').write_text('secret\n')
        with self.assertRaises(HandoffError):
            SourceSnapshot(self.root).capture(self.destination)

    def test_untracked_devcontainer_source_is_captured_without_primary_edits(self):
        script = self.root / '.devcontainer/start-application.sh'
        script.parent.mkdir()
        script.write_text('#!/bin/sh\nexec bin/setup\n')
        script.chmod(0o755)
        head = self.git('rev-parse', 'HEAD')
        index = (self.root / '.git/index').read_bytes()
        SourceSnapshot(self.root).capture(self.destination)
        self.assertEqual((self.destination / '.devcontainer/start-application.sh').read_bytes(), script.read_bytes())
        self.assertEqual((self.destination / '.devcontainer/start-application.sh').stat().st_mode & 0o777, 0o755)
        self.assertEqual(self.git('rev-parse', 'HEAD'), head)
        self.assertEqual((self.root / '.git/index').read_bytes(), index)

    def test_session_index_remains_primary_only_and_signature_tracks_its_edits(self):
        note = self.root / 'in_progress_sessions.md'
        note.write_text('TIA session\n')
        signature, _ = SourceSnapshot(self.root).inputs()
        result = SourceSnapshot(self.root).capture(self.destination)
        self.assertEqual(result['excluded_operational_notes'], ['in_progress_sessions.md'])
        self.assertTrue(note.exists())
        self.assertFalse((self.destination / note.name).exists())
        note.write_text('updated TIA session\n')
        self.assertNotEqual(SourceSnapshot(self.root).inputs()[0], signature)

    def test_untracked_migration_is_captured_and_preserved_in_primary(self):
        migration = self.root / 'db/migrate/20261208000000_add_example.rb'
        migration.parent.mkdir(parents=True)
        migration.write_text('class AddExample; end\n')
        head = self.git('rev-parse', 'HEAD')
        index = (self.root / '.git/index').read_bytes()

        result = SourceSnapshot(self.root).capture(self.destination)

        self.assertIn(str(migration.relative_to(self.root)), result['files'])
        self.assertEqual((self.destination / migration.relative_to(self.root)).read_bytes(), migration.read_bytes())
        self.assertEqual(self.git('rev-parse', 'HEAD'), head)
        self.assertEqual((self.root / '.git/index').read_bytes(), index)
        self.assertTrue(migration.exists())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_pinned_capture_preserves_and_fingerprints_untracked_migration(self):
        revision = self.git('rev-parse', 'HEAD')
        migration = self.root / 'db/migrate/20261208000000_add_example.rb'
        migration.parent.mkdir(parents=True)
        migration.write_text('class AddExample; end\n')
        snapshot = SourceSnapshot(self.root)
        signature, _ = snapshot.inputs()
        index = (self.root / '.git/index').read_bytes()

        result = snapshot.capture_commit(self.destination, revision)

        self.assertEqual(result['excluded_primary_changes'], [str(migration.relative_to(self.root))])
        self.assertFalse((self.destination / 'db').exists())
        self.assertEqual(migration.read_text(), 'class AddExample; end\n')
        self.assertEqual(self.git('rev-parse', 'HEAD'), revision)
        self.assertEqual((self.root / '.git/index').read_bytes(), index)
        migration.write_text('class ChangedExample; end\n')
        self.assertNotEqual(snapshot.inputs()[0], signature)

    def test_untracked_migration_symlink_remains_unsafe(self):
        migration = self.root / 'db/migrate/20261208000000_add_example.rb'
        migration.parent.mkdir(parents=True)
        migration.symlink_to(self.root / 'app/code.rb')
        with self.assertRaises(HandoffError):
            SourceSnapshot(self.root).inputs()

    def test_edited_symlink_cannot_copy_external_data(self):
        (self.root / 'app/new.rb').symlink_to('/etc/passwd')
        with self.assertRaises(HandoffError):
            SourceSnapshot(self.root).capture(self.destination)

    def test_capture_binds_the_existing_primary_deployment_signal(self):
        signal_path = 'app/services/trusted_measurements/deployment_signal.rb'
        source = Path(__file__).resolve().parents[2] / signal_path
        target = self.root / signal_path
        target.parent.mkdir(parents=True)
        target.write_bytes(source.read_bytes())
        result = SourceSnapshot(self.root).capture(self.destination)
        self.assertEqual(result['primary_deployment_revision'], SourceSnapshot(self.root).deployment_identity())
        self.assertNotEqual(result['primary_deployment_revision'], SourceSnapshot(self.destination).deployment_identity())

    def test_oversized_source_defers_before_creating_a_worktree(self):
        with (self.root / 'app/large.rb').open('wb') as stream:
            stream.truncate(17 * 1024 ** 2)
        with self.assertRaises(HandoffError):
            SourceSnapshot(self.root).capture(self.destination)
        self.assertFalse(self.destination.exists())

    def test_untracked_operational_notes_remain_primary_only_and_are_declared(self):
        report = self.root / 'docs/auto-pick-unblock-queue-2026-11-14.md'
        report.parent.mkdir()
        report.write_text('operator working report\n')
        (self.root / 'WORKLOG.md').write_text('session notes\n')
        result = SourceSnapshot(self.root).capture(self.destination)
        self.assertEqual(set(result['excluded_operational_notes']), {'WORKLOG.md', str(report.relative_to(self.root))})
        self.assertTrue(report.exists())
        self.assertFalse((self.destination / report.relative_to(self.root)).exists())
        self.assertFalse((self.destination / 'WORKLOG.md').exists())

    def test_failed_checkout_hook_cleans_its_unadmitted_worktree(self):
        hook = self.root / '.git/hooks/post-checkout'
        hook.write_text('#!/bin/sh\nexit 1\n')
        hook.chmod(0o755)
        for pinned in (False, True):
            with self.subTest(pinned=pinned), self.assertRaises(HandoffError):
                snapshot = SourceSnapshot(self.root)
                if pinned:
                    snapshot.capture_commit(self.destination, self.git('rev-parse', 'HEAD'))
                else:
                    snapshot.capture(self.destination)
            self.assert_pinned_snapshot_was_discarded()

    def test_failed_creation_does_not_discard_a_preexisting_snapshot(self):
        snapshot = SourceSnapshot(self.root)
        result = snapshot.capture(self.destination)
        with self.assertRaises(HandoffError):
            snapshot.capture(self.destination)
        self.assertEqual(self.git('rev-parse', 'HEAD', cwd=self.destination), result['revision'])
        self.assertTrue(self.destination.exists())


if __name__ == '__main__':
    unittest.main()
