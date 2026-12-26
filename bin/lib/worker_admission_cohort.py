"""Process readers used by the Python generation and handoff modules.

The standalone discovery and cleanup commands run in worker_admission_cohort.rb.
"""

import re
import time
from pathlib import Path

from worker_admission import AdmissionError


def bounded_bytes(path, limit=131072):
    with path.open("rb") as stream:
        value = stream.read(limit + 1)
    if len(value) > limit:
        raise AdmissionError("process metadata exceeds its observation bound")
    return value


def process_record(proc_root, pid):
    directory = proc_root / str(pid)
    value = bounded_bytes(directory / "stat", 4096).decode()
    fields = value[value.rindex(")") + 2:].split()
    record = {"parent": int(fields[1]), "start_ticks": int(fields[19])}
    arguments = [value.decode() for value in bounded_bytes(directory / "cmdline").split(b"\0") if value]
    candidates = [index for index, value in enumerate(arguments)
                  if value in ("bin/temporal_worker", "./bin/temporal_worker") or value.endswith("/bin/temporal_worker")]
    if not candidates:
        return record
    if len(candidates) != 1:
        raise AdmissionError("ambiguous worker process arguments")
    index = candidates[0]
    workspace = (directory / "cwd").resolve(strict=True)
    script = Path(arguments[index])
    if not script.is_absolute():
        script = workspace / script
    if script.resolve() != workspace / "bin/temporal_worker":
        raise AdmissionError("worker script does not belong to its workspace")
    options = arguments[index + 1:]
    if options and (len(options) != 1 or not options[0].startswith("--mode=")):
        raise AdmissionError("unknown worker launch arguments")
    environment = bounded_bytes(directory / "environ").split(b"\0")
    modes = [value[len(b"TEMPORAL_WORKER_MODE="):].decode() for value in environment
             if value.startswith(b"TEMPORAL_WORKER_MODE=")]
    if len(modes) > 1:
        raise AdmissionError("ambiguous worker launch environment")
    configured = modes[0] if modes else None
    mode = options[0][len("--mode="):] if options else configured or "both"
    if mode not in ("poll", "agent", "both") or (options and configured is not None and configured != mode):
        raise AdmissionError("worker launch mode disagrees")
    record.update(workspace=str(workspace), worker_roles=["agent", "poll"] if mode == "both" else [mode])
    return record


def process_snapshot(proc_root, deadline):
    result = {}
    for path in proc_root.iterdir():
        if not re.fullmatch(r"[1-9][0-9]*", path.name):
            continue
        if time.monotonic() >= deadline or len(result) >= 65536:
            raise AdmissionError("process observation exceeded its finite bound")
        try:
            result[int(path.name)] = process_record(proc_root, int(path.name))
        except (FileNotFoundError, ProcessLookupError):
            # Exited processes are absent from this snapshot. Named supervisor
            # and worker identities are independently rechecked before return.
            continue
    return result


def supervisor_rows(status):
    if len(status.encode()) > 65536:
        raise AdmissionError("supervisor status exceeds its observation bound")
    lines = status.splitlines()
    # The Overmind Ruby gem prints `which tmux` before execing the native CLI.
    if lines and re.fullmatch(r"/(?:[^\s/]+/)*tmux", lines[0]):
        lines = lines[1:]
    if not lines or lines[0].split() != ["PROCESS", "PID", "STATUS"]:
        raise AdmissionError("unknown supervisor status format")
    rows = {}
    for line in lines[1:]:
        if not line.strip():
            continue
        fields = line.split()
        if len(fields) != 3 or not fields[1].isdigit() or int(fields[1]) <= 0 or fields[2] not in ("running", "dead") or fields[0] in rows:
            raise AdmissionError("unknown supervisor process row")
        rows[fields[0]] = fields
    if not rows:
        raise AdmissionError("supervisor process rows are missing")
    return rows
