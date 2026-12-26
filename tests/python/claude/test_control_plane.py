import asyncio
import json
import os
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from pathlib import Path

import httpx
from fastapi.testclient import TestClient
from starlette.requests import Request

from gateway.claude.app import create_app
from gateway.claude.config import GatewayConfig, ProviderConfig
from gateway.claude.runner import write_runtime
from gateway.claude.secrets import MemorySecretStore
from gateway.common.dpapi import unprotect_text


def fixture(alias="old", master="old-master", key="old-provider", port=4100):
    config = GatewayConfig("127.0.0.1", port, "dpapi", Path("unused"),
                           "2023-06-01", {alias: ProviderConfig(alias, alias + "-upstream",
                                                                "https://fixture.example")})
    return config, MemorySecretStore(master, {alias: key})


class ControlPlaneTests(unittest.TestCase):
    def setUp(self):
        self.old = fixture()
        self.new = fixture("new", "new-master", "new-provider")
        self.requests = []

        def upstream(request):
            self.requests.append(request)
            return httpx.Response(200, json={"ok": True})

        self.upstream = httpx.AsyncClient(transport=httpx.MockTransport(upstream))

    def tearDown(self):
        asyncio.run(self.upstream.aclose())

    def build(self, **kwargs):
        return create_app(*self.old, client=self.upstream, **kwargs)

    def test_auth_and_unconfigured_control(self):
        paths = [("GET", "/control/status"), ("POST", "/control/reload"),
                 ("POST", "/control/shutdown")]
        with TestClient(self.build()) as client:
            for method, path in paths:
                self.assertEqual(client.request(method, path).status_code, 404)
        with TestClient(self.build(control_token="control")) as client:
            for method, path in paths:
                for header in ({}, {"authorization": "Bearer incorrect"},
                               {"authorization": "Bearer old-master"}, {"x-api-key": "control"}):
                    self.assertEqual(client.request(method, path, headers=header).status_code, 401)
            auth = {"authorization": "Bearer control"}
            status = client.get("/control/status", headers=auth).json()
            self.assertEqual((status["generation"], status["models"], status["available"],
                              status["unavailable"], status["activeRequests"]), (1, 1, 1, 0, 0))
            self.assertEqual(client.post("/control/reload", headers=auth).status_code, 503)
            self.assertEqual(client.post("/control/shutdown", headers=auth).status_code, 503)
        with self.assertRaises(ValueError):
            self.build(control_token="old-master")

    def test_reload_new_credentials_and_shutdown(self):
        stopped = []
        app = self.build(control_token="control", reload_callback=lambda: self.new,
                         shutdown_callback=lambda: stopped.append(True), instance_id="fixture-instance")
        with TestClient(app) as client:
            auth = {"authorization": "Bearer control"}
            old_auth = {"x-api-key": "old-master"}
            new_auth = {"x-api-key": "new-master"}
            self.assertEqual(client.get("/v1/models", headers=old_auth).status_code, 200)
            result = client.post("/control/reload", headers=auth)
            self.assertEqual(result.status_code, 200)
            self.assertEqual((result.json()["generation"], result.json()["instanceId"]), (2, "fixture-instance"))
            self.assertEqual(client.get("/v1/models", headers=old_auth).status_code, 401)
            self.assertEqual(client.get("/v1/models", headers=new_auth).json()["data"][0]["id"], "new")
            self.assertEqual(client.get("/health/readiness").json()["available"], 1)
            response = client.post("/v1/messages", headers=new_auth,
                                   json={"model": "new", "messages": []})
            self.assertEqual(response.status_code, 200)
            self.assertEqual(self.requests[-1].headers["x-api-key"], "new-provider")
            self.assertEqual(json.loads(self.requests[-1].content)["model"], "new-upstream")
            self.assertEqual(client.post("/control/shutdown", headers=auth).json(),
                             {"ok": True, "stopping": True})
        self.assertEqual(stopped, [True])

    def test_rejected_reload_keeps_previous_snapshot(self):
        callbacks = [lambda: (_ for _ in ()).throw(ValueError("fictional secret detail")),
                     lambda: (self.new[0], MemorySecretStore("new-master", {})),
                     lambda: fixture("new", "control", "provider"),
                     lambda: (replace(self.new[0], port=9999), self.new[1])]
        for callback, status in zip(callbacks, (400, 400, 400, 409)):
            with self.subTest(status=status):
                app = self.build(control_token="control", reload_callback=callback)
                before = app.state.snapshot
                with TestClient(app) as client:
                    result = client.post("/control/reload", headers={"authorization": "Bearer control"})
                    self.assertEqual(result.status_code, status)
                    self.assertNotIn("fictional secret detail", result.text)
                    self.assertIs(app.state.snapshot, before)
                    self.assertEqual(client.get("/v1/models", headers={"x-api-key": "old-master"}).status_code, 200)
                    self.assertEqual(client.get("/control/status", headers={"authorization": "Bearer control"}).json()["generation"], 1)

    def test_request_and_nonstream_limits(self):
        app = self.build(control_token="control", max_request_bytes=30, max_nonstream_bytes=3)
        with TestClient(app) as client:
            for path in ("/v1/messages", "/v1/messages/count_tokens"):
                r = client.post(path, headers={"x-api-key": "old-master"}, content=b"x" * 31)
                self.assertEqual((r.status_code, r.json()["error"]["type"]), (413, "request_too_large"))
                r = client.post(path, headers={"x-api-key": "old-master"}, json={"model": "old"})
                self.assertEqual((r.status_code, r.json()["error"]["type"]), (502, "upstream_response_too_large"))
            self.assertEqual(client.get("/control/status", headers={"authorization": "Bearer control"}).json()["activeRequests"], 0)

    def test_chunked_request_limit_without_content_length(self):
        async def exercise():
            app = self.build(max_request_bytes=10)
            chunks = iter([b"123456", b"123456"])
            async def receive():
                return {"type": "http.request", "body": next(chunks), "more_body": True}
            request = Request({"type": "http", "app": app, "method": "POST", "scheme": "http",
                               "path": "/v1/messages", "query_string": b"",
                               "headers": [(b"x-api-key", b"old-master")], "server": ("127.0.0.1", 4100)}, receive)
            route = next(r.endpoint for r in app.routes if r.path == "/v1/messages")
            response = await route(request)
            self.assertEqual(response.status_code, 413)
            self.assertEqual(json.loads(response.body)["error"]["type"], "request_too_large")
            self.assertEqual(app.state.active_requests, 0)
        asyncio.run(exercise())

    def test_oversized_upstream_is_closed_even_for_error_responses(self):
        class Stream(httpx.AsyncByteStream):
            closed = False
            async def __aiter__(self):
                yield b"1234"
                yield b"5678"
            async def aclose(self):
                self.closed = True
        streams = []
        def upstream(request):
            stream = Stream()
            streams.append(stream)
            return httpx.Response(500, stream=stream)
        client = httpx.AsyncClient(transport=httpx.MockTransport(upstream))
        app = create_app(*self.old, client=client, max_nonstream_bytes=6)
        try:
            with TestClient(app) as web:
                result = web.post("/v1/messages", headers={"x-api-key": "old-master"},
                                  json={"model": "old", "stream": True})
                self.assertEqual((result.status_code, result.json()["error"]["type"]),
                                 (502, "upstream_response_too_large"))
                self.assertEqual(app.state.active_requests, 0)
            self.assertTrue(streams[0].closed)
        finally:
            asyncio.run(client.aclose())

    def test_reload_does_not_block_requests(self):
        started, release = threading.Event(), threading.Event()
        def slow_reload():
            started.set()
            if not release.wait(5):
                raise TimeoutError()
            return self.new
        app = self.build(control_token="control", reload_callback=slow_reload)
        with TestClient(app) as client, ThreadPoolExecutor(max_workers=2) as executor:
            reload_job = executor.submit(client.post, "/control/reload",
                                         headers={"authorization": "Bearer control"})
            try:
                self.assertTrue(started.wait(3))
                health_job = executor.submit(client.get, "/health/readiness")
                self.assertEqual(health_job.result(timeout=2).status_code, 200)
            finally:
                release.set()
            self.assertEqual(reload_job.result(timeout=3).status_code, 200)

    def test_stream_uses_snapshot_during_reload(self):
        class Stream(httpx.AsyncByteStream):
            async def __aiter__(self):
                yield b"event: first\n\n"
                yield b"event: done\n\n"

            async def aclose(self):
                pass

        async def exercise():
            captured = []
            async def upstream(request):
                captured.append((request.headers["x-api-key"], json.loads(request.content)["model"]))
                return httpx.Response(200, stream=Stream())

            client = httpx.AsyncClient(transport=httpx.MockTransport(upstream))
            app = create_app(*self.old, client=client, control_token="control", reload_callback=lambda: self.new)
            app.state.client = client
            routes = {r.path: r.endpoint for r in app.routes}
            body = json.dumps({"model": "old", "stream": True}).encode()
            sent = False
            async def receive():
                nonlocal sent
                if not sent:
                    sent = True
                    return {"type": "http.request", "body": body, "more_body": False}
                return {"type": "http.disconnect"}
            def request(path, headers, method="POST"):
                return Request({"type": "http", "app": app, "method": method, "scheme": "http", "path": path,
                                "query_string": b"", "headers": headers, "server": ("127.0.0.1", 4100)}, receive)
            response = await routes["/v1/messages"](request("/v1/messages", [(b"x-api-key", b"old-master")]))
            self.assertEqual(app.state.active_requests, 1)
            iterator = response.body_iterator.__aiter__()
            first = await anext(iterator)
            reloaded = await routes["/control/reload"](request("/control/reload", [(b"authorization", b"Bearer control")]))
            self.assertEqual(reloaded["generation"], 2)
            chunks = [first] + [chunk async for chunk in iterator]
            self.assertEqual(chunks, [b"event: first\n\n", b"event: done\n\n"])
            self.assertEqual(captured, [("old-provider", "old-upstream")])
            self.assertEqual(app.state.active_requests, 0)
            await client.aclose()
        asyncio.run(exercise())

    def test_stream_disconnect_before_body_releases_resources(self):
        class Stream(httpx.AsyncByteStream):
            closed = False
            async def __aiter__(self):
                yield b"fixture"
            async def aclose(self):
                self.closed = True

        async def exercise():
            stream = Stream()
            client = httpx.AsyncClient(transport=httpx.MockTransport(lambda request: httpx.Response(200, stream=stream)))
            app = create_app(*self.old, client=client)
            app.state.client = client
            route = next(r.endpoint for r in app.routes if r.path == "/v1/messages")
            body = json.dumps({"model": "old", "stream": True}).encode()
            async def receive():
                return {"type": "http.request", "body": body, "more_body": False}
            request = Request({"type": "http", "app": app, "method": "POST", "scheme": "http",
                               "path": "/v1/messages", "query_string": b"", "asgi": {"spec_version": "2.4"},
                               "headers": [(b"x-api-key", b"old-master")], "server": ("127.0.0.1", 4100)}, receive)
            response = await route(request)
            async def disconnected(message):
                raise OSError("fixture disconnect")
            with self.assertRaises(Exception):
                await response(request.scope, receive, disconnected)
            self.assertEqual(app.state.active_requests, 0)
            self.assertTrue(stream.closed)
            await client.aclose()
        asyncio.run(exercise())

    @unittest.skipUnless(os.name == "nt", "DPAPI requires Windows")
    def test_runtime_protects_control_token(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "runtime.json"
            write_runtime(path, 14100, Path(directory) / "fixture.yaml",
                          instance_id="fixture-instance", control_token="fixture-control-token")
            raw = path.read_text(encoding="utf-8")
            doc = json.loads(raw)
            self.assertNotIn("fixture-control-token", raw)
            self.assertEqual(unprotect_text(doc["controlTokenDpapi"]), "fixture-control-token")
            self.assertEqual(doc["instanceId"], "fixture-instance")


if __name__ == "__main__":
    unittest.main()
