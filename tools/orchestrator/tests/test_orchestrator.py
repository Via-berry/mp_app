"""Comprehensive unittest suite for the Codex-agy observable orchestrator."""

from __future__ import annotations

from contextlib import contextmanager, redirect_stdout
import errno
from html.parser import HTMLParser
import io
import json
import os
import re
import stat
import sys
import tempfile
import threading
import unittest
from unittest import mock
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List

REPO_ROOT = Path(__file__).resolve().parents[3]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.orchestrator import orchestrator as cli
from tools.orchestrator.agy_runner import (
    DEFAULT_AGY_BIN,
    DEFAULT_GEMINI_HIGH_MODEL,
    DEFAULT_GEMINI_XHIGH_MODEL,
    WORKBUDDY_EXPECTED_MODEL,
    build_agy_command,
    normalize_agy_line,
    resolve_agy_binary,
    resolve_worker_profile,
    run_agy_task,
    sanitize_ndjson_line_for_log,
    sanitize_stderr_line_for_log,
)
from tools.orchestrator.redaction import REDACTED, redact_text, redact_value
from tools.orchestrator.routing import (
    GEMINI_HIGH_PROFILE,
    GEMINI_XHIGH_PROFILE,
    WORKBUDDY_PROFILE,
    RoutingSignals,
    route_worker,
)
from tools.orchestrator.server import (
    DASHBOARD_HTML_PATH,
    DashboardRequestHandler,
    create_server,
    is_loopback_host,
)
from tools.orchestrator.state import ConcurrencyError, StateStore, ValidationError
from tools.orchestrator.worker_health import (
    DEFAULT_WORKBUDDY_HEALTH_TIMEOUT,
    DEFAULT_WORKBUDDY_HEALTH_URL,
    MAX_HEALTH_TIMEOUT_SECONDS,
    MIN_HEALTH_TIMEOUT_SECONDS,
    WorkerHealthResult,
    check_workbuddy_health,
    check_worker_health,
    resolve_health_timeout,
    resolve_health_url,
    validate_health_url,
)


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

    def test_redacts_numeric_secrets_and_all_uri_scheme_userinfo(self) -> None:
        payload: Dict[str, Any] = {
            "password": 123456,
            "pin": 4321,
            "user_pin": 9999,
            "token": 888888,
            "secret": 777,
            "has_token": True,
            "usage": {
                "input_tokens": 100,
                "output_tokens": 50,
                "reasoning_tokens": 25,
                "total_tokens": 175,
                "token_count": 175,
            },
        }
        redacted = redact_value(payload)
        self.assertEqual(redacted["password"], REDACTED)
        self.assertEqual(redacted["pin"], REDACTED)
        self.assertEqual(redacted["user_pin"], REDACTED)
        self.assertEqual(redacted["token"], REDACTED)
        self.assertEqual(redacted["secret"], REDACTED)
        self.assertIs(redacted["has_token"], True)
        self.assertEqual(redacted["usage"]["input_tokens"], 100)
        self.assertEqual(redacted["usage"]["output_tokens"], 50)
        self.assertEqual(redacted["usage"]["reasoning_tokens"], 25)
        self.assertEqual(redacted["usage"]["total_tokens"], 175)
        self.assertEqual(redacted["usage"]["token_count"], 175)

        urls = (
            "postgres://admin:pg_secret_pw@db.internal:5432/app "
            "redis://:redis_secret_99@cache.internal:6379/0 "
            "amqp://guest:rabbit_pw@mq.internal:5672/ "
            "ftp://deploy:ftp_pw@files.internal/releases "
            "mongodb+srv://root:mongo_pw@cluster0.internal/db "
            "https://ghp_embedded_token_123@github.com/org/repo.git "
            "https://example.com/@public_handle "
            "https://example.com/search?email=alice@example.com"
        )
        cleaned = redact_text(urls)
        for leaked in (
            "pg_secret_pw",
            "redis_secret_99",
            "rabbit_pw",
            "ftp_pw",
            "mongo_pw",
            "ghp_embedded_token_123",
        ):
            self.assertNotIn(leaked, cleaned)
        self.assertIn("postgres://[REDACTED]@db.internal:5432/app", cleaned)
        self.assertIn("redis://[REDACTED]@cache.internal:6379/0", cleaned)
        self.assertIn("amqp://[REDACTED]@mq.internal:5672/", cleaned)
        self.assertIn("https://example.com/@public_handle", cleaned)
        self.assertIn("https://example.com/search?email=alice@example.com", cleaned)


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

    def test_run_level_override_for_failed_and_blocked_with_planned_tasks(self) -> None:
        plan_file = Path(self.tmp.name) / "plan_override.json"
        plan_file.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "t1",
                            "title": "Task 1",
                            "depends_on": [],
                            "agent": "codex",
                            "write_scope": [],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "t2",
                            "title": "Task 2",
                            "depends_on": ["t1"],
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
        self.store.init_run("Override Check", plan_path=plan_file, run_id="run-ovr")
        self.store.record_event("run-ovr", "t1", "codex", "passed", "t1 passed")

        # Explicit __run__ failed override must survive later ordinary task events
        with redirect_stdout(io.StringIO()):
            rc = cli.main(
                [
                    "--runtime-dir",
                    str(self.runtime_dir),
                    "event",
                    "--run-id",
                    "run-ovr",
                    "--task-id",
                    "__run__",
                    "--source",
                    "codex",
                    "--status",
                    "failed",
                    "--kind",
                    "result",
                    "--message",
                    "Quality gate failed",
                ]
            )
        self.assertEqual(rc, 0)
        run_obj = self.store.get_run("run-ovr")
        assert run_obj is not None
        self.assertEqual(run_obj["status"], "failed")
        self.assertEqual(run_obj["status_override"], "failed")
        failed_finished_at = run_obj["finished_at"]
        self.assertIsNotNone(failed_finished_at)

        # Ordinary task events must not overwrite __run__ terminal status or clear finished_at
        self.store.record_event("run-ovr", "t2", "reviewer", "running", "t2 started")
        self.store.record_event("run-ovr", "t2", "reviewer", "passed", "t2 passed")
        run_obj = self.store.get_run("run-ovr")
        assert run_obj is not None
        self.assertEqual(run_obj["status"], "failed")
        self.assertEqual(run_obj["finished_at"], failed_finished_at)

        # A later explicit __run__ blocked event changes it, and ordinary events keep blocked
        self.store.record_event("run-ovr", "__run__", "codex", "blocked", "Blocked on external review", kind="result")
        self.store.record_event("run-ovr", "t1", "codex", "passed", "t1 re-confirmed")
        run_obj = self.store.get_run("run-ovr")
        assert run_obj is not None
        self.assertEqual(run_obj["status"], "blocked")
        self.assertIsNotNone(run_obj["finished_at"])

        # A later explicit __run__ passed event updates it to passed
        self.store.record_event("run-ovr", "__run__", "codex", "passed", "Unblocked and passed", kind="result")
        run_obj = self.store.get_run("run-ovr")
        assert run_obj is not None
        self.assertEqual(run_obj["status"], "passed")
        self.assertIsNotNone(run_obj["finished_at"])

    def test_non_terminal_run_milestone_does_not_set_status_override(self) -> None:
        plan_file = Path(self.tmp.name) / "plan_nonterminal.json"
        plan_file.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "t1",
                            "title": "Task 1",
                            "depends_on": [],
                            "agent": "codex",
                            "write_scope": [],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "t2",
                            "title": "Task 2",
                            "depends_on": ["t1"],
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
        self.store.init_run("Nonterminal Milestone", plan_path=plan_file, run_id="run-nt")
        self.store.record_event(
            "run-nt",
            "__run__",
            "codex",
            "running",
            "Starting orchestrated run",
            kind="milestone",
        )
        run_obj = self.store.get_run("run-nt")
        assert run_obj is not None
        self.assertIsNone(run_obj.get("status_override"))
        self.assertEqual(run_obj["status"], "running")

        # Ordinary task completion must still derive 'passed' normally
        self.store.record_event("run-nt", "t1", "codex", "passed", "t1 passed")
        self.store.record_event("run-nt", "t2", "reviewer", "passed", "t2 passed")
        run_obj = self.store.get_run("run-nt")
        assert run_obj is not None
        self.assertIsNone(run_obj.get("status_override"))
        self.assertEqual(run_obj["status"], "passed")
        self.assertIsNotNone(run_obj["finished_at"])

    def test_bounds_oversized_event_details_after_redaction(self) -> None:
        self.store.init_run("Details Cap", run_id="run-cap")
        big_details = {
            "password": "SUPER_SECRET_PASSWORD_123",
            "blob": "x" * 1800,
            "extra": {f"k{i}": "y" * 600 for i in range(25)},
        }
        _, evt = self.store.record_event(
            run_id="run-cap",
            task_id="t1",
            source="codex",
            status="running",
            message="Big details",
            details=big_details,
        )
        details = evt["details"]
        self.assertTrue(details["truncated"])
        self.assertGreater(details["original_size"], 8192)
        self.assertLessEqual(len(json.dumps(details, ensure_ascii=False).encode("utf-8")), 8192)
        self.assertNotIn("SUPER_SECRET_PASSWORD_123", json.dumps(evt))

    def test_checkpoint_cli_and_help_outputs(self) -> None:
        plan_file = Path(self.tmp.name) / "plan_ckpt.json"
        plan_file.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "t1",
                            "title": "Audit",
                            "depends_on": [],
                            "agent": "codex",
                            "write_scope": [],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "t2",
                            "title": "Implement",
                            "depends_on": ["t1"],
                            "agent": "agy",
                            "write_scope": ["tools/orchestrator/"],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "t3",
                            "title": "Verify",
                            "depends_on": ["t2"],
                            "agent": "reviewer",
                            "write_scope": [],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "t4",
                            "title": "Independent check",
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
        self.store.init_run("Checkpoint Run", plan_path=plan_file, run_id="run-ckpt")
        self.store.record_event(
            "run-ckpt",
            "t1",
            "codex",
            "passed",
            "Audit passed with token=SECRET_AUDIT_TOK",
            details={"commit": "abc1234"},
        )
        self.store.record_event(
            "run-ckpt",
            "t2",
            "agy",
            "blocked",
            "Blocked waiting for fixture",
            details={"conversation_id": "conv-ckpt-42"},
            require_planned_agy=True,
        )

        # Write to default .orchestrator/checkpoints/<run_id>.json + .md
        out = io.StringIO()
        with redirect_stdout(out):
            rc = cli.main(
                [
                    "--runtime-dir",
                    str(self.runtime_dir),
                    "checkpoint",
                    "--run-id",
                    "run-ckpt",
                ]
            )
        self.assertEqual(rc, 0)
        default_json = self.runtime_dir / "checkpoints" / "run-ckpt.json"
        default_md = self.runtime_dir / "checkpoints" / "run-ckpt.md"
        self.assertTrue(default_json.exists())
        self.assertTrue(default_md.exists())

        ckpt = json.loads(default_json.read_text(encoding="utf-8"))
        self.assertEqual(ckpt["run_id"], "run-ckpt")
        self.assertEqual(ckpt["status"], "blocked")
        self.assertEqual(ckpt["counts"]["passed"], 1)
        self.assertEqual(ckpt["counts"]["blocked"], 1)
        self.assertEqual(ckpt["counts"]["queued"], 2)
        self.assertEqual(ckpt["task_commits"]["t1"], ["abc1234"])
        self.assertEqual(ckpt["task_conversation_ids"]["t2"], "conv-ckpt-42")
        self.assertEqual([t["id"] for t in ckpt["next_tasks"]], ["t4"])
        blocker_ids = {b["task_id"] for b in ckpt["open_blockers"]}
        self.assertIn("t2", blocker_ids)
        self.assertIn("t3", blocker_ids)
        self.assertNotIn("SECRET_AUDIT_TOK", default_json.read_text(encoding="utf-8"))
        self.assertNotIn("SECRET_AUDIT_TOK", default_md.read_text(encoding="utf-8"))

        # Custom --output path
        custom_out = Path(self.tmp.name) / "custom_ckpt.json"
        with redirect_stdout(io.StringIO()):
            rc = cli.main(
                [
                    "--runtime-dir",
                    str(self.runtime_dir),
                    "checkpoint",
                    "--run-id",
                    "run-ckpt",
                    "--output",
                    str(custom_out),
                ]
            )
        self.assertEqual(rc, 0)
        self.assertTrue(custom_out.exists())
        self.assertTrue(custom_out.with_suffix(".md").exists())

        # Verify help texts include checkpoint and final run-level reporting syntax
        help_out = io.StringIO()
        with redirect_stdout(help_out):
            with self.assertRaises(SystemExit) as cm:
                cli.main(["--help"])
        self.assertEqual(cm.exception.code, 0)
        self.assertIn("checkpoint", help_out.getvalue())
        self.assertIn("event --task-id __run__ --status passed|failed|blocked --kind result", help_out.getvalue())

        ev_help_out = io.StringIO()
        with redirect_stdout(ev_help_out):
            with self.assertRaises(SystemExit) as cm2:
                cli.main(["event", "--help"])
        self.assertEqual(cm2.exception.code, 0)
        self.assertIn("event --task-id __run__ --status passed|failed|blocked --kind result", ev_help_out.getvalue())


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

        real_init_ev = normalize_agy_line(
            json.dumps(
                {
                    "event": "init",
                    "conversation_id": "conv-top-123",
                    "init": {"session_id": "sess_nested", "model": "gemini-pro"},
                }
            )
        )
        assert real_init_ev is not None
        self.assertEqual(real_init_ev["conversation_id"], "conv-top-123")
        self.assertEqual(real_init_ev["details"]["conversation_id"], "conv-top-123")
        self.assertEqual(real_init_ev["details"]["session_id"], "sess_nested")
        self.assertEqual(real_init_ev["details"]["model"], "gemini-pro")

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

    def test_unknown_event_allowlists_and_excludes_reasoning_at_every_depth(self) -> None:
        ev1 = normalize_agy_line(
            json.dumps(
                {
                    "event": "reasoning",
                    "content": "SECRET_THOUGHT_CONTENT",
                    "text": "SECRET_TEXT_1",
                    "thinking": "SECRET_THINKING_1",
                    "thought": "SECRET_THOUGHT_1",
                    "reasoning": "SECRET_REASONING_1",
                    "analysis": "SECRET_ANALYSIS_1",
                    "conversation_id": "conv-safe-1",
                    "session_id": "sess-safe-1",
                    "step_index": 2,
                    "step_type": "REASONING",
                    "tool_name": "grep",
                    "state": "ACTIVE",
                    "duration_seconds": 0.5,
                    "usage": {
                        "input_tokens": 12,
                        "reasoning": "SECRET_NESTED_REASONING",
                        "nested": {
                            "thought": "SECRET_DEEP_THOUGHT",
                            "content": "SECRET_DEEP_CONTENT",
                            "analysis": "SECRET_DEEP_ANALYSIS",
                        },
                    },
                }
            )
        )
        assert ev1 is not None
        dumped1 = json.dumps(ev1)
        for secret in (
            "SECRET_THOUGHT_CONTENT",
            "SECRET_TEXT_1",
            "SECRET_THINKING_1",
            "SECRET_THOUGHT_1",
            "SECRET_REASONING_1",
            "SECRET_ANALYSIS_1",
            "SECRET_NESTED_REASONING",
            "SECRET_DEEP_THOUGHT",
            "SECRET_DEEP_CONTENT",
            "SECRET_DEEP_ANALYSIS",
        ):
            self.assertNotIn(secret, dumped1)
        self.assertEqual(ev1["conversation_id"], "conv-safe-1")
        self.assertEqual(ev1["details"]["conversation_id"], "conv-safe-1")
        self.assertEqual(ev1["details"]["session_id"], "sess-safe-1")
        self.assertEqual(ev1["details"]["step_index"], 2)
        self.assertEqual(ev1["details"]["tool_name"], "grep")
        self.assertEqual(ev1["details"]["usage"]["input_tokens"], 12)

        ev2 = normalize_agy_line(
            json.dumps(
                {
                    "event": {"type": "thought", "thinking": "SECRET_EVENT_OBJ_THINKING"},
                    "payload": {"reasoning": "SECRET_PAYLOAD_REASONING"},
                    "result": {"status": "ok", "text": "SECRET_RESULT_TEXT"},
                    "extra_arbitrary": "SHOULD_NOT_BE_COPIED",
                }
            )
        )
        assert ev2 is not None
        dumped2 = json.dumps(ev2)
        for secret in (
            "SECRET_EVENT_OBJ_THINKING",
            "SECRET_PAYLOAD_REASONING",
            "SECRET_RESULT_TEXT",
            "SHOULD_NOT_BE_COPIED",
        ):
            self.assertNotIn(secret, dumped2)
        self.assertEqual(ev2["details"]["event"], "thought")
        self.assertEqual(ev2["details"]["result_status"], "ok")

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
        self.assertNotIn("--conversation", cmd_safe)
        self.assertIn("--output-format", cmd_safe)
        self.assertIn("stream-json", cmd_safe)
        self.assertIn("--json-schema", cmd_safe)

        cmd_all = build_agy_command(
            prompt_text="Edit file",
            allow_all_tools=True,
            print_timeout="30",
            agy_bin="/opt/homebrew/bin/agy",
            conversation_id="conv-rework-99",
        )
        self.assertIn("--dangerously-skip-permissions", cmd_all)
        self.assertIn("30s", cmd_all)
        conv_idx = cmd_all.index("--conversation")
        self.assertEqual(cmd_all[conv_idx + 1], "conv-rework-99")

    def test_cli_parser_and_conversation_id_persistence_for_rework(self) -> None:
        parser = cli._build_parser()
        parsed_with_conv = parser.parse_args(
            [
                "run-agy",
                "--run-id",
                "r1",
                "--task-id",
                "t1",
                "--prompt-file",
                "prompt.txt",
                "--conversation",
                "conv-cli-123",
            ]
        )
        self.assertEqual(parsed_with_conv.conversation, "conv-cli-123")

        parsed_without_conv = parser.parse_args(
            [
                "run-agy",
                "--run-id",
                "r1",
                "--task-id",
                "t1",
                "--prompt-file",
                "prompt.txt",
            ]
        )
        self.assertIsNone(parsed_without_conv.conversation)

        # StateStore.record_event preserves and updates task.conversation_id cleanly
        conv_plan = Path(self.tmp.name) / "conv_plan.json"
        conv_plan.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "t1",
                            "title": "Task 1",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["ios/"],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "t2",
                            "title": "Task 2",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["android/"],
                            "gates": [],
                            "status": "queued",
                        },
                    ]
                }
            ),
            encoding="utf-8",
        )
        self.store.init_run("Conversation Persistence", plan_path=conv_plan, run_id="run-conv")
        self.store.record_event(
            run_id="run-conv",
            task_id="t1",
            source="agy",
            status="running",
            message="Session initialized",
            details={"conversation_id": "conv-initial-1"},
        )
        run_obj = self.store.get_run("run-conv")
        assert run_obj is not None
        t1 = next(t for t in run_obj["tasks"] if t["id"] == "t1")
        self.assertEqual(t1["conversation_id"], "conv-initial-1")

        # Non-agy event must not overwrite an existing conversation_id
        self.store.record_event(
            run_id="run-conv",
            task_id="t1",
            source="reviewer",
            status="running",
            message="Reviewer note",
            details={"conversation_id": "conv-stale-other"},
        )
        run_obj = self.store.get_run("run-conv")
        assert run_obj is not None
        t1 = next(t for t in run_obj["tasks"] if t["id"] == "t1")
        self.assertEqual(t1["conversation_id"], "conv-initial-1")

        # agy reporting an updated active conversation_id updates it
        self.store.record_event(
            run_id="run-conv",
            task_id="t1",
            source="agy",
            status="passed",
            message="Resumed session completed",
            details={"conversation_id": "conv-active-2"},
        )
        status_out = io.StringIO()
        with redirect_stdout(status_out):
            rc = cli.main(
                [
                    "--runtime-dir",
                    str(self.runtime_dir),
                    "status",
                    "--run-id",
                    "run-conv",
                    "--json",
                ]
            )
        self.assertEqual(rc, 0)
        status_json = json.loads(status_out.getvalue())
        self.assertEqual(status_json["run"]["tasks"][0]["conversation_id"], "conv-active-2")

        # End-to-end run-agy --conversation passes --conversation to agy and updates task.conversation_id
        argv_capture = Path(self.tmp.name) / "argv.json"
        mock_agy = Path(self.tmp.name) / "mock_agy_conv.py"
        mock_agy.write_text(
            f"""#!/usr/bin/env python3
import json, sys
from pathlib import Path
Path({repr(str(argv_capture))}).write_text(json.dumps(sys.argv[1:]), encoding="utf-8")
print(json.dumps({{"event": "init", "conversation_id": "conv-from-init-99", "init": {{"model": "test-model"}}}}), flush=True)
print(json.dumps({{"event": "result", "result": {{"status": "success", "duration_seconds": 0.2}}}}), flush=True)
""",
            encoding="utf-8",
        )
        mock_agy.chmod(mock_agy.stat().st_mode | stat.S_IXUSR)
        prompt_file = Path(self.tmp.name) / "rework_prompt.txt"
        prompt_file.write_text("Fix review comment", encoding="utf-8")

        old_env = os.environ.get("MOVIEPILOT_AGY")
        os.environ["MOVIEPILOT_AGY"] = str(mock_agy)
        try:
            out = io.StringIO()
            with redirect_stdout(out):
                rc = cli.main(
                    [
                        "--runtime-dir",
                        str(self.runtime_dir),
                        "run-agy",
                        "--run-id",
                        "run-conv",
                        "--task-id",
                        "t2",
                        "--prompt-file",
                        str(prompt_file),
                        "--conversation",
                        "conv-rework-seed",
                    ]
                )
            self.assertEqual(rc, 0)
        finally:
            if old_env is None:
                os.environ.pop("MOVIEPILOT_AGY", None)
            else:
                os.environ["MOVIEPILOT_AGY"] = old_env

        captured = json.loads(argv_capture.read_text(encoding="utf-8"))
        self.assertIn("--conversation", captured)
        self.assertEqual(captured[captured.index("--conversation") + 1], "conv-rework-seed")
        events = self.store.read_events("run-conv")
        t2_launch = next(e for e in events if e["task_id"] == "t2" and e["step"] == "Launch agy")
        self.assertEqual(t2_launch["details"]["conversation_id"], "conv-rework-seed")
        run_obj = self.store.get_run("run-conv")
        assert run_obj is not None
        t2 = next(t for t in run_obj["tasks"] if t["id"] == "t2")
        self.assertEqual(t2["conversation_id"], "conv-from-init-99")

    def test_sanitize_log_lines_redacts_and_replaces_unparseable_lines(self) -> None:
        secret_line = json.dumps(
            {
                "event": "step_update",
                "step_update": {
                    "state": "DONE",
                    "step_type": "TOOL_CALL",
                    "tool_name": "run_command",
                    "tool_info": {
                        "parameters": {"CommandLine": "curl -H 'Authorization: Bearer tok_live_987654' https://example.com"},
                        "output": "Set-Cookie: sid=cookie_secret_456; HttpOnly",
                    },
                },
            }
        )
        sanitized = sanitize_ndjson_line_for_log(secret_line)
        self.assertNotIn("tok_live_987654", sanitized)
        self.assertNotIn("cookie_secret_456", sanitized)
        parsed = json.loads(sanitized)
        self.assertEqual(parsed["event"], "step_update")
        self.assertIn(REDACTED, parsed["step_update"]["tool_info"]["parameters"]["CommandLine"])

        # Unparseable line carrying a secret must be replaced by a safe placeholder
        broken = '{"password": "unterminated_secret_value_999'
        placeholder = sanitize_ndjson_line_for_log(broken)
        self.assertNotIn("unterminated_secret_value_999", placeholder)
        ph_obj = json.loads(placeholder)
        self.assertEqual(ph_obj["event"], "log_parse_error")

        # Reasoning text_delta is scrubbed even in sanitized NDJSON logs
        thinking_line = json.dumps(
            {
                "event": "step_update",
                "step_update": {
                    "state": "ACTIVE",
                    "step_type": "THINKING",
                    "text_delta": "INTERNAL_CHAIN_OF_THOUGHT",
                },
            }
        )
        sanitized_thinking = sanitize_ndjson_line_for_log(thinking_line)
        self.assertNotIn("INTERNAL_CHAIN_OF_THOUGHT", sanitized_thinking)

        # Adversarial variants: event.type, top-level step_type/text_delta, nested step_update, thinking/thought/reasoning/analysis
        adversarial_lines = [
            json.dumps({"event": {"type": "reasoning"}, "content": "ADV_SECRET_1", "text": "ADV_SECRET_2"}),
            json.dumps({"type": "thinking", "delta": "ADV_SECRET_3", "usage": {"reasoning_tokens": 42}}),
            json.dumps({"event": "step_update", "step_type": "THINKING", "text_delta": "ADV_SECRET_4"}),
            json.dumps({"step_type": "ANALYSIS", "text_delta": "ADV_SECRET_5"}),
            json.dumps({"type": "step_update", "step_update": {"step_type": "REASONING", "text_delta": "ADV_SECRET_6", "content": "ADV_SECRET_7"}}),
            json.dumps({"event": "custom", "nested": {"thinking": "ADV_SECRET_8", "thought": "ADV_SECRET_9", "reasoning": "ADV_SECRET_10", "analysis": "ADV_SECRET_11"}}),
            # Inherited reasoning_context cases:
            json.dumps({"event": "step_update", "step_type": "THINKING", "step_update": {"text_delta": "ADV_SECRET_12"}}),
            json.dumps({"event": {"type": "thought"}, "result": {"status": "ok", "text": "ADV_SECRET_13"}}),
            json.dumps(
                {
                    "event": "reasoning",
                    "step_index": 7,
                    "duration_seconds": 1.25,
                    "tool_name": "read_file",
                    "path": "tools/orchestrator/state.py",
                    "usage": {"input_tokens": 80, "output_tokens": 20, "reasoning_tokens": 15},
                    "choices": [{"delta": {"content": "ADV_SECRET_14"}, "message": {"text": "ADV_SECRET_15"}}],
                    "parts": [{"text": "ADV_SECRET_16"}, "ADV_SECRET_17"],
                    "blocks": [{"summary": "ADV_SECRET_18", "output": "ADV_SECRET_19"}],
                    "details": {"message": "ADV_SECRET_20", "text_delta": "ADV_SECRET_21"},
                }
            ),
            json.dumps(
                {
                    "event": "step_update",
                    "step_type": "TEXT",
                    "analysis_text": "ADV_SECRET_22",
                    "analysis_delta": "ADV_SECRET_23",
                    "nested": {"internal_analysis": {"summary": "ADV_SECRET_24", "parts": [{"text": "ADV_SECRET_25"}]}},
                }
            ),
        ]
        for idx, adv in enumerate(adversarial_lines, start=1):
            san = sanitize_ndjson_line_for_log(adv)
            for n in range(1, 26):
                self.assertNotIn(f"ADV_SECRET_{n}", san)
            parsed_san = json.loads(san)
            if idx == 2:
                self.assertEqual(parsed_san["usage"]["reasoning_tokens"], 42)
            elif idx == 7:
                self.assertEqual(parsed_san["event"], "step_update")
                self.assertEqual(parsed_san["step_type"], "THINKING")
                self.assertEqual(parsed_san["step_update"]["text_delta"], REDACTED)
            elif idx == 8:
                self.assertEqual(parsed_san["event"]["type"], "thought")
                self.assertEqual(parsed_san["result"]["status"], "ok")
                self.assertEqual(parsed_san["result"]["text"], REDACTED)
            elif idx == 9:
                self.assertEqual(parsed_san["event"], "reasoning")
                self.assertEqual(parsed_san["step_index"], 7)
                self.assertEqual(parsed_san["duration_seconds"], 1.25)
                self.assertEqual(parsed_san["tool_name"], "read_file")
                self.assertEqual(parsed_san["path"], "tools/orchestrator/state.py")
                self.assertEqual(parsed_san["usage"], {"input_tokens": 80, "output_tokens": 20, "reasoning_tokens": 15})
                self.assertEqual(parsed_san["choices"][0]["delta"]["content"], REDACTED)
                self.assertEqual(parsed_san["choices"][0]["message"]["text"], REDACTED)
                self.assertEqual(parsed_san["parts"][0]["text"], REDACTED)
                self.assertEqual(parsed_san["parts"][1], REDACTED)
                self.assertEqual(parsed_san["blocks"][0]["summary"], REDACTED)
                self.assertEqual(parsed_san["blocks"][0]["output"], REDACTED)
                self.assertEqual(parsed_san["details"]["message"], REDACTED)
                self.assertEqual(parsed_san["details"]["text_delta"], REDACTED)

        # Verify shipped example agy result schema exists and is usable with build_agy_command
        schema_path = REPO_ROOT / "tools" / "orchestrator" / "examples" / "agy-result.schema.json"
        self.assertTrue(schema_path.exists())
        schema_obj = json.loads(schema_path.read_text(encoding="utf-8"))
        self.assertEqual(schema_obj["type"], "object")
        self.assertIn("status", schema_obj["properties"])
        self.assertIn("summary", schema_obj["properties"])
        self.assertIn("changed_files", schema_obj["properties"])
        self.assertIn("checks", schema_obj["properties"])
        cmd = build_agy_command("Verify", schema_path=str(schema_path), agy_bin="/opt/homebrew/bin/agy")
        self.assertIn("--json-schema", cmd)
        self.assertIn(str(schema_path), cmd)

        # Stderr redaction
        stderr_out = sanitize_stderr_line_for_log("error api_key=sk-ant-1234567890abcdef123456 Cookie: sid=xyz\n")
        self.assertNotIn("sk-ant-1234567890abcdef123456", stderr_out)
        self.assertNotIn("sid=xyz", stderr_out)

    def test_normalize_tool_info_parameters_and_previews(self) -> None:
        # 1. run_command ACTIVE + DONE with oversized output (>500 chars) & secret
        cmd_active = normalize_agy_line(
            json.dumps(
                {
                    "event": "step_update",
                    "step_update": {
                        "state": "ACTIVE",
                        "step_type": "TOOL_CALL",
                        "tool_name": "run_command",
                        "tool_info": {
                            "parameters": {
                                "CommandLine": "curl -H 'Authorization: Bearer secret_cmd_123456' http://127.0.0.1:8765/api/health"
                            }
                        },
                    },
                }
            )
        )
        assert cmd_active is not None
        self.assertNotIn("secret_cmd_123456", json.dumps(cmd_active))
        self.assertIn("curl", cmd_active["details"]["command"])
        self.assertIn("Running tool: run_command:", cmd_active["message"])

        long_output = ("ok_line " * 120) + "password=super_secret_pw"
        cmd_done = normalize_agy_line(
            json.dumps(
                {
                    "event": "step_update",
                    "step_update": {
                        "state": "DONE",
                        "step_type": "TOOL_CALL",
                        "tool_name": "run_command",
                        "duration_seconds": 0.75,
                        "tool_info": {
                            "parameters": {"CommandLine": "python3 -m unittest"},
                            "output": long_output,
                        },
                    },
                }
            )
        )
        assert cmd_done is not None
        self.assertIn("python3 -m unittest", cmd_done["message"])
        self.assertLessEqual(len(cmd_done["details"]["output_preview"]), 500)
        self.assertNotIn("super_secret_pw", cmd_done["details"]["output_preview"])

        # 2. update_steps
        steps_ev = normalize_agy_line(
            json.dumps(
                {
                    "event": "step_update",
                    "step_update": {
                        "state": "DONE",
                        "step_type": "TOOL_CALL",
                        "tool_name": "update_steps",
                        "tool_info": {
                            "parameters": {
                                "steps": [
                                    {"title": "Redact logs", "status": "done"},
                                    {"title": "Expose tool progress", "status": "in_progress"},
                                    {"title": "Run tests", "status": "pending"},
                                ]
                            }
                        },
                    },
                }
            )
        )
        assert steps_ev is not None
        self.assertEqual(steps_ev["details"]["steps_summary"]["total"], 3)
        self.assertEqual(steps_ev["details"]["steps_summary"]["counts"]["done"], 1)
        self.assertIn("Expose tool progress", steps_ev["message"])

        # 3. write_file / edit_file / grep
        write_ev = normalize_agy_line(
            json.dumps(
                {
                    "event": "step_update",
                    "step_update": {
                        "state": "ACTIVE",
                        "step_type": "TOOL_CALL",
                        "tool_name": "write_file",
                        "tool_info": {
                            "parameters": {
                                "Path": "/Users/vias/moviepilot_app/tools/orchestrator/server.py",
                                "Content": "FULL_FILE_CONTENT_SHOULD_NOT_BE_IN_DETAILS",
                            }
                        },
                    },
                }
            )
        )
        assert write_ev is not None
        self.assertEqual(
            write_ev["details"]["path"],
            "/Users/vias/moviepilot_app/tools/orchestrator/server.py",
        )
        self.assertIn("server.py", write_ev["message"])
        self.assertNotIn("FULL_FILE_CONTENT_SHOULD_NOT_BE_IN_DETAILS", json.dumps(write_ev))

        grep_ev = normalize_agy_line(
            json.dumps(
                {
                    "event": "step_update",
                    "step_update": {
                        "state": "DONE",
                        "step_type": "TOOL_CALL",
                        "tool_name": "grep",
                        "tool_info": {
                            "parameters": {
                                "Pattern": "Bearer",
                                "Path": "tools/orchestrator",
                            },
                            "output": "tools/orchestrator/redaction.py:10",
                        },
                    },
                }
            )
        )
        assert grep_ev is not None
        self.assertEqual(grep_ev["details"]["pattern"], "Bearer")
        self.assertEqual(grep_ev["details"]["path"], "tools/orchestrator")
        self.assertIn("output_preview", grep_ev["details"])

    def test_run_agy_redacts_persisted_ndjson_and_stderr_logs(self) -> None:
        mock_agy = Path(self.tmp.name) / "mock_agy.py"
        mock_agy.write_text(
            """#!/usr/bin/env python3
import json, sys
print(json.dumps({"event": "init", "session_id": "s1", "model": "test-model"}), flush=True)
print('{"broken_json": "SECRET_BROKEN_999', flush=True)
print(json.dumps({
    "event": "step_update",
    "step_update": {
        "state": "ACTIVE",
        "step_type": "TOOL_CALL",
        "tool_name": "run_command",
        "tool_info": {"parameters": {"CommandLine": "curl -H 'Authorization: Bearer SECRET_BEARER_777' http://localhost"}}
    }
}), flush=True)
print(json.dumps({
    "event": "step_update",
    "step_update": {
        "state": "DONE",
        "step_type": "TOOL_CALL",
        "tool_name": "run_command",
        "duration_seconds": 0.5,
        "tool_info": {"parameters": {"CommandLine": "echo ok"}, "output": "Cookie: session=SECRET_COOKIE_888"}
    }
}), flush=True)
print(json.dumps({"event": "result", "result": {"status": "success", "response": "Done Authorization: Bearer topsecret12345", "duration_seconds": 1.1, "usage": {"total_tokens": 99}}}), flush=True)
sys.stderr.write("stderr warning token=SECRET_STDERR_555 Cookie: sid=SECRET_COOKIE_STDERR\\n")
sys.stderr.flush()
""",
            encoding="utf-8",
        )
        mock_agy.chmod(mock_agy.stat().st_mode | stat.S_IXUSR)

        prompt_file = Path(self.tmp.name) / "prompt.txt"
        prompt_file.write_text("Implement change", encoding="utf-8")

        agy_plan = Path(self.tmp.name) / "agy_plan.json"
        agy_plan.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "task-1",
                            "title": "Implement change",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["shared/"],
                            "gates": [],
                            "status": "queued",
                        }
                    ]
                }
            ),
            encoding="utf-8",
        )
        self.store.init_run("Mock Agy Run", plan_path=agy_plan, run_id="run-agy-1")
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

        persisted_ndjson = ndjson_path.read_text(encoding="utf-8")
        persisted_stderr = stderr_path.read_text(encoding="utf-8")
        for leaked in (
            "SECRET_BROKEN_999",
            "SECRET_BEARER_777",
            "SECRET_COOKIE_888",
            "topsecret12345",
            "SECRET_STDERR_555",
            "SECRET_COOKIE_STDERR",
        ):
            self.assertNotIn(leaked, persisted_ndjson)
            self.assertNotIn(leaked, persisted_stderr)
        self.assertIn("log_parse_error", persisted_ndjson)

        events = self.store.read_events("run-agy-1")
        messages = [e["message"] for e in events]
        self.assertTrue(any("Session initialized" in m for m in messages))
        self.assertTrue(any("Running tool: run_command" in m for m in messages))
        self.assertTrue(any("Completed tool: run_command" in m for m in messages))
        self.assertTrue(any("malformed" in m for m in messages))
        self.assertNotIn("topsecret12345", json.dumps(events))

    def test_run_agy_fails_closed_on_unknown_wrong_agent_unmet_dep_and_concurrent_writers(self) -> None:
        plan_file = Path(self.tmp.name) / "fail_closed_plan.json"
        plan_file.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "dep-codex",
                            "title": "Precheck",
                            "depends_on": [],
                            "agent": "codex",
                            "write_scope": [],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "writer-a",
                            "title": "Writer A",
                            "depends_on": ["dep-codex"],
                            "agent": "agy",
                            "write_scope": ["ios/"],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "writer-b",
                            "title": "Writer B",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["android/"],
                            "gates": [],
                            "status": "queued",
                        },
                    ]
                }
            ),
            encoding="utf-8",
        )
        self.store.init_run("Fail Closed Plan", plan_path=plan_file, run_id="run-fc")
        prompt_file = Path(self.tmp.name) / "fc_prompt.txt"
        prompt_file.write_text("Run task", encoding="utf-8")

        # 1. Unknown task ID must fail closed and never auto-register
        with self.assertRaises(ValidationError):
            run_agy_task(self.store, "run-fc", "mistyped-task", prompt_file)
        with self.assertRaises(ValidationError):
            self.store.record_event("run-fc", "mistyped-agy", "agy", "running", "Should fail")
        run_obj = self.store.get_run("run-fc")
        assert run_obj is not None
        self.assertNotIn("mistyped-task", [t["id"] for t in run_obj["tasks"]])
        self.assertNotIn("mistyped-agy", [t["id"] for t in run_obj["tasks"]])

        # Ad-hoc non-writer codex/reviewer progress remains allowed and non-writer
        self.store.record_event("run-fc", "adhoc-rev", "reviewer", "running", "Ad-hoc review")
        run_obj = self.store.get_run("run-fc")
        assert run_obj is not None
        adhoc = next(t for t in run_obj["tasks"] if t["id"] == "adhoc-rev")
        self.assertFalse(adhoc["is_writer"])

        # 2. Wrong agent (agent != "agy") must fail closed
        with self.assertRaises(ValidationError):
            run_agy_task(self.store, "run-fc", "dep-codex", prompt_file)

        # 3. Unmet dependency must fail closed in both run_agy_task and record_event
        with self.assertRaises(ValidationError):
            run_agy_task(self.store, "run-fc", "writer-a", prompt_file)
        with self.assertRaises(ValidationError):
            self.store.record_event("run-fc", "writer-a", "agy", "running", "Too early")

        # Mark dependency passed; now writer-a is eligible
        self.store.record_event("run-fc", "dep-codex", "codex", "passed", "Precheck passed")

        # 4. Two concurrent writer attempts must reject the second writer
        started_flag = Path(self.tmp.name) / "writer_b_started"
        release_flag = Path(self.tmp.name) / "writer_b_release"
        mock_agy = Path(self.tmp.name) / "mock_agy_slow.py"
        mock_agy.write_text(
            f"""#!/usr/bin/env python3
import json, time
from pathlib import Path
print(json.dumps({{"event": "init", "session_id": "s-slow"}}), flush=True)
Path({repr(str(started_flag))}).write_text("1", encoding="utf-8")
for _ in range(100):
    if Path({repr(str(release_flag))}).exists():
        break
    time.sleep(0.05)
print(json.dumps({{"event": "result", "result": {{"status": "success"}}}}), flush=True)
""",
            encoding="utf-8",
        )
        mock_agy.chmod(mock_agy.stat().st_mode | stat.S_IXUSR)

        old_env = os.environ.get("MOVIEPILOT_AGY")
        os.environ["MOVIEPILOT_AGY"] = str(mock_agy)
        t_result: List[Any] = []
        t_err: List[BaseException] = []

        def _run_b() -> None:
            try:
                t_result.append(run_agy_task(self.store, "run-fc", "writer-b", prompt_file))
            except BaseException as exc:  # pragma: no cover
                t_err.append(exc)

        worker = threading.Thread(target=_run_b, daemon=True)
        try:
            worker.start()
            for _ in range(100):
                if started_flag.exists():
                    break
                threading.Event().wait(0.02)
            self.assertTrue(started_flag.exists())

            with self.assertRaises(ConcurrencyError):
                run_agy_task(self.store, "run-fc", "writer-a", prompt_file)
            with self.assertRaises(ConcurrencyError):
                run_agy_task(self.store, "run-fc", "writer-b", prompt_file)

            release_flag.write_text("go", encoding="utf-8")
            worker.join(timeout=5)
            self.assertEqual(t_err, [])
            self.assertEqual(t_result[0][0], 0)
        finally:
            release_flag.write_text("go", encoding="utf-8")
            worker.join(timeout=2)
            if old_env is None:
                os.environ.pop("MOVIEPILOT_AGY", None)
            else:
                os.environ["MOVIEPILOT_AGY"] = old_env

    def test_interrupted_run_agy_terminates_child_and_clears_running_state(self) -> None:
        plan_file = Path(self.tmp.name) / "interrupt_plan.json"
        plan_file.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "writer-1",
                            "title": "Interruptible Writer",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["ios/"],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "writer-2",
                            "title": "Subsequent Writer",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["android/"],
                            "gates": [],
                            "status": "queued",
                        },
                    ]
                }
            ),
            encoding="utf-8",
        )
        self.store.init_run("Interrupt Check", plan_path=plan_file, run_id="run-int")
        prompt_file = Path(self.tmp.name) / "int_prompt.txt"
        prompt_file.write_text("Do work", encoding="utf-8")

        pid_file = Path(self.tmp.name) / "child.pid"
        mock_agy = Path(self.tmp.name) / "mock_agy_hang.py"
        mock_agy.write_text(
            f"""#!/usr/bin/env python3
import json, os, time
from pathlib import Path
Path({repr(str(pid_file))}).write_text(str(os.getpid()), encoding="utf-8")
print(json.dumps({{"event": "init", "session_id": "s-int"}}), flush=True)
time.sleep(30)
""",
            encoding="utf-8",
        )
        mock_agy.chmod(mock_agy.stat().st_mode | stat.S_IXUSR)

        orig_record = self.store.record_event
        calls = {"count": 0}

        def interrupting_record_event(*args: Any, **kwargs: Any) -> Any:
            calls["count"] += 1
            res = orig_record(*args, **kwargs)
            # Trigger KeyboardInterrupt right after the init event is processed
            if calls["count"] == 2:
                raise KeyboardInterrupt("Simulated Ctrl-C")
            return res

        old_env = os.environ.get("MOVIEPILOT_AGY")
        os.environ["MOVIEPILOT_AGY"] = str(mock_agy)
        self.store.record_event = interrupting_record_event  # type: ignore[method-assign]
        try:
            with self.assertRaises(KeyboardInterrupt):
                run_agy_task(self.store, "run-int", "writer-1", prompt_file)
        finally:
            self.store.record_event = orig_record  # type: ignore[method-assign]
            if old_env is None:
                os.environ.pop("MOVIEPILOT_AGY", None)
            else:
                os.environ["MOVIEPILOT_AGY"] = old_env

        # Child process must have been terminated/reaped
        self.assertTrue(pid_file.exists())
        child_pid = int(pid_file.read_text(encoding="utf-8").strip())
        for _ in range(40):
            try:
                os.kill(child_pid, 0)
            except OSError:
                break
            threading.Event().wait(0.05)
        with self.assertRaises(OSError):
            os.kill(child_pid, 0)

        # Writer-1 must no longer be running, and failed/interrupted event must be persisted
        run_obj = self.store.get_run("run-int")
        assert run_obj is not None
        w1 = next(t for t in run_obj["tasks"] if t["id"] == "writer-1")
        self.assertEqual(w1["status"], "failed")
        self.assertIsNotNone(w1["finished_at"])
        events = self.store.read_events("run-int")
        self.assertTrue(any(e.get("step") == "Interrupted" and e.get("status") == "failed" for e in events))

        # Single-writer lock must be clear so writer-2 can check/start
        self.store.check_can_start_writer("run-int", "writer-2")


class WorkerProfileOrchestrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.runtime_dir = Path(self.tmp.name) / ".orchestrator"
        self.store = StateStore(runtime_dir=self.runtime_dir)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    @contextmanager
    def _env_overrides(self, updates: Dict[str, str | None]) -> Any:
        keys = (
            "MOVIEPILOT_AGY",
            "MOVIEPILOT_AGY_WORKBUDDY",
            "MOVIEPILOT_AGY_GEMINI",
            "MOVIEPILOT_GEMINI_HIGH_MODEL",
            "MOVIEPILOT_GEMINI_XHIGH_MODEL",
        )
        saved = {k: os.environ.get(k) for k in set(keys) | set(updates.keys())}
        try:
            for k, v in updates.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
            yield
        finally:
            for k, orig in saved.items():
                if orig is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = orig

    def _make_mock_worker(self, name: str, capture_path: Path, init_model: str | None = None, conv_id: str = "conv-mock-1") -> Path:
        script = Path(self.tmp.name) / name
        init_payload: Dict[str, Any] = {"event": "init", "conversation_id": conv_id, "session_id": "sess-1"}
        if init_model is not None:
            init_payload["init"] = {"model": init_model}
        script.write_text(
            f"""#!/usr/bin/env python3
import json, sys
from pathlib import Path
Path({repr(str(capture_path))}).write_text(json.dumps({{"argv": sys.argv[1:]}}), encoding="utf-8")
print(json.dumps({repr(init_payload)}), flush=True)
print(json.dumps({{"event": "result", "result": {{"status": "success", "duration_seconds": 0.1}}}}), flush=True)
""",
            encoding="utf-8",
        )
        script.chmod(script.stat().st_mode | stat.S_IXUSR)
        return script

    def test_command_construction_and_env_overrides_for_all_profiles(self) -> None:
        with self._env_overrides(
            {
                "MOVIEPILOT_AGY": None,
                "MOVIEPILOT_AGY_WORKBUDDY": None,
                "MOVIEPILOT_AGY_GEMINI": None,
                "MOVIEPILOT_GEMINI_HIGH_MODEL": None,
                "MOVIEPILOT_GEMINI_XHIGH_MODEL": None,
            }
        ):
            # 1. legacy: default binary, no --model, default effort medium, opt-in allow-all-tools
            cmd_legacy = build_agy_command("Do legacy", worker_profile="legacy")
            self.assertEqual(cmd_legacy[0], DEFAULT_AGY_BIN)
            self.assertNotIn("--model", cmd_legacy)
            self.assertEqual(cmd_legacy[cmd_legacy.index("--effort") + 1], "medium")
            self.assertNotIn("--dangerously-skip-permissions", cmd_legacy)

            # 2. workbuddy_flash: ~/.local/bin/agy-ds expanded, NO --model, NO --effort by default
            cmd_wb = build_agy_command("Do wb", worker_profile="workbuddy_flash", model="should-not-pass")
            self.assertEqual(cmd_wb[0], os.path.expanduser("~/.local/bin/agy-ds"))
            self.assertNotIn("--model", cmd_wb)
            self.assertNotIn("--effort", cmd_wb)
            self.assertNotIn("--dangerously-skip-permissions", cmd_wb)
            wb_cfg = resolve_worker_profile("workbuddy_flash")
            self.assertEqual(wb_cfg["backend"], "workbuddy")
            self.assertIsNone(wb_cfg["effort"])
            self.assertIsNone(wb_cfg["cli_model"])
            self.assertEqual(wb_cfg["expected_model"], WORKBUDDY_EXPECTED_MODEL)

            # 3. gemini4_high: ~/.local/bin/agy-gemini expanded, explicit --model, default effort high
            cmd_g_high = build_agy_command("Do high", worker_profile="gemini4_high")
            self.assertEqual(cmd_g_high[0], os.path.expanduser("~/.local/bin/agy-gemini"))
            self.assertEqual(cmd_g_high[cmd_g_high.index("--model") + 1], DEFAULT_GEMINI_HIGH_MODEL)
            self.assertEqual(cmd_g_high[cmd_g_high.index("--effort") + 1], "high")
            self.assertNotIn("--dangerously-skip-permissions", cmd_g_high)

            # 4. gemini4_xhigh: ~/.local/bin/agy-gemini expanded, explicit --model, default effort xhigh
            cmd_g_xhigh = build_agy_command("Do xhigh", worker_profile="gemini4_xhigh")
            self.assertEqual(cmd_g_xhigh[0], os.path.expanduser("~/.local/bin/agy-gemini"))
            self.assertEqual(cmd_g_xhigh[cmd_g_xhigh.index("--model") + 1], DEFAULT_GEMINI_XHIGH_MODEL)
            self.assertEqual(cmd_g_xhigh[cmd_g_xhigh.index("--effort") + 1], "xhigh")
            self.assertNotIn("--dangerously-skip-permissions", cmd_g_xhigh)

        # Env overrides and explicit effort / allow-all-tools opt-in
        with self._env_overrides(
            {
                "MOVIEPILOT_AGY": "/custom/bin/agy-legacy",
                "MOVIEPILOT_AGY_WORKBUDDY": "/custom/bin/agy-ds-custom",
                "MOVIEPILOT_AGY_GEMINI": "/custom/bin/agy-gemini-custom",
                "MOVIEPILOT_GEMINI_HIGH_MODEL": "gemini-4-custom-high",
                "MOVIEPILOT_GEMINI_XHIGH_MODEL": "gemini-4-custom-xhigh",
            }
        ):
            self.assertEqual(resolve_agy_binary("legacy"), "/custom/bin/agy-legacy")
            self.assertEqual(resolve_agy_binary("workbuddy_flash"), "/custom/bin/agy-ds-custom")
            self.assertEqual(resolve_agy_binary("gemini4_high"), "/custom/bin/agy-gemini-custom")
            self.assertEqual(resolve_agy_binary("gemini4_xhigh"), "/custom/bin/agy-gemini-custom")

            cmd_wb_ovr = build_agy_command("wb", worker_profile="workbuddy_flash", effort="low")
            self.assertEqual(cmd_wb_ovr[0], "/custom/bin/agy-ds-custom")
            self.assertNotIn("--model", cmd_wb_ovr)
            self.assertEqual(cmd_wb_ovr[cmd_wb_ovr.index("--effort") + 1], "low")

            cmd_gh_ovr = build_agy_command("gh", worker_profile="gemini4_high", effort="medium", allow_all_tools=True)
            self.assertEqual(cmd_gh_ovr[0], "/custom/bin/agy-gemini-custom")
            self.assertEqual(cmd_gh_ovr[cmd_gh_ovr.index("--model") + 1], "gemini-4-custom-high")
            self.assertEqual(cmd_gh_ovr[cmd_gh_ovr.index("--effort") + 1], "medium")
            self.assertIn("--dangerously-skip-permissions", cmd_gh_ovr)

            cmd_gx_ovr = build_agy_command("gx", worker_profile="gemini4_xhigh")
            self.assertEqual(cmd_gx_ovr[0], "/custom/bin/agy-gemini-custom")
            self.assertEqual(cmd_gx_ovr[cmd_gx_ovr.index("--model") + 1], "gemini-4-custom-xhigh")
            self.assertEqual(cmd_gx_ovr[cmd_gx_ovr.index("--effort") + 1], "xhigh")

        with self.assertRaises(ValidationError):
            build_agy_command("bad", worker_profile="unknown_profile")
        with self.assertRaises(ValidationError):
            build_agy_command("bad-effort", worker_profile="workbuddy_flash", effort="invalid")
        with self.assertRaises(ValidationError):
            build_agy_command("empty-effort", worker_profile="workbuddy_flash", effort="")

    def test_plan_validation_defaults_preservation_and_rejections(self) -> None:
        # Valid plan with optional fields + secret in route_reason
        good_plan = Path(self.tmp.name) / "good_profile_plan.json"
        long_reason = "Routed due to Authorization: Bearer secret_route_tok_999 " + ("x" * 300)
        good_plan.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "t-default",
                            "title": "Legacy default task",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["ios/"],
                            "gates": [],
                            "status": "queued",
                        },
                        {
                            "id": "t-wb",
                            "title": "WorkBuddy task",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["android/"],
                            "gates": [],
                            "status": "queued",
                            "worker_profile": "workbuddy_flash",
                            "fallback_profile": "gemini4_high",
                            "risk_flags": ["multi-file", "ui-sync"],
                            "route_reason": long_reason,
                        },
                    ]
                }
            ),
            encoding="utf-8",
        )
        run_obj = self.store.init_run("Profile Plan", plan_path=good_plan, run_id="run-prof-plan")
        t_def = next(t for t in run_obj["tasks"] if t["id"] == "t-default")
        self.assertEqual(t_def["worker_profile"], "legacy")
        self.assertIsNone(t_def["fallback_profile"])
        self.assertEqual(t_def["risk_flags"], [])
        self.assertIsNone(t_def["route_reason"])
        self.assertIsNone(t_def["backend"])
        self.assertIsNone(t_def["model"])

        t_wb = next(t for t in run_obj["tasks"] if t["id"] == "t-wb")
        self.assertEqual(t_wb["worker_profile"], "workbuddy_flash")
        self.assertEqual(t_wb["fallback_profile"], "gemini4_high")
        self.assertEqual(t_wb["risk_flags"], ["multi-file", "ui-sync"])
        self.assertIsNotNone(t_wb["route_reason"])
        self.assertNotIn("secret_route_tok_999", t_wb["route_reason"])
        self.assertLessEqual(len(t_wb["route_reason"]), 240)

        # Rejection cases
        invalid_task_variants = [
            {"worker_profile": "gpt5_turbo"},
            {"worker_profile": 123},
            {"worker_profile": "gemini4_high", "fallback_profile": "unknown"},
            {"worker_profile": "gemini4_high", "fallback_profile": "gemini4_high"},
            {"fallback_profile": "legacy"},  # self-reference when worker_profile defaults to legacy
            {"risk_flags": "not-a-list"},
            {"risk_flags": [123]},
            {"risk_flags": [""]},
            {"risk_flags": ["a" * 100]},
            {"route_reason": ["not-a-string"]},
        ]
        for idx, extra in enumerate(invalid_task_variants):
            bad_plan = Path(self.tmp.name) / f"bad_plan_{idx}.json"
            task_obj = {
                "id": f"t-{idx}",
                "title": "Bad",
                "depends_on": [],
                "agent": "agy",
                "write_scope": [],
                "gates": [],
                "status": "queued",
            }
            task_obj.update(extra)
            bad_plan.write_text(json.dumps({"tasks": [task_obj]}), encoding="utf-8")
            with self.assertRaises(ValidationError, msg=f"Variant {idx} should fail: {extra}"):
                self.store.init_run("Bad Plan", plan_path=bad_plan, run_id=f"run-bad-{idx}")

    def test_cli_parse_precedence_conflict_and_cross_profile_resume_rejection(self) -> None:
        parser = cli._build_parser()
        parsed_default = parser.parse_args(
            ["run-agy", "--run-id", "r1", "--task-id", "t1", "--prompt-file", "p.txt"]
        )
        self.assertIsNone(parsed_default.worker_profile)
        self.assertIsNone(parsed_default.effort)

        parsed_explicit = parser.parse_args(
            [
                "run-agy",
                "--run-id",
                "r1",
                "--task-id",
                "t1",
                "--prompt-file",
                "p.txt",
                "--worker-profile",
                "gemini4_high",
                "--effort",
                "xhigh",
            ]
        )
        self.assertEqual(parsed_explicit.worker_profile, "gemini4_high")
        self.assertEqual(parsed_explicit.effort, "xhigh")

        # Help output documents env vars and profiles without exposing secrets
        help_top = io.StringIO()
        with redirect_stdout(help_top):
            with self.assertRaises(SystemExit):
                cli.main(["--help"])
        help_agy = io.StringIO()
        with redirect_stdout(help_agy):
            with self.assertRaises(SystemExit):
                cli.main(["run-agy", "--help"])
        for text in (help_top.getvalue(), help_agy.getvalue()):
            for expected in (
                "MOVIEPILOT_AGY",
                "MOVIEPILOT_AGY_WORKBUDDY",
                "MOVIEPILOT_AGY_GEMINI",
                "MOVIEPILOT_GEMINI_HIGH_MODEL",
                "MOVIEPILOT_GEMINI_XHIGH_MODEL",
                "workbuddy_flash",
                "gemini4_high",
                "gemini4_xhigh",
                "no effort override",
            ):
                self.assertIn(expected, text)
            self.assertNotIn("legacy/workbuddy_flash", text)

        plan_file = Path(self.tmp.name) / "dispatch_plan.json"
        plan_file.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "t-wb",
                            "title": "WorkBuddy Task",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["ios/"],
                            "gates": [],
                            "status": "queued",
                            "worker_profile": "workbuddy_flash",
                        },
                        {
                            "id": "t-gemini-hi",
                            "title": "Gemini High Task",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["android/"],
                            "gates": [],
                            "status": "queued",
                            "worker_profile": "gemini4_high",
                        },
                        {
                            "id": "t-legacy",
                            "title": "Legacy Task",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["harmony/"],
                            "gates": [],
                            "status": "queued",
                        },
                    ]
                }
            ),
            encoding="utf-8",
        )
        self.store.init_run("Dispatch Precedence", plan_path=plan_file, run_id="run-disp")
        prompt_file = Path(self.tmp.name) / "prompt.txt"
        prompt_file.write_text("Execute task", encoding="utf-8")

        # Conflict: explicit CLI profile conflicts with non-legacy task profile
        with self.assertRaises(ValidationError):
            run_agy_task(self.store, "run-disp", "t-gemini-hi", prompt_file, worker_profile="workbuddy_flash")
        with self.assertRaises(ValidationError):
            run_agy_task(self.store, "run-disp", "t-gemini-hi", prompt_file, worker_profile="legacy")

        # Cross-profile resume rejection before launch (even when stored task profile is legacy)
        with self.assertRaises(ValidationError):
            run_agy_task(
                self.store,
                "run-disp",
                "t-legacy",
                prompt_file,
                conversation_id="conv-legacy-1",
                worker_profile="gemini4_high",
            )

        # End-to-end WorkBuddy dispatch: no --model and no --effort passed by default, wb-deepseek-v4.1-flash recorded in state & events
        wb_capture = Path(self.tmp.name) / "wb_argv.json"
        wb_mock = self._make_mock_worker("mock_wb.py", wb_capture, init_model=None, conv_id="conv-wb-42")
        gh_capture = Path(self.tmp.name) / "gh_argv.json"
        gh_mock = self._make_mock_worker("mock_gh.py", gh_capture, init_model="gemini-4-hydrogen-high", conv_id="conv-gh-99")

        with self._env_overrides(
            {
                "MOVIEPILOT_AGY_WORKBUDDY": str(wb_mock),
                "MOVIEPILOT_AGY_GEMINI": str(gh_mock),
                "MOVIEPILOT_GEMINI_HIGH_MODEL": None,
            }
        ):
            healthy_wb = WorkerHealthResult(
                worker_profile="workbuddy_flash",
                ok=True,
                category="ok",
                message="WorkBuddy bridge healthy",
                status_code=200,
                model="deepseek-v4.1-flash",
                allowlist_count=1,
            )
            with mock.patch(
                "tools.orchestrator.worker_health.check_workbuddy_health",
                return_value=healthy_wb,
            ) as mock_health:
                rc_wb, run_wb = run_agy_task(self.store, "run-disp", "t-wb", prompt_file)
                self.assertEqual(rc_wb, 0)
                self.assertEqual(mock_health.call_count, 1)
                wb_argv = json.loads(wb_capture.read_text(encoding="utf-8"))["argv"]
                self.assertNotIn("--model", wb_argv)
                self.assertNotIn("--effort", wb_argv)
                self.assertNotIn("--dangerously-skip-permissions", wb_argv)

                t_wb_state = next(t for t in run_wb["tasks"] if t["id"] == "t-wb")
                self.assertEqual(t_wb_state["worker_profile"], "workbuddy_flash")
                self.assertEqual(t_wb_state["backend"], "workbuddy")
                self.assertEqual(t_wb_state["model"], WORKBUDDY_EXPECTED_MODEL)
                self.assertEqual(t_wb_state["conversation_id"], "conv-wb-42")

                # Resuming t-wb without --worker-profile uses stored workbuddy_flash; explicit --effort override still works
                rc_wb_res, _ = run_agy_task(
                    self.store,
                    "run-disp",
                    "t-wb",
                    prompt_file,
                    conversation_id="conv-wb-42",
                    effort="low",
                )
                self.assertEqual(rc_wb_res, 0)
                self.assertEqual(mock_health.call_count, 2)
                wb_res_argv = json.loads(wb_capture.read_text(encoding="utf-8"))["argv"]
                self.assertNotIn("--model", wb_res_argv)
                self.assertEqual(wb_res_argv[wb_res_argv.index("--effort") + 1], "low")

                # Invalid explicit effort override must still fail validation
                with self.assertRaises(ValidationError):
                    run_agy_task(self.store, "run-disp", "t-wb", prompt_file, effort="bogus")
                with self.assertRaises(ValidationError):
                    run_agy_task(self.store, "run-disp", "t-wb", prompt_file, effort="")

                # Resuming t-wb with mismatched profile rejects
                with self.assertRaises(ValidationError):
                    run_agy_task(
                        self.store,
                        "run-disp",
                        "t-wb",
                        prompt_file,
                        conversation_id="conv-wb-42",
                        worker_profile="gemini4_high",
                    )

                # End-to-end Gemini High dispatch: passes --model gemini-4-hydrogen-high, effort=high, never checks WorkBuddy health
                rc_gh, run_gh = run_agy_task(self.store, "run-disp", "t-gemini-hi", prompt_file)
                self.assertEqual(rc_gh, 0)
                self.assertEqual(mock_health.call_count, 2)
                gh_argv = json.loads(gh_capture.read_text(encoding="utf-8"))["argv"]
                self.assertEqual(gh_argv[gh_argv.index("--model") + 1], DEFAULT_GEMINI_HIGH_MODEL)
                self.assertEqual(gh_argv[gh_argv.index("--effort") + 1], "high")
                t_gh_state = next(t for t in run_gh["tasks"] if t["id"] == "t-gemini-hi")
                self.assertEqual(t_gh_state["backend"], "gemini")
                self.assertEqual(t_gh_state["model"], DEFAULT_GEMINI_HIGH_MODEL)

                # CLI override on legacy task promotes stored profile to gemini4_xhigh, then rejects cross-profile resume
                rc_ovr, run_ovr = run_agy_task(
                    self.store,
                    "run-disp",
                    "t-legacy",
                    prompt_file,
                    worker_profile="gemini4_xhigh",
                )
                self.assertEqual(rc_ovr, 0)
                self.assertEqual(mock_health.call_count, 2)
                t_leg_state = next(t for t in run_ovr["tasks"] if t["id"] == "t-legacy")
                self.assertEqual(t_leg_state["worker_profile"], "gemini4_xhigh")
                self.assertEqual(t_leg_state["backend"], "gemini")
                self.assertEqual(t_leg_state["model"], DEFAULT_GEMINI_XHIGH_MODEL)
                with self.assertRaises(ValidationError):
                    run_agy_task(
                        self.store,
                        "run-disp",
                        "t-legacy",
                        prompt_file,
                        conversation_id="conv-gh-99",
                        worker_profile="legacy",
                    )

        # Verify events, status text, and checkpoints expose profile/backend/model cleanly without stringifying None effort
        events = self.store.read_events("run-disp")
        wb_launches = [e for e in events if e["task_id"] == "t-wb" and e["step"] == "Launch agy"]
        self.assertEqual(len(wb_launches), 2)
        wb_launch = wb_launches[0]
        self.assertEqual(wb_launch["details"]["worker_profile"], "workbuddy_flash")
        self.assertEqual(wb_launch["details"]["backend"], "workbuddy")
        self.assertEqual(wb_launch["details"]["model"], WORKBUDDY_EXPECTED_MODEL)
        self.assertNotIn("effort", wb_launch["details"])
        self.assertNotIn("effort=", wb_launch["message"])
        self.assertNotIn("None", wb_launch["message"])

        wb_res_launch = wb_launches[1]
        self.assertEqual(wb_res_launch["details"]["effort"], "low")
        self.assertIn("effort=low", wb_res_launch["message"])

        gh_launch = next(e for e in events if e["task_id"] == "t-gemini-hi" and e["step"] == "Launch agy")
        self.assertEqual(gh_launch["details"]["effort"], "high")
        self.assertIn("effort=high", gh_launch["message"])

        status_out = io.StringIO()
        with redirect_stdout(status_out):
            rc_st = cli.main(["--runtime-dir", str(self.runtime_dir), "status", "--run-id", "run-disp"])
        self.assertEqual(rc_st, 0)
        status_txt = status_out.getvalue()
        self.assertIn("profile:workbuddy_flash", status_txt)
        self.assertIn("backend:workbuddy", status_txt)
        self.assertIn(f"model:{WORKBUDDY_EXPECTED_MODEL}", status_txt)

        # Mark t-wb running and check checkpoint JSON & Markdown include profile info safely
        self.store.record_event("run-disp", "t-wb", "agy", "running", "Re-checking", update_task_status=True)
        _, md_path, ckpt = self.store.write_checkpoint("run-disp")
        self.assertEqual(ckpt["current_tasks"][0]["worker_profile"], "workbuddy_flash")
        self.assertEqual(ckpt["current_tasks"][0]["backend"], "workbuddy")
        self.assertEqual(ckpt["current_tasks"][0]["model"], WORKBUDDY_EXPECTED_MODEL)
        self.assertEqual(ckpt["task_profiles"]["t-gemini-hi"]["model"], DEFAULT_GEMINI_HIGH_MODEL)
        md_text = md_path.read_text(encoding="utf-8")
        self.assertIn("profile=workbuddy_flash", md_text)
        self.assertIn("backend=workbuddy", md_text)
        self.assertIn(f"model={WORKBUDDY_EXPECTED_MODEL}", md_text)


def _is_sandbox_socket_error(exc: BaseException) -> bool:
    if isinstance(exc, PermissionError):
        return True
    if isinstance(exc, urllib.error.URLError) and isinstance(exc.reason, BaseException):
        return _is_sandbox_socket_error(exc.reason)
    if isinstance(exc, OSError) and exc.errno in (errno.EPERM, errno.EACCES):
        return True
    return False


class _InProcessSocket:
    """Minimal socket adapter for exercising BaseHTTPRequestHandler without TCP bind."""

    def __init__(self, request_bytes: bytes) -> None:
        self._rfile = io.BytesIO(request_bytes)
        self._wfile = io.BytesIO()

    def makefile(self, mode: str, *_args: Any, **_kwargs: Any) -> io.BytesIO:
        if "r" in mode:
            return self._rfile
        return self._wfile

    def sendall(self, data: bytes) -> None:
        self._wfile.write(data)

    def close(self) -> None:
        pass

    def response_bytes(self) -> bytes:
        return self._wfile.getvalue()


class _FakeServer:
    def __init__(self, store: StateStore, default_run_id: str) -> None:
        self.store = store
        self.default_run_id = default_run_id
        self.stop_event = threading.Event()
        self.quiet = True


class ServerAndDashboardTests(unittest.TestCase):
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

    def test_inprocess_http_routes_and_security_headers(self) -> None:
        self.store.init_run("In-Process Check", run_id="run-inproc")
        fake_srv = _FakeServer(self.store, "run-inproc")

        for path, expected_ct in (
            ("/", "text/html"),
            ("/api/health", "application/json"),
            ("/api/state", "application/json"),
        ):
            sock = _InProcessSocket(
                f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".encode("ascii")
            )
            DashboardRequestHandler(sock, ("127.0.0.1", 0), fake_srv)  # type: ignore[arg-type]
            raw_resp = sock.response_bytes().decode("utf-8", errors="replace")
            head, _, body = raw_resp.partition("\r\n\r\n")
            self.assertIn("200 OK", head)
            self.assertIn(f"Content-Type: {expected_ct}", head)
            self.assertIn("Cache-Control: no-store", head)
            self.assertIn("X-Content-Type-Options: nosniff", head)
            self.assertIn("X-Frame-Options: DENY", head)
            self.assertIn("Content-Security-Policy:", head)
            if path == "/api/health":
                self.assertTrue(json.loads(body)["ok"])
            elif path == "/api/state":
                self.assertEqual(json.loads(body)["selected_run_id"], "run-inproc")
            else:
                self.assertIn("MoviePilot Orchestrator", body)

        # Verify SSE /api/events sends Connection: close and consistent initial state event
        sse_srv = _FakeServer(self.store, "run-inproc")
        stopper = threading.Timer(0.08, sse_srv.stop_event.set)
        stopper.start()
        try:
            sse_sock = _InProcessSocket(
                b"GET /api/events?run_id=run-inproc HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            )
            DashboardRequestHandler(sse_sock, ("127.0.0.1", 0), sse_srv)  # type: ignore[arg-type]
        finally:
            stopper.cancel()
        sse_raw = sse_sock.response_bytes().decode("utf-8", errors="replace")
        sse_head, _, sse_body = sse_raw.partition("\r\n\r\n")
        self.assertIn("200 OK", sse_head)
        self.assertIn("Content-Type: text/event-stream; charset=utf-8", sse_head)
        self.assertIn("Connection: close", sse_head)
        self.assertIn("event: state\ndata: ", sse_body)
        data_line = next(ln for ln in sse_body.splitlines() if ln.startswith("data: "))
        snap_payload = json.loads(data_line[len("data: "):])
        self.assertEqual(snap_payload["selected_run_id"], "run-inproc")

    def test_dashboard_html_escapes_all_inner_html_interpolations(self) -> None:
        html = DASHBOARD_HTML_PATH.read_text(encoding="utf-8")
        # Verify esc() handles all 5 dangerous HTML characters.
        self.assertIn('.replace(/&/g, "&amp;")', html)
        self.assertIn('.replace(/</g, "&lt;")', html)
        self.assertIn('.replace(/>/g, "&gt;")', html)
        self.assertIn('.replace(/"/g, "&quot;")', html)
        self.assertIn('.replace(/\'/g, "&#39;")', html)

        # Verify no raw CDN references exist.
        self.assertNotIn("https://", html)
        self.assertNotIn("http://", html)

        # Regression check: every ${...} inside template literals assigned to .innerHTML
        # must use esc(...), statusBadgeHtml(...), Number(...), or allowlisted safe tokens.
        safe_direct_tokens = {
            "s",
            "pulse",
            "selected",
            "k",
            "pct.toFixed(2)",
            "counts[k] || 0",
            "idx + 1",
            "rowClass",
            "gates",
            "deps",
            "roleChip",
            "scopeSub",
            "stepHtml",
            "msgHtml",
            "detailsHtml",
            'id === currentTaskFilter ? " selected" : ""',
            'currentTaskFilter === "__run__" ? " selected" : ""',
            'r.run_id === state.selectedRunId ? " selected" : ""',
            'run.status === "running" ? \'<span class="pulse" aria-hidden="true"></span>\' : ""',
            'safeRunStatus === "running" ? \'<span class="pulse" aria-hidden="true"></span>\' : ""',
        }
        script_body = html.split("<script>", 1)[1].rsplit("</script>", 1)[0]
        # Extract top-level ${...} expressions with balanced braces.
        interpolations: List[str] = []
        idx = 0
        while idx < len(script_body):
            pos = script_body.find("${", idx)
            if pos == -1:
                break
            depth = 1
            cur = pos + 2
            while cur < len(script_body) and depth > 0:
                ch = script_body[cur]
                if ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                cur += 1
            interpolations.append(script_body[pos + 2 : cur - 1])
            idx = pos + 2

        for expr in interpolations:
            stripped = expr.strip()
            if (
                stripped.startswith("esc(")
                or stripped.startswith("statusBadgeHtml(")
                or stripped in safe_direct_tokens
                or re.match(r"^[a-zA-Z0-9_.()]+\.map\(", stripped)
                or stripped.startswith("`")
                or "safeStatusClass" in stripped
            ):
                continue
            # Also allow harmless non-HTML URL/text/duration templates (fetch/EventSource/hay/formatDuration)
            if any(
                allowed in stripped
                for allowed in (
                    "encodeURIComponent(",
                    "params.toString()",
                    "qs",
                    "resp.status",
                    "fallbackSeconds.toFixed",
                    "sec",
                    "min",
                    "rem",
                    "hr",
                    "doneCount",
                    "total",
                    "tasks.length",
                    "filtered.length",
                    "state.events",
                    "ev.task_id",
                    "ev.step",
                    "ev.message",
                    "text_buffer_step",
                    "safeRunStatus",
                    "gatesChips",
                )
            ):
                continue
            self.fail(f"Unexpected unescaped template interpolation in dashboard.html: ${{{stripped}}}")

    def test_dashboard_html_localized_to_simplified_chinese_and_preserves_internal_values(self) -> None:
        html = DASHBOARD_HTML_PATH.read_text(encoding="utf-8")

        self.assertIn('<html lang="zh-CN">', html)
        self.assertIn("<title>MoviePilot Orchestrator 控制台</title>", html)

        # Key Simplified Chinese dashboard chrome strings
        for zh_text in (
            "Codex 主控 · agy 实时流控制台",
            "运行：",
            "连接中…",
            "SSE 已连接",
            "重新连接中…",
            "尚无编排运行记录",
            "任务与依赖顺序",
            "已启用单写锁 · 只读审查任务可并行执行",
            "前置依赖",
            "代理与写入范围",
            "当前步骤与最新进展",
            "实时事件时间线",
            "筛选事件消息…",
            "自动滚动",
            "暂无匹配的事件记录。",
            "<summary>详情</summary>",
            "无依赖",
            "门禁：",
            "写入者",
            "只读",
        ):
            self.assertIn(zh_text, html)

        # statusLabel & sourceLabel helpers and mappings
        self.assertIn("function statusLabel(status)", html)
        for key, label in (
            ("queued", "排队中"),
            ("running", "运行中"),
            ("passed", "已通过"),
            ("failed", "失败"),
            ("blocked", "已阻止"),
            ("skipped", "已跳过"),
        ):
            self.assertRegex(html, rf'{key}\s*:\s*"{label}"')

        self.assertIn("function sourceLabel(source)", html)
        for key_pattern, label in (
            (r"codex", "Codex"),
            (r'"codex-subagent"', "Codex 子任务"),
            (r"agy", "agy 执行"),
            (r"reviewer", "审查器"),
            (r"system", "系统"),
        ):
            self.assertRegex(html, rf'{key_pattern}\s*:\s*"{label}"')

        # Helpers are wired into visible badges, counts, run selector, and timeline source tags
        self.assertIn("statusLabel(status ||", html)
        self.assertIn("statusLabel(run.status ||", html)
        self.assertIn("statusLabel(r.status)", html)
        self.assertIn("statusLabel(k)", html)
        self.assertIn("sourceLabel(ev.source)", html)

        # Technical identifiers & API routes remain unchanged
        self.assertIn("/api/state", html)
        self.assertIn("/api/events", html)
        self.assertIn('value="__run__"', html)

        # Internal filter option values remain English while visible labels are Chinese
        class _SelectOptionParser(HTMLParser):
            def __init__(self) -> None:
                super().__init__()
                self.selects: Dict[str, List[tuple[str, str]]] = {}
                self._current_select: str | None = None
                self._current_value: str | None = None
                self._buf: List[str] = []

            def handle_starttag(self, tag: str, attrs: List[tuple[str, str | None]]) -> None:
                attr_map = dict(attrs)
                if tag == "select":
                    sid = attr_map.get("id")
                    if sid:
                        self._current_select = sid
                        self.selects[sid] = []
                elif tag == "option" and self._current_select is not None:
                    self._current_value = attr_map.get("value") or ""
                    self._buf = []

            def handle_data(self, data: str) -> None:
                if self._current_select is not None and self._current_value is not None:
                    self._buf.append(data)

            def handle_endtag(self, tag: str) -> None:
                if tag == "option" and self._current_select is not None and self._current_value is not None:
                    self.selects[self._current_select].append((self._current_value, "".join(self._buf).strip()))
                    self._current_value = None
                    self._buf = []
                elif tag == "select":
                    self._current_select = None

        parser = _SelectOptionParser()
        parser.feed(html)

        self.assertEqual(
            parser.selects.get("filterSource"),
            [
                ("", "全部来源"),
                ("codex", "Codex"),
                ("codex-subagent", "Codex 子任务"),
                ("agy", "agy 执行"),
                ("reviewer", "审查器"),
                ("system", "系统"),
            ],
        )
        self.assertEqual(
            parser.selects.get("filterStatus"),
            [
                ("", "全部状态"),
                ("queued", "排队中"),
                ("running", "运行中"),
                ("passed", "已通过"),
                ("failed", "失败"),
                ("blocked", "已阻止"),
                ("skipped", "已跳过"),
            ],
        )
        self.assertEqual(parser.selects.get("filterTask"), [("", "全部任务")])
        self.assertIn("taskProfileBadges", html)
        self.assertIn("esc(tag)", html)

    def test_http_endpoints_and_sse_smoke(self) -> None:
        self.store.init_run("Dashboard Smoke", run_id="run-srv")
        try:
            server, stop_event = create_server(
                self.store, host="127.0.0.1", port=0, default_run_id="run-srv", quiet=True
            )
        except OSError as exc:
            if _is_sandbox_socket_error(exc):
                self.skipTest(f"Loopback socket bind restricted by sandbox: {exc}")
            raise

        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
        thread.start()
        port = server.server_address[1]
        base_url = f"http://127.0.0.1:{port}"

        try:
            with urllib.request.urlopen(f"{base_url}/api/health", timeout=3) as resp:
                self.assertEqual(resp.status, 200)
                self.assertEqual(resp.headers.get("Cache-Control"), "no-store")
                self.assertEqual(resp.headers.get("X-Content-Type-Options"), "nosniff")
                self.assertIn("default-src 'none'", resp.headers.get("Content-Security-Policy", ""))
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
        except Exception as exc:
            if _is_sandbox_socket_error(exc):
                self.skipTest(f"Loopback socket connect restricted by sandbox: {exc}")
            raise
        finally:
            stop_event.set()
            server.shutdown()
            server.server_close()
            thread.join(timeout=3)


class RoutingPolicyAndAutoRouteTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.runtime_dir = Path(self.tmp.name) / ".orchestrator"
        self.store = StateStore(runtime_dir=self.runtime_dir)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_workbuddy_eligible_low_risk_examples(self) -> None:
        for change_kind in ("docs", "ui", "test", "refactor", "UI"):
            decision = route_worker(
                {
                    "expected_files": 2,
                    "expected_net_lines": 150,
                    "deterministic_gate": True,
                    "change_kind": change_kind,
                    "risk_flags": ["ui-sync"],
                    "cross_module": False,
                    "write_scope_count": 2,
                }
            )
            self.assertEqual(decision.worker_profile, WORKBUDDY_PROFILE)
            self.assertEqual(decision.fallback_profile, GEMINI_HIGH_PROFILE)
            self.assertTrue(decision.route_reason)
            self.assertLessEqual(len(decision.route_reason), 240)
            self.assertNotEqual(decision.worker_profile, GEMINI_XHIGH_PROFILE)

        sig_obj = RoutingSignals(
            expected_files=1,
            expected_net_lines=0,
            deterministic_gate=True,
            change_kind="docs",
            risk_flags=(),
            cross_module=False,
            write_scope_count=1,
        )
        obj_decision = route_worker(sig_obj)
        self.assertEqual(obj_decision.worker_profile, WORKBUDDY_PROFILE)
        self.assertEqual(obj_decision.fallback_profile, GEMINI_HIGH_PROFILE)

    def test_workbuddy_rejected_and_gemini4_high_forced_cases(self) -> None:
        base_ok: Dict[str, Any] = {
            "expected_files": 1,
            "expected_net_lines": 40,
            "deterministic_gate": True,
            "change_kind": "test",
            "risk_flags": [],
            "cross_module": False,
            "write_scope_count": 1,
        }

        sensitive_flags = (
            "security",
            "credentials",
            "auth",
            "authorization",
            "keychain",
            "cookie",
            "token",
            "concurrency",
            "state_machine",
            "migration",
            "protocol",
            "shared_contract",
            "cross_module",
            "multi_module",
            "persistence",
            "database",
            "network_boundary",
            "critical",
            "state-machine",
            "auth_token",
            "cross_platform",
            "cross-platform",
            "platform_parity",
            "platform-parity",
            "network",
            "networking",
            "api",
            "api_client",
            "api-client",
            "http",
            "sse",
            "external_skill",
            "external-skill",
            "instruction_change",
            "instruction-change",
            "command_construction",
            "command-construction",
            "cli_contract",
            "cli-contract",
            "policy",
            "fallback",
            "retry",
        )
        for flag in sensitive_flags:
            payload = dict(base_ok, risk_flags=[flag])
            dec = route_worker(payload)
            self.assertEqual(dec.worker_profile, GEMINI_HIGH_PROFILE, msg=f"Flag {flag} should force gemini4_high")
            self.assertIsNone(dec.fallback_profile)

        rejection_variants: List[Dict[str, Any]] = [
            {"cross_module": True},
            {"cross_module": "false"},
            {"cross_module": None},
            {"expected_files": 0},
            {"expected_files": 3},
            {"expected_files": -1},
            {"expected_files": True},
            {"expected_files": "1"},
            {"expected_files": None},
            {"expected_net_lines": -1},
            {"expected_net_lines": 151},
            {"expected_net_lines": True},
            {"expected_net_lines": "40"},
            {"expected_net_lines": None},
            {"write_scope_count": 3},
            {"write_scope_count": -1},
            {"write_scope_count": True},
            {"write_scope_count": None},
            {"deterministic_gate": False},
            {"deterministic_gate": None},
            {"deterministic_gate": "true"},
            {"change_kind": "unknown"},
            {"change_kind": "feature"},
            {"change_kind": "migration"},
            {"change_kind": "security"},
            {"change_kind": "protocol"},
            {"change_kind": ""},
            {"change_kind": None},
            {"change_kind": 123},
            {"risk_flags": "security"},
            {"risk_flags": [123]},
            {"risk_flags": [""]},
        ]
        for override in rejection_variants:
            payload = dict(base_ok, **override)
            dec = route_worker(payload)
            self.assertEqual(dec.worker_profile, GEMINI_HIGH_PROFILE, msg=f"Override {override} should force gemini4_high")
            self.assertIsNone(dec.fallback_profile)
            self.assertNotEqual(dec.worker_profile, GEMINI_XHIGH_PROFILE)

        # Missing required fields also default to gemini4_high
        for missing_key in ("expected_files", "expected_net_lines", "deterministic_gate", "change_kind"):
            partial = dict(base_ok)
            partial.pop(missing_key)
            dec = route_worker(partial)
            self.assertEqual(dec.worker_profile, GEMINI_HIGH_PROFILE)
            self.assertIsNone(dec.fallback_profile)

    def test_missing_or_invalid_signals_and_never_xhigh_and_no_secret_leak(self) -> None:
        for bad_signals in (None, {}, [], "bad", 42, RoutingSignals()):
            dec = route_worker(bad_signals)  # type: ignore[arg-type]
            self.assertEqual(dec.worker_profile, GEMINI_HIGH_PROFILE)
            self.assertIsNone(dec.fallback_profile)
            self.assertNotEqual(dec.worker_profile, GEMINI_XHIGH_PROFILE)
            self.assertTrue(dec.route_reason)

        # Never auto-selects gemini4_xhigh even with extreme inputs
        extreme = route_worker(
            {
                "expected_files": 50,
                "expected_net_lines": 5000,
                "deterministic_gate": False,
                "change_kind": "security",
                "risk_flags": ["critical", "security", "auth"],
                "cross_module": True,
                "write_scope_count": 10,
                "escalation_hint": "gemini4_xhigh",
            }
        )
        self.assertEqual(extreme.worker_profile, GEMINI_HIGH_PROFILE)
        self.assertNotEqual(extreme.worker_profile, GEMINI_XHIGH_PROFILE)

        # Secrets in risk_flags or change_kind must be redacted from decision output
        leaky = route_worker(
            {
                "expected_files": 1,
                "expected_net_lines": 20,
                "deterministic_gate": True,
                "change_kind": "Bearer super_secret_kind_999",
                "risk_flags": ["token=TOP_SECRET_VALUE_123"],
                "cross_module": False,
                "write_scope_count": 1,
            }
        )
        self.assertEqual(leaky.worker_profile, GEMINI_HIGH_PROFILE)
        serialized = json.dumps(leaky.to_dict())
        self.assertNotIn("TOP_SECRET_VALUE_123", serialized)
        self.assertNotIn("super_secret_kind_999", serialized)

    def test_route_cli_json_file_and_invalid_inputs(self) -> None:
        wb_signals = {
            "expected_files": 1,
            "expected_net_lines": 35,
            "deterministic_gate": True,
            "change_kind": "ui",
            "risk_flags": [],
            "cross_module": False,
            "write_scope_count": 1,
        }
        out_json = io.StringIO()
        with redirect_stdout(out_json):
            rc = cli.main(["route", "--signals-json", json.dumps(wb_signals)])
        self.assertEqual(rc, 0)
        parsed_json = json.loads(out_json.getvalue())
        self.assertEqual(parsed_json["worker_profile"], WORKBUDDY_PROFILE)
        self.assertEqual(parsed_json["fallback_profile"], GEMINI_HIGH_PROFILE)
        self.assertIn("workbuddy_flash", parsed_json["route_reason"])

        signals_file = Path(self.tmp.name) / "signals.json"
        signals_file.write_text(
            json.dumps(
                {
                    "expected_files": 2,
                    "expected_net_lines": 80,
                    "deterministic_gate": True,
                    "change_kind": "feature",
                    "cross_module": False,
                    "write_scope_count": 1,
                }
            ),
            encoding="utf-8",
        )
        out_file = io.StringIO()
        with redirect_stdout(out_file):
            rc_file = cli.main(["route", "--signals-file", str(signals_file)])
        self.assertEqual(rc_file, 0)
        parsed_file = json.loads(out_file.getvalue())
        self.assertEqual(parsed_file["worker_profile"], GEMINI_HIGH_PROFILE)
        self.assertIsNone(parsed_file["fallback_profile"])

        # Mutually exclusive flags & missing flags fail in argparse (SystemExit code 2)
        with io.StringIO() as err_buf:
            orig_stderr = sys.stderr
            sys.stderr = err_buf
            try:
                with self.assertRaises(SystemExit) as cm_both:
                    cli.main(
                        [
                            "route",
                            "--signals-json",
                            "{}",
                            "--signals-file",
                            str(signals_file),
                        ]
                    )
                self.assertEqual(cm_both.exception.code, 2)

                with self.assertRaises(SystemExit) as cm_none:
                    cli.main(["route"])
                self.assertEqual(cm_none.exception.code, 2)
            finally:
                sys.stderr = orig_stderr

        # Invalid JSON, non-object JSON, and missing file return exit code 2
        bad_file = Path(self.tmp.name) / "bad_signals.json"
        bad_file.write_text("[1, 2, 3]", encoding="utf-8")
        for argv in (
            ["route", "--signals-json", "{invalid"],
            ["route", "--signals-json", '["not-an-object"]'],
            ["route", "--signals-file", str(bad_file)],
            ["route", "--signals-file", str(Path(self.tmp.name) / "missing.json")],
        ):
            with io.StringIO() as err_buf:
                orig_stderr = sys.stderr
                sys.stderr = err_buf
                try:
                    rc_bad = cli.main(argv)
                finally:
                    sys.stderr = orig_stderr
                self.assertEqual(rc_bad, 2, msg=f"Expected exit code 2 for {argv}")

    def test_init_auto_route_vs_legacy_and_routing_signals_redaction(self) -> None:
        plan_file = Path(self.tmp.name) / "auto_route_plan.json"
        plan_file.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "t-wb-auto",
                            "title": "Low-risk UI polish",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["ios/View.swift"],
                            "gates": ["xcodebuild"],
                            "status": "queued",
                            "routing_signals": {
                                "expected_files": 1,
                                "expected_net_lines": 45,
                                "deterministic_gate": True,
                                "change_kind": "ui",
                                "cross_module": False,
                                "api_key": "sk-secret-key-1234567890abcdef",
                                "notes": "Authorization: Bearer secret_note_token",
                            },
                        },
                        {
                            "id": "t-wb-keep-existing-meta",
                            "title": "Low-risk docs with prefilled fallback & reason",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["docs/guide.md"],
                            "gates": ["markdownlint"],
                            "status": "queued",
                            "fallback_profile": "gemini4_xhigh",
                            "route_reason": "Pinned reason from planner",
                            "routing_signals": {
                                "expected_files": 1,
                                "expected_net_lines": 20,
                                "deterministic_gate": True,
                                "change_kind": "docs",
                                "cross_module": False,
                            },
                        },
                        {
                            "id": "t-missing-signals",
                            "title": "Task without routing_signals",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["shared/core-rust/src/lib.rs"],
                            "gates": ["cargo test"],
                            "status": "queued",
                        },
                        {
                            "id": "t-invalid-inner-signals",
                            "title": "Task with invalid inner signal field",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["android/Main.kt"],
                            "gates": [],
                            "status": "queued",
                            "routing_signals": {
                                "expected_files": "not-an-int",
                                "expected_net_lines": 10,
                                "deterministic_gate": True,
                                "change_kind": "ui",
                            },
                        },
                        {
                            "id": "t-task-flag-forces-high",
                            "title": "Task with task-level sensitive risk_flag",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["ios/Auth.swift"],
                            "gates": ["swift test"],
                            "status": "queued",
                            "risk_flags": ["keychain"],
                            "routing_signals": {
                                "expected_files": 1,
                                "expected_net_lines": 20,
                                "deterministic_gate": True,
                                "change_kind": "refactor",
                                "cross_module": False,
                            },
                        },
                        {
                            "id": "t-explicit-legacy",
                            "title": "Explicit legacy profile preserved",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["harmony/Index.ets"],
                            "gates": [],
                            "status": "queued",
                            "worker_profile": "legacy",
                            "routing_signals": {
                                "expected_files": 1,
                                "expected_net_lines": 10,
                                "deterministic_gate": True,
                                "change_kind": "ui",
                                "cross_module": False,
                            },
                        },
                        {
                            "id": "t-explicit-xhigh",
                            "title": "Explicit xhigh profile preserved",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["shared/core-rust/src/crypto.rs"],
                            "gates": [],
                            "status": "queued",
                            "worker_profile": "gemini4_xhigh",
                        },
                    ]
                }
            ),
            encoding="utf-8",
        )

        # 1. Without --auto-route: legacy defaults remain completely unchanged, routing_signals preserved & redacted
        with redirect_stdout(io.StringIO()):
            rc_leg = cli.main(
                [
                    "--runtime-dir",
                    str(self.runtime_dir),
                    "init",
                    "--title",
                    "Legacy Default Run",
                    "--plan",
                    str(plan_file),
                    "--run-id",
                    "run-no-auto",
                ]
            )
        self.assertEqual(rc_leg, 0)
        run_leg = self.store.get_run("run-no-auto")
        assert run_leg is not None
        by_id_leg = {t["id"]: t for t in run_leg["tasks"]}
        self.assertEqual(by_id_leg["t-wb-auto"]["worker_profile"], "legacy")
        self.assertIsNone(by_id_leg["t-wb-auto"]["fallback_profile"])
        self.assertIsNone(by_id_leg["t-wb-auto"]["route_reason"])
        self.assertEqual(by_id_leg["t-wb-auto"]["routing_signals"]["api_key"], REDACTED)
        self.assertNotIn("secret_note_token", json.dumps(by_id_leg["t-wb-auto"]["routing_signals"]))
        self.assertEqual(by_id_leg["t-missing-signals"]["worker_profile"], "legacy")
        self.assertIsNone(by_id_leg["t-missing-signals"]["routing_signals"])
        self.assertEqual(by_id_leg["t-explicit-xhigh"]["worker_profile"], "gemini4_xhigh")

        # 2. With --auto-route: missing profiles routed, explicit profiles untouched
        with redirect_stdout(io.StringIO()):
            rc_auto = cli.main(
                [
                    "--runtime-dir",
                    str(self.runtime_dir),
                    "init",
                    "--title",
                    "Auto Routed Run",
                    "--plan",
                    str(plan_file),
                    "--run-id",
                    "run-auto",
                    "--auto-route",
                ]
            )
        self.assertEqual(rc_auto, 0)
        run_auto = self.store.get_run("run-auto")
        assert run_auto is not None
        by_id_auto = {t["id"]: t for t in run_auto["tasks"]}

        # Eligible WorkBuddy task gets workbuddy_flash + fallback gemini4_high + reason
        wb_task = by_id_auto["t-wb-auto"]
        self.assertEqual(wb_task["worker_profile"], WORKBUDDY_PROFILE)
        self.assertEqual(wb_task["fallback_profile"], GEMINI_HIGH_PROFILE)
        self.assertTrue(wb_task["route_reason"])
        self.assertEqual(wb_task["routing_signals"]["api_key"], REDACTED)

        # Existing fallback_profile & route_reason are preserved when already present
        prefilled = by_id_auto["t-wb-keep-existing-meta"]
        self.assertEqual(prefilled["worker_profile"], WORKBUDDY_PROFILE)
        self.assertEqual(prefilled["fallback_profile"], "gemini4_xhigh")
        self.assertEqual(prefilled["route_reason"], "Pinned reason from planner")

        # Missing/invalid signals default to gemini4_high (not legacy), with fallback_profile=None
        missing_sig = by_id_auto["t-missing-signals"]
        self.assertEqual(missing_sig["worker_profile"], GEMINI_HIGH_PROFILE)
        self.assertIsNone(missing_sig["fallback_profile"])
        self.assertTrue(missing_sig["route_reason"])

        invalid_inner = by_id_auto["t-invalid-inner-signals"]
        self.assertEqual(invalid_inner["worker_profile"], GEMINI_HIGH_PROFILE)
        self.assertIsNone(invalid_inner["fallback_profile"])

        # Task-level sensitive risk_flags also force gemini4_high
        task_flag = by_id_auto["t-task-flag-forces-high"]
        self.assertEqual(task_flag["worker_profile"], GEMINI_HIGH_PROFILE)
        self.assertIsNone(task_flag["fallback_profile"])

        # Explicit profiles (including explicit "legacy" and "gemini4_xhigh") are never overridden
        exp_leg = by_id_auto["t-explicit-legacy"]
        self.assertEqual(exp_leg["worker_profile"], "legacy")
        self.assertIsNone(exp_leg["fallback_profile"])
        self.assertIsNone(exp_leg["route_reason"])
        exp_xhigh = by_id_auto["t-explicit-xhigh"]
        self.assertEqual(exp_xhigh["worker_profile"], "gemini4_xhigh")

    def test_routing_signals_validation_and_size_bounding(self) -> None:
        # Non-object routing_signals must be rejected
        for bad_val in ("invalid", [1, 2], 42, True):
            bad_plan = Path(self.tmp.name) / "bad_sig_type.json"
            bad_plan.write_text(
                json.dumps(
                    {
                        "tasks": [
                            {
                                "id": "t1",
                                "title": "Bad signals type",
                                "depends_on": [],
                                "agent": "agy",
                                "write_scope": [],
                                "gates": [],
                                "status": "queued",
                                "routing_signals": bad_val,
                            }
                        ]
                    }
                ),
                encoding="utf-8",
            )
            with self.assertRaises(ValidationError):
                self.store.init_run("Bad Signals Type", plan_path=bad_plan, run_id=f"run-bad-{type(bad_val).__name__}")

        # Oversized routing_signals is bounded cleanly and secrets redacted
        huge_plan = Path(self.tmp.name) / "huge_sig_plan.json"
        huge_signals: Dict[str, Any] = {
            "expected_files": 1,
            "expected_net_lines": 10,
            "deterministic_gate": True,
            "change_kind": "docs",
            "password": "SUPER_SECRET_SIG_PASSWORD",
            "extra": {f"k{i}": "v" * 200 for i in range(40)},
        }
        huge_plan.write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "id": "t-huge",
                            "title": "Huge signals",
                            "depends_on": [],
                            "agent": "agy",
                            "write_scope": ["docs/a.md"],
                            "gates": [],
                            "status": "queued",
                            "routing_signals": huge_signals,
                        }
                    ]
                }
            ),
            encoding="utf-8",
        )
        run_obj = self.store.init_run("Huge Signals", plan_path=huge_plan, run_id="run-huge-sig", auto_route=True)
        task = run_obj["tasks"][0]
        self.assertEqual(task["worker_profile"], WORKBUDDY_PROFILE)
        self.assertTrue(task["routing_signals"]["truncated"])
        self.assertLessEqual(
            len(json.dumps(task["routing_signals"], ensure_ascii=False).encode("utf-8")),
            4096,
        )
        self.assertNotIn("SUPER_SECRET_SIG_PASSWORD", json.dumps(task["routing_signals"]))


class _FakeHttpResponse:
    """In-memory mock HTTP response for urllib.request.urlopen tests."""

    def __init__(self, status: int, body: bytes) -> None:
        self.status = status
        self._body = body

    def getcode(self) -> int:
        return self.status

    def read(self, limit: int = -1) -> bytes:
        if limit is not None and limit >= 0:
            return self._body[:limit]
        return self._body

    def __enter__(self) -> "_FakeHttpResponse":
        return self

    def __exit__(self, *_args: Any) -> bool:
        return False


class WorkerHealthAndFallbackTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.runtime_dir = Path(self.tmp.name) / ".orchestrator"
        self.store = StateStore(runtime_dir=self.runtime_dir)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    @contextmanager
    def _env_overrides(self, updates: Dict[str, str | None]) -> Any:
        keys = (
            "MOVIEPILOT_AGY",
            "MOVIEPILOT_AGY_WORKBUDDY",
            "MOVIEPILOT_AGY_GEMINI",
            "MOVIEPILOT_GEMINI_HIGH_MODEL",
            "MOVIEPILOT_GEMINI_XHIGH_MODEL",
            "MOVIEPILOT_WORKBUDDY_HEALTH_URL",
            "MOVIEPILOT_WORKBUDDY_HEALTH_TIMEOUT",
        )
        saved = {k: os.environ.get(k) for k in set(keys) | set(updates.keys())}
        try:
            for k, v in updates.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
            yield
        finally:
            for k, orig in saved.items():
                if orig is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = orig

    def _make_mock_worker(
        self,
        name: str,
        capture_path: Path,
        init_model: str | None = None,
        conv_id: str = "conv-mock-1",
    ) -> Path:
        script = Path(self.tmp.name) / name
        init_payload: Dict[str, Any] = {
            "event": "init",
            "conversation_id": conv_id,
            "session_id": "sess-1",
        }
        if init_model is not None:
            init_payload["init"] = {"model": init_model}
        script.write_text(
            f"""#!/usr/bin/env python3
import json, sys
from pathlib import Path
Path({repr(str(capture_path))}).write_text(json.dumps({{"argv": sys.argv[1:]}}), encoding="utf-8")
print(json.dumps({repr(init_payload)}), flush=True)
print(json.dumps({{"event": "result", "result": {{"status": "success", "duration_seconds": 0.1}}}}), flush=True)
""",
            encoding="utf-8",
        )
        script.chmod(script.stat().st_mode | stat.S_IXUSR)
        return script

    def _init_health_plan(self, tasks: List[Dict[str, Any]], run_id: str) -> Path:
        plan_file = Path(self.tmp.name) / f"{run_id}_plan.json"
        plan_file.write_text(json.dumps({"tasks": tasks}), encoding="utf-8")
        self.store.init_run("Health Preflight Test", plan_path=plan_file, run_id=run_id)
        prompt_file = Path(self.tmp.name) / f"{run_id}_prompt.txt"
        prompt_file.write_text("Perform bounded task", encoding="utf-8")
        return prompt_file

    def test_url_validation_and_timeout_validation(self) -> None:
        with self._env_overrides(
            {
                "MOVIEPILOT_WORKBUDDY_HEALTH_URL": None,
                "MOVIEPILOT_WORKBUDDY_HEALTH_TIMEOUT": None,
            }
        ):
            self.assertEqual(resolve_health_url(), DEFAULT_WORKBUDDY_HEALTH_URL)
            self.assertEqual(resolve_health_timeout(), DEFAULT_WORKBUDDY_HEALTH_TIMEOUT)

        self.assertEqual(
            validate_health_url("https://bridge.internal:8443/health?view=compact"),
            "https://bridge.internal:8443/health?view=compact",
        )
        for bad_url in (
            "",
            "   ",
            "ftp://192.168.50.81:8799/health",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "http://user:pass@192.168.50.81:8799/health",
            "http://bridge-key@192.168.50.81:8799/health",
            "http://192.168.50.81:8799/health#frag",
            "http:///health",
            "/health",
            "http://192.168.50.81:8799/health\nX-Injected: 1",
        ):
            with self.assertRaises(ValidationError, msg=f"URL should be rejected: {bad_url!r}"):
                validate_health_url(bad_url)

        # Clamping within 0.5..30 and rejecting invalid values
        self.assertEqual(resolve_health_timeout(0.1), MIN_HEALTH_TIMEOUT_SECONDS)
        self.assertEqual(resolve_health_timeout("0.25"), MIN_HEALTH_TIMEOUT_SECONDS)
        self.assertEqual(resolve_health_timeout(5), 5.0)
        self.assertEqual(resolve_health_timeout("12.5"), 12.5)
        self.assertEqual(resolve_health_timeout(99), MAX_HEALTH_TIMEOUT_SECONDS)
        self.assertEqual(resolve_health_timeout("120"), MAX_HEALTH_TIMEOUT_SECONDS)

        with self._env_overrides({"MOVIEPILOT_WORKBUDDY_HEALTH_TIMEOUT": "0.1"}):
            self.assertEqual(resolve_health_timeout(), 0.5)
        with self._env_overrides({"MOVIEPILOT_WORKBUDDY_HEALTH_TIMEOUT": "45"}):
            self.assertEqual(resolve_health_timeout(), 30.0)

        for bad_timeout in ("abc", "", "nan", "inf", "-inf", 0, -2, True):
            with self.assertRaises(
                ValidationError, msg=f"Timeout should be rejected: {bad_timeout!r}"
            ):
                resolve_health_timeout(bad_timeout)  # type: ignore[arg-type]

    def test_healthy_json_and_request_headers_safety(self) -> None:
        captured: Dict[str, Any] = {}

        def fake_urlopen(req: urllib.request.Request, timeout: float = 0) -> _FakeHttpResponse:
            captured["method"] = req.get_method()
            captured["url"] = req.full_url
            captured["headers"] = {k.lower(): v for k, v in req.header_items()}
            captured["timeout"] = timeout
            return _FakeHttpResponse(
                200,
                json.dumps(
                    {
                        "ok": True,
                        "model": "deepseek-v4.1-flash",
                        "allowlist": ["deepseek-v4.1-flash"],
                        "secret_body_field": "SHOULD_NOT_APPEAR_IN_RESULT",
                    }
                ).encode("utf-8"),
            )

        with self._env_overrides(
            {
                "MOVIEPILOT_WORKBUDDY_HEALTH_URL": "http://127.0.0.1:8799/health",
                "MOVIEPILOT_WORKBUDDY_HEALTH_TIMEOUT": "2.5",
            }
        ):
            with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
                res = check_workbuddy_health()

        self.assertTrue(res.ok)
        self.assertEqual(res.status_code, 200)
        self.assertEqual(res.category, "ok")
        self.assertEqual(res.model, "deepseek-v4.1-flash")
        self.assertEqual(res.allowlist_count, 1)
        self.assertEqual(captured["method"], "GET")
        self.assertEqual(captured["url"], "http://127.0.0.1:8799/health")
        self.assertEqual(captured["headers"], {"accept": "application/json"})
        self.assertEqual(captured["timeout"], 2.5)
        self.assertNotIn("authorization", captured["headers"])
        self.assertNotIn("cookie", captured["headers"])
        self.assertNotIn("SHOULD_NOT_APPEAR_IN_RESULT", res.to_json())

    def test_unhealthy_http_malformed_ok_false_and_timeout_network_errors(self) -> None:
        secret_body = "RAW_RESPONSE_BODY_SECRET_TOKEN_XYZ"

        # 1. HTTP error
        http_err = urllib.error.HTTPError(
            url="http://127.0.0.1:8799/health",
            code=503,
            msg="Service Unavailable",
            hdrs=None,  # type: ignore[arg-type]
            fp=io.BytesIO(secret_body.encode("utf-8")),
        )
        with mock.patch("urllib.request.urlopen", side_effect=http_err):
            res_http = check_workbuddy_health()
        self.assertFalse(res_http.ok)
        self.assertEqual(res_http.category, "http_error")
        self.assertEqual(res_http.status_code, 503)
        self.assertNotIn(secret_body, res_http.to_json())

        # 2. Malformed JSON (invalid syntax & non-object)
        for bad_bytes in (
            f"{{not-json {secret_body}".encode("utf-8"),
            b'["not", "an", "object"]',
        ):
            with mock.patch(
                "urllib.request.urlopen",
                return_value=_FakeHttpResponse(200, bad_bytes),
            ):
                res_bad = check_workbuddy_health()
            self.assertFalse(res_bad.ok)
            self.assertEqual(res_bad.category, "malformed_json")
            self.assertEqual(res_bad.status_code, 200)
            self.assertNotIn(secret_body, res_bad.to_json())

        # 3. ok=false
        with mock.patch(
            "urllib.request.urlopen",
            return_value=_FakeHttpResponse(
                200,
                json.dumps(
                    {
                        "ok": False,
                        "model": "deepseek-v4.1-flash",
                        "allowlist_count": 0,
                        "error_detail": secret_body,
                    }
                ).encode("utf-8"),
            ),
        ):
            res_false = check_workbuddy_health()
        self.assertFalse(res_false.ok)
        self.assertEqual(res_false.category, "unhealthy_status")
        self.assertEqual(res_false.status_code, 200)
        self.assertEqual(res_false.model, "deepseek-v4.1-flash")
        self.assertEqual(res_false.allowlist_count, 0)
        self.assertNotIn(secret_body, res_false.to_json())

        # 4. Timeout error (direct TimeoutError & URLError wrapping TimeoutError)
        with mock.patch("urllib.request.urlopen", side_effect=TimeoutError("timed out")):
            res_to = check_workbuddy_health()
        self.assertFalse(res_to.ok)
        self.assertEqual(res_to.category, "timeout")

        with mock.patch(
            "urllib.request.urlopen",
            side_effect=urllib.error.URLError(TimeoutError("timed out")),
        ):
            res_url_to = check_workbuddy_health()
        self.assertFalse(res_url_to.ok)
        self.assertEqual(res_url_to.category, "timeout")

        # 5. Network error
        with mock.patch(
            "urllib.request.urlopen",
            side_effect=urllib.error.URLError(ConnectionRefusedError(61, "Connection refused")),
        ):
            res_net = check_workbuddy_health()
        self.assertFalse(res_net.ok)
        self.assertEqual(res_net.category, "network_error")

        # Non-workbuddy profile rejected on check_worker_health
        with self.assertRaises(ValidationError):
            check_worker_health("gemini4_high")

    def test_health_cli_command_success_failure_without_run_or_task(self) -> None:
        # Must work even when runtime_dir does not exist and must not create state files
        missing_runtime = Path(self.tmp.name) / "unused_runtime"

        ok_res = WorkerHealthResult(
            worker_profile="workbuddy_flash",
            ok=True,
            category="ok",
            message="WorkBuddy bridge healthy",
            status_code=200,
            model="deepseek-v4.1-flash",
            allowlist_count=1,
        )
        out_ok = io.StringIO()
        with mock.patch("tools.orchestrator.orchestrator.check_worker_health", return_value=ok_res):
            with redirect_stdout(out_ok):
                rc_ok = cli.main(
                    [
                        "--runtime-dir",
                        str(missing_runtime),
                        "health",
                        "--worker-profile",
                        "workbuddy_flash",
                    ]
                )
        self.assertEqual(rc_ok, 0)
        parsed_ok = json.loads(out_ok.getvalue())
        self.assertTrue(parsed_ok["ok"])
        self.assertEqual(parsed_ok["status_code"], 200)
        self.assertEqual(parsed_ok["model"], "deepseek-v4.1-flash")
        self.assertEqual(parsed_ok["allowlist_count"], 1)
        self.assertFalse(missing_runtime.exists())

        fail_res = WorkerHealthResult(
            worker_profile="workbuddy_flash",
            ok=False,
            category="network_error",
            message="WorkBuddy health check network error: Connection refused",
        )
        out_fail = io.StringIO()
        with mock.patch("tools.orchestrator.orchestrator.check_worker_health", return_value=fail_res):
            with redirect_stdout(out_fail):
                rc_fail = cli.main(["health"])
        self.assertEqual(rc_fail, 1)
        parsed_fail = json.loads(out_fail.getvalue())
        self.assertFalse(parsed_fail["ok"])
        self.assertEqual(parsed_fail["category"], "network_error")

    def test_workbuddy_unhealthy_fails_closed_by_default_without_launching_binary(self) -> None:
        wb_capture = Path(self.tmp.name) / "wb_should_not_run.json"
        wb_mock = self._make_mock_worker("wb_fail_closed.py", wb_capture)
        prompt_file = self._init_health_plan(
            [
                {
                    "id": "t-wb",
                    "title": "Bounded WorkBuddy task",
                    "depends_on": [],
                    "agent": "agy",
                    "write_scope": ["docs/a.md"],
                    "gates": [],
                    "status": "queued",
                    "worker_profile": "workbuddy_flash",
                    "fallback_profile": "gemini4_high",
                }
            ],
            run_id="run-wb-fail-closed",
        )

        unhealthy = WorkerHealthResult(
            worker_profile="workbuddy_flash",
            ok=False,
            category="timeout",
            message="WorkBuddy health check timed out after 3.0s",
        )
        with self._env_overrides({"MOVIEPILOT_AGY_WORKBUDDY": str(wb_mock)}):
            with mock.patch(
                "tools.orchestrator.worker_health.check_workbuddy_health",
                return_value=unhealthy,
            ) as mock_health:
                rc, run_obj = run_agy_task(
                    self.store,
                    "run-wb-fail-closed",
                    "t-wb",
                    prompt_file,
                )

        self.assertEqual(rc, 1)
        self.assertEqual(mock_health.call_count, 1)
        self.assertFalse(wb_capture.exists(), "Worker binary must not launch on failed health check")
        self.assertEqual(run_obj["status"], "failed")
        task = next(t for t in run_obj["tasks"] if t["id"] == "t-wb")
        self.assertEqual(task["status"], "failed")
        self.assertEqual(task["worker_profile"], "workbuddy_flash")

        events = self.store.read_events("run-wb-fail-closed")
        fail_ev = next(e for e in events if e["task_id"] == "t-wb" and e["status"] == "failed")
        self.assertEqual(fail_ev["details"]["health_category"], "timeout")
        self.assertIn("timeout", fail_ev["message"])

    def test_workbuddy_fallback_launches_gemini_once_and_records_metadata(self) -> None:
        for target_profile, expected_model, expected_effort in (
            ("gemini4_high", DEFAULT_GEMINI_HIGH_MODEL, "high"),
            ("gemini4_xhigh", DEFAULT_GEMINI_XHIGH_MODEL, "xhigh"),
        ):
            run_id = f"run-fb-{target_profile}"
            wb_capture = Path(self.tmp.name) / f"wb_{target_profile}.json"
            wb_mock = self._make_mock_worker(f"wb_{target_profile}.py", wb_capture)
            gem_capture = Path(self.tmp.name) / f"gem_{target_profile}.json"
            gem_mock = self._make_mock_worker(
                f"gem_{target_profile}.py",
                gem_capture,
                init_model=expected_model,
                conv_id=f"conv-{target_profile}",
            )
            prompt_file = self._init_health_plan(
                [
                    {
                        "id": "t-wb",
                        "title": "Fallback eligible task",
                        "depends_on": [],
                        "agent": "agy",
                        "write_scope": ["docs/a.md"],
                        "gates": [],
                        "status": "queued",
                        "worker_profile": "workbuddy_flash",
                        "fallback_profile": target_profile,
                    }
                ],
                run_id=run_id,
            )
            unhealthy = WorkerHealthResult(
                worker_profile="workbuddy_flash",
                ok=False,
                category="http_error",
                status_code=503,
                message="WorkBuddy health endpoint returned HTTP 503",
            )
            with self._env_overrides(
                {
                    "MOVIEPILOT_AGY_WORKBUDDY": str(wb_mock),
                    "MOVIEPILOT_AGY_GEMINI": str(gem_mock),
                    "MOVIEPILOT_GEMINI_HIGH_MODEL": None,
                    "MOVIEPILOT_GEMINI_XHIGH_MODEL": None,
                }
            ):
                with mock.patch(
                    "tools.orchestrator.worker_health.check_workbuddy_health",
                    return_value=unhealthy,
                ) as mock_health:
                    with redirect_stdout(io.StringIO()):
                        rc = cli.main(
                            [
                                "--runtime-dir",
                                str(self.runtime_dir),
                                "run-agy",
                                "--run-id",
                                run_id,
                                "--task-id",
                                "t-wb",
                                "--prompt-file",
                                str(prompt_file),
                                "--fallback-on-health-failure",
                            ]
                        )

            self.assertEqual(rc, 0)
            self.assertEqual(mock_health.call_count, 1)
            self.assertFalse(wb_capture.exists())
            self.assertTrue(gem_capture.exists())
            gem_argv = json.loads(gem_capture.read_text(encoding="utf-8"))["argv"]
            self.assertEqual(gem_argv[gem_argv.index("--model") + 1], expected_model)
            self.assertEqual(gem_argv[gem_argv.index("--effort") + 1], expected_effort)

            run_obj = self.store.get_run(run_id)
            assert run_obj is not None
            task = next(t for t in run_obj["tasks"] if t["id"] == "t-wb")
            self.assertEqual(task["status"], "passed")
            self.assertEqual(task["worker_profile"], target_profile)
            self.assertEqual(task["fallback_from"], "workbuddy_flash")
            self.assertEqual(task["health_failure_category"], "http_error")
            self.assertEqual(task["backend"], "gemini")
            self.assertEqual(task["model"], expected_model)

            events = self.store.read_events(run_id)
            fb_ev = next(e for e in events if e["step"] == "Health fallback")
            self.assertEqual(fb_ev["details"]["fallback_from"], "workbuddy_flash")
            self.assertEqual(fb_ev["details"]["health_category"], "http_error")
            self.assertEqual(fb_ev["details"]["backend"], "gemini")
            self.assertEqual(fb_ev["details"]["model"], expected_model)
            self.assertEqual(fb_ev["details"]["worker_profile"], target_profile)

            launch_ev = next(e for e in events if e["step"] == "Launch agy")
            self.assertEqual(launch_ev["details"]["fallback_from"], "workbuddy_flash")
            self.assertEqual(launch_ev["details"]["health_category"], "http_error")
            self.assertEqual(launch_ev["details"]["worker_profile"], target_profile)
            self.assertEqual(launch_ev["details"]["backend"], "gemini")
            self.assertEqual(launch_ev["details"]["model"], expected_model)

    def test_no_fallback_without_task_fallback_profile(self) -> None:
        wb_capture = Path(self.tmp.name) / "wb_no_fb.json"
        wb_mock = self._make_mock_worker("wb_no_fb.py", wb_capture)
        prompt_file = self._init_health_plan(
            [
                {
                    "id": "t-wb",
                    "title": "No fallback configured",
                    "depends_on": [],
                    "agent": "agy",
                    "write_scope": ["docs/a.md"],
                    "gates": [],
                    "status": "queued",
                    "worker_profile": "workbuddy_flash",
                }
            ],
            run_id="run-no-fb-profile",
        )
        unhealthy = WorkerHealthResult(
            worker_profile="workbuddy_flash",
            ok=False,
            category="network_error",
            message="Connection refused",
        )
        with self._env_overrides({"MOVIEPILOT_AGY_WORKBUDDY": str(wb_mock)}):
            with mock.patch(
                "tools.orchestrator.worker_health.check_workbuddy_health",
                return_value=unhealthy,
            ):
                rc, run_obj = run_agy_task(
                    self.store,
                    "run-no-fb-profile",
                    "t-wb",
                    prompt_file,
                    fallback_on_health_failure=True,
                )

        self.assertEqual(rc, 1)
        self.assertFalse(wb_capture.exists())
        task = next(t for t in run_obj["tasks"] if t["id"] == "t-wb")
        self.assertEqual(task["status"], "failed")
        self.assertEqual(task["worker_profile"], "workbuddy_flash")
        events = self.store.read_events("run-no-fb-profile")
        fail_ev = next(e for e in events if e["status"] == "failed")
        self.assertEqual(fail_ev["details"]["fallback_blocked_reason"], "no_fallback_profile")

    def test_forbidden_fallback_to_workbuddy_or_downgrade_rejected(self) -> None:
        # Direct one-way safety validation checks
        with self.assertRaises(ValidationError):
            self.store.validate_health_fallback("workbuddy_flash", "workbuddy_flash")
        with self.assertRaises(ValidationError):
            self.store.validate_health_fallback("workbuddy_flash", "legacy")
        with self.assertRaises(ValidationError):
            self.store.validate_health_fallback("gemini4_high", "workbuddy_flash")
        with self.assertRaises(ValidationError):
            self.store.validate_health_fallback("gemini4_xhigh", "gemini4_high")
        with self.assertRaises(ValidationError):
            self.store.validate_health_fallback("gemini4_high", "legacy")
        with self.assertRaises(ValidationError):
            self.store.validate_health_fallback(
                "workbuddy_flash", "gemini4_high", conversation_id="conv-1"
            )

        # Runtime check: workbuddy_flash with forbidden fallback_profile="legacy" must fail closed even with flag
        wb_capture = Path(self.tmp.name) / "wb_forbid.json"
        wb_mock = self._make_mock_worker("wb_forbid.py", wb_capture)
        leg_capture = Path(self.tmp.name) / "leg_forbid.json"
        leg_mock = self._make_mock_worker("leg_forbid.py", leg_capture)
        prompt_file = self._init_health_plan(
            [
                {
                    "id": "t-wb",
                    "title": "Forbidden legacy fallback",
                    "depends_on": [],
                    "agent": "agy",
                    "write_scope": ["docs/a.md"],
                    "gates": [],
                    "status": "queued",
                    "worker_profile": "workbuddy_flash",
                    "fallback_profile": "legacy",
                }
            ],
            run_id="run-forbid-fb",
        )
        unhealthy = WorkerHealthResult(
            worker_profile="workbuddy_flash",
            ok=False,
            category="unhealthy_status",
            status_code=200,
            message="WorkBuddy health endpoint did not report ok=true",
        )
        with self._env_overrides(
            {
                "MOVIEPILOT_AGY_WORKBUDDY": str(wb_mock),
                "MOVIEPILOT_AGY": str(leg_mock),
            }
        ):
            with mock.patch(
                "tools.orchestrator.worker_health.check_workbuddy_health",
                return_value=unhealthy,
            ):
                rc, run_obj = run_agy_task(
                    self.store,
                    "run-forbid-fb",
                    "t-wb",
                    prompt_file,
                    fallback_on_health_failure=True,
                )

        self.assertEqual(rc, 1)
        self.assertFalse(wb_capture.exists())
        self.assertFalse(leg_capture.exists())
        task = next(t for t in run_obj["tasks"] if t["id"] == "t-wb")
        self.assertEqual(task["status"], "failed")
        self.assertEqual(task["worker_profile"], "workbuddy_flash")

    def test_no_fallback_during_conversation_resume(self) -> None:
        wb_capture = Path(self.tmp.name) / "wb_resume.json"
        wb_mock = self._make_mock_worker("wb_resume.py", wb_capture)
        gem_capture = Path(self.tmp.name) / "gem_resume.json"
        gem_mock = self._make_mock_worker("gem_resume.py", gem_capture)
        prompt_file = self._init_health_plan(
            [
                {
                    "id": "t-wb",
                    "title": "WorkBuddy resume task",
                    "depends_on": [],
                    "agent": "agy",
                    "write_scope": ["docs/a.md"],
                    "gates": [],
                    "status": "queued",
                    "worker_profile": "workbuddy_flash",
                    "fallback_profile": "gemini4_high",
                }
            ],
            run_id="run-no-fb-resume",
        )
        unhealthy = WorkerHealthResult(
            worker_profile="workbuddy_flash",
            ok=False,
            category="timeout",
            message="Timed out",
        )
        with self._env_overrides(
            {
                "MOVIEPILOT_AGY_WORKBUDDY": str(wb_mock),
                "MOVIEPILOT_AGY_GEMINI": str(gem_mock),
            }
        ):
            with mock.patch(
                "tools.orchestrator.worker_health.check_workbuddy_health",
                return_value=unhealthy,
            ):
                rc, run_obj = run_agy_task(
                    self.store,
                    "run-no-fb-resume",
                    "t-wb",
                    prompt_file,
                    conversation_id="conv-wb-existing",
                    fallback_on_health_failure=True,
                )

        self.assertEqual(rc, 1)
        self.assertFalse(wb_capture.exists())
        self.assertFalse(gem_capture.exists())
        task = next(t for t in run_obj["tasks"] if t["id"] == "t-wb")
        self.assertEqual(task["status"], "failed")
        self.assertEqual(task["worker_profile"], "workbuddy_flash")
        events = self.store.read_events("run-no-fb-resume")
        fail_ev = next(e for e in events if e["status"] == "failed")
        self.assertEqual(fail_ev["details"]["fallback_blocked_reason"], "conversation_resume_forbidden")

    def test_healthy_workbuddy_proceeds_and_gemini_never_checks_workbuddy_health(self) -> None:
        wb_capture = Path(self.tmp.name) / "wb_ok.json"
        wb_mock = self._make_mock_worker("wb_ok.py", wb_capture, conv_id="conv-wb-ok")
        gem_capture = Path(self.tmp.name) / "gem_ok.json"
        gem_mock = self._make_mock_worker(
            "gem_ok.py",
            gem_capture,
            init_model=DEFAULT_GEMINI_HIGH_MODEL,
            conv_id="conv-gem-ok",
        )
        prompt_file = self._init_health_plan(
            [
                {
                    "id": "t-wb",
                    "title": "Healthy WorkBuddy task",
                    "depends_on": [],
                    "agent": "agy",
                    "write_scope": ["docs/a.md"],
                    "gates": [],
                    "status": "queued",
                    "worker_profile": "workbuddy_flash",
                    "fallback_profile": "gemini4_high",
                },
                {
                    "id": "t-gem",
                    "title": "Gemini High task",
                    "depends_on": [],
                    "agent": "agy",
                    "write_scope": ["ios/App.swift"],
                    "gates": [],
                    "status": "queued",
                    "worker_profile": "gemini4_high",
                    "fallback_profile": "workbuddy_flash",
                },
            ],
            run_id="run-healthy-and-gem",
        )
        healthy = WorkerHealthResult(
            worker_profile="workbuddy_flash",
            ok=True,
            category="ok",
            status_code=200,
            model="deepseek-v4.1-flash",
            allowlist_count=1,
            message="WorkBuddy bridge healthy",
        )
        with self._env_overrides(
            {
                "MOVIEPILOT_AGY_WORKBUDDY": str(wb_mock),
                "MOVIEPILOT_AGY_GEMINI": str(gem_mock),
                "MOVIEPILOT_GEMINI_HIGH_MODEL": None,
            }
        ):
            with mock.patch(
                "tools.orchestrator.worker_health.check_workbuddy_health",
                return_value=healthy,
            ) as mock_health:
                rc_wb, run_wb = run_agy_task(self.store, "run-healthy-and-gem", "t-wb", prompt_file)
                self.assertEqual(rc_wb, 0)
                self.assertEqual(mock_health.call_count, 1)
                self.assertTrue(wb_capture.exists())
                wb_task = next(t for t in run_wb["tasks"] if t["id"] == "t-wb")
                self.assertEqual(wb_task["worker_profile"], "workbuddy_flash")
                self.assertEqual(wb_task["backend"], "workbuddy")

            # Gemini must never call check_workbuddy_health (nor downgrade even if fallback_profile=workbuddy_flash)
            with mock.patch(
                "tools.orchestrator.worker_health.check_workbuddy_health",
                side_effect=AssertionError("Gemini must never run WorkBuddy health check"),
            ):
                rc_gem, run_gem = run_agy_task(
                    self.store,
                    "run-healthy-and-gem",
                    "t-gem",
                    prompt_file,
                    fallback_on_health_failure=True,
                )
            self.assertEqual(rc_gem, 0)
            self.assertTrue(gem_capture.exists())
            gem_task = next(t for t in run_gem["tasks"] if t["id"] == "t-gem")
            self.assertEqual(gem_task["worker_profile"], "gemini4_high")
            self.assertEqual(gem_task["backend"], "gemini")


if __name__ == "__main__":
    unittest.main()
