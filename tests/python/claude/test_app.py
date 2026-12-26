import asyncio
import json
import unittest
from pathlib import Path

import httpx
from fastapi.testclient import TestClient

from gateway.claude.app import create_app
from gateway.claude.config import GatewayConfig, ProviderConfig
from gateway.claude.secrets import MemorySecretStore


class _EventStream(httpx.AsyncByteStream):
    def __init__(self, content: bytes):
        self.content = content

    async def __aiter__(self):
        yield self.content

    async def aclose(self):
        return None


class AppTests(unittest.TestCase):
    def setUp(self):
        self.config = GatewayConfig(
            host="127.0.0.1",
            port=4100,
            secrets_backend="dpapi",
            secrets_file=Path("unused.dpapi"),
            default_anthropic_version="2023-06-01",
            models={
                "claude-test": ProviderConfig(
                    alias="claude-test",
                    upstream_model="upstream-test",
                    api_base="https://upstream.example/anthropic",
                )
            },
        )
        self.secrets = MemorySecretStore(
            master_key="local-key",
            provider_keys={"claude-test": "provider-key"},
        )

    def build_client(self, handler):
        async_client = httpx.AsyncClient(transport=httpx.MockTransport(handler))
        app = create_app(self.config, self.secrets, client=async_client)
        return TestClient(app), async_client

    def test_auth_is_required(self):
        client, async_client = self.build_client(lambda request: httpx.Response(500))
        try:
            with client:
                response = client.get("/v1/models")
            self.assertEqual(response.status_code, 401)
        finally:
            asyncio.run(async_client.aclose())

    def test_header_authentication_rejects_invalid_values(self):
        client, async_client = self.build_client(lambda request: httpx.Response(500))
        try:
            with client:
                for headers, status in (({"authorization": "Bearer local-key"}, 200),
                                        ({"x-api-key": "local-key"}, 200),
                                        ({"authorization": "Bearer  local-key"}, 401),
                                        ({"x-api-key": "local-key "}, 401),
                                        ({"x-api-key": "wrong"}, 401)):
                    with self.subTest(headers=headers):
                        self.assertEqual(client.get("/v1/models", headers=headers).status_code, status)
        finally:
            asyncio.run(async_client.aclose())

    def test_messages_rewrites_model_and_upstream_key(self):
        captured = {}

        def handler(request: httpx.Request):
            captured["body"] = json.loads(request.content)
            captured["api_key"] = request.headers["x-api-key"]
            return httpx.Response(
                200,
                json={"type": "message", "content": [{"type": "text", "text": "ok"}]},
            )

        client, async_client = self.build_client(handler)
        try:
            with client:
                response = client.post(
                    "/v1/messages",
                    headers={"authorization": "Bearer local-key"},
                    json={
                        "model": "claude-test",
                        "max_tokens": 16,
                        "messages": [{"role": "user", "content": "hello"}],
                    },
                )
            self.assertEqual(response.status_code, 200)
            self.assertEqual(captured["body"]["model"], "upstream-test")
            self.assertEqual(captured["api_key"], "provider-key")
        finally:
            asyncio.run(async_client.aclose())

    def test_stream_is_forwarded(self):
        event = b"event: message_start\ndata: {\"type\":\"message_start\"}\n\n"

        def handler(request: httpx.Request):
            return httpx.Response(
                200,
                stream=_EventStream(event),
                headers={"content-type": "text/event-stream"},
            )

        client, async_client = self.build_client(handler)
        try:
            with client:
                with client.stream(
                    "POST",
                    "/v1/messages",
                    headers={"authorization": "Bearer local-key"},
                    json={
                        "model": "claude-test",
                        "stream": True,
                        "max_tokens": 16,
                        "messages": [{"role": "user", "content": "hello"}],
                    },
                ) as response:
                    content = b"".join(response.iter_raw())
            self.assertEqual(response.status_code, 200)
            self.assertEqual(content, event)
        finally:
            asyncio.run(async_client.aclose())

    def test_count_tokens_falls_back_when_upstream_fails(self):
        client, async_client = self.build_client(lambda request: httpx.Response(404))
        try:
            with client:
                response = client.post(
                    "/v1/messages/count_tokens",
                    headers={"authorization": "Bearer local-key"},
                    json={"model": "claude-test", "messages": [{"role": "user", "content": "hello"}]},
                )
            self.assertEqual(response.status_code, 200)
            self.assertGreater(response.json()["input_tokens"], 0)
            self.assertEqual(response.json()["litellm_count_source"], "local_estimate")
        finally:
            asyncio.run(async_client.aclose())

    def test_network_error_is_mapped(self):
        def handler(request: httpx.Request):
            raise httpx.ConnectError("offline", request=request)

        client, async_client = self.build_client(handler)
        try:
            with client:
                response = client.post(
                    "/v1/messages",
                    headers={"authorization": "Bearer local-key"},
                    json={
                        "model": "claude-test",
                        "max_tokens": 16,
                        "messages": [{"role": "user", "content": "hello"}],
                    },
                )
            self.assertEqual(response.status_code, 502)
            self.assertEqual(response.json()["type"], "error")
        finally:
            asyncio.run(async_client.aclose())


if __name__ == "__main__":
    unittest.main()
