"""Explicit forward rolling adoption of a qualified main revision.

@spec DEVELOPMENT-ENVIRONMENT-UPDATE-023
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid

from dev_executor_handoff import ExecutorHandoff
from dev_worker_generations import Generations, SIGNING_VARIABLES, private_directory, readiness_paths
from dev_worker_snapshot import SourceSnapshot
from rolling_worker_handoff import Handoff, HandoffError, cohort_check, read_json, source_check
from worker_admission import AdmissionError, write_json


PROTECTED_SOURCES = (
    'bin/lib/worker_admission_slot_supplier.rb', 'lib/paid/worker_admission/slot_pool.rb',
    'bin/dev-temporal-worker', 'lib/paid/temporal_worker_shutdown.rb',
    'lib/paid/temporal_worker_config.rb', 'lib/paid/temporal_data_converter.rb',
    'db/cable_migrate',
)
SCHEMA_CHECK = '''
ActiveRecord::Base.transaction do
  c = ActiveRecord::Base.connection
  c.execute("SET TRANSACTION READ ONLY")
  c.execute("SET LOCAL statement_timeout='5s'")
  expected = Dir.glob(Rails.root.join("db/migrate/*.rb")).map { |path| File.basename(path).split("_").first }
  applied = c.select_values("SELECT version FROM schema_migrations")
  raise "Target migrations are not applied" unless (expected - applied).empty?
end
puts "qualified_schema_ready"
'''


class QualifiedGenerations(Generations):
    primary_controller = None
    proc_root = Path('/proc')

    def primary_supervisor_environment(self):
        environment = super().primary_supervisor_environment()
        if environment is not None:
            return environment
        controller = self.primary_controller
        if not controller:
            raise HandoffError('qualified primary supervisor identity is unavailable')
        directory = self.proc_root / str(controller['pid'])

        def verify():
            text = (directory / 'stat').read_text()
            ticks = int(text[text.rindex(')') + 2:].split()[19])
            if (directory.stat().st_uid != os.getuid() or ticks != controller['start_ticks'] or
                    str((directory / 'cwd').resolve(strict=True)) != controller['workspace'] or
                    hashlib.sha256((directory / 'cmdline').read_bytes()).hexdigest() != controller['command_sha256']):
                raise HandoffError('qualified primary supervisor changed')

        verify()
        with (directory / 'environ').open('rb') as stream:
            raw = stream.read(1_048_577)
        if len(raw) > 1_048_576:
            raise HandoffError('primary supervisor environment exceeds its observation bound')
        environment = {os.fsdecode(key): os.fsdecode(value) for key, value in
                       (entry.split(b'=', 1) for entry in raw.split(b'\0') if b'=' in entry)
                       if os.fsdecode(key) in SIGNING_VARIABLES}
        verify()
        return environment


class QualifiedRolling:
    def __init__(self, manager):
        self.manager = manager
        self.executor = ExecutorHandoff(manager)
        # Existing updater versions already refuse to cross this ownership fence.
        self.path = self.executor.path

    def save(self, journal):
        write_json(self.path, journal)

    def read(self):
        journal = read_json(self.path)
        if type(journal.get('protocol')) is not int or journal['protocol'] != 1 or journal.get('kind') != 'qualified-rolling':
            raise HandoffError('unsupported qualified rolling journal')
        return journal

    def verify_protected_sources(self, old, revision):
        for snapshot in old.values():
            previous = snapshot['revision']
            changed = self.manager.git('diff', '--name-only', previous, revision, '--', *PROTECTED_SOURCES)
            if changed:
                raise HandoffError('worker admission implementation changed; qualify that protocol separately')
            versions = []
            for source in (previous, revision):
                lock = self.manager.git('show', source + ':Gemfile.lock')
                versions.append(set(re.findall(r'^    temporalio \(([^)]+)\)$', lock, re.MULTILINE)))
            if len(versions[0]) != 1 or versions[0] != versions[1]:
                raise HandoffError('Temporal SDK changed; qualify that protocol separately')

    def validate(self, journal, *, admitted=False):
        qualification = journal['qualification']
        self.executor.validate_target(qualification['target'], qualification['revision'], qualification['readiness'])
        if not admitted and self.executor.primary_signature() != qualification['primary_signature']:
            raise HandoffError('editing source changed before qualified admission')
        for relative, expected in qualification['configuration'].items():
            original = self.manager.root / relative
            destination = Path(qualification['target']) / relative
            info = original.stat()
            if ([info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns] != expected or
                    not destination.is_symlink() or destination.resolve() != original.resolve()):
                raise HandoffError('qualified operating configuration changed')
        self.executor.verify_evidence(qualification)
        self.executor.preflight(qualification, False)
        environment = self.executor.environment(qualification)
        environment.update(BUNDLE_FROZEN='true', GOOD_JOB_EXECUTION_MODE='external',
                           GOOD_JOB_ENABLE_CRON='false', GOOD_JOB_BOOTSTRAP_ON_START='false')
        output = self.manager.command(['bin/rails', 'runner', SCHEMA_CHECK],
                                      cwd=Path(qualification['target']),
                                      environment=environment, timeout=60)
        if 'qualified_schema_ready' not in output.splitlines():
            raise HandoffError('target schema qualification is unavailable')

    def prepare(self, revision, verification):
        if self.path.exists() or self.path.is_symlink():
            raise HandoffError('a transition already owns this workspace; resume its recorded target')
        previous = read_json(self.manager.state_path)
        if previous.get('phase') != 'active' or previous.get('local_snapshot') is not True:
            raise HandoffError('qualified rolling adoption requires an active immutable local generation')
        self.manager.require_existing_commit(revision)
        qualification = {'target': str(self.manager.root), 'revision': revision,
                         'verification': str(Path(verification).absolute())}
        self.executor.verify_evidence(qualification)
        old = self.manager.controller(previous).snapshot(readiness_paths(previous['new_readiness']))
        if any(value['revision'] != previous['target'] or value['workspace'] != previous['source'] for value in old.values()):
            raise HandoffError('original worker source differs from its generation')
        cohort_check(list(old.values()))
        for snapshot in old.values():
            source_check(snapshot)
        self.verify_protected_sources(old, revision)
        if Generations.primary_supervisor_environment(self.manager) is None:
            qualification['primary_controller'] = self.executor.recorded_primary_controller()
        self.manager.check_headroom()
        self.manager.check_database_headroom(old)
        generation = self.manager.directory / uuid.uuid4().hex
        private_directory(generation)
        snapshotter = SourceSnapshot(self.manager.root)
        snapshot = snapshotter.capture_commit(generation / 'source', revision)
        try:
            qualification.update(target=str(generation / 'source'), old=old,
                                 primary_signature=snapshot['primary_signature'],
                                 readiness=str(generation / 'source/tmp/qualified-ready'))
            self.executor.configure_target(qualification)
            state = {'phase': 'starting', 'generation': generation.name, 'source': qualification['target'],
                     'target': revision, 'old_revision': previous['target'],
                     'old_readiness': previous['new_readiness'], 'new_readiness': str(generation),
                     'handoff': str(generation / 'handoff'), 'local_snapshot': True, 'snapshot': snapshot,
                     'pool': old['agent']['slot_pool']['directory']}
            self.save({'protocol': 1, 'kind': 'qualified-rolling', 'old_generation': previous,
                       'generation_state': state, 'qualification': qualification})
            self.manager.save(state)
        except BaseException:
            if not self.path.exists():
                snapshotter.discard(generation / 'source')
            raise
        return self.resume()

    def resume(self):
        journal = self.read()
        self.manager.primary_controller = journal['qualification'].get('primary_controller')
        state = read_json(self.manager.state_path)
        expected = journal['generation_state']
        # A crash between the two journal writes must not select another target.
        if state == journal['old_generation']:
            state = expected.copy()
            self.manager.save(state)
        if (any(state.get(key) != expected.get(key) for key in ('generation', 'source', 'target', 'new_readiness')) or
                state.get('phase') not in ('starting', 'handoff', 'active')):
            raise HandoffError('qualified generation changed; preserve its owners')
        if state['phase'] == 'starting':
            self.validate(journal)
            self.manager.start(state)
            state['phase'] = 'handoff'
            self.manager.save(state)
        if state['phase'] == 'handoff':
            self.validate(journal, admitted=state.get('qualification_complete', False))
            # Retain the exact qualification before the first replacement release.
            state['qualification_complete'] = True
            self.manager.save(state)
            if self.manager.handoff(state) != 'complete':
                return 2
            state['phase'] = 'active'
            self.manager.save(state)
        current = self.manager.controller(state).snapshot(readiness_paths(state['new_readiness']))
        cohort_check(list(current.values()))
        for snapshot in current.values():
            if snapshot['revision'] != state['target'] or snapshot['workspace'] != state['source']:
                raise HandoffError('adopted worker source differs from its generation')
            source_check(snapshot)
        if not self.manager.adopt_jobs(state):
            return 2
        archive = self.manager.directory / ('qualified-complete-' + state['generation'] + '.json')
        write_json(archive, journal)
        self.path.unlink()
        return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--workspace', type=Path, required=True)
    parser.add_argument('--mode', choices=('prepare', 'resume'), required=True)
    parser.add_argument('--revision')
    parser.add_argument('--verification', type=Path)
    arguments = parser.parse_args()
    try:
        manager = QualifiedGenerations(arguments.workspace)
        private_directory(manager.directory)
        with Handoff.lock(manager.directory / 'update.lock'):
            rolling = QualifiedRolling(manager)
            if arguments.mode == 'prepare':
                if arguments.revision is None or arguments.verification is None:
                    raise HandoffError('prepare requires revision and verification')
                result = rolling.prepare(arguments.revision, arguments.verification)
            else:
                if arguments.revision is not None or arguments.verification is not None:
                    raise HandoffError('resume uses only the recorded target')
                result = rolling.resume()
        print(json.dumps({'status': 'complete' if result == 0 else 'pending'}))
        return result
    except (HandoffError, AdmissionError, OSError, ValueError, KeyError, TypeError, StopIteration, subprocess.SubprocessError) as error:
        print(json.dumps({'status': 'deferred', 'reason': str(error) if isinstance(error, HandoffError) else type(error).__name__}), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
