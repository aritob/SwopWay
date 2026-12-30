"""Unit and integration tests for the SwopWay Codex gateway core.

Run from the repository root with the Python 3.12 interpreter:
    python -m unittest discover -s tests/gateway -p "test_*.py" -v
All upstreams are local httpx MockTransport handlers; no external network,
real credentials, auth.json, or real Codex process is used.
"""

from __future__ import annotations

import asyncio
import gzip
import inspect
import json
import os
import socket
import sys
import time
import unittest
import zlib

import httpx
import uvicorn

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
SRC = os.path.join(ROOT, "src")
if SRC not in sys.path:
    sys.path.insert(0, SRC)

from gateway.codex.app import (  # noqa: E402
    DEFAULT_MAX_NONSTREAM_BYTES,
    DEFAULT_MAX_REQUEST_BYTES,
    create_app,
)
from gateway.codex.credentials import protect_text, unprotect_text  # noqa: E402
from gateway.codex.routing import (  # noqa: E402
    RouteConfigError,
    RouteSnapshot,
    is_gateway_target,
    normalize_base_url,
    snapshot_from_dict,
    upstream_responses_url,
)

LOCAL_TOKEN = "local-test-token-0123456789"
BASE_URL = "http://127.0.0.1:4200"
HOST = "127.0.0.1:4200"


def make_snapshot(ready=True, routes=None, credentials=None):
    doc = {
        "instanceId": "test-instance",
        "version": "0.1.0",
        "generation": 7,
        "ready": ready,
        "localToken": LOCAL_TOKEN,
        "routes": routes
        if routes is not None
        else [
            {
                "slug": "model-a",
                "providerId": "provider-a",
                "upstreamModel": "model-a",
                "baseUrl": "https://a.example.test/api/v1",
                "credentialRef": "cred-a",
                "available": True,
                "supportedReasoningEfforts": ["low", "high"],
                "defaultReasoningEffort": "low",
            },
            {
                "slug": "model-b",
                "providerId": "provider-b",
                "upstreamModel": "model-b",
                "baseUrl": "https://b.example.test/v1",
                "credentialRef": "cred-b",
                "available": True,
                "supportedReasoningEfforts": ["low", "medium", "high"],
                "defaultReasoningEffort": "medium",
            },
        ],
        "credentials": credentials
        if credentials is not None
        else {"cred-a": "fake-key-a-1234567890", "cred-b": "fake-key-b-0987654321"},
    }
    return snapshot_from_dict(doc)


def headers(token=LOCAL_TOKEN):
    return {
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
        "Host": HOST,
    }


class GatewayTestBase(unittest.IsolatedAsyncioTestCase):
    async def open_app(self, handler, *, snapshot=None, timeout=None, max_request_bytes=1024 * 1024, port=4200):
        transport = httpx.MockTransport(handler)
        upstream_client = httpx.AsyncClient(transport=transport, follow_redirects=False)
        app = create_app(
            snapshot or make_snapshot(),
            LOCAL_TOKEN,
            port=port,
            http_client=upstream_client,
            max_request_bytes=max_request_bytes,
            timeout=timeout or httpx.Timeout(connect=1.0, read=1.0, write=1.0, pool=1.0),
        )
        if port == 4200:
            client = httpx.AsyncClient(
                transport=httpx.ASGITransport(app=app),
                base_url=BASE_URL,
                follow_redirects=False,
            )
        else:
            client = None
        if client is not None:
            self.addAsyncCleanup(client.aclose)
        self.addAsyncCleanup(upstream_client.aclose)
        return client, app

    async def open_live_app(self, handler, *, snapshot=None, timeout=None):
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
        sock.close()
        _, app = await self.open_app(handler, snapshot=snapshot, timeout=timeout, port=port)
        config = uvicorn.Config(
            app,
            host="127.0.0.1",
            port=port,
            access_log=False,
            log_level="error",
            lifespan="on",
        )
        server = uvicorn.Server(config)
        server_task = asyncio.create_task(server.serve())
        for _ in range(200):
            if server.started:
                break
            if server_task.done():
                await server_task
                raise RuntimeError("live gateway server failed to start")
            await asyncio.sleep(0.01)
        else:
            raise RuntimeError("live gateway server did not start")
        base = "http://127.0.0.1:" + str(port)

        async def stop():
            server.should_exit = True
            try:
                await asyncio.wait_for(server_task, 5.0)
            except Exception:
                server_task.cancel()
        self.addAsyncCleanup(stop)
        return base, port, app


class RoutingTests(unittest.TestCase):
    def test_url_normalization_and_validation(self):
        self.assertEqual(normalize_base_url("https://API.DeepSeek.com:443/v1/"), "https://api.deepseek.com/v1")
        self.assertEqual(
            normalize_base_url("https://api.deepseek.com/"), "https://api.deepseek.com"
        )
        self.assertEqual(
            normalize_base_url("http://127.0.0.1:4200/v1/"), "http://127.0.0.1:4200/v1"
        )
        for bad in (
            "https://user:pass@example.com/v1",
            "https://example.com/v1?x=1",
            "https://example.com/v1#frag",
            "http://example.com/v1",
            "ftp://example.com/v1",
            "https://example.com/v1/../x",
            "https://example.com/v1 ",
            "https://example.com:99999/v1",
        ):
            with self.assertRaises(RouteConfigError):
                normalize_base_url(bad)
        self.assertEqual(upstream_responses_url("https://open.bigmodel.cn/api/v1/"), "https://open.bigmodel.cn/api/v1/responses")
        self.assertTrue(is_gateway_target("http://127.0.0.1:4200/v1"))
        self.assertFalse(is_gateway_target("http://127.0.0.1:4201/v1"))

    def test_snapshot_exact_routing_and_duplicates(self):
        snap = make_snapshot()
        self.assertEqual(snap.resolve("model-a").provider_id, "provider-a")
        self.assertIsNone(snap.resolve("MODEL-A"))
        self.assertIsNone(snap.resolve("model-"))
        self.assertEqual(snap.credential_for(snap.resolve("model-b")), "fake-key-b-0987654321")
        with self.assertRaises(RouteConfigError):
            make_snapshot(
                routes=[
                    {"slug": "same", "providerId": "p1", "baseUrl": "https://a.test", "credentialRef": "c1"},
                    {"slug": "Same", "providerId": "p2", "baseUrl": "https://b.test", "credentialRef": "c2"},
                ],
                credentials={"c1": "x", "c2": "y"},
            )
        with self.assertRaises(RouteConfigError):
            snapshot_from_dict(
                {
                    "instanceId": "i",
                    "version": "v",
                    "generation": 1,
                    "ready": True,
                    "routes": [
                        {"slug": "gpt-6-luna", "providerId": "p", "baseUrl": "https://a.test", "credentialRef": "c"}
                    ],
                    "credentials": {"c": "k"},
                },
                reserved_slugs=["gpt-6-luna"],
            )


class GatewayTests(GatewayTestBase):
    async def test_health_requires_auth_and_hides_when_unauthorized(self):
        seen = []

        async def handler(request):
            seen.append(request)
            return httpx.Response(200, json={"ok": True})

        client, _ = await self.open_app(handler)
        r = await client.get("/health", headers={"Host": HOST})
        self.assertEqual(r.status_code, 401)
        self.assertEqual(r.json()["error"]["code"], "invalid_token")
        r2 = await client.get("/health", headers={"Host": HOST, "Authorization": "Bearer wrong"})
        self.assertEqual(r2.status_code, 401)
        r3 = await client.get("/health", headers=headers())
        self.assertEqual(r3.status_code, 200)
        self.assertEqual(
            r3.json(),
            {"instanceId": "test-instance", "version": "0.2.0", "generation": 7, "ready": True, "modelCount": 2},
        )
        r4 = await client.get("/v1/models", headers=headers())
        self.assertEqual(r4.status_code, 200)
        self.assertEqual([m["id"] for m in r4.json()["data"]], ["model-a", "model-b"])
        self.assertEqual(seen, [])

    async def test_host_and_cross_site_guards(self):
        async def handler(request):
            raise AssertionError("upstream must not be called")

        client, _ = await self.open_app(handler)
        # httpx sets Host from the URL; override it via headers.
        r = await client.get("/health", headers={"Host": "evil.example", "Authorization": "Bearer " + LOCAL_TOKEN})
        self.assertEqual(r.status_code, 403)
        self.assertEqual(r.json()["error"]["code"], "invalid_host")
        r2 = await client.get("/health", headers={**headers(), "Origin": "https://evil.example"})
        self.assertEqual(r2.status_code, 403)
        self.assertEqual(r2.json()["error"]["code"], "cross_site_rejected")
        r3 = await client.get("/health", headers={**headers(), "Sec-Fetch-Site": "cross-site"})
        self.assertEqual(r3.status_code, 403)
        r4 = await client.get("/health", headers={**headers(), "Origin": BASE_URL, "Sec-Fetch-Site": "same-origin"})
        self.assertEqual(r4.status_code, 200)

    async def test_request_auth_validation_and_no_upstream_on_error(self):
        calls = []

        async def handler(request):
            calls.append(request)
            return httpx.Response(200, json={"id": "resp_ok"})

        client, _ = await self.open_app(handler)
        body = {"model": "model-a", "input": "hi"}
        self.assertEqual((await client.post("/v1/responses", content=json.dumps(body))).status_code, 401)
        self.assertEqual((await client.post("/v1/responses", headers=headers("wrong"), content=json.dumps(body))).status_code, 401)
        for bad_body in (
            "not json",
            "[]",
            "{}",
            json.dumps({"model": 123}),
            json.dumps({"model": "unknown-model", "input": "x"}),
            '{"model":"model-a","model":"model-b","input":"x"}',
            json.dumps({"model": "model-a", "input": "x", "previous_response_id": "resp_prev"}),
            json.dumps(
                {
                    "model": "model-a",
                    "input": [{"type": "message", "role": "user", "encrypted_content": "opaque-private-state"}],
                }
            ),
            json.dumps(
                {
                    "model": "model-a",
                    "input": [
                        {
                            "type": "message",
                            "role": "user",
                            "content": [{"type": "input_text", "text": "x", "encrypted_content": "opaque"}],
                        }
                    ],
                }
            ),
            json.dumps({"model": "model-a", "input": "x", "tools": [{"type": "web_search_preview"}]}),
            json.dumps({"model": "model-a", "input": "x", "reasoning": {"effort": "medium"}}),
        ):
            resp = await client.post("/v1/responses", headers=headers(), content=bad_body)
            self.assertEqual(resp.status_code, 400, bad_body)
            self.assertIn("error", resp.json())
            self.assertNotIn("unknown-model", resp.text)
        self.assertEqual(calls, [])

    async def test_encrypted_reasoning_item_omitted_from_forwarded_history(self):
        seen = []

        async def handler(request):
            seen.append(json.loads(request.content))
            return httpx.Response(200, json={"id": "resp_clean"})

        client, _ = await self.open_app(handler)
        payload = {
            "model": "model-b",
            "input": [
                {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "first"}]},
                {
                    "type": "reasoning",
                    "id": "rs_1",
                    "summary": [],
                    "content": [{"type": "reasoning_text", "text": "private reasoning"}],
                    "encrypted_content": "opaque-private-state",
                },
                {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "answer"}]},
                {"type": "function_call", "call_id": "call_1", "name": "lookup", "arguments": "{}"},
                {"type": "function_call_output", "call_id": "call_1", "output": "ok"},
                {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "next"}]},
            ],
        }
        resp = await client.post("/v1/responses", headers=headers(), json=payload)
        self.assertEqual(resp.status_code, 200)
        self.assertEqual(len(seen), 1)
        forwarded = seen[0]
        self.assertEqual(forwarded["model"], "model-b")
        self.assertEqual(
            [item.get("type") for item in forwarded["input"]],
            ["message", "message", "function_call", "function_call_output", "message"],
        )
        self.assertNotIn("opaque-private-state", json.dumps(forwarded))
        self.assertNotIn("private reasoning", json.dumps(forwarded))
        self.assertEqual(forwarded["input"][2]["call_id"], forwarded["input"][3]["call_id"])

    async def test_missing_credential_and_unavailable_model_have_no_upstream(self):
        calls = []

        async def handler(request):
            calls.append(request)
            return httpx.Response(200, json={})

        snap = make_snapshot(
            routes=[
                {"slug": "no-key", "providerId": "p", "baseUrl": "https://a.test", "credentialRef": "missing"},
                {"slug": "down", "providerId": "p", "baseUrl": "https://a.test", "credentialRef": "c", "available": False},
            ],
            credentials={"c": "fake"},
        )
        client, _ = await self.open_app(handler, snapshot=snap)
        r1 = await client.post("/v1/responses", headers=headers(), json={"model": "no-key", "input": "x"})
        self.assertEqual(r1.status_code, 503)
        self.assertEqual(r1.json()["error"]["code"], "credential_unavailable")
        r2 = await client.post("/v1/responses", headers=headers(), json={"model": "down", "input": "x"})
        self.assertEqual(r2.status_code, 503)
        self.assertEqual(r2.json()["error"]["code"], "model_unavailable")
        self.assertEqual(calls, [])

    async def test_headers_rebuilt_and_no_redirect_or_extra_headers(self):
        seen = []

        async def handler(request):
            seen.append(request)
            return httpx.Response(200, json={"id": "resp_1", "output": []})

        client, _ = await self.open_app(handler)
        payload = {
            "model": "model-a",
            "input": "hello",
            "instructions": "be brief",
            "tools": [{"type": "function", "name": "lookup", "parameters": {}}],
            "tool_choice": "auto",
            "reasoning": {"effort": "high"},
            "stream": False,
        }
        r = await client.post(
            "/v1/responses",
            headers={
                **headers(),
                "Cookie": "session=should-not-leak",
                "X-Custom": "should-not-leak",
                "OpenAI-Beta": "should-not-leak",
            },
            json=payload,
        )
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json()["id"], "resp_1")
        self.assertEqual(len(seen), 1)
        req = seen[0]
        self.assertEqual(str(req.url), "https://a.example.test/api/v1/responses")
        self.assertEqual(req.headers.get("authorization"), "Bearer fake-key-a-1234567890")
        self.assertEqual(req.headers.get("content-type"), "application/json")
        self.assertEqual(req.headers.get("accept"), "application/json")
        for forbidden in ("cookie", "x-custom", "openai-beta"):
            self.assertNotIn(forbidden, req.headers)
        self.assertNotIn(LOCAL_TOKEN, req.headers.get("authorization", ""))
        forwarded = json.loads(req.content.decode("utf-8"))
        for key in ("model", "input", "instructions", "tools", "tool_choice", "reasoning", "stream"):
            self.assertEqual(forwarded[key], payload[key])

        # Redirect responses are never followed and expose no upstream content.
        redirect_calls = []

        async def redirect_handler(request):
            redirect_calls.append(request)
            return httpx.Response(302, headers={"Location": "https://evil.example/steal"})

        client2, _ = await self.open_app(redirect_handler)
        r2 = await client2.post("/v1/responses", headers=headers(), json={"model": "model-a", "input": "x"})
        self.assertEqual(r2.status_code, 502)
        self.assertEqual(r2.json()["error"]["code"], "upstream_redirect_rejected")
        self.assertEqual(len(redirect_calls), 1)

    async def test_gzip_and_deflate_bounded_decode_and_size_limit(self):
        received = []

        async def handler(request):
            received.append(json.loads(request.content.decode("utf-8")))
            return httpx.Response(200, json={"ok": True})

        client, _ = await self.open_app(handler, max_request_bytes=4096)
        payload = {"model": "model-a", "input": "hello compressed"}
        raw = json.dumps(payload).encode("utf-8")
        r1 = await client.post(
            "/v1/responses",
            headers={**headers(), "Content-Encoding": "gzip"},
            content=gzip.compress(raw),
        )
        self.assertEqual(r1.status_code, 200)
        self.assertEqual(received[-1], payload)
        r2 = await client.post(
            "/v1/responses",
            headers={**headers(), "Content-Encoding": "deflate"},
            content=zlib.compress(raw),
        )
        self.assertEqual(r2.status_code, 200)
        self.assertEqual(received[-1], payload)
        r3 = await client.post(
            "/v1/responses",
            headers={**headers(), "Content-Encoding": "br"},
            content=b"x",
        )
        self.assertEqual(r3.status_code, 415)
        huge = {"model": "model-a", "input": "x" * 9000}
        r4 = await client.post(
            "/v1/responses",
            headers={**headers(), "Content-Encoding": "gzip"},
            content=gzip.compress(json.dumps(huge).encode("utf-8")),
        )
        self.assertEqual(r4.status_code, 413)
        self.assertEqual(len(received), 2)

    async def test_upstream_errors_redacted_with_429_retry_after(self):
        secret = "upstream-secret-body-should-not-leak"
        upstream_key = "fake-key-a-1234567890"

        async def handler(request):
            return httpx.Response(
                429,
                headers={"Retry-After": "7", "Content-Type": "application/json"},
                json={"error": {"message": secret, "key": upstream_key}},
            )

        client, _ = await self.open_app(handler)
        r = await client.post("/v1/responses", headers=headers(), json={"model": "model-a", "input": "x"})
        self.assertEqual(r.status_code, 429)
        self.assertEqual(r.headers.get("retry-after"), "7")
        self.assertNotIn(secret, r.text)
        self.assertNotIn(upstream_key, r.text)
        self.assertNotIn(LOCAL_TOKEN, r.text)
        self.assertEqual(r.json()["error"]["code"], "upstream_429")

    async def test_streaming_first_chunk_prompt_and_headers_sanitized(self):
        release_second = asyncio.Event()
        events_sent = []

        async def stream_body():
            comp = zlib.compressobj(wbits=zlib.MAX_WBITS | 16)
            first = comp.compress(b'data: {"type":"response.created"}\n\n') + comp.flush(zlib.Z_SYNC_FLUSH)
            yield first
            events_sent.append("first")
            await release_second.wait()
            rest = comp.compress(
                b'data: {"type":"response.output_text.delta","delta":"hi"}\n\n'
                b'data: {"type":"response.completed"}\n\n'
            ) + comp.flush(zlib.Z_FINISH)
            yield rest

        async def handler(request):
            return httpx.Response(
                200,
                headers={"Content-Type": "text/event-stream; charset=utf-8", "Content-Encoding": "gzip"},
                content=stream_body(),
            )

        base, port, app = await self.open_live_app(handler)
        live_headers = {
            "Authorization": "Bearer " + LOCAL_TOKEN,
            "Content-Type": "application/json",
            "Accept": "text/event-stream",
        }
        async with httpx.AsyncClient(base_url=base, follow_redirects=False, trust_env=False) as client:
            async with client.stream(
                "POST",
                "/v1/responses",
                headers=live_headers,
                json={"model": "model-a", "input": "stream", "stream": True},
            ) as resp:
                self.assertEqual(resp.status_code, 200)
                self.assertEqual(resp.headers.get("content-type", "").split(";")[0], "text/event-stream")
                self.assertIsNone(resp.headers.get("content-encoding"))
                self.assertIsNone(resp.headers.get("content-length"))
                it = resp.aiter_raw().__aiter__()
                first = await asyncio.wait_for(it.__anext__(), timeout=2.0)
                # First chunk arrived while the upstream is still blocked.
                self.assertFalse(release_second.is_set())
                self.assertIn(b"response.created", first)
                release_second.set()
                chunks = [first]
                async for chunk in it:
                    chunks.append(chunk)
        combined = b"".join(chunks)
        self.assertIn(b"response.completed", combined)
        self.assertEqual(events_sent, ["first"])

    async def test_stream_timeout_or_break_does_not_fabricate_completion(self):
        class BreakError(httpx.ReadError):
            pass

        async def handler(request):
            async def broken():
                yield b'data: {"type":"response.created"}\n\n'
                raise BreakError("upstream broke", request=request)

            return httpx.Response(200, headers={"Content-Type": "text/event-stream"}, content=broken())

        client, _ = await self.open_app(handler)
        async with client.stream(
            "POST",
            "/v1/responses",
            headers={**headers(), "Accept": "text/event-stream"},
            json={"model": "model-a", "input": "stream", "stream": True},
        ) as resp:
            self.assertEqual(resp.status_code, 200)
            chunks = [c async for c in resp.aiter_raw()]
        combined = b"".join(chunks)
        self.assertIn(b"response.created", combined)
        self.assertNotIn(b"response.completed", combined)

        async def timeout_handler(request):
            async def slow():
                yield b'data: {"type":"response.created"}\n\n'
                raise httpx.ReadTimeout("upstream idle timeout", request=request)

            return httpx.Response(200, headers={"Content-Type": "text/event-stream"}, content=slow())

        client2, _ = await self.open_app(
            timeout_handler,
            timeout=httpx.Timeout(connect=1.0, read=0.15, write=1.0, pool=1.0),
        )
        async with client2.stream(
            "POST",
            "/v1/responses",
            headers={**headers(), "Accept": "text/event-stream"},
            json={"model": "model-a", "input": "stream", "stream": True},
        ) as resp:
            chunks = [c async for c in resp.aiter_raw()]
        combined = b"".join(chunks)
        self.assertNotIn(b"response.completed", combined)

        async def pre_timeout(request):
            raise httpx.ReadTimeout("upstream connect timeout", request=request)

        client3, _ = await self.open_app(
            pre_timeout,
            timeout=httpx.Timeout(connect=1.0, read=0.05, write=1.0, pool=1.0),
        )
        r = await client3.post("/v1/responses", headers=headers(), json={"model": "model-a", "input": "x"})
        self.assertEqual(r.status_code, 504)
        self.assertEqual(r.json()["error"]["code"], "upstream_timeout")

    async def test_concurrent_model_isolation_and_tool_history_preserved(self):
        seen = []

        async def handler(request):
            body = json.loads(request.content.decode("utf-8"))
            seen.append((request.url.host, request.headers.get("authorization"), body))
            await asyncio.sleep(0.02 if body["model"] == "model-a" else 0.01)
            return httpx.Response(200, json={"id": "resp-" + body["model"], "echo_model": body["model"]})

        client, _ = await self.open_app(handler)
        history = [
            {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "run tool"}]},
            {"type": "function_call", "call_id": "call_1", "name": "lookup", "arguments": "{}"},
            {"type": "function_call_output", "call_id": "call_1", "output": "result-1"},
            {
                "type": "custom_tool_call",
                "call_id": "call_2",
                "name": "edit",
                "input": "patch",
            },
            {"type": "custom_tool_call_output", "call_id": "call_2", "output": "applied"},
        ]
        req_a = client.post(
            "/v1/responses",
            headers=headers(),
            json={"model": "model-a", "input": history, "tools": [{"type": "function", "name": "lookup", "parameters": {}}, {"type": "custom", "name": "edit"}]},
        )
        req_b = client.post(
            "/v1/responses",
            headers=headers(),
            json={"model": "model-b", "input": history, "reasoning": {"effort": "medium"}},
        )
        ra, rb = await asyncio.gather(req_a, req_b)
        self.assertEqual(ra.status_code, 200)
        self.assertEqual(rb.status_code, 200)
        self.assertEqual(ra.json()["echo_model"], "model-a")
        self.assertEqual(rb.json()["echo_model"], "model-b")
        a = [x for x in seen if x[2]["model"] == "model-a"]
        b = [x for x in seen if x[2]["model"] == "model-b"]
        self.assertEqual(len(a), 1)
        self.assertEqual(len(b), 1)
        self.assertEqual(a[0][0], "a.example.test")
        self.assertEqual(a[0][1], "Bearer fake-key-a-1234567890")
        self.assertEqual(b[0][0], "b.example.test")
        self.assertEqual(b[0][1], "Bearer fake-key-b-0987654321")
        self.assertEqual(a[0][2]["input"], history)
        self.assertEqual(b[0][2]["input"], history)
        # Tool pairing fields survive unchanged.
        calls = [i.get("call_id") for i in a[0][2]["input"] if "call_id" in i]
        self.assertEqual(calls, ["call_1", "call_1", "call_2", "call_2"])

    async def test_unknown_paths_are_structured_and_no_docs(self):
        async def handler(request):
            raise AssertionError("upstream must not be called")

        client, _ = await self.open_app(handler)
        for path in ("/docs", "/openapi.json", "/redoc", "/v1/chat/completions"):
            r = await client.get(path, headers=headers())
            self.assertEqual(r.status_code, 404, path)
            self.assertEqual(r.json()["error"]["code"], "not_found")
            self.assertNotIn("openapi", r.text.lower())

    async def test_default_limits_and_large_request_above_16mb(self):
        expected_limit = 128 * 1024 * 1024
        self.assertEqual(DEFAULT_MAX_REQUEST_BYTES, expected_limit)
        self.assertEqual(DEFAULT_MAX_NONSTREAM_BYTES, expected_limit)

        sig = inspect.signature(create_app)
        self.assertEqual(sig.parameters["max_request_bytes"].default, expected_limit)
        self.assertEqual(sig.parameters["max_nonstream_bytes"].default, expected_limit)

        seen_sizes = []

        async def handler(request):
            seen_sizes.append(len(request.content))
            return httpx.Response(200, json={"id": "resp-large", "status": "completed"})

        transport = httpx.MockTransport(handler)
        upstream_client = httpx.AsyncClient(transport=transport, follow_redirects=False)
        self.addAsyncCleanup(upstream_client.aclose)
        default_app = create_app(
            make_snapshot(),
            LOCAL_TOKEN,
            http_client=upstream_client,
        )
        self.assertEqual(default_app.state.timeout.connect, 10.0)
        self.assertEqual(default_app.state.timeout.read, 120.0)
        self.assertEqual(default_app.state.timeout.write, 120.0)
        self.assertEqual(default_app.state.timeout.pool, 10.0)

        client = httpx.AsyncClient(
            transport=httpx.ASGITransport(app=default_app),
            base_url=BASE_URL,
            follow_redirects=False,
        )
        self.addAsyncCleanup(client.aclose)

        payload_bytes = json.dumps(
            {"model": "model-a", "input": "x" * (17 * 1024 * 1024)},
            separators=(",", ":"),
        ).encode("utf-8")
        self.assertGreater(len(payload_bytes), 16 * 1024 * 1024)
        resp = await client.post(
            "/v1/responses",
            headers={**headers(), "Content-Type": "application/json"},
            content=payload_bytes,
        )
        self.assertEqual(resp.status_code, 200)
        self.assertEqual(resp.json()["id"], "resp-large")
        self.assertEqual(len(seen_sizes), 1)
        self.assertGreater(seen_sizes[0], 16 * 1024 * 1024)
        self.assertEqual(seen_sizes[0], len(payload_bytes))


class CredentialTests(unittest.TestCase):
    def test_dpapi_roundtrip_uses_test_only_dummy_secret(self):
        if sys.platform != "win32":
            self.skipTest("Windows only")
        dummy = "unit-test-dummy-secret-value"
        token = protect_text(dummy)
        self.assertNotIn(dummy, token)
        self.assertEqual(unprotect_text(token), dummy)
        with self.assertRaises(Exception):
            unprotect_text("not-base64!!")


if __name__ == "__main__":
    unittest.main()
