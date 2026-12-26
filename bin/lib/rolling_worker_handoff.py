"""Compatibility for the Python generation and executor managers.

@spec TEMPORAL-ORCHESTRATION-028
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import time

from worker_admission import AdmissionError, process_identity, write_json


class HandoffError(RuntimeError):
    """The requested handoff cannot be proved safe."""


def read_json(path, *, expected_inode=None, limit=65536):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, 'rb') as stream:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077 or info.st_size > limit:
            raise HandoffError('metadata must be a private regular file owned by this user')
        if expected_inode is not None and (info.st_dev, info.st_ino) != tuple(expected_inode):
            raise HandoffError('admission or pool file identity changed')
        value = json.loads(stream.read(limit + 1))
    if not isinstance(value, dict):
        raise HandoffError('invalid handoff metadata')
    return value


def inspect_process(pid):
    try:
        stat_text = (Path('/proc') / str(pid) / 'stat').read_text()
        if stat_text[stat_text.rindex(')') + 2:].split()[0] == 'Z':
            return None
        return process_identity(pid)
    except FileNotFoundError:
        return None


def source_check(snapshot, *, deadline=None):
    root = snapshot['workspace']
    env = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
    def git(*args):
        timeout = 5 if deadline is None else min(5, deadline - time.monotonic())
        if timeout <= 0:
            raise HandoffError('observation budget expired before source validation')
        result = subprocess.run(['git', '-C', root, *args], env=env, capture_output=True, timeout=timeout, check=True)
        return result.stdout.decode().strip()
    clean_identity = 'development:' + snapshot['revision'] + ':' + hashlib.sha256(b'').hexdigest()
    if snapshot.get('deployment_revision') != clean_identity or git('rev-parse', 'HEAD') != snapshot['revision'] or git('status', '--porcelain', '--untracked-files=normal'):
        raise HandoffError('replacement source must remain a clean, fixed revision')


def service_check(old, new):
    identities = [snapshot.get('service_identity') for snapshot in (*old.values(), *new.values())]
    if not identities[0] or any(value != identities[0] for value in identities):
        raise HandoffError('workers do not share operating databases and Temporal queues')


def cohort_check(snapshots):
    expected = {snapshot['pid'] for snapshot in snapshots}
    workspaces = {snapshot['workspace'] for snapshot in snapshots}
    from worker_admission_cohort import process_record
    for path in Path('/proc').iterdir():
        if not path.name.isdigit():
            continue
        try:
            record = process_record(Path('/proc'), int(path.name))
        except (FileNotFoundError, ProcessLookupError):
            # A process can exit after /proc yields its PID but before its
            # metadata is read. It cannot be an uncovered live worker.
            continue
        if record.get('worker_roles') and record.get('workspace') in workspaces and int(path.name) not in expected:
            raise HandoffError('source generation has an uncovered worker process')


def stop_process(snapshot):
    # Bind the signal to the process instance rather than a reusable PID.
    descriptor = os.pidfd_open(snapshot['pid'])
    try:
        if inspect_process(snapshot['pid']) != {'start_ticks': snapshot['process_start_ticks'], 'workspace': snapshot['workspace']}:
            raise HandoffError('worker instance changed before retirement')
        signal.pidfd_send_signal(descriptor, signal.SIGTERM)
    finally:
        os.close(descriptor)


class Handoff:
    inspect_process = staticmethod(inspect_process)

    def __init__(self, directory, old_paths, new_paths, *, compatible_workflows=False):
        self.compatible_workflows = compatible_workflows
        self.directory = Path(directory).absolute()
        self.old_paths = {role: Path(path).absolute() for role, path in old_paths.items()}
        self.new_paths = {role: Path(path).absolute() for role, path in new_paths.items()}
        self.journal = self.directory / 'handoff.json'

    def snapshot(self, paths):
        try:
            result = subprocess.run(["ruby", str(Path(__file__).with_suffix(".rb"))],
                                    input=json.dumps({role: str(path) for role, path in paths.items()}),
                                    text=True, capture_output=True, check=False)
            if result.returncode:
                raise HandoffError(result.stderr.strip() or "worker snapshot unavailable")
            return json.loads(result.stdout)
        except (OSError, ValueError) as error:
            raise HandoffError("worker snapshot unavailable") from error

    def live(self, value):
        try:
            actual = self.inspect_process(value['pid'])
        except AdmissionError:
            # An exiting process can lose cmdline before becoming a zombie.
            # Unknown visibility is still alive, never authorization to stop.
            return True
        if actual is None:
            return False
        if actual != {'start_ticks': value['process_start_ticks'], 'workspace': value['workspace']}:
            raise HandoffError('worker PID was reused or its source changed')
        return True

    def requests(self, paths, generation):
        for path in paths.values():
            request = Path(str(path) + '.admission.request')
            if request.exists() or request.is_symlink():
                if read_json(request).get('generation') != generation:
                    raise HandoffError('another controller owns an admission request')

    def fence(self, paths, generation):
        for path in paths.values():
            request = Path(str(path) + '.admission.request')
            if request.exists():
                if read_json(request).get('generation') != generation:
                    raise HandoffError('another controller owns an admission request')
                continue
            descriptor = os.open(request, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(descriptor, 'w') as stream:
                json.dump({'generation': generation, 'kind': 'rolling'}, stream)
                stream.flush()
                os.fsync(stream.fileno())

    def unfence(self, paths, generation):
        self.requests(paths, generation)
        for path in paths.values():
            request = Path(str(path) + '.admission.request')
            if request.exists():
                request.unlink()

    def standby(self, snapshots):
        for role, path in self.new_paths.items():
            value = read_json(Path(str(path) + '.admission.request'))
            if value.get('kind') != 'standby' or value.get('boot_id') != snapshots[role]['boot_id']:
                raise HandoffError('replacement must be booted in its own standby generation')

    def new_requests(self, state, release=False, fence=False):
        for role, path in self.new_paths.items():
            request = Path(str(path) + '.admission.request')
            if request.exists() or request.is_symlink():
                value = read_json(request)
                standby = value.get('kind') == 'standby' and value.get('boot_id') == state['new'][role]['boot_id']
                if not standby and value.get('generation') != state['generation']:
                    raise HandoffError('another controller owns replacement admission')
            if release:
                request.unlink(missing_ok=True)
            elif fence:
                write_json(request, {'generation': state['generation'], 'kind': 'rolling'})

    def run(self, timeout, rollback=False):
        if self.compatible_workflows is not True:
            raise HandoffError("operator confirmation of workflow compatibility is required")
        arguments = ["ruby", str(Path(__file__).resolve().parents[1] / "dev-roll-workers"),
                     "--state-directory", str(self.directory), "--timeout", str(timeout), "--compatible-workflows"]
        for name, paths in (("old", self.old_paths), ("new", self.new_paths)):
            directory = paths["agent"].parent
            if paths != {role: directory / ("paid-worker-ready-temporal_worker-" + role) for role in ("poll", "agent")}:
                raise HandoffError("invalid readiness paths")
            arguments.extend(["--" + name + "-readiness-directory", str(directory)])
        if rollback:
            arguments.append("--rollback")
        try:
            result = subprocess.run(arguments, capture_output=True, text=True, check=False)
            if result.returncode not in (0, 2):
                raise HandoffError(json.loads(result.stderr)["reason"])
            return json.loads(result.stdout)["status"]
        except (OSError, ValueError, KeyError) as error:
            raise HandoffError("rolling handoff unavailable") from error

    @staticmethod
    def lock(path):
        descriptor = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        stream = os.fdopen(descriptor, 'r+')
        if not stat.S_ISREG(os.fstat(descriptor).st_mode):
            stream.close()
            raise HandoffError('invalid control lock')
        try:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BaseException:
            stream.close()
            raise
        return stream

    def pool_owner(self, state, release=False):
        path = Path(state['old']['agent']['slot_pool']['directory']) / 'rolling-handoff.json'
        expected = {'generation': state['generation'], 'journal': str(self.journal.resolve())}
        if path.exists() or path.is_symlink():
            if read_json(path) != expected:
                raise HandoffError('another handoff is pending; finish its recorded journal before starting another')
            if release:
                path.unlink()
        elif not release:
            write_json(path, expected)
