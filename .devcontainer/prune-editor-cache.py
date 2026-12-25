"""Prune old editor downloads and servers; dry-run unless --apply is supplied."""
# @spec DEVELOPMENT-ENVIRONMENT-UPDATE-023
import argparse
import fcntl
import os
import pwd
import re
import shutil
import stat
import time
from collections import defaultdict
from pathlib import Path


def obsolete(entries, protected, now, min_age_days=7, versions=None):
    versions = versions or {}
    entries = sorted(
        (path for path in entries if not path.is_symlink()),
        key=lambda path: versions.get(path, (path.stat().st_mtime,)), reverse=True,
    )
    return [path for path in entries[2:]
            if path.resolve() not in protected
            and now - path.stat().st_mtime > min_age_days * 86400]


def process_references():
    references = []
    inspection_incomplete = False
    original_uid = os.geteuid()
    original_gid = os.getegid()
    owner_uid = int(os.environ.get("SUDO_UID", os.getuid()))
    try:
        # Container root lacks ptrace access to editor processes. Inspect them as
        # their owner, then restore privileges for root-owned cache deletion.
        if original_uid == 0:
            os.setegid(pwd.getpwuid(owner_uid).pw_gid)
            os.seteuid(owner_uid)
        for process in Path("/proc").iterdir():
            if not process.name.isdigit():
                continue
            try:
                references.append((process / "cmdline").read_bytes().decode(errors="replace"))
                if process.stat().st_uid == owner_uid:
                    try:
                        references.append((process / "maps").read_text())
                    except PermissionError:
                        inspection_incomplete = True
                    links = [process / "exe", process / "cwd"]
                    try:
                        links.extend((process / "fd").iterdir())
                    except PermissionError:
                        inspection_incomplete = True
                    for link in links:
                        try:
                            references.append(os.readlink(link))
                        except FileNotFoundError:
                            continue  # Descriptors can close during inspection.
            except (FileNotFoundError, ProcessLookupError):
                continue
            except PermissionError:
                inspection_incomplete = True
    finally:
        if original_uid == 0:
            os.seteuid(original_uid)
            os.setegid(original_gid)
    return "\n".join(references), inspection_incomplete


def protected_paths(home):
    protected = set()
    for directory in (home / "bin", home / "extensions"):
        if directory.is_dir():
            protected.update(path.resolve() for path in directory.iterdir())
    return protected


def candidates(root, home, min_age_days=7):
    protected = protected_paths(home)
    groups = defaultdict(list)
    versions = {}
    cache = root / "extensionsCache"
    for path in cache.iterdir() if cache.is_dir() else []:
        # Only versioned download filenames; unknown/temporary entries stay intact.
        match = re.fullmatch(
            r"([a-z0-9][a-z0-9._-]*\.[a-z0-9._-]+)-(\d+\.\d+\.\d+)"
            r"(-(linux|alpine|darwin|win32|web)(-[a-z0-9]+)*)?(\.vsix)?",
            path.name, re.IGNORECASE,
        )
        if match and path.is_file():
            groups["extension:" + match[1].lower() + (match[3] or "")].append(path)
            versions[path] = tuple(int(part) for part in match[2].split("."))
            if (home / "extensions" / path.name.removesuffix(".vsix")).exists():
                protected.add(path.resolve())
    server_root = root / "bin"
    if server_root.is_dir():
        for architecture in server_root.iterdir():
            if architecture.is_dir() and not architecture.is_symlink():
                groups["server:" + architecture.name].extend(
                    path for path in architecture.iterdir()
                    if re.fullmatch(r"[0-9a-f]{40}", path.name) and path.is_dir())
    return [path for entries in groups.values()
            for path in obsolete(entries, protected, time.time(), min_age_days, versions)]


def remove_entry(path, expected=None):
    # Pin the parent and use Python's fd-based, symlink-resistant tree removal.
    parent_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        current = os.stat(path.name, dir_fd=parent_fd, follow_symlinks=False)
        if expected is not None and (current.st_dev, current.st_ino, current.st_mtime_ns) != (
            expected.st_dev, expected.st_ino, expected.st_mtime_ns
        ):
            return
        mode = current.st_mode
        if stat.S_ISDIR(mode):
            if not shutil.rmtree.avoids_symlink_attacks:
                raise RuntimeError("Symlink-resistant directory removal is unavailable")
            shutil.rmtree(path.name, dir_fd=parent_fd)
        elif stat.S_ISREG(mode):
            os.unlink(path.name, dir_fd=parent_fd)
    finally:
        os.close(parent_fd)


def prune(root, home, apply=False, min_age_days=7):
    if not root.exists():
        return
    for directory in (root, root / "extensionsCache", root / "bin"):
        if directory.is_symlink() or directory.resolve() != directory:
            raise RuntimeError(f"Refusing redirected cleanup directory: {directory}")
    lock_fd = os.open(root / ".prune-editor-cache.lock", os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(lock_fd, "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("Editor cleanup already running; skipped")
            return
        for path in candidates(root, home, min_age_days):
            try:
                expected = path.lstat()
            except FileNotFoundError:
                continue
            references, inspection_incomplete = process_references()
            if inspection_incomplete:
                print("Editor cleanup skipped; a process could not be completely inspected")
                return
            if path.is_symlink() or path.resolve() in protected_paths(home):
                continue
            if not path.exists() or time.time() - path.stat().st_mtime <= min_age_days * 86400:
                continue
            if (home / "extensions" / path.name.removesuffix(".vsix")).exists():
                continue
            if path.name in references:
                continue
            print(f"{'Removing' if apply else 'Would remove'} {path}", flush=True)
            if apply:
                try:
                    remove_entry(path, expected)
                except FileNotFoundError:
                    pass  # Another editor cleanup may already have removed it.


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true")
    parser.add_argument("--min-age-days", type=int, default=7)
    args = parser.parse_args()
    if args.min_age_days < 0:
        parser.error("--min-age-days must be nonnegative")
    root = Path("/vscode/vscode-server")
    owner = pwd.getpwuid(int(os.environ.get("SUDO_UID", os.getuid())))
    home = Path(owner.pw_dir) / ".vscode-server"
    prune(root, home, args.apply, args.min_age_days)


if __name__ == "__main__":
    main()
