"""Local HTTP + SSE dashboard server for observable Codex-agy orchestration."""

from __future__ import annotations

import ipaddress
import json
import sys
import threading
import time
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import parse_qs, urlparse

from .state import StateStore, ValidationError, utc_now_iso

DASHBOARD_HTML_PATH = Path(__file__).resolve().with_name("dashboard.html")
DASHBOARD_CSP = (
    "default-src 'none'; "
    "script-src 'unsafe-inline'; "
    "style-src 'unsafe-inline'; "
    "connect-src 'self'; "
    "img-src 'self' data:; "
    "base-uri 'none'; "
    "form-action 'none'; "
    "frame-ancestors 'none'"
)


def is_loopback_host(host: str) -> bool:
    """Return True if host resolves syntactically to a loopback address or localhost."""
    cleaned = host.strip().strip("[]").lower()
    if cleaned == "localhost":
        return True
    try:
        return ipaddress.ip_address(cleaned).is_loopback
    except ValueError:
        return False


def build_state_snapshot(
    store: StateStore,
    requested_run_id: Optional[str] = None,
    default_run_id: Optional[str] = None,
    event_limit: int = 200,
) -> Dict[str, Any]:
    """Build the JSON payload served by /api/state and SSE state updates."""
    state = store.load_state()
    runs_map: Dict[str, Dict[str, Any]] = state.get("runs", {})
    selected_id = requested_run_id or default_run_id or state.get("active_run_id")
    if selected_id and selected_id not in runs_map:
        selected_id = None
    if selected_id is None and runs_map:
        latest = max(runs_map.values(), key=lambda r: r.get("updated_at", ""))
        selected_id = latest.get("run_id")

    selected_run = runs_map.get(selected_id) if selected_id else None

    runs_summary: List[Dict[str, Any]] = []
    for run_item in sorted(
        runs_map.values(),
        key=lambda r: r.get("created_at", ""),
        reverse=True,
    ):
        tasks = run_item.get("tasks", [])
        runs_summary.append(
            {
                "run_id": run_item.get("run_id"),
                "title": run_item.get("title"),
                "status": run_item.get("status"),
                "created_at": run_item.get("created_at"),
                "updated_at": run_item.get("updated_at"),
                "task_count": len(tasks),
            }
        )

    events = (
        store.read_events(run_id=selected_id, limit=event_limit)
        if selected_id
        else []
    )

    return {
        "active_run_id": state.get("active_run_id"),
        "default_run_id": default_run_id,
        "selected_run_id": selected_id,
        "run": selected_run,
        "runs": runs_summary,
        "events": events,
        "last_seq": int(state.get("last_seq", 0)),
        "server_time": utc_now_iso(),
    }


class OrchestratorHTTPServer(ThreadingHTTPServer):
    """Threaded HTTP server carrying shared orchestrator configuration."""

    allow_reuse_address = True
    daemon_threads = True

    def __init__(
        self,
        server_address: Tuple[str, int],
        RequestHandlerClass: Any,
        store: StateStore,
        default_run_id: Optional[str],
        stop_event: threading.Event,
        quiet: bool = False,
    ) -> None:
        self.store = store
        self.default_run_id = default_run_id
        self.stop_event = stop_event
        self.quiet = quiet
        super().__init__(server_address, RequestHandlerClass)


class DashboardRequestHandler(BaseHTTPRequestHandler):
    """Serves the dashboard HTML, JSON health/state APIs, and SSE event stream."""

    protocol_version = "HTTP/1.1"

    @property
    def orch_server(self) -> OrchestratorHTTPServer:
        return self.server  # type: ignore[return-value]

    def log_message(self, fmt: str, *args: Any) -> None:
        if self.orch_server.quiet:
            return
        sys.stderr.write(f"[orchestrator-http] {self.address_string()} - {fmt % args}\n")

    def _send_security_headers(self, cache_control: str = "no-store") -> None:
        self.send_header("Cache-Control", cache_control)
        self.send_header("Pragma", "no-cache")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Content-Security-Policy", DASHBOARD_CSP)

    def _send_json(self, status: int, payload: Dict[str, Any]) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self._send_security_headers("no-store")
        self.end_headers()
        self.wfile.write(body)

    def _send_html(self, status: int, html: str) -> None:
        body = html.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self._send_security_headers("no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        query = parse_qs(parsed.query)
        path = parsed.path

        if path == "/" or path == "/index.html":
            if not DASHBOARD_HTML_PATH.exists():
                self._send_json(
                    HTTPStatus.INTERNAL_SERVER_ERROR,
                    {"ok": False, "error": "dashboard.html not found"},
                )
                return
            html = DASHBOARD_HTML_PATH.read_text(encoding="utf-8")
            self._send_html(HTTPStatus.OK, html)
            return

        if path == "/api/health":
            state = self.orch_server.store.load_state()
            runs = state.get("runs", {})
            self._send_json(
                HTTPStatus.OK,
                {
                    "ok": True,
                    "service": "moviepilot-orchestrator",
                    "time": utc_now_iso(),
                    "runs_count": len(runs),
                    "last_seq": int(state.get("last_seq", 0)),
                    "active_run_id": state.get("active_run_id"),
                },
            )
            return

        if path == "/api/state":
            run_id = query.get("run_id", [None])[0]
            limit_raw = query.get("limit", ["200"])[0]
            try:
                limit = max(1, min(1000, int(limit_raw)))
            except ValueError:
                limit = 200
            snapshot = build_state_snapshot(
                store=self.orch_server.store,
                requested_run_id=run_id,
                default_run_id=self.orch_server.default_run_id,
                event_limit=limit,
            )
            self._send_json(HTTPStatus.OK, snapshot)
            return

        if path == "/api/events":
            self._handle_sse(query)
            return

        self._send_json(
            HTTPStatus.NOT_FOUND,
            {"ok": False, "error": f"Unknown endpoint: {path}"},
        )

    def _write_sse(self, chunk: str) -> None:
        self.wfile.write(chunk.encode("utf-8"))
        self.wfile.flush()

    def _handle_sse(self, query: Dict[str, List[str]]) -> None:
        requested_run_id = query.get("run_id", [None])[0]
        after_raw = (
            self.headers.get("Last-Event-ID")
            or query.get("after_seq", ["0"])[0]
            or "0"
        )
        try:
            last_sent_seq = max(0, int(after_raw))
        except ValueError:
            last_sent_seq = 0

        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self._send_security_headers("no-cache, no-store")
        self.send_header("Connection", "keep-alive")
        self.send_header("X-Accel-Buffering", "no")
        self.end_headers()

        store = self.orch_server.store
        stop_event = self.orch_server.stop_event

        try:
            initial = build_state_snapshot(
                store=store,
                requested_run_id=requested_run_id,
                default_run_id=self.orch_server.default_run_id,
                event_limit=200,
            )
            self._write_sse(
                f"event: state\ndata: {json.dumps(initial, ensure_ascii=False)}\n\n"
            )
            selected_run_id = initial.get("selected_run_id")
            if last_sent_seq == 0:
                # Start live tailing after already-delivered initial snapshot events.
                if initial.get("events"):
                    last_sent_seq = int(initial["events"][-1].get("seq", 0))
                else:
                    last_sent_seq = int(initial.get("last_seq", 0))
            else:
                missed = store.read_events(run_id=selected_run_id, after_seq=last_sent_seq)
                for evt in missed:
                    seq = int(evt.get("seq", 0))
                    self._write_sse(
                        f"event: event\nid: {seq}\ndata: {json.dumps(evt, ensure_ascii=False)}\n\n"
                    )
                    last_sent_seq = max(last_sent_seq, seq)

            last_state_sig: Optional[Tuple[int, int]] = None
            last_heartbeat = time.monotonic()

            while not stop_event.is_set():
                time.sleep(0.25)
                if stop_event.is_set():
                    break

                # Detect state.json changes cheaply via mtime_ns + size before loading.
                sig: Optional[Tuple[int, int]] = None
                if store.state_path.exists():
                    st = store.state_path.stat()
                    sig = (st.st_mtime_ns, st.st_size)

                snapshot_sent = False
                if sig != last_state_sig:
                    last_state_sig = sig
                    snap = build_state_snapshot(
                        store=store,
                        requested_run_id=requested_run_id,
                        default_run_id=self.orch_server.default_run_id,
                        event_limit=200,
                    )
                    selected_run_id = snap.get("selected_run_id")
                    new_events = store.read_events(
                        run_id=selected_run_id,
                        after_seq=last_sent_seq,
                    )
                    for evt in new_events:
                        seq = int(evt.get("seq", 0))
                        self._write_sse(
                            f"event: event\nid: {seq}\ndata: {json.dumps(evt, ensure_ascii=False)}\n\n"
                        )
                        last_sent_seq = max(last_sent_seq, seq)
                    self._write_sse(
                        f"event: state\ndata: {json.dumps(snap, ensure_ascii=False)}\n\n"
                    )
                    snapshot_sent = True
                    last_heartbeat = time.monotonic()

                if not snapshot_sent and (time.monotonic() - last_heartbeat) >= 15.0:
                    self._write_sse(": heartbeat\n\n")
                    last_heartbeat = time.monotonic()
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
            return


def create_server(
    store: StateStore,
    host: str = "127.0.0.1",
    port: int = 8765,
    default_run_id: Optional[str] = None,
    allow_remote: bool = False,
    quiet: bool = False,
) -> Tuple[OrchestratorHTTPServer, threading.Event]:
    """Create and validate the dashboard HTTP/SSE server."""
    if not allow_remote and not is_loopback_host(host):
        raise ValidationError(
            f"Refusing to bind non-loopback host '{host}'. Use 127.0.0.1/localhost/::1 or pass --allow-remote."
        )
    stop_event = threading.Event()
    server = OrchestratorHTTPServer(
        (host, port),
        DashboardRequestHandler,
        store=store,
        default_run_id=default_run_id,
        stop_event=stop_event,
        quiet=quiet,
    )
    return server, stop_event


def serve_forever(
    store: StateStore,
    host: str = "127.0.0.1",
    port: int = 8765,
    default_run_id: Optional[str] = None,
    allow_remote: bool = False,
) -> None:
    """Run the dashboard server until interrupted."""
    server, stop_event = create_server(
        store=store,
        host=host,
        port=port,
        default_run_id=default_run_id,
        allow_remote=allow_remote,
        quiet=False,
    )
    actual_host, actual_port = server.server_address[:2]
    sys.stdout.write(
        f"MoviePilot Orchestrator dashboard listening at http://{actual_host}:{actual_port}/\n"
    )
    if default_run_id:
        sys.stdout.write(f"Focused run: {default_run_id}\n")
    sys.stdout.flush()
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        stop_event.set()
        server.shutdown()
        server.server_close()
