"""Freeze local source without changing the primary checkout.

@spec DEVELOPMENT-ENVIRONMENT-UPDATE-010
"""
from contextlib import contextmanager
import hashlib
import os
import re
from pathlib import Path
import stat
import subprocess
import uuid

from rolling_worker_handoff import HandoffError


class SourceSnapshot:
    @staticmethod
    def operational_note(name):
        return name in ('WORKLOG.md', 'in_progress_sessions.md') or Path(name).match('docs/auto-pick-unblock-queue-*.md')

    def __init__(self, root):
        self.root = Path(root).resolve(strict=True)
        self.environment = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
        self.environment['GIT_OPTIONAL_LOCKS'] = '0'

    def git(self, *args, cwd=None):
        result = subprocess.run(['git', '-C', str(cwd or self.root), *args], env=self.environment,
                                capture_output=True, timeout=120, check=False)
        if result.returncode:
            raise HandoffError('local snapshot Git operation failed: ' + args[0] +
                               '; checkout: ' + str(cwd or self.root))
        return result.stdout

    def inputs(self):
        if self.git('diff', '--name-only', '--diff-filter=U'):
            raise HandoffError('resolve primary conflicts before taking a snapshot')
        changed = set(self.git('diff', '--name-only', '-z', 'HEAD').split(b'\0'))
        untracked = set(self.git('ls-files', '--others', '--exclude-standard', '-z').split(b'\0'))
        names = sorted(os.fsdecode(name) for name in changed | untracked if name)
        if len(names) > 2048 or sum(len(os.fsencode(name)) + 1 for name in names) > 16384:
            raise HandoffError('local snapshot exceeds the file bound')
        files = {}
        total = 0
        for name in names:
            path = Path(name)
            secret_directory = any(part in ('.git', '.ssh', '.aws', '.codex', '.claude') or part.startswith('.env') for part in path.parts)
            plaintext_credentials = name.startswith('config/credentials/') and path.suffix != '.enc'
            unsafe_name = '\n' in name or '\r' in name or path.is_absolute() or '..' in path.parts
            secret_file = path.suffix.lower() in ('.key', '.pem', '.p12', '.pfx')
            if unsafe_name or secret_directory or plaintext_credentials or secret_file:
                raise HandoffError('unsafe local snapshot path')
            if os.fsencode(name) in untracked and not self.operational_note(name) and path.parts[0] not in ('app', 'bin', 'lib', 'config', 'db', 'docs', 'spec', '.github', '.agents', '.devcontainer'):
                raise HandoffError('untracked file is outside local source directories')
            source = self.root / path
            if any(part.is_symlink() for part in [source, *source.parents] if part != self.root and self.root in part.parents):
                raise HandoffError('local snapshot cannot capture symlink edits')
            if not source.exists():
                files[name] = None
                continue
            info = source.stat()
            if not stat.S_ISREG(info.st_mode) or info.st_size > 16 * 1024 ** 2:
                raise HandoffError('unsupported local snapshot file')
            with source.open('rb') as stream:
                content = stream.read(16 * 1024 ** 2 + 1)
            if len(content) > 16 * 1024 ** 2:
                raise HandoffError('unsupported local snapshot file')
            total += len(content)
            if total > 64 * 1024 ** 2:
                raise HandoffError('local snapshot exceeds the byte bound')
            files[name] = (stat.S_IMODE(info.st_mode), content)
        digest = hashlib.sha256(self.git('rev-parse', 'HEAD') + self.git('ls-files', '--stage', '-z'))
        for name, value in files.items():
            digest.update(os.fsencode(name) + b'\0')
            if value is None:
                digest.update(b'deleted\0')
            else:
                digest.update(str(value[0]).encode() + b'\0' + hashlib.sha256(value[1]).digest())
        return digest.hexdigest(), files

    def capture(self, destination):
        destination = Path(destination)
        before, files = self.inputs()
        primary_identity = self.deployment_identity()
        untracked = {os.fsdecode(name) for name in self.git('ls-files', '--others', '--exclude-standard', '-z').split(b'\0') if name}
        excluded = [name for name in files if name in untracked and self.operational_note(name)]
        files = {name: value for name, value in files.items() if name not in excluded}
        revision = self.git('rev-parse', 'HEAD').decode().strip()
        destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with self.capture_worktree(destination, revision):
            for name, value in files.items():
                target = destination / name
                if any(part.is_symlink() for part in [target, *target.parents] if part != destination and destination in part.parents):
                    raise HandoffError('snapshot destination crosses a symlink')
                if value is None:
                    target.unlink(missing_ok=True)
                else:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(value[1])
                    target.chmod(value[0])
            if files:
                self.git('add', '--', *files, cwd=destination)
                self.git('commit', '-m', 'chore(dev): freeze local worker source', cwd=destination)
            if self.inputs()[0] != before or self.deployment_identity() != primary_identity:
                raise HandoffError('primary source changed during snapshot capture')
            if self.git('status', '--porcelain', '--untracked-files=normal', cwd=destination):
                raise HandoffError('snapshot hooks left a changed source tree')
            return {'revision': self.git('rev-parse', 'HEAD', cwd=destination).decode().strip(),
                    'primary_revision': revision, 'primary_signature': before,
                    'primary_deployment_revision': primary_identity, 'files': list(files), 'excluded_operational_notes': excluded}

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def capture_commit(self, destination, revision):
        if not re.fullmatch(r'[0-9a-f]{40}', revision):
            raise HandoffError('snapshot revision must be a full commit SHA')
        resolved = self.git('rev-parse', '--verify', revision + '^{commit}').decode().strip()
        if resolved != revision:
            raise HandoffError('snapshot revision must identify a commit')
        before, files = self.inputs()
        primary_identity = self.deployment_identity()
        primary_revision = self.git('rev-parse', 'HEAD').decode().strip()
        destination = Path(destination)
        destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with self.capture_worktree(destination, revision):
            if self.inputs()[0] != before or self.deployment_identity() != primary_identity:
                raise HandoffError('primary source changed during snapshot capture')
            if self.git('rev-parse', 'HEAD', cwd=destination).decode().strip() != revision or self.git('status', '--porcelain', '--untracked-files=normal', cwd=destination):
                raise HandoffError('pinned snapshot source changed during checkout')
            return {'revision': revision, 'capture_mode': 'commit',
                    'primary_revision': primary_revision, 'primary_signature': before,
                    'primary_deployment_revision': None, 'observed_primary_deployment_revision': primary_identity,
                    'files': [], 'excluded_primary_changes': list(files)}

    @contextmanager
    def capture_worktree(self, destination, revision):
        branch = 'paid/local-snapshot/' + uuid.uuid4().hex
        try:
            self.git('worktree', 'add', '-b', branch, str(destination), revision)
            yield
        except Exception:
            # Only this capture's branch is disposable, including failed checkout hooks.
            if destination.exists() and self.git('branch', '--show-current', cwd=destination).decode().strip() == branch:
                self.discard(destination, force=True)
            raise

    def discard(self, destination, force=False):
        destination = Path(destination)
        branch = self.git('branch', '--show-current', cwd=destination).decode().strip()
        if not branch.startswith('paid/local-snapshot/'):
            raise HandoffError('refusing to discard a non-snapshot worktree')
        remove_arguments = ('worktree', 'remove', '--force', str(destination)) if force else ('worktree', 'remove', str(destination))
        self.git(*remove_arguments)
        self.git('branch', '-D', branch)

    def deployment_identity(self):
        signal = self.root / 'app/services/trusted_measurements/deployment_signal.rb'
        if not signal.is_file():
            return None
        environment = {key: value for key, value in self.environment.items()
                       if not key.startswith('BUNDLE') and key not in ('RUBYOPT', 'RUBYLIB', 'RUBYGEMS_GEMDEPS')}
        result = subprocess.run(['ruby', '-r', str(signal), '-e',
                                 'print TrustedMeasurements::DeploymentSignal.current(root: ARGV.fetch(0), environment: "development")',
                                 str(self.root)], env=environment, capture_output=True, timeout=30, check=False)
        if result.returncode or not result.stdout:
            raise HandoffError('primary deployment identity is unavailable')
        return result.stdout.decode()
