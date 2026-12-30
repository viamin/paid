"""@spec DEVELOPMENT-ENVIRONMENT-UPDATE-026"""
import hashlib
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

from dev_producer_window import (
    BASELINE_PROBE,
    MAX_DEADLINE_SECONDS,
    MIN_DEADLINE_SECONDS,
    PAUSE_PROBE,
    RESTORE_PROBE,
    RETAINED_PRODUCERS,
    ProducerWindow,
    WindowError,
    main,
)
from rolling_worker_handoff import Handoff, HandoffError
from worker_admission import process_start_ticks, write_json

# The shim mirrors GoodJob 4.24.1's CronEntry firing checks: per-key override
# arrays consulted on every firing, independently of any queue pause setting.
RAILS_SHIM = r"""#!/usr/bin/env python3
import hashlib
import json
import os
import sys
from pathlib import Path

root = Path.cwd()
(root / 'tmp').mkdir(exist_ok=True)
script = sys.argv[2]
arguments = sys.argv[3:]
payload = sys.stdin.read()
request = json.loads(payload) if payload else None
with (root / 'tmp/rails-calls.log').open('a') as stream:
    stream.write(json.dumps({'script': script, 'arguments': arguments, 'payload': request}) + '\n')
if (root / 'tmp/rails-fail').exists():
    print('simulated rails failure', file=sys.stderr)
    sys.exit(1)
if 'producer_paused' in script and (root / 'tmp/rails-fail-pause').exists():
    print('simulated pause failure', file=sys.stderr)
    sys.exit(1)
entries = json.loads((root / 'tmp/cron-entries.json').read_text())
store = 'other-settings.json' if os.environ.get('DATABASE_URL') == 'postgresql:///producer_other' else 'cron-settings.json'
settings_path = root / 'tmp' / store
database_identity = hashlib.sha256(str(settings_path).encode()).hexdigest()
if request and request['database_identity'] != database_identity:
    sys.exit(1)
settings = json.loads(settings_path.read_text())
enabled = list(settings['enabled'])
disabled = list(settings['disabled'])

def entry(key):
    return next((candidate for candidate in entries if candidate['key'] == key), None)

def is_enabled(candidate):
    if candidate['enabled_by_default']:
        return candidate['key'] not in disabled
    return candidate['key'] in enabled

if 'producer_baseline' in script:
    baseline = [{'key': candidate['key'], 'enabled_by_default': candidate['enabled_by_default'],
                 'enabled': is_enabled(candidate), 'explicitly_enabled': candidate['key'] in enabled}
                for candidate in entries]
    print('producer_baseline:' + json.dumps({'database_identity': database_identity, 'entries': baseline}))
elif 'producer_paused' in script:
    paused = []
    for key in request['entries']:
        candidate = entry(key)
        if candidate is None or not is_enabled(candidate):
            continue
        if key in enabled:
            enabled.remove(key)
        if key not in disabled:
            disabled.append(key)
        paused.append(key)
    settings_path.write_text(json.dumps({'enabled': enabled, 'disabled': disabled}))
    if (root / 'tmp/rails-fail-after-pause').exists():
        print('simulated rails failure after pause', file=sys.stderr)
        sys.exit(1)
    if (root / 'tmp/rails-malformed-pause-receipt').exists():
        print('producer_paused:not-json')
        sys.exit(0)
    if (root / 'tmp/rails-foreign-pause-receipt').exists():
        paused.append('not_in_baseline')
    print('producer_paused:' + json.dumps({'database_identity': database_identity, 'entries': paused}))
elif 'producer_restored' in script:
    restored = []
    absent = []
    for record in request['entries']:
        key = record['key']
        candidate = entry(key)
        if candidate is None:
            absent.append(key)
            continue
        if key in enabled:
            enabled.remove(key)
        if record['explicitly_enabled']:
            enabled.append(key)
        if key in disabled:
            disabled.remove(key)
        restored.append(key)
    settings_path.write_text(json.dumps({'enabled': enabled, 'disabled': disabled}))
    if (root / 'tmp/rails-foreign-database-receipt').exists():
        database_identity = '0' * 64
    print('producer_restored:' + json.dumps({'database_identity': database_identity,
                                             'entries': {'restored': restored, 'absent': absent}}))
else:
    print('unknown probe', file=sys.stderr)
    sys.exit(1)
"""

DEFAULT_ENTRIES = [
    {'key': 'docker_orphan_cleanup', 'enabled_by_default': True},
    {'key': 'foo', 'enabled_by_default': True},
    {'key': 'bar', 'enabled_by_default': True},
    {'key': 'scheduled_metric', 'enabled_by_default': False},
    {'key': 'already_disabled', 'enabled_by_default': True},
    {'key': 'never_enabled', 'enabled_by_default': False},
]
DEFAULT_SETTINGS = {'enabled': ['scheduled_metric', 'unrelated_enabled'],
                    'disabled': ['already_disabled', 'unrelated_disabled']}
DEFAULT_BASELINE = [
    {'key': 'docker_orphan_cleanup', 'enabled_by_default': True, 'enabled': True, 'explicitly_enabled': False},
    {'key': 'foo', 'enabled_by_default': True, 'enabled': True, 'explicitly_enabled': False},
    {'key': 'bar', 'enabled_by_default': True, 'enabled': True, 'explicitly_enabled': False},
    {'key': 'scheduled_metric', 'enabled_by_default': False, 'enabled': True, 'explicitly_enabled': True},
    {'key': 'already_disabled', 'enabled_by_default': True, 'enabled': False, 'explicitly_enabled': False},
    {'key': 'never_enabled', 'enabled_by_default': False, 'enabled': False, 'explicitly_enabled': False},
]


class ProducerWindowCases(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        (self.root / 'bin').mkdir()
        (self.root / 'bin/rails').write_text(RAILS_SHIM)
        self.root.joinpath('bin/rails').chmod(0o755)
        self.reset_shim_state()
        self.window = ProducerWindow(self.root, watch_interval=.05)
        self.window.environment['RAILS_ENV'] = 'development'
        self.module = Path(sys.modules['dev_producer_window'].__file__)

    def reset_shim_state(self):
        (self.root / 'tmp').mkdir(exist_ok=True)
        (self.root / 'tmp/cron-entries.json').write_text(json.dumps(DEFAULT_ENTRIES))
        (self.root / 'tmp/cron-settings.json').write_text(json.dumps(DEFAULT_SETTINGS))
        (self.root / 'tmp/rails-calls.log').write_text('')

    # -- fixture helpers ---------------------------------------------------

    def database_identity(self):
        return hashlib.sha256(str(self.root / 'tmp/cron-settings.json').encode()).hexdigest()

    def settings(self):
        return json.loads((self.root / 'tmp/cron-settings.json').read_text())

    def calls(self):
        text = (self.root / 'tmp/rails-calls.log').read_text().strip()
        return [json.loads(line) for line in text.splitlines() if line]

    def entry_states(self):
        settings = self.settings()
        states = {}
        for candidate in json.loads((self.root / 'tmp/cron-entries.json').read_text()):
            key = candidate['key']
            if candidate['enabled_by_default']:
                states[key] = key not in settings['disabled']
            else:
                states[key] = key in settings['enabled']
        return states

    def recorded_window(self, *, phase='active', deadline=None, owned=('foo', 'bar'),
                        window_id=None, opened=None, baseline=None):
        window_id = window_id or uuid.uuid4().hex
        opened = time.time() - 90 if opened is None else opened
        deadline = opened + 1800 if deadline is None else deadline
        state = {'protocol': 1, 'kind': 'goodjob-producer-window', 'phase': phase,
                 'window_id': window_id, 'opened_at': opened, 'deadline': deadline,
                 'retained': ['docker_orphan_cleanup'], 'baseline': baseline or DEFAULT_BASELINE,
                 'owned': list(owned), 'database_identity': self.database_identity(),
                 'owner': {'pid': os.getpid(), 'start_ticks': process_start_ticks(os.getpid())},
                 'watcher': {'pid': os.getpid(), 'start_ticks': process_start_ticks(os.getpid())}}
        write_json(self.window.journal, state)
        return state

    def watcher_process(self, state, *, watch_interval='0.05'):
        return subprocess.Popen(
            [sys.executable, str(self.module), '--workspace', str(self.root), '--mode', 'watch',
             '--window', state['window_id'], '--watch-interval', watch_interval],
            cwd=self.root, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    # -- cases --------------------------------------------------------------

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_open_pauses_every_enabled_producer_except_the_retained_critical_set(self):
        result = self.window.open(120)
        settings = self.settings()
        self.assertEqual(result['phase'], 'active')
        self.assertEqual(result['owned'], ['bar', 'foo', 'scheduled_metric'])
        self.assertEqual(settings['disabled'],
                         ['already_disabled', 'unrelated_disabled', 'bar', 'foo',
                          'scheduled_metric'])
        self.assertEqual(settings['enabled'], ['unrelated_enabled'])
        self.assertEqual(self.entry_states(), {
            'docker_orphan_cleanup': True, 'foo': False, 'bar': False,
            'scheduled_metric': False, 'already_disabled': False, 'never_enabled': False})
        self.kill_watcher()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_opened_window_watcher_retries_lock_contention_and_restores_at_the_deadline(self):
        state = self.window.open(120)
        watcher = state['watcher']
        self.assertNotEqual(os.getsid(watcher['pid']), os.getsid(os.getpid()))
        self.assertGreaterEqual(state['deadline'] - state['opened_at'], MIN_DEADLINE_SECONDS)
        with Handoff.lock(self.window.lock_path):
            active = json.loads(self.window.journal.read_text())
            active.update(opened_at=time.time() - 61, deadline=time.time() - .01)
            write_json(self.window.journal, active)
        pid, status = os.waitpid(watcher['pid'], 0)
        self.assertEqual(pid, watcher['pid'])
        self.assertEqual(status, 0)
        self.assertEqual(json.loads(self.window.journal.read_text())['phase'], 'restored')
        self.assertEqual(sorted(self.settings()['enabled']), sorted(DEFAULT_SETTINGS['enabled']))
        self.assertEqual(self.settings()['disabled'], DEFAULT_SETTINGS['disabled'])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_restoration_restores_exactly_owned_keys_and_preserves_unrelated_members(self):
        self.window.open(120)
        self.kill_watcher()
        result = self.window.release()
        settings = self.settings()
        self.assertEqual(result['phase'], 'restored')
        self.assertEqual(sorted(settings['enabled']), sorted(DEFAULT_SETTINGS['enabled']))
        self.assertEqual(settings['disabled'], DEFAULT_SETTINGS['disabled'])
        self.assertEqual(self.entry_states(), {
            'docker_orphan_cleanup': True, 'foo': True, 'bar': True,
            'scheduled_metric': True, 'already_disabled': False, 'never_enabled': False})

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_restoration_preserves_owned_default_enabled_membership(self):
        settings = self.settings()
        settings['enabled'].insert(0, 'foo')
        (self.root / 'tmp/cron-settings.json').write_text(json.dumps(settings))
        self.window.open(120)
        self.kill_watcher()
        self.window.release()
        self.assertEqual(sorted(self.settings()['enabled']), ['foo', 'scheduled_metric', 'unrelated_enabled'])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_release_after_a_completed_restoration_is_a_no_op(self):
        self.window.open(120)
        self.kill_watcher()
        self.window.release()
        calls = len(self.calls())
        result = self.window.release()
        self.assertEqual(result['phase'], 'restored')
        self.assertEqual(len(self.calls()), calls)
        self.assertEqual(self.settings()['disabled'], ['already_disabled', 'unrelated_disabled'])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_status_restores_an_expired_window_before_reporting(self):
        state = self.recorded_window(deadline=time.time() - 1)
        result = self.window.status()
        self.assertEqual(result['phase'], 'restored')
        self.assertEqual(json.loads(self.window.journal.read_text())['phase'], 'restored')
        self.assertEqual([entry['key'] for entry in self.calls()[-1]['payload']['entries']], state['owned'])
        self.assertEqual(sorted(self.settings()['enabled']), sorted(DEFAULT_SETTINGS['enabled']))
        self.assertEqual(self.settings()['disabled'], DEFAULT_SETTINGS['disabled'])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_status_reports_a_lost_controller_before_the_deadline(self):
        state = self.recorded_window()
        state['watcher']['start_ticks'] += 1
        write_json(self.window.journal, state)
        result = self.window.status()
        self.assertEqual(result['phase'], 'controller_lost')
        self.assertEqual(result['window_id'], state['window_id'])
        self.assertEqual(sorted(self.settings()['enabled']), sorted(DEFAULT_SETTINGS['enabled']))
        self.assertEqual(self.settings()['disabled'], DEFAULT_SETTINGS['disabled'])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_the_detached_controller_restores_after_the_deadline_without_the_operator(self):
        state = self.recorded_window(deadline=time.time() - 0.5)
        watcher = self.watcher_process(state)
        stdout, stderr = watcher.communicate(timeout=30)
        self.assertEqual(watcher.returncode, 0, stderr + stdout)
        self.assertEqual(json.loads(self.window.journal.read_text())['phase'], 'restored')
        self.assertEqual(self.settings(), DEFAULT_SETTINGS)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_the_detached_controller_exits_without_action_once_restored(self):
        state = self.recorded_window(phase='restored')
        calls = len(self.calls())
        watcher = self.watcher_process(state)
        stdout, stderr = watcher.communicate(timeout=30)
        self.assertEqual(watcher.returncode, 0, stderr + stdout)
        self.assertEqual(len(self.calls()), calls)
        self.assertEqual(json.loads(self.window.journal.read_text())['phase'], 'restored')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_the_watcher_binds_to_its_recorded_window_identity(self):
        state = self.recorded_window(deadline=time.time() - 0.5)
        watcher = self.watcher_process({**state, 'window_id': uuid.uuid4().hex})
        stdout, stderr = watcher.communicate(timeout=30)
        self.assertEqual(watcher.returncode, 0, stderr + stdout)
        self.assertEqual(self.calls(), [])
        self.assertEqual(json.loads(self.window.journal.read_text())['phase'], 'active')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_watcher_waits_for_its_identity_before_restoring_an_expired_window(self):
        state = self.recorded_window(deadline=time.time() - 0.5)
        state.pop('watcher')
        write_json(self.window.journal, state)
        started = threading.Event()
        original_read = self.window.read

        def read(*, allow_unbound_watcher=False):
            value = original_read(allow_unbound_watcher=allow_unbound_watcher)
            if allow_unbound_watcher and value.get('watcher') is None:
                started.set()
            return value

        result = []
        with patch.object(self.window, 'read', side_effect=read):
            watcher = threading.Thread(target=lambda: result.append(self.window.watch(state['window_id'])))
            watcher.start()
            self.assertTrue(started.wait(timeout=10))
            state['watcher'] = {'pid': os.getpid(), 'start_ticks': process_start_ticks(os.getpid())}
            write_json(self.window.journal, state)
            watcher.join(timeout=10)

        self.assertFalse(watcher.is_alive())
        self.assertEqual(result, [0])
        self.assertEqual(json.loads(self.window.journal.read_text())['phase'], 'restored')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_open_recovers_and_archives_an_expired_window_before_opening_a_new_one(self):
        state = self.recorded_window(deadline=time.time() - 1)
        result = self.window.open(120)
        archived = self.root / ('tmp/dev-producer-window-' + state['window_id'] + '.json')
        self.assertEqual(json.loads(archived.read_text())['phase'], 'restored')
        self.assertNotEqual(result['window_id'], state['window_id'])
        self.assertEqual(result['phase'], 'active')
        self.assertEqual(self.settings()['disabled'],
                         ['already_disabled', 'unrelated_disabled', 'bar', 'foo',
                          'scheduled_metric'])
        self.kill_watcher()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_open_refuses_a_concurrent_active_window_without_new_probes(self):
        self.recorded_window()
        calls = len(self.calls())
        with self.assertRaisesRegex(WindowError, 'already active'):
            self.window.open(120)
        self.assertEqual(len(self.calls()), calls)
        self.assertEqual(json.loads(self.window.journal.read_text())['phase'], 'active')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_malformed_or_foreign_journals_defer_without_touching_entries(self):
        self.recorded_window()
        reference = self.window.journal.read_text()
        self.window.journal.unlink()
        mutations = (
            reference.replace('"protocol": 1', '"protocol": 2'),
            reference.replace('goodjob-producer-window', 'foreign-window'),
            reference.replace(self.database_identity(), ''),
            reference.replace('"phase": "active"', '"phase": "unknown"'),
            reference.replace('"deadline": ', '"deadline": "x", "unused": '),
            reference.replace('"owned": ["foo", "bar"]', '"owned": ["foo", "bar", "foo"]'),
        )
        for text in mutations:
            self.window.journal.write_text(text)
            self.window.journal.chmod(0o600)
            for action in (self.window.status, self.window.release):
                with self.assertRaises((WindowError, HandoffError, ValueError, OSError)):
                    action()
        self.window.journal.unlink()
        self.window.journal.symlink_to(self.root / 'tmp/cron-entries.json')
        with self.assertRaises((WindowError, HandoffError, OSError)):
            self.window.status()
        self.window.journal.unlink()
        self.recorded_window()
        self.window.journal.chmod(0o644)
        with self.assertRaises((WindowError, HandoffError, OSError)):
            self.window.status()
        self.assertEqual(self.calls(), [])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_a_maximum_inventory_journal_is_readable(self):
        baseline = [{'key': 'producer_' + str(index), 'enabled_by_default': True, 'enabled': True,
                     'explicitly_enabled': False}
                    for index in range(4096)]
        self.recorded_window(baseline=baseline, owned=(baseline[0]['key'],))
        self.assertGreater(self.window.journal.stat().st_size, 65536)
        self.assertEqual(self.window.read()['baseline'], baseline)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_non_development_environment_defers_before_any_probe(self):
        self.window.environment['RAILS_ENV'] = 'production'
        with self.assertRaisesRegex(WindowError, 'development'):
            self.window.open(120)
        self.assertEqual(self.calls(), [])
        self.assertFalse(self.window.journal.exists())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_failed_probe_evidence_defers_without_a_journal(self):
        (self.root / 'tmp/rails-fail').write_text('')
        with self.assertRaisesRegex(WindowError, 'operation failed'):
            self.window.open(120)
        self.assertFalse(self.window.journal.exists())
        self.assertEqual(self.settings(), DEFAULT_SETTINGS)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_a_pause_failure_after_mutation_restores_the_owned_baseline(self):
        (self.root / 'tmp/rails-fail-after-pause').write_text('')
        with self.assertRaisesRegex(WindowError, 'operation failed'):
            self.window.open(120)
        state = json.loads(self.window.journal.read_text())
        self.assertEqual(state['phase'], 'restored')
        self.assertEqual(sorted(self.settings()['enabled']), sorted(DEFAULT_SETTINGS['enabled']))
        self.assertEqual(self.settings()['disabled'], DEFAULT_SETTINGS['disabled'])
        self.kill_watcher()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_a_malformed_pause_receipt_after_mutation_restores_the_owned_baseline(self):
        (self.root / 'tmp/rails-malformed-pause-receipt').write_text('')
        with self.assertRaises(json.JSONDecodeError):
            self.window.open(120)
        state = json.loads(self.window.journal.read_text())
        self.assertEqual(state['phase'], 'restored')
        self.assertEqual(self.settings()['disabled'], DEFAULT_SETTINGS['disabled'])
        self.kill_watcher()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_a_foreign_pause_receipt_after_mutation_restores_the_owned_baseline(self):
        (self.root / 'tmp/rails-foreign-pause-receipt').write_text('')
        with self.assertRaisesRegex(WindowError, 'pause receipt'):
            self.window.open(120)
        state = json.loads(self.window.journal.read_text())
        self.assertEqual(state['phase'], 'restored')
        self.assertEqual(state['owned'], ['bar', 'foo', 'scheduled_metric'])
        self.assertEqual(sorted(self.settings()['enabled']), sorted(DEFAULT_SETTINGS['enabled']))
        self.assertEqual(self.settings()['disabled'], DEFAULT_SETTINGS['disabled'])
        self.kill_watcher()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_deadline_bounds_are_validated_before_any_probe(self):
        for deadline in (MIN_DEADLINE_SECONDS - 1, MAX_DEADLINE_SECONDS + 1):
            with self.subTest(deadline=deadline), self.assertRaisesRegex(WindowError, 'deadline'):
                self.window.open(deadline)
        self.assertEqual(self.calls(), [])
        self.assertFalse(self.window.journal.exists())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_retained_critical_producers_cannot_be_paused(self):
        result = self.window.open(120, retained=['never_enabled'])
        self.assertEqual(result['retained'], ['docker_orphan_cleanup', 'never_enabled'])
        self.assertNotIn('never_enabled', result['owned'])
        self.assertTrue(self.entry_states()['docker_orphan_cleanup'])
        self.kill_watcher()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_retained_producers_exist_in_the_application_cron_configuration(self):
        initializer = (Path(__file__).resolve().parents[2] / 'config/initializers/good_job.rb').read_text()
        for key in RETAINED_PRODUCERS:
            with self.subTest(key=key):
                self.assertIn(f'    {key}:', initializer)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_pause_only_covers_entries_still_enabled_at_pause_time(self):
        paused = self.window.pause(['already_disabled', 'foo'], self.database_identity())
        self.assertEqual(paused, ['foo'])
        settings = self.settings()
        self.assertEqual(settings['disabled'], DEFAULT_SETTINGS['disabled'] + ['foo'])
        restored = self.window.restore_entries([DEFAULT_BASELINE[1]], self.database_identity())
        self.assertEqual(restored['restored'], ['foo'])
        self.assertEqual(restored['absent'], [])
        self.assertEqual(self.settings()['disabled'], DEFAULT_SETTINGS['disabled'])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_vanished_entries_are_reported_as_absent_at_restoration(self):
        (self.root / 'tmp/cron-entries.json').write_text(
            json.dumps([entry for entry in DEFAULT_ENTRIES if entry['key'] != 'bar']))
        restored = self.window.restore_entries([DEFAULT_BASELINE[2], DEFAULT_BASELINE[1]], self.database_identity())
        self.assertEqual(restored['restored'], ['foo'])
        self.assertEqual(restored['absent'], ['bar'])
        self.assertNotIn('bar', self.settings()['disabled'])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_the_probes_are_valid_ruby_without_loading_the_application(self):
        for name, probe in (('baseline', BASELINE_PROBE), ('pause', PAUSE_PROBE),
                            ('restore', RESTORE_PROBE)):
            with self.subTest(name=name):
                result = subprocess.run(['ruby', '--disable-gems', '-c'], input=probe,
                                        text=True, capture_output=True, check=False)
                self.assertEqual(result.returncode, 0, result.stderr)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_the_journal_is_private_and_owner_only(self):
        self.window.open(120)
        self.kill_watcher()
        information = self.window.journal.stat()
        self.assertEqual(information.st_mode & 0o777, 0o600)
        self.assertEqual(information.st_uid, os.getuid())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_cli_reports_status_and_deferred_failures_as_json(self):
        argv = ['producer-window', '--workspace', str(self.root), '--mode', 'open',
                '--deadline', '120']
        with patch.dict(os.environ, {'RAILS_ENV': 'development'}), patch('sys.argv', argv), \
                redirect_stdout(io.StringIO()) as stdout, \
                redirect_stderr(io.StringIO()) as stderr:
            self.assertEqual(main(), 0, stderr.getvalue())
        self.assertEqual(json.loads(stdout.getvalue())['phase'], 'active')
        self.kill_watcher()
        with patch('sys.argv', ['producer-window', '--workspace', str(self.root), '--mode', 'status']), \
                redirect_stdout(io.StringIO()) as stdout, redirect_stderr(io.StringIO()) as stderr:
            self.assertEqual(main(), 0, stderr.getvalue())
            self.assertEqual(json.loads(stdout.getvalue())['phase'], 'active')
        with patch.dict(os.environ, {'RAILS_ENV': 'development'}), \
                patch('sys.argv', ['producer-window', '--workspace', str(self.root), '--mode', 'open']), \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()) as stderr:
            self.assertEqual(main(), 1)
            self.assertIn('already active', json.loads(stderr.getvalue())['reason'])
        with patch('sys.argv', ['producer-window', '--workspace', str(self.root), '--mode', 'watch']), \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()) as stderr:
            self.assertEqual(main(), 1)
            self.assertIn('window identity', json.loads(stderr.getvalue())['reason'])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_changed_database_defers_release_and_expired_status(self):
        self.window.open(120)
        self.kill_watcher()
        original = self.settings()
        other = self.root / 'tmp/other-settings.json'
        other.write_text(json.dumps(DEFAULT_SETTINGS))
        changed = ProducerWindow(self.root)
        changed.environment['DATABASE_URL'] = 'postgresql:///producer_other'
        for action in (changed.release, changed.status):
            with self.subTest(action=action.__name__):
                state = json.loads(self.window.journal.read_text())
                state.update(opened_at=time.time() - 61, deadline=time.time() - 1)
                write_json(self.window.journal, state)
                before = self.window.journal.read_bytes()
                with self.assertRaises(WindowError):
                    action()
                self.assertEqual(self.window.journal.read_bytes(), before)
                self.assertEqual(self.settings(), original)
                self.assertEqual(json.loads(other.read_text()), DEFAULT_SETTINGS)
        self.assertEqual(self.window.release()['phase'], 'restored')
        self.assertEqual(self.settings()['disabled'], DEFAULT_SETTINGS['disabled'])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_large_inventory_round_trips_release_and_expiry(self):
        entries = [{'key': 'producer_' + str(index) + '_' + 'x' * 180, 'enabled_by_default': True}
                   for index in range(1500)]
        (self.root / 'tmp/cron-entries.json').write_text(json.dumps(entries))
        for mode in ('release', 'expiry'):
            with self.subTest(mode=mode):
                self.window.open(120)
                self.kill_watcher()
                self.assertEqual(len(self.settings()['disabled']), 1502)
                if mode == 'release':
                    self.window.release()
                else:
                    state = json.loads(self.window.journal.read_text())
                    state.update(opened_at=time.time() - 61, deadline=time.time() - 1)
                    write_json(self.window.journal, state)
                    watcher = self.watcher_process(state)
                    try:
                        stdout, stderr = watcher.communicate(timeout=30)
                        self.assertEqual(watcher.returncode, 0, stderr + stdout)
                    finally:
                        if watcher.poll() is None:
                            watcher.kill()
                            watcher.communicate()
                self.assertEqual(self.settings(), DEFAULT_SETTINGS)
                self.assertEqual(self.window.read()['phase'], 'restored')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_foreign_database_receipt_does_not_complete_journal(self):
        self.window.open(120)
        self.kill_watcher()
        before = self.window.journal.read_bytes()
        (self.root / 'tmp/rails-foreign-database-receipt').touch()
        with self.assertRaisesRegex(WindowError, 'database identity mismatch'):
            self.window.release()
        self.assertEqual(self.window.journal.read_bytes(), before)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
    def test_pause_rejects_database_change_since_baseline(self):
        identity, _ = self.window.baseline()
        other = self.root / 'tmp/other-settings.json'
        other.write_text(json.dumps(DEFAULT_SETTINGS))
        self.window.environment['DATABASE_URL'] = 'postgresql:///producer_other'
        with self.assertRaises(WindowError):
            self.window.pause(['foo'], identity)
        self.assertEqual(self.settings(), DEFAULT_SETTINGS)
        self.assertEqual(json.loads(other.read_text()), DEFAULT_SETTINGS)

    # -- helpers ------------------------------------------------------------

    def kill_watcher(self):
        state = json.loads(self.window.journal.read_text())
        watcher = state.get('watcher')
        if watcher:
            self.terminate(watcher['pid'])

    def terminate(self, pid):
        try:
            os.kill(pid, 15)
        except ProcessLookupError:
            return
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            try:
                text = (Path('/proc') / str(pid) / 'stat').read_text()
                if text[text.rindex(')') + 2:].split()[0] == 'Z':
                    return
            except (FileNotFoundError, ProcessLookupError):
                return
            time.sleep(0.01)


if __name__ == '__main__':
    unittest.main()
