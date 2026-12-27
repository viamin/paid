"""Opt-in automatic development snapshots through the existing updater.

@spec DEVELOPMENT-ENVIRONMENT-UPDATE-024 DEVELOPMENT-ENVIRONMENT-UPDATE-025
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
from subprocess import Popen
import sys
import threading
import time

from dev_worker_snapshot import SourceSnapshot
from rolling_worker_handoff import Handoff, HandoffError, read_json, source_check
from worker_admission import AdmissionError, write_json

SETTING = 'paid.autoLocalSnapshots'


def git(root, *arguments):
    environment = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
    return subprocess.run(['git', '-C', str(root), *arguments], env=environment,
                          capture_output=True, timeout=30, check=False)


def automatic_snapshots_enabled(root):
    if os.environ.get('RAILS_ENV', 'development') != 'development' or os.environ.get('PAID_EXECUTOR_REVISION'):
        return False
    result = git(root, 'config', '--local', '--bool', '--get', SETTING)
    if result.returncode == 1:
        return False
    if result.returncode:
        raise HandoffError('automatic local snapshot setting is invalid')
    return result.stdout.strip() == b'true'


class LocalUpdates:
    def __init__(self, root):
        self.root = Path(root).resolve(strict=True)
        self.directory = self.root / 'tmp/dev-local-updates'
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = self.directory.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise HandoffError('local update directory must be private and owned by this user')
        self.path = self.directory / 'status.json'
        self.state_error = None
        self.state = self.load_state()
        self.observed = None
        self.changed_at = None
        self.child = None
        self.attempt_signature = None

    def load_state(self):
        try:
            state = read_json(self.path) if self.path.exists() or self.path.is_symlink() else {}
            delay = state.get('next_attempt_at', 0)
            if type(delay) not in (int, float) or not 0 <= delay <= 2 ** 53:
                raise ValueError('invalid backoff')
            if state.get('signature') is not None and not isinstance(state['signature'], str):
                raise ValueError('invalid signature')
            if state.get('result') not in (None, 'verified', 'pending', 'deferred'):
                raise ValueError('invalid result')
            self.state_error = None
            return state
        except (HandoffError, OSError, ValueError):
            self.state_error = 'Invalid watcher observation; repair or remove tmp/dev-local-updates/status.json'
            return {'status': 'deferred', 'reason': self.state_error}

    def configure(self, enabled):
        if os.environ.get('RAILS_ENV', 'development') != 'development':
            raise HandoffError('automatic local snapshots are development-only')
        result = git(self.root, 'config', '--local', SETTING, str(enabled).lower())
        if result.returncode:
            raise HandoffError('could not save automatic local snapshot setting')

    def status(self):
        try:
            with Handoff.lock(self.directory / 'watcher.lock'):
                running = False
        except BlockingIOError:
            running = True
        return dict(self.state, enabled=automatic_snapshots_enabled(self.root), watcher_running=running)

    def publish(self, status, **values):
        observation = dict(self.state, status=status, **values)
        if observation != self.state:
            self.state = dict(observation, updated_at=time.time())
            write_json(self.path, self.state)

    def signature(self):
        return SourceSnapshot(self.root).inputs()[0]

    def generation(self):
        path = self.root / 'tmp/dev-worker-generations/current.json'
        if not path.exists() and not path.is_symlink():
            return None
        generation = read_json(path)
        phase = generation.get('phase')
        if phase in ('maintenance', 'stopped'):
            raise HandoffError('recorded maintenance requires explicit operator recovery')
        if phase not in ('active', 'starting', 'handoff', 'adopted', 'bootstrap_starting',
                          'bootstrap_draining', 'bootstrap_activating'):
            raise HandoffError('unknown generation phase')
        if not isinstance(generation.get('good_job_adoption', {}), dict):
            raise HandoffError('malformed GoodJob adoption metadata')
        return generation

    def recovery_required(self):
        generation = self.generation()
        return generation is not None and (generation['phase'] != 'active' or (
            generation.get('good_job_adoption', {}).get('status') != 'adopted' or
            generation.get('good_job_adoption', {}).get('target') != generation.get('target')))

    def adopted_snapshot(self):
        generation = self.generation()
        if generation is None or generation['phase'] != 'active' or not generation.get('local_snapshot'):
            return None
        snapshot = generation.get('snapshot', {})
        if not isinstance(snapshot, dict):
            raise HandoffError('malformed snapshot metadata')
        if snapshot.get('capture_mode') == 'commit':
            return None
        target = generation.get('target')
        signature = snapshot.get('primary_signature')
        if (not isinstance(target, str) or not re.fullmatch('[0-9a-f]{40}', target) or
                snapshot.get('revision') != target or not isinstance(signature, str) or
                not re.fullmatch('[0-9a-f]{64}', signature)):
            raise HandoffError('snapshot adoption identity is incomplete')
        jobs = generation.get('good_job_adoption', {})
        if jobs.get('status') != 'adopted' or jobs.get('target') != target:
            return None
        source = generation.get('source')
        if not isinstance(source, str) or not Path(source).is_absolute():
            raise HandoffError('snapshot source identity is incomplete')
        source_check({'workspace': source, 'revision': target,
                      'deployment_revision': 'development:' + target + ':' + hashlib.sha256(b'').hexdigest()})
        return {'signature': signature, 'revision': target}

    def finish(self, result, now):
        if result == 0:
            adopted = self.adopted_snapshot()
            if adopted is None:
                raise HandoffError('updater completed without verified full-workspace snapshot evidence')
            self.publish('verified', result='verified', next_attempt_at=0, reason=None, updater_pid=None, **adopted)
        else:
            outcome = 'pending' if result == 2 else 'deferred'
            self.publish(outcome, result=outcome, signature=self.attempt_signature,
                         next_attempt_at=now + (30 if result == 2 else 300), updater_pid=None,
                         reason='See log/dev-update/dev-update.log and the generation journal')

    def tick(self, now):
        try:
            if self.child is not None:
                result = self.child.poll()
                if result is not None:
                    self.child = None
                    self.finish(result, now)
                    return
            if self.state_error:
                self.state = self.load_state()
                if self.state_error:
                    return
            if not automatic_snapshots_enabled(self.root):
                self.observed = self.changed_at = None
                if self.child is None:
                    self.publish('disabled')
                return
            branch = git(self.root, 'branch', '--show-current')
            if branch.returncode or branch.stdout.strip() != b'main':
                raise HandoffError('automatic local snapshots require main')
            recover = self.child is None and self.recovery_required()
            if not recover:
                current = self.signature()
                if current != self.observed:
                    self.observed, self.changed_at = current, now
            if self.child is not None:
                return
            pending = self.state.get('result') == 'pending'
            same = self.state.get('signature') == self.observed
            if not recover and same and self.state.get('result') == 'verified':
                adopted = self.adopted_snapshot()
                if adopted == {'signature': self.observed, 'revision': self.state.get('revision')}:
                    return
            if (recover or pending or same) and now < self.state.get('next_attempt_at', 0):
                return
            if not recover and now - self.changed_at < 10:
                self.publish('waiting')
                return
            environment = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
            environment.update(DEV_UPDATE_TRIGGER_SOURCE='local_source_watcher', RAILS_ENV='development')
            self.child = Popen([str(self.root / 'bin/dev-update'), '--recover' if recover else '--snapshot'],
                               cwd=self.root, env=environment, stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               start_new_session=True)
            self.attempt_signature = self.state.get('signature') if recover else self.observed
            self.publish('adopting', result='pending', signature=self.attempt_signature,
                         next_attempt_at=now + 30, updater_pid=self.child.pid)
        except (HandoffError, AdmissionError, OSError, ValueError, subprocess.SubprocessError) as error:
            self.publish('deferred', result='deferred', signature=self.attempt_signature or self.observed,
                         next_attempt_at=now + 300,
                         reason=str(error) if isinstance(error, HandoffError) else type(error).__name__)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--workspace', type=Path, default=Path(__file__).resolve().parents[2])
    actions = parser.add_mutually_exclusive_group(required=True)
    for action in ('enable', 'disable', 'status', 'watch'):
        actions.add_argument('--' + action, action='store_true')
    arguments = parser.parse_args()
    try:
        watcher = LocalUpdates(arguments.workspace)
        if arguments.enable or arguments.disable:
            watcher.configure(arguments.enable)
        if not arguments.watch:
            print(json.dumps(watcher.status()))
            return 0
        stop = threading.Event()
        for signum in (signal.SIGINT, signal.SIGTERM):
            signal.signal(signum, lambda *_: stop.set())
        # The non-inheritable lock prevents duplicate watchers, not updater recovery.
        with Handoff.lock(watcher.directory / 'watcher.lock'):
            while not stop.is_set():
                watcher.tick(time.time())
                stop.wait(5)
        return 0
    except (HandoffError, AdmissionError, OSError, ValueError, subprocess.SubprocessError) as error:
        print(json.dumps({'status': 'deferred', 'reason': str(error) if isinstance(error, HandoffError)
                          else type(error).__name__}), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
