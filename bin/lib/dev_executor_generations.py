"""Compatibility for the Python executor's generation and admission checks.

@spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
"""
import json
import os
from pathlib import Path
import stat
import subprocess

from rolling_worker_handoff import Handoff, HandoffError
from worker_admission import AdmissionError, write_json


ROLES = ('poll', 'agent')
BOOTSTRAP_ENVIRONMENT_OVERRIDES = ('BUNDLE_BIN_PATH', 'BUNDLE_GEMFILE', 'BUNDLER_SETUP', 'BUNDLER_VERSION',
                                   'RUBYLIB', 'RUBYOPT', 'RUBYGEMS_GEMDEPS', 'PORT', 'TMUX')


def controller_exchange(filename, operation, *, preflight=None, environment=None, **options):
    """Keep the Ruby controller alive and its locks held while Python revalidates."""
    script = Path(__file__).with_name(filename)
    request = json.dumps(dict(operation=operation, **options)) + "\n"
    try:
        with subprocess.Popen(["ruby", str(script)], env=environment, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as process:
            process.stdin.write(request)
            process.stdin.flush()
            response = process.stdout.readline()
            if response:
                message = json.loads(response)
                if "preflight" in message:
                    try:
                        preflight(message["preflight"])
                    except BaseException:
                        # Wait for the controller to finish its pre-stop abort
                        # before propagating the executor's rejection.
                        process.communicate("abort\n")
                        raise
                    process.stdin.write("ready\n")
                    process.stdin.flush()
                    response = process.stdout.readline()
            _, error = process.communicate()
            if process.returncode:
                if response and "admission_error" in (failure := json.loads(response)):
                    raise AdmissionError(failure["admission_error"])
                raise HandoffError(error.strip() or "worker controller unavailable")
            return json.loads(response)["result"]
    except (OSError, ValueError, KeyError) as error:
        raise HandoffError("worker controller unavailable") from error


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

    def controller(self, state):
        return Handoff(state['handoff'], readiness_paths(state['old_readiness']),
                       readiness_paths(state['new_readiness']), compatible_workflows=True)

    def run(self, mode="auto"):
        script = Path(__file__).with_name("dev_worker_generations.rb")
        result = subprocess.run(["ruby", str(script), "--workspace", str(self.root), "--mode", mode,
                                 "--timeout", str(self.timeout)], env=self.environment, text=True, capture_output=True)
        if result.returncode == 1:
            raise HandoffError(json.loads(result.stderr)["reason"])
        if result.returncode not in (0, 2, 3, 4):
            raise HandoffError("generation manager unavailable")
        return result.returncode

    def supervisor_arguments(self):
        script = Path(__file__).with_name("dev_worker_launch.rb")
        result = subprocess.run(["ruby", str(script), "--supervisor-arguments"], env=self.environment,
                                text=True, capture_output=True, timeout=5)
        if result.returncode:
            raise HandoffError("worker supervisor arguments unavailable")
        return json.loads(result.stdout)

    def supervisor_check(self, operation):
        script = Path(__file__).with_name("dev_worker_supervisor.rb")
        request = json.dumps(dict(operation=operation, root=str(self.root)))
        try:
            result = subprocess.run(["ruby", str(script)], input=request, env=self.environment,
                                    text=True, capture_output=True, check=False)
            if result.returncode:
                raise HandoffError(result.stderr.strip() or "worker controller unavailable")
            return json.loads(result.stdout)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            raise HandoffError("worker controller unavailable") from error

    def primary_socket_path(self):
        return Path(self.supervisor_check("socket"))

    def primary_socket_absent(self):
        return self.supervisor_check("absent")

    def drain(self, state, *, before_stop=None):
        def revalidate(_):
            before_stop()

        result = controller_exchange("dev_worker_maintenance.rb", "drain", root=str(self.root),
                                     readiness=str(self.initial_readiness), timeout=self.timeout,
                                     state=state, environment=self.environment, revalidate=before_stop is not None,
                                     preflight=revalidate if before_stop else None)
        state.update(result["state"])
        return result["status"]
