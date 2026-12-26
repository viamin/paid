"""Metadata-only adapter for the Python executor tools.

@spec DEVELOPMENT-ENVIRONMENT-UPDATE-010
"""
import json
from pathlib import Path
import subprocess

from rolling_worker_handoff import HandoffError


class SourceSnapshot:
    def __init__(self, root):
        self.root = Path(root).resolve(strict=True)

    def _run(self, operation, *arguments):
        script = Path(__file__).with_suffix(".rb")
        try:
            result = subprocess.run(["ruby", str(script), operation, str(self.root), *arguments],
                                    capture_output=True, check=False)
            if result.returncode:
                raise HandoffError(result.stderr.decode(errors="replace").strip() or "local snapshot unavailable")
            return json.loads(result.stdout)
        except (OSError, ValueError) as error:
            raise HandoffError("local snapshot unavailable") from error

    def inputs(self):
        """Return the signature and ordered paths used for compatibility checks."""
        signature, paths = self._run("inputs")
        return signature, paths

    def capture(self, destination):
        return self._run("capture", str(destination))

    def capture_commit(self, destination, revision):
        return self._run("capture_commit", str(destination), revision)

    def discard(self, destination):
        self._run("discard", str(destination))
