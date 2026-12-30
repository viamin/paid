"""Own a bounded GoodJob cron producer window for executor transitions.

The executor coordinator deliberately does not pause project scheduling.
This separate tool implements the reviewed bounded producer drain: capture an
exact per-key enabled baseline, pause the currently enabled cron producers
except a retained critical set through the public CronEntry API, and restore
the exact owned baseline through a detached controller no later than a fixed
deadline recorded at open. GoodJob consults its per-key cron override arrays
on every firing, independently of its queue-pause setting, so a paused
producer stops dispatching without touching in-flight jobs or workers.

Exit 1 is a deferred window; no entry changed.

@spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
import uuid
from pathlib import Path

from dev_executor_generations import BOOTSTRAP_ENVIRONMENT_OVERRIDES
from rolling_worker_handoff import Handoff, HandoffError, read_json
from worker_admission import process_start_ticks, write_json

RETAINED_PRODUCERS = ('docker_orphan_cleanup',)
MIN_DEADLINE_SECONDS = 60
MAX_DEADLINE_SECONDS = 3600
DEFAULT_DEADLINE_SECONDS = 1800
DEFAULT_WATCH_INTERVAL_SECONDS = 5
MAX_WATCH_INTERVAL_SECONDS = 60
MAX_BASELINE_ENTRIES = 4096
MAX_JOURNAL_BYTES = 3 * 1024 * 1024
KEY_PATTERN = r'[A-Za-z0-9_-]{1,200}'
BASELINE_MARKER = 'producer_baseline:'
PAUSE_MARKER = 'producer_paused:'
RESTORE_MARKER = 'producer_restored:'

DATABASE_PROBE = """
require "digest"
require "json"
raise "Development producer window required" unless Rails.env.development?
def producer_database_identity
  connection = GoodJob::Setting.connection
  identity = connection.select_rows(<<~SQL).first
    SELECT current_database(), inet_server_addr()::text, inet_server_port(), current_schema(), oid
    FROM pg_database WHERE datname = current_database()
  SQL
  # Unix sockets have no server address; retain their configured endpoint.
  config = GoodJob::Setting.connection_db_config.configuration_hash
  identity.concat([config[:host], config[:port]]) if identity[1].nil?
  Digest::SHA256.hexdigest(JSON.generate(identity))
end
"""

BASELINE_PROBE = DATABASE_PROBE + '''
database_identity = producer_database_identity
enabled = GoodJob::Setting.find_by(key: GoodJob::Setting::CRON_KEYS_ENABLED)&.value || []
entries = GoodJob::CronEntry.all.map do |entry|
  { "key" => entry.key.to_s, "enabled_by_default" => entry.enabled_by_default?, "enabled" => entry.enabled?,
    "explicitly_enabled" => enabled.include?(entry.key.to_s) }
end
raise "Producer inventory exceeds its bound" if entries.length > 4096
puts "producer_baseline:" + JSON.generate({ "database_identity" => database_identity, "entries" => entries })
'''

PAUSE_PROBE = DATABASE_PROBE + '''
request = JSON.parse($stdin.read)
keys = request.fetch("entries")
paused = []
GoodJob::Setting.transaction do
  raise "Producer database changed" unless producer_database_identity == request.fetch("database_identity")
  entries = GoodJob::CronEntry.all.index_by { |entry| entry.key.to_s }
  keys.each do |key|
    entry = entries[key]
    next unless entry && entry.enabled?
    entry.disable
    paused << key
  end
end
puts "producer_paused:" + JSON.generate({ "database_identity" => request.fetch("database_identity"), "entries" => paused })
'''

RESTORE_PROBE = DATABASE_PROBE + '''
request = JSON.parse($stdin.read)
baseline = request.fetch("entries")
restored = []
absent = []
GoodJob::Setting.transaction do
  raise "Producer database changed" unless producer_database_identity == request.fetch("database_identity")
  entries = GoodJob::CronEntry.all.index_by { |entry| entry.key.to_s }
  baseline.each do |record|
    key = record.fetch("key")
    entry = entries[key]
    if entry.nil?
      absent << key
      next
    end
    enabled = GoodJob::Setting.find_or_create_by!(key: GoodJob::Setting::CRON_KEYS_ENABLED) { |setting| setting.value = [] }
    disabled = GoodJob::Setting.find_or_create_by!(key: GoodJob::Setting::CRON_KEYS_DISABLED) { |setting| setting.value = [] }
    enabled.value.delete(key)
    enabled.value << key if record.fetch("explicitly_enabled")
    disabled.value.delete(key)
    enabled.save!
    disabled.save!
    restored << key
  end
end
puts "producer_restored:" + JSON.generate({ "database_identity" => request.fetch("database_identity"),
                                           "entries" => { "restored" => restored, "absent" => absent } })
'''


class WindowError(RuntimeError):
    """The bounded producer window cannot proceed without touching entries."""


def validate_database_identity(value):
    if not isinstance(value, str) or not re.fullmatch(r'[0-9a-f]{64}', value):
        raise WindowError('malformed producer window database identity')


def validate_keys(keys, label):
    if (not isinstance(keys, list) or any(
            not isinstance(key, str) or not re.fullmatch(KEY_PATTERN, key) for key in keys) or
            len(set(keys)) != len(keys)):
        raise WindowError('malformed producer window ' + label)
    return keys


def validate_baseline(entries):
    if (not isinstance(entries, list) or not entries or len(entries) > MAX_BASELINE_ENTRIES):
        raise WindowError('producer baseline is unavailable')
    for entry in entries:
        if (not isinstance(entry, dict) or set(entry) != {'key', 'enabled_by_default', 'enabled', 'explicitly_enabled'} or
                not isinstance(entry['key'], str) or not re.fullmatch(KEY_PATTERN, entry['key']) or
                not isinstance(entry['enabled_by_default'], bool) or
                not isinstance(entry['enabled'], bool) or not isinstance(entry['explicitly_enabled'], bool)):
            raise WindowError('producer baseline is unavailable')
        if not entry['enabled_by_default'] and entry['enabled'] != entry['explicitly_enabled']:
            raise WindowError('producer baseline is unavailable')
    if len({entry['key'] for entry in entries}) != len(entries):
        raise WindowError('producer baseline is unavailable')
    return entries


def validate_restore_entries(entries):
    if not isinstance(entries, list):
        raise WindowError('malformed producer window restore request')
    for entry in entries:
        if (not isinstance(entry, dict) or set(entry) != {'key', 'enabled_by_default', 'enabled', 'explicitly_enabled'} or
                not isinstance(entry['key'], str) or not re.fullmatch(KEY_PATTERN, entry['key']) or
                not isinstance(entry['enabled_by_default'], bool) or
                not isinstance(entry['explicitly_enabled'], bool) or entry['enabled'] is not True):
            raise WindowError('malformed producer window restore request')
    if len({entry['key'] for entry in entries}) != len(entries):
        raise WindowError('malformed producer window restore request')
    return entries


def probe_output(output, marker):
    value = next((line.removeprefix(marker) for line in output.splitlines()
                  if line.startswith(marker)), None)
    if value is None:
        raise WindowError('producer window probe is unavailable')
    return json.loads(value)


def process_gone(identity):
    try:
        return process_start_ticks(identity['pid']) != identity['start_ticks']
    except (FileNotFoundError, ProcessLookupError):
        return True


def valid_process_identity(identity):
    return (isinstance(identity, dict) and set(identity) == {'pid', 'start_ticks'} and
            isinstance(identity['pid'], int) and identity['pid'] > 0 and
            isinstance(identity['start_ticks'], int) and identity['start_ticks'] > 0)


class ProducerWindow:
    def __init__(self, workspace, *, watch_interval=DEFAULT_WATCH_INTERVAL_SECONDS):
        self.root = Path(workspace).resolve(strict=True)
        (self.root / 'tmp').mkdir(parents=True, exist_ok=True)
        self.journal = self.root / 'tmp/dev-producer-window.json'
        self.lock_path = self.root / 'tmp/dev-producer-window.lock'
        self.watch_log = self.root / 'tmp/dev-producer-window.watch.log'
        self.watch_interval = watch_interval
        self.environment = {key: value for key, value in os.environ.items()
                            if not key.startswith('GIT_') and key not in BOOTSTRAP_ENVIRONMENT_OVERRIDES}

    def command(self, arguments, *, timeout=60, payload=None):
        result = subprocess.run(arguments, cwd=self.root, env=self.environment,
                                capture_output=True, timeout=timeout, check=False,
                                input=None if payload is None else json.dumps(payload).encode())
        if result.returncode:
            # Rails output can contain database details; retain only its category.
            raise WindowError('producer window operation failed: ' + Path(arguments[0]).name)
        return result.stdout.decode().strip()

    def read(self, *, allow_unbound_watcher=False):
        state = read_json(self.journal, limit=MAX_JOURNAL_BYTES)
        if (state.get('protocol') != 1 or state.get('kind') != 'goodjob-producer-window' or
                state.get('phase') not in ('active', 'restored')):
            raise WindowError('unsupported producer window journal')
        if not re.fullmatch(r'[0-9a-f]{32}', str(state.get('window_id', ''))):
            raise WindowError('malformed producer window journal')
        opened, deadline = state.get('opened_at'), state.get('deadline')
        if (not isinstance(opened, (int, float)) or not isinstance(deadline, (int, float)) or
                not opened <= deadline <= opened + MAX_DEADLINE_SECONDS + 1):
            raise WindowError('malformed producer window deadline')
        validate_keys(state.get('retained'), 'retained keys')
        validate_keys(state.get('owned'), 'owned keys')
        if set(state['retained']) & set(state['owned']):
            raise WindowError('malformed producer window keys')
        validate_database_identity(state.get('database_identity'))
        validate_baseline(state.get('baseline'))
        if not set(state['owned']) <= {entry['key'] for entry in state['baseline']}:
            raise WindowError('malformed producer window keys')
        watcher = state.get('watcher')
        if ((state['phase'] == 'active' and watcher is None and not allow_unbound_watcher) or
                (watcher is not None and not valid_process_identity(watcher))):
            raise WindowError('malformed producer window watcher')
        return state

    def present(self):
        return self.journal.exists() or self.journal.is_symlink()

    def baseline(self):
        value = probe_output(self.command(['bin/rails', 'runner', BASELINE_PROBE]), BASELINE_MARKER)
        if not isinstance(value, dict):
            raise WindowError('producer baseline is unavailable')
        validate_database_identity(value.get('database_identity'))
        return value['database_identity'], validate_baseline(value.get('entries'))

    def mutate(self, probe, marker, entries, database_identity):
        validate_database_identity(database_identity)
        value = probe_output(self.command(['bin/rails', 'runner', probe], payload={
            'database_identity': database_identity, 'entries': entries}), marker)
        if not isinstance(value, dict) or value.get('database_identity') != database_identity:
            raise WindowError('producer window database identity mismatch')
        return value.get('entries')

    def pause(self, keys, database_identity):
        validate_keys(keys, 'pause request')
        paused = validate_keys(self.mutate(PAUSE_PROBE, PAUSE_MARKER, keys, database_identity), 'pause receipt')
        if not set(paused) <= set(keys):
            raise WindowError('malformed producer window pause receipt')
        return paused

    def restore_entries(self, entries, database_identity):
        entries = validate_restore_entries(entries)
        keys = [entry['key'] for entry in entries]
        value = self.mutate(RESTORE_PROBE, RESTORE_MARKER, entries, database_identity)
        if (not isinstance(value, dict) or set(value) != {'restored', 'absent'}):
            raise WindowError('malformed producer window restoration')
        validate_keys(value['restored'], 'restored keys')
        validate_keys(value['absent'], 'absent keys')
        if set(value['restored']) & set(value['absent']) or set(value['restored']) | set(value['absent']) != set(keys):
            raise WindowError('malformed producer window restoration')
        return value

    def open(self, seconds, *, retained=()):
        if self.environment.get('RAILS_ENV', 'development') != 'development':
            raise WindowError('producer windows require the development environment')
        if not isinstance(seconds, (int, float)) or not MIN_DEADLINE_SECONDS <= seconds <= MAX_DEADLINE_SECONDS:
            raise WindowError(f'producer window deadline must be between {MIN_DEADLINE_SECONDS} and '
                              f'{MAX_DEADLINE_SECONDS} seconds')
        retained = sorted({*RETAINED_PRODUCERS, *validate_keys(list(retained), 'retained keys')})
        with Handoff.lock(self.lock_path):
            if self.present():
                state = self.read()
                if state['phase'] == 'active':
                    if time.time() < state['deadline']:
                        raise WindowError('a producer window is already active; '
                                          'release or await its restoration')
                    self.restore(state)
                    self.archive(state)
            database_identity, baseline = self.baseline()
            intended = sorted(entry['key'] for entry in baseline
                              if entry['enabled'] and entry['key'] not in retained)
            opened = time.time()
            state = {'protocol': 1, 'kind': 'goodjob-producer-window', 'phase': 'active',
                     'window_id': uuid.uuid4().hex, 'opened_at': opened,
                     'deadline': opened + seconds, 'retained': retained,
                     'baseline': baseline, 'owned': intended, 'database_identity': database_identity,
                     'owner': {'pid': os.getpid(), 'start_ticks': process_start_ticks(os.getpid())}}
            # The journal precedes the pause so a crash can never leave an
            # unrestorable pause. The watcher precedes it too: a Rails process
            # can commit its transaction yet fail before returning a receipt.
            write_json(self.journal, state)
            try:
                state['watcher'] = self.spawn_watcher(state['window_id'])
                write_json(self.journal, state)
            except Exception:
                self.journal.unlink(missing_ok=True)
                raise
            try:
                paused = self.pause(intended, database_identity)
            except Exception:
                self.restore_after_pause_failure(state)
                raise
            if paused != intended:
                state['owned'] = paused
                write_json(self.journal, state)
            return self.summary(state)

    def restore_after_pause_failure(self, state):
        try:
            self.restore(state)
        except (WindowError, OSError, ValueError, subprocess.SubprocessError):
            # The already-running watcher retains the journal and retries at
            # the fixed deadline when an uncertain pause cannot be restored.
            pass

    def release(self):
        with Handoff.lock(self.lock_path):
            if not self.present():
                raise WindowError('no producer window owns this release')
            return self.summary(self.restore(self.read()))

    def status(self):
        with Handoff.lock(self.lock_path):
            if not self.present():
                return {'phase': 'absent'}
            state = self.read()
            if state['phase'] == 'active' and time.time() >= state['deadline']:
                state = self.restore(state)
            return self.summary(state, controller_lost=state['phase'] == 'active' and process_gone(state['watcher']))

    def watch(self, window_id):
        while True:
            try:
                with Handoff.lock(self.lock_path):
                    if not self.present():
                        return 0
                    # A newly spawned watcher can acquire the lock before its
                    # parent records its identity. It must wait for that
                    # atomic replacement rather than abandoning the journal.
                    state = self.read(allow_unbound_watcher=True)
                    if state['window_id'] != window_id:
                        return 0
                    if state['phase'] == 'restored':
                        return 0
                    if state.get('watcher') is None:
                        remaining = self.watch_interval
                    else:
                        remaining = state['deadline'] - time.time()
                        if remaining <= 0:
                            try:
                                self.restore(state)
                            except (WindowError, OSError, ValueError, subprocess.SubprocessError):
                                pass
                            else:
                                return 0
                            remaining = self.watch_interval
            except BlockingIOError:
                remaining = self.watch_interval
            time.sleep(min(self.watch_interval, max(remaining, 0.05)))

    def restore(self, state):
        """Restore exactly the owned baseline; a completed restoration is a no-op."""
        if state['phase'] == 'restored':
            return state
        owned = set(state['owned'])
        baseline = [entry for entry in state['baseline'] if entry['key'] in owned]
        value = self.restore_entries(baseline, state['database_identity'])
        state.update(phase='restored', restored=value['restored'], absent=value['absent'],
                     restored_at=time.time())
        write_json(self.journal, state)
        return state

    def archive(self, state):
        write_json(self.root / ('tmp/dev-producer-window-' + state['window_id'] + '.json'), state)
        self.journal.unlink()

    def spawn_watcher(self, window_id):
        descriptor = os.open(self.watch_log, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(descriptor, 'a') as stream:
            process = subprocess.Popen(
                [sys.executable, str(Path(__file__).resolve()), '--workspace', str(self.root),
                 '--mode', 'watch', '--window', window_id,
                 '--watch-interval', str(self.watch_interval)],
                cwd=self.root, env=self.environment, stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=stream, start_new_session=True)
        return {'pid': process.pid, 'start_ticks': process_start_ticks(process.pid)}

    @staticmethod
    def summary(state, *, controller_lost=False):
        value = {key: state[key] for key in ('phase', 'window_id', 'opened_at', 'retained',
                                             'owned', 'deadline')}
        if controller_lost:
            value['phase'] = 'controller_lost'
        value['remaining_seconds'] = (None if state['phase'] == 'restored'
                                      else max(0, state['deadline'] - time.time()))
        for key in ('restored', 'absent', 'restored_at', 'owner', 'watcher'):
            if key in state:
                value[key] = state[key]
        return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--workspace', type=Path, required=True)
    parser.add_argument('--mode', choices=('open', 'status', 'release', 'watch'), required=True)
    parser.add_argument('--deadline', type=float, default=DEFAULT_DEADLINE_SECONDS,
                        help='Bounded restoration deadline in seconds for open mode')
    parser.add_argument('--retain', action='append', default=[],
                        help='Additional cron key to retain during the window')
    parser.add_argument('--window', help='The recorded window identity this watcher owns')
    parser.add_argument('--watch-interval', type=float, default=DEFAULT_WATCH_INTERVAL_SECONDS)
    arguments = parser.parse_args()
    try:
        if not 0 < arguments.watch_interval <= MAX_WATCH_INTERVAL_SECONDS:
            raise WindowError('invalid producer window watch interval')
        if arguments.mode == 'watch':
            if not re.fullmatch(r'[0-9a-f]{32}', arguments.window or ''):
                raise WindowError('watch requires its recorded window identity')
        elif arguments.window is not None:
            raise WindowError('only watch mode accepts a window identity')
        window = ProducerWindow(arguments.workspace, watch_interval=arguments.watch_interval)
        if arguments.mode == 'open':
            result = window.open(arguments.deadline, retained=arguments.retain)
        elif arguments.mode == 'status':
            result = window.status()
        elif arguments.mode == 'release':
            result = window.release()
        else:
            return window.watch(arguments.window)
        print(json.dumps(result, sort_keys=True))
        return 0
    except (WindowError, HandoffError, OSError, ValueError, KeyError, TypeError,
            subprocess.SubprocessError) as error:
        print(json.dumps({'status': 'deferred', 'reason': str(error) if isinstance(error, (WindowError, HandoffError))
                          else type(error).__name__}), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
