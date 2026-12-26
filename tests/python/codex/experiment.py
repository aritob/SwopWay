"""Isolated Windows Desktop gateway experiment helper.

Modes:
  selftest  Run an automated loopback-only end-to-end check with two local
            mock upstreams, a minimal gateway, and synthetic conversations.
  serve     Prepare a temporary CODEX_HOME (config.toml and a two-model
            catalog) plus two local mock upstreams and the gateway on loopback.
            Nothing in the real %USERPROFILE%\\.codex directory is touched.
  check     Inspect this helper's runtime prerequisites and print a summary.

All keys and tokens here are generated fake values in temporary files. The
helper never reads auth.json, never forwards real auth headers, and only logs
structural metadata and synthetic test markers, never request bodies or keys.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hmac
import json
import os
import re
import secrets
import shutil
import socket
import sys
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

import httpx

ROOT = Path(__file__).resolve().parents[3]
SRC = str(ROOT / "src")
if SRC not in sys.path:
    sys.path.insert(0, SRC)

from gateway.codex.app import create_app  # noqa: E402
from gateway.codex.routing import snapshot_from_dict  # noqa: E402

MARKER_RE = re.compile(r"LITE-[AB]-[0-9a-f]{8}")


def write_text_utf8(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")


def write_json(path: Path, doc) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp-" + uuid.uuid4().hex[:8])
    tmp.write_text(json.dumps(doc, ensure_ascii=False, indent=2), encoding="utf-8", newline="\n")
    os.replace(tmp, path)


def _free_port() -> int:
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    return port


class MockState:
    def __init__(self, endpoint: str, expected_key: str, path_prefix: str, events_path: Path | None = None):
        self.endpoint = endpoint
        self.expected_key = expected_key
        self.path_prefix = path_prefix
        self.events_path = events_path
        self.lock = threading.Lock()
        self.counter = 0
        self.requests: list[dict] = []

    def record(self, item: dict) -> None:
        with self.lock:
            self.requests.append(item)
            if self.events_path is not None:
                try:
                    with self.events_path.open("a", encoding="utf-8", newline="\n") as fh:
                        fh.write(json.dumps(item, ensure_ascii=False) + "\n")
                        fh.flush()
                except OSError:
                    pass


def _make_handler(state: MockState):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"

        def log_message(self, fmt, *args):  # silence default access log
            return

        def _send_json(self, status: int, doc) -> None:
            data = json.dumps(doc, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            self.wfile.flush()

        def do_POST(self):
            started = time.time()
            length = int(self.headers.get("Content-Length", "0") or "0")
            if length < 0 or length > 8 * 1024 * 1024:
                self._send_json(413, {"error": {"message": "too large"}})
                return
            raw = self.rfile.read(length) if length else b""
            auth = self.headers.get("Authorization", "")
            auth_ok = hmac.compare_digest(auth, "Bearer " + state.expected_key)
            path = urlsplit(self.path).path
            path_ok = path == state.path_prefix + "/responses"
            encoding = self.headers.get("Content-Encoding", "")
            try:
                body = json.loads(raw.decode("utf-8"))
                body_ok = isinstance(body, dict)
            except Exception:
                body = {}
                body_ok = False
            model = str(body.get("model", "")) if body_ok else ""
            stream = bool(body.get("stream")) if body_ok else False
            input_text = json.dumps(body.get("input", ""), ensure_ascii=False) if body_ok else ""
            markers = MARKER_RE.findall(input_text)
            history_last = next((m for m in reversed(markers) if m[5:6] != state.endpoint), "")
            with state.lock:
                state.counter += 1
                seq = state.counter
            marker = "LITE-{0}-{1}".format(state.endpoint, secrets.token_hex(4))
            text = "OK {0} {1}".format(state.endpoint, marker)
            if history_last:
                text += " history={0}".format(history_last)
            resp_id = "resp_{0}_{1}".format(state.endpoint.lower(), uuid.uuid4().hex[:12])
            item_id = "msg_{0}_{1}".format(state.endpoint.lower(), uuid.uuid4().hex[:12])
            meta = {
                "time": started,
                "endpoint": state.endpoint,
                "path": path,
                "path_match": bool(path_ok),
                "auth_match": bool(auth_ok),
                "content_encoding": encoding,
                "json_ok": bool(body_ok),
                "model": model,
                "stream": stream,
                "marker": marker,
                "history_marker_present": bool(history_last),
                "history_marker_endpoint": (history_last[5:6] if history_last else ""),
            }
            state.record(meta)
            if not auth_ok:
                self._send_json(401, {"error": {"message": "invalid upstream test key"}})
                return
            if not path_ok:
                self._send_json(404, {"error": {"message": "wrong mock upstream path"}})
                return
            if not body_ok:
                self._send_json(400, {"error": {"message": "invalid json"}})
                return
            if not stream:
                response_obj = {
                    "id": resp_id,
                    "object": "response",
                    "created_at": int(started),
                    "status": "completed",
                    "model": model,
                    "output": [
                        {
                            "id": item_id,
                            "type": "message",
                            "role": "assistant",
                            "status": "completed",
                            "content": [{"type": "output_text", "text": text}],
                        }
                    ],
                    "usage": {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2},
                }
                self._send_json(200, response_obj)
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            events = [
                (
                    "response.created",
                    {
                        "type": "response.created",
                        "response": {
                            "id": resp_id,
                            "object": "response",
                            "created_at": int(started),
                            "status": "in_progress",
                            "model": model,
                            "output": [],
                        },
                    },
                ),
                (
                    "response.output_item.added",
                    {
                        "type": "response.output_item.added",
                        "output_index": 0,
                        "item": {
                            "id": item_id,
                            "type": "message",
                            "role": "assistant",
                            "status": "in_progress",
                            "content": [],
                        },
                    },
                ),
                (
                    "response.content_part.added",
                    {
                        "type": "response.content_part.added",
                        "item_id": item_id,
                        "output_index": 0,
                        "content_index": 0,
                        "part": {"type": "output_text", "text": ""},
                    },
                ),
                (
                    "response.output_text.delta",
                    {
                        "type": "response.output_text.delta",
                        "item_id": item_id,
                        "output_index": 0,
                        "content_index": 0,
                        "delta": text,
                    },
                ),
                (
                    "response.output_text.done",
                    {
                        "type": "response.output_text.done",
                        "item_id": item_id,
                        "output_index": 0,
                        "content_index": 0,
                        "text": text,
                    },
                ),
                (
                    "response.content_part.done",
                    {
                        "type": "response.content_part.done",
                        "item_id": item_id,
                        "output_index": 0,
                        "content_index": 0,
                        "part": {"type": "output_text", "text": text},
                    },
                ),
                (
                    "response.output_item.done",
                    {
                        "type": "response.output_item.done",
                        "output_index": 0,
                        "item": {
                            "id": item_id,
                            "type": "message",
                            "role": "assistant",
                            "status": "completed",
                            "content": [{"type": "output_text", "text": text}],
                        },
                    },
                ),
                (
                    "response.completed",
                    {
                        "type": "response.completed",
                        "response": {
                            "id": resp_id,
                            "object": "response",
                            "created_at": int(started),
                            "status": "completed",
                            "model": model,
                            "output": [
                                {
                                    "id": item_id,
                                    "type": "message",
                                    "role": "assistant",
                                    "status": "completed",
                                    "content": [{"type": "output_text", "text": text}],
                                }
                            ],
                            "usage": {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2},
                        },
                    },
                ),
            ]
            try:
                for event_name, payload in events:
                    line = "event: {0}\ndata: {1}\n\n".format(event_name, json.dumps(payload, ensure_ascii=False))
                    self.wfile.write(line.encode("utf-8"))
                    self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                return

    return Handler


class MockServer:
    def __init__(self, state: MockState):
        self.state = state
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), _make_handler(state))
        self.httpd.daemon_threads = True
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def start(self) -> "MockServer":
        self.thread.start()
        return self

    def stop(self) -> None:
        try:
            self.httpd.shutdown()
            self.httpd.server_close()
        except Exception:
            pass


def parse_sse(text: str):
    events = []
    for block in text.replace("\r\n", "\n").split("\n\n"):
        if not block.strip():
            continue
        name = ""
        data_lines = []
        for line in block.split("\n"):
            if line.startswith("event:"):
                name = line[6:].strip()
            elif line.startswith("data:"):
                data_lines.append(line[5:].strip())
        if not data_lines:
            continue
        try:
            payload = json.loads("\n".join(data_lines))
        except Exception:
            payload = None
        events.append((name, payload))
    return events


def extract_sse_text(events) -> str:
    parts = []
    for name, payload in events:
        if name == "response.output_text.delta" and isinstance(payload, dict):
            parts.append(str(payload.get("delta", "")))
    return "".join(parts)


def build_catalog(models: list[tuple[str, str]]) -> dict:
    template = json.loads((ROOT / "src" / "tray" / "model-template.json").read_text(encoding="utf-8"))
    entries = []
    for index, (slug, display) in enumerate(models):
        entry = json.loads(json.dumps(template))
        entry["slug"] = slug
        entry["display_name"] = display
        entry["description"] = "Isolated Lite Gateway trial model " + slug
        entry["visibility"] = "list"
        entry["priority"] = 101 + index
        entry["default_reasoning_level"] = "low"
        entry["supported_reasoning_levels"] = [
            {"effort": "low", "description": "Fast responses with lighter reasoning"},
            {"effort": "high", "description": "Greater reasoning depth for complex problems"},
        ]
        entry["prefer_websockets"] = False
        entry["supported_in_api"] = True
        entry.pop("availability_nux", None)
        entry.pop("upgrade", None)
        entries.append(entry)
    return {"models": entries}


def write_trial_config(home: Path, gateway_port: int, local_token: str) -> None:
    catalog_path = home / "models.json"
    catalog_text = json.dumps(build_catalog([("model-a", "Trial Model A"), ("model-b", "Trial Model B")]), ensure_ascii=False, indent=2)
    write_text_utf8(catalog_path, catalog_text)
    config_text = (
        'model_provider = "lite_gateway"\n'
        'model = "model-a"\n'
        'web_search = "disabled"\n'
        "model_catalog_json = '" + str(catalog_path).replace("'", "''") + "'\n"
        "\n"
        "[model_providers.lite_gateway]\n"
        'name = "Lite Gateway for Codex"\n'
        'base_url = "http://127.0.0.1:{0}/v1"\n'
        'wire_api = "responses"\n'
        "requires_openai_auth = false\n"
        'experimental_bearer_token = "{1}"\n'
    ).format(gateway_port, local_token)
    write_text_utf8(home / "config.toml", config_text)
    write_text_utf8(home / "mpsc-trial-marker.txt", "LITE-TRIAL-" + secrets.token_hex(4) + "\n")


def build_snapshot_doc(mock_a: MockServer, mock_b: MockServer, local_token: str, key_a: str, key_b: str) -> dict:
    return {
        "instanceId": "trial-" + uuid.uuid4().hex[:10],
        "version": "0.1.0",
        "generation": 1,
        "ready": True,
        "localToken": local_token,
        "routes": [
            {
                "slug": "model-a",
                "providerId": "mock-a",
                "upstreamModel": "model-a",
                "baseUrl": "http://127.0.0.1:{0}/api/v1".format(mock_a.port),
                "credentialRef": "cred-a",
                "available": True,
                "supportedReasoningEfforts": ["low", "high"],
                "defaultReasoningEffort": "low",
            },
            {
                "slug": "model-b",
                "providerId": "mock-b",
                "upstreamModel": "model-b",
                "baseUrl": "http://127.0.0.1:{0}/v1".format(mock_b.port),
                "credentialRef": "cred-b",
                "available": True,
                "supportedReasoningEfforts": ["low", "high"],
                "defaultReasoningEffort": "low",
            },
        ],
        "credentials": {"cred-a": key_a, "cred-b": key_b},
    }


def run_selftest(keep: bool = False) -> int:
    import asyncio
    import uvicorn

    temp_root = Path(tempfile.mkdtemp(prefix="mpsc-022-selftest-"))
    passed = 0
    failed = 0

    def check(cond, message):
        nonlocal passed, failed
        if cond:
            passed += 1
        else:
            failed += 1
            print("FAIL: " + message)

    events_path = temp_root / "events.jsonl"
    state_a = MockState("A", "fake-selftest-key-a-" + secrets.token_hex(8), "/api/v1", events_path)
    state_b = MockState("B", "fake-selftest-key-b-" + secrets.token_hex(8), "/v1", events_path)
    mock_a = MockServer(state_a).start()
    mock_b = MockServer(state_b).start()
    local_token = "fake-local-token-" + secrets.token_urlsafe(24)
    doc = build_snapshot_doc(mock_a, mock_b, local_token, state_a.expected_key, state_b.expected_key)
    snapshot = snapshot_from_dict(doc)
    gateway_port = _free_port()
    app = create_app(snapshot, local_token, port=gateway_port)
    config = uvicorn.Config(
        app,
        host="127.0.0.1",
        port=gateway_port,
        access_log=False,
        log_level="error",
        proxy_headers=False,
        forwarded_allow_ips="",
        server_header=False,
        date_header=False,
    )
    server = uvicorn.Server(config)
    thread = threading.Thread(target=server.run, daemon=True)
    thread.start()
    try:
        deadline = time.monotonic() + 10
        while not server.started and thread.is_alive():
            if time.monotonic() > deadline:
                raise RuntimeError("selftest gateway did not start")
            time.sleep(0.02)
        check(server.started, "gateway server starts on loopback")
        base = "http://127.0.0.1:{0}".format(gateway_port)
        client = httpx.Client(base_url=base, timeout=10.0, trust_env=False, follow_redirects=False)
        auth_headers = {"Authorization": "Bearer " + local_token, "Content-Type": "application/json", "Accept": "text/event-stream"}
        check(httpx.get(base + "/health", headers={"Authorization": "Bearer " + local_token}, trust_env=False).status_code == 200, "health requires and accepts local auth")
        check(httpx.get(base + "/health", trust_env=False).status_code == 401, "health rejects missing token")

        history = []
        previous_marker = ""
        rounds = [("model-a", "A"), ("model-b", "B"), ("model-a", "A")]
        for round_index, (model, endpoint) in enumerate(rounds):
            user_text = "trial round {0} {1}".format(round_index + 1, secrets.token_hex(4))
            history.append({"type": "message", "role": "user", "content": [{"type": "input_text", "text": user_text}]})
            payload = {"model": model, "input": history, "stream": True, "instructions": "test", "reasoning": {"effort": "low"}}
            before_a = len(state_a.requests)
            before_b = len(state_b.requests)
            req_headers = dict(auth_headers)
            content = json.dumps(payload).encode("utf-8")
            if round_index == 1:
                import gzip

                req_headers["Content-Encoding"] = "gzip"
                content = gzip.compress(content)
            with client.stream("POST", "/v1/responses", headers=req_headers, content=content) as resp:
                check(resp.status_code == 200, "round {0} status 200".format(round_index + 1))
                text_body = resp.read().decode("utf-8")
            events = parse_sse(text_body)
            names = [n for n, _ in events]
            check(names[:1] == ["response.created"], "round {0} starts with response.created".format(round_index + 1))
            check("response.output_item.added" in names, "round {0} has output_item.added".format(round_index + 1))
            check("response.output_text.delta" in names, "round {0} has text delta".format(round_index + 1))
            check(names[-1:] == ["response.completed"], "round {0} ends with response.completed".format(round_index + 1))
            created = events[0][1]
            completed = events[-1][1]
            check(created["response"]["id"] == completed["response"]["id"], "round {0} response id consistent".format(round_index + 1))
            delta_item = next((p for n, p in events if n == "response.output_text.delta"), {})
            check(bool(delta_item.get("item_id")), "round {0} delta has item id".format(round_index + 1))
            text = extract_sse_text(events)
            check("OK " + endpoint + " LITE-" + endpoint + "-" in text, "round {0} response marker matches endpoint".format(round_index + 1))
            new_marker = MARKER_RE.findall(text)[0] if MARKER_RE.findall(text) else ""
            check(round_index != 0 or not previous_marker, "first round has no prior marker")
            if round_index > 0:
                check(previous_marker and previous_marker in text, "round {0} echoes previous marker only with history".format(round_index + 1))
            before_len_a = before_a
            before_len_b = before_b
            if endpoint == "A":
                check(len(state_a.requests) == before_len_a + 1 and len(state_b.requests) == before_len_b, "round {0} hit only mock A".format(round_index + 1))
                meta = state_a.requests[-1]
                check(meta["path"] == "/api/v1/responses", "round {0} mock A path keeps prefix".format(round_index + 1))
            else:
                check(len(state_b.requests) == before_len_b + 1 and len(state_a.requests) == before_len_a, "round {0} hit only mock B".format(round_index + 1))
                meta = state_b.requests[-1]
                check(meta["path"] == "/v1/responses", "round {0} mock B path".format(round_index + 1))
                check(meta["history_marker_present"] and meta["history_marker_endpoint"] == "A", "round {0} B received A history marker".format(round_index + 1))
            check(bool(meta["auth_match"]), "round {0} endpoint auth key matches".format(round_index + 1))
            check(meta["content_encoding"] == "", "round {0} gateway decoded compressed request".format(round_index + 1))
            check(meta["model"] == model, "round {0} forwarded model unchanged".format(round_index + 1))
            history.append(
                {
                    "type": "message",
                    "role": "assistant",
                    "content": [{"type": "output_text", "text": text}],
                }
            )
            previous_marker = new_marker

        # Concurrent independent conversations use separate routes and keys.
        def send_one(model_name):
            c = httpx.Client(base_url=base, timeout=10.0, trust_env=False)
            try:
                r = c.post(
                    "/v1/responses",
                    headers=auth_headers,
                    json={"model": model_name, "input": [{"type": "message", "role": "user", "content": [{"type": "input_text", "text": "independent " + secrets.token_hex(4)}]}], "stream": False},
                )
                return r.status_code, r.json()
            finally:
                c.close()

        before_a = len(state_a.requests)
        before_b = len(state_b.requests)
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            fa = pool.submit(send_one, "model-a")
            fb = pool.submit(send_one, "model-b")
            ra = fa.result()
            rb = fb.result()
        check(ra[0] == 200 and rb[0] == 200, "concurrent requests succeed")
        check(len(state_a.requests) == before_a + 1 and len(state_b.requests) == before_b + 1, "concurrent conversations hit independent endpoints")
        check(ra[1]["output"][0]["content"][0]["text"].startswith("OK A "), "concurrent A response isolated")
        check(rb[1]["output"][0]["content"][0]["text"].startswith("OK B "), "concurrent B response isolated")

        # Bad token, unknown model, duplicate model: no upstream outbound.
        total_before = len(state_a.requests) + len(state_b.requests)
        r_bad_auth = client.post("/v1/responses", headers={"Authorization": "Bearer wrong", "Content-Type": "application/json"}, json={"model": "model-a", "input": "x"})
        check(r_bad_auth.status_code == 401, "wrong local token is rejected")
        r_unknown = client.post("/v1/responses", headers=auth_headers, json={"model": "model-x", "input": "x"})
        check(r_unknown.status_code == 400, "unknown model is rejected")
        r_dup = client.post("/v1/responses", headers=auth_headers, content='{"model":"model-a","model":"model-b","input":"x"}')
        check(r_dup.status_code == 400, "duplicate model field is rejected")
        check(len(state_a.requests) + len(state_b.requests) == total_before, "rejected requests never reach upstreams")
        r_host = client.get("/health", headers={"Authorization": "Bearer " + local_token, "Host": "evil.example"})
        check(r_host.status_code == 403, "foreign Host header is rejected")
        client.close()
    finally:
        try:
            server.should_exit = True
        except Exception:
            pass
        thread.join(timeout=5.0)
        mock_a.stop()
        mock_b.stop()
        if not keep:
            try:
                shutil.rmtree(temp_root, ignore_errors=True)
            except Exception:
                pass
        else:
            print("SelfTest root kept: " + str(temp_root))
    print("SelfTest PASS: {0}  FAIL: {1}".format(passed, failed))
    return 0 if failed == 0 else 1


def run_check() -> int:
    ok = True
    for module in ("fastapi", "uvicorn", "httpx"):
        try:
            __import__(module)
            print("module " + module + ": ok")
        except Exception as exc:
            ok = False
            print("module " + module + ": missing (" + type(exc).__name__ + ")")
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.bind(("127.0.0.1", 4200))
        sock.close()
        print("port 4200: free")
    except OSError:
        ok = False
        print("port 4200: occupied")
    print("python: " + sys.executable)
    return 0 if ok else 1


def run_serve(root_arg: str, gateway_port: int) -> int:
    import uvicorn

    root = Path(root_arg).resolve()
    home = root / "codex-home"
    home.mkdir(parents=True, exist_ok=True)
    events_path = root / "events.jsonl"
    marker_file = home / "mpsc-trial-marker.txt"
    trial_marker = "LITE-TRIAL-" + secrets.token_hex(4)
    key_a = "fake-trial-key-a-" + secrets.token_hex(10)
    key_b = "fake-trial-key-b-" + secrets.token_hex(10)
    local_token = "fake-trial-local-" + secrets.token_urlsafe(24)
    state_a = MockState("A", key_a, "/api/v1", events_path)
    state_b = MockState("B", key_b, "/v1", events_path)
    mock_a = MockServer(state_a).start()
    mock_b = MockServer(state_b).start()
    doc = build_snapshot_doc(mock_a, mock_b, local_token, key_a, key_b)
    doc["ready"] = True
    snapshot = snapshot_from_dict(doc)
    write_json(root / "snapshot.json", doc)
    write_trial_config(home, gateway_port, local_token)
    write_text_utf8(marker_file, trial_marker + "\n")
    app = create_app(snapshot, local_token, port=gateway_port)
    config = uvicorn.Config(
        app,
        host="127.0.0.1",
        port=gateway_port,
        access_log=False,
        log_level="warning",
        proxy_headers=False,
        forwarded_allow_ips="",
        server_header=False,
        date_header=False,
        timeout_keep_alive=5,
    )
    server = uvicorn.Server(config)
    status = {
        "ready": False,
        "root": str(root),
        "codexHome": str(home),
        "configPath": str(home / "config.toml"),
        "catalogPath": str(home / "models.json"),
        "gatewayPort": gateway_port,
        "gatewayUrl": "http://127.0.0.1:{0}/v1".format(gateway_port),
        "mockAPort": mock_a.port,
        "mockBPort": mock_b.port,
        "instanceId": snapshot.instance_id,
        "version": snapshot.version,
        "generation": snapshot.generation,
        "modelCount": len(snapshot.routes),
        "trialMarker": trial_marker,
        "gatewayPid": os.getpid(),
        "eventsPath": str(events_path),
        "modelA": "model-a",
        "modelB": "model-b",
    }
    write_json(root / "status.json", status)
    server_thread = threading.Thread(target=server.run, name="lite-gateway-trial", daemon=True)
    server_thread.start()
    deadline = time.monotonic() + 15
    while not server.started and server_thread.is_alive() and time.monotonic() < deadline:
        time.sleep(0.02)
    try:
        if not server.started:
            print("ERROR gateway did not start on 127.0.0.1:{0}".format(gateway_port), flush=True)
            return 1
        status["ready"] = True
        write_json(root / "status.json", status)
        print("READY gateway={0} models={1} marker={2}".format(status["gatewayUrl"], status["modelCount"], trial_marker), flush=True)
        while server_thread.is_alive():
            server_thread.join(timeout=0.5)
    except KeyboardInterrupt:
        server.should_exit = True
        server_thread.join(timeout=5)
    finally:
        server.should_exit = True
        mock_a.stop()
        mock_b.stop()
        status["ready"] = False
        try:
            write_json(root / "status.json", status)
        except Exception:
            pass
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Lite Gateway isolated experiment helper")
    sub = parser.add_subparsers(dest="mode", required=True)
    p_self = sub.add_parser("selftest")
    p_self.add_argument("--keep", action="store_true")
    sub.add_parser("check")
    p_serve = sub.add_parser("serve")
    p_serve.add_argument("--root", required=True)
    p_serve.add_argument("--gateway-port", type=int, default=4200)
    args = parser.parse_args(argv)
    if args.mode == "selftest":
        return run_selftest(args.keep)
    if args.mode == "check":
        return run_check()
    if args.mode == "serve":
        return run_serve(args.root, args.gateway_port)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
