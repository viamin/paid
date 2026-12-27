"""@spec DEVELOPMENT-ENVIRONMENT-UPDATE-008"""
import json
import datetime
import hashlib
import http.client
import subprocess
import time
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch

from dev_worker_generations import Generations, compatible_changes, readiness_paths
from rolling_worker_handoff import HandoffError
from worker_admission import AdmissionError


class GenerationCases(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.manager = Generations(self.root, readiness=self.root / 'ready')
        self.manager.environment['RAILS_ENV'] = 'development'
        automatic = patch('dev_worker_generations.automatic_snapshots_enabled', return_value=False)
        automatic.start()
        self.addCleanup(automatic.stop)
        adoption = patch.object(self.manager, 'adopt_jobs', return_value=True)
        adoption.start()
        self.addCleanup(adoption.stop)
        self.manager.directory.mkdir(mode=0o700, parents=True)
        primary_environment = patch.object(self.manager, 'primary_supervisor_environment', return_value={})
        primary_environment.start()
        self.addCleanup(primary_environment.stop)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_rejects_an_incomplete_handoff(self):
        self.manager.save({'phase': 'handoff'})
        with self.assertRaisesRegex(HandoffError, 'active generation'):
            self.manager.run('startup')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_recovers_an_active_generation(self):
        state = {'phase': 'active', 'new_readiness': str(self.root / 'ready')}
        self.manager.save(state)
        with patch.object(self.manager, 'startup', return_value=0) as startup:
            self.assertEqual(self.manager.run('startup'), 0)
        startup.assert_called_once_with(state)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_cold_start_rejects_readiness_from_the_current_container(self):
        source = self.root / 'source'
        source.mkdir()
        marker = self.root / 'ready-now'
        marker.write_text('{}')
        with self.assertRaisesRegex(HandoffError, 'earlier container'):
            self.manager.verify_cold_start({'poll': marker}, {}, source)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_cold_start_rejects_a_still_running_prior_worker(self):
        source = self.root / 'source'
        source.mkdir()
        marker = self.root / 'old-ready'
        marker.write_text('{}')
        os.utime(marker, (1, 1))
        stat_text = Path(f'/proc/{os.getpid()}/stat').read_text()
        start_ticks = stat_text[stat_text.rindex(')') + 2:].split()[19]
        with self.assertRaisesRegex(HandoffError, 'worker still exists'):
            self.manager.verify_cold_start(
                {'poll': marker},
                {'poll': {'pid': os.getpid(), 'process_start_ticks': start_ticks}},
                source)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_cold_start_accepts_a_reused_prior_worker_pid(self):
        source = self.root / 'source'
        source.mkdir()
        marker = self.root / 'old-ready'
        marker.write_text('{}')
        os.utime(marker, (1, 1))
        self.manager.verify_cold_start(
            {'poll': marker},
            {'poll': {'pid': os.getpid(), 'process_start_ticks': '0'}},
            source)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_cold_start_preserves_existing_admission_owner(self):
        marker = self.root / 'old-ready'
        request = Path(str(marker) + '.admission.request')
        request.write_text('{}')
        with self.assertRaisesRegex(HandoffError, 'admission'):
            self.manager.verify_cold_start({'poll': marker}, {}, self.root)
        self.assertEqual(request.read_text(), '{}')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_cold_start_accepts_absent_prior_container_owners(self):
        source = self.root / 'source'
        source.mkdir()
        marker = self.root / 'old-ready'
        marker.write_text('{}')
        os.utime(marker, (1, 1))
        self.manager.verify_cold_start(
            {'poll': marker},
            {'poll': {'pid': 2 ** 30, 'process_start_ticks': '1'}},
            source)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def startup_fixture(self):
        generation = self.root / 'generation'
        source = generation / 'source'
        source.mkdir(parents=True)
        procfile = 'web: bin/dev-web\njobs: bin/dev-good-job-worker\nworker_poll: old\nworker_agent: old\n'
        (source / 'Procfile.dev').write_text(procfile)
        (self.root / 'Procfile.dev').write_text(procfile)
        workers = 'PAID_DEVELOPMENT_DATABASE=operating PAID_DEVELOPMENT_CABLE_DATABASE=cable PAID_WORKER_STANDBY=1 bin/dev-temporal-worker'
        (generation / 'Procfile').write_text('worker_poll: ' + workers + '\nworker_agent: ' + workers + '\n')
        state = {'phase': 'active', 'new_readiness': str(generation), 'source': str(source),
                 'target': 'a' * 40, 'signing_digest': 'b' * 64}
        state.update(generation='00000000-0000-0000-0000-000000000003', pool=str(self.root / 'pool'))
        Path(state['pool']).mkdir()
        markers = readiness_paths(generation)
        snapshot = {'workspace': str(source), 'revision': state['target'], 'pid': 2 ** 30,
                    'boot_id': '00000000-0000-0000-0000-000000000001', 'service_identity': 'c' * 64}
        def publish(boot_id=snapshot['boot_id']):
            for marker in markers.values():
                marker.write_text(json.dumps({'admission': dict(snapshot, boot_id=boot_id)}))
                marker.chmod(0o600)
        publish()
        return state, markers, snapshot, publish

    def test_startup_relaunches_pinned_workers_and_primary_separately(self):
        state, markers, snapshot, publish = self.startup_fixture()
        source = Path(state['source'])
        generation = source.parent
        def command(arguments, **options):
            if arguments[:2] == ['overmind', 'start']:
                publish('00000000-0000-0000-0000-000000000002')
                expected = source if str(source.parent / 'overmind.sock') in arguments else self.root
                self.assertEqual(options['cwd'], expected)
                self.assertEqual(options['environment']['PAID_DEVELOPMENT_DATABASE'], 'operating')
            return 'PROCESS PID STATUS\nweb 1 running\n' if arguments[:2] == ['overmind', 'status'] else ''
        controller = MagicMock()
        controller.snapshot.return_value = dict.fromkeys(markers, dict(snapshot, boot_id='00000000-0000-0000-0000-000000000002'))
        with patch('dev_worker_generations.subprocess.run', return_value=MagicMock(returncode=1)), \
                patch('dev_worker_generations.source_check'), \
                patch.object(self.manager, 'verify_cold_start'), \
                patch.object(self.manager, 'build_startup_assets'), \
                patch.object(self.manager, 'signing_probe', return_value=state['signing_digest']), \
                patch.object(self.manager, 'controller', return_value=controller), \
                patch.object(self.manager, 'verify_startup_web') as web, \
                patch.object(self.manager, 'command', side_effect=command) as execute:
            self.assertEqual(self.manager.startup(state), 0)
        web.assert_called_once_with(self.root / '.overmind.sock', self.root)
        launches = [call for call in execute.call_args_list if call.args[0][:2] == ['overmind', 'start']]
        self.assertEqual(len(launches), 2)
        self.assertNotIn('worker_poll:', (generation / 'Procfile.primary').read_text())
        self.assertFalse((generation / 'Procfile.startup').exists())
        controller.standby.assert_called_once()
        self.assertTrue(controller.new_requests.call_args.kwargs['release'])
        self.assertIn('PAID_WORKER_STANDBY=1', (generation / 'Procfile').read_text())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_does_not_report_success_for_an_unhealthy_running_web(self):
        state, markers, snapshot, publish = self.startup_fixture()
        source = Path(state['source'])
        def command(arguments, **options):
            if arguments[:2] == ['overmind', 'start']:
                publish('00000000-0000-0000-0000-000000000002')
            return 'PROCESS PID STATUS\nweb 1 running\n' if arguments[:2] == ['overmind', 'status'] else ''
        controller = MagicMock()
        controller.snapshot.return_value = dict.fromkeys(markers, dict(snapshot, boot_id='00000000-0000-0000-0000-000000000002'))
        with patch('dev_worker_generations.subprocess.run', return_value=MagicMock(returncode=1)), \
                patch('dev_worker_generations.source_check'), \
                patch.object(self.manager, 'verify_cold_start'), \
                patch.object(self.manager, 'build_startup_assets'), \
                patch.object(self.manager, 'signing_probe', return_value=state['signing_digest']), \
                patch.object(self.manager, 'controller', return_value=controller), \
                patch.object(self.manager, 'verify_web_service',
                             side_effect=HandoffError('startup web health response failed')), \
                patch('dev_worker_generations.time.monotonic', side_effect=[0, 0, 0, 1, 121]), \
                patch('dev_worker_generations.time.sleep'), \
                patch.object(self.manager, 'command', side_effect=command):
            with self.assertRaisesRegex(HandoffError, 'web health response failed'):
                self.manager.startup(state)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_a_repeated_startup_still_requires_the_owned_web_health_response(self):
        state, markers, snapshot, _publish = self.startup_fixture()
        source = Path(state['source'])
        controller = MagicMock()
        controller.snapshot.return_value = {role: dict(snapshot) for role in markers}
        with patch('dev_worker_generations.subprocess.run', return_value=MagicMock(returncode=0)), \
                patch('dev_worker_generations.source_check'), \
                patch.object(self.manager, 'controller', return_value=controller), \
                patch.object(self.manager, 'verify_startup_web') as web, \
                patch.object(self.manager, 'command', return_value='PROCESS PID STATUS\nweb 1 running\n'):
            self.assertEqual(self.manager.startup(state), 0)
        web.assert_called_once_with(self.root / '.overmind.sock', self.root)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_web_waits_within_its_budget_for_a_late_web(self):
        source = self.root / 'generation/source'
        source.mkdir(parents=True)
        attempts = []
        def service(control, recorded):
            attempts.append(control)
            if len(attempts) < 3:
                raise HandoffError('startup web listener is not owned by its service')
        with patch.object(self.manager, 'verify_web_service', side_effect=service), \
                patch('dev_worker_generations.time.sleep') as sleep:
            self.manager.verify_startup_web(self.root / '.overmind.sock', source)
        self.assertEqual(attempts, [self.root / '.overmind.sock'] * 3)
        self.assertEqual(sleep.call_count, 2)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_web_retries_transient_transport_failures(self):
        source = self.root / 'generation/source'
        source.mkdir(parents=True)
        failures = (TimeoutError('timed out'), ConnectionResetError('connection reset'),
                    http.client.RemoteDisconnected('closed'))
        for failure in failures:
            with self.subTest(failure=type(failure).__name__):
                with patch.object(self.manager, 'verify_web_service', side_effect=[failure, None]) as service, \
                        patch('dev_worker_generations.time.sleep') as sleep:
                    self.manager.verify_startup_web(self.root / '.overmind.sock', source)
                self.assertEqual(service.call_count, 2)
                sleep.assert_called_once_with(0.2)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_web_health_requires_owned_health_and_compiled_asset_responses(self):
        builds = self.root / 'app/assets/builds'
        builds.mkdir(parents=True)
        (builds / 'application.css').write_bytes(b'compiled-css')
        (builds / 'application.js').write_bytes(b'compiled-js')

        def listener(address, inode):
            return f'0: {address}:0BB8 00000000:0000 0A 0:0 0:0 0 1001 0 {inode}\n'
        cases = [
            ('an unbound service cannot pass health', '', 111, [(200, b'ok')], 'listener', []),
            ('another owner cannot lend its listener', listener('0100007F', 111), 222, [(200, b'ok')], 'listener', []),
            ('another interface cannot serve loopback health', listener('0100000A', 111), 111, [(200, b'ok')], 'listener', []),
            ('an owned listener answering 500 is unhealthy', listener('0100007F', 111), 111,
             [(500, b'bad')], 'health response', ['/up']),
            ('an empty stylesheet is not compiled', listener('0100007F', 111), 111,
             [(200, b'ok'), (200, b'')], 'compiled asset', ['/up', '/assets/application.css']),
            ('a stale stylesheet is not compiled', listener('0100007F', 111), 111,
             [(200, b'ok'), (200, b'old-css')], 'compiled asset', ['/up', '/assets/application.css']),
            ('an owned web serves health and compiled assets', listener('0100007F', 111), 111,
             [(200, b'ok'), (200, b'compiled-css'), (200, b'compiled-js')], None,
             ['/up', '/assets/application.css', '/assets/application.js']),
        ]
        for name, table, owned, responses, error, requested in cases:
            with self.subTest(name=name):
                with patch.object(Path, 'read_text', autospec=True, side_effect=lambda path: 'header\n' + table), \
                        patch.object(Path, 'iterdir', return_value=iter([Path('/proc/123/fd/7')])), \
                        patch('dev_worker_generations.os.readlink', return_value=f'socket:[{owned}]'), \
                        patch('dev_worker_generations.http.client.HTTPConnection') as client:
                    replies = []
                    for status, body in responses:
                        reply = MagicMock(status=status)
                        reply.read.return_value = body
                        replies.append(reply)
                    client.return_value.getresponse.side_effect = replies
                    if error:
                        with self.assertRaisesRegex(HandoffError, error):
                            Generations.verify_web_health(123, self.root)
                    else:
                        Generations.verify_web_health(123, self.root)
                    if requested:
                        self.assertEqual([call.args[1] for call in client.return_value.request.call_args_list], requested)
                        client.return_value.close.assert_called_once()
                    else:
                        client.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_web_ownership_requires_one_descendant_from_the_recorded_source(self):
        source = self.root / 'generation/source'
        source.mkdir(parents=True)
        snapshot = {pid: {'parent': parent, 'start_ticks': pid * 10}
                    for pid, parent in ((100, 1), (101, 100), (102, 100), (999, 1))}
        def resolved(path, strict=True):
            return source if int(path.parent.name) in (100, 101, 102, 999) else self.root
        cases = [
            ('a healthy puma descendant of the web row', {101}, source, [100, 101, 102], None),
            ('two healthy descendants are ambiguous', {101, 102}, source, [100, 101, 102], 'ownership is unknown'),
            ('an unrelated process cannot borrow web health', {999}, source, [100, 101, 102], 'ownership is unknown'),
            ('a descendant outside the recorded source is not the web', {101}, self.root, [], 'ownership is unknown'),
        ]
        for name, healthy, recorded, probed, error in cases:
            with self.subTest(name=name):
                def health(pid, _source):
                    if pid not in healthy:
                        raise HandoffError('startup web health response failed')
                def command(arguments, **options):
                    self.assertEqual(arguments[:2], ['overmind', 'status'])
                    return 'PROCESS PID STATUS\nweb 100 running\n'
                with patch.object(self.manager, 'command', side_effect=command), \
                        patch('dev_worker_generations.process_snapshot', return_value=snapshot), \
                        patch.object(Path, 'resolve', autospec=True, side_effect=resolved), \
                        patch.object(Generations, 'verify_web_health', side_effect=health) as probe:
                    if error:
                        with self.assertRaisesRegex(HandoffError, error):
                            self.manager.verify_web_service(self.root / '.overmind.sock', recorded)
                    else:
                        self.manager.verify_web_service(self.root / '.overmind.sock', recorded)
                self.assertEqual([call.args[0] for call in probe.call_args_list], probed)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_web_requires_a_running_web_row(self):
        source = self.root / 'generation/source'
        source.mkdir(parents=True)
        for status in ('PROCESS PID STATUS\nweb 100 dead\n', 'PROCESS PID STATUS\njobs 200 running\n'):
            with self.subTest(status=status):
                with patch.object(self.manager, 'command', return_value=status), \
                        patch('dev_worker_generations.process_snapshot') as scan:
                    with self.assertRaisesRegex(HandoffError, 'web service is not running'):
                        self.manager.verify_web_service(self.root / '.overmind.sock', source)
                    scan.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_does_not_report_a_dead_asset_watcher_as_success(self):
        with patch.object(self.manager, 'command', return_value='PROCESS PID STATUS\njs 123 dead\n'):
            with self.assertRaisesRegex(HandoffError, 'dead service'):
                self.manager.verify_startup_supervisors([self.root / 'overmind.sock'], self.root)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_builds_assets_from_the_primary_checkout_with_yarn_binaries(self):
        (self.root / '.gitignore').write_text('node_modules\n')
        (self.root / 'package.json').write_text(json.dumps({'scripts': {
            'build': 'startup-asset-binary', 'build:css': 'startup-asset-binary'}}))
        binaries = self.root / 'node_modules/.bin'
        binaries.mkdir(parents=True)
        binary = binaries / 'startup-asset-binary'
        binary.write_text('#!/bin/sh\nexit 0\n')
        binary.chmod(0o755)
        for arguments in (['git', 'init'], ['git', 'config', 'user.email', 'test@example.com'],
                          ['git', 'config', 'user.name', 'Test'], ['git', 'add', '.gitignore', 'package.json'],
                          ['git', 'commit', '-m', 'fixture']):
            subprocess.run(arguments, cwd=self.root, check=True, capture_output=True)
        source = self.root / 'tmp/dev-worker-generations/recovery/source'
        source.parent.mkdir(parents=True)
        subprocess.run(['git', 'worktree', 'add', '--detach', str(source), 'HEAD'],
                       cwd=self.root, check=True, capture_output=True)
        self.assertFalse((source / 'node_modules').exists())
        self.manager.build_startup_assets(self.root, dict(os.environ))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_builds_both_asset_bundles_before_launch(self):
        with patch.object(self.manager, 'command') as command:
            self.manager.build_startup_assets(self.root, {})
        self.assertEqual([call.args[0] for call in command.call_args_list],
                         [['yarn', 'build'], ['yarn', 'build:css']])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_primary_supervisor_recognizes_the_recorded_operating_source(self):
        source = self.root / 'generation/source'
        source.mkdir(parents=True)
        self.manager.environment['OVERMIND_SOCKET'] = str(self.root / '.overmind.sock')
        self.manager.save({'phase': 'active', 'source': str(source)})
        process = MagicMock()
        process.name = '1234'
        process.stat.return_value.st_uid = os.getuid()
        def file(name):
            value = MagicMock()
            if name == 'cwd':
                value.resolve.return_value = source
            elif name == 'cmdline':
                value.read_bytes.return_value = b'overmind\0start\0--socket\0' + os.fsencode(self.root / '.overmind.sock') + b'\0'
            else:
                value.read_bytes.return_value = b'RAILS_ENV=development\0'
            return value
        process.joinpath.side_effect = file
        with patch('dev_worker_generations.Path.iterdir', return_value=[process]):
            self.assertEqual(len(list(self.manager.primary_supervisors())), 1)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_worker_readiness_must_match_the_recorded_service_identity(self):
        state = {'source': str(self.root), 'target': 'a' * 40, 'new_readiness': str(self.root)}
        old = {role: {'boot_id': 'old', 'service_identity': 'a' * 64} for role in ('poll', 'agent')}
        fresh = {role: {'workspace': str(self.root), 'revision': state['target'], 'service_identity': 'b' * 64}
                 for role in old}
        controller = MagicMock()
        controller.snapshot.return_value = fresh
        with patch.object(self.manager, 'controller', return_value=controller), patch('dev_worker_generations.source_check'):
            with self.assertRaisesRegex(HandoffError, 'operating databases'):
                self.manager.verify_workers(state, previous=old)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_stale_readiness_cannot_satisfy_a_cold_start_wait(self):
        generation = self.root / 'old'
        generation.mkdir()
        old = {role: {'boot_id': 'unchanged'} for role in ('poll', 'agent')}
        for role, marker in readiness_paths(generation).items():
            marker.write_text(json.dumps({'admission': old[role]}))
            marker.chmod(0o600)
        state = {'new_readiness': str(generation)}
        with patch('dev_worker_generations.time.monotonic', side_effect=[0, 0, 121]), \
                patch('dev_worker_generations.time.sleep'), patch.object(self.manager, 'controller') as controller:
            with self.assertRaisesRegex(HandoffError, 'readiness timed out'):
                self.manager.wait_for_workers(state, previous=old)
        controller.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_failed_launch_preserves_the_previous_container_readiness(self):
        state, markers, snapshot, _publish = self.startup_fixture()
        def command(arguments, **options):
            if arguments[:2] == ['overmind', 'start']:
                raise HandoffError('launch failed')
            return ''
        with patch('dev_worker_generations.subprocess.run', return_value=MagicMock(returncode=1)), \
                patch('dev_worker_generations.source_check'), \
                patch.object(self.manager, 'verify_cold_start'), \
                patch.object(self.manager, 'build_startup_assets'), \
                patch.object(self.manager, 'signing_probe', return_value=state['signing_digest']), \
                patch.object(self.manager, 'command', side_effect=command):
            with self.assertRaisesRegex(HandoffError, 'launch failed'):
                self.manager.startup(state)
        for marker in markers.values():
            self.assertEqual(json.loads(marker.read_text())['admission'], snapshot)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_startup_rejects_unknown_supervisor_output(self):
        with patch.object(self.manager, 'command', return_value='unexpected status'):
            with self.assertRaisesRegex(AdmissionError, 'unknown supervisor status'):
                self.manager.verify_startup_supervisors([self.root / '.overmind.sock'], self.root)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_primary_supervisor_may_retain_retired_temporal_rows(self):
        status = 'PROCESS PID STATUS\nworker_poll 1 dead\nworker_agent 2 dead\nweb 3 running\n'
        with patch.object(self.manager, 'command', return_value=status):
            self.manager.verify_startup_supervisors([self.root / '.overmind.sock'], self.root)
            with self.assertRaisesRegex(HandoffError, 'dead service'):
                self.manager.verify_startup_supervisors([self.root / 'generation/overmind.sock'], self.root)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_cold_start_rejects_a_live_wrapper_before_worker_readiness(self):
        source = self.root / 'source'
        source.mkdir()
        marker = self.root / 'old-ready'
        marker.write_text('{}')
        os.utime(marker, (1, 1))
        process = MagicMock()
        process.name = '1234'
        process.stat.return_value.st_uid = os.getuid()
        process.__truediv__.return_value.resolve.return_value = source
        with patch('dev_worker_generations.Path.iterdir', return_value=[process]), \
                patch('dev_worker_generations.bounded_bytes', return_value=b'bin/dev-temporal-worker'):
            with self.assertRaisesRegex(HandoffError, 'live services'):
                self.manager.verify_cold_start({'poll': marker}, {'poll': {'pid': 2 ** 30}}, source)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_protected_cwd_is_only_required_for_potential_service_owners(self):
        marker = self.root / 'old-ready'
        marker.write_text('{}')
        os.utime(marker, (1, 1))
        process = MagicMock()
        process.name = '1234'
        process.stat.return_value.st_uid = os.getuid()
        process.__truediv__.return_value.resolve.side_effect = PermissionError('protected cwd')
        with patch('dev_worker_generations.Path.iterdir', return_value=[process]), \
                patch('dev_worker_generations.bounded_bytes', return_value=b'sleep\0' + b'10') as command:
            self.manager.verify_cold_start({'poll': marker}, {}, self.root)
            process.__truediv__.return_value.resolve.assert_not_called()
            command.return_value = b'bin/dev-temporal-worker'
            with self.assertRaises(PermissionError):
                self.manager.verify_cold_start({'poll': marker}, {}, self.root)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def test_cold_start_rejects_missing_signing_identity_before_launch(self):
        state, _markers, _snapshot, _publish = self.startup_fixture()
        state['signing_digest'] = 'missing'
        with patch('dev_worker_generations.subprocess.run', return_value=MagicMock(returncode=1)), \
                patch('dev_worker_generations.source_check'), \
                patch.object(self.manager, 'verify_cold_start'), \
                patch.object(self.manager, 'signing_probe', return_value='missing'), \
                patch.object(self.manager, 'command', return_value='') as command:
            with self.assertRaisesRegex(HandoffError, 'signing configuration changed'):
                self.manager.startup(state)
        self.assertFalse(any(call.args[0][:2] == ['overmind', 'start'] for call in command.call_args_list))

    def resolved_key(self, fingerprint='a' * 64):
        """Answer the signing probe with one resolved key."""
        return patch.object(self.manager, 'command', return_value='paid_signing:' + fingerprint)

    def operating_command(self, arguments, **_options):
        """Answer the operating probes with fixed operating configuration."""
        if arguments[0] == 'git':
            return 'a' * 40
        if arguments[0:3] == ['bundle', 'exec', 'ruby']:
            if '-rjson' in arguments:
                return '["operating_primary", "operating_cable"]'
            return 'paid_signing:' + 'a' * 64
        return ''

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_primary_supervisor_inspection_skips_an_inaccessible_process(self):
        process = MagicMock()
        process.name = '1234'
        process.stat.return_value.st_uid = os.getuid()
        process.joinpath.return_value.resolve.side_effect = PermissionError
        with patch('dev_worker_generations.Path.iterdir', return_value=[process]):
            self.assertEqual(list(self.manager.primary_supervisors()), [])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_an_unobserved_primary_environment_defers_before_sharing_the_fallback(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.write_text('stale-fallback-key')
        source = self.root / 'replacement/source'
        source.mkdir(parents=True)
        environment = {'SECRET_KEY_BASE': 'updater-only-key'}
        before = dict(environment)
        with patch.object(self.manager, 'primary_supervisor_environment', return_value=None), \
                self.resolved_key() as command:
            with self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.share_development_secret(source, environment)
        command.assert_not_called()
        self.assertEqual(environment, before)
        self.assertFalse((source / 'tmp/local_secret.txt').exists())
        self.assertEqual(primary.read_text(), 'stale-fallback-key')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_an_inaccessible_primary_environment_cannot_authorize_the_fallback(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.write_text('stale-fallback-key')
        source = self.root / 'replacement/source'
        source.mkdir(parents=True)
        process = MagicMock()
        process.name = '1234'
        process.stat.return_value.st_uid = os.getuid()
        process.joinpath.return_value.resolve.side_effect = PermissionError
        with patch.object(self.manager, 'primary_supervisor_environment',
                          side_effect=lambda: Generations.primary_supervisor_environment(self.manager)), \
                patch('dev_worker_generations.Path.iterdir', return_value=[process]), self.resolved_key() as command:
            with self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.share_development_secret(source, dict(self.manager.environment))
        command.assert_not_called()
        self.assertFalse((source / 'tmp/local_secret.txt').exists())
        self.assertEqual(primary.read_text(), 'stale-fallback-key')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_losing_primary_environment_observation_defers_before_launch(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.write_text('fixture-development-key')
        source = self.root / 'replacement/source'
        source.mkdir(parents=True)
        environment = dict(self.manager.environment)
        with self.resolved_key():
            expected = self.manager.share_development_secret(source, environment)
        with patch.object(self.manager, 'primary_supervisor_environment', return_value=None), \
                self.resolved_key() as command:
            with self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.verify_signing_configuration(source, environment, expected)
        command.assert_not_called()
        self.assertEqual((source / 'tmp/local_secret.txt').resolve(), primary)
        self.assertEqual(primary.read_text(), 'fixture-development-key')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_snapshot_links_the_primary_signing_file_before_parallel_worker_boot(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.parent.mkdir(parents=True, exist_ok=True)
        primary.write_text('fixture-development-key')
        source = self.root / 'replacement/source'
        source.mkdir(parents=True)
        with self.resolved_key():
            self.manager.share_development_secret(source, dict(self.manager.environment))
        destination = source / 'tmp/local_secret.txt'
        self.assertTrue(destination.is_symlink())
        self.assertEqual(destination.resolve(), primary.resolve())
        self.assertEqual(destination.read_text(), 'fixture-development-key')
        with self.resolved_key():
            self.manager.share_development_secret(source, dict(self.manager.environment))
        self.assertTrue(destination.is_symlink())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_an_empty_primary_signing_file_defers_instead_of_spreading_a_boot_race(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.parent.mkdir(parents=True, exist_ok=True)
        primary.touch()
        with self.assertRaisesRegex(HandoffError, 'signing'):
            self.manager.share_development_secret(self.root / 'replacement/source', dict(self.manager.environment))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_missing_fallback_signing_file_defers_without_generating_a_new_primary_key(self):
        with self.resolved_key('missing'):
            with self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.share_development_secret(self.root / 'replacement/source', dict(self.manager.environment))
        self.assertFalse((self.root / 'tmp/local_secret.txt').exists())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_explicit_environment_signing_configuration_needs_no_local_file(self):
        source = self.root / 'replacement/source'
        environment = dict(self.manager.environment)
        with patch.object(self.manager, 'primary_supervisor_environment', return_value={'SECRET_KEY_BASE': 'primary-secret'}), \
                self.resolved_key():
            self.manager.share_development_secret(source, environment)
        self.assertEqual(environment['SECRET_KEY_BASE'], 'primary-secret')
        self.assertFalse((source / 'tmp/local_secret.txt').exists())
        self.assertFalse((self.root / 'tmp/local_secret.txt').exists())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_shell_only_secret_is_not_shared_with_the_replacement_worker(self):
        source = self.root / 'replacement/source'
        environment = dict(self.manager.environment, SECRET_KEY_BASE='shell-secret')
        with self.resolved_key():
            self.manager.share_development_secret(source, environment)
        self.assertNotIn('SECRET_KEY_BASE', environment)
        self.assertFalse((source / 'tmp/local_secret.txt').exists())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_blank_primary_secret_defers_before_the_replacement_boot(self):
        source = self.root / 'replacement/source'
        with patch.object(self.manager, 'primary_supervisor_environment', return_value={'SECRET_KEY_BASE': ' '}), \
                self.resolved_key():
            with self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.share_development_secret(source, dict(self.manager.environment))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_the_signing_probe_reads_the_environment_of_the_running_primary(self):
        source = self.root / 'replacement/source'
        with patch.object(self.manager, 'primary_supervisor_environment', return_value={'SECRET_KEY_BASE': 'primary-secret'}), \
                self.resolved_key() as command:
            self.manager.share_development_secret(source, dict(self.manager.environment))
        primary_probe, worker_probe = command.call_args_list
        self.assertEqual(primary_probe.kwargs['cwd'], self.root)
        self.assertEqual(worker_probe.kwargs['cwd'], source)
        self.assertEqual(primary_probe.kwargs['environment'], worker_probe.kwargs['environment'])
        self.assertEqual(primary_probe.kwargs['environment']['SECRET_KEY_BASE'], 'primary-secret')
        self.assertNotIn('-rdotenv', primary_probe.args[0])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_replacement_key_that_differs_from_the_primary_defers_before_the_boot(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.parent.mkdir(parents=True, exist_ok=True)
        primary.write_text('fixture-development-key')
        source = self.root / 'replacement/source'
        source.mkdir(parents=True)
        def command(arguments, **options):
            digest = 'b' * 64 if options.get('cwd') == self.root else 'c' * 64
            return 'paid_signing:' + digest
        with patch.object(self.manager, 'command', side_effect=command):
            with self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.share_development_secret(source, dict(self.manager.environment))
        self.assertTrue((source / 'tmp/local_secret.txt').is_symlink())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_failing_signing_probe_defers_with_a_signing_error(self):
        source = self.root / 'replacement/source'
        with patch.object(self.manager, 'command', side_effect=HandoffError('generation operation failed: bundle')):
            with self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.share_development_secret(source, dict(self.manager.environment))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_vanished_primary_signing_file_defers_before_the_replacement_launch(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.parent.mkdir(parents=True, exist_ok=True)
        primary.write_text('fixture-development-key')
        source = self.root / 'replacement/source'
        source.mkdir(parents=True)
        with self.resolved_key():
            self.manager.share_development_secret(source, dict(self.manager.environment))
        primary.unlink()
        with self.assertRaisesRegex(HandoffError, 'signing'):
            self.manager.verify_signing_configuration(source, dict(self.manager.environment), 'a' * 64)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_an_existing_snapshot_signing_file_is_preserved_and_rejected(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.parent.mkdir(parents=True, exist_ok=True)
        primary.write_text('primary-fixture')
        source = self.root / 'replacement/source'
        destination = source / 'tmp/local_secret.txt'
        destination.parent.mkdir(parents=True)
        destination.write_text('standby-fixture')
        with self.assertRaisesRegex(HandoffError, 'signing'):
            self.manager.share_development_secret(source, dict(self.manager.environment))
        self.assertEqual(destination.read_text(), 'standby-fixture')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_symlinked_primary_fallback_file_defers_before_sharing(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.parent.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory() as directory:
            external = Path(directory) / 'key'
            external.write_text('fixture-key')
            primary.symlink_to(external)
            source = self.root / 'replacement/source'
            with self.resolved_key(), self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.share_development_secret(source, dict(self.manager.environment))
            self.assertFalse((source / 'tmp/local_secret.txt').is_symlink())
            self.assertEqual(external.read_text(), 'fixture-key')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_symlinked_primary_temporary_directory_defers_before_sharing(self):
        with tempfile.TemporaryDirectory() as directory:
            external = Path(directory) / 'local_secret.txt'
            external.write_text('fixture-key')
            (self.root / 'tmp').rename(self.root / 'original-tmp')
            (self.root / 'tmp').symlink_to(directory, target_is_directory=True)
            source = self.root / 'replacement/source'
            with self.resolved_key(), self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.share_development_secret(source, dict(self.manager.environment))
            self.assertFalse((source / 'tmp/local_secret.txt').is_symlink())
            self.assertEqual(external.read_text(), 'fixture-key')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_primary_file_replaced_by_a_symlink_defers_at_launch_verification(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.parent.mkdir(exist_ok=True)
        primary.write_text('fixture-key')
        source = self.root / 'replacement/source'
        with self.resolved_key():
            self.manager.share_development_secret(source, dict(self.manager.environment))
        with tempfile.TemporaryDirectory() as directory:
            external = Path(directory) / 'key'
            external.write_text('fixture-key')
            primary.unlink()
            primary.symlink_to(external)
            with self.resolved_key(), self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.verify_signing_configuration(source, dict(self.manager.environment), 'a' * 64)
            self.assertEqual(external.read_text(), 'fixture-key')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_primary_directory_replaced_by_a_symlink_defers_at_launch_verification(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.parent.mkdir(exist_ok=True)
        primary.write_text('fixture-key')
        source = self.root / 'replacement/source'
        with self.resolved_key():
            self.manager.share_development_secret(source, dict(self.manager.environment))
        with tempfile.TemporaryDirectory() as directory:
            external = Path(directory) / 'local_secret.txt'
            external.write_text('fixture-key')
            primary.parent.rename(self.root / 'original-tmp')
            (self.root / 'tmp').symlink_to(directory, target_is_directory=True)
            with self.resolved_key(), self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.verify_signing_configuration(source, dict(self.manager.environment), 'a' * 64)
            self.assertEqual(external.read_text(), 'fixture-key')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_signing_link_cannot_follow_an_external_temporary_directory(self):
        primary = self.root / 'tmp/local_secret.txt'
        primary.parent.mkdir(parents=True, exist_ok=True)
        primary.write_text('primary-fixture')
        source = self.root / 'replacement/source'
        source.mkdir(parents=True)
        (source / 'tmp').symlink_to(self.root / 'tmp', target_is_directory=True)
        with self.assertRaisesRegex(HandoffError, 'temporary'):
            self.manager.share_development_secret(source, dict(self.manager.environment))

    def test_only_known_compatible_paths_roll(self):
        self.assertTrue(compatible_changes(['app/services/containers/provision.rb',
                                           'app/temporal/activities/run_agent_activity.rb', 'docs/guide.md',
                                           'bin/dev-update', 'bin/lib/dev_worker_generations.py', 'bin/lib/dev_worker_snapshot.py']))
        for path in ['app/temporal/workflows/agent.rb', 'config/database.yml', 'db/migrate/new.rb',
                     'Gemfile.lock', 'bin/dev-temporal-worker', 'bin/temporal_worker', 'lib/paid/worker_admission.rb', 'unknown',
                     'Procfile.dev', 'app/services/new\nconfig/database.yml']:
            self.assertFalse(compatible_changes([path]), path)

    def test_pending_update_resumes_without_fetching_or_changing_checkout(self):
        self.manager.save({'phase': 'handoff', 'target': 'a' * 40})
        with patch.object(self.manager, 'resume', return_value=2) as resume, \
                patch.object(self.manager, 'prepare') as prepare:
            self.assertEqual(self.manager.run(), 2)
            resume.assert_called_once()
            prepare.assert_not_called()

    def test_legacy_bootstrap_can_use_original_drained_path(self):
        self.assertEqual(self.manager.run(), 3)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
    def test_local_snapshot_completion_adopts_jobs_without_updating_primary(self):
        state = {'phase': 'handoff', 'target': 'a' * 40, 'local_snapshot': True}
        with patch.object(self.manager, 'handoff', return_value='complete'), \
                patch.object(self.manager, 'update_primary') as update:
            self.assertEqual(self.manager.resume(state), 0)
            update.assert_not_called()
        self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'active')
        self.manager.adopt_jobs.assert_called_once_with(state)


    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
    def test_snapshot_temporal_workers_stay_active_while_goodjob_is_pending(self):
        state = {'phase': 'handoff', 'target': 'a' * 40, 'local_snapshot': True}
        self.manager.adopt_jobs.return_value = False
        with patch.object(self.manager, 'handoff', return_value='complete'), \
                patch.object(self.manager, 'update_primary') as update:
            self.assertEqual(self.manager.resume(state), 2)
            update.assert_not_called()
        self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'active')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
    def test_snapshot_ownership_never_reopens_primary_fences_via_ordinary_maintenance(self):
        self.manager.save({'phase': 'active', 'target': 'a' * 40, 'local_snapshot': True,
                 'good_job_adoption': {'status': 'adopted', 'target': 'a' * 40}})
        with patch.object(self.manager, 'drain') as drain:
            with self.assertRaisesRegex(HandoffError, 'coordinated source integration'):
                self.manager.run('drained')
            drain.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
    def test_rollback_restores_the_prior_source_fingerprint_binding(self):
        previous = {'source': 'old/source', 'generation': 'old', 'snapshot': {'primary_deployment_revision': 'old-primary'}, 'local_snapshot': True}
        self.manager.save({'phase': 'handoff', 'target': 'b' * 40, 'old_revision': 'a' * 40,
                           'old_readiness': 'old', 'local_snapshot': True, 'previous_source': previous})
        with patch.object(self.manager, 'handoff', return_value='rolled_back'):
            self.assertEqual(self.manager.run('rollback'), 0)
        state = json.loads(self.manager.state_path.read_text())
        self.assertEqual(state['snapshot']['primary_deployment_revision'], 'old-primary')
        self.assertEqual(state['source'], 'old/source')
        self.assertEqual(state['generation'], 'old')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
    def test_recover_finishes_a_recorded_rollback_without_forward_adoption(self):
        state = {'phase': 'handoff', 'target': 'b' * 40, 'old_revision': 'a' * 40,
                 'old_readiness': 'old', 'local_snapshot': True,
                 'previous_source': {'source': 'old/source', 'generation': 'old', 'snapshot': {'primary_deployment_revision': 'old-primary'}}}
        with patch.object(self.manager, 'handoff', return_value='rolled_back'), \
                patch.object(self.manager, 'update_primary') as update:
            self.assertEqual(self.manager.resume(state), 0)
            update.assert_not_called()
        self.assertEqual(state['target'], 'a' * 40)
        self.assertEqual(state['snapshot']['primary_deployment_revision'], 'old-primary')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_bootstrap_cannot_activate_until_both_original_instances_are_absent(self):
        state = {'phase': 'bootstrap_activating', 'bootstrap_originals': {'agent': {'pid': 100}}}
        with patch.object(self.manager, 'controller') as controller:
            controller.return_value.live.return_value = True
            with self.assertRaisesRegex(HandoffError, 'original'):
                self.manager.activate_snapshot(state)
            controller.return_value.new_requests.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_uncertain_bootstrap_stop_is_not_repeated(self):
        state = {'bootstrap_originals': {'agent': {'pid': 100}, 'poll': {'pid': 101}},
                 'bootstrap_stop_requested': ['100:200']}
        with patch.object(self.manager, 'controller') as controller, \
                patch('dev_worker_generations.stop_process') as stop:
            controller.return_value.live.return_value = True
            with self.assertRaisesRegex(HandoffError, 'uncertain'):
                self.manager.stop_bootstrap_originals(state)
            stop.assert_not_called()

    def activation_fixture(self):
        from worker_admission import write_json
        fixture = self.fixture()
        controller = fixture.make()
        old = controller.snapshot(fixture.old)
        new = controller.snapshot(fixture.new)
        for value in old.values():
            del fixture.identities[value['pid']]
        state = {'phase': 'bootstrap_activating', 'target': 'a' * 40, 'generation': 'snapshot-fixture',
                 'bootstrap_originals': old, 'bootstrap_replacement': new,
                 'bootstrap_admission_generation': 'ack-fixture', 'pool': str(fixture.root),
                 'new_readiness': str(fixture.root)}
        write_json(self.root / 'tmp/worker-admission.json', {
            'phase': 'acknowledged', 'update_phase': 'stopped', 'generation': 'ack-fixture',
            'target_revision': state['target'], 'snapshots': old})
        return fixture, controller, state

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_verified_activation_releases_only_recorded_standby_boots(self):
        fixture, controller, state = self.activation_fixture()
        with patch.object(self.manager, 'controller', return_value=controller), \
                patch.object(self.manager, 'validate_snapshot_replacement', return_value=state['bootstrap_replacement']):
            self.assertEqual(self.manager.activate_snapshot(state), 0)
        self.assertTrue(all(not Path(str(path) + '.admission.request').exists() for path in fixture.new.values()))
        self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'active')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_absent_originals_without_acknowledgement_do_not_authorize_activation(self):
        fixture, controller, state = self.activation_fixture()
        state['bootstrap_admission_generation'] = 'different'
        with patch.object(self.manager, 'controller', return_value=controller):
            with self.assertRaisesRegex(HandoffError, 'acknowledgement'):
                self.manager.activate_snapshot(state)
        self.assertTrue(all(Path(str(path) + '.admission.request').exists() for path in fixture.new.values()))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_partial_release_can_resume_for_same_boots(self):
        fixture, controller, state = self.activation_fixture()
        Path(str(fixture.new['poll']) + '.admission.request').unlink()
        with patch.object(self.manager, 'controller', return_value=controller), \
                patch.object(self.manager, 'validate_snapshot_replacement', return_value=state['bootstrap_replacement']):
            self.assertEqual(self.manager.activate_snapshot(state), 0)
        self.assertFalse(Path(str(fixture.new['agent']) + '.admission.request').exists())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_changed_replacement_cannot_finish_partial_release(self):
        fixture, controller, state = self.activation_fixture()
        new = {role: dict(value, boot_id='changed') for role, value in state['bootstrap_replacement'].items()}
        with patch.object(self.manager, 'controller', return_value=controller), \
                patch.object(self.manager, 'validate_snapshot_replacement', return_value=new):
            with self.assertRaisesRegex(HandoffError, 'boot changed'):
                self.manager.activate_snapshot(state)
        self.assertTrue(all(Path(str(path) + '.admission.request').exists() for path in fixture.new.values()))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_other_pool_owner_keeps_snapshot_fenced(self):
        fixture, controller, state = self.activation_fixture()
        (fixture.root / 'rolling-handoff.json').write_text('another owner')
        with patch.object(self.manager, 'controller', return_value=controller), \
                patch.object(self.manager, 'validate_snapshot_replacement', return_value=state['bootstrap_replacement']):
            with self.assertRaisesRegex(HandoffError, 'shared pool'):
                self.manager.activate_snapshot(state)
        self.assertTrue(all(Path(str(path) + '.admission.request').exists() for path in fixture.new.values()))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
    def test_uncaptured_upstream_revision_defers_before_snapshot_or_launch(self):
        def git(*arguments):
            if arguments == ('rev-parse', '--abbrev-ref', 'HEAD'):
                return 'main'
            return 'a' * 40 if arguments == ('rev-parse', 'HEAD') else 'b' * 40
        with patch.object(self.manager, 'git', side_effect=git), \
                patch('dev_worker_generations.SourceSnapshot') as capture, \
                patch.object(self.manager, 'start') as start:
            with self.assertRaisesRegex(HandoffError, 'integrate upstream'):
                self.manager.prepare_snapshot(None)
            capture.assert_not_called()
            start.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
    def test_explicit_snapshot_captures_only_local_source_without_fetching_upstream(self):
        fixture = self.fixture()
        old = fixture.handoff.snapshot(fixture.old)
        def git(*arguments):
            if arguments == ('rev-parse', '--abbrev-ref', 'HEAD'):
                return 'main'
            if arguments == ('rev-parse', 'HEAD'):
                return 'a' * 40
            if arguments[0] == 'diff':
                return ''
            raise AssertionError(arguments)
        with patch.object(self.manager, 'git', side_effect=git), \
                patch('dev_worker_generations.Handoff') as handoff, \
                patch('dev_worker_generations.cohort_check'), \
                patch('dev_worker_generations.SourceSnapshot') as capture, \
                patch.object(self.manager, 'primary_can_retire', return_value=True), \
                patch.object(self.manager, 'check_headroom'), patch.object(self.manager, 'check_database_headroom'), \
                patch.object(self.manager, 'resume_snapshot', return_value=2):
            handoff.return_value.snapshot.return_value = old
            capture.return_value.inputs.return_value = ('signature', {})
            capture.return_value.capture.return_value = {'revision': 'a' * 40}
            self.assertEqual(self.manager.prepare_snapshot(None, local_only=True), 2)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
    def test_initial_incompatible_snapshot_defers_before_capture_and_commit_hooks(self):
        fixture = self.fixture()
        old = fixture.handoff.snapshot(fixture.old)
        def git(*arguments):
            if arguments == ('rev-parse', '--abbrev-ref', 'HEAD'):
                return 'main'
            if arguments == ('rev-parse', 'HEAD'):
                return 'a' * 40
            if arguments[0] == 'diff':
                return ''
            raise AssertionError(arguments)
        with patch.object(self.manager, 'git', side_effect=git), \
                patch('dev_worker_generations.Handoff') as handoff, \
                patch('dev_worker_generations.cohort_check'), \
                patch('dev_worker_generations.SourceSnapshot') as capture, \
                patch.object(self.manager, 'primary_can_retire', return_value=True), \
                patch.object(self.manager, 'start') as start:
            handoff.return_value.snapshot.return_value = old
            capture.return_value.inputs.return_value = ('signature', {'app/temporal/workflows/pending.rb': None})
            with self.assertRaisesRegex(HandoffError, 'already-adopted'):
                self.manager.prepare_snapshot(None, local_only=True)
            capture.return_value.capture.assert_not_called()
            start.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
    def test_new_requests_finish_existing_goodjob_adoption_before_capturing(self):
        for mode in ('auto', 'snapshot'):
            with self.subTest(mode=mode):
                state = {'phase': 'active', 'local_snapshot': True, 'target': 'a' * 40,
                         'new_readiness': str(self.root / 'ready'),
                         'good_job_adoption': {'status': 'legacy_worker'}}
                self.manager.save(state)
                with patch.object(self.manager, 'controller') as controller, \
                        patch('dev_worker_generations.source_check'), \
                        patch.object(self.manager, 'adopt_jobs', return_value=False) as adopt, \
                        patch.object(self.manager, 'prepare_snapshot') as capture:
                    controller.return_value.snapshot.return_value = {'agent': {}, 'poll': {}}
                    self.assertEqual(self.manager.run(mode), 2)
                    adopt.assert_called_once_with(state)
                    capture.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
    def test_goodjob_adoption_for_another_target_is_still_pending(self):
        state = {'phase': 'active', 'local_snapshot': True, 'target': 'a' * 40,
                 'new_readiness': str(self.root / 'ready'),
                 'good_job_adoption': {'status': 'adopted', 'target': 'b' * 40}}
        self.manager.save(state)
        with patch.object(self.manager, 'controller') as controller, \
                patch('dev_worker_generations.source_check'), \
                patch.object(self.manager, 'adopt_jobs', return_value=False) as adopt, \
                patch.object(self.manager, 'prepare_snapshot') as capture:
            controller.return_value.snapshot.return_value = {'agent': {}, 'poll': {}}
            self.assertEqual(self.manager.run('snapshot'), 2)
            adopt.assert_called_once_with(state)
            capture.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_new_pinned_target_cannot_claim_success_while_old_goodjob_adoption_is_pending(self):
        self.manager.save({'phase': 'active', 'local_snapshot': True, 'target': 'a' * 40,
                           'good_job_adoption': {'status': 'legacy_worker'}})
        with patch.object(self.manager, 'prepare_snapshot') as capture:
            with self.assertRaisesRegex(HandoffError, 'existing GoodJob adoption'):
                self.manager.run('snapshot', revision='b' * 40)
            capture.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
    def test_unchanged_snapshot_discards_the_unrecorded_generation(self):
        previous = {'new_readiness': str(self.root / 'old')}
        fixture = self.fixture()
        old = fixture.handoff.snapshot(fixture.old)
        snapshot = {'revision': old['agent']['revision']}
        def git(*arguments):
            if arguments == ('rev-parse', '--abbrev-ref', 'HEAD'):
                return 'main'
            if arguments[0] == 'diff':
                return ''
            raise AssertionError(arguments)
        with patch.object(self.manager, 'git', side_effect=git), \
                patch('dev_worker_generations.Handoff') as handoff, \
                patch('dev_worker_generations.cohort_check'), patch('dev_worker_generations.source_check'), \
                patch('dev_worker_generations.SourceSnapshot') as capture, \
                patch.object(self.manager, 'check_headroom'), patch.object(self.manager, 'check_database_headroom'):
            handoff.return_value.snapshot.return_value = old
            capture.return_value.capture.return_value = snapshot

            self.assertEqual(self.manager.prepare_snapshot(previous, local_only=True), 0)

            destination = capture.return_value.capture.call_args.args[0]
            capture.return_value.discard.assert_called_once_with(destination)
            self.assertFalse(destination.parent.exists())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_pinned_snapshot_requires_an_existing_immutable_local_generation(self):
        with patch.object(self.manager, 'git', return_value='main'), \
                patch('dev_worker_generations.Handoff') as controller:
            with self.assertRaisesRegex(HandoffError, 'immutable'):
                self.manager.prepare_snapshot(None, local_only=True, revision='c' * 40)
            controller.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_pinned_snapshot_routes_only_explicit_requests_and_preserves_pending_target(self):
        state = {'phase': 'active', 'target': 'a' * 40, 'local_snapshot': True,
                 'good_job_adoption': {'status': 'adopted', 'target': 'a' * 40}}
        self.manager.save(state)
        with patch.object(self.manager, 'prepare_snapshot', return_value=0) as prepare:
            self.assertEqual(self.manager.run('snapshot', revision='c' * 40), 0)
            prepare.assert_called_once_with(state, local_only=True, revision='c' * 40)
        with self.assertRaisesRegex(HandoffError, 'explicit'):
            self.manager.run('auto', revision='c' * 40)
        state['phase'] = 'handoff'
        self.manager.save(state)
        with patch.object(self.manager, 'resume', return_value=2) as resume, \
                patch.object(self.manager, 'prepare_snapshot') as prepare:
            self.assertEqual(self.manager.run('snapshot', revision='c' * 40), 2)
            resume.assert_called_once_with(state)
            prepare.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_a_pinned_request_defers_against_a_recorded_bootstrap(self):
        self.manager.save({'phase': 'bootstrap_draining', 'target': 'a' * 40})
        with patch.object(self.manager, 'resume_snapshot') as resume:
            with self.assertRaisesRegex(HandoffError, 'immutable'):
                self.manager.run('snapshot', revision='c' * 40)
            resume.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_a_pinned_request_defers_against_a_drained_maintenance(self):
        self.manager.save({'phase': 'stopped', 'target': 'a' * 40})
        with patch.object(self.manager, 'drain') as drain:
            with self.assertRaisesRegex(HandoffError, 'immutable'):
                self.manager.run('snapshot', revision='c' * 40)
            drain.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_pinned_snapshot_retains_ancestry_and_cumulative_compatibility_gates(self):
        previous = {'new_readiness': str(self.root / 'old'), 'local_snapshot': True}
        fixture = self.fixture()
        old = fixture.handoff.snapshot(fixture.old)
        for mode in ('dropped_source', 'incompatible', 'compatible'):
            with self.subTest(mode=mode):
                def git(*arguments):
                    if arguments == ('rev-parse', '--abbrev-ref', 'HEAD'):
                        return 'main'
                    if arguments == ('rev-parse', 'HEAD'):
                        return 'd' * 40
                    if arguments[0] == 'rev-parse':
                        return 'c' * 40
                    if arguments[0] == 'merge-base':
                        self.assertEqual(arguments[1], '--is-ancestor')
                        self.assertIn(arguments[2], {item['revision'] for item in old.values()} | {'d' * 40})
                        self.assertEqual(arguments[3], 'c' * 40)
                        if mode == 'dropped_source':
                            raise HandoffError('not a descendant')
                        return ''
                    if arguments[0] == 'diff':
                        return 'config/pending.rb\0' if mode == 'incompatible' else 'app/services/repair.rb\0'
                    raise AssertionError(arguments)
                with patch.object(self.manager, 'git', side_effect=git), \
                        patch('dev_worker_generations.Handoff') as handoff, \
                        patch('dev_worker_generations.cohort_check'), patch('dev_worker_generations.source_check'), \
                        patch('dev_worker_generations.SourceSnapshot') as capture, \
                        patch.object(self.manager, 'check_headroom'), patch.object(self.manager, 'check_database_headroom'), \
                        patch.object(self.manager, 'resume', return_value=0) as resume:
                    handoff.return_value.snapshot.return_value = old
                    capture.return_value.capture_commit.return_value = {'revision': 'c' * 40, 'primary_deployment_revision': None}
                    if mode == 'compatible':
                        self.assertEqual(self.manager.prepare_snapshot(previous, local_only=True, revision='c' * 40), 0)
                        capture.return_value.capture_commit.assert_called_once()
                        capture.return_value.capture.assert_not_called()
                        self.assertEqual(resume.call_args.args[0]['target'], 'c' * 40)
                    else:
                        with self.assertRaises(HandoffError):
                            self.manager.prepare_snapshot(previous, local_only=True, revision='c' * 40)
                        resume.assert_not_called()
                        if mode == 'dropped_source':
                            capture.assert_not_called()
                        else:
                            capture.return_value.discard.assert_called_once()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_a_pinned_revision_must_descend_from_the_primary_head(self):
        previous = {'new_readiness': str(self.root / 'old'), 'local_snapshot': True}
        fixture = self.fixture()
        old = fixture.handoff.snapshot(fixture.old)
        checked = []

        def git(*arguments):
            if arguments == ('rev-parse', '--abbrev-ref', 'HEAD'):
                return 'main'
            if arguments == ('rev-parse', 'HEAD'):
                return 'd' * 40
            if arguments[0] == 'rev-parse':
                return 'c' * 40
            if arguments[0] == 'merge-base':
                checked.append(arguments[2])
                if arguments[2] == 'd' * 40:
                    raise HandoffError('not a descendant')
                return ''
            if arguments[0] == 'diff':
                return 'app/services/repair.rb\0'
            raise AssertionError(arguments)

        with patch.object(self.manager, 'git', side_effect=git), \
                patch('dev_worker_generations.Handoff') as handoff, \
                patch('dev_worker_generations.cohort_check'), patch('dev_worker_generations.source_check'), \
                patch('dev_worker_generations.SourceSnapshot') as capture, \
                patch.object(self.manager, 'check_headroom'), patch.object(self.manager, 'check_database_headroom'):
            handoff.return_value.snapshot.return_value = old
            capture.return_value.capture_commit.return_value = {'revision': 'c' * 40, 'primary_deployment_revision': None}
            with self.assertRaisesRegex(HandoffError, 'descend'):
                self.manager.prepare_snapshot(previous, local_only=True, revision='c' * 40)
        self.assertIn('d' * 40, checked)
        capture.return_value.capture_commit.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def test_a_failed_ancestry_check_names_the_failing_condition(self):
        previous = {'new_readiness': str(self.root / 'old'), 'local_snapshot': True}
        fixture = self.fixture()
        old = fixture.handoff.snapshot(fixture.old)

        def git(*arguments):
            if arguments == ('rev-parse', '--abbrev-ref', 'HEAD'):
                return 'main'
            if arguments == ('rev-parse', 'HEAD'):
                return 'd' * 40
            if arguments[0] == 'rev-parse':
                return 'c' * 40
            if arguments[0] == 'merge-base':
                raise HandoffError('generation operation failed: git')
            raise AssertionError(arguments)

        with patch.object(self.manager, 'git', side_effect=git), \
                patch('dev_worker_generations.Handoff') as handoff, \
                patch('dev_worker_generations.cohort_check'), patch('dev_worker_generations.source_check'):
            handoff.return_value.snapshot.return_value = old
            with self.assertRaises(HandoffError) as failure:
                self.manager.prepare_snapshot(previous, local_only=True, revision='c' * 40)
        self.assertIn('must descend from', str(failure.exception))

    def orphan_fixture(self):
        proc = self.root / 'proc'
        proc.mkdir()
        executable = self.root / 'tmux'
        executable.touch()
        def process(pid, parent, arguments, command):
            p = proc / str(pid)
            p.mkdir()
            (p / 'stat').write_text(f'{pid} (process) S {parent}')
            (p / 'comm').write_text(command)
            (p / 'cmdline').write_bytes(b'\0'.join(os.fsencode(arg) for arg in arguments) + b'\0')
            (p / 'cwd').symlink_to(self.root)
            (p / 'exe').symlink_to(executable)
        process(130, 1, ['tmux'], 'tmux: server')
        old = {}
        for index, role in enumerate(('poll', 'agent')):
            pid, wrapper, pane = 100 + index, 110 + index, 120 + index
            process(pid, wrapper, ['ruby'], 'ruby')
            process(wrapper, pane, ['bash', 'bin/dev-temporal-worker', '--mode=' + role], 'bash')
            process(pane, 130, ['sh', '/tmp/overmind-paid-fixture/worker_' + role], 'sh')
            old[role] = {'pid': pid, 'workspace': str(self.root), 'revision': 'a' * 40}
        return proc, old, process

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_verified_orphan_tmux_can_retire_workers_without_stopping_other_panes(self):
        proc, old, _process = self.orphan_fixture()
        with patch.object(self.manager, 'primary_socket_absent', return_value=True), patch.object(self.manager, 'git', return_value=''):
            self.assertTrue(self.manager.orphan_can_retire(old, proc_root=proc))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_a_live_supervisor_or_unknown_wrapper_cannot_use_orphan_retirement(self):
        proc, old, process = self.orphan_fixture()
        with patch.object(self.manager, 'primary_socket_absent', return_value=True), patch.object(self.manager, 'git', return_value=''):
            process(200, 1, ['overmind', 'start'], 'overmind')
            self.assertFalse(self.manager.orphan_can_retire(old, proc_root=proc))
            for path in (proc / '200').iterdir():
                path.unlink()
            (proc / '200').rmdir()
            (proc / '110/cmdline').write_bytes(b'unknown-wrapper\0')
            self.assertFalse(self.manager.orphan_can_retire(old, proc_root=proc))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_orphan_retirement_requires_stale_socket_and_unchanged_wrapper_source(self):
        proc, old, _process = self.orphan_fixture()
        with patch.object(self.manager, 'primary_socket_absent', return_value=False), patch.object(self.manager, 'git', return_value=''):
            self.assertFalse(self.manager.orphan_can_retire(old, proc_root=proc))
        with patch.object(self.manager, 'primary_socket_absent', return_value=True), patch.object(self.manager, 'git', return_value='changed'):
            self.assertFalse(self.manager.orphan_can_retire(old, proc_root=proc))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_drain_failure_retains_same_frozen_standby_for_recovery(self):
        new = {'agent': {'pid': 1}}
        state = {'phase': 'bootstrap_starting'}
        with patch.object(self.manager, 'start') as start, \
                patch.object(self.manager, 'controller') as controller, \
                patch.object(self.manager, 'validate_snapshot_replacement', return_value=new), \
                patch.object(self.manager, 'stop_bootstrap_originals', side_effect=HandoffError('still active')):
            with self.assertRaises(HandoffError):
                self.manager.resume_snapshot(state)
            self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'bootstrap_draining')
            with self.assertRaises(HandoffError):
                self.manager.resume_snapshot(state)
            start.assert_called_once()
            controller.return_value.standby.assert_called_once_with(new)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
    def test_recorded_local_handoff_recovery_ignores_new_primary_edits(self):
        self.manager.save({'phase': 'handoff', 'target': 'a' * 40, 'local_snapshot': True})
        with patch.object(self.manager, 'resume', return_value=2) as resume, \
                patch.object(self.manager, 'prepare_snapshot') as prepare, \
                patch.object(self.manager, 'git') as git:
            self.assertEqual(self.manager.run('recover'), 2)
            resume.assert_called_once()
            prepare.assert_not_called()
            git.assert_not_called()

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_replacement_service_mismatch_is_rejected_before_drain(self):
        fixture = self.fixture()
        controller = fixture.make()
        state = {'new_readiness': 'fixture-new', 'target': 'a' * 40,
                 'bootstrap_originals': controller.snapshot(fixture.old)}
        fixture.mutate(fixture.new['agent'], lambda value: value.update(service_identity='c' * 64))
        with patch.object(self.manager, 'controller', return_value=controller), \
                patch('dev_worker_generations.readiness_paths', return_value=fixture.new):
            with self.assertRaisesRegex(HandoffError, 'databases'):
                self.manager.validate_snapshot_replacement(state)
        self.assertEqual(fixture.signals, [])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_snapshot_source_validation_cannot_be_bypassed_by_valid_readiness(self):
        fixture = self.fixture()
        controller = fixture.make()
        state = {'new_readiness': 'fixture-new', 'target': 'a' * 40,
                 'bootstrap_originals': controller.snapshot(fixture.old)}
        with patch.object(self.manager, 'controller', return_value=controller), \
                patch('dev_worker_generations.readiness_paths', return_value=fixture.new), \
                patch('dev_worker_generations.cohort_check'), \
                patch('dev_worker_generations.source_check', side_effect=HandoffError('source changed')):
            with self.assertRaisesRegex(HandoffError, 'source changed'):
                self.manager.validate_snapshot_replacement(state)
        self.assertEqual(fixture.signals, [])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_bootstrap_sdk_acknowledgement_precedes_bound_retirement(self):
        fixture = self.fixture()
        controller = fixture.make()
        state = {'target': 'a' * 40, 'old_readiness': 'fixture-old',
                 'bootstrap_originals': controller.snapshot(fixture.old),
                 'bootstrap_replacement': controller.snapshot(fixture.new)}
        events = []
        with patch.object(self.manager, 'controller', return_value=controller), \
                patch('dev_worker_generations.readiness_paths', return_value=fixture.old), \
                patch('dev_worker_generations.cohort_check'), \
                patch('dev_worker_generations.Drain') as drain, \
                patch('dev_worker_generations.stop_process', side_effect=lambda value: (events.append('stop'), fixture.stop(value))):
            drain.return_value.generation = 'ack-fixture'
            drain.return_value.acquire.side_effect = lambda *_: events.append('acknowledged')
            self.assertEqual(self.manager.stop_bootstrap_originals(state), 0)
            self.assertEqual(events, ['acknowledged', 'stop', 'stop'])
            drain.return_value.checkpoint.assert_any_call('stopped')
            self.assertEqual(len(drain.call_args.kwargs['gate_paths']), 4)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_bootstrap_timeout_never_sends_a_stop_signal(self):
        fixture = self.fixture()
        controller = fixture.make()
        state = {'target': 'a' * 40, 'old_readiness': 'fixture-old',
                 'bootstrap_originals': controller.snapshot(fixture.old)}
        with patch.object(self.manager, 'controller', return_value=controller), \
                patch('dev_worker_generations.readiness_paths', return_value=fixture.old), \
                patch('dev_worker_generations.Drain') as drain, \
                patch('dev_worker_generations.stop_process') as stop:
            drain.return_value.acquire.side_effect = HandoffError('drain timed out')
            with self.assertRaisesRegex(HandoffError, 'timed out'):
                self.manager.stop_bootstrap_originals(state)
            stop.assert_not_called()

    def test_corrupt_owned_state_never_falls_back(self):
        self.manager.state_path.write_text('{')
        self.manager.state_path.chmod(0o600)
        with self.assertRaises(ValueError):
            self.manager.run()

    def test_failed_replacement_does_not_update_primary(self):
        state = {'phase': 'starting', 'target': 'a' * 40}
        with patch.object(self.manager, 'start', side_effect=HandoffError('startup failed')), \
                patch.object(self.manager, 'update_primary') as update:
            with self.assertRaises(HandoffError):
                self.manager.resume(state)
            update.assert_not_called()

    def test_pending_handoff_keeps_replacement_serving_without_restart(self):
        state = {'phase': 'handoff', 'target': 'a' * 40}
        with patch.object(self.manager, 'handoff', return_value='draining'), \
                patch.object(self.manager, 'update_primary') as update:
            self.assertEqual(self.manager.resume(state), 2)
            update.assert_not_called()

    def test_retirement_precedes_primary_pull_and_services(self):
        state = {'phase': 'handoff', 'target': 'a' * 40}
        events = []
        with patch.object(self.manager, 'handoff', side_effect=lambda *_: events.append('retired') or 'complete'), \
                patch.object(self.manager, 'update_primary', side_effect=lambda *_: events.append('primary')):
            self.assertEqual(self.manager.resume(state), 0)
        self.assertEqual(events, ['retired', 'primary'])
        self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'active')

    def test_primary_failure_retains_recoverable_adopted_generation(self):
        state = {'phase': 'adopted', 'target': 'a' * 40}
        self.manager.save(state)
        with patch.object(self.manager, 'update_primary', side_effect=HandoffError('restart failed')):
            with self.assertRaises(HandoffError):
                self.manager.resume(state)
        self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'adopted')

    def fixture(self):
        from rolling_worker_handoff_cases import HandoffCases
        fixture = HandoffCases()
        fixture.setUp()
        self.addCleanup(fixture.tearDown)
        return fixture

    def test_real_handoff_protocol_keeps_new_admission_open_while_old_lock_is_held(self):
        fixture = self.fixture()
        state = {'phase': 'handoff', 'target': 'a' * 40}
        with patch.object(self.manager, 'controller', side_effect=lambda *_: fixture.make()), \
                patch.object(self.manager, 'update_primary') as update:
            self.manager.timeout = 0.02
            with fixture.active(fixture.old):
                self.assertEqual(self.manager.resume(state), 2)
                self.assertEqual(fixture.signals, [])
                self.assertFalse(Path(str(fixture.new['agent']) + '.admission.request').exists())
                update.assert_not_called()
            self.manager.timeout = 2
            self.assertEqual(self.manager.resume(state), 0)
            self.assertEqual(set(fixture.signals), {100, 101})
            update.assert_called_once()

    def test_rollback_waits_for_new_activity_and_restores_original_admission(self):
        fixture = self.fixture()
        state = {'phase': 'handoff', 'target': 'a' * 40, 'old_revision': 'b' * 40,
                 'old_readiness': '/original', 'new_readiness': '/replacement'}
        with patch.object(self.manager, 'controller', side_effect=lambda *_: fixture.make()):
            self.manager.timeout = 0.02
            with fixture.active(fixture.old):
                self.assertEqual(self.manager.handoff(state), 'draining')
            self.manager.save(state)
            with fixture.active(fixture.new):
                self.assertEqual(self.manager.run('rollback'), 2)
                self.assertEqual(fixture.signals, [])
            self.manager.timeout = 2
            self.assertEqual(self.manager.run('rollback'), 0)
            self.assertEqual(set(fixture.signals), {110, 111})
            self.assertFalse(Path(str(fixture.old['agent']) + '.admission.request').exists())

    def test_retirement_recovery_does_not_repeat_termination(self):
        state = {'phase': 'maintenance', 'target': 'a' * 40, 'new_readiness': '/replacement',
                 'stop_requested': ['100:100'], 'maintenance_snapshots': {'agent': {'pid': 100}}}
        with patch.object(self.manager, 'controller') as controller, \
                patch('dev_worker_generations.stop_process') as stop:
            controller.return_value.live.return_value = True
            self.assertEqual(self.manager.drain(state), 2)
            stop.assert_not_called()
            controller.return_value.snapshot.assert_not_called()

    def test_managed_incompatible_changes_preserve_primary_and_require_maintenance(self):
        state = {'phase': 'active', 'new_readiness': str(self.root / 'old')}
        fixture = self.fixture()
        def git(*arguments):
            if arguments[0] == 'status':
                return ''
            if arguments == ('rev-parse', '--abbrev-ref', 'HEAD'):
                return 'main'
            if arguments[0] == 'diff':
                return 'db/migrate/change.rb\0'
            return 'a' * 40
        with patch.object(self.manager, 'git', side_effect=git) as calls, \
                patch('dev_worker_generations.Handoff') as handoff, \
                patch('dev_worker_generations.source_check'), patch('dev_worker_generations.cohort_check'):
            handoff.return_value.snapshot.return_value = fixture.handoff.snapshot(fixture.old)
            with self.assertRaisesRegex(HandoffError, '--drained'):
                self.manager.prepare(state)
            self.assertFalse(any(call.args[0] in ('merge', 'pull', 'worktree') for call in calls.call_args_list))

    def test_replacement_pins_operating_identity_without_persisting_secrets(self):
        self.root.joinpath('tmp').mkdir(exist_ok=True)
        self.root.joinpath('tmp/local_secret.txt').write_text('fixture-development-key')
        generation = self.root / 'replacement'
        source = generation / 'source'
        source.mkdir(parents=True)
        for path in readiness_paths(generation).values():
            path.touch()
        state = {'source': str(source), 'target': 'a' * 40, 'new_readiness': str(generation)}
        state['pool'] = str(self.root / 'operating-pool')
        self.manager.environment['DATABASE_URL'] = 'postgres://example:private-password@localhost/paid'
        self.root.joinpath('.env').write_text('PRIVATE_TOKEN=private-token')
        with patch.object(self.manager, 'command', side_effect=self.operating_command), \
                patch.object(self.manager, 'controller') as controller, \
                patch('dev_worker_generations.subprocess.run') as run, patch('dev_worker_generations.source_check'):
            run.return_value.returncode = 0
            controller.return_value.snapshot.return_value = {'agent': {'revision': 'a' * 40, 'workspace': str(source)}}
            self.manager.start(state)
        procfile = generation.joinpath('Procfile').read_text()
        self.assertIn('PAID_DEV_UPDATE_WORKSPACE=' + str(self.root), procfile)
        self.assertIn('PAID_DEVELOPMENT_DATABASE=operating_primary', procfile)
        self.assertIn('PAID_WORKER_SLOT_POOL_DIRECTORY=' + state['pool'], procfile)
        self.assertIn('PAID_WORKER_STANDBY=1', procfile)
        self.assertNotIn('private-password', procfile)
        self.assertNotIn('private-token', procfile)
        self.assertTrue(source.joinpath('.env').is_symlink())
        self.assertTrue(source.joinpath('tmp/local_secret.txt').is_symlink())
        self.assertNotIn('fixture-development-key', procfile)
        self.assertEqual(state['signing_digest'], 'a' * 64)
        self.assertNotIn('fixture-development-key', json.dumps(state))

    def test_database_capacity_failure_defers_before_replacement_boot(self):
        profiles = {'agent': {'profiles': {'agent': {}}}, 'poll': {'profiles': {'poll': {}}}}
        with patch.object(self.manager, 'command', return_value='worker_capacity:{"available": 1, "required": 20}'):
            with self.assertRaisesRegex(HandoffError, 'headroom'):
                self.manager.check_database_headroom(profiles)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_nonempty_fallback_key_change_after_verification_defers_before_launch(self):
        import hashlib
        primary = self.root / 'tmp/local_secret.txt'
        primary.parent.mkdir(exist_ok=True)
        primary.write_text('original-key')
        generation = self.root / 'replacement'
        source = generation / 'source'
        source.mkdir(parents=True)
        state = {'source': str(source), 'target': 'a' * 40,
                 'new_readiness': str(generation), 'pool': str(self.root / 'pool')}
        def command(arguments, **options):
            if arguments[0:2] == ['overmind', 'start']:
                raise HandoffError('fixture observed unsafe launch')
            if arguments[0:3] == ['bundle', 'exec', 'ruby'] and '-rjson' not in arguments:
                return 'paid_signing:' + hashlib.sha256(primary.read_bytes()).hexdigest()
            return self.operating_command(arguments, **options)
        def status(*_arguments, **_options):
            primary.write_text('replacement-key')
            return MagicMock(returncode=1)
        with patch.object(self.manager, 'command', side_effect=command) as commands, \
                patch('dev_worker_generations.subprocess.run', side_effect=status):
            with self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.start(state)
            self.assertFalse(any(call.args[0][0:2] == ['overmind', 'start'] for call in commands.call_args_list))
        self.assertEqual(primary.read_text(), 'replacement-key')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_changed_explicit_or_credential_key_defers_before_launch_without_a_fallback(self):
        generation = self.root / 'replacement'
        source = generation / 'source'
        source.mkdir(parents=True)
        state = {'source': str(source), 'target': 'a' * 40,
                 'new_readiness': str(generation), 'pool': str(self.root / 'pool')}
        probes = iter(['a' * 64, 'a' * 64, 'b' * 64])
        def command(arguments, **options):
            if arguments[0:2] == ['overmind', 'start']:
                raise HandoffError('fixture observed unsafe launch')
            return self.operating_command(arguments, **options)
        with patch.object(self.manager, 'command', side_effect=command) as commands, \
                patch.object(self.manager, 'signing_probe', side_effect=lambda *_: next(probes)), \
                patch('dev_worker_generations.subprocess.run', return_value=MagicMock(returncode=1)):
            with self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.start(state)
            self.assertFalse(any(call.args[0][0:2] == ['overmind', 'start'] for call in commands.call_args_list))
        self.assertFalse((source / 'tmp/local_secret.txt').exists())

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def test_a_changed_replacement_credential_defers_even_when_the_primary_key_is_unchanged(self):
        source = self.root / 'replacement/source'
        with patch.object(self.manager, 'signing_probe', side_effect=['a' * 64, 'b' * 64]):
            with self.assertRaisesRegex(HandoffError, 'signing'):
                self.manager.verify_signing_configuration(source, dict(self.manager.environment), 'a' * 64)

    def test_native_maintenance_acknowledgement_precedes_exact_instance_retirement(self):
        state = {'phase': 'active', 'target': 'a' * 40, 'new_readiness': str(self.root / 'old')}
        snapshots = {role: {'workspace': str(self.root), 'pid': 100 + index, 'process_start_ticks': 200 + index}
                     for index, role in enumerate(('poll', 'agent'))}
        events = []
        with patch.object(self.manager, 'controller') as controller, patch('dev_worker_generations.cohort_check'), \
                patch('dev_worker_generations.Drain') as drain, patch('dev_worker_generations.stop_process') as stop:
            controller.return_value.snapshot.return_value = snapshots
            controller.return_value.live.side_effect = [True, True, False, False]
            drain.return_value.journal.exists.return_value = False
            drain.return_value.acquire.side_effect = lambda *_: events.append('acknowledged')
            stop.side_effect = lambda value: events.append(value['pid'])
            self.assertEqual(self.manager.drain(state), 4)
            self.assertEqual(events, ['acknowledged', 100, 101])
            drain.return_value.checkpoint.assert_any_call('stopped')
            self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'stopped')

    def test_managed_stop_receipt_cannot_skip_live_originals(self):
        state = {'phase': 'stopped', 'maintenance_snapshots': {'agent': {'pid': 100}}}
        with patch.object(self.manager, 'controller') as controller, patch('dev_worker_generations.cohort_check'), \
                patch.object(self.manager, 'command') as command:
            controller.return_value.live.return_value = True
            with self.assertRaisesRegex(HandoffError, 'remains alive'):
                self.manager.verify_stopped(state)
            command.assert_not_called()

    def test_uncertain_launch_cannot_start_a_second_replacement_supervisor(self):
        self.root.joinpath('tmp').mkdir(exist_ok=True)
        self.root.joinpath('tmp/local_secret.txt').write_text('fixture-development-key')
        generation = self.root / 'replacement'
        source = generation / 'source'
        source.mkdir(parents=True)
        state = {'source': str(source), 'target': 'a' * 40, 'new_readiness': str(generation),
                 'pool': str(self.root / 'pool'), 'launch_requested': True}
        with patch.object(self.manager, 'command', side_effect=self.operating_command) as commands, \
                patch('dev_worker_generations.subprocess.run') as run:
            run.return_value.returncode = 1
            with self.assertRaisesRegex(HandoffError, 'launch is uncertain'):
                self.manager.start(state)
            self.assertFalse(any(call.args[0][0:2] == ['overmind', 'start'] for call in commands.call_args_list))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    def test_launcher_disables_restart_through_environment_without_empty_cli_arguments(self):
        self.root.joinpath('tmp').mkdir(exist_ok=True)
        self.root.joinpath('tmp/local_secret.txt').write_text('fixture-development-key')
        generation = self.root / 'replacement'
        source = generation / 'source'
        source.mkdir(parents=True)
        state = {'source': str(source), 'target': 'a' * 40, 'new_readiness': str(generation), 'pool': str(self.root / 'pool')}
        def command(arguments, **options):
            if arguments[0:2] == ['overmind', 'start']:
                self.assertNotIn('', arguments)
                self.assertEqual(options['environment']['OVERMIND_AUTO_RESTART'], '')
                raise HandoffError('fixture launch observed')
            return self.operating_command(arguments, **options)
        with patch.object(self.manager, 'command', side_effect=command), patch('dev_worker_generations.subprocess.run') as run:
            run.return_value.returncode = 1
            with self.assertRaisesRegex(HandoffError, 'launch observed'):
                self.manager.start(state)

    def test_unchanged_managed_update_still_synchronizes_prompt_defaults(self):
        state = {'phase': 'active', 'new_readiness': str(self.root / 'old')}
        fixture = self.fixture()
        def git(*arguments):
            if arguments[0] in ('status', 'diff'):
                return ''
            if arguments == ('rev-parse', '--abbrev-ref', 'HEAD'):
                return 'main'
            return 'a' * 40
        with patch.object(self.manager, 'git', side_effect=git), \
                patch('dev_worker_generations.Handoff') as handoff, \
                patch('dev_worker_generations.source_check'), patch('dev_worker_generations.cohort_check'), \
                patch.object(self.manager, 'command') as command:
            handoff.return_value.snapshot.return_value = fixture.handoff.snapshot(fixture.old)
            self.assertEqual(self.manager.prepare(state), 0)
            command.assert_called_once_with(['bin/rails', 'prompts:sync_defaults'], timeout=60)



class GoodJobAdoptionCases(unittest.TestCase):
    """@spec DEVELOPMENT-ENVIRONMENT-UPDATE-021"""
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.source = self.root / ('tmp/dev-worker-generations/' + 'a' * 32 + '/source')
        (self.source / 'bin').mkdir(parents=True)
        (self.source / 'bin/jobs').write_text('sleep 300\n')
        subprocess.run(['git', 'init', '-q', str(self.source)], check=True)
        subprocess.run(['git', '-C', str(self.source), 'add', 'bin/jobs'], check=True)
        subprocess.run(['git', '-C', str(self.source), '-c', 'user.name=Fixture', '-c',
                        'user.email=fixture@example.invalid', 'commit', '-qm', 'fixture'], check=True)
        self.revision = subprocess.check_output(['git', '-C', str(self.source), 'rev-parse', 'HEAD']).decode().strip()
        self.worker = subprocess.Popen(['ruby', 'bin/jobs'], cwd=self.source,
                                       env={**os.environ, 'RUBYOPT': ''})
        self.addCleanup(self.stop_worker)
        self.manager = Generations(self.root, readiness=self.root / 'ready', timeout=0.01)
        self.manager.directory.mkdir(parents=True, exist_ok=True)
        self.manager.directory.chmod(0o700)
        self.marker = self.manager.initial_readiness / 'paid-worker-ready-jobs'
        self.marker.parent.mkdir()
        self.state = {'phase': 'adopted', 'target': self.revision, 'source': str(self.source)}
        self.start = (Path('/proc') / str(self.worker.pid) / 'stat').read_text().split(') ', 1)[1].split()[19]
        self.payload = {'pid': self.worker.pid, 'revision': self.revision,
                        'heartbeat_at': datetime.datetime.now(datetime.timezone.utc).isoformat(),
                        'good_job_source': {'protocol': 1, 'process_start': self.start,
                            'source': str(self.source), 'receipt_digest': 'd' * 64,
                            'boot_id': Path('/proc/sys/kernel/random/boot_id').read_text().strip(),
                            'deployment_revision': 'development:' + self.revision + ':' + hashlib.sha256(b'').hexdigest()}}
        # Wait only for this actual child to enter its requested process image.
        deadline = time.monotonic() + 5
        while b'bin/jobs' not in (Path('/proc') / str(self.worker.pid) / 'cmdline').read_bytes().split(b'\0'):
            if time.monotonic() >= deadline:
                self.fail('fixture child did not enter Ruby')
            time.sleep(0.01)
        self.write_marker()

    def stop_worker(self):
        self.worker.terminate()
        try:
            self.worker.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.worker.kill()
            self.worker.wait(timeout=5)

    def write_marker(self):
        self.marker.write_text(json.dumps(self.payload))
        self.marker.chmod(0o600)

    def test_verifies_native_process_source_and_persists_the_receipt_without_stopping_it(self):
        self.assertTrue(self.manager.adopt_jobs(self.state))
        self.assertEqual(self.state['good_job_adoption']['status'], 'adopted')
        self.assertIsNone(self.worker.poll())

    def test_legacy_worker_is_pending_without_restart_or_signal(self):
        self.payload.pop('good_job_source')
        self.write_marker()
        self.assertFalse(self.manager.adopt_jobs(self.state))
        self.assertEqual(self.state['good_job_adoption']['status'], 'legacy_worker')
        self.assertIsNone(self.worker.poll())

    def test_stale_heartbeat_and_reused_process_identity_are_not_adoption(self):
        original = self.payload['heartbeat_at']
        self.payload['heartbeat_at'] = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=91)).isoformat()
        self.write_marker()
        self.assertEqual(self.manager.jobs_observation(self.state), ('awaiting_readiness', None))
        self.payload['heartbeat_at'] = original
        self.payload['good_job_source']['process_start'] = str(int(self.start) + 1)
        self.write_marker()
        self.assertEqual(self.manager.jobs_observation(self.state), ('awaiting_readiness', None))

    def test_observation_timeout_preserves_source_and_expected_database_limits(self):
        self.payload['revision'] = 'b' * 40
        self.write_marker()
        self.assertFalse(self.manager.adopt_jobs(self.state))
        self.assertEqual(self.state['phase'], 'adopted')
        self.assertEqual(self.state['good_job_adoption']['receipt_digest'], 'd' * 64)
        self.payload['good_job_source']['receipt_digest'] = 'e' * 64
        self.write_marker()
        self.assertFalse(self.manager.adopt_jobs(self.state))
        self.assertEqual(self.state['good_job_adoption']['status'], 'database_or_limits_changed')
        self.assertIsNone(self.worker.poll())

    def test_restarted_worker_rebaselines_a_pinned_receipt_and_adopts(self):
        # A pending adoption pinned the receipt of an earlier worker process.
        self.state['good_job_adoption'] = {'target': self.revision, 'status': 'awaiting_source',
                                           'receipt_digest': 'd' * 64, 'process': '1:0:stale-boot'}
        # The current, fully valid worker reports a different receipt after a restart.
        self.payload['good_job_source']['receipt_digest'] = 'e' * 64
        self.write_marker()
        self.assertTrue(self.manager.adopt_jobs(self.state))
        self.assertEqual(self.state['good_job_adoption']['status'], 'adopted')
        self.assertEqual(self.state['good_job_adoption']['receipt_digest'], 'e' * 64)
        self.assertIsNone(self.worker.poll())

    def test_changed_source_and_missing_process_cannot_use_an_old_ready_marker(self):
        (self.source / 'bin/jobs').write_text('changed\n')
        self.assertEqual(self.manager.jobs_observation(self.state), ('awaiting_readiness', None))
        self.worker.terminate()
        self.worker.wait(timeout=5)
        self.assertEqual(self.manager.jobs_observation(self.state), ('awaiting_readiness', None))


if __name__ == '__main__':
    unittest.main()
