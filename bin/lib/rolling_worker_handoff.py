"""Rolling Temporal handoff with gate-bound SDK permit quiescence.

@spec TEMPORAL-ORCHESTRATION-028
"""
import argparse
import fcntl
import hashlib
import json
import math
import os
import re
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid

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


def file_identity(path, expected):
    if not isinstance(expected, (list, tuple)) or len(expected) != 2 or any(type(value) is not int or value < 0 for value in expected):
        raise HandoffError('file identity is malformed')
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077 or (info.st_dev, info.st_ino) != tuple(expected):
            raise HandoffError('admission or pool file identity changed')
    finally:
        os.close(descriptor)


def pool_check(pool, role, profile):
    directory = Path(pool['directory'])
    nonsticky = max(int(profile['workflow_task_polls'] * .2), 1)
    counts = {'workflow': profile['workflow_slots'], 'activity': profile['activity_slots'],
              'local': profile['local_activity_slots'], 'workflow-nonsticky-poll': nonsticky,
              'workflow-sticky-poll': max(profile['workflow_task_polls'] - nonsticky, 1),
              'activity-poll': profile['activity_task_polls']}
    identities = pool.get('identities', {})
    if not isinstance(identities, dict) or not isinstance(identities.get(role), dict):
        raise HandoffError('shared pool identity is malformed')
    identities = identities[role]
    if set(identities) != set(counts):
        raise HandoffError('shared pool configuration identities are incomplete')
    for name, count in counts.items():
        identity = identities[name]
        if not isinstance(identity, dict) or any(type(identity.get(key)) is not int or identity[key] < 0 for key in ('device', 'inode')):
            raise HandoffError('shared pool configuration identity is malformed')
        value = read_json(directory / (role + '-' + name + '.capacity'),
                          expected_inode=(identity['device'], identity['inode']), limit=1048576)
        if value.get('id') != identity.get('id') or value.get('capacity') != count:
            raise HandoffError('shared pool configuration changed')
        leases = value.get('leases')
        if not isinstance(leases, list) or len(leases) != count:
            raise HandoffError('shared pool lease manifest is incomplete')
        for index, expected in enumerate(leases):
            file_identity(directory / (role + '-' + name + '-' + str(index) + '.lock'), expected)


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


def descriptor_locks(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, 'rb') as stream:
        raw = stream.read(65537)
    if len(raw) > 65536 or not raw.endswith(b'\n'):
        raise HandoffError('kernel descriptor record is incomplete')
    try:
        lines = raw.decode('ascii').splitlines()
        fields = dict(line.split(':', 1) for line in lines if line.split(':', 1)[0] in ('pos', 'flags', 'mnt_id', 'ino'))
        for key in ('pos', 'mnt_id', 'ino'):
            int(fields[key])
        int(fields['flags'], 8)
        result = []
        for line in lines:
            if not line.startswith('lock:'):
                continue
            parts = line.split()[1:]
            if len(parts) != 8 or not re.fullmatch(r'\d+:', parts[0]):
                raise ValueError('invalid lock record')
            identity = parts[5].split(':')
            if len(identity) != 3 or parts[1] not in ('FLOCK', 'POSIX', 'OFDLCK', 'ACCESS', 'LEASE', 'DELEG'):
                raise ValueError('unknown kernel lock')
            device = os.makedev(int(identity[0], 16), int(identity[1], 16))
            inode = int(identity[2])
            owner = int(parts[4])
            if parts[1] == 'FLOCK' and (parts[2] != 'ADVISORY' or parts[3] not in ('READ', 'WRITE') or parts[6:] != ['0', 'EOF'] or inode != int(fields['ino'])):
                raise ValueError('invalid flock record')
            result.append({'kind': parts[1], 'mode': parts[3], 'pid': owner, 'device': device, 'inode': inode})
        return result
    except (ValueError, KeyError, UnicodeError, OverflowError) as error:
        raise HandoffError('kernel descriptor record is malformed') from error


def descriptor_inventory(process):
    entries = tuple((process / 'fdinfo').iterdir())
    if not entries or any(not path.name.isascii() or not path.name.isdecimal() for path in entries):
        raise HandoffError('kernel descriptor inventory is unavailable')
    return tuple(sorted(entries, key=lambda path: int(path.name)))


def kernel_gate_quiescent(snapshot, *, deadline):
    """Fenced permits retain their File and shared flock until SDK release."""
    try:
        process = Path('/proc') / str(snapshot['pid'])
        for namespace in ('pid', 'mnt'):
            actual = (process / 'ns' / namespace).stat()
            expected_namespace = (Path('/proc/self/ns') / namespace).stat()
            if (actual.st_dev, actual.st_ino) != (expected_namespace.st_dev, expected_namespace.st_ino):
                raise HandoffError('kernel lock namespace differs')
        with tempfile.TemporaryFile() as control:
            fcntl.flock(control, fcntl.LOCK_SH | fcntl.LOCK_NB)
            identity = os.fstat(control.fileno())
            expected = {'kind': 'FLOCK', 'mode': 'READ', 'pid': os.getpid(), 'device': identity.st_dev, 'inode': identity.st_ino}
            if descriptor_locks(Path('/proc/self/fdinfo') / str(control.fileno())) != [expected]:
                raise HandoffError('kernel shared-lock control is not visible')
            stable_entries = None
            while True:
                if time.monotonic() >= deadline:
                    raise HandoffError('kernel lock observation budget expired')
                entries = descriptor_inventory(process)
                complete = True
                for path in entries:
                    if time.monotonic() >= deadline:
                        raise HandoffError('kernel lock observation budget expired')
                    try:
                        locks = descriptor_locks(path)
                    except FileNotFoundError:
                        # A closed permit is released; observe the changed set again.
                        complete = False
                        break
                    if any(lock['kind'] == 'FLOCK' and lock['mode'] == 'READ' for lock in locks):
                        return False
                if complete and descriptor_inventory(process) == entries:
                    if stable_entries == entries:
                        return True
                    stable_entries = entries
                else:
                    stable_entries = None
                    time.sleep(.02)
    except OSError as error:
        raise HandoffError('kernel lock visibility is unavailable') from error


class Handoff:
    def __init__(self, directory, old_paths, new_paths, *, compatible_workflows=False, inspect_process=inspect_process,
                 check_source=source_check, check_services=service_check,
                 check_cohort=cohort_check, stop_process=stop_process,
                 check_gate_quiescence=kernel_gate_quiescent):
        self.compatible_workflows = compatible_workflows
        self.directory = Path(directory).absolute()
        self.old_paths = {role: Path(path).absolute() for role, path in old_paths.items()}
        self.new_paths = {role: Path(path).absolute() for role, path in new_paths.items()}
        self.inspect_process = inspect_process
        self.check_source = check_source
        self.check_services = check_services
        self.check_cohort = check_cohort
        self.stop_process = stop_process
        self.check_gate_quiescence = check_gate_quiescence
        self.journal = self.directory / 'handoff.json'

    def snapshot(self, paths):
        result = {}
        if set(paths) != {'poll', 'agent'}:
            raise HandoffError('both poll and agent roles are required')
        for role, path in paths.items():
            marker = read_json(path)
            value = marker.get('admission', {})
            if not isinstance(value, dict):
                raise HandoffError('worker admission metadata is malformed')
            pool = value.get('slot_pool', {})
            if not isinstance(pool, dict):
                raise HandoffError('worker slot pool metadata is malformed')
            if type(value.get('protocol')) is not int or value.get('protocol') != 1 or value.get('scope') != 'paid-workflow-and-remote-activity' or type(pool.get('protocol')) is not int or pool.get('protocol') != 2:
                raise HandoffError('legacy worker requires a one-time drained upgrade before rolling')
            if marker.get('pid') != value.get('pid') or marker.get('revision') != value.get('revision'):
                raise HandoffError('readiness and worker identity disagree')
            fields = {'workflow_slots', 'activity_slots', 'local_activity_slots', 'workflow_task_polls', 'activity_task_polls'}
            profiles = value.get('profiles', {})
            if not isinstance(profiles, dict):
                raise HandoffError('worker slot profile is malformed')
            profile = profiles.get(role, {})
            if not isinstance(profile, dict) or set(profile) != fields or any(type(count) is not int or count <= 0 for count in profile.values()):
                raise HandoffError('worker slot profile is incomplete')
            if not re.fullmatch('[0-9a-f]{40}', str(value.get('revision', ''))) or not re.fullmatch('[0-9a-f]{64}', str(value.get('service_identity', ''))) or not value.get('deployment_revision'):
                raise HandoffError('worker source or service identity is incomplete')
            try:
                uuid.UUID(value['boot_id'])
            except (ValueError, KeyError, TypeError) as error:
                raise HandoffError('invalid worker boot identity') from error
            if any(type(value.get(key)) is not int or value[key] <= 0 for key in ('pid', 'process_start_ticks')):
                raise HandoffError('invalid worker process identity')
            directory = Path(pool.get('directory', '')).resolve(strict=True)
            info = directory.stat()
            if str(directory) != pool['directory'] or not directory.is_dir() or info.st_uid != os.getuid() or info.st_mode & 0o022:
                raise HandoffError('unsafe shared pool directory')
            gate = value.get('admission_gate', {})
            if not isinstance(gate, dict):
                raise HandoffError('worker admission gate is malformed')
            if gate.get('readiness_file') != str(path.parent.resolve() / path.name):
                raise HandoffError('readiness path is not the worker admission gate')
            file_identity(Path(str(path) + '.admission.lock'), (gate.get('device'), gate.get('inode')))
            pool_check(pool, role, profile)
            self.verify_process(value)
            result[role] = value
        return result

    def verify_process(self, value):
        actual = self.inspect_process(value['pid'])
        if actual != {'start_ticks': value['process_start_ticks'], 'workspace': value['workspace']}:
            raise HandoffError('worker process identity changed')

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

    def save(self, state, phase):
        state['phase'] = phase
        write_json(self.journal, state)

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
        if not math.isfinite(timeout) or timeout <= 0 or timeout > 120:
            raise HandoffError('handoff observation timeout must be within 0..120 seconds')
        if len(set((*self.old_paths.values(), *self.new_paths.values()))) != 4:
            raise HandoffError('generations need distinct readiness paths')
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = self.directory.stat()
        if info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise HandoffError('state directory must be private and owned by this user')
        with self.lock(self.directory / 'controller.lock'):
            return self.advance(time.monotonic() + timeout, rollback)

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

    def advance(self, deadline, rollback):
        if self.journal.exists():
            state = read_json(self.journal)
            if state.get('phase') not in ('draining', 'retiring', 'rollback_draining', 'rollback_retiring', 'complete', 'rolled_back') or state.get('compatible_workflows') is not True:
                raise HandoffError('handoff journal phase or compatibility decision is invalid')
            if state['paths'] != self.path_record():
                raise HandoffError('journal belongs to another handoff')
            if state['phase'] in ('complete', 'rolled_back'):
                if rollback and state['phase'] == 'complete':
                    raise HandoffError('retired workers require a new reverse rolling update')
                victims = state['old'] if state['phase'] == 'complete' else state['new']
                if any(self.live(snapshot) for snapshot in victims.values()):
                    raise HandoffError('completed journal still has a live original process')
                survivor = state['new'] if state['phase'] == 'complete' else state['old']
                paths = self.new_paths if state['phase'] == 'complete' else self.old_paths
                if self.snapshot(paths) != survivor:
                    raise HandoffError('completed handoff survivor is no longer current')
                for snapshot in survivor.values():
                    self.check_source(snapshot, deadline=deadline)
                with self.lock(Path(state['old']['agent']['slot_pool']['directory']) / 'rolling-controller.lock'):
                    self.pool_owner(state, release=True)
                return state['phase']
        else:
            if rollback:
                raise HandoffError('no handoff to roll back')
            old, new = self.snapshot(self.old_paths), self.snapshot(self.new_paths)
            if {s['workspace'] for s in old.values()} & {s['workspace'] for s in new.values()}:
                raise HandoffError('replacement must use a separate immutable checkout')
            self.check_services(old, new)
            self.check_cohort([*old.values(), *new.values()])
            for role in old:
                if old[role]['slot_pool'] != new[role]['slot_pool'] or old[role]['profiles'][role] != new[role]['profiles'][role]:
                    raise HandoffError('generations must share identical slot budgets and pool identity')
            if len({s['slot_pool']['directory'] for s in (*old.values(), *new.values())}) != 1:
                raise HandoffError('both roles must use one shared pool directory')
            for snapshot in (*old.values(), *new.values()):
                self.check_source(snapshot, deadline=deadline)
            state = {'generation': str(uuid.uuid4()), 'paths': self.path_record(), 'old': old, 'new': new, 'compatible_workflows': True}
            self.requests(self.old_paths, state['generation'])
            self.standby(new)
            self.save(state, 'draining')
        with self.lock(Path(state['old']['agent']['slot_pool']['directory']) / 'rolling-controller.lock'):
            self.pool_owner(state)
            try:
                result = self.transfer(state, deadline, rollback)
                if result in ('complete', 'rolled_back'):
                    self.pool_owner(state, release=True)
                return result
            except (HandoffError, AdmissionError, OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
                # Do not mutate another handoff's replacement on a conflicting journal.
                owned = all(Path(str(path) + '.admission.request').exists() and
                            read_json(Path(str(path) + '.admission.request')).get('generation') == state['generation']
                            for path in self.old_paths.values())
                if owned:
                    self.new_requests(state, fence=True)
                raise

    def path_record(self):
        return {'old': {role: str(path) for role, path in self.old_paths.items()},
                'new': {role: str(path) for role, path in self.new_paths.items()}}

    def transfer(self, state, deadline, rollback):
        if state['phase'] in ('rollback_draining', 'rollback_retiring'):
            rollback = True
        if rollback and state['phase'] == 'retiring':
            raise HandoffError('retirement began; finish it before a reverse rolling update')
        generation = state['generation']
        self.requests(self.old_paths, generation)
        self.new_requests(state)
        self.check_cohort([*state['old'].values(), *state['new'].values()])
        # Surviving generations must still be exactly those admitted at start.
        survivor_paths = self.old_paths if rollback else self.new_paths
        survivor = state['old'] if rollback else state['new']
        if self.snapshot(survivor_paths) != survivor:
            raise HandoffError('surviving generation was replaced')
        for snapshot in survivor.values():
            self.check_source(snapshot, deadline=deadline)
        if rollback and state['phase'] not in ('rollback_draining', 'rollback_retiring'):
            self.new_requests(state, fence=True)
            self.save(state, 'rollback_draining')
        self.fence(self.old_paths, generation)
        victim_paths = self.new_paths if rollback else self.old_paths
        victims = state['new'] if rollback else state['old']
        self.fence(victim_paths, generation)
        locks = []
        actual_gates = {}
        changed = []
        try:
            # Validate every gate before waiting on one or reopening admission.
            for role, path in sorted(victim_paths.items()):
                descriptor = os.open(str(path) + '.admission.lock', os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK)
                stream = os.fdopen(descriptor, 'r+')
                locks.append(stream)
                gate = victims[role]['admission_gate']
                info = os.fstat(descriptor)
                if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
                    raise HandoffError('worker admission gate is unsafe')
                actual_gates[role] = (info.st_dev, info.st_ino)
                if (info.st_dev, info.st_ino) != (gate['device'], gate['inode']):
                    changed.append(role)
            if changed:
                if rollback:
                    raise HandoffError('worker admission lock was replaced')
                if state['phase'] == 'draining':
                    self.serve_during_blocked_retirement(state, changed, deadline)
                elif state['phase'] == 'retiring' and state.get('gate_recovery', {}).get('method') == 'linux_fdinfo_flocks':
                    expected = {role: list(actual_gates[role]) for role in changed}
                    if state['gate_recovery']['gates'] != expected:
                        raise HandoffError('recovery gate changed during retirement')
                    self.verify_blocked_generation(state, deadline)
                else:
                    raise HandoffError('worker admission lock was replaced')
            elif state.pop('retirement_blocker', None) is not None:
                # The journal must not keep a blocker the controller no longer observes.
                self.save(state, state['phase'])
            if not rollback:
                self.new_requests(state, release=True)
            for stream in locks:
                while True:
                    try:
                        fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        if time.monotonic() >= deadline:
                            return state['phase']
                        time.sleep(0.02)
            if time.monotonic() >= deadline:
                return state['phase']
            if changed:
                while True:
                    try:
                        quiet = all(not self.live(victims[role]) or self.check_gate_quiescence(victims[role], deadline=deadline)
                                    for role in changed)
                    except HandoffError:
                        state.setdefault('retirement_blocker', {})['quiescence'] = 'unavailable'
                        self.save(state, state['phase'])
                        return state['phase']
                    if quiet:
                        break
                    if time.monotonic() >= deadline:
                        return state['phase']
                    time.sleep(.02)
                self.verify_blocked_generation(state, deadline)
                state['gate_recovery'] = {'method': 'linux_fdinfo_flocks',
                                          'gates': {role: list(actual_gates[role]) for role in changed}}
            state.pop('retirement_blocker', None)
            self.check_cohort([*state['old'].values(), *state['new'].values()])
            if self.snapshot(survivor_paths) != survivor:
                raise HandoffError('surviving worker changed during drain')
            for snapshot in survivor.values():
                self.check_source(snapshot, deadline=deadline)
            for role, path in victim_paths.items():
                file_identity(Path(str(path) + '.admission.lock'), actual_gates[role])
            if state['phase'] not in ('retiring', 'rollback_retiring'):
                for snapshot in victims.values():
                    self.verify_process(snapshot)
            if not rollback:
                self.save(state, 'retiring')
            else:
                self.save(state, 'rollback_retiring')
            requested = state.setdefault('stop_requested', [])
            for snapshot in victims.values():
                token = str(snapshot['pid']) + ':' + str(snapshot['process_start_ticks'])
                if self.live(snapshot) and token not in requested:
                    # Durable intent prevents a repeated TERM from triggering
                    # the worker's force-exit branch after controller recovery.
                    requested.append(token)
                    self.save(state, state['phase'])
                    self.stop_process(snapshot)
            while any(self.live(snapshot) for snapshot in victims.values()):
                if time.monotonic() >= deadline:
                    return state['phase']
                time.sleep(0.02)
            self.check_cohort([*state['old'].values(), *state['new'].values()])
            if rollback:
                self.unfence(self.old_paths, generation)
            self.save(state, 'rolled_back' if rollback else 'complete')
            return state['phase']
        finally:
            for stream in locks:
                stream.close()

    def verify_blocked_generation(self, state, deadline):
        # Serving needs shared-budget integrity, never proof of quiescence.
        for role, snapshot in state['old'].items():
            if state['phase'] == 'retiring' and not self.live(snapshot):
                continue
            marker = read_json(self.old_paths[role])
            if marker.get('admission') != snapshot or marker.get('pid') != snapshot['pid'] or marker.get('revision') != snapshot['revision']:
                raise HandoffError('original boot metadata changed')
            self.verify_process(snapshot)
            self.check_source(snapshot, deadline=deadline)
            replacement = state['new'][role]
            if snapshot['slot_pool'] != replacement['slot_pool'] or snapshot['profiles'][role] != replacement['profiles'][role]:
                raise HandoffError('replacement no longer shares original slot budgets')
            pool_check(snapshot['slot_pool'], role, snapshot['profiles'][role])
        self.check_services(state['old'], state['new'])
        self.check_cohort([*state['old'].values(), *state['new'].values()])
        if self.snapshot(self.new_paths) != state['new']:
            raise HandoffError('replacement changed before admission recovery')
        for snapshot in state['new'].values():
            self.check_source(snapshot, deadline=deadline)
        for path in self.old_paths.values():
            request = read_json(Path(str(path) + '.admission.request'))
            if request != {'generation': state['generation'], 'kind': 'rolling'}:
                raise HandoffError('serving recovery requires owned original fences')
        if time.monotonic() >= deadline:
            raise HandoffError('serving recovery observation budget expired')

    def serve_during_blocked_retirement(self, state, changed, deadline):
        self.verify_blocked_generation(state, deadline)
        state['retirement_blocker'] = {'reason': 'admission_gate_changed', 'roles': changed}
        self.save(state, 'draining')
        return state['phase']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--old-readiness-directory', type=Path, required=True)
    parser.add_argument('--new-readiness-directory', type=Path, required=True)
    parser.add_argument('--state-directory', type=Path, required=True)
    parser.add_argument('--timeout', type=float, default=120)
    parser.add_argument('--compatible-workflows', action='store_true', required=True,
                        help='confirm workflow changes are replay-compatible; this is not a replay test')
    parser.add_argument('--rollback', action='store_true')
    args = parser.parse_args()
    def paths(directory):
        return {role: directory / ('paid-worker-ready-temporal_worker-' + role) for role in ('poll', 'agent')}
    try:
        result = Handoff(args.state_directory, paths(args.old_readiness_directory), paths(args.new_readiness_directory),
                         compatible_workflows=args.compatible_workflows).run(args.timeout, args.rollback)
        print(json.dumps({'status': result, 'journal': str(args.state_directory / 'handoff.json')}))
        return 0 if result in ('complete', 'rolled_back') else 2
    except (HandoffError, AdmissionError, OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        # Process environments may contain credentials: never echo an external
        # exception or command output into the operator response.
        print(json.dumps({'status': 'deferred', 'reason': str(error) if isinstance(error, HandoffError) else type(error).__name__}), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
