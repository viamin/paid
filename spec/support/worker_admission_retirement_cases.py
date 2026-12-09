"""Historical journal retirement; not operating quiescence or adoption proof.

@spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
"""

import fcntl
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
import uuid
from unittest.mock import patch

from worker_admission import AdmissionError, Drain, read_json, write_json
import worker_admission


class RetirementTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.paths = {role: self.root / role for role in ("agent", "poll")}
        self.live = {11: 101, 12: 102}
        self.expected = {role: {"pid": pid, "start_ticks": self.live[pid]}
                         for role, pid in zip(self.paths, self.live)}
        self.drains = []
        for role, identity in self.expected.items():
            self.marker(role, identity)
        original = self.drain()
        original.acquire(1)
        self.live.clear()
        original.checkpoint("stopped")
        original.close()
        for path in original.request_paths():
            path.unlink()
        self.original = original.journal.read_bytes()
        for index, role in enumerate(self.paths, 21):
            self.live[index] = index + 100
            self.expected[role] = {"pid": index, "start_ticks": index + 100}
            self.marker(role, self.expected[role])

    def tearDown(self):
        for drain in self.drains:
            drain.close()
        self.temporary.cleanup()

    def marker(self, role, identity):
        profile = {key: 4 for key in ("activity_slots", "activity_task_polls",
                                      "local_activity_slots", "workflow_slots", "workflow_task_polls")}
        admission = {"protocol": 1, "scope": "paid-workflow-and-remote-activity",
                     "pid": identity["pid"], "process_start_ticks": identity["start_ticks"],
                     "workspace": str(self.root), "revision": "a" * 40,
                     "boot_id": str(uuid.uuid4()), "profiles": {role: profile}}
        write_json(self.paths[role], {"pid": identity["pid"], "revision": "a" * 40,
                                     "admission": admission})

    def ticks(self, pid):
        if pid not in self.live:
            raise ProcessLookupError(pid)
        return self.live[pid]

    def drain(self):
        drain = Drain(self.root, self.paths, "b" * 40, self.expected,
                      identity_reader=lambda pid: {"start_ticks": self.ticks(pid), "workspace": str(self.root)},
                      original_process_reader=self.ticks)
        self.drains.append(drain)
        return drain

    def assert_unchanged(self):
        self.assertEqual((self.root / "tmp/worker-admission.json").read_bytes(), self.original)
        self.assertFalse(any(Path(str(path) + ".admission.request").exists() for path in self.paths.values()))

    def test_retirement_preserves_original_and_requires_a_new_drain(self):
        drain = self.drain()
        result = drain.retire(1)
        self.assertEqual(result["status"], "retired")
        self.assertEqual(Path(result["archive"]).read_bytes(), self.original)
        self.assertFalse(drain.acknowledged)
        self.assertEqual(read_json(drain.journal)["phase"], "retired")
        with self.assertRaises(AdmissionError):
            drain.resume("b" * 40, self.expected)
        fresh = self.drain()
        fresh.acquire(1)
        fresh.abort()

    def test_retirement_does_not_wait_for_or_release_current_busy_reservations(self):
        path = str(self.paths["agent"]) + ".admission.lock"
        descriptor = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(descriptor, fcntl.LOCK_SH | fcntl.LOCK_NB)
            self.drain().retire(0.1)
            competitor = os.open(path, os.O_RDWR)
            try:
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(competitor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            finally:
                os.close(competitor)
        finally:
            os.close(descriptor)

    def test_live_or_unknown_original_refuses_without_mutation(self):
        for failure in ("live", "unknown"):
            with self.subTest(failure=failure):
                drain = self.drain()
                if failure == "live":
                    self.live[11] = 101
                    context = patch.object(drain, "original_process_reader", wraps=self.ticks)
                else:
                    context = patch.object(drain, "original_process_reader", side_effect=PermissionError)
                with context, self.assertRaises(AdmissionError):
                    drain.retire(1)
                self.live.pop(11, None)
                self.assert_unchanged()

    def test_any_request_refuses_and_preserves_its_owner(self):
        for generation in (json.loads(self.original)["generation"], str(uuid.uuid4())):
            request = Path(str(self.paths["poll"]) + ".admission.request")
            write_json(request, {"generation": generation, "workspace": str(self.root)})
            contents = request.read_bytes()
            with self.assertRaises(AdmissionError):
                self.drain().retire(1)
            self.assertEqual(request.read_bytes(), contents)
            request.unlink()
            self.assert_unchanged()

    def test_another_controller_refuses_without_mutation(self):
        owner = self.drain()
        owner.serialize()
        with self.assertRaises(BlockingIOError):
            self.drain().retire(1)
        self.assert_unchanged()

    def test_current_cohort_change_refuses_without_mutation(self):
        drain = self.drain()
        snapshot = drain.snapshot
        calls = 0

        def changing(role):
            nonlocal calls
            calls += 1
            if calls == 3:
                self.marker(role, self.expected[role])
            return snapshot(role)

        with patch.object(drain, "snapshot", side_effect=changing), self.assertRaises(AdmissionError):
            drain.retire(1)
        self.assert_unchanged()

    def test_invalid_budget_refuses_before_mutation(self):
        for budget in (0, -1, 121, float("nan")):
            with self.subTest(budget=budget), self.assertRaises(AdmissionError):
                self.drain().retire(budget)
            self.assert_unchanged()

    def test_malformed_or_incomplete_record_refuses_without_replacement(self):
        original = json.loads(self.original)
        for field, value in (("protocol", True), ("workspace", "/elsewhere"),
                             ("target_revision", "c" * 40), ("phase", "requested"),
                             ("update_phase", "starting"), ("generation", "../foreign"),
                             ("snapshots", {}), ("expected_processes", {}),
                             ("target_roles", {"agent": "replacement"})):
            with self.subTest(field=field):
                drain = self.drain()
                record = {**original, field: value}
                write_json(drain.journal, record)
                before = drain.journal.read_bytes()
                with self.assertRaises((AdmissionError, ValueError)):
                    drain.retire(1)
                self.assertEqual(drain.journal.read_bytes(), before)
                write_json(drain.journal, original)

    def test_expired_observation_does_not_retire(self):
        drain = self.drain()
        with patch.object(drain, "check_deadline", side_effect=AdmissionError("expired")):
            with self.assertRaises(AdmissionError):
                drain.retire(1)
        self.assert_unchanged()

    def test_archive_write_interruption_preserves_original_and_retry(self):
        drain = self.drain()
        with patch.object(worker_admission, "write_json", side_effect=OSError("interrupted")):
            with self.assertRaises(OSError):
                drain.retire(1)
        self.assert_unchanged()
        result = self.drain().retire(1)
        self.assertEqual(Path(result["archive"]).read_bytes(), self.original)

    def test_archive_collision_is_never_overwritten(self):
        generation = json.loads(self.original)["generation"]
        archive = self.root / "tmp" / ("worker-admission-retired-" + generation + ".json")
        write_json(archive, {"foreign": True})
        before = archive.read_bytes()
        with self.assertRaises(AdmissionError):
            self.drain().retire(1)
        self.assertEqual(archive.read_bytes(), before)
        self.assert_unchanged()

    def test_request_appearing_after_archive_refuses_without_clearing_it(self):
        drain = self.drain()
        link = os.link
        request = Path(str(self.paths["agent"]) + ".admission.request")

        def racing_link(*args, **kwargs):
            link(*args, **kwargs)
            write_json(request, {"generation": "foreign", "workspace": str(self.root)})

        with patch.object(worker_admission.os, "link", side_effect=racing_link):
            with self.assertRaises(AdmissionError):
                drain.retire(1)
        self.assertEqual(drain.journal.read_bytes(), self.original)
        self.assertEqual(read_json(request)["generation"], "foreign")

    def test_cli_returns_retirement_without_an_admission_handshake(self):
        drain = self.drain()
        arguments = ["worker_admission.py", "--workspace", str(self.root),
                     "--target-revision", "b" * 40, "--timeout", "1", "--mode", "retire"]
        for role, path in self.paths.items():
            arguments.extend(["--role", role + "=" + str(path)])
        output = io.StringIO()
        with patch.object(worker_admission.sys, "argv", arguments), \
                patch.object(worker_admission.sys, "stdout", output), \
                patch.object(worker_admission.signal, "signal"), \
                patch.object(worker_admission, "Drain", return_value=drain), \
                patch.object(worker_admission, "read_command", side_effect=AssertionError("no handshake")):
            self.assertEqual(worker_admission.main(), 0)
        self.assertEqual(json.loads(output.getvalue())["status"], "retired")

    def test_current_boot_or_source_identity_must_be_verified(self):
        for failure in ("original_boot", "foreign_source", "wrong_start", "missing_role"):
            with self.subTest(failure=failure):
                self.marker("agent", self.expected["agent"])
                marker = read_json(self.paths["agent"])
                admission = marker["admission"]
                if failure == "original_boot":
                    admission["boot_id"] = json.loads(self.original)["snapshots"]["agent"]["boot_id"]
                elif failure == "foreign_source":
                    admission["workspace"] = "/elsewhere"
                elif failure == "wrong_start":
                    admission["process_start_ticks"] += 1
                else:
                    admission["profiles"] = {}
                write_json(self.paths["agent"], marker)
                with self.assertRaises(AdmissionError):
                    self.drain().retire(1)
                self.assert_unchanged()


if __name__ == "__main__":
    unittest.main()
