"""@spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016 DEVELOPMENT-ENVIRONMENT-UPDATE-017"""
import json
import datetime
import hashlib
import io
import os
import re
from pathlib import Path
import subprocess
import socket
import tempfile
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from types import SimpleNamespace
from unittest.mock import patch

from dev_executor_handoff import ExecutorHandoff, PREFLIGHT, main, status_rows
from dev_worker_generations import Generations
from rolling_worker_handoff import HandoffError
from worker_admission import write_json


class ExecutorCases(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.editing = self.root / 'editing'
        self.target = self.root / 'accepted'
        self.editing.mkdir()
        self.target.mkdir()
        self.manager = Generations(self.editing)
        self.manager.environment['RAILS_ENV'] = 'development'
        self.manager.directory.mkdir(parents=True, mode=0o700)
        self.executor = ExecutorHandoff(self.manager)
        self.revision = 'b' * 40
        self.readiness = self.target / 'tmp/executor'
        self.proof = self.root / 'proof.json'
        write_json(self.proof, {'source_sha': self.revision, 'verified_runs': []})
        self.state = {'phase': 'active', 'local_snapshot': True, 'source': str(self.root / 'snapshot'),
                      'target': 'a' * 40, 'new_readiness': str(self.root / 'old-ready'),
                      'handoff': str(self.root / 'old-handoff')}
        self.manager.save(self.state)

    def prepared(self):
        state = {'protocol': 1, 'kind': 'accepted-executor', 'phase': 'prepared', 'generation': 'owned', 'target': str(self.target),
                 'revision': self.revision, 'readiness': str(self.readiness),
                 'verification': str(self.proof), 'primary_signature': 'unchanged',
                 'managed_generation': {key: self.state.get(key) for key in ('generation', 'target', 'source', 'new_readiness')},
                 'old': {'agent': {'pid': 101}, 'poll': {'pid': 102}},
                 'primary_processes': {'web': {'pid': 103}}}
        write_json(self.executor.path, state)
        return state

    def orphan_primary_fixture(self, workspace=None):
        workspace = workspace or self.editing
        workspace.mkdir(parents=True, exist_ok=True)
        proc = self.root / 'proc'
        proc.mkdir()
        executable = self.root / 'tmux'
        executable.write_text('fixture executable')
        label = 'overmind-' + workspace.name + '-fixture'
        def process(pid, parent, args, comm='sh', ticks=None):
            directory = proc / str(pid)
            directory.mkdir(exist_ok=True)
            fields = ['0'] * 20
            fields[0], fields[1], fields[19] = 'S', str(parent), str(ticks or pid * 10)
            (directory / 'stat').write_text(str(pid) + ' (' + comm + ') ' + ' '.join(fields))
            (directory / 'cmdline').write_bytes(b'\0'.join(value.encode() for value in args) + b'\0')
            (directory / 'comm').write_text(comm)
            (directory / 'cwd').symlink_to(workspace)
            (directory / 'exe').symlink_to(executable if comm == 'tmux: server' else '/bin/sh')
        process(130, 1, ['tmux', '-L', label], 'tmux: server')
        process(140, 130, ['sh', '/tmp/overmind-fixture/web'])
        process(150, 130, ['sh', '/tmp/overmind-fixture/jobs'])
        (workspace / 'Procfile.dev').write_text('web: bin/dev-web\njobs: bin/jobs\n')
        self.executor.proc_root = proc
        self.orphan_panes = [('web', '%1', 140, '0', str(workspace)),
                             ('jobs', '%2', 150, '0', str(workspace))]
        def command(argv, **_kwargs):
            if argv[0] == 'overmind':
                raise subprocess.CalledProcessError(1, argv, stderr='socket absent')
            if argv == ['tmux', '-L', label, 'display-message', '-p', '#{pid}']:
                return '130'
            if argv[:4] == ['tmux', '-L', label, 'list-panes']:
                lines = []
                for role, pane, pid, dead, cwd in self.orphan_panes:
                    values = {'session_name': workspace.name, 'window_name': role, 'pane_id': pane,
                              'pane_pid': str(pid), 'pane_dead': dead, 'pane_current_path': cwd}
                    lines.append(re.sub(r'#\{([^}]+)\}', lambda match: values[match[1]], argv[-1]))
                return '\n'.join(lines).strip()
            raise AssertionError(argv)
        return proc, command, process

    def generation_primary_fixture(self):
        generation = self.manager.directory / 'recorded'
        source = generation / 'source'
        self.state.update(source=str(source), new_readiness=str(generation))
        self.manager.save(self.state)
        proc, command, process = self.orphan_primary_fixture(source)
        primary = generation / 'Procfile.primary'
        primary.write_bytes((source / 'Procfile.dev').read_bytes())
        primary.chmod(0o600)
        args = ['overmind', 'start', '--root', str(source), '--procfile', str(primary),
                '--socket', str(self.editing / '.overmind.sock')]
        process(120, 1, args, 'overmind')
        executable = self.root / 'overmind'
        executable.write_text('fixture executable')
        (proc / '120/exe').unlink()
        (proc / '120/exe').symlink_to(executable)
        label = 'overmind-source-fixture'
        process(125, 120, ['tmux', '-L', label, 'new-session'], 'tmux: client')
        (proc / '125/exe').unlink()
        (proc / '125/exe').symlink_to(self.root / 'tmux')
        process(170, 1, ['tmux', '-L', 'overmind-source-sdk'], 'tmux: server')
        (proc / '120/fd').mkdir()
        (proc / '120/fd/3').symlink_to('socket:[700]')
        (proc / 'net').mkdir()
        (proc / 'net/unix').write_text(
            'Num RefCount Protocol Flags Type St Inode Path\n'
            '0000: 00000002 00000000 00010000 0001 01 700 ' + str(self.editing / '.overmind.sock') + '\n')
        return proc, command, process

    def sdk_arguments(self):
        source = Path(self.state['source'])
        generation = Path(self.state['new_readiness'])
        return ['overmind', 'start', '--daemonize', '--any-can-die', '--no-port', '--timeout', '45',
                '--root', str(source), '--procfile', str(generation / 'Procfile'),
                '--socket', str(generation / 'overmind.sock')]

    def sdk_process(self, proc, process, arguments):
        process(180, 1, arguments, 'overmind')
        (proc / '180/exe').unlink()
        (proc / '180/exe').symlink_to(self.root / 'overmind')
        return 180

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_recorded_primary_with_missing_socket_uses_its_exact_tmux_client(self):
        _proc, command, _process = self.generation_primary_fixture()
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            rows = self.executor.primary_rows(self.editing)
        self.assertEqual({name: row['pid'] for name, row in rows.items()}, {'web': 140, 'jobs': 150})
        self.assertEqual(rows['web']['supervisor']['controller']['pid'], 120)
        self.assertEqual(rows['web']['supervisor']['socket_label'], 'overmind-source-fixture')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_recorded_primary_uses_the_configured_missing_socket(self):
        proc, command, _process = self.generation_primary_fixture()
        configured_socket = self.root / 'primary-control.sock'
        self.manager.environment['PAID_DEV_UPDATE_OVERMIND_SOCKET'] = str(configured_socket)
        for path in (proc / '120/cmdline', proc / 'net/unix'):
            path.write_bytes(path.read_bytes().replace(
                str(self.editing / '.overmind.sock').encode(), str(configured_socket).encode()))
        commands = []

        def invoke(argv, **kwargs):
            commands.append(argv)
            return command(argv, **kwargs)

        with patch.object(self.manager, 'command', side_effect=invoke):
            rows = self.executor.primary_rows(self.editing)
        self.assertEqual({name: row['pid'] for name, row in rows.items()}, {'web': 140, 'jobs': 150})
        self.assertIn(['overmind', 'status', '--socket', str(configured_socket)], commands)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_recorded_primary_capture_retains_controller_and_every_owned_descendant(self):
        _proc, command, _process = self.generation_primary_fixture()
        old = {role: {'workspace': self.state['source'], 'revision': self.state['target']}
               for role in ('poll', 'agent')}
        snapshot = {pid: {'parent': parent, 'start_ticks': pid * 10}
                    for pid, parent in ((120, 1), (125, 120), (130, 1), (140, 130), (150, 130),
                                        (141, 140), (151, 150), (170, 1))}
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True), \
                patch.object(self.manager, 'controller') as controller, \
                patch('dev_executor_handoff.source_check'), patch('dev_executor_handoff.cohort_check'), \
                patch('dev_executor_handoff.process_snapshot', return_value=snapshot):
            controller.return_value.snapshot.return_value = old
            _old, captured = self.executor.operating_snapshot()
        self.assertEqual(set(captured), {'120', '125', '130', '140', '150', '141', '151'})

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_recorded_primary_without_kernel_socket_ownership_is_refused(self):
        proc, command, _process = self.generation_primary_fixture()
        (proc / 'net/unix').write_text('Num RefCount Protocol Flags Type St Inode Path\n')
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaises(HandoffError):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_recorded_primary_cannot_use_another_procfile(self):
        proc, command, _process = self.generation_primary_fixture()
        path = proc / '120/cmdline'
        path.write_bytes(path.read_bytes().replace(b'Procfile.primary', b'Procfile.other'))
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaises(HandoffError):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_recorded_primary_requires_a_regular_private_procfile(self):
        _proc, command, _process = self.generation_primary_fixture()
        primary = Path(self.state['new_readiness']) / 'Procfile.primary'
        primary.unlink()
        primary.mkdir()
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaises(HandoffError):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_duplicate_recorded_primary_controllers_are_refused(self):
        proc, command, process = self.generation_primary_fixture()
        args = [part.decode() for part in (proc / '120/cmdline').read_bytes().split(b'\0') if part]
        process(121, 1, args, 'overmind')
        (proc / '121/exe').unlink()
        (proc / '121/exe').symlink_to(self.root / 'overmind')
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaises(HandoffError):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_recorded_primary_cannot_hide_an_unknown_pane(self):
        _proc, command, _process = self.generation_primary_fixture()
        self.orphan_panes.append(('foreign', '%3', 160, '1', ''))
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaises(HandoffError):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_recorded_primary_identity_is_checked_again_after_pane_discovery(self):
        proc, command, _process = self.generation_primary_fixture()

        def changed(argv, **kwargs):
            output = command(argv, **kwargs)
            if argv[0] == 'tmux' and 'list-panes' in argv:
                path = proc / '120/cmdline'
                path.write_bytes(path.read_bytes().replace(b'Procfile.primary', b'Procfile.other'))
            return output

        with patch.object(self.manager, 'command', side_effect=changed), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaisesRegex(HandoffError, 'controller changed'):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_unknown_live_controller_in_recorded_source_is_refused(self):
        _proc, command, process = self.generation_primary_fixture()
        process(180, 1, ['overmind', 'start', '--socket', '/unknown.sock'], 'overmind')
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaises(HandoffError):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_separate_sdk_controller_requires_its_kernel_socket_identity(self):
        proc, command, process = self.generation_primary_fixture()
        generation = Path(self.state['new_readiness'])
        pid = self.sdk_process(proc, process, self.sdk_arguments())
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True), \
                patch.object(self.executor, 'verify_supervisor_socket') as verify:
            rows = self.executor.primary_rows(self.editing)
        self.assertEqual(rows['web']['pid'], 140)
        verify.assert_called_once_with(generation / 'overmind.sock', pid)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_recorded_primary_with_complete_fixed_options_is_recognized(self):
        proc, command, _process = self.generation_primary_fixture()
        path = proc / '120/cmdline'
        path.write_bytes(path.read_bytes().replace(
            b'\0start\0', b'\0start\0--daemonize\0--any-can-die\0--no-port\0--timeout\0' + b'45\0'))
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            rows = self.executor.primary_rows(self.editing)
        self.assertEqual(rows['web']['pid'], 140)
        self.assertEqual(rows['jobs']['pid'], 150)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_recorded_primary_with_changed_fixed_timeout_is_refused(self):
        proc, command, _process = self.generation_primary_fixture()
        path = proc / '120/cmdline'
        path.write_bytes(path.read_bytes().replace(
            b'\0start\0', b'\0start\0--daemonize\0--any-can-die\0--no-port\0--timeout\0' + b'60\0'))
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaisesRegex(HandoffError, 'unknown live primary controller'):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_legacy_sdk_procfile_still_requires_its_kernel_socket_identity(self):
        proc, command, process = self.generation_primary_fixture()
        generation = Path(self.state['new_readiness'])
        arguments = self.sdk_arguments()
        arguments[arguments.index('--procfile') + 1] = str(generation / 'Procfile.startup')
        pid = self.sdk_process(proc, process, arguments)
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True), \
                patch.object(self.executor, 'verify_supervisor_socket') as verify:
            rows = self.executor.primary_rows(self.editing)
        self.assertEqual(rows['web']['pid'], 140)
        verify.assert_called_once_with(generation / 'overmind.sock', pid)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_separate_sdk_controller_with_a_missing_fixed_option_is_refused(self):
        proc, command, process = self.generation_primary_fixture()
        arguments = self.sdk_arguments()
        arguments.remove('--no-port')
        self.sdk_process(proc, process, arguments)
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaisesRegex(HandoffError, 'unknown live primary controller'):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_separate_sdk_controller_with_an_extra_option_is_refused(self):
        proc, command, process = self.generation_primary_fixture()
        self.sdk_process(proc, process, self.sdk_arguments() + ['--port', '4000'])
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaisesRegex(HandoffError, 'unknown live primary controller'):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_separate_sdk_controller_with_a_changed_option_is_refused(self):
        proc, command, process = self.generation_primary_fixture()
        arguments = self.sdk_arguments()
        arguments[arguments.index('--timeout') + 1] = '30'
        self.sdk_process(proc, process, arguments)
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaisesRegex(HandoffError, 'unknown live primary controller'):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_recorded_primary_with_an_extra_option_is_refused(self):
        proc, command, process = self.generation_primary_fixture()
        arguments = [part.decode() for part in (proc / '120/cmdline').read_bytes().split(b'\0') if part]
        process(121, 1, arguments + ['--daemonize'], 'overmind')
        (proc / '121/exe').unlink()
        (proc / '121/exe').symlink_to(self.root / 'overmind')
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaisesRegex(HandoffError, 'unknown live primary controller'):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_verified_orphan_primary_rows_bind_both_service_panes(self):
        _proc, command, _process = self.orphan_primary_fixture()
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            rows = self.executor.primary_rows(self.editing)
        self.assertEqual({name: row['pid'] for name, row in rows.items()}, {'web': 140, 'jobs': 150})
        self.assertTrue(all(row['status'] == 'running' for row in rows.values()))
        self.assertTrue(all(row['supervisor']['pid'] == 130 for row in rows.values()))

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_orphan_discovery_handles_the_generation_command_error_boundary(self):
        _proc, command, _process = self.orphan_primary_fixture()
        generation_command = self.manager.command

        def invoke(argv, **kwargs):
            if argv[0] == 'overmind':
                return generation_command(argv, **kwargs)
            return command(argv, **kwargs)

        failure = subprocess.CompletedProcess(['overmind'], 1, stdout=b'', stderr=b'socket absent')
        with patch.object(self.manager, 'command', side_effect=invoke), \
                patch('dev_worker_generations.subprocess.run', return_value=failure), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            rows = self.executor.primary_rows(self.editing)
            with self.assertRaisesRegex(HandoffError, 'primary supervisor ownership'):
                self.executor.primary_rows(self.target)
        self.assertEqual({name: row['pid'] for name, row in rows.items()}, {'web': 140, 'jobs': 150})

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_unknown_or_live_primary_supervision_cannot_use_orphan_discovery(self):
        _proc, command, process = self.orphan_primary_fixture()
        process(160, 1, ['overmind'], 'overmind')
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaises((HandoffError, subprocess.CalledProcessError)):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
    def test_target_health_never_accepts_an_orphan_primary_fallback(self):
        _proc, command, _process = self.orphan_primary_fixture()
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaises((HandoffError, subprocess.CalledProcessError)):
                self.executor.primary_rows(self.target)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_orphan_primary_capture_includes_server_and_all_service_descendants(self):
        _proc, command, _process = self.orphan_primary_fixture()
        old = {role: {'workspace': self.state['source'], 'revision': self.state['target']}
               for role in ('poll', 'agent')}
        snapshot = {pid: {'parent': parent, 'start_ticks': pid * 10}
                    for pid, parent in ((130, 1), (140, 130), (150, 130), (141, 140), (151, 150))}
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True), \
                patch.object(self.manager, 'controller') as controller, \
                patch('dev_executor_handoff.source_check'), patch('dev_executor_handoff.cohort_check'), \
                patch('dev_executor_handoff.process_snapshot', return_value=snapshot):
            controller.return_value.snapshot.return_value = old
            _old, captured = self.executor.operating_snapshot()
        self.assertEqual(set(captured), {'130', '140', '150', '141', '151'})
        self.assertEqual(captured['130']['supervisor']['socket_label'], 'overmind-editing-fixture')

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_unknown_primary_pane_is_not_ignored(self):
        _proc, command, _process = self.orphan_primary_fixture()
        self.orphan_panes.append(('foreign', '%3', 160, '1', ''))
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaisesRegex(HandoffError, 'pane ownership'):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_dead_retired_worker_panes_preserve_empty_paths_after_command_trimming(self):
        _proc, command, _process = self.orphan_primary_fixture()
        with (self.editing / 'Procfile.dev').open('a') as stream:
            stream.write('worker_poll: bin/dev-temporal-worker --mode=poll\n')
        self.orphan_panes.append(('worker_poll', '%3', 160, '1', ''))
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            rows = self.executor.primary_rows(self.editing)
        self.assertEqual(rows['worker_poll']['status'], 'dead')
        self.assertIsNone(rows['worker_poll']['start_ticks'])

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_another_tmux_socket_owner_cannot_supply_primary_rows(self):
        _proc, command, _process = self.orphan_primary_fixture()
        def other_owner(argv, **kwargs):
            return '999' if 'display-message' in argv else command(argv, **kwargs)
        with patch.object(self.manager, 'command', side_effect=other_owner), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaisesRegex(HandoffError, 'socket owner'):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_changed_pane_parent_cannot_be_bound_to_the_primary(self):
        proc, command, _process = self.orphan_primary_fixture()
        path = proc / '150/stat'
        path.write_text(path.read_text().replace(' S 130 ', ' S 999 '))
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaisesRegex(HandoffError, 'pane process'):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_changed_server_boot_during_discovery_is_rejected(self):
        proc, command, _process = self.orphan_primary_fixture()
        def changed_boot(argv, **kwargs):
            result = command(argv, **kwargs)
            if 'list-panes' in argv:
                path = proc / '130/stat'
                path.write_text(path.read_text().replace('1300', '1301'))
            return result
        with patch.object(self.manager, 'command', side_effect=changed_boot), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True):
            with self.assertRaisesRegex(HandoffError, 'supervisor changed'):
                self.executor.primary_rows(self.editing)

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    def test_reused_pane_pid_before_capture_is_rejected(self):
        _proc, command, _process = self.orphan_primary_fixture()
        old = {role: {'workspace': self.state['source'], 'revision': self.state['target']}
               for role in ('poll', 'agent')}
        snapshot = {pid: {'parent': parent, 'start_ticks': pid * 10}
                    for pid, parent in ((130, 1), (140, 130), (150, 130))}
        snapshot[150]['start_ticks'] += 1
        with patch.object(self.manager, 'command', side_effect=command), \
                patch.object(self.manager, 'primary_socket_absent', return_value=True), \
                patch.object(self.manager, 'controller') as controller, \
                patch('dev_executor_handoff.source_check'), patch('dev_executor_handoff.cohort_check'), \
                patch('dev_executor_handoff.process_snapshot', return_value=snapshot):
            controller.return_value.snapshot.return_value = old
            with self.assertRaisesRegex(HandoffError, 'pane changed'):
                self.executor.operating_snapshot()

    def test_prepare_binds_the_exact_target_without_changing_editing_source(self):
        original = self.editing / 'preview.rb'
        original.write_text('preview bytes')
        with patch.object(self.executor, 'validate_target'), \
                patch.object(self.executor, 'verify_evidence', return_value={'verified': True}), \
                patch.object(self.executor, 'operating_snapshot', return_value=({}, {})), \
                patch.object(self.executor, 'primary_signature', return_value='unchanged'), \
                patch.object(self.executor, 'configure_target'), \
                patch.object(self.executor, 'reserve'):
            result = self.executor.prepare(self.target, self.revision, self.readiness, self.proof)
        self.assertEqual(result['phase'], 'prepared')
        self.assertEqual(result['revision'], self.revision)
        self.assertEqual(original.read_text(), 'preview bytes')
        self.assertEqual(json.loads(self.manager.state_path.read_text()), self.state)

    def test_preparation_rejects_unverified_main_before_reserving_or_signalling(self):
        with patch.object(self.executor, 'validate_target'), \
                patch.object(self.executor, 'primary_signature', return_value='unchanged'), \
                patch.object(self.executor, 'verify_evidence', side_effect=HandoffError('main verification unavailable')), \
                patch.object(self.executor, 'reserve') as reserve, patch.object(self.manager, 'drain') as drain:
            with self.assertRaisesRegex(HandoffError, 'main verification unavailable'):
                self.executor.prepare(self.target, self.revision, self.readiness, self.proof)
            reserve.assert_not_called()
            drain.assert_not_called()

    def test_existing_foreign_target_requests_are_rejected_before_claiming_the_editing_workspace(self):
        self.readiness.mkdir(parents=True, mode=0o700)
        request = self.readiness / 'paid-worker-ready-temporal_worker-agent.admission.request'
        write_json(request, {'generation': 'foreign'})
        with patch.object(self.executor, 'validate_target'), patch.object(self.executor, 'verify_evidence', return_value={}), \
                patch.object(self.executor, 'operating_snapshot', return_value=({}, {})), \
                patch.object(self.executor, 'primary_signature', return_value='unchanged'), \
                patch.object(self.executor, 'configure_target'), patch.object(self.executor, 'reserve') as reserve:
            with self.assertRaisesRegex(HandoffError, 'another controller'):
                self.executor.prepare(self.target, self.revision, self.readiness, self.proof)
            reserve.assert_not_called()
        self.assertFalse(self.executor.path.exists())
        self.assertEqual(json.loads(request.read_text()), {'generation': 'foreign'})

    def test_pending_transition_blocks_the_ordinary_updater(self):
        self.prepared()
        with patch.object(self.manager, 'prepare_snapshot') as snapshot:
            with self.assertRaisesRegex(HandoffError, 'executor transition'):
                self.manager.run()
            snapshot.assert_not_called()

    def test_retired_primary_bootstrap_cannot_restart_after_generation_is_archived(self):
        self.prepared()
        self.manager.state_path.unlink()
        (self.editing / 'bin').mkdir()
        script = Path(__file__).resolve().parents[2] / 'bin/dev'
        (self.editing / 'bin/dev').write_bytes(script.read_bytes())
        result = subprocess.run(['bash', str(self.editing / 'bin/dev'), '--detach'], capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn('recorded operating workspace', result.stderr)

    def test_drain_keeps_the_existing_budget_and_rechecks_source_before_stop(self):
        self.prepared()
        events = []
        def drain(state, *, before_stop):
            events.append('acknowledged')
            before_stop()
            events.append('stop')
            self.assertEqual(self.manager.timeout, 120)
            return 4
        with patch.object(self.executor, 'validate_bound', side_effect=lambda *_: events.append('validate')), \
                patch.object(self.executor, 'validate_generation'), \
                patch.object(self.manager, 'drain', side_effect=drain):
            result = self.executor.drain()
        self.assertEqual(events, ['validate', 'acknowledged', 'validate', 'stop'])
        self.assertEqual(result['phase'], 'stopped')

    def test_busy_drain_does_not_claim_stopped_or_select_another_target(self):
        state = self.prepared()
        with patch.object(self.executor, 'validate_bound'), patch.object(self.executor, 'validate_generation'), \
                patch.object(self.manager, 'drain', return_value=2):
            result = self.executor.drain()
        self.assertNotEqual(result['phase'], 'stopped')
        self.assertEqual(result['revision'], state['revision'])

    def test_restarted_original_cannot_be_silently_selected_for_retirement(self):
        self.prepared()
        with patch.object(self.executor, 'validate_bound'), patch.object(self.manager, 'controller') as controller, \
                patch.object(self.manager, 'drain') as drain:
            controller.return_value.snapshot.return_value = {'agent': {'pid': 999}, 'poll': {'pid': 102}}
            with self.assertRaisesRegex(HandoffError, 'instances changed'):
                self.executor.drain()
            drain.assert_not_called()

    def test_source_change_after_acknowledgement_aborts_before_any_stop(self):
        snapshot = {'agent': {'pid': 101, 'process_start_ticks': 201, 'workspace': str(self.editing)},
                    'poll': {'pid': 102, 'process_start_ticks': 202, 'workspace': str(self.editing)}}
        state = {**self.state, 'local_snapshot': False}
        with patch.object(self.manager, 'controller') as controller, \
                patch('dev_worker_generations.cohort_check'), patch('dev_worker_generations.Drain') as drain, \
                patch('dev_worker_generations.stop_process') as stop:
            controller.return_value.snapshot.return_value = snapshot
            drain.return_value.journal = self.root / 'absent-journal'
            with self.assertRaisesRegex(HandoffError, 'source changed'):
                self.manager.drain(state, before_stop=lambda: (_ for _ in ()).throw(HandoffError('source changed')))
            drain.return_value.acquire.assert_called_once_with(120)
            drain.return_value.abort.assert_called_once()
            drain.return_value.checkpoint.assert_not_called()
            stop.assert_not_called()
        self.assertEqual(state['phase'], 'maintenance')
        self.assertEqual(state['maintenance_snapshots'], snapshot)
        self.assertEqual(state['stop_requested'], [])
        self.assertEqual(json.loads(self.manager.state_path.read_text())['phase'], 'maintenance')
        with patch.object(self.manager, 'controller') as controller, patch('dev_worker_generations.cohort_check'):
            controller.return_value.snapshot.return_value = {**snapshot, 'poll': {**snapshot['poll'], 'pid': 999}}
            with self.assertRaisesRegex(HandoffError, 'instances changed'):
                self.manager.drain(state)

    def test_real_launch_fences_survive_foreign_controller_and_release_only_their_owner(self):
        state = self.prepared()
        pool = self.root / 'pool'
        pool.mkdir(mode=0o700)
        self.readiness.mkdir(mode=0o700, parents=True)
        state['old'] = {'agent': {'slot_pool': {'directory': str(pool)}}}
        self.executor.reserve(state)
        self.executor.reserve(state)
        requests = [Path(str(path) + '.admission.request') for path in self.executor.gates(state).values()]
        self.assertEqual(len(requests), 4)
        for request in requests:
            self.assertEqual(json.loads(request.read_text()), {'generation': 'owned', 'kind': 'rolling'})
        foreign = {**state, 'generation': 'foreign'}
        with self.assertRaisesRegex(HandoffError, 'another handoff'):
            self.executor.release(foreign)
        self.assertTrue(all(path.exists() for path in requests))
        self.executor.release(state)
        self.assertFalse(any(path.exists() for path in requests))
        self.assertFalse((pool / 'rolling-handoff.json').exists())

    def test_busy_abort_requires_the_old_drain_to_be_aborted_with_no_remaining_requests(self):
        state = self.prepared()
        source = Path(self.state['source'])
        (source / 'tmp').mkdir(parents=True)
        ready = Path(self.state['new_readiness'])
        ready.mkdir()
        state['old'] = {'agent': {'pid': 101, 'process_start_ticks': 201},
                        'poll': {'pid': 102, 'process_start_ticks': 202}}
        journal = source / 'tmp/worker-admission.json'
        record = {'workspace': str(source), 'target_revision': self.state['target'],
                  'phase': 'aborted', 'update_phase': 'draining'}
        write_json(journal, record)
        self.executor.verify_aborted_drain(state)
        request = ready / 'paid-worker-ready-temporal_worker-poll.admission.request'
        write_json(request, {'generation': 'foreign'})
        with self.assertRaisesRegex(HandoffError, 'safely aborted'):
            self.executor.verify_aborted_drain(state)
        self.assertTrue(request.exists())
        request.unlink()
        record['update_phase'] = 'stopping'
        write_json(journal, record)
        with self.assertRaisesRegex(HandoffError, 'safely aborted'):
            self.executor.verify_aborted_drain(state)

    def test_abort_cannot_change_a_foreign_managed_generation(self):
        self.prepared()
        self.manager.save({**self.state, 'generation': 'another-owner'})
        with patch.object(self.executor, 'runtime_present', return_value=False), patch.object(self.executor, 'release') as release:
            with self.assertRaisesRegex(HandoffError, 'pre-stop transition'):
                self.executor.abort()
            release.assert_not_called()

    def launch_fixture(self):
        state = self.prepared()
        state.update(phase='stopped', environment={'PAID_EXECUTOR_REVISION': self.revision})
        write_json(self.executor.path, state)
        self.readiness.mkdir(parents=True, mode=0o700)
        (self.target / 'Procfile.dev').write_text('web: bin/dev-web\njobs: bin/dev-good-job-worker\nworker_poll: bin/dev-temporal-worker\nworker_agent: bin/dev-temporal-worker\n')
        return state

    def test_launch_plan_uses_private_readiness_without_permanent_standby(self):
        self.launch_fixture()
        with patch.object(self.executor, 'validate_bound'), patch.object(self.executor, 'verify_originals_gone'):
            plan = self.executor.launch_plan()
            self.assertEqual(plan, self.executor.launch_plan())
        procfile = (self.readiness / 'Procfile').read_text()
        self.assertIn('WORKER_READINESS_FILE=' + str(self.readiness / 'paid-worker-ready-jobs'), procfile)
        self.assertNotIn('PAID_WORKER_STANDBY=1', procfile)
        self.assertEqual(plan['argv'][:2], ['bin/dev', '--detach'])
        self.assertIn('DEV_DETACHED', plan['unset'])

    def test_launch_plan_uses_one_procfile_flag_form_and_an_explicit_workspace(self):
        self.launch_fixture()
        with patch.object(self.executor, 'validate_bound'), patch.object(self.executor, 'verify_originals_gone'):
            plan = self.executor.launch_plan()
        # bin/dev already supplies -f Procfile.dev; Overmind rejects mixed aliases.
        self.assertNotIn('--procfile', plan['argv'])
        selected = plan['argv'].index('-f')
        self.assertEqual(plan['argv'][selected + 1], str(self.readiness / 'Procfile'))
        root = plan['argv'].index('--root')
        self.assertEqual(plan['argv'][root + 1], str(self.target))

    def test_launch_plan_clears_inherited_bundle_git_and_supervisor_overrides(self):
        self.launch_fixture()
        with patch.object(self.executor, 'validate_bound'), patch.object(self.executor, 'verify_originals_gone'), \
                patch.object(self.executor, 'runtime_present', return_value=False), \
                patch.dict(os.environ, {'GIT_DIR': '/wrong/repository'}):
            plan = self.executor.launch_plan()
        self.assertLessEqual({'BUNDLE_GEMFILE', 'BUNDLE_BIN_PATH', 'RUBYOPT', 'RUBYLIB', 'PORT', 'TMUX',
                              'GIT_DIR', 'TEMPORAL_WORKER_MODE', 'PAID_MANAGED_WORKERS_STOPPED'}, set(plan['unset']))

    def test_launch_plan_refuses_missing_roles_and_symlinked_definitions(self):
        self.launch_fixture()
        with patch.object(self.executor, 'validate_bound'), patch.object(self.executor, 'verify_originals_gone'):
            (self.readiness / 'Procfile').symlink_to(self.root / 'foreign')
            with self.assertRaisesRegex(HandoffError, 'definition changed'):
                self.executor.launch_plan()
            (self.readiness / 'Procfile').unlink()
            (self.target / 'Procfile.dev').write_text('web: bin/dev-web\n')
            with self.assertRaisesRegex(HandoffError, 'missing or duplicate'):
                self.executor.launch_plan()

    def test_launch_plan_refuses_an_uncertain_existing_target_bootstrap(self):
        self.launch_fixture()
        with patch.object(self.executor, 'validate_bound'), patch.object(self.executor, 'verify_originals_gone'), \
                patch.object(self.executor, 'runtime_present', return_value=True):
            with self.assertRaisesRegex(HandoffError, 'already present'):
                self.executor.launch_plan()

    def test_process_visibility_is_needed_only_for_runtime_candidates(self):
        for arguments in (b'/sbin/init\0', b'ruby\0bin/temporal_worker\0'):
            with self.subTest(arguments=arguments):
                with patch.object(Path, 'iterdir', return_value=iter([Path('/proc/123')])), \
                        patch('dev_executor_handoff.bounded_bytes', return_value=arguments), \
                        patch.object(Path, 'resolve', side_effect=PermissionError('opaque')) as resolve:
                    if arguments.startswith(b'ruby'):
                        with self.assertRaises(PermissionError):
                            self.executor.runtime_present(self.target)
                    else:
                        self.assertFalse(self.executor.runtime_present(self.target))
                        resolve.assert_not_called()

    def test_launch_plan_requires_original_services_absent(self):
        state = self.prepared()
        state['phase'] = 'stopped'
        write_json(self.executor.path, state)
        with patch.object(self.executor, 'validate_bound'), \
                patch.object(self.executor, 'verify_originals_gone', side_effect=HandoffError('old web remains alive')):
            with self.assertRaisesRegex(HandoffError, 'old web remains alive'):
                self.executor.launch_plan()
        self.assertEqual(json.loads(self.executor.path.read_text())['phase'], 'stopped')

    def test_failed_boot_retains_fences_and_pending_target(self):
        state = self.prepared()
        state['phase'] = 'launching'
        write_json(self.executor.path, state)
        with patch.object(self.executor, 'validate_bound'), patch.object(self.executor, 'verify_originals_gone'), \
                patch.object(self.executor, 'verify_target', side_effect=HandoffError('target boot unavailable')), \
                patch.object(self.executor, 'release') as release:
            with self.assertRaisesRegex(HandoffError, 'target boot unavailable'):
                self.executor.finish()
            release.assert_not_called()
        self.assertEqual(json.loads(self.executor.path.read_text())['phase'], 'launching')

    def test_completed_receipt_is_idempotent_without_reopening_or_archiving_again(self):
        state = self.prepared()
        state['phase'] = 'complete'
        self.manager.state_path.unlink()
        write_json(self.executor.path, state)
        with patch.object(self.executor, 'release') as release, patch.object(self.executor, 'verify_target') as target:
            self.assertEqual(self.executor.finish(), state)
            release.assert_not_called()
            target.assert_not_called()

    def test_recovery_after_archiving_accepts_only_the_recorded_stopped_generation(self):
        state = self.prepared()
        state.update(managed_generation={'generation': 'original'}, old={})
        archived = {'phase': 'stopped', 'generation': 'original', 'maintenance_snapshots': {}}
        write_json(self.executor.retired_path(state), archived)
        self.manager.state_path.unlink()
        with patch.object(self.executor, 'handoff') as probe, \
                patch.object(self.executor, 'runtime_present', return_value=False), \
                patch('dev_executor_handoff.cohort_check'), patch('dev_executor_handoff.process_gone', return_value=True):
            probe.return_value.live.return_value = False
            self.executor.verify_originals_gone(state)
        archived['generation'] = 'replacement'
        write_json(self.executor.retired_path(state), archived)
        with self.assertRaisesRegex(HandoffError, 'retirement'):
            self.executor.verify_originals_gone(state)

    def test_retirement_marker_blocks_even_the_previous_generation_manager(self):
        state = self.prepared()
        write_json(self.manager.state_path, self.executor.retirement_marker(state))
        self.executor.path.unlink()
        with self.assertRaisesRegex(HandoffError, 'unknown generation phase'):
            self.manager.run('recover')

    def test_recovery_never_reissues_a_bootstrap_or_changes_the_target(self):
        state = self.prepared()
        state['phase'] = 'launching'
        write_json(self.executor.path, state)
        with patch.object(self.executor, 'finish', side_effect=HandoffError('inspect existing bootstrap')) as finish, \
                patch.object(self.manager, 'command') as command:
            with self.assertRaisesRegex(HandoffError, 'existing bootstrap'):
                self.executor.recover()
            finish.assert_called_once()
            command.assert_not_called()

    def test_primary_aliases_cannot_be_used_as_accepted_worktrees(self):
        with self.assertRaisesRegex(HandoffError, 'separate'):
            self.executor.validate_target(self.editing, self.revision, self.readiness)

    def test_workflow_comparison_binds_original_target_and_rejects_unsupported_changes(self):
        state = self.prepared()
        state['old']['agent']['revision'] = 'a' * 40
        with patch.object(self.executor, 'git', return_value='') as git:
            self.executor.verify_workflow_compatibility(state)
            self.assertEqual(git.call_args.args[3:5], ('a' * 40, self.revision))
        with patch.object(self.executor, 'git', return_value='app/temporal/workflows/github_poll_workflow.rb'):
            with self.assertRaisesRegex(HandoffError, 'replay source changed'):
                self.executor.verify_workflow_compatibility(state)

    def test_target_validation_uses_real_git_ownership_and_rejects_dirty_source(self):
        environment = {**os.environ, 'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null'}
        def git(*args):
            return subprocess.check_output(['git', '-C', str(self.editing), *args], env=environment, stderr=subprocess.DEVNULL).decode().strip()
        git('init')
        git('config', 'user.name', 'Fixture')
        git('config', 'user.email', 'fixture@example.test')
        (self.editing / 'file.rb').write_text('original')
        git('add', 'file.rb')
        git('commit', '-m', 'fixture')
        revision = git('rev-parse', 'HEAD')
        self.target.rmdir()
        git('worktree', 'add', '--detach', str(self.target), revision)
        self.assertEqual(self.executor.validate_target(self.target, revision, self.readiness), self.target)
        (self.target / 'file.rb').write_text('changed')
        with self.assertRaisesRegex(HandoffError, 'clean and fixed'):
            self.executor.validate_target(self.target, revision, self.readiness)

    def test_readiness_cannot_escape_the_target_through_a_tmp_link(self):
        outside = self.root / 'outside'
        outside.mkdir()
        (self.target / 'tmp').symlink_to(outside)
        with patch.object(self.executor, 'git', side_effect=['/tmp', '/tmp', self.revision, '']):
            with self.assertRaisesRegex(HandoffError, 'private directory'):
                self.executor.validate_target(self.target, self.revision, self.readiness)

    def test_supervisor_status_rejects_extra_preambles_and_duplicate_roles(self):
        self.assertEqual(status_rows('/usr/bin/tmux\nPROCESS PID STATUS\nweb 12 running\n')['web']['pid'], 12)
        for text in ('/usr/bin/tmux\n/usr/bin/tmux\nPROCESS PID STATUS',
                     'PROCESS PID STATUS\nweb 12 running\nweb 13 running',
                     'arbitrary\nPROCESS PID STATUS\nweb 12 running'):
            with self.assertRaises(HandoffError):
                status_rows(text)

    def test_preflight_ruby_is_valid_without_loading_application_or_dependencies(self):
        result = subprocess.run(['ruby', '--disable-gems', '-c'], input=PREFLIGHT, text=True, capture_output=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)

    def verification_fixture(self):
        workflows = {'.github/workflows/ci.yml': ['test'], '.github/workflows/system_tests.yml': ['system']}
        runs = [{'id': index + 10, 'path': path, 'run_attempt': 1} for index, path in enumerate(workflows)]
        write_json(self.proof, {'source_sha': self.revision, 'verified_runs': runs})
        actual = {str(row['id']): {**row, 'head_sha': self.revision, 'head_branch': 'main', 'event': 'push',
                                  'status': 'completed', 'conclusion': 'success',
                                  'updated_at': datetime.datetime.now(datetime.timezone.utc).isoformat()} for row in runs}
        def command(args, **options):
            endpoint = args[2]
            if '/jobs?' in endpoint:
                run = actual[endpoint.split('/runs/')[1].split('/')[0]]
                return json.dumps({'total_count': 1, 'jobs': [{'name': workflows[run['path']][0], 'status': 'completed', 'conclusion': 'success'}]})
            if '/workflows/' in endpoint:
                run = next(row for row in actual.values() if row['path'].rsplit('/', 1)[-1] in endpoint)
                return json.dumps({'total_count': 1, 'workflow_runs': [run]})
            return json.dumps(actual[endpoint.rsplit('/', 1)[-1]])
        return workflows, actual, command

    def test_changed_agent_workflow_requires_live_replay_instead_of_blanket_refusal(self):
        state = self.prepared()
        state['old']['agent']['revision'] = 'a' * 40
        with patch.object(self.executor, 'git', return_value='app/temporal/workflows/agent_execution_workflow.rb\nconfig/temporal_patch_guards.yml'):
            self.assertTrue(self.executor.verify_workflow_compatibility(state))

    def test_unchanged_workflows_do_not_request_replay(self):
        state = self.prepared()
        state['old']['agent']['revision'] = 'a' * 40
        with patch.object(self.executor, 'git', return_value=''):
            self.assertFalse(self.executor.verify_workflow_compatibility(state))

    def test_other_workflow_changes_still_require_separate_qualification(self):
        state = self.prepared()
        state['old']['agent']['revision'] = 'a' * 40
        with patch.object(self.executor, 'git', return_value='app/temporal/workflows/github_poll_workflow.rb'):
            with self.assertRaises(HandoffError):
                self.executor.verify_workflow_compatibility(state)

    def preflight_fixture(self):
        state = self.prepared()
        state['old']['agent']['service_identity'] = 'same-services'
        state['old']['agent']['revision'] = 'a' * 40
        patcher = patch.object(self.executor, 'git', side_effect=lambda target, *args:
                               '13' if args[0] == 'cat-file' else 'workflows: {}')
        patcher.start()
        self.addCleanup(patcher.stop)
        value = {'service_identity': 'same-services', 'unknown_jobs': [], 'active_runs': 0, 'executing_jobs': 0,
                 'deployment_revision': 'development:' + self.revision + ':' + hashlib.sha256(b'').hexdigest()}
        return state, value

    def test_changed_workflow_preflight_refuses_missing_live_replay_evidence(self):
        state, value = self.preflight_fixture()
        with patch.object(self.executor, 'verify_workflow_compatibility', return_value=True), \
                patch.object(self.executor, 'environment', return_value={}), \
                patch.object(self.manager, 'command', side_effect=['complete', 'executor_preflight:' + json.dumps(value)]):
            with self.assertRaisesRegex(HandoffError, 'replay qualification is unavailable'):
                self.executor.preflight(state, True)
        self.assertFalse((self.manager.directory / 'executor-preflight.json').exists())

    def test_changed_workflow_preflight_requires_the_target_live_replay_check(self):
        state, value = self.preflight_fixture()
        value['workflow_replay'] = []
        with patch.object(self.executor, 'verify_workflow_compatibility', return_value=True), \
                patch.object(self.executor, 'environment', return_value={}), \
                patch.object(self.manager, 'command', side_effect=['complete', 'executor_preflight:' + json.dumps(value)]) as command:
            self.assertEqual(self.executor.preflight(state, True), value)
            self.assertEqual(command.call_args.kwargs['environment']['PAID_EXECUTOR_REPLAY_REQUIRED'], 'true')
            self.assertEqual(command.call_args.kwargs['environment']['PAID_EXECUTOR_PREVIOUS_PATCH_GUARDS'], 'workflows: {}')
            self.executor.git.assert_any_call(state['target'], 'show', 'a' * 40 + ':config/temporal_patch_guards.yml')

    def test_oversized_previous_registry_is_rejected_before_reading_its_blob(self):
        state, _ = self.preflight_fixture()
        with patch.object(self.executor, 'git', return_value='65537') as git:
            with self.assertRaisesRegex(HandoffError, 'registry exceeds'):
                self.executor.previous_workflow_registry(state)
            git.assert_called_once_with(state['target'], 'cat-file', '-s', 'a' * 40 + ':config/temporal_patch_guards.yml')

    def test_successful_replay_does_not_allow_stopping_active_work(self):
        state, value = self.preflight_fixture()
        value.update(workflow_replay=[], active_runs=1)
        with patch.object(self.executor, 'verify_workflow_compatibility', return_value=True), \
                patch.object(self.executor, 'environment', return_value={}), \
                patch.object(self.manager, 'command', side_effect=['complete', 'executor_preflight:' + json.dumps(value)]):
            with self.assertRaisesRegex(HandoffError, 'admitted work is still active'):
                self.executor.preflight(state, True)

    def test_unchanged_workflow_preflight_clears_inherited_replay_override(self):
        state, value = self.preflight_fixture()
        with patch.object(self.executor, 'verify_workflow_compatibility', return_value=False), \
                patch.object(self.executor, 'environment', return_value={'PAID_EXECUTOR_REPLAY_REQUIRED': 'true'}), \
                patch.object(self.manager, 'command', side_effect=['complete', 'executor_preflight:' + json.dumps(value)]) as command:
            self.assertEqual(self.executor.preflight(state, True), value)
            self.assertEqual(command.call_args.kwargs['environment']['PAID_EXECUTOR_REPLAY_REQUIRED'], 'false')

    def test_verification_requires_private_evidence_independent_of_umask(self):
        workflows, _, command = self.verification_fixture()
        with patch.object(self.executor, 'git', return_value=json.dumps({'required_workflows': workflows, 'max_age_seconds': 604800})), \
                patch.object(self.manager, 'command', side_effect=command):
            for mode in (0o644, 0o640, 0o606, 0o666):
                with self.subTest(mode=mode):
                    self.proof.chmod(mode)
                    with self.assertRaises(HandoffError):
                        self.executor.verify_evidence(self.prepared())
            self.proof.chmod(0o600)
            self.assertEqual(len(self.executor.verify_evidence(self.prepared())['verified_runs']), 2)

    def test_verification_revalidates_real_workflow_identity_instead_of_trusting_success_flags(self):
        workflows, actual, command = self.verification_fixture()
        state = self.prepared()
        with patch.object(self.executor, 'git', return_value=json.dumps({'required_workflows': workflows, 'max_age_seconds': 604800})), \
                patch.object(self.manager, 'command', side_effect=command):
            self.assertEqual(len(self.executor.verify_evidence(state)['verified_runs']), 2)
            actual['10']['run_attempt'] = 2
            with self.assertRaisesRegex(HandoffError, 'superseded'):
                self.executor.verify_evidence(state)

    def test_failed_or_pr_verification_cannot_authorize_a_transition(self):
        workflows, actual, command = self.verification_fixture()
        state = self.prepared()
        with patch.object(self.executor, 'git', return_value=json.dumps({'required_workflows': workflows, 'max_age_seconds': 604800})), \
                patch.object(self.manager, 'command', side_effect=command):
            for field, value in [('conclusion', 'failure'), ('event', 'pull_request'), ('head_branch', 'feature')]:
                previous = actual['10'][field]
                actual['10'][field] = value
                with self.assertRaisesRegex(HandoffError, 'verification'):
                    self.executor.verify_evidence(state)
                actual['10'][field] = previous

    def test_expired_main_verification_cannot_authorize_a_transition(self):
        workflows, actual, command = self.verification_fixture()
        actual['10']['updated_at'] = '2020-01-01T00:00:00Z'
        with patch.object(self.executor, 'git', return_value=json.dumps({'required_workflows': workflows, 'max_age_seconds': 604800})), \
                patch.object(self.manager, 'command', side_effect=command):
            with self.assertRaisesRegex(HandoffError, 'expired'):
                self.executor.verify_evidence(self.prepared())

    def test_skipped_required_jobs_and_truncated_inventories_cannot_authorize_a_transition(self):
        workflows, _, command = self.verification_fixture()
        def invalid(args, **options):
            response = json.loads(command(args, **options))
            if '/jobs?' in args[2]:
                response['jobs'][0]['conclusion'] = 'skipped'
            return json.dumps(response)
        with patch.object(self.executor, 'git', return_value=json.dumps({'required_workflows': workflows, 'max_age_seconds': 604800})), \
                patch.object(self.manager, 'command', side_effect=invalid):
            with self.assertRaisesRegex(HandoffError, 'did not execute'):
                self.executor.verify_evidence(self.prepared())
        def truncated(args, **options):
            response = json.loads(command(args, **options))
            if '/workflows/' in args[2]:
                response['total_count'] = 2
            return json.dumps(response)
        with patch.object(self.executor, 'git', return_value=json.dumps({'required_workflows': workflows, 'max_age_seconds': 604800})), \
                patch.object(self.manager, 'command', side_effect=truncated):
            with self.assertRaisesRegex(HandoffError, 'latest main workflow'):
                self.executor.verify_evidence(self.prepared())

    def test_supervisor_socket_requires_actual_kernel_peer_identity(self):
        path = self.root / 'control.sock'
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(path))
            listener.listen(3)
            self.executor.verify_supervisor_socket(path, os.getpid())
            with self.assertRaisesRegex(HandoffError, 'another process'):
                self.executor.verify_supervisor_socket(path, os.getpid() + 100000)

    def test_web_health_requires_ownership_of_the_exact_ipv4_loopback_listener(self):
        def listener(address, inode):
            return f'0: {address}:0BB8 00000000:0000 0A 0:0 0:0 0 1001 0 {inode}\n'
        cases = [
            ('ipv6 cannot borrow ipv4 health', listener('0100007F', 111), listener('0' * 32, 222), 222, True),
            ('another interface cannot borrow loopback health', listener('0100000A', 111), '', 111, True),
            ('a shared port with another owner is ambiguous', listener('0100007F', 111) + listener('0100007F', 333), '', 111, True),
            ('owned loopback listener', listener('0100007F', 111), '', 111, False)
        ]
        for name, ipv4, ipv6, owned, rejected in cases:
            with self.subTest(name=name):
                tables = {'tcp': 'header\n' + ipv4, 'tcp6': 'header\n' + ipv6}
                with patch.object(Path, 'read_text', autospec=True, side_effect=lambda path: tables[path.name]), \
                        patch.object(Path, 'iterdir', return_value=iter([Path('/proc/123/fd/7')])), \
                        patch('dev_executor_handoff.os.readlink', return_value=f'socket:[{owned}]'), \
                        patch('dev_executor_handoff.http.client.HTTPConnection') as client:
                    client.return_value.getresponse.return_value.status = 200
                    if rejected:
                        with self.assertRaisesRegex(HandoffError, 'listener'):
                            self.executor.verify_web_health(123)
                        client.assert_not_called()
                    else:
                        self.executor.verify_web_health(123)
                        client.return_value.request.assert_called_once_with('GET', '/up')

    def target_web_fixture(self, title, healthy):
        state = self.prepared()
        (self.target / 'Procfile.dev').write_text('web: bin/dev-web\njobs: bin/jobs\n')
        self.readiness.mkdir(parents=True, exist_ok=True)
        write_json(self.readiness / 'paid-worker-ready-jobs', {'revision': self.revision, 'pid': 201})
        snapshot = {pid: {'parent': parent, 'start_ticks': pid * 10}
                    for pid, parent in ((100, 1), (101, 100), (102, 100), (200, 1), (201, 200), (999, 1))}
        rows = {role: {'pid': pid, 'status': 'running'} for role, pid in (('web', 100), ('jobs', 200))}
        workers = {role: {'pid': pid, 'workspace': str(self.target), 'revision': self.revision,
                          'profiles': {}, 'slot_pool': {}} for role, pid in (('agent', 301), ('poll', 302))}
        for role in workers:
            state['old'][role].update(profiles={}, slot_pool={})
        def command(path):
            if path.parent.name == '101':
                return title
            return b'bin/rails\0server\0' if path.parent.name == '999' else b'sh\0'
        def health(pid):
            if pid not in healthy:
                raise HandoffError('web health listener is not owned by the target')
        return state, snapshot, rows, workers, command, health

    def test_target_web_discovery_accepts_puma_process_titles_and_retains_ownership_checks(self):
        for title, healthy in ((b'puma 8.1.2 (tcp://0.0.0.0:3000) [source]\0', {101}),
                               (b'bin/rails\0server\0', {101}),
                               (b'puma 8.1.2\0', set()), (b'puma 8.1.2\0', {101, 102}),
                               (b'puma 8.1.2\0', {999})):
            with self.subTest(title=title, healthy=healthy):
                state, snapshot, rows, workers, command, health = self.target_web_fixture(title, healthy)
                with patch.object(self.executor, 'handoff') as handoff, \
                        patch('dev_executor_handoff.service_check'), patch('dev_executor_handoff.cohort_check'), \
                        patch('dev_executor_handoff.source_check'), \
                        patch('dev_executor_handoff.process_snapshot', return_value=snapshot), \
                        patch.object(self.executor, 'primary_rows', return_value=rows), \
                        patch.object(Path, 'resolve', return_value=self.target), \
                        patch('dev_executor_handoff.bounded_bytes', side_effect=command), \
                        patch.object(self.executor, 'verify_pin') as pin, \
                        patch.object(self.executor, 'verify_web_health', side_effect=health), \
                        patch.object(self.executor, 'detached_supervisor', return_value={'pid': 400}):
                    handoff.return_value.snapshot.return_value = workers
                    if healthy == {101}:
                        result = self.executor.verify_target(state)
                        self.assertEqual(result['web']['pid'], 101)
                        pin.assert_any_call(101, state)
                    else:
                        with self.assertRaisesRegex(HandoffError, 'web process ownership'):
                            self.executor.verify_target(state)

    def test_target_web_recovers_erased_environment_only_from_its_pinned_launcher(self):
        pin = b'PAID_EXECUTOR_REVISION=' + self.revision.encode()
        cases = [
            ({'environment': pin}, True),
            ({'environment': b''}, True),
            ({'environment': b'\0puma\0'}, True),
            ({'environment': b'OTHER=value'}, False),
            ({'environment': b'PAID_EXECUTOR_REVISION=foreign'}, False),
            ({'launcher': b'bash\0foreign-script\0'}, False),
            ({'launcher_pin': b'PAID_EXECUTOR_REVISION=foreign'}, False),
            ({'parent': 999}, False),
            ({'executable': '/usr/bin/python3'}, False),
            ({'launcher_executable': '/usr/bin/python3'}, False),
            ({'launcher_workspace': self.editing}, False),
            ({'changed_parent': True}, False),
            ({'workspace': self.editing}, False),
            ({'changed': True}, False),
            ({'uid': os.getuid() + 1}, False),
        ]
        original_stat = Path.stat
        for options, accepted in cases:
            with self.subTest(options=options):
                state, snapshot, rows, workers, _, health = self.target_web_fixture(b'', {102})
                snapshot[102]['parent'] = options.get('parent', 101)
                def metadata(path, *args):
                    if path.name == 'environ':
                        if path.parent.name == '102':
                            return options.get('environment', b'')
                        return options.get('launcher_pin', pin) if path.parent.name == '101' else pin
                    return options.get('launcher', b'bash\0bin/dev-web\0') if path.parent.name == '101' else b'sh\0'
                def resolve(path, *args, **kwargs):
                    if path.name == 'exe':
                        if path.parent.name == '101':
                            return Path(options.get('launcher_executable', '/usr/bin/bash'))
                        return Path(options.get('executable', '/usr/local/bin/ruby'))
                    if path.parent.name == '101':
                        return options.get('launcher_workspace', self.target)
                    return options.get('workspace', self.target) if path.parent.name == '102' else self.target
                def record(root, pid):
                    value = dict(snapshot[pid])
                    if (options.get('changed') and pid == 102) or (options.get('changed_parent') and pid == 101):
                        value['start_ticks'] += 1
                    return value
                def stat(path, *args, **kwargs):
                    if str(path).startswith('/proc/'):
                        return SimpleNamespace(st_uid=options.get('uid', os.getuid()))
                    return original_stat(path, *args, **kwargs)
                with ExitStack() as stack:
                    handoff = stack.enter_context(patch.object(self.executor, 'handoff'))
                    handoff.return_value.snapshot.return_value = workers
                    for name in ('service_check', 'cohort_check', 'source_check'):
                        stack.enter_context(patch('dev_executor_handoff.' + name))
                    stack.enter_context(patch('dev_executor_handoff.process_snapshot', return_value=snapshot))
                    stack.enter_context(patch('dev_executor_handoff.process_record', side_effect=record))
                    stack.enter_context(patch('dev_executor_handoff.process_start_ticks', side_effect=lambda pid: pid * 10))
                    stack.enter_context(patch('dev_executor_handoff.bounded_bytes', side_effect=metadata))
                    stack.enter_context(patch.object(Path, 'resolve', resolve))
                    stack.enter_context(patch.object(Path, 'stat', stat))
                    stack.enter_context(patch.object(self.executor, 'primary_rows', return_value=rows))
                    stack.enter_context(patch.object(self.executor, 'verify_web_health', side_effect=health))
                    stack.enter_context(patch.object(self.executor, 'detached_supervisor', return_value={'pid': 400}))
                    if accepted:
                        self.assertEqual(self.executor.verify_target(state)['web']['pid'], 102)
                    else:
                        with self.assertRaisesRegex(HandoffError, 'web process ownership'):
                            self.executor.verify_target(state)

    def checkpoint_fixture(self):
        state = self.prepared()
        state.update(phase='launching', primary_signature='a' * 64, configuration={})
        write_json(self.executor.path, state)
        for root in (self.editing, self.target):
            (root / 'package.json').write_text('{}')
            (root / 'yarn.lock').write_text('locked')
        return state

    def test_finish_checkpoint_explicitly_preserves_the_current_editing_state(self):
        for acknowledge in (False, True):
            with self.subTest(acknowledge=acknowledge):
                state = self.checkpoint_fixture()
                actual = {'workers': {'agent': {'boot_id': 'new-agent'}, 'poll': {'boot_id': 'new-poll'}}}
                with patch.object(self.executor, 'validate_target'), patch.object(self.executor, 'verify_evidence'), \
                        patch.object(self.executor, 'preflight'), \
                        patch.object(self.executor, 'primary_signature', return_value='c' * 64), \
                        patch.object(self.executor, 'verify_originals_gone'), \
                        patch.object(self.executor, 'verify_target', return_value=actual), \
                        patch.object(self.executor, 'release') as release:
                    if acknowledge:
                        result = self.executor.finish(preservation_signature='c' * 64)
                        self.assertEqual(result['phase'], 'complete')
                        self.assertEqual(result['primary_signature'], state['primary_signature'])
                        self.assertEqual(result['source_preservation']['signature'], 'c' * 64)
                        self.assertEqual(result['target_observation'], actual)
                        release.assert_called_once()
                        self.assertEqual((self.editing / 'yarn.lock').read_text(), 'locked')
                    else:
                        with self.assertRaisesRegex(HandoffError, 'editing source changed'):
                            self.executor.finish()
                        release.assert_not_called()

    def test_finish_checkpoint_refuses_unverified_or_changed_inputs_without_journal_writes(self):
        for failure in ('malformed', 'wrong-signature', 'source-race', 'dependencies', 'configuration',
                        'target-source', 'target-evidence', 'original-live', 'target-health', 'partial-target', 'checkpoint-change'):
            with self.subTest(failure=failure):
                state = self.checkpoint_fixture()
                if failure == 'dependencies':
                    (self.editing / 'yarn.lock').write_text('different')
                if failure == 'configuration':
                    (self.editing / '.env').write_text('TEST_ONLY=dummy')
                    (self.target / '.env').symlink_to(self.editing / '.env')
                    state['configuration']['.env'] = [0, 0, 0, 0]
                if failure == 'partial-target':
                    state.update(phase='verified', target_observation={'workers': 'old-boots'})
                if failure == 'checkpoint-change':
                    state.update(phase='verified', source_preservation={'signature': 'b' * 64})
                write_json(self.executor.path, state)
                with ExitStack() as stack:
                    target = stack.enter_context(patch.object(self.executor, 'validate_target'))
                    evidence = stack.enter_context(patch.object(self.executor, 'verify_evidence'))
                    stack.enter_context(patch.object(self.executor, 'preflight'))
                    signature = stack.enter_context(patch.object(self.executor, 'primary_signature', return_value='c' * 64))
                    originals = stack.enter_context(patch.object(self.executor, 'verify_originals_gone'))
                    health = stack.enter_context(patch.object(self.executor, 'verify_target', return_value={'workers': 'new-boots'}))
                    release = stack.enter_context(patch.object(self.executor, 'release'))
                    if failure == 'source-race':
                        signature.side_effect = ['c' * 64, 'd' * 64]
                    if failure == 'target-source':
                        target.side_effect = HandoffError('target changed')
                    if failure == 'target-evidence':
                        evidence.side_effect = HandoffError('target evidence changed')
                    if failure == 'original-live':
                        originals.side_effect = HandoffError('original is live')
                    if failure == 'target-health':
                        health.side_effect = HandoffError('target is unhealthy')
                    expected = 'not-a-signature' if failure == 'malformed' else ('d' if failure == 'wrong-signature' else 'c') * 64
                    with self.assertRaises(HandoffError):
                        self.executor.finish(preservation_signature=expected)
                    release.assert_not_called()
                    self.assertEqual(json.loads(self.executor.path.read_text()), state)
                if (self.target / '.env').is_symlink():
                    (self.target / '.env').unlink()
                    (self.editing / '.env').unlink()

    def test_preservation_signature_is_only_forwarded_by_the_finish_cli(self):
        for mode in ('finish', 'drain'):
            with self.subTest(mode=mode), patch('sys.argv', ['executor', '--workspace', str(self.editing),
                    '--mode', mode, '--preservation-signature', 'c' * 64]), \
                    patch.object(ExecutorHandoff, 'finish', return_value={'phase': 'complete'}) as finish, \
                    patch.object(ExecutorHandoff, 'drain') as drain, \
                    redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(main(), 0 if mode == 'finish' else 1)
                if mode == 'finish':
                    finish.assert_called_once_with(preservation_signature='c' * 64)
                else:
                    finish.assert_not_called()
                drain.assert_not_called()

    def test_completion_records_target_before_releasing_only_owned_fences(self):
        state = self.prepared()
        state['phase'] = 'launching'
        write_json(self.executor.path, state)
        actual = {'workers': {'agent': {'boot_id': 'new-agent'}, 'poll': {'boot_id': 'new-poll'}}}
        def release(state):
            recorded = json.loads(self.executor.path.read_text())
            self.assertEqual(recorded['phase'], 'verified')
            self.assertEqual(recorded['target_observation'], actual)
        with patch.object(self.executor, 'validate_bound'), patch.object(self.executor, 'verify_originals_gone'), \
                patch.object(self.executor, 'verify_target', return_value=actual), \
                patch.object(self.executor, 'release', side_effect=release):
            result = self.executor.finish()
        self.assertEqual(result['phase'], 'complete')
        self.assertTrue(self.executor.path.exists())
        self.assertEqual(json.loads(self.manager.state_path.read_text()), self.executor.retirement_marker(state))

    def test_partial_release_cannot_rebind_a_restarted_target_worker(self):
        state = self.prepared()
        state.update(phase='verified', target_observation={'workers': {'agent': {'boot_id': 'first'}}})
        write_json(self.executor.path, state)
        with patch.object(self.executor, 'validate_bound'), patch.object(self.executor, 'verify_originals_gone'), \
                patch.object(self.executor, 'verify_target', return_value={'workers': {'agent': {'boot_id': 'restarted'}}}), \
                patch.object(self.executor, 'release') as release:
            with self.assertRaisesRegex(HandoffError, 'target.*changed'):
                self.executor.finish()
            release.assert_not_called()


if __name__ == '__main__':
    unittest.main()
