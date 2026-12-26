"""Explicitly move a local snapshot runtime to an accepted executor worktree.

@spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016 DEVELOPMENT-ENVIRONMENT-UPDATE-017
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
import struct
import subprocess
import sys
import time
import uuid
from urllib.parse import quote

from dev_executor_generations import BOOTSTRAP_ENVIRONMENT_OVERRIDES, Generations, private_directory, readiness_paths
from dev_worker_snapshot import SourceSnapshot
from rolling_worker_handoff import Handoff, HandoffError, cohort_check, read_json, service_check, source_check
from worker_admission import AdmissionError, Drain, process_start_ticks, write_json
from worker_admission_cohort import bounded_bytes, process_record, process_snapshot

ROLE_ENVIRONMENT_OVERRIDES = ('WORKER_READINESS_FILE', 'PAID_WORKER_STANDBY', 'TEMPORAL_WORKER_MODE',
                              'TEMPORAL_PROMETHEUS_BIND_ADDRESS', 'DEV_DETACHED', 'PAID_MANAGED_WORKERS_STOPPED')

PREFLIGHT = '''
require "json"
Rails.application.eager_load!
raise "Development executor required" unless Rails.env.development?
service = Digest::SHA256.hexdigest(JSON.generate({
  databases: %w[primary cable].map do |name|
    ActiveRecord::Base.configurations.configs_for(env_name: Rails.env, name:).configuration_hash.slice(:adapter, :host, :port, :database, :username)
  end,
  temporal: [Paid.temporal_address, Paid.temporal_namespace, Paid.poll_task_queue, Paid.agent_task_queue]
}))
result = ActiveRecord::Base.transaction do
  c = ActiveRecord::Base.connection
  c.execute("SET TRANSACTION READ ONLY")
  c.execute("SET LOCAL statement_timeout='5s'")
  active = TenantContext.with_system_access { AgentRun.where(status: %w[running provisioning]).count }
  unfinished = GoodJob::Job.where(finished_at: nil)
  inactive = GoodJob::Process.inactive.reselect(:id)
  claimed = unfinished.where.not(locked_by_id: nil).where.not(locked_by_id: inactive)
  executing = claimed.or(unfinished.where(id: unfinished.advisory_locked.reselect(:id))).count
  names = c.select_values("SELECT DISTINCT CASE WHEN length(serialized_params->>'job_class') <= 200 THEN serialized_params->>'job_class' END FROM good_jobs WHERE finished_at IS NULL LIMIT 101")
  raise "Queued job inventory exceeds bound" if names.length > 100
  unknown = names.reject do |name|
    klass = name.to_s.match?(/\\A[A-Za-z0-9_:]+\\z/) && name.safe_constantize
    klass.is_a?(Class) && klass < ActiveJob::Base
  end
  {service_identity: service, deployment_revision: TrustedMeasurements::DeploymentSignal.current,
   active_runs: active, executing_jobs: executing, unknown_jobs: unknown}
end
if ENV.fetch("PAID_EXECUTOR_REPLAY_REQUIRED", "false") == "true"
  require Rails.root.join("lib/paid/dev_executor_workflow_replay")
  Paid::DevExecutorWorkflowReplay.verify_registry!(
    ENV.fetch("PAID_EXECUTOR_PREVIOUS_PATCH_GUARDS"),
    Rails.root.join("config/temporal_patch_guards.yml").read(65_537)
  )
  result[:workflow_replay] = Paid::DevExecutorWorkflowReplay.new.call
end
puts "executor_preflight:" + JSON.generate(result)
'''


def process_gone(identity):
    try:
        return process_start_ticks(identity['pid']) != identity['start_ticks']
    except (FileNotFoundError, ProcessLookupError):
        return True


def status_rows(text):
    lines = text.splitlines()
    if lines and lines[0].startswith('/') and Path(lines[0]).name == 'tmux':
        lines = lines[1:]
    if not lines or lines[0].split() != ['PROCESS', 'PID', 'STATUS']:
        raise HandoffError('unknown supervisor status')
    rows = {}
    for line in lines[1:]:
        fields = line.split()
        if not fields:
            continue
        if (len(fields) != 3 or not re.fullmatch(r'[A-Za-z0-9_-]+', fields[0]) or
                not fields[1].isdigit() or int(fields[1]) <= 0 or fields[2] not in ('running', 'dead') or fields[0] in rows):
            raise HandoffError('unknown supervisor process row')
        rows[fields[0]] = {'pid': int(fields[1]), 'status': fields[2]}
    return rows


class ExecutorHandoff:
    def __init__(self, manager):
        self.manager = manager
        self.path = manager.directory / 'executor-transition.json'
        self.proc_root = Path('/proc')

    def save(self, state):
        write_json(self.path, state)

    def read(self):
        state = read_json(self.path)
        if type(state.get('protocol')) is not int or state['protocol'] != 1 or state.get('kind') != 'accepted-executor':
            raise HandoffError('unsupported executor transition journal')
        if state.get('phase') not in ('preparing', 'prepared', 'stopped', 'launching', 'verified', 'complete', 'aborted'):
            raise HandoffError('unknown executor transition phase')
        return state

    def git(self, target, *args):
        return self.manager.command(['git', *args], cwd=Path(target), timeout=10)

    def validate_target(self, target, revision, readiness):
        target = Path(target).resolve(strict=True)
        readiness = Path(readiness).absolute()
        if self.manager.environment.get('RAILS_ENV', 'development') != 'development':
            raise HandoffError('executor transitions require development')
        if target == self.manager.root or not re.fullmatch(r'[0-9a-f]{40}', revision):
            raise HandoffError('a separate exact executor worktree is required')
        common = lambda path: Path(self.git(path, 'rev-parse', '--path-format=absolute', '--git-common-dir')).resolve(strict=True)
        if common(target) != common(self.manager.root):
            raise HandoffError('executor worktree belongs to another repository')
        if self.git(target, 'rev-parse', 'HEAD') != revision or self.git(target, 'status', '--porcelain', '--untracked-files=normal'):
            raise HandoffError('executor source must remain clean and fixed')
        parent = readiness.parent.resolve(strict=False)
        if parent != target / 'tmp' or readiness.is_symlink():
            raise HandoffError('executor readiness must be a private directory under its own tmp')
        if readiness.exists():
            private_directory(readiness)
        return target

    def verify_evidence(self, state):
        proof = read_json(Path(state['verification']))
        if not isinstance(proof, dict) or proof.get('source_sha') != state['revision']:
            raise HandoffError('main verification revision changed')
        policy = json.loads(self.git(state['target'], 'show', state['revision'] + ':.github/test-impact-policy.json'))
        if not isinstance(policy, dict):
            raise HandoffError('main verification policy is unavailable')
        required = policy.get('required_workflows')
        maximum_age = policy.get('max_age_seconds')
        if type(maximum_age) is not int or not 0 < maximum_age <= 604800:
            raise HandoffError('main verification freshness policy is unavailable')
        if not isinstance(required, dict) or not 2 <= len(required) <= 20 or not {
                '.github/workflows/ci.yml', '.github/workflows/system_tests.yml'} <= set(required):
            raise HandoffError('required main verification is unavailable')
        records = proof.get('verified_runs', [])
        if not isinstance(records, list) or len(records) != len(required):
            raise HandoffError('main verification inventory is incomplete')
        verified = []
        for workflow, names in required.items():
            matches = [record for record in records if isinstance(record, dict) and record.get('path') == workflow]
            if (not re.fullmatch(r'\.github/workflows/[A-Za-z0-9_-]+\.ya?ml', workflow) or len(matches) != 1 or
                    not isinstance(names, list) or not 1 <= len(names) <= 50 or
                    any(not isinstance(name, str) or not name.strip() or len(name) > 200 for name in names)):
                raise HandoffError('main workflow verification is ambiguous')
            record = matches[0]
            run_id = record.get('id')
            if (type(run_id) is not int or run_id <= 0 or type(record.get('run_attempt')) is not int or
                    record['run_attempt'] <= 0):
                raise HandoffError('main verification run identity is invalid')
            fetch = lambda endpoint: json.loads(self.manager.command(['gh', 'api', 'repos/viamin/paid/' + endpoint], timeout=10))
            actual = fetch('actions/runs/' + str(run_id))
            if (not isinstance(actual, dict) or actual.get('id') != run_id or actual.get('head_sha') != state['revision'] or actual.get('path') != workflow or
                    actual.get('head_branch') != 'main' or actual.get('event') != 'push' or
                    actual.get('status') != 'completed' or actual.get('conclusion') != 'success' or
                    actual.get('run_attempt') != record.get('run_attempt')):
                raise HandoffError('main verification is unavailable or superseded')
            if not isinstance(actual.get('updated_at'), str):
                raise HandoffError('main verification time is unavailable')
            updated = datetime.datetime.fromisoformat(actual['updated_at'].replace('Z', '+00:00'))
            if updated.tzinfo is None:
                raise HandoffError('main verification time is unavailable')
            age = (datetime.datetime.now(datetime.timezone.utc) - updated).total_seconds()
            if not -60 <= age <= maximum_age:
                raise HandoffError('main verification is expired or future dated')
            listing = fetch('actions/workflows/' + quote(workflow.rsplit('/', 1)[-1]) +
                            '/runs?event=push&head_sha=' + state['revision'] + '&per_page=100')
            if not isinstance(listing, dict) or type(listing.get('total_count')) is not int:
                raise HandoffError('main workflow inventory is unavailable')
            runs = listing.get('workflow_runs', [])
            if (not isinstance(runs, list) or not 0 < listing['total_count'] <= 100 or len(runs) != listing['total_count'] or
                    any(not isinstance(run, dict) or type(run.get('id')) is not int for run in runs) or
                    max(runs, key=lambda run: run['id'])['id'] != run_id):
                raise HandoffError('latest main workflow proof is unavailable')
            jobs = fetch(f'actions/runs/{run_id}/attempts/{actual["run_attempt"]}/jobs?per_page=100')
            if (not isinstance(jobs, dict) or type(jobs.get('total_count')) is not int or
                    not isinstance(jobs.get('jobs'), list) or
                    any(not isinstance(job, dict) for job in jobs['jobs']) or
                    not 0 <= jobs['total_count'] <= 100 or len(jobs['jobs']) != jobs['total_count']):
                raise HandoffError('main job verification exceeds its bound')
            for name in names:
                matching = [job for job in jobs.get('jobs', []) if job.get('name') == name]
                if len(matching) != 1 or matching[0].get('status') != 'completed' or matching[0].get('conclusion') != 'success':
                    raise HandoffError('required main verification did not execute successfully')
            verified.append({'id': run_id, 'run_attempt': actual['run_attempt'], 'path': workflow})
        return {'source_sha': state['revision'], 'verified_runs': verified}

    def primary_signature(self):
        return SourceSnapshot(self.manager.root).inputs()[0]

    def operating_snapshot(self):
        state = read_json(self.manager.state_path)
        if state.get('phase') != 'active' or state.get('local_snapshot') is not True:
            raise HandoffError('an active local snapshot must own this transition')
        old = self.manager.controller(state).snapshot(readiness_paths(state['new_readiness']))
        cohort_check(list(old.values()))
        for value in old.values():
            source_check(value)
            if value['workspace'] != state['source'] or value['revision'] != state['target']:
                raise HandoffError('active snapshot ownership disagrees with its workers')
        rows = self.primary_rows(self.manager.root)
        snapshot = process_snapshot(self.proc_root, time.monotonic() + 5)
        records = {}
        parents = {row['pid'] for row in rows.values() if row['status'] == 'running'}
        supervisors = {row['supervisor']['pid']: row['supervisor']
                       for row in rows.values() if 'supervisor' in row}
        for row in rows.values():
            if 'supervisor' in row and row['status'] == 'running':
                actual = snapshot.get(row['pid'], {})
                if (actual.get('start_ticks') != row['start_ticks'] or
                        actual.get('parent') != row['supervisor']['pid']):
                    raise HandoffError('orphan primary pane changed')
        for pid, owner in supervisors.items():
            if snapshot.get(pid, {}).get('start_ticks') != owner['start_ticks']:
                raise HandoffError('orphan primary supervisor changed')
            parents.add(pid)
            for identity in (owner.get('controller'), owner.get('client')):
                if identity:
                    if snapshot.get(identity['pid'], {}).get('start_ticks') != identity['start_ticks']:
                        raise HandoffError('recorded primary controller changed')
                    raw = bounded_bytes(self.proc_root / str(identity['pid']) / 'cmdline')
                    if hashlib.sha256(raw).hexdigest() != identity['command_sha256']:
                        raise HandoffError('recorded primary controller changed')
                    parents.add(identity['pid'])
        for pid, value in snapshot.items():
            current, seen = pid, set()
            while current in snapshot and current not in seen:
                if current in parents:
                    records[str(pid)] = {'pid': pid, 'start_ticks': value['start_ticks']}
                    if pid in supervisors:
                        records[str(pid)]['supervisor'] = supervisors[pid]
                    break
                seen.add(current)
                current = snapshot[current]['parent']
        if not {'web', 'jobs'} <= set(rows) or not records:
            raise HandoffError('primary supervisor ownership is unavailable')
        return old, records

    def primary_rows(self, workspace):
        workspace = Path(workspace).resolve()
        primary_socket = (self.manager.primary_socket_path() if workspace == self.manager.root
                          else workspace / '.overmind.sock')
        try:
            output = self.manager.command(['overmind', 'status', '--socket', str(primary_socket)],
                                          cwd=workspace, timeout=5)
        except (OSError, subprocess.SubprocessError, HandoffError):
            if workspace != self.manager.root or not self.manager.primary_socket_absent():
                raise HandoffError('primary supervisor ownership is unavailable')
            controller = self.recorded_primary_controller()
            if controller:
                return self.orphan_primary_rows(Path(controller['workspace']), controller)
            return self.orphan_primary_rows(workspace)
        return status_rows(output)

    def recorded_primary_controller(self):
        state = read_json(self.manager.state_path)
        source = Path(state.get('source', ''))
        if state.get('phase') != 'active' or state.get('local_snapshot') is not True or not source.is_dir():
            return None
        generation = Path(state['new_readiness']).resolve(strict=True)
        source = source.resolve(strict=True)
        if source != generation / 'source' or self.manager.directory not in generation.parents:
            raise HandoffError('recorded primary source is unavailable')
        procfile = generation / 'Procfile.primary'
        primary_socket = str(self.manager.primary_socket_path())
        # Both supervisors are recognized by their complete launch arguments. A
        # changed or additional option means an unknown owner, so recovery
        # defers before any signal instead of binding a different supervisor.
        primary_options = ['--root', str(source), '--procfile', str(procfile),
                           '--socket', primary_socket]
        supervisor_arguments = self.manager.supervisor_arguments()
        primary_commands = [['start', *primary_options],
                            ['start', *supervisor_arguments, *primary_options]]
        sdk_commands = [
            ['start', *supervisor_arguments, '--root', str(source),
             '--procfile', str(generation / name), '--socket', str(generation / 'overmind.sock')]
            for name in ('Procfile', 'Procfile.startup')]
        deadline = time.monotonic() + 5
        candidates = []
        for directory in self.proc_root.iterdir():
            if time.monotonic() >= deadline:
                raise HandoffError('recorded primary discovery exceeded its bound')
            if not directory.name.isdigit():
                continue
            try:
                if directory.stat().st_uid != os.getuid():
                    continue
                if bounded_bytes(directory / 'comm', 256).decode().strip() != 'overmind':
                    continue
                raw = bounded_bytes(directory / 'cmdline')
                args = [os.fsdecode(part) for part in raw.split(b'\0') if part]
                cwd = directory.joinpath('cwd').resolve(strict=True)
                if cwd not in (source, self.manager.root) and primary_socket not in args:
                    continue
                if (directory.joinpath('exe').resolve(strict=True).name != 'overmind' or
                        len(args) < 2 or args[1] != 'start'):
                    raise HandoffError('recorded primary controller identity is unavailable')
                if cwd == source and args[1:] in sdk_commands:
                    self.verify_supervisor_socket(generation / 'overmind.sock', int(directory.name))
                    continue
                if cwd != source or args[1:] not in primary_commands:
                    raise HandoffError('unknown live primary controller')
                identity = process_record(self.proc_root, int(directory.name))
                candidates.append({'pid': int(directory.name), 'start_ticks': identity['start_ticks'],
                                   'workspace': str(source), 'procfile': str(procfile),
                                   'command_sha256': hashlib.sha256(raw).hexdigest()})
            except (FileNotFoundError, ProcessLookupError):
                continue
        if not candidates:
            return None
        info = procfile.lstat()
        if (len(candidates) != 1 or not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
                info.st_mode & 0o022 or not 0 < info.st_size <= 65536):
            raise HandoffError('recorded primary controller is ambiguous')
        controller = candidates[0]
        sockets = []
        for line in bounded_bytes(self.proc_root / 'net/unix', 1048576).splitlines()[1:]:
            fields = line.split(maxsplit=7)
            if (len(fields) == 8 and fields[7] == os.fsencode(primary_socket) and
                    fields[3:6] == [b'00010000', b'0001', b'01']):
                sockets.append('socket:[' + fields[6].decode('ascii') + ']')
        descriptors = list(self.proc_root.joinpath(str(controller['pid']), 'fd').iterdir())
        if len(descriptors) > 1024 or len(sockets) != 1 or not any(
                os.readlink(path) == sockets[0] for path in descriptors):
            raise HandoffError('recorded primary kernel socket ownership is unavailable')
        snapshot = process_snapshot(self.proc_root, deadline)
        clients = []
        for pid, record in snapshot.items():
            if record['parent'] != controller['pid']:
                continue
            directory = self.proc_root / str(pid)
            raw = bounded_bytes(directory / 'cmdline')
            args = [os.fsdecode(part) for part in raw.split(b'\0') if part]
            if directory.joinpath('exe').resolve(strict=True).name != 'tmux' or args.count('-L') != 1:
                continue
            index = args.index('-L')
            if index + 1 >= len(args) or not re.fullmatch('overmind-' + re.escape(source.name) + r'-[A-Za-z0-9_-]{1,160}', args[index + 1]):
                raise HandoffError('recorded primary tmux client identity is unavailable')
            clients.append({'pid': pid, 'start_ticks': record['start_ticks'], 'socket_label': args[index + 1],
                            'command_sha256': hashlib.sha256(raw).hexdigest()})
        if len(clients) != 1:
            raise HandoffError('recorded primary tmux client is ambiguous')
        controller['client'] = clients[0]
        controller['socket_label'] = clients[0]['socket_label']
        return controller

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016
    def orphan_primary_rows(self, workspace, controller=None):
        deadline = time.monotonic() + 5
        candidates = []
        for directory in self.proc_root.iterdir():
            if time.monotonic() >= deadline:
                raise HandoffError('primary supervisor discovery exceeded its bound')
            if not directory.name.isdigit() or directory.stat().st_uid != os.getuid():
                continue
            try:
                name = bounded_bytes(directory / 'comm', 256).decode().strip()
                if controller and name != 'tmux: server':
                    continue
                if name not in ('overmind', 'tmux: server') or directory.joinpath('cwd').resolve(strict=True) != workspace:
                    continue
                if name == 'overmind':
                    raise HandoffError('live primary Overmind prevents orphan discovery')
                if directory.joinpath('exe').resolve(strict=True).name != 'tmux':
                    raise HandoffError('primary tmux executable is unknown')
                args = [os.fsdecode(part) for part in bounded_bytes(directory / 'cmdline').split(b'\0') if part]
                labels = [args[index + 1] for index, value in enumerate(args[:-1]) if value == '-L']
                if len(labels) != 1 or not re.fullmatch('overmind-' + re.escape(workspace.name) + r'-[A-Za-z0-9_-]{1,160}', labels[0]):
                    raise HandoffError('primary tmux socket label is unknown')
                if controller and labels[0] != controller['socket_label']:
                    continue
                identity = process_record(self.proc_root, int(directory.name))
                candidates.append({'kind': 'orphan_tmux', 'pid': int(directory.name),
                                   'start_ticks': identity['start_ticks'], 'socket_label': labels[0],
                                   'session_name': workspace.name})
            except (FileNotFoundError, ProcessLookupError):
                continue
        if len(candidates) != 1:
            raise HandoffError('primary tmux supervisor is absent or ambiguous')
        owner = candidates[0]
        if controller:
            owner.update(controller={key: controller[key] for key in ('pid', 'start_ticks', 'command_sha256')},
                         client={key: controller['client'][key] for key in ('pid', 'start_ticks', 'command_sha256')})
        command = ['tmux', '-L', owner['socket_label']]
        actual = self.manager.command(command + ['display-message', '-p', '#{pid}'], cwd=workspace, timeout=5)
        if actual != str(owner['pid']):
            raise HandoffError('primary tmux socket owner changed')
        expected = set()
        procfile = Path(controller['procfile']) if controller else workspace / 'Procfile.dev'
        for line in bounded_bytes(procfile).decode('utf-8').splitlines():
            if not line.strip() or line.lstrip().startswith('#'):
                continue
            match = re.fullmatch(r'([A-Za-z][A-Za-z0-9_-]*): .+', line)
            if not match or match[1] in expected:
                raise HandoffError('primary process inventory is unavailable')
            expected.add(match[1])
        if not {'web', 'jobs'} <= expected or len(expected) > 32:
            raise HandoffError('primary process inventory is unavailable')
        template = '#{session_name}\t#{window_name}\t#{pane_id}\t#{pane_pid}\t#{pane_dead}\t#{pane_current_path}\towned-pane'
        output = self.manager.command(command + ['list-panes', '-a', '-F', template], cwd=workspace, timeout=5)
        if len(output.encode()) > 65536:
            raise HandoffError('primary pane inventory exceeds its bound')
        rows, panes = {}, set()
        for line in output.splitlines():
            fields = line.split('\t')
            if (len(fields) != 7 or fields[6] != 'owned-pane' or fields[0] != workspace.name or fields[1] not in expected or
                    fields[1] in rows or not re.fullmatch(r'%[0-9]+', fields[2]) or fields[2] in panes or
                    not fields[3].isdigit() or int(fields[3]) <= 0 or fields[4] not in ('0', '1')):
                raise HandoffError('primary pane ownership is unknown')
            role, pane, pid, dead = fields[1], fields[2], int(fields[3]), fields[4] == '1'
            if not dead:
                directory = self.proc_root / str(pid)
                record = process_record(self.proc_root, pid)
                args = [os.fsdecode(part) for part in bounded_bytes(directory / 'cmdline').split(b'\0') if part]
                if (directory.stat().st_uid != os.getuid() or record['parent'] != owner['pid'] or
                        directory.joinpath('cwd').resolve(strict=True) != workspace or fields[5] != str(workspace) or
                        len(args) != 2 or args[0] != 'sh' or not args[1].startswith('/tmp/overmind-') or
                        Path(args[1]).name != role):
                    raise HandoffError('primary pane process identity changed')
            rows[role] = {'pid': pid, 'status': 'dead' if dead else 'running',
                          'start_ticks': None if dead else record['start_ticks'],
                          'pane': pane, 'supervisor': owner}
            panes.add(pane)
        if set(rows) != expected or any(rows[role]['status'] != 'running' for role in ('web', 'jobs')):
            raise HandoffError('primary pane inventory is incomplete')
        if process_record(self.proc_root, owner['pid'])['start_ticks'] != owner['start_ticks']:
            raise HandoffError('primary tmux supervisor changed')
        for identity in (owner.get('controller'), owner.get('client')):
            if identity:
                raw = bounded_bytes(self.proc_root / str(identity['pid']) / 'cmdline')
                if (process_record(self.proc_root, identity['pid'])['start_ticks'] != identity['start_ticks'] or
                        hashlib.sha256(raw).hexdigest() != identity['command_sha256']):
                    raise HandoffError('recorded primary controller changed')
        return rows

    def gates(self, state):
        directory = Path(state['readiness'])
        return {suffix: directory / ('paid-worker-ready-temporal_worker' + suffix)
                for suffix in ('', '-both', '-agent', '-poll')}

    def handoff(self, state):
        owner = Handoff(self.manager.directory / 'executor-owner', {}, readiness_paths(state['readiness']),
                        compatible_workflows=True)
        owner.journal = self.path
        return owner

    def reserve(self, state):
        pool = Path(state['old']['agent']['slot_pool']['directory'])
        with Handoff.lock(pool / 'rolling-controller.lock'):
            owner = self.handoff(state)
            owner.requests(self.gates(state), state['generation'])
            owner.pool_owner(state)
            private_directory(Path(state['readiness']))
            owner.fence(self.gates(state), state['generation'])

    def environment(self, state):
        environment = dict(self.manager.environment)
        for key in ROLE_ENVIRONMENT_OVERRIDES:
            environment.pop(key, None)
        environment.update(state['environment'])
        return environment

    def verify_shared_dependencies(self, target):
        for relative in ('package.json', 'yarn.lock'):
            if (self.manager.root / relative).read_bytes() != (target / relative).read_bytes():
                raise HandoffError('existing JavaScript dependencies do not match the executor')

    def configure_target(self, state):
        target = Path(state['target'])
        private_directory(Path(state['readiness']))
        self.verify_shared_dependencies(target)
        bindings = {}
        for relative in ('.env', '.env.development', '.env.local', '.env.development.local',
                         'config/master.key', 'config/credentials/development.key', '.bundle/config',
                         'node_modules', 'tmp/local_secret.txt'):
            original, destination = self.manager.root / relative, target / relative
            if not original.exists():
                continue
            if relative == 'tmp/local_secret.txt' and (not original.is_file() or original.stat().st_size == 0):
                raise HandoffError('existing development signing material is unavailable')
            if any(parent.is_symlink() for parent in destination.parents if parent != target and target in parent.parents):
                raise HandoffError('executor configuration crosses a temporary-directory link')
            if destination.exists() or destination.is_symlink():
                if not destination.is_symlink() or destination.resolve() != original.resolve():
                    raise HandoffError('executor operating configuration conflicts')
            else:
                destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                destination.symlink_to(original.resolve(strict=True))
            info = original.stat()
            bindings[relative] = [info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns]
        state['configuration'] = bindings
        for key in ('PAID_DEVELOPMENT_DATABASE', 'PAID_DEVELOPMENT_CABLE_DATABASE'):
            if not re.fullmatch(r'[A-Za-z0-9_]{1,63}', self.manager.environment.get(key, '')):
                raise HandoffError('explicit operating database names are required')
        state['environment'] = {key: self.manager.environment[key] for key in
                                ('PAID_DEVELOPMENT_DATABASE', 'PAID_DEVELOPMENT_CABLE_DATABASE')}
        state['environment'].update(PAID_EXECUTOR_REVISION=state['revision'], TMPDIR=state['readiness'],
                                    PAID_WORKER_SLOT_POOL_DIRECTORY=state['old']['agent']['slot_pool']['directory'],
                                    PAID_DEV_UPDATE_WORKSPACE=state['target'],
                                    PAID_DEV_UPDATE_OVERMIND_SOCKET=str(target / '.overmind.sock'),
                                    OVERMIND_SOCKET=str(target / '.overmind.sock'), SKIP_DEV_CLEANUP='1')
        if 'tmp/local_secret.txt' not in bindings:
            configured = self.manager.command(
                ['bundle', 'exec', 'ruby', '-rdotenv', '-e',
                 'Dotenv.load(".env.development.local", ".env.local", ".env.development", ".env"); '
                 'require "./config/application"; key = ENV["SECRET_KEY_BASE"] || Rails.application.credentials.secret_key_base; '
                 'print((!ENV["SECRET_KEY_BASE_DUMMY"] && key.present?) ? "configured" : "unavailable")'],
                cwd=target, environment=self.environment(state), timeout=30)
            if configured != 'configured':
                raise HandoffError('existing development signing configuration is unavailable')
        self.preflight(state, False)

    def preflight(self, state, idle):
        replay_required = self.verify_workflow_compatibility(state)
        environment = self.environment(state)
        environment.update(BUNDLE_FROZEN='true', GOOD_JOB_EXECUTION_MODE='external',
                           GOOD_JOB_ENABLE_CRON='false', GOOD_JOB_BOOTSTRAP_ON_START='false',
                           PAID_EXECUTOR_REPLAY_REQUIRED='true' if replay_required else 'false')
        if replay_required:
            environment['PAID_EXECUTOR_PREVIOUS_PATCH_GUARDS'] = self.previous_workflow_registry(state)
        else:
            environment.pop('PAID_EXECUTOR_PREVIOUS_PATCH_GUARDS', None)
        self.manager.command(['bundle', 'check'], cwd=Path(state['target']), environment=environment, timeout=60)
        output = self.manager.command(['bin/rails', 'runner', PREFLIGHT], cwd=Path(state['target']),
                                      environment=environment, timeout=60)
        value = json.loads(next(line.removeprefix('executor_preflight:') for line in output.splitlines()
                                if line.startswith('executor_preflight:')))
        if replay_required and not isinstance(value.get('workflow_replay'), list):
            raise HandoffError('workflow replay qualification is unavailable')
        write_json(self.manager.directory / 'executor-preflight.json', value)
        clean_identity = 'development:' + state['revision'] + ':' + hashlib.sha256(b'').hexdigest()
        if (value['service_identity'] != state['old']['agent']['service_identity'] or value['unknown_jobs'] or
                value['deployment_revision'] != clean_identity):
            raise HandoffError('executor service or queued-job compatibility is unavailable')
        if idle and (value['active_runs'] != 0 or value['executing_jobs'] != 0):
            raise HandoffError('admitted work is still active; preserve its owners')
        return value

    def previous_workflow_registry(self, state):
        original = state['old']['agent']['revision'] + ':config/temporal_patch_guards.yml'
        size = self.git(state['target'], 'cat-file', '-s', original)
        if not size.isdigit() or int(size) > 65536:
            raise HandoffError('previous workflow registry exceeds its qualification bound')
        value = self.git(state['target'], 'show', original)
        if len(value.encode()) > 65536:
            raise HandoffError('previous workflow registry exceeds its qualification bound')
        return value

    def verify_workflow_compatibility(self, state):
        original = state['old']['agent']['revision']
        changed = self.git(state['target'], 'diff', '--name-only', original, state['revision'], '--',
                           'app/temporal/workflows', 'config/temporal_patch_guards.yml')
        supported = {'app/temporal/workflows/agent_execution_workflow.rb', 'config/temporal_patch_guards.yml'}
        if set(changed.splitlines()) - supported:
            raise HandoffError('workflow replay source changed; qualify that transition separately before stopping')
        return bool(changed)

    def prepare(self, target, revision, readiness, verification):
        if self.path.exists() or self.path.is_symlink():
            raise HandoffError('an executor transition already owns this workspace')
        self.validate_target(target, revision, readiness)
        state = {'protocol': 1, 'kind': 'accepted-executor', 'phase': 'preparing',
                 'generation': str(uuid.uuid4()), 'target': str(Path(target).resolve()),
                 'revision': revision, 'readiness': str(Path(readiness).absolute()),
                 'verification': str(Path(verification).absolute()), 'primary_signature': self.primary_signature()}
        self.verify_evidence(state)
        state['old'], state['primary_processes'] = self.operating_snapshot()
        current = read_json(self.manager.state_path)
        state['managed_generation'] = {key: current.get(key) for key in ('generation', 'target', 'source', 'new_readiness')}
        self.configure_target(state)
        self.validate_target(target, revision, readiness)
        self.handoff(state).requests(self.gates(state), state['generation'])
        self.save(state)
        self.reserve(state)
        state['phase'] = 'prepared'
        self.save(state)
        return state

    def validate_bound(self, state, idle=False, expected_primary_signature=None):
        self.validate_target(state['target'], state['revision'], state['readiness'])
        expected = state['primary_signature'] if expected_primary_signature is None else expected_primary_signature
        if self.primary_signature() != expected:
            raise HandoffError('editing source changed during the executor transition')
        for relative, expected in state['configuration'].items():
            source, destination = self.manager.root / relative, Path(state['target']) / relative
            info = source.stat()
            if ([info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns] != expected or
                    not destination.is_symlink() or destination.resolve() != source.resolve()):
                raise HandoffError('executor operating configuration changed')
        self.verify_evidence(state)
        self.preflight(state, idle)

    def drain(self):
        state = self.read()
        if state['phase'] not in ('prepared', 'stopped'):
            raise HandoffError('executor transition cannot drain in this phase')
        self.validate_bound(state, True)
        self.validate_generation(state)
        current = read_json(self.manager.state_path)
        def before_stop():
            self.validate_bound(state, True)
            self.validate_generation(state)
        result = self.manager.drain(current, before_stop=before_stop)
        if result == 4:
            state['phase'] = 'stopped'
            self.save(state)
        return state

    def validate_generation(self, state):
        current = read_json(self.manager.state_path)
        if (current.get('phase') not in ('active', 'maintenance', 'stopped') or
                any(current.get(key) != value for key, value in state['managed_generation'].items())):
            raise HandoffError('recorded original generation changed')
        if current['phase'] in ('maintenance', 'stopped') and current.get('maintenance_snapshots') != state['old']:
            raise HandoffError('recorded maintenance cohort changed')
        if not current.get('stop_requested') and current['phase'] != 'stopped':
            observed = self.manager.controller(current).snapshot(readiness_paths(current['new_readiness']))
            if observed != state['old']:
                raise HandoffError('original worker instances changed before stop')

    def verify_originals_gone(self, state):
        source = self.manager.state_path if self.manager.state_path.exists() else self.retired_path(state)
        if source == self.manager.state_path and read_json(source) == self.retirement_marker(state):
            source = self.retired_path(state)
        current = read_json(source)
        if (current.get('phase') != 'stopped' or current.get('maintenance_snapshots') != state['old'] or
                any(current.get(key) != value for key, value in state['managed_generation'].items())):
            raise HandoffError('managed retirement is not verified')
        if any(not process_gone(value) for value in state['primary_processes'].values()):
            raise HandoffError('old primary services remain alive')
        probe = self.handoff(state)
        if any(probe.live(value) for value in state['old'].values()):
            raise HandoffError('old worker instances remain alive')
        cohort_check(list(state['old'].values()))
        if self.runtime_present(self.manager.root):
            raise HandoffError('old primary runtime remains alive')

    def retired_path(self, state):
        return self.manager.directory / ('retired-executor-' + state['generation'] + '.json')

    def retirement_marker(self, state):
        return {'phase': 'retired_executor', 'generation': state['generation'], 'executor_transition': str(self.path)}

    @staticmethod
    def runtime_present(workspace):
        deadline = time.monotonic() + 5
        for path in Path('/proc').iterdir():
            if not path.name.isdigit():
                continue
            if time.monotonic() >= deadline:
                raise HandoffError('runtime observation exceeded its bound')
            try:
                args = bounded_bytes(path / 'cmdline').split(b'\0')
                names = {Path(os.fsdecode(value)).name for value in args if value}
                candidate = names.intersection({'dev', 'dev-web', 'dev-good-job-worker', 'jobs', 'temporal_worker', 'dev-temporal-worker', 'overmind'})
                if not candidate and not (b'bin/rails' in args and b'server' in args):
                    continue
                if path.joinpath('cwd').resolve(strict=True) == workspace:
                    return True
            except (FileNotFoundError, ProcessLookupError):
                continue
        return False

    def launch_plan(self):
        state = self.read()
        if state['phase'] not in ('stopped', 'launching'):
            raise HandoffError('verified stopped ownership is required before bootstrap')
        self.validate_bound(state, True)
        self.verify_originals_gone(state)
        target = Path(state['target'])
        if self.runtime_present(target):
            raise HandoffError('target bootstrap is already present; inspect it instead of launching again')
        procfile = target / 'Procfile.dev'
        lines = []
        roles = []
        for line in procfile.read_text().splitlines():
            match = re.match(r'(web|jobs|worker_poll|worker_agent): (.+)', line)
            if match:
                name, command = match.groups()
                roles.append(name)
                values = dict(state['environment'])
                if name == 'jobs':
                    values['WORKER_READINESS_FILE'] = str(Path(state['readiness']) / 'paid-worker-ready-jobs')
                elif name.startswith('worker_'):
                    values['WORKER_READINESS_FILE'] = str(readiness_paths(state['readiness'])[name.removeprefix('worker_')])
                line = name + ': ' + ' '.join(key + '=' + shlex.quote(value) for key, value in values.items()) + ' ' + command
            lines.append(line)
        if sorted(roles) != ['jobs', 'web', 'worker_agent', 'worker_poll']:
            raise HandoffError('executor launch definition has missing or duplicate operating roles')
        prepared = Path(state['readiness']) / 'Procfile'
        content = '\n'.join(lines) + '\n'
        if prepared.is_symlink() or (prepared.exists() and prepared.read_text() != content):
            raise HandoffError('executor launch definition changed')
        prepared.write_text(content)
        prepared.chmod(0o600)
        state['launch_plan'] = {'cwd': state['target'], 'argv': ['bin/dev', '--detach', '-f', str(prepared), '--root', str(target)],
                                'environment': state['environment'],
                                'unset': [*BOOTSTRAP_ENVIRONMENT_OVERRIDES, *ROLE_ENVIRONMENT_OVERRIDES,
                                          *sorted(key for key in os.environ if key.startswith('GIT_'))]}
        state['phase'] = 'launching'
        self.save(state)
        return state['launch_plan']

    def recover(self):
        state = self.read()
        if state['phase'] == 'preparing':
            self.validate_bound(state)
            self.reserve(state)
            state['phase'] = 'prepared'
            self.save(state)
            return state
        if state['phase'] in ('launching', 'verified', 'complete'):
            return self.finish()
        self.validate_bound(state)
        return state

    def abort(self):
        state = self.read()
        current = read_json(self.manager.state_path)
        if (state['phase'] not in ('preparing', 'prepared') or current.get('phase') not in ('active', 'maintenance') or
                current.get('stop_requested') or self.runtime_present(Path(state['target'])) or
                any(current.get(key) != value for key, value in state['managed_generation'].items())):
            raise HandoffError('only a verified pre-stop transition can abort')
        old = self.manager.controller(current).snapshot(readiness_paths(current['new_readiness']))
        if old != state['old']:
            raise HandoffError('original workers changed before abort')
        if current['phase'] == 'maintenance':
            self.verify_aborted_drain(state)
            current['phase'] = 'active'
            self.manager.save(current)
        self.release(state)
        state['phase'] = 'aborted'
        write_json(self.manager.directory / ('executor-aborted-' + state['generation'] + '.json'), state)
        self.path.unlink()
        return state

    def verify_aborted_drain(self, state):
        paths = readiness_paths(state['managed_generation']['new_readiness'])
        processes = {role: {'pid': value['pid'], 'start_ticks': value['process_start_ticks']}
                     for role, value in state['old'].items()}
        drain = Drain(state['managed_generation']['source'], paths, state['managed_generation']['target'], processes)
        try:
            drain.serialize()
            record = read_json(drain.journal)
            if (record.get('phase') != 'aborted' or record.get('update_phase') != 'draining' or
                    record.get('workspace') != drain.workspace or record.get('target_revision') != drain.target_revision or
                    any(path.exists() or path.is_symlink() for path in drain.request_paths())):
                raise HandoffError('pre-stop drain has not safely aborted')
        finally:
            drain.close()

    def finish(self, preservation_signature=None):
        state = self.read()
        if preservation_signature is not None and not re.fullmatch(r'[0-9a-f]{64}', preservation_signature):
            raise HandoffError('preservation signature must be an exact SHA256')
        if state['phase'] == 'complete':
            return state
        if state['phase'] not in ('launching', 'verified'):
            raise HandoffError('executor bootstrap has not been requested')
        if preservation_signature is None:
            self.validate_bound(state)
        else:
            checkpoint = state.get('source_preservation')
            if checkpoint is not None and (not isinstance(checkpoint, dict) or checkpoint.get('signature') != preservation_signature):
                raise HandoffError('recorded preservation checkpoint changed')
            self.verify_shared_dependencies(Path(state['target']))
            self.validate_bound(state, expected_primary_signature=preservation_signature)
        self.verify_originals_gone(state)
        actual = self.verify_target(state)
        if state.get('target_observation') and actual != state['target_observation']:
            raise HandoffError('recorded executor target instances changed')
        if preservation_signature is not None:
            if self.primary_signature() != preservation_signature:
                raise HandoffError('editing source changed during checkpoint verification')
            state.setdefault('source_preservation', {'signature': preservation_signature,
                             'acknowledged_at': datetime.datetime.now(datetime.timezone.utc).isoformat()})
        state.update(phase='verified', target_observation=actual)
        self.save(state)
        self.release(state)
        if self.manager.state_path.exists() and read_json(self.manager.state_path) != self.retirement_marker(state):
            previous = read_json(self.manager.state_path)
            archived = self.retired_path(state)
            if archived.exists() and read_json(archived) != previous:
                raise HandoffError('retired generation evidence changed')
            write_json(archived, previous)
            write_json(self.manager.state_path, self.retirement_marker(state))
        state['phase'] = 'complete'
        state['completed_at'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        self.save(state)
        return state

    def release(self, state):
        owner = self.handoff(state)
        with Handoff.lock(Path(state['old']['agent']['slot_pool']['directory']) / 'rolling-controller.lock'):
            owner.pool_owner(state)
            owner.unfence(self.gates(state), state['generation'])
            owner.pool_owner(state, release=True)

    def verify_target(self, state):
        target = Path(state['target'])
        workers = self.handoff(state).snapshot(readiness_paths(state['readiness']))
        service_check(state['old'], workers)
        cohort_check(list(workers.values()))
        for role, value in workers.items():
            source_check(value)
            if (value['workspace'] != str(target) or value['revision'] != state['revision'] or
                    value['profiles'] != state['old'][role]['profiles'] or
                    value['slot_pool'] != state['old'][role]['slot_pool']):
                raise HandoffError('executor source, service or capacity changed')
            self.verify_pin(value['pid'], state)
        rows = self.primary_rows(target)
        expected = {line.split(':', 1)[0] for line in (target / 'Procfile.dev').read_text().splitlines()
                    if re.match(r'^[A-Za-z0-9_-]+:', line)}
        if set(rows) != expected or any(row['status'] != 'running' for row in rows.values()):
            raise HandoffError('complete executor supervisor is not healthy')
        snapshot = process_snapshot(Path('/proc'), time.monotonic() + 5)
        for row in rows.values():
            if row['pid'] not in snapshot or (Path('/proc') / str(row['pid']) / 'cwd').resolve(strict=True) != target:
                raise HandoffError('supervisor process identity changed')
        jobs = read_json(Path(state['readiness']) / 'paid-worker-ready-jobs')
        if jobs.get('revision') != state['revision'] or jobs.get('pid') not in snapshot:
            raise HandoffError('loaded GoodJob identity is unavailable')
        self.verify_descendant(jobs['pid'], rows['jobs']['pid'], snapshot)
        self.verify_pin(jobs['pid'], state)
        web = []
        for pid in snapshot:
            try:
                self.verify_descendant(pid, rows['web']['pid'], snapshot)
                self.verify_web_pin(pid, state, snapshot)
                self.verify_web_health(pid)
                web.append(pid)
            except (FileNotFoundError, ProcessLookupError, HandoffError):
                continue
        if len(web) != 1:
            raise HandoffError('executor web process ownership is unknown')
        supervisor = self.detached_supervisor(target)
        return {'workers': workers, 'jobs': {'pid': jobs['pid'], 'start_ticks': snapshot[jobs['pid']]['start_ticks']},
                'web': {'pid': web[0], 'start_ticks': snapshot[web[0]]['start_ticks']}, 'supervisor': supervisor}

    @staticmethod
    def verify_descendant(pid, ancestor, snapshot):
        visited = set()
        while pid in snapshot and pid not in visited:
            if pid == ancestor:
                return
            visited.add(pid)
            pid = snapshot[pid]['parent']
        raise HandoffError('executor service does not belong to its supervisor role')

    @staticmethod
    def verify_pin(pid, state):
        directory = Path('/proc') / str(pid)
        before = process_start_ticks(pid)
        environment = bounded_bytes(directory / 'environ').split(b'\0')
        pins = [value for value in environment if value.startswith(b'PAID_EXECUTOR_REVISION=')]
        if (pins != [b'PAID_EXECUTOR_REVISION=' + state['revision'].encode()] or
                directory.joinpath('cwd').resolve(strict=True) != Path(state['target']) or process_start_ticks(pid) != before):
            raise HandoffError('actual executor source or assertion disagrees')

    def verify_web_pin(self, pid, state, snapshot):
        try:
            self.verify_pin(pid, state)
            return
        except HandoffError:
            pass
        directory = Path('/proc') / str(pid)
        if any(b'=' in value for value in bounded_bytes(directory / 'environ').split(b'\0')):
            raise HandoffError('web environment has no matching executor assertion')
        parent = snapshot[pid]['parent']
        launcher = Path('/proc') / str(parent)
        arguments = bounded_bytes(launcher / 'cmdline').split(b'\0')
        arguments = [value for value in arguments if value]
        if (len(arguments) != 2 or Path(os.fsdecode(arguments[0])).name != 'bash' or
                arguments[1] != b'bin/dev-web' or launcher.joinpath('exe').resolve(strict=True).name != 'bash' or
                not re.fullmatch(r'ruby(?:\d+(?:\.\d+)*)?', directory.joinpath('exe').resolve(strict=True).name) or
                directory.joinpath('cwd').resolve(strict=True) != Path(state['target']) or
                any(path.stat().st_uid != os.getuid() for path in (directory, launcher))):
            raise HandoffError('web launch provenance is unavailable')
        self.verify_pin(parent, state)
        # Ruby may erase its original environment storage when expanding its title.
        # Retain the pinned launcher only while both process identities stay fixed.
        for observed in (parent, pid):
            if process_record(Path('/proc'), observed) != snapshot[observed]:
                raise HandoffError('web launch identity changed')

    @staticmethod
    def verify_web_health(pid):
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
            raise HandoffError('web health listener is not owned by the target')
        connection = http.client.HTTPConnection('127.0.0.1', 3000, timeout=5)
        try:
            connection.request('GET', '/up')
            response = connection.getresponse()
            if response.status != 200:
                raise HandoffError('executor web health failed')
        finally:
            connection.close()

    @staticmethod
    def detached_supervisor(target):
        matches = []
        for path in Path('/proc').iterdir():
            if not path.name.isdigit():
                continue
            try:
                if path.stat().st_uid != os.getuid() or path.joinpath('cwd').resolve(strict=True) != target:
                    continue
                args = bounded_bytes(path / 'cmdline').split(b'\0')
                if len(args) < 2 or Path(os.fsdecode(args[0])).name != 'overmind' or args[1] != b'start':
                    continue
                pid = int(path.name)
                session = os.getsid(pid)
                if session == os.getsid(0):
                    raise HandoffError('executor supervisor is not detached')
                matches.append({'pid': pid, 'start_ticks': process_start_ticks(pid), 'session': session})
            except (FileNotFoundError, ProcessLookupError):
                continue
        if len(matches) != 1:
            raise HandoffError('detached executor supervisor identity is unavailable')
        ExecutorHandoff.verify_supervisor_socket(target / '.overmind.sock', matches[0]['pid'])
        return matches[0]

    @staticmethod
    def verify_supervisor_socket(path, pid):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            connection.settimeout(5)
            connection.connect(str(path))
            peer, user, _ = struct.unpack('3i', connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
            if peer != pid or user != os.getuid():
                raise HandoffError('supervisor socket belongs to another process')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--workspace', required=True, type=Path)
    parser.add_argument('--mode', choices=('prepare', 'drain', 'launch-plan', 'finish', 'recover', 'abort'), required=True)
    parser.add_argument('--target-workspace', type=Path)
    parser.add_argument('--revision')
    parser.add_argument('--readiness', type=Path)
    parser.add_argument('--verification', type=Path)
    parser.add_argument('--preservation-signature')
    arguments = parser.parse_args()
    manager = Generations(arguments.workspace)
    try:
        if arguments.preservation_signature is not None and arguments.mode != 'finish':
            raise HandoffError('preservation checkpoints require finish')
        private_directory(manager.directory)
        with Handoff.lock(manager.directory / 'update.lock'):
            executor = ExecutorHandoff(manager)
            if arguments.mode == 'prepare':
                if any(value is None for value in (arguments.target_workspace, arguments.revision, arguments.readiness, arguments.verification)):
                    raise HandoffError('prepare requires the target, revision, readiness and verification')
                result = executor.prepare(arguments.target_workspace, arguments.revision, arguments.readiness, arguments.verification)
            else:
                if any(value is not None for value in (arguments.target_workspace, arguments.revision, arguments.readiness, arguments.verification)):
                    raise HandoffError('recovery uses only the recorded target; target arguments require prepare')
                if arguments.mode == 'finish' and arguments.preservation_signature is not None:
                    result = executor.finish(preservation_signature=arguments.preservation_signature)
                else:
                    result = getattr(executor, arguments.mode.replace('-', '_'))()
        print(json.dumps(result, sort_keys=True))
        return 0
    except (HandoffError, AdmissionError, OSError, ValueError, KeyError, TypeError, StopIteration, subprocess.SubprocessError) as error:
        print(json.dumps({'status': 'deferred', 'reason': str(error) if isinstance(error, HandoffError) else type(error).__name__}), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
