"""@spec DEVELOPMENT-ENVIRONMENT-UPDATE-023: retain live and recent editor assets."""
import contextlib
import fcntl
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

SCRIPT = Path(__file__).with_name("prune-editor-cache.py")
SPEC = importlib.util.spec_from_file_location("prune", SCRIPT)
prune = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(prune)


class CleanupSafetyTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name) / "shared"
        self.home = Path(temporary.name) / "home"
        (self.root / "extensionsCache").mkdir(parents=True)
        (self.home / "extensions").mkdir(parents=True)

    def cache(self, name, days=20):
        path = self.root / "extensionsCache" / name
        path.touch()
        os.utime(path, (time.time() - days * 86400,) * 2)
        return path

    def servers(self):
        paths = []
        for index in range(3):
            path = self.root / "bin/linux-arm64" / f"{index:040x}"
            path.mkdir(parents=True)
            os.utime(path, (time.time() - (20 - index) * 86400,) * 2)
            paths.append(path)
        return paths

    def run_prune(self, apply=False):
        with patch.object(prune, "process_references", return_value=("", False)), contextlib.redirect_stdout(io.StringIO()):
            prune.prune(self.root, self.home, apply=apply)

    def test_numeric_versions_win_over_download_timestamp(self):
        old = self.cache("vendor.extension-1.0.2", days=10)
        newer = self.cache("vendor.extension-1.0.9", days=20)
        newest = self.cache("vendor.extension-1.0.10", days=30)
        self.assertEqual(prune.candidates(self.root, self.home), [old])
        self.run_prune(apply=True)
        self.assertFalse(old.exists())
        self.assertTrue(newer.exists())
        self.assertTrue(newest.exists())

    def test_platforms_have_separate_retention(self):
        for platform in ("linux-arm64", "linux-x64"):
            self.cache(f"vendor.extension-1.0.0-{platform}")
            self.cache(f"vendor.extension-1.0.1-{platform}")
        self.assertEqual(prune.candidates(self.root, self.home), [])

    def test_vsix_download_is_protected_by_installed_directory(self):
        for version in range(3):
            self.cache(f"vendor.extension-1.0.{version}.vsix")
        (self.home / "extensions/vendor.extension-1.0.0").mkdir()
        self.assertEqual(prune.candidates(self.root, self.home), [])

    def test_preview_is_non_destructive_and_apply_is_idempotent(self):
        oldest = self.servers()[0]
        self.run_prune()
        self.assertTrue(oldest.exists())
        self.run_prune(apply=True)
        self.assertFalse(oldest.exists())
        self.run_prune(apply=True)

    def test_server_cleanup_does_not_require_an_extension_cache(self):
        oldest = self.servers()[0]
        (self.root / "extensionsCache").rmdir()
        self.run_prune(apply=True)
        self.assertFalse(oldest.exists())

    def test_linked_server_is_preserved(self):
        oldest = self.servers()[0]
        (self.home / "bin").mkdir()
        (self.home / "bin/current").symlink_to(oldest)
        self.run_prune(apply=True)
        self.assertTrue(oldest.exists())

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux /proc inspection")
    def test_actual_executable_is_protected_even_with_disguised_command_line(self):
        oldest = self.servers()[0]
        binary = oldest / "sleep"
        shutil.copy2("/bin/sleep", binary)
        os.utime(oldest, (time.time() - 20 * 86400,) * 2)
        child = subprocess.Popen(["editor-test", "30"], executable=str(binary))
        try:
            references, _ = prune.process_references()
            self.assertIn(str(binary), references)
            with contextlib.redirect_stdout(io.StringIO()):
                prune.prune(self.root, self.home, apply=True)
            self.assertTrue(binary.exists())
        finally:
            child.terminate()
            child.wait(timeout=5)

    def test_lock_contention_skips_cleanup(self):
        oldest = self.servers()[0]
        with (self.root / ".prune-editor-cache.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.run_prune(apply=True)
        self.assertTrue(oldest.exists())

    def test_symlinked_cache_and_lock_are_rejected(self):
        external = self.home / "external"
        external.mkdir()
        cache = self.root / "extensionsCache"
        cache.rmdir()
        cache.symlink_to(external)
        with self.assertRaises(RuntimeError):
            self.run_prune(apply=True)
        cache.unlink()
        cache.mkdir()
        (self.root / ".prune-editor-cache.lock").symlink_to(external / "file")
        with self.assertRaises(OSError):
            self.run_prune(apply=True)
        self.assertFalse((external / "file").exists())

    def test_directory_removal_never_traverses_child_symlinks(self):
        oldest = self.servers()[0]
        external = self.home / "valuable-data"
        external.write_text("preserve me")
        (oldest / "link").symlink_to(external)
        prune.remove_entry(oldest)
        self.assertEqual(external.read_text(), "preserve me")

    def test_replaced_candidate_is_not_deleted(self):
        candidate = self.cache("vendor.extension-1.0.0")
        expected = candidate.stat()
        candidate.write_text("fresh download")
        prune.remove_entry(candidate, expected)
        self.assertTrue(candidate.exists())

    def test_inspection_failure_aborts_without_deleting(self):
        oldest = self.servers()[0]
        with patch.object(prune, "process_references", side_effect=RuntimeError("unreadable process")), self.assertRaises(RuntimeError):
            prune.prune(self.root, self.home, apply=True)
        self.assertTrue(oldest.exists())

    def test_unreadable_maps_keeps_other_live_reference_checks(self):
        process = self.home / "123"
        process.mkdir()
        (process / "cmdline").write_bytes(b"worker")
        (process / "exe").symlink_to("/bin/sh")
        (process / "cwd").symlink_to(self.home)
        (process / "fd").mkdir()
        open_file = process / "fd/2"
        open_file.symlink_to("/vscode/vscode-server/bin/retained-server")
        original_iterdir = Path.iterdir
        original_read_text = Path.read_text

        def entries(path):
            if path == Path("/proc"):
                return iter([process])
            return original_iterdir(path)

        def read_text(path, *args, **kwargs):
            if path == process / "maps":
                raise PermissionError
            return original_read_text(path, *args, **kwargs)

        with patch.object(Path, "iterdir", entries), patch.object(Path, "read_text", read_text):
            references, mappings_unavailable = prune.process_references()

        self.assertIn("worker", references)
        self.assertIn("/vscode/vscode-server/bin/retained-server", references)
        self.assertTrue(mappings_unavailable)

    def test_unreadable_maps_prevents_deletion(self):
        oldest = self.servers()[0]
        process = self.home / "123"
        process.mkdir()
        (process / "cmdline").write_bytes(b"worker")
        (process / "exe").symlink_to("/bin/sh")
        (process / "cwd").symlink_to(self.home)
        (process / "fd").mkdir()
        original_iterdir = Path.iterdir
        original_read_text = Path.read_text

        def entries(path):
            if path == Path("/proc"):
                return iter([process])
            return original_iterdir(path)

        def read_text(path, *args, **kwargs):
            if path == process / "maps":
                raise PermissionError
            return original_read_text(path, *args, **kwargs)

        with (
            patch.object(Path, "iterdir", entries),
            patch.object(Path, "read_text", read_text),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            prune.prune(self.root, self.home, apply=True)

        self.assertTrue(oldest.exists())

    def test_restricted_process_descriptors_skip_cleanup_without_raising(self):
        oldest = self.servers()[0]
        process = self.home / "123"
        process.mkdir()
        (process / "cmdline").write_bytes(b"worker")
        (process / "maps").write_text("")
        (process / "exe").symlink_to("/bin/sh")
        (process / "cwd").symlink_to(self.home)
        (process / "fd").mkdir()
        original_iterdir = Path.iterdir

        def entries(path):
            if path == Path("/proc"):
                return iter([process])
            if path == process / "fd":
                raise PermissionError
            return original_iterdir(path)

        with patch.object(Path, "iterdir", entries), contextlib.redirect_stdout(io.StringIO()):
            prune.prune(self.root, self.home, apply=True)

        self.assertTrue(oldest.exists())

    def test_closed_descriptor_does_not_hide_other_open_files(self):
        process = self.home / "123"
        process.mkdir()
        (process / "cmdline").write_bytes(b"worker")
        (process / "maps").write_text("")
        (process / "exe").symlink_to("/bin/sh")
        (process / "cwd").symlink_to(self.home)
        (process / "fd").mkdir()
        open_file = process / "fd/2"
        open_file.symlink_to("/vscode/vscode-server/bin/retained-server")
        original = Path.iterdir

        def entries(path):
            if path == Path("/proc"):
                return iter([process])
            if path == process / "fd":
                return iter([process / "fd/closed", open_file])
            return original(path)

        with patch.object(Path, "iterdir", entries):
            references, _ = prune.process_references()
            self.assertIn("/vscode/vscode-server/bin/retained-server", references)

    def test_privileged_inspection_restores_owner_uid_and_gid_on_restricted_proc(self):
        changes = []
        with (
            patch.dict(os.environ, {"SUDO_UID": "1000"}),
            patch.object(os, "geteuid", return_value=0),
            patch.object(os, "getegid", return_value=0),
            patch.object(prune.pwd, "getpwuid", return_value=SimpleNamespace(pw_gid=1000)),
            patch.object(os, "seteuid", side_effect=lambda value: changes.append(("uid", value))),
            patch.object(os, "setegid", side_effect=lambda value: changes.append(("gid", value))),
            patch.object(Path, "iterdir", return_value=iter([Path("/proc/123")])),
            patch.object(Path, "read_bytes", side_effect=PermissionError),
        ):
            _, inspection_incomplete = prune.process_references()
        self.assertEqual(changes, [("gid", 1000), ("uid", 1000), ("uid", 0), ("gid", 0)])
        self.assertTrue(inspection_incomplete)

    def test_startup_continues_after_cleanup_failure(self):
        source = SCRIPT.with_name("devcontainer.json").read_text()
        configuration = json.loads("\n".join(
            line for line in source.splitlines() if not line.lstrip().startswith("//")))
        command = configuration["postStartCommand"]
        self.assertIn("timeout --kill-after=2s 15s", command)
        fake_bin = self.home / "fake-bin"
        fake_bin.mkdir()
        for name, body in {
            "sudo": "exit 124", "git": "exit 0", "bash": "echo startup-continued"
        }.items():
            executable = fake_bin / name
            executable.write_text("#!/bin/sh\n" + body + "\n")
            executable.chmod(0o755)
        result = subprocess.run(
            ["/bin/sh", "-c", command], cwd=self.home,
            env={**os.environ, "PATH": str(fake_bin)}, capture_output=True, check=False, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("WARNING: editor cache cleanup incomplete", result.stdout)
        self.assertIn("startup-continued", result.stdout)


class PruneEditorCacheTest(unittest.TestCase):
    def test_limits_cleanup_to_versioned_cache_and_preserves_installed_versions(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "shared"
            home = Path(directory) / "home"
            cache = root / "extensionsCache"
            cache.mkdir(parents=True)
            (home / "extensions").mkdir(parents=True)
            for index in range(5):
                entry = cache / f"vendor.extension-1.0.{index}"
                entry.touch()
                os.utime(entry, (time.time() - (20 - index) * 86400,) * 2)
            (cache / "unknown-file").touch()
            (home / "extensions" / "vendor.extension-1.0.0").mkdir()
            (cache / "vendor.extension-1.0.1").unlink()
            (cache / "vendor.extension-1.0.1").symlink_to("/does-not-exist")
            self.assertEqual(prune.candidates(root, home), [cache / "vendor.extension-1.0.2"])

    def test_retains_recent_newest_linked_and_live_assets(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            entries = []
            for index in range(6):
                entry = root / str(index)
                entry.mkdir()
                os.utime(entry, (time.time() - (20 - index) * 86400,) * 2)
                entries.append(entry)
            candidates = prune.obsolete(entries, {entries[0], entries[1]}, time.time())
            self.assertEqual(set(candidates), {entries[2], entries[3]})
            os.utime(entries[2], None)
            self.assertNotIn(entries[2], prune.obsolete(entries, set(), time.time()))
            link = root / "link"
            link.symlink_to(entries[2], target_is_directory=True)
            self.assertEqual(prune.obsolete([link], set(), time.time()), [])


if __name__ == "__main__":
    unittest.main()
