"""Comprehensive unittest suite for the Codex-agy observable orchestrator."""

from __future__ import annotations

from contextlib import redirect_stdout
import io
import json
import os
import stat
import sys
import tempfile
import threading
import unittest
import urllib.request
from pathlib import Path
from typing import Any, Dict, List

REPO_ROOT = Path(__file__).resolve().parents[3]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.orchestrator import orchestrator as cli
from tools.orchestrator.agy_runner import build_agy_command, normalize_agy_line, run_agy_task
from tools.orchestrator.redaction import REDACTED, redact_text, redact_value
from tools.orchestrator.server import create_server, is_loopback_host
from tools.orchestrator.state import ConcurrencyError, StateStore, ValidationError


class RedactionTests(unittest.TestCase):
    def test_redacts_headers_keys_and_api_tokens(self) -> None:
        raw = (
            "Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.abc123456.sig789012 "
            "Cookie: mp_session=topsecretcookie123; theme=dark "
            "api_key=sk-ant-1234567890abcdef123456 "
            "gh=ghp_abcdefghijklmnopqrstuvwxyz123456 "
            "google=AIzaSyA1234567890bcdefghijklmnop"
        )
        cleaned = redact_text(raw)
        self.assertNotIn("eyJhbGciOi", cleaned)
        self.assertNotIn("topsecretcookie123", cleaned)
        self.assertNotIn("sk-ant-1234567890abcdef123456", cleaned)
        self.assertNotIn("ghp_abcdefghijklmnopqrstuvwxyz123456", cleaned)
        self.assertNotIn("AIzaSyA1234567890bcdefghijklmnop", cleaned)
        self.assertIn("Bearer [REDACTED]", cleaned)
        self.assertIn("Cookie: [REDACTED]", cleaned)

    def test_redacts_dict_secrets_but_preserves_token_counts(self) -> None:
        payload: Dict[str, Any] = {
            "password": "my-password",
            "passwd": "p1",
            "access_token": "tok_12345",
            "client_secret": "sec_12345",
            "cookie": "sid=abc",
            "nested": {"authorization": "Bearer secret_abc_123456"},
            "usage": {
                "input_tokens": 320,
                "output_tokens": 110,
                "total_tokens": 430,
            },
        }
        redacted = redact_value(payload)
        self.assertEqual(redacted["password"], REDACTED)
        self.assertEqual(redacted["passwd"], REDACTED)
        self.assertEqual(redacted["access_token"], REDACTED)
        self.assertEqual(redacted["client_secret"], REDACTED)
        self.assertEqual(redacted["cookie"], REDACTED)
        self.assertEqual(redacted["nested"]["authorization"], REDACTED)
        self.assertEqual(redacted["usage"]["input_tokens"], 320)
        self.assertEqual(redacted["usage"]["output_tokens"], 110)
        self.assertEqual(redacted["usage"]["total_tokens"], 430)


class StateAndCliTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.runtime_dir = Path(self.tmp.name) / ".orchestrator"
        self.store = StateStore(runtime_dir=self.runtime_dir)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_init_event_status_and_example_plan(self) -> None:
        plan_path = REPO_ROOT / "tools" / "orchestrator" / "examples" / "plan.json"
        out = io.StringIO()
        with redirect_stdout(out):
            rc = cli.main(
                [
                    "--runtime-dir",
                    str(self.runtime_dir),
                    "init",
                    "--title",
                    "Example Verification",
                    "--plan",
                    str(plan_path),
                    "--run-id",
                    "run-test-1",
                ]
            )
        self.assertEqual(rc, 0)
        self.assertIn("run-test-1", out.getvalue())

        # Transition t1 (sync-audit) queued -> running -> passed
        out = io.StringIO()
        with redirect_stdout(out):
            rc = cli.main(
                [
                    "--runtime-dir",
                    str(self.runtime_dir),
                    "event",
                    "--run-id",
                    "run-test-1",
                    "--task-id",
                    "sync-audit",
                    "--source",
                    "codex",
                    "--status",
                    "running",
                    "--message",
                    "Running sync-all check with token=supersecret123",
                    "--details",
                    '{"password": "hidden", "check": "sync-all"}',
                ]
            )
        self.assertEqual(rc, 0)

        out = io.StringIO()
        with redirect_stdout(out):
            rc = cli.main(
                [
                    "--runtime-dir",
                    str(self.runtime_dir),
                    "event",
                    "--run-id",
                    "run-test-1",
                    "--task-id",
                    "sync-audit",
                    "--source",
                    "codex",
                    "--status",
                    "passed",
                    "--message",
                    "Sync check passed",
                ]
            )
        self.assertEqual(rc, 0)

        status_json_out = io.StringIO()
        with redirect_stdout(status_json_out):
            rc = cli.main(
                [
                    "--runtime-dir",
                    str(self.runtime_dir),
                    "status",
                    "--run-id",
                    "run-test-1",
                    "--json",
                ]
            )
        self.assertEqual(rc, 0)
        status_payload = json.loads(status_json_out.getvalue())
        self.assertEqual(status_payload["run"]["run_id"], "run-test-1")

        status_txt_out = io.StringIO()
        with redirect_stdout(status_txt_out):
            rc = cli.main(
                [
                    "--runtime-dir",
                    str(self.runtime_dir),
                    "status",
                    "--run-id",
                    "run-test-1",
                ]
            )
        self.assertEqual(rc, 0)
        self.assertIn("sync-audit [passed]", status_txt_out.getvalue())

        run_obj = self.store.get_run("run-test-1")
        assert run_obj is not None
        self.assertEqual(run_obj["status"], "running")
        sync_task = next(t for t in run_obj["tasks"] if t["id"] == "sync-audit")
        self.assertEqual(sync_task["status"], "passed")
        self.assertIsNotNone(sync_task["started_at"])
        self.assertIsNotNone(sync_task["finished_at"])

        # Verify redaction in persisted events.jsonl
        events = self.store.read_events("run-test-1")
        self.assertEqual(len(events), 3)
        self.assertEqual([e["seq"] for e in events], [1, 2, 3])
        self.assertNotIn("supersecret123", events[1]["message"])
        self.assertEqual(events[1]["details"]["password"], REDACTED)
        self.assertEqual(events[1]["details"]["check"], "sync-all")

        # Verify atomic writes leave no leftover temp files
        tmp_leftovers = [p.name for p in self.runtime_dir.iterdir() if ".tmp." in p.name]
        self.assertEqual(tmp_leftovers, [])

    def test_single_writer_guard_and_parallel_reviewers(self) -> None:
        plan_file = Path(self.tmp.name) / "plan.json"
        plan_file.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "writer-1",
                            "title": "Writer 1",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["ios/"],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "writer-2",
                            "title": "Writer 2",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["android/"],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "rev-1",
                            "title": "Reviewer 1",
                            "depends_on": [],
                            "agent": "reviewer",
                            "write_scope": [],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "rev-2",
                            "title": "Reviewer 2",
                            "depends_on": [],
                            "agent": "reviewer",
                            "write_scope": [],
                            "gates": [],
                            "status": "queued",
                        },
                    ]
                }
            ),
            encoding="utf-8",
        )
        self.store.init_run("Concurrency Check", plan_path=plan_file, run_id="run-conc")
        self.store.record_event("run-conc", "writer-1", "agy", "running", "Started writer-1")

        # Second concurrent writer must be rejected
        with self.assertRaises(ConcurrencyError):
            self.store.record_event("run-conc", "writer-2", "agy", "running", "Started writer-2")

        # Read-only reviewers may run in parallel alongside a writer or each other
        self.store.record_event("run-conc", "rev-1", "reviewer", "running", "Review 1 running")
        self.store.record_event("run-conc", "rev-2", "reviewer", "running", "Review 2 running")

        # Once writer-1 finishes, writer-2 can run
        self.store.record_event("run-conc", "writer-1", "agy", "passed", "Finished writer-1")
        self.store.record_event("run-conc", "writer-2", "agy", "running", "Started writer-2")

    def test_rejects_cyclic_plan(self) -> None:
        bad_plan = Path(self.tmp.name) / "bad_plan.json"
        bad_plan.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "a",
                            "title": "A",
                            "depends_on": ["b"],
                            "agent": "codex",
                            "write_scope": [],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "b",
                            "title": "B",
                            "depends_on": ["a"],
                            "agent": "codex",
                            "write_scope": [],
                            "gates": [],
                            "status": "queued",
                        },
                    ]
                }
            ),
            encoding="utf-8",
        )
        with self.assertRaises(ValidationError):
            self.store.init_run("Bad Cycle", plan_path=bad_plan, run_id="run-bad")

    def test_concurrent_event_appends_preserve_all_events(self) -> None:
        self.store.init_run("Concurrent Append", run_id="run-threads")
        errors: List[Exception] = []

        def worker(idx: int) -> None:
            try:
                for n in range(10):
                    self.store.record_event(
                        run_id="run-threads",
                        task_id=f"rev-{idx}",
                        source="reviewer",
                        status="running" if n < 9 else "passed",
                        message=f"worker {idx} step {n}",
                    )
            except Exception as exc:  # pragma: no cover
                errors.append(exc)

        threads = [threading.Thread(target=worker, args=(i,)) for i in range(4)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

        self.assertEqual(errors, [])
        events = self.store.read_events("run-threads")
        # 1 init event + 4 * 10 worker events = 41
        self.assertEqual(len(events), 41)
        self.assertEqual([e["seq"] for e in events], list(range(1, 42)))


class AgyNormalizationAndRunnerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.runtime_dir = Path(self.tmp.name) / ".orchestrator"
        self.store = StateStore(runtime_dir=self.runtime_dir)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_normalize_init_tool_active_done_result_and_malformed(self) -> None:
        init_ev = normalize_agy_line(
            json.dumps({"event": "init", "session_id": "sess_1", "model": "gemini-pro"})
        )
        assert init_ev is not None
        self.assertEqual(init_ev["step"], "Initialize agy session")
        self.assertIn("Session initialized", init_ev["message"])
        self.assertEqual(init_ev["status"], "running")

        tool_active = normalize_agy_line(
            json.dumps(
                {
                    "event": "step_update",
                    "step_update": {
                        "state": "ACTIVE",
                        "step_type": "TOOL_CALL",
                        "tool_name": "read_file",
                    },
                }
            )
        )
        assert tool_active is not None
        self.assertEqual(tool_active["step"], "Tool: read_file")
        self.assertIn("Running tool: read_file", tool_active["message"])

        tool_done = normalize_agy_line(
            json.dumps(
                {
                    "event": "step_update",
                    "step_update": {
                        "state": "DONE",
                        "step_type": "TOOL_CALL",
                        "tool_name": "read_file",
                        "duration_seconds": 0.42,
                        "usage": {"input_tokens": 100, "output_tokens": 25},
                    },
                }
            )
        )
        assert tool_done is not None
        self.assertIn("Completed tool: read_file", tool_done["message"])
        self.assertIn("0.42s", tool_done["message"])
        self.assertEqual(tool_done["usage"], {"input_tokens": 100, "output_tokens": 25})

        # Hidden reasoning must never leak text_delta
        thought_ev = normalize_agy_line(
            json.dumps(
                {
                    "event": "step_update",
                    "step_update": {
                        "state": "ACTIVE",
                        "step_type": "THINKING",
                        "text_delta": "SECRET_CHAIN_OF_THOUGHT_TEXT",
                    },
                }
            )
        )
        assert thought_ev is not None
        self.assertNotIn("SECRET_CHAIN_OF_THOUGHT_TEXT", json.dumps(thought_ev))

        res_ev = normalize_agy_line(
            json.dumps(
                {
                    "event": "result",
                    "result": {
                        "status": "success",
                        "response": "Patched with Bearer secret_token_xyz",
                        "duration_seconds": 1.75,
                        "usage": {"total_tokens": 250},
                    },
                }
            )
        )
        assert res_ev is not None
        self.assertEqual(res_ev["status"], "passed")
        self.assertTrue(res_ev["is_terminal_result"])
        self.assertNotIn("secret_token_xyz", json.dumps(res_ev))

        # Malformed JSON lines are safely converted to warning events
        bad_json = normalize_agy_line("{not valid json")
        assert bad_json is not None
        self.assertEqual(bad_json["kind"], "warning")
        self.assertEqual(bad_json["status"], "running")

        non_obj = normalize_agy_line("[1, 2, 3]")
        assert non_obj is not None
        self.assertEqual(non_obj["kind"], "warning")

    def test_build_agy_command_flags(self) -> None:
        cmd_safe = build_agy_command(
            prompt_text="Check status",
            mode="auto",
            effort="medium",
            schema_path="schema.json",
            allow_all_tools=False,
            print_timeout="0",
            agy_bin="/opt/homebrew/bin/agy",
        )
        self.assertNotIn("--dangerously-skip-permissions", cmd_safe)
        self.assertIn("--output-format", cmd_safe)
        self.assertIn("stream-json", cmd_safe)
        self.assertIn("--json-schema", cmd_safe)

        cmd_all = build_agy_command(
            prompt_text="Edit file",
            allow_all_tools=True,
            print_timeout="30",
            agy_bin="/opt/homebrew/bin/agy",
        )
        self.assertIn("--dangerously-skip-permissions", cmd_all)
        self.assertIn("30s", cmd_all)

    def test_run_agy_streams_raw_ndjson_and_normalizes_live(self) -> None:
        mock_agy = Path(self.tmp.name) / "mock_agy.py"
        mock_agy.write_text(
            """#!/usr/bin/env python3
import json, sys
print(json.dumps({"event": "init", "session_id": "s1", "model": "test-model"}), flush=True)
print("{malformed_line", flush=True)
print(json.dumps({"event": "step_update", "step_update": {"state": "ACTIVE", "step_type": "TOOL_CALL", "tool_name": "run_command"}}), flush=True)
print(json.dumps({"event": "step_update", "step_update": {"state": "DONE", "step_type": "TOOL_CALL", "tool_name": "run_command", "duration_seconds": 0.5}}), flush=True)
print(json.dumps({"event": "result", "result": {"status": "success", "response": "Done Authorization: Bearer topsecret12345", "duration_seconds": 1.1, "usage": {"total_tokens": 99}}}), flush=True)
sys.stderr.write("stderr warning token=abcsecret\\n")
sys.stderr.flush()
""",
            encoding="utf-8",
        )
        mock_agy.chmod(mock_agy.stat().st_mode | stat.S_IXUSR)

        prompt_file = Path(self.tmp.name) / "prompt.txt"
        prompt_file.write_text("Implement change", encoding="utf-8")

        self.store.init_run("Mock Agy Run", run_id="run-agy-1")
        old_env = os.environ.get("MOVIEPILOT_AGY")
        os.environ["MOVIEPILOT_AGY"] = str(mock_agy)
        try:
            exit_code, run_obj = run_agy_task(
                store=self.store,
                run_id="run-agy-1",
                task_id="task-1",
                prompt_file=prompt_file,
            )
        finally:
            if old_env is None:
                os.environ.pop("MOVIEPILOT_AGY", None)
            else:
                os.environ["MOVIEPILOT_AGY"] = old_env

        self.assertEqual(exit_code, 0)
        self.assertEqual(run_obj["status"], "passed")
        ndjson_path, stderr_path = self.store.task_log_paths("run-agy-1", "task-1")
        self.assertTrue(ndjson_path.exists())
        self.assertTrue(stderr_path.exists())
        self.assertIn("{malformed_line", ndjson_path.read_text(encoding="utf-8"))

        events = self.store.read_events("run-agy-1")
        messages = [e["message"] for e in events]
        self.assertTrue(any("Session initialized" in m for m in messages))
        self.assertTrue(any("Running tool: run_command" in m for m in messages))
        self.assertTrue(any("Completed tool: run_command" in m for m in messages))
        self.assertTrue(any("malformed" in m for m in messages))
        self.assertNotIn("topsecret12345", json.dumps(events))


class ServerSmokeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.runtime_dir = Path(self.tmp.name) / ".orchestrator"
        self.store = StateStore(runtime_dir=self.runtime_dir)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_refuses_non_loopback_unless_allowed(self) -> None:
        self.assertTrue(is_loopback_host("127.0.0.1"))
        self.assertTrue(is_loopback_host("localhost"))
        self.assertTrue(is_loopback_host("::1"))
        self.assertFalse(is_loopback_host("0.0.0.0"))
        with self.assertRaises(ValidationError):
            create_server(self.store, host="0.0.0.0", port=0, allow_remote=False, quiet=True)

    def test_http_endpoints_and_sse_smoke(self) -> None:
        self.store.init_run("Dashboard Smoke", run_id="run-srv")
        server, stop_event = create_server(
            self.store, host="127.0.0.1", port=0, default_run_id="run-srv", quiet=True
        )
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
        thread.start()
        port = server.server_address[1]
        base_url = f"http://127.0.0.1:{port}"

        try:
            with urllib.request.urlopen(f"{base_url}/api/health", timeout=3) as resp:
                self.assertEqual(resp.status, 200)
                health = json.loads(resp.read().decode("utf-8"))
                self.assertTrue(health["ok"])
                self.assertEqual(health["runs_count"], 1)

            with urllib.request.urlopen(f"{base_url}/api/state", timeout=3) as resp:
                self.assertEqual(resp.status, 200)
                snap = json.loads(resp.read().decode("utf-8"))
                self.assertEqual(snap["selected_run_id"], "run-srv")
                self.assertEqual(snap["run"]["title"], "Dashboard Smoke")

            with urllib.request.urlopen(f"{base_url}/", timeout=3) as resp:
                self.assertEqual(resp.status, 200)
                html = resp.read().decode("utf-8")
                self.assertIn("MoviePilot Orchestrator", html)

            # SSE stream receives initial state and subsequent live event
            with urllib.request.urlopen(f"{base_url}/api/events?run_id=run-srv", timeout=5) as sse_resp:
                self.assertEqual(sse_resp.status, 200)
                first_lines = []
                while True:
                    line = sse_resp.readline().decode("utf-8")
                    first_lines.append(line)
                    if line == "\n":
                        break
                initial_block = "".join(first_lines)
                self.assertIn("event: state", initial_block)

                self.store.record_event("run-srv", "t1", "codex", "running", "SSE live check")
                collected = ""
                for _ in range(30):
                    line = sse_resp.readline().decode("utf-8")
                    collected += line
                    if "SSE live check" in collected:
                        break
                self.assertIn("SSE live check", collected)
        finally:
            stop_event.set()
            server.shutdown()
            server.server_close()
            thread.join(timeout=3)


if __name__ == "__main__":
    unittest.main()
