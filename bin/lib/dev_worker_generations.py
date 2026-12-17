"""Own local worker generations for bin/dev-update.

Exit 2 is a pending handoff; exit 3 delegates an unmanaged cohort to the
ordinary drained updater. Managed failures never authorize that fallback.
@spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
"""
import argparse
import datetime
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import shlex
import socket
import stat
import subprocess
import sys
import time
import uuid

from rolling_worker_handoff import Handoff, HandoffError, cohort_check, read_json, service_check, source_check, stop_process
from worker_admission import AdmissionError, Drain, read_json as admission_read_json, write_json
from dev_worker_snapshot import SourceSnapshot
from dev_local_updates import automatic_snapshots_enabled
from worker_admission_cohort import bounded_bytes, process_snapshot, supervisor_rows


ROLES = ('poll', 'agent')
# The fixed Overmind options of the separate SDK supervisor. Recovery compares
# the complete launch arguments, so this shape is the single source of truth.
SDK_SUPERVISOR_ARGUMENTS = ('--daemonize', '--any-can-die', '--no-port', '--timeout', '45')
BOOTSTRAP_ENVIRONMENT_OVERRIDES = ('BUNDLE_BIN_PATH', 'BUNDLE_GEMFILE', 'BUNDLER_SETUP', 'BUNDLER_VERSION',
                                   'RUBYLIB', 'RUBYOPT', 'RUBYGEMS_GEMDEPS', 'PORT', 'TMUX')
COMPATIBLE_PREFIXES = ('app/services/', 'app/models/', 'app/jobs/', 'app/controllers/',
                       'app/views/', 'app/helpers/', 'app/assets/', 'app/javascript/',
                       'app/temporal/activities/', 'spec/', 'docs/')
CONTROLLER_FILES = ('bin/dev-update', 'bin/lib/dev_worker_generations.py', 'bin/lib/dev_worker_snapshot.py',
                    'bin/jobs', 'lib/paid/good_job_worker/source_adoption.rb')
INITIAL_SNAPSHOT_RESTRICTED_PREFIXES = ('app/temporal/workflows/', 'config/', 'db/', 'Gemfile', 'package.json', 'yarn.lock')
SIGNING_MARKER = 'paid_signing:'
SIGNING_VARIABLES = ('SECRET_KEY_BASE', 'SECRET_KEY_BASE_DUMMY', 'RAILS_MASTER_KEY')
# The application never reads dotenv files, so the probe resolves the key from
# the environment it is given and from the encrypted credentials only. The
# fallback file is read, never written, so a probe cannot generate a key.
SIGNING_PROBE = """
require "./config/application"
require "digest"
file = Rails.root.join("tmp/local_secret.txt")
key = if ENV["SECRET_KEY_BASE_DUMMY"]
        File.exist?(file) ? File.binread(file) : nil
      else
        ENV["SECRET_KEY_BASE"] || Rails.application.credentials.secret_key_base ||
          (File.exist?(file) ? File.binread(file) : nil)
      end
puts "paid_signing:" + (key.nil? ? "missing" : Digest::SHA256.hexdigest(key))
"""


def compatible_changes(paths):
    return all('\n' not in path and (path in CONTROLLER_FILES or path.startswith(COMPATIBLE_PREFIXES)) for path in paths)


def readiness_paths(directory):
    return {role: Path(directory) / ('paid-worker-ready-temporal_worker-' + role) for role in ROLES}


def private_directory(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise HandoffError('generation directory must be private and owned by this user')


class Generations:
    def __init__(self, workspace, *, readiness=None, timeout=120):
        self.root = Path(workspace).resolve(strict=True)
        self.directory = self.root / 'tmp/dev-worker-generations'
        self.state_path = self.directory / 'current.json'
        self.initial_readiness = Path(readiness or os.environ.get('TMPDIR', '/tmp')).absolute()
        self.timeout = timeout
        self.environment = {key: value for key, value in os.environ.items()
                            if not key.startswith('GIT_') and key not in BOOTSTRAP_ENVIRONMENT_OVERRIDES}

    def save(self, state):
        write_json(self.state_path, state)

    def command(self, arguments, *, cwd=None, timeout=30, environment=None):
        result = subprocess.run(arguments, cwd=cwd or self.root, env=environment or self.environment,
                                capture_output=True, timeout=timeout, check=False)
        if result.returncode:
            # External command output can contain credentials; retain only its category.
            raise HandoffError('generation operation failed: ' + Path(arguments[0]).name)
        return result.stdout.decode().strip()

    def git(self, *arguments):
        return self.command(['git', *arguments])

    def controller(self, state):
        return Handoff(state['handoff'], readiness_paths(state['old_readiness']),
                       readiness_paths(state['new_readiness']), compatible_workflows=True)

    def discard_snapshot(self, snapshotter, generation):
        snapshotter.discard(generation / 'source')
        generation.rmdir()

    def run(self, mode='auto', *, revision=None):
        if revision is not None and mode != 'snapshot':
            raise HandoffError('a pinned source revision requires explicit snapshot mode')
        if (self.directory / 'executor-transition.json').exists() or (self.directory / 'executor-transition.json').is_symlink():
            raise HandoffError('an executor transition owns this workspace; use its recorded operating target')
        if self.state_path.exists() or self.state_path.is_symlink():
            state = read_json(self.state_path)
            if mode == 'startup':
                if state.get('phase') != 'active':
                    raise HandoffError('container startup requires an active generation; recover the recorded handoff explicitly')
                return self.startup(state)
            if state.get('phase', '').startswith('bootstrap_'):
                if revision is not None:
                    raise HandoffError('a pinned source revision requires an active immutable local generation')
                if mode not in ('auto', 'snapshot', 'recover'):
                    raise HandoffError('initial snapshot conversion must finish its recorded drain and activation')
                return self.resume_snapshot(state)
            if state.get('phase') not in ('starting', 'handoff', 'adopted', 'active', 'maintenance', 'stopped'):
                raise HandoffError('unknown generation phase')
            if mode == 'drained' and state.get('local_snapshot'):
                raise HandoffError('local snapshot maintenance requires coordinated source integration; current workers are preserved')
            if mode == 'finish-drained':
                return self.finish_drained(state)
            if mode == 'verify-stopped':
                self.verify_stopped(state)
                return 0
            if state['phase'] in ('maintenance', 'stopped') or mode == 'drained':
                if revision is not None:
                    # A pinned adoption needs a live cohort; finishing the drained
                    # maintenance instead would report success for an adoption
                    # that never ran.
                    raise HandoffError('a pinned source revision requires an active immutable local generation; the drained maintenance must finish first')
                return self.drain(state)
            if mode == 'rollback':
                if state['phase'] != 'handoff':
                    raise HandoffError('rollback requires an unfinished handoff before retirement')
                result = self.handoff(state, rollback=True)
                if result == 'rolled_back':
                    return self.restore_previous(state)
                return 2
            if state['phase'] != 'active':
                return self.resume(state)
            jobs = state.get('good_job_adoption', {})
            if not isinstance(jobs, dict):
                raise HandoffError('malformed GoodJob adoption metadata')
            if mode == 'recover' or (mode in ('auto', 'snapshot') and (
                    jobs.get('status') != 'adopted' or jobs.get('target') != state.get('target'))):
                if revision is not None and revision != state['target']:
                    raise HandoffError('finish existing GoodJob adoption before requesting another pinned target')
                for value in self.controller(state).snapshot(readiness_paths(state['new_readiness'])).values():
                    source_check(value)
                return 0 if self.adopt_jobs(state) else 2
            if mode == 'auto' and state.get('local_snapshot') and not automatic_snapshots_enabled(self.root):
                raise HandoffError('automatic local snapshots are disabled; use an explicit snapshot update')
            if mode == 'snapshot' or (mode == 'auto' and automatic_snapshots_enabled(self.root)):
                return self.prepare_snapshot(state, local_only=mode == 'snapshot', revision=revision)
        else:
            state = None
            if mode in ('verify-stopped', 'finish-drained', 'rollback', 'recover', 'startup'):
                raise HandoffError('no managed generation owns this operation')
            if mode == 'snapshot':
                return self.prepare_snapshot(None, local_only=True, revision=revision)
            if mode == 'auto' and automatic_snapshots_enabled(self.root):
                return self.prepare_snapshot(None, local_only=False)
            if mode == 'drained':
                return 3
            paths = readiness_paths(self.initial_readiness)
            # Legacy and absent cohorts use the existing task-safe bootstrap.
            if any(not path.exists() for path in paths.values()):
                return 3
            for path in paths.values():
                admission = admission_read_json(path).get('admission')
                if not isinstance(admission, dict):
                    return 3
                pool = admission.get('slot_pool')
                if not isinstance(pool, dict) or pool.get('protocol') != 2:
                    return 3
            # Auto-stashed local changes cannot become an immutable generation.
            if self.git('status', '--porcelain', '--untracked-files=normal'):
                raise HandoffError('dirty primary source requires bin/dev-update --snapshot')
        return self.prepare(state)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011 DEVELOPMENT-ENVIRONMENT-UPDATE-012 DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def prepare_snapshot(self, previous, *, local_only=False, revision=None):
        if self.environment.get('RAILS_ENV', 'development') != 'development' or self.git('rev-parse', '--abbrev-ref', 'HEAD') != 'main':
            raise HandoffError('local snapshots require the development primary checkout on main')
        if not local_only:
            self.git('fetch', 'origin', 'main')
            if self.git('rev-parse', 'FETCH_HEAD') != self.git('rev-parse', 'HEAD'):
                raise HandoffError('integrate upstream before an automatic snapshot update; --snapshot freezes only the local tree')
        if revision is not None and (not previous or not previous.get('local_snapshot')):
            raise HandoffError('pinned snapshots require an active immutable local generation')
        old_directory = Path(previous['new_readiness']) if previous else self.initial_readiness
        probe = Handoff(self.directory / 'probe', readiness_paths(old_directory), readiness_paths(old_directory), compatible_workflows=True)
        old = probe.snapshot(readiness_paths(old_directory))
        cohort_check(list(old.values()))
        if previous:
            for value in old.values():
                source_check(value)
        elif not self.primary_can_retire() and not self.orphan_can_retire(old):
            raise HandoffError('primary supervisor does not support worker-only retirement')
        pool = old['agent']['slot_pool']['directory']
        if any(value['slot_pool']['directory'] != pool for value in old.values()):
            raise HandoffError('old roles do not share one slot pool')
        primary_head = self.require_descendant(revision, old) if revision is not None else None
        snapshotter = SourceSnapshot(self.root)
        if not previous:
            pending_paths = snapshotter.inputs()[1] if revision is None else ()
            planned = self.snapshot_paths(old, revision or self.git('rev-parse', 'HEAD'), pending_paths)
            if any(path.startswith(INITIAL_SNAPSHOT_RESTRICTED_PREFIXES) for path in planned):
                raise HandoffError('initial snapshot requires an already-adopted workflow, schema and dependency baseline')
        self.check_headroom()
        self.check_database_headroom(old)
        generation = self.directory / uuid.uuid4().hex
        private_directory(generation)
        snapshot = snapshotter.capture_commit(generation / 'source', revision) if revision is not None else snapshotter.capture(generation / 'source')
        if primary_head is not None and self.git('rev-parse', 'HEAD') != primary_head:
            self.discard_snapshot(snapshotter, generation)
            raise HandoffError('primary checkout moved during the pinned snapshot capture')
        changes = self.snapshot_paths(old, snapshot['revision'])
        if previous and not compatible_changes(changes):
            self.discard_snapshot(snapshotter, generation)
            raise HandoffError('local snapshot changes require drained maintenance')
        if previous and not changes:
            self.discard_snapshot(snapshotter, generation)
            return 0
        state = {'phase': 'starting' if previous else 'bootstrap_starting',
                 'target': snapshot['revision'], 'old_revision': old['agent']['revision'],
                 'old_readiness': str(old_directory), 'new_readiness': str(generation),
                 'source': str(generation / 'source'), 'handoff': str(generation / 'handoff'),
                 'pool': pool, 'local_snapshot': True, 'snapshot': snapshot,
                 'generation': generation.name}
        if not previous:
            # Workflow commands, dependencies and schemas must already match the operating cohort.
            if any(path.startswith(INITIAL_SNAPSHOT_RESTRICTED_PREFIXES) for path in changes):
                self.discard_snapshot(snapshotter, generation)
                raise HandoffError('initial snapshot requires an already-adopted workflow, schema and dependency baseline')
            state['bootstrap_originals'] = old
        else:
            state['previous_source'] = {key: previous.get(key) for key in ('source', 'generation', 'snapshot', 'local_snapshot')}
        self.save(state)
        return self.resume(state) if previous else self.resume_snapshot(state)

    def snapshot_paths(self, old, revision, pending_paths=()):
        paths = set(pending_paths)
        for value in old.values():
            paths.update(self.git('diff', '--name-only', '-z', value['revision'], revision).split('\0'))
        paths.discard('')
        return paths

    def require_descendant(self, revision, old):
        """Refuse a pinned revision that does not descend from every current source.

        The primary checkout runs web and GoodJob, so the replacement worker
        source must contain the primary HEAD as well as every active local
        worker revision. A worker source behind the checkout would run older
        code than the services that hand it work.
        """
        if not re.fullmatch(r'[0-9a-f]{40}', revision):
            raise HandoffError('snapshot revision must be a full commit SHA')
        primary_head = self.git('rev-parse', 'HEAD')
        self.require_existing_commit(revision)
        for source in {primary_head, *(value['revision'] for value in old.values())}:
            try:
                self.git('merge-base', '--is-ancestor', source, revision)
            except HandoffError as error:
                raise HandoffError('pinned snapshot revision must descend from every active local worker revision and the primary HEAD') from error
        return primary_head

    def require_existing_commit(self, revision):
        """Refuse a revision that does not identify a commit in this repository."""
        try:
            resolved = self.git('rev-parse', '--verify', revision + '^{commit}')
        except HandoffError as error:
            raise HandoffError('pinned snapshot revision must identify an existing commit') from error
        if resolved != revision:
            raise HandoffError('pinned snapshot revision must identify an existing commit')

    def validate_snapshot_replacement(self, state):
        controller = self.controller(state)
        new = controller.snapshot(readiness_paths(state['new_readiness']))
        old = state['bootstrap_originals']
        service_check(old, new)
        cohort_check([*old.values(), *new.values()])
        for role, value in new.items():
            if value['revision'] != state['target'] or value['slot_pool'] != old[role]['slot_pool'] or value['profiles'] != old[role]['profiles']:
                raise HandoffError('snapshot source or shared capacity changed')
            source_check(value)
        return new

    def resume_snapshot(self, state):
        if state['phase'] == 'bootstrap_starting':
            self.start(state)
            new = self.validate_snapshot_replacement(state)
            self.controller(state).standby(new)
            state['bootstrap_replacement'] = new
            state['phase'] = 'bootstrap_draining'
            self.save(state)
        if state['phase'] == 'bootstrap_draining':
            if self.validate_snapshot_replacement(state) != state['bootstrap_replacement']:
                raise HandoffError('snapshot standby boot changed during drain')
            if self.stop_bootstrap_originals(state) == 2:
                return 2
            state['phase'] = 'bootstrap_activating'
            self.save(state)
        if state['phase'] != 'bootstrap_activating':
            raise HandoffError('unknown snapshot bootstrap phase')
        return self.activate_snapshot(state)

    def stop_bootstrap_originals(self, state):
        controller = self.controller(state)
        old = state['bootstrap_originals']
        requested = state.get('bootstrap_stop_requested', [])
        if requested:
            if len(requested) != len(old):
                raise HandoffError('bootstrap stop is uncertain; inspect original process and signal intent')
            return 2 if any(controller.live(value) for value in old.values()) else 0
        if controller.snapshot(readiness_paths(state['old_readiness'])) != old:
            raise HandoffError('original bootstrap cohort changed')
        processes = {role: {'pid': value['pid'], 'start_ticks': value['process_start_ticks']} for role, value in old.items()}
        directory = Path(state['old_readiness'])
        gates = [directory / ('paid-worker-ready-temporal_worker' + suffix) for suffix in ('', '-both', '-agent', '-poll')]
        drain = Drain(str(self.root), readiness_paths(directory), state['target'], processes, gate_paths=gates)
        try:
            drain.acquire(self.timeout)
            cohort_check([*old.values(), *state['bootstrap_replacement'].values()])
            drain.checkpoint('stopping')
            state['bootstrap_admission_generation'] = drain.generation
            state['bootstrap_stop_requested'] = []
            for value in old.values():
                state['bootstrap_stop_requested'].append(str(value['pid']) + ':' + str(value['process_start_ticks']))
                self.save(state)
                stop_process(value)
            deadline = time.monotonic() + self.timeout
            while any(controller.live(value) for value in old.values()):
                if time.monotonic() >= deadline:
                    return 2
                time.sleep(0.05)
            drain.checkpoint('stopped')
            return 0
        finally:
            drain.close()

    def activate_snapshot(self, state):
        controller = self.controller(state)
        if any(controller.live(value) for value in state['bootstrap_originals'].values()):
            raise HandoffError('snapshot original process remains alive')
        acknowledgement = read_json(self.root / 'tmp/worker-admission.json')
        if (acknowledgement.get('phase') != 'acknowledged' or
                acknowledgement.get('update_phase') not in ('stopping', 'stopped') or
                acknowledgement.get('generation') != state.get('bootstrap_admission_generation') or
                acknowledgement.get('target_revision') != state['target'] or
                acknowledgement.get('snapshots') != state['bootstrap_originals']):
            raise HandoffError('snapshot original acknowledgement is not verified')
        new = self.validate_snapshot_replacement(state)
        if new != state['bootstrap_replacement']:
            raise HandoffError('snapshot replacement boot changed before activation')
        self.activate_workers(state, new)
        state['phase'] = 'active'
        self.save(state)
        return 0 if self.adopt_jobs(state) else 2

    def activate_workers(self, state, workers):
        controller = self.controller(state)
        with Handoff.lock(Path(state['pool']) / 'rolling-controller.lock'):
            if (Path(state['pool']) / 'rolling-handoff.json').exists():
                raise HandoffError('another handoff owns the shared pool')
            controller.new_requests({'new': workers, 'generation': state['generation']}, release=True)

    def prepare(self, previous):
        if self.environment.get('RAILS_ENV', 'development') != 'development':
            raise HandoffError('rolling dev updates require the development environment')
        if self.git('rev-parse', '--abbrev-ref', 'HEAD') != 'main':
            raise HandoffError('rolling updates require the primary checkout on main')
        if self.git('status', '--porcelain', '--untracked-files=normal'):
            raise HandoffError('managed updates require a clean primary checkout; local edits are preserved')
        old_directory = Path(previous['new_readiness']) if previous else self.initial_readiness
        probe = Handoff(self.directory / 'probe', readiness_paths(old_directory), readiness_paths(old_directory),
                        compatible_workflows=True)
        old = probe.snapshot(readiness_paths(old_directory))
        cohort_check(list(old.values()))
        try:
            for snapshot in old.values():
                source_check(snapshot)
        except HandoffError:
            if previous is None:
                return 3
            raise
        if previous is None and not self.primary_can_retire():
            return 3
        self.git('fetch', 'origin', 'main')
        target = self.git('rev-parse', 'FETCH_HEAD')
        current = self.git('rev-parse', 'HEAD')
        self.git('merge-base', '--is-ancestor', current, target)
        changes = set()
        for revision in {current, *(value['revision'] for value in old.values())}:
            changes.update(self.git('diff', '--name-only', '-z', revision, target).split('\0'))
        changes.discard('')
        if not compatible_changes(changes):
            if previous is None:
                return 3
            raise HandoffError('cumulative changes require bin/dev-update --drained')
        if not changes:
            if previous:
                self.command(['bin/rails', 'prompts:sync_defaults'], timeout=60)
                return 0
            return 3
        self.check_headroom()
        self.check_database_headroom(old)
        generation = self.directory / uuid.uuid4().hex
        private_directory(generation)
        state = {'phase': 'starting', 'target': target, 'old_revision': old['agent']['revision'],
                 'old_readiness': str(old_directory), 'new_readiness': str(generation),
                 'source': str(generation / 'source'), 'handoff': str(generation / 'handoff'),
                 'pool': old['agent']['slot_pool']['directory']}
        if any(value['slot_pool']['directory'] != state['pool'] for value in old.values()):
            raise HandoffError('old worker roles do not share one slot pool')
        self.save(state)
        return self.resume(state)

    def primary_supervisors(self):
        """Yield the command line and environment of each primary Overmind supervisor."""
        expected = Path(self.environment.get('OVERMIND_SOCKET', str(self.root / '.overmind.sock')))
        if not expected.is_absolute():
            expected = self.root / expected
        sources = {self.root}
        if self.state_path.exists():
            state = read_json(self.state_path)
            for recorded in (state, state.get('previous_source', {})):
                if recorded.get('source'):
                    sources.add(Path(recorded['source']).resolve(strict=True))
        deadline = time.monotonic() + 5
        for directory in Path('/proc').iterdir():
            if time.monotonic() >= deadline:
                raise HandoffError('supervisor observation budget expired')
            if not directory.name.isdigit():
                continue
            try:
                if directory.stat().st_uid != os.getuid() or directory.joinpath('cwd').resolve(strict=True) not in sources:
                    continue
                arguments = [os.fsdecode(value) for value in directory.joinpath('cmdline').read_bytes().split(b'\0') if value]
                if len(arguments) < 2 or Path(arguments[0]).name != 'overmind' or arguments[1] != 'start':
                    continue
                environment = {os.fsdecode(key): os.fsdecode(value) for key, value in
                              (entry.split(b'=', 1) for entry in directory.joinpath('environ').read_bytes().split(b'\0')
                               if b'=' in entry)}
                socket = Path(environment.get('OVERMIND_SOCKET', '.overmind.sock'))
                for index, argument in enumerate(arguments[:-1]):
                    if argument in ('--socket', '-s'):
                        socket = Path(arguments[index + 1])
                if not socket.is_absolute():
                    socket = self.root / socket
                if socket != expected:
                    continue
                yield arguments, environment
            except (FileNotFoundError, PermissionError, ProcessLookupError):
                continue

    def primary_can_retire(self):
        # tmux owns worker children, so Overmind need not be their ancestor.
        # Bind its configuration to the primary workspace and control socket.
        candidates = []
        for arguments, environment in self.primary_supervisors():
            allowed = set()
            restart = environment.get('OVERMIND_AUTO_RESTART', '')
            for index, argument in enumerate(arguments[:-1]):
                if argument in ('--can-die', '-c'):
                    allowed.update(arguments[index + 1].split(','))
                if argument in ('--auto-restart', '-r'):
                    restart = arguments[index + 1]
            candidates.append(not restart and ('--any-can-die' in arguments or
                                                {'worker_poll', 'worker_agent'} <= allowed))
        return candidates == [True]

    def primary_supervisor_environment(self):
        """The environment of the running primary supervisor, or None.

        The primary web application boots under Overmind with that environment,
        so it is the only observation of the signing key the primary resolves.
        """
        for _arguments, environment in self.primary_supervisors():
            return environment
        return None

    def primary_socket_path(self):
        path = Path(self.environment.get('PAID_DEV_UPDATE_OVERMIND_SOCKET',
                                         self.environment.get('OVERMIND_SOCKET', str(self.root / '.overmind.sock'))))
        if not path.is_absolute():
            path = self.root / path
        return path

    def primary_socket_absent(self):
        path = self.primary_socket_path()
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
                probe.settimeout(1)
                probe.connect(str(path))
            return False
        except (FileNotFoundError, ConnectionRefusedError):
            return True
        except OSError:
            return False

    def orphan_can_retire(self, old, *, proc_root=Path('/proc')):
        if set(old) != {'agent', 'poll'} or not self.primary_socket_absent():
            return False
        try:
            deadline = time.monotonic() + 5
            for directory in proc_root.iterdir():
                if time.monotonic() >= deadline:
                    return False
                if not directory.name.isdigit() or directory.stat().st_uid != os.getuid():
                    continue
                try:
                    if directory.joinpath('comm').read_text().strip() == 'overmind' and directory.joinpath('cwd').resolve(strict=True) == self.root:
                        return False
                except FileNotFoundError:
                    continue
            servers = set()
            for role, value in old.items():
                if value['workspace'] != str(self.root) or self.git('diff', value['revision'], '--', 'bin/dev-temporal-worker'):
                    return False
                def parent(pid):
                    text = (proc_root / str(pid) / 'stat').read_text()
                    return int(text[text.rindex(')') + 2:].split()[1])
                wrapper = proc_root / str(parent(value['pid']))
                arguments = [os.fsdecode(part) for part in wrapper.joinpath('cmdline').read_bytes().split(b'\0') if part]
                if arguments != ['bash', 'bin/dev-temporal-worker', '--mode=' + role] or wrapper.joinpath('cwd').resolve(strict=True) != self.root:
                    return False
                pane = proc_root / str(parent(int(wrapper.name)))
                arguments = [os.fsdecode(part) for part in pane.joinpath('cmdline').read_bytes().split(b'\0') if part]
                if len(arguments) != 2 or arguments[0] != 'sh' or not arguments[1].startswith('/tmp/overmind-') or Path(arguments[1]).name != 'worker_' + role:
                    return False
                server = proc_root / str(parent(int(pane.name)))
                if server.stat().st_uid != os.getuid() or server.joinpath('cwd').resolve(strict=True) != self.root or server.joinpath('exe').resolve(strict=True).name != 'tmux':
                    return False
                servers.add(int(server.name))
            return len(servers) == 1
        except (OSError, ValueError, KeyError):
            return False

    @staticmethod
    def check_headroom():
        available = int(next(line.split()[1] for line in Path('/proc/meminfo').read_text().splitlines()
                             if line.startswith('MemAvailable:'))) * 1024
        limit = Path('/sys/fs/cgroup/memory.max')
        if limit.exists() and limit.read_text().strip() != 'max':
            available = min(available, int(limit.read_text()) - int(limit.with_name('memory.current').read_text()))
        if available < 2 * 1024 ** 3:
            raise HandoffError('replacement boot requires at least two GiB of available memory')

    def check_database_headroom(self, old):
        profiles = {role: old[role]['profiles'][role] for role in ROLES}
        script = """
require Rails.root.join("lib/paid/temporal_worker_config")
profiles = JSON.parse(ARGV.fetch(0))
configured = Integer(ENV.fetch("DB_POOL", ENV.fetch("RAILS_MAX_THREADS", "20")))
required = profiles.sum do |role, profile|
  minimum = Paid::TemporalWorkerConfig.min_required_db_pool(
    worker_mode: role,
    agent_activity_slots: profile.fetch("activity_slots"),
    agent_local_activity_slots: profile.fetch("local_activity_slots"),
    poll_activity_slots: profile.fetch("activity_slots"),
    poll_local_activity_slots: profile.fetch("local_activity_slots")
  )
  [configured, minimum].max
end
ActiveRecord::Base.connection_pool.with_connection do |connection|
  maximum = connection.select_value("SHOW max_connections").to_i
  reserved = connection.select_value(
    "SELECT sum(setting::int) FROM pg_settings WHERE name IN ('superuser_reserved_connections', 'reserved_connections')"
  ).to_i
  used = connection.select_value("SELECT count(*) FROM pg_stat_activity").to_i
  puts "worker_capacity:" + JSON.generate(available: maximum - reserved - used, required: required)
end
"""
        output = self.command(['bin/rails', 'runner', script, json.dumps(profiles)], timeout=60)
        capacity = json.loads(next(line.removeprefix('worker_capacity:') for line in output.splitlines()
                                   if line.startswith('worker_capacity:')))
        if capacity['available'] < capacity['required']:
            raise HandoffError('replacement database connection headroom is insufficient')

    def align_signing_environment(self, environment, primary_environment):
        """Mirror the primary application's signing variables into the worker environment.

        The primary web application boots under Overmind, so its supervisor's
        environment decides which key the primary resolves. A worker that
        resolves another source signs credentials the primary cannot verify.
        """
        if primary_environment is None:
            raise HandoffError('primary development signing environment is unavailable; preserve existing workers')
        variables = primary_environment
        secret = variables.get('SECRET_KEY_BASE')
        if secret is not None and not secret.strip():
            raise HandoffError('primary development signing environment is blank; preserve existing workers')
        for name in SIGNING_VARIABLES:
            value = variables.get(name)
            if value is None:
                environment.pop(name, None)
            else:
                environment[name] = value

    def signing_probe(self, workspace, environment):
        """The digest of the signing key the application resolves in this workspace."""
        try:
            output = self.command(['bundle', 'exec', 'ruby', '-e', SIGNING_PROBE], cwd=workspace,
                                   environment=environment, timeout=60)
        except HandoffError as error:
            raise HandoffError('development signing configuration is unavailable; preserve existing workers') from error
        digest = next((line.removeprefix(SIGNING_MARKER) for line in output.splitlines()
                       if line.startswith(SIGNING_MARKER)), None)
        if digest is None:
            raise HandoffError('development signing configuration is unavailable; preserve existing workers')
        return digest

    def share_fallback_file(self, source, original):
        """Link the primary's fallback signing file into the replacement snapshot."""
        if original.is_symlink() or original.parent.is_symlink():
            raise HandoffError('primary development signing file is unsafe; preserve existing workers')
        if not original.is_file() or original.stat().st_size == 0:
            raise HandoffError('primary development signing file is unavailable or empty')
        destination = Path(source) / 'tmp/local_secret.txt'
        if destination.parent.is_symlink() or (destination.parent.exists() and not destination.parent.is_dir()):
            raise HandoffError('replacement temporary directory is unsafe')
        if destination.is_symlink() and destination.resolve() == original.resolve():
            return
        if destination.exists() or destination.is_symlink():
            raise HandoffError('replacement signing file already exists; inspect the recorded generation')
        destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        destination.symlink_to(original)

    def share_development_secret(self, source, environment):
        """Give the replacement worker the key the primary application resolves.

        A worker that signs with another key cannot hand credentials to the
        primary web application, so the worker's environment mirrors the primary
        supervisor's signing variables, the primary's fallback file is shared
        through an ignored link, and both workspaces must resolve one key.
        """
        primary_environment = self.primary_supervisor_environment()
        self.align_signing_environment(environment, primary_environment)
        original = self.root / 'tmp/local_secret.txt'
        if original.exists() or original.is_symlink():
            self.share_fallback_file(source, original)
        elif (Path(source) / 'tmp/local_secret.txt').is_symlink():
            raise HandoffError('primary development signing file is unavailable; preserve existing workers')
        expected = self.signing_probe(self.root, environment)
        if expected == 'missing':
            raise HandoffError('primary development signing configuration is unavailable; preserve existing workers')
        if self.signing_probe(source, environment) != expected:
            raise HandoffError('replacement development signing key differs from the primary; preserve existing workers')
        return expected

    def verify_signing_configuration(self, source, environment, expected):
        """Recheck the shared file and both resolved keys immediately before launch."""
        destination = Path(source) / 'tmp/local_secret.txt'
        if destination.is_symlink():
            original = self.root / 'tmp/local_secret.txt'
            if original.is_symlink() or original.parent.is_symlink():
                raise HandoffError('primary development signing file is unsafe; preserve existing workers')
            if destination.resolve() != original.resolve() or not original.is_file() or original.stat().st_size == 0:
                raise HandoffError('primary development signing file is unavailable; preserve existing workers')
        primary_environment = dict(environment)
        self.align_signing_environment(primary_environment, self.primary_supervisor_environment())
        if (self.signing_probe(self.root, primary_environment) != expected or
                self.signing_probe(source, environment) != expected):
            raise HandoffError('development signing configuration changed before launch; preserve existing workers')

    def start(self, state):
        source = Path(state['source'])
        generation = Path(state['new_readiness'])
        if not source.exists():
            self.git('worktree', 'add', '--detach', str(source), state['target'])
        if self.command(['git', 'rev-parse', 'HEAD'], cwd=source) != state['target']:
            raise HandoffError('replacement checkout revision changed')
        # These ignored files provide existing operating configuration, without
        # recording secrets in generation metadata or copying credentials.
        for relative in ('.env', '.env.development', '.env.local', '.env.development.local',
                         'config/master.key', 'config/credentials/development.key', '.bundle/config'):
            original, destination = self.root / relative, source / relative
            if original.is_file() and not destination.exists():
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.symlink_to(original)
        environment = dict(self.environment)
        names = self.command(['bundle', 'exec', 'ruby', '-rdotenv', '-rjson', '-r./config/worktree_database_names', '-e',
                              'Dotenv.load(".env.development.local", ".env.local", ".env.development", ".env"); '
                              'print JSON.generate([Paid::WorktreeDatabaseNames.development_primary_name, '
                              'Paid::WorktreeDatabaseNames.development_cable_name])'])
        primary, cable = json.loads(names)
        primary_socket = Path(self.environment.get('PAID_DEV_UPDATE_OVERMIND_SOCKET',
                                                  self.environment.get('OVERMIND_SOCKET', str(self.root / '.overmind.sock'))))
        if not primary_socket.is_absolute():
            primary_socket = self.root / primary_socket
        environment.update(PAID_DEVELOPMENT_DATABASE=primary, PAID_DEVELOPMENT_CABLE_DATABASE=cable,
                           PAID_WORKER_SLOT_POOL_DIRECTORY=state['pool'], PAID_WORKER_STANDBY='1',
                           PAID_DEV_UPDATE_OVERMIND_SOCKET=str(primary_socket),
                           TEMPORAL_PROMETHEUS_BIND_ADDRESS='127.0.0.1:0', OVERMIND_AUTO_RESTART='')
        self.command(['bundle', 'check'], cwd=source, environment=environment, timeout=60)
        digest = self.share_development_secret(source, environment)
        if state.get('signing_digest', digest) != digest:
            raise HandoffError('recorded development signing configuration changed; preserve existing workers')
        state['signing_digest'] = digest
        procfile = generation / 'Procfile'
        if not procfile.exists():
            lines = []
            for role in ROLES:
                marker = readiness_paths(generation)[role]
                assignments = {**{key: environment[key] for key in (
                    'PAID_DEVELOPMENT_DATABASE', 'PAID_DEVELOPMENT_CABLE_DATABASE',
                    'PAID_WORKER_SLOT_POOL_DIRECTORY', 'PAID_WORKER_STANDBY', 'TEMPORAL_PROMETHEUS_BIND_ADDRESS',
                    'PAID_DEV_UPDATE_OVERMIND_SOCKET')},
                    'TEMPORAL_WORKER_MODE': role, 'WORKER_READINESS_FILE': str(marker),
                    'PAID_DEV_UPDATE_WORKSPACE': str(self.root)}
                prefix = ' '.join(key + '=' + shlex.quote(value) for key, value in assignments.items())
                lines.append(f'worker_{role}: {prefix} bin/dev-temporal-worker --mode={role}')
            procfile.write_text('\n'.join(lines) + '\n')
            procfile.chmod(0o600)
        socket = str(generation / 'overmind.sock')
        status = subprocess.run(['overmind', 'status', '--socket', socket], cwd=source,
                                env=environment, capture_output=True, timeout=5, check=False)
        if status.returncode:
            if state.get('launch_requested'):
                raise HandoffError('replacement launch is uncertain; inspect its supervisor before retry')
            if any(path.exists() for path in readiness_paths(generation).values()):
                raise HandoffError('replacement supervisor unavailable; inspect existing generation before retry')
            self.verify_signing_configuration(source, environment, state['signing_digest'])
            state['launch_requested'] = True
            self.save(state)
            self.command(['overmind', 'start', *SDK_SUPERVISOR_ARGUMENTS,
                          '--root', str(source), '--procfile', str(procfile),
                          '--socket', socket], cwd=source, environment=environment)
        self.wait_for_workers(state)

    def verify_workers(self, state, *, previous=None):
        replacement = self.controller(state).snapshot(readiness_paths(state['new_readiness']))
        for value in replacement.values():
            if value['revision'] != state['target'] or value['workspace'] != state['source']:
                raise HandoffError('replacement booted an unexpected source or revision')
            source_check(value)
        if previous:
            service_check(previous, replacement)
        return replacement

    def wait_for_workers(self, state, *, previous=None):
        markers = readiness_paths(state['new_readiness'])
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            present = all(path.exists() for path in markers.values())
            fresh = present and (not previous or all(
                read_json(path).get('admission', {}).get('boot_id') != previous[role]['boot_id']
                for role, path in markers.items()))
            if fresh:
                return self.verify_workers(state, previous=previous)
            time.sleep(0.1)
        raise HandoffError('replacement readiness timed out; inspect the recorded supervisors')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def startup(self, state):
        if self.environment.get('RAILS_ENV', 'development') != 'development':
            raise HandoffError('managed startup requires the development environment')
        generation = Path(state['new_readiness'])
        source = Path(state['source'])
        markers = readiness_paths(generation)
        snapshots = {role: read_json(path)['admission'] for role, path in markers.items()}
        for value in snapshots.values():
            if value['workspace'] != str(source) or value['revision'] != state['target']:
                raise HandoffError('startup readiness disagrees with the recorded source')
            if type(value.get('pid')) is not int or value['pid'] <= 0:
                raise HandoffError('recorded worker process identity is malformed')
            uuid.UUID(value['boot_id'])
            source_check(value)
        service_check(snapshots, snapshots)
        sockets = (generation / 'overmind.sock', self.root / '.overmind.sock')
        statuses = [subprocess.run(['overmind', 'status', '--socket', str(path)], cwd=source,
                                   env=self.environment, capture_output=True, timeout=5, check=False)
                    for path in sockets]
        if all(result.returncode == 0 for result in statuses):
            self.verify_startup_supervisors(sockets, source)
            workers = self.verify_workers(state, previous=snapshots)
            if any(Path(str(path) + '.admission.request').exists() for path in markers.values()):
                self.activate_workers(state, workers)
            adopted = self.adopt_jobs(state)
            self.verify_startup_web(sockets[1], self.root)
            return 0 if adopted else 2
        if any(result.returncode == 0 for result in statuses):
            raise HandoffError('partial startup requires explicit recovery; preserve live supervisors')
        self.verify_cold_start(markers, snapshots, source)
        # Reuse the recorded operating configuration, without pulling or setup.
        lines = (generation / 'Procfile').read_text().splitlines()
        assignments = {}
        for token in shlex.split(lines[0].split(': ', 1)[1]):
            if '=' not in token:
                break
            key, value = token.split('=', 1)
            assignments[key] = value
        environment = dict(self.environment)
        for key in ('PAID_DEVELOPMENT_DATABASE', 'PAID_DEVELOPMENT_CABLE_DATABASE'):
            environment[key] = assignments[key]
        environment['PAID_DEV_UPDATE_WORKSPACE'] = str(self.root)
        environment['PAID_DEV_UPDATE_OVERMIND_SOCKET'] = str(sockets[1])
        self.command(['bundle', 'check'], cwd=source, environment=environment, timeout=60)
        expected_signing = state.get('signing_digest') or self.signing_probe(self.root, environment)
        if not re.fullmatch('[0-9a-f]{64}', expected_signing) or self.signing_probe(source, environment) != expected_signing:
            raise HandoffError('recorded development signing configuration changed')
        self.build_startup_assets(self.root, environment)
        workers = generation / 'Procfile'
        primary = generation / 'Procfile.primary'
        primary.write_text('\n'.join(line for line in (self.root / 'Procfile.dev').read_text().splitlines()
                                      if not line.startswith(('worker_poll:', 'worker_agent:'))) + '\n')
        primary.chmod(0o600)
        # Keep old readiness until workers replace it, including on launch failure.
        for procfile, control, root in ((workers, sockets[0], source), (primary, sockets[1], self.root)):
            if control.exists():
                control.unlink()
            self.command(['overmind', 'start', *SDK_SUPERVISOR_ARGUMENTS,
                          '--root', str(root), '--procfile', str(procfile),
                          '--socket', str(control)], cwd=root, environment=environment)
        replacement = self.wait_for_workers(state, previous=snapshots)
        self.verify_startup_supervisors(sockets, source)
        self.controller(state).standby(replacement)
        self.activate_workers(state, replacement)
        adopted = self.adopt_jobs(state)
        self.verify_startup_supervisors(sockets, source)
        self.verify_startup_web(sockets[1], self.root)
        return 0 if adopted else 2

    def build_startup_assets(self, source, environment):
        for task in ('build', 'build:css'):
            self.command(['yarn', task], cwd=source, environment=environment, timeout=120)

    def verify_startup_supervisors(self, sockets, source):
        for path in sockets:
            rows = supervisor_rows(self.command(['overmind', 'status', '--socket', str(path)], cwd=source))
            if path == self.root / '.overmind.sock':
                rows = {name: row for name, row in rows.items() if name not in ('worker_poll', 'worker_agent')}
            if any(row[-1] == 'dead' for row in rows.values()):
                raise HandoffError('startup left a dead service; inspect the recorded supervisor')

    def verify_startup_web(self, control, source):
        deadline = time.monotonic() + self.timeout
        while True:
            try:
                self.verify_web_service(control, source)
                return
            except (HandoffError, OSError, http.client.HTTPException):
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.2)

    def verify_web_service(self, control, source):
        rows = supervisor_rows(self.command(['overmind', 'status', '--socket', str(control)], cwd=source))
        row = rows.get('web')
        if row is None or row[2] != 'running':
            raise HandoffError('startup web service is not running')
        ancestor = int(row[1])
        snapshot = process_snapshot(Path('/proc'), time.monotonic() + 5)
        web = []
        for pid in snapshot:
            try:
                self.verify_web_descendant(pid, ancestor, snapshot)
                self.verify_web_source(pid, source)
                self.verify_web_health(pid, source)
            except (FileNotFoundError, ProcessLookupError, HandoffError):
                continue
            web.append(pid)
        if len(web) != 1:
            raise HandoffError('startup web process ownership is unknown')

    @staticmethod
    def verify_web_descendant(pid, ancestor, snapshot):
        visited = set()
        while pid in snapshot and pid not in visited:
            if pid == ancestor:
                return
            visited.add(pid)
            pid = snapshot[pid]['parent']
        raise HandoffError('startup web process does not belong to its supervisor')

    @staticmethod
    def verify_web_source(pid, source):
        if (Path('/proc') / str(pid) / 'cwd').resolve(strict=True) != source:
            raise HandoffError('startup web process does not run from the recorded source')

    @staticmethod
    def verify_web_health(pid, source):
        listeners = set()
        for line in Path('/proc/net/tcp').read_text().splitlines()[1:]:
            fields = line.split()
            address, port = fields[1].split(':')
            if fields[3] == '0A' and int(port, 16) == 3000 and address in ('00000000', '0100007F'):
                listeners.add('socket:[' + fields[9] + ']')
        owned = set()
        for path in (Path('/proc') / str(pid) / 'fd').iterdir():
            try:
                owned.add(os.readlink(path))
            except FileNotFoundError:
                continue
        if not listeners or not listeners.issubset(owned):
            raise HandoffError('startup web listener is not owned by its service')
        connection = http.client.HTTPConnection('127.0.0.1', 3000, timeout=5)
        try:
            assets = {
                '/assets/application.css': source / 'app/assets/builds/application.css',
                '/assets/application.js': source / 'app/assets/builds/application.js',
            }
            for path in ('/up', *assets):
                connection.request('GET', path)
                response = connection.getresponse()
                body = response.read()
                if response.status != 200:
                    raise HandoffError('startup web health response failed')
                if path in assets and body != assets[path].read_bytes():
                    raise HandoffError('startup web compiled asset response does not match its build')
        finally:
            connection.close()

    def verify_cold_start(self, markers, snapshots, source):
        for marker in markers.values():
            request = Path(str(marker) + '.admission.request')
            if request.exists() or request.is_symlink():
                raise HandoffError('recorded worker admission is owned; explicit recovery required')
        ticks = os.sysconf('SC_CLK_TCK')
        stat_text = Path('/proc/1/stat').read_text()
        started = int(stat_text[stat_text.rindex(')') + 2:].split()[19]) / ticks
        boot = next(int(line.split()[1]) for line in Path('/proc/stat').read_text().splitlines()
                    if line.startswith('btime '))
        if any(path.stat().st_mtime >= boot + started for path in markers.values()):
            raise HandoffError('readiness is not from an earlier container; explicit recovery required')
        for value in snapshots.values():
            if self.process_instance_exists(value):
                raise HandoffError('recorded worker still exists; explicit recovery required')
        deadline = time.monotonic() + 5
        for process in Path('/proc').iterdir():
            if time.monotonic() >= deadline:
                raise HandoffError('process observation exceeded its finite bound')
            if not process.name.isdecimal():
                continue
            try:
                if process.stat().st_uid != os.getuid():
                    continue
                arguments = bounded_bytes(process / 'cmdline')
                if not any(name in arguments for name in
                           (b'overmind', b'tmux', b'bin/jobs', b'bin/temporal_worker', b'bin/dev-', b'puma', b'bin/rails')):
                    continue
                cwd = (process / 'cwd').resolve(strict=True)
            except (FileNotFoundError, ProcessLookupError):
                continue
            operating = cwd in (source, self.root) or self.directory in cwd.parents
            if operating:
                raise HandoffError('operating source still has live services; preserve existing owners')
        # A failed status command alone cannot prove a socket is stale.
        for path in (source.parent / 'overmind.sock', self.root / '.overmind.sock'):
            if not path.exists():
                continue
            with socket.socket(socket.AF_UNIX) as connection:
                connection.settimeout(2)
                try:
                    connection.connect(str(path))
                except (ConnectionRefusedError, FileNotFoundError):
                    continue
                raise HandoffError('supervisor socket is live; preserve existing owners')

    @staticmethod
    def process_instance_exists(snapshot):
        try:
            stat_text = (Path('/proc') / str(snapshot['pid']) / 'stat').read_text()
            fields = stat_text[stat_text.rindex(')') + 2:].split()
            return fields[0] != 'Z' and fields[19] == str(snapshot['process_start_ticks'])
        except (OSError, KeyError, ValueError, IndexError):
            return False

    def handoff(self, state, rollback=False):
        return self.controller(state).run(self.timeout, rollback)

    def resume(self, state):
        if state['phase'] == 'starting':
            self.start(state)
            state['phase'] = 'handoff'
            self.save(state)
        if state['phase'] == 'handoff':
            result = self.handoff(state)
            if result == 'rolled_back':
                return self.restore_previous(state)
            if result != 'complete':
                return 2
            state['phase'] = 'adopted'
            self.save(state)
        if state.get('local_snapshot'):
            state['phase'] = 'active'
            self.save(state)
            return 0 if self.adopt_jobs(state) else 2
        if not self.adopt_jobs(state):
            return 2
        self.update_primary(state)
        state['phase'] = 'active'
        self.save(state)
        return 0

    def restore_previous(self, state):
        state['phase'] = 'active'
        state['new_readiness'] = state['old_readiness']
        state['target'] = state['old_revision']
        if state.get('previous_source'):
            state.update(state['previous_source'])
        self.save(state)
        return 0 if self.adopt_jobs(state) else 2

    @staticmethod
    def worker_process(receipt):
        return '{pid}:{process_start}:{boot_id}'.format(**receipt)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
    def adopt_jobs(self, state):
        deadline = time.monotonic() + self.timeout
        while True:
            status, receipt = self.jobs_observation(state)
            previous = state.get('good_job_adoption', {})
            expected = previous.get('receipt_digest')
            process = self.worker_process(receipt) if receipt else previous.get('process')
            if receipt and expected and process == previous.get('process'):
                # The same worker process must not change its database or limits
                # while adoption is pending (the within-adoption TOCTOU guard).
                if receipt['receipt_digest'] != expected:
                    status = 'database_or_limits_changed'
            elif receipt:
                # A first observation, or a fresh worker process (for example after
                # a Postgres or limits restart), re-baselines the pinned receipt.
                expected = receipt['receipt_digest']
            state['good_job_adoption'] = {'target': state['target'], 'status': status,
                                         'receipt_digest': expected, 'process': process}
            self.save(state)
            if status == 'adopted':
                return True
            if status in ('legacy_worker', 'database_or_limits_changed') or time.monotonic() >= deadline:
                return False
            time.sleep(0.2)

    def jobs_observation(self, state):
        try:
            marker = read_json(self.initial_readiness / 'paid-worker-ready-jobs')
            metadata = marker.get('good_job_source')
            if not isinstance(metadata, dict) or type(metadata.get('protocol')) is not int or metadata['protocol'] != 1:
                return 'legacy_worker', None
            pid = marker['pid']
            if type(pid) is not int or pid <= 0:
                raise ValueError('invalid pid')
            metadata = {**metadata, 'pid': pid}
            directory = Path('/proc') / str(pid)
            stat_text = (directory / 'stat').read_text()
            fields = stat_text[stat_text.rindex(')') + 2:].split()
            if fields[0] == 'Z' or fields[19] != metadata['process_start']:
                raise ValueError('process changed')
            if directory.stat().st_uid != os.getuid() or metadata['boot_id'] != Path('/proc/sys/kernel/random/boot_id').read_text().strip():
                raise ValueError('process owner or boot changed')
            source = (directory / 'cwd').resolve(strict=True)
            if str(source) != metadata['source']:
                raise ValueError('process source changed')
            arguments = (directory / 'cmdline').read_bytes().split(b'\0')
            if not any(value in (b'bin/jobs', os.fsencode(source / 'bin/jobs')) for value in arguments):
                raise ValueError('not a jobs worker')
            observed = datetime.datetime.fromisoformat(marker['heartbeat_at'].replace('Z', '+00:00'))
            age = (datetime.datetime.now(datetime.timezone.utc) - observed).total_seconds()
            if not 0 <= age <= 90 or not re.fullmatch('[0-9a-f]{64}', metadata['receipt_digest']):
                raise ValueError('readiness is stale or malformed')
            if (directory / 'stat').read_text().split(') ', 1)[1].split()[19] != fields[19]:
                raise ValueError('process changed during observation')
            if str(source) != state['source'] or marker.get('revision') != state['target']:
                return 'awaiting_source', metadata
            source_check({'workspace': str(source), 'revision': state['target'],
                          'deployment_revision': metadata['deployment_revision']})
            return 'adopted', metadata
        except (OSError, ValueError, KeyError, TypeError, HandoffError, subprocess.SubprocessError):
            return 'awaiting_readiness', None

    def update_primary(self, state):
        current = self.controller(state).snapshot(readiness_paths(state['new_readiness']))
        for snapshot in current.values():
            if snapshot['revision'] != state['target']:
                raise HandoffError('adopted generation revision changed')
            source_check(snapshot)
        # Every old process is gone before its source checkout is modified.
        if self.git('status', '--porcelain', '--untracked-files=normal'):
            raise HandoffError('primary checkout changed during handoff; preserve edits and retry')
        self.git('merge', '--ff-only', state['target'])
        self.command(['bin/rails', 'prompts:sync_defaults'], timeout=60)
        socket = self.environment.get('OVERMIND_SOCKET', str(self.root / '.overmind.sock'))
        self.command(['overmind', 'restart', '--socket', socket, 'web'])
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            output = self.command(['overmind', 'status', '--socket', socket], timeout=5)
            rows = [line.split() for line in output.splitlines()]
            running = {row[0] for row in rows if len(row) == 3 and row[1].isdigit() and row[2] == 'running'}
            if 'web' in running:
                return
            time.sleep(0.2)
        raise HandoffError('control-plane services did not become running after restart')

    def drain(self, state, *, before_stop=None):
        if state['phase'] == 'stopped':
            self.verify_stopped(state)
            return 4
        if state['phase'] not in ('active', 'maintenance'):
            raise HandoffError('finish or roll back the pending handoff before drained maintenance')
        paths = readiness_paths(state['new_readiness'])
        controller = self.controller(state)
        if state.get('stop_requested'):
            snapshots = state['maintenance_snapshots']
            if any(controller.live(value) for value in snapshots.values()):
                return 2
            state['phase'] = 'stopped'
            self.save(state)
            self.verify_stopped(state)
            return 4
        snapshots = controller.snapshot(paths)
        cohort_check(list(snapshots.values()))
        if state['phase'] == 'active':
            state.update(phase='maintenance', maintenance_snapshots=snapshots, stop_requested=[])
            self.save(state)
        elif snapshots != state['maintenance_snapshots']:
            raise HandoffError('maintenance worker instances changed')
        workspaces = {value['workspace'] for value in snapshots.values()}
        if len(workspaces) != 1:
            raise HandoffError('maintenance requires one worker source generation')
        processes = {role: {'pid': value['pid'], 'start_ticks': value['process_start_ticks']}
                     for role, value in snapshots.items()}
        drain = Drain(workspaces.pop(), paths, state['target'], processes)
        try:
            if drain.journal.exists() and read_json(drain.journal).get('phase') == 'acknowledged':
                drain.recover(self.timeout)
            else:
                drain.acquire(self.timeout)
            if before_stop:
                try:
                    before_stop()
                except BaseException:
                    drain.abort()
                    raise
            drain.checkpoint('stopping')
            for value in snapshots.values():
                token = str(value['pid']) + ':' + str(value['process_start_ticks'])
                if controller.live(value) and token not in state['stop_requested']:
                    state['stop_requested'].append(token)
                    self.save(state)
                    stop_process(value)
            deadline = time.monotonic() + self.timeout
            while any(controller.live(value) for value in snapshots.values()):
                if time.monotonic() >= deadline:
                    return 2
                time.sleep(0.05)
            drain.checkpoint('stopped')
            state['phase'] = 'stopped'
            self.save(state)
            return 4
        finally:
            drain.close()

    def verify_stopped(self, state):
        if state['phase'] != 'stopped' or not state.get('maintenance_snapshots'):
            raise HandoffError('no verified managed maintenance stop')
        controller = self.controller(state)
        cohort_check(list(state['maintenance_snapshots'].values()))
        if any(controller.live(value) for value in state['maintenance_snapshots'].values()):
            raise HandoffError('maintenance original remains alive')
        # Reuse the complete process discovery boundary; no activity-count shortcut.
        self.command(['python3', str(Path(__file__).with_name('worker_admission_cohort.py')),
                      '--workspace', str(self.root), '--absent'])

    def finish_drained(self, state):
        if state['phase'] != 'stopped':
            raise HandoffError('no stopped maintenance generation')
        paths = readiness_paths(self.initial_readiness)
        probe = Handoff(self.directory / 'probe', paths, paths, compatible_workflows=True)
        current = probe.snapshot(paths)
        revision = self.git('rev-parse', 'HEAD')
        if any(value['workspace'] != str(self.root) or value['revision'] != revision for value in current.values()):
            raise HandoffError('maintenance target primary cohort is not verified')
        cohort_check(list(current.values()))
        archived = self.directory / ('maintenance-' + uuid.uuid4().hex + '.json')
        write_json(archived, state)
        self.state_path.unlink()
        return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--workspace', type=Path, required=True)
    parser.add_argument('--mode', choices=('auto', 'snapshot', 'recover', 'drained', 'rollback', 'verify-stopped', 'finish-drained', 'startup'), default='auto')
    parser.add_argument('--revision', help='Explicit immutable local source commit for snapshot mode')
    parser.add_argument('--timeout', type=float, default=120)
    arguments = parser.parse_args()
    try:
        if not 0 < arguments.timeout <= 120:
            raise HandoffError('invalid generation observation budget')
        manager = Generations(arguments.workspace, timeout=arguments.timeout)
        private_directory(manager.directory)
        # Reuse the handoff's non-inheritable controller lock implementation.
        with Handoff.lock(manager.directory / 'update.lock'):
            result = manager.run(arguments.mode, revision=arguments.revision)
        print(json.dumps({'status': {0: 'complete', 2: 'pending', 3: 'unmanaged', 4: 'stopped'}[result]}))
        return result
    except (HandoffError, AdmissionError, OSError, ValueError, KeyError, TypeError, StopIteration, subprocess.SubprocessError) as error:
        print(json.dumps({'status': 'deferred', 'reason': str(error) if isinstance(error, HandoffError)
                          else type(error).__name__}), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
