from __future__ import annotations

import copy
import hmac
import json
import logging
import math
import threading
import time
import uuid
from contextlib import asynccontextmanager
from dataclasses import dataclass, field, replace
from types import MappingProxyType
from typing import Any, AsyncIterator, Callable, Iterable, Mapping

import httpx
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, Response, StreamingResponse
from starlette.concurrency import run_in_threadpool

from .config import GatewayConfig, ProviderConfig
from .secrets import MemorySecretStore, ProviderBindingError, SecretError, SecretStore, validate_master_key
from .toolgap import fix_messages


LOGGER = logging.getLogger("thin_gateway")
DEFAULT_MAX_REQUEST_BYTES = 128 * 1024 * 1024
DEFAULT_MAX_NONSTREAM_BYTES = 128 * 1024 * 1024


@dataclass(frozen=True)
class RuntimeSnapshot:
    config: GatewayConfig
    secrets: SecretStore = field(repr=False)
    available: Mapping[str, str] = field(repr=False)
    missing: int
    generation: int
    instance_id: str


def _build_snapshot(config: GatewayConfig, secrets: SecretStore, *, generation: int,
                    instance_id: str) -> RuntimeSnapshot:
    config = replace(config, models=MappingProxyType(dict(config.models)))
    available = {}
    for name in config.model_aliases:
        try:
            available[name] = secrets.get_provider_key(name, config.provider(name).api_base)
        except ProviderBindingError:
            continue
    master = validate_master_key(secrets.get_master_key())
    keys = MappingProxyType(available)
    frozen_secrets = MemorySecretStore(master, keys)
    return RuntimeSnapshot(config, frozen_secrets, keys, len(config.models) - len(keys),
                           generation, instance_id)


class _PayloadTooLargeError(Exception):
    pass


async def _read_bounded_body(request: Request, max_bytes: int) -> bytes:
    try:
        declared = int(request.headers.get("content-length", ""))
        if declared > max_bytes:
            raise _PayloadTooLargeError()
    except ValueError:
        pass
    data = bytearray()
    async for chunk in request.stream():
        if len(data) + len(chunk) > max_bytes:
            raise _PayloadTooLargeError()
        data.extend(chunk)
    return bytes(data)


async def _read_bounded_response(response: httpx.Response, max_bytes: int) -> bytes:
    data = bytearray()
    async for chunk in response.aiter_bytes():
        if len(data) + len(chunk) > max_bytes:
            raise _PayloadTooLargeError()
        data.extend(chunk)
    return bytes(data)

_SAFE_RESPONSE_HEADERS = {
    "anthropic-request-id",
    "cache-control",
    "content-type",
    "request-id",
    "retry-after",
    "x-request-id",
}


def _error_response(status_code: int, error_type: str, message: str) -> JSONResponse:
    return JSONResponse(
        status_code=status_code,
        content={"type": "error", "error": {"type": error_type, "message": message}},
    )


def _request_token(request: Request) -> str | None:
    authorization = request.headers.get("authorization", "")
    if authorization.lower().startswith("bearer "):
        token = authorization[7:]
        if token:
            return token
    token = request.headers.get("x-api-key", "")
    return token or None


def _authorized(request: Request, master_key: str) -> bool:
    token = _request_token(request)
    try:
        validate_master_key(token)
        validate_master_key(master_key)
        return hmac.compare_digest(token, master_key)
    except SecretError:
        return False


def _upstream_headers(request: Request, config: GatewayConfig, api_key: str) -> dict[str, str]:
    anthropic_version = request.headers.get("anthropic-version") or config.default_anthropic_version
    headers = {
        "accept-encoding": "identity",
        "anthropic-version": anthropic_version,
        "content-type": "application/json",
        "user-agent": "swopway-claude/3.0",
        "x-api-key": api_key,
    }
    for header in ("anthropic-beta", "anthropic-dangerous-direct-browser-access"):
        value = request.headers.get(header)
        if value:
            headers[header] = value
    return headers


def _safe_response_headers(headers: Iterable[tuple[str, str]]) -> dict[str, str]:
    output: dict[str, str] = {}
    for name, value in headers:
        if name.lower() in _SAFE_RESPONSE_HEADERS:
            output[name] = value
    return output


def _prepare_payload(
    body: dict[str, Any],
    provider: ProviderConfig,
) -> tuple[dict[str, Any], bool]:
    payload = copy.deepcopy(body)
    payload["model"] = provider.upstream_model
    changed = False
    messages = payload.get("messages")
    if isinstance(messages, list) and messages:
        fixed, changed = fix_messages(messages)
        if changed:
            payload["messages"] = fixed
    return payload, changed


def _estimate_input_tokens(payload: dict[str, Any]) -> int:
    relevant = {
        key: payload.get(key)
        for key in ("system", "messages", "tools")
        if payload.get(key) is not None
    }
    serialized = json.dumps(relevant, ensure_ascii=False, separators=(",", ":"))
    return max(1, math.ceil(len(serialized) / 4))


def create_app(
    config: GatewayConfig,
    secrets: SecretStore,
    *,
    client: httpx.AsyncClient | None = None,
    control_token: str | None = None,
    reload_callback: Callable[[], tuple[GatewayConfig, SecretStore]] | None = None,
    shutdown_callback: Callable[[], None] | None = None,
    instance_id: str | None = None,
    max_request_bytes: int = DEFAULT_MAX_REQUEST_BYTES,
    max_nonstream_bytes: int = DEFAULT_MAX_NONSTREAM_BYTES,
) -> FastAPI:
    owns_client = client is None

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        app.state.client = client or httpx.AsyncClient(
            timeout=httpx.Timeout(300.0, connect=10.0),
            limits=httpx.Limits(max_connections=40, max_keepalive_connections=20),
            follow_redirects=False,
        )
        yield
        if owns_client:
            await app.state.client.aclose()

    app = FastAPI(
        title="SwopWay Claude Gateway",
        version="0.1.0",
        lifespan=lifespan,
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
    )
    app.state.config = config
    app.state.secrets = secrets
    app.state.snapshot = _build_snapshot(config, secrets, generation=1, instance_id=instance_id or uuid.uuid4().hex)
    if control_token and hmac.compare_digest(control_token.encode("utf-8"),
                                              app.state.snapshot.secrets.get_master_key().encode("utf-8")):
        raise ValueError("control token must differ from business master key")
    app.state.control_token = control_token
    app.state.reload_callback = reload_callback
    app.state.shutdown_callback = shutdown_callback
    app.state.control_lock = threading.Lock()
    app.state.active_lock = threading.Lock()
    app.state.active_requests = 0

    def active_delta(delta: int) -> None:
        with app.state.active_lock:
            app.state.active_requests += delta

    async def tracked(handler, request: Request):
        active_delta(1)
        handed_off = False
        try:
            response = await handler(request)
            if isinstance(response, StreamingResponse):
                iterator = response.body_iterator
                finished = False

                def finish():
                    nonlocal finished
                    if not finished:
                        finished = True
                        active_delta(-1)

                async def counted():
                    try:
                        async for chunk in iterator:
                            yield chunk
                    finally:
                        finish()

                class TrackedResponse(StreamingResponse):
                    async def __call__(self, scope, receive, send):
                        try:
                            await super().__call__(scope, receive, send)
                        finally:
                            try:
                                await response.upstream_close()
                            finally:
                                finish()

                wrapped = TrackedResponse(counted(), status_code=response.status_code,
                                          background=response.background)
                wrapped.raw_headers = response.raw_headers
                handed_off = True
                return wrapped
            return response
        finally:
            if not handed_off:
                active_delta(-1)

    def control_auth(request: Request):
        if not app.state.control_token:
            return _error_response(404, "not_found", "control endpoint unavailable")
        scheme, _, token = request.headers.get("authorization", "").partition(" ")
        if (scheme.lower() != "bearer" or not token
                or not hmac.compare_digest(token.encode("utf-8"), app.state.control_token.encode("utf-8"))):
            return _error_response(401, "authentication_error", "invalid control token")
        return None

    def control_status(snap: RuntimeSnapshot) -> dict:
        return {"ok": True, "gateway": "thin", "instanceId": snap.instance_id,
                "generation": snap.generation, "status": "degraded" if snap.missing else "healthy",
                "models": len(snap.config.models), "available": len(snap.available),
                "unavailable": snap.missing}

    @app.get("/control/status")
    async def status(request: Request):
        denied = control_auth(request)
        if denied is not None:
            return denied
        with app.state.active_lock:
            count = app.state.active_requests
        return {**control_status(app.state.snapshot), "activeRequests": count}

    @app.post("/control/reload")
    async def reload(request: Request):
        denied = control_auth(request)
        if denied is not None:
            return denied
        if app.state.reload_callback is None:
            return _error_response(503, "reload_unavailable", "reload unavailable")
        def perform_reload():
            with app.state.control_lock:
                old = app.state.snapshot
                try:
                    new_config, new_secrets = app.state.reload_callback()
                    candidate = _build_snapshot(new_config, new_secrets, generation=old.generation + 1,
                                                instance_id=old.instance_id)
                    if not candidate.available:
                        return _error_response(400, "reload_rejected", "no usable provider key configured")
                    if hmac.compare_digest(app.state.control_token.encode("utf-8"),
                                           candidate.secrets.get_master_key().encode("utf-8")):
                        return _error_response(400, "reload_rejected", "control token conflicts with business key")
                    if new_config.port != old.config.port:
                        return _error_response(409, "port_changed", "restart required for port change")
                    app.state.snapshot = candidate
                    app.state.config = new_config
                    app.state.secrets = new_secrets
                except Exception as exc:
                    LOGGER.warning("reload rejected: %s", type(exc).__name__)
                    return _error_response(400, "reload_rejected", "configuration reload rejected")
            return control_status(candidate)

        return await run_in_threadpool(perform_reload)

    @app.post("/control/shutdown")
    async def shutdown(request: Request):
        denied = control_auth(request)
        if denied is not None:
            return denied
        if app.state.shutdown_callback is None:
            return _error_response(503, "shutdown_unavailable", "shutdown unavailable")
        with app.state.control_lock:
            app.state.shutdown_callback()
        return {"ok": True, "stopping": True}

    @app.get("/health/liveness")
    async def liveness():
        return {"status": "healthy", "gateway": "thin"}

    @app.get("/health/readiness")
    async def readiness():
        snap = app.state.snapshot
        return {
            "status": "degraded" if snap.missing else "healthy",
            "available": len(snap.available), "unavailable": snap.missing,
            "gateway": "thin",
            "models": len(snap.config.models),
        }

    @app.get("/v1/models")
    async def models(request: Request):
        snap = request.app.state.snapshot
        try:
            master_key = snap.secrets.get_master_key()
        except SecretError:
            return _error_response(500, "api_error", "gateway secret store is unavailable")
        if not _authorized(request, master_key):
            return _error_response(401, "authentication_error", "invalid local gateway key")
        created = int(time.time())
        return {
            "object": "list",
            "data": [
                {"id": alias, "object": "model", "created": created, "owned_by": "local"}
                for alias in snap.available
            ],
        }

    async def forward_messages(request: Request):
        snap = request.app.state.snapshot
        config, secrets, available = snap.config, snap.secrets, snap.available
        try:
            master_key = secrets.get_master_key()
        except SecretError:
            return _error_response(500, "api_error", "gateway secret store is unavailable")
        if not _authorized(request, master_key):
            return _error_response(401, "authentication_error", "invalid local gateway key")

        try:
            body = json.loads(await _read_bounded_body(request, max_request_bytes))
        except _PayloadTooLargeError:
            return _error_response(413, "request_too_large", "request body exceeds the limit")
        except (json.JSONDecodeError, UnicodeDecodeError):
            return _error_response(400, "invalid_request_error", "request body must be valid JSON")
        if not isinstance(body, dict):
            return _error_response(400, "invalid_request_error", "request body must be a JSON object")

        alias = body.get("model")
        if not isinstance(alias, str) or alias not in config.models:
            return _error_response(400, "invalid_request_error", "unknown local model alias")

        provider = config.provider(alias)
        try:
            provider_key = available[alias]
        except KeyError:
            return _error_response(503, "api_error", f"provider key unavailable for {alias}")

        payload, repaired = _prepare_payload(body, provider)
        query = request.url.query
        url = f"{provider.api_base}/v1/messages"
        if query:
            url = f"{url}?{query}"
        stream = payload.get("stream") is True
        headers = _upstream_headers(request, config, provider_key)
        if stream:
            headers["accept"] = "text/event-stream"
        else:
            headers["accept"] = "application/json"

        client_instance: httpx.AsyncClient = request.app.state.client
        upstream_request = client_instance.build_request(
            "POST",
            url,
            json=payload,
            headers=headers,
            timeout=httpx.Timeout(provider.timeout_seconds, connect=10.0),
        )
        started = time.perf_counter()

        try:
            upstream = await client_instance.send(upstream_request, stream=True)
        except httpx.TimeoutException:
            LOGGER.warning("model=%s result=timeout stream=%s", alias, stream)
            return _error_response(504, "timeout_error", "upstream model timed out")
        except httpx.RequestError as exc:
            LOGGER.warning("model=%s result=network_error error=%s", alias, type(exc).__name__)
            return _error_response(502, "api_error", "cannot reach upstream model")

        response_headers = _safe_response_headers(upstream.headers.items())
        if not stream or upstream.status_code >= 400:
            try:
                content = await _read_bounded_response(upstream, max_nonstream_bytes)
            except _PayloadTooLargeError:
                return _error_response(502, "upstream_response_too_large", "upstream response exceeds the limit")
            except httpx.TimeoutException:
                return _error_response(504, "timeout_error", "upstream model timed out")
            except httpx.RequestError:
                return _error_response(502, "api_error", "cannot read upstream response")
            finally:
                await upstream.aclose()
            LOGGER.info(
                "model=%s status=%s stream=false repaired=%s duration_ms=%.1f",
                alias,
                upstream.status_code,
                repaired,
                (time.perf_counter() - started) * 1000,
            )
            return Response(
                content=content,
                status_code=upstream.status_code,
                headers=response_headers,
            )

        async def relay() -> AsyncIterator[bytes]:
            try:
                async for chunk in upstream.aiter_bytes():
                    yield chunk
            except httpx.RequestError as exc:
                LOGGER.warning(
                    "model=%s result=stream_error error=%s",
                    alias,
                    type(exc).__name__,
                )
            finally:
                await upstream.aclose()
                LOGGER.info(
                    "model=%s status=%s stream=true repaired=%s duration_ms=%.1f",
                    alias,
                    upstream.status_code,
                    repaired,
                    (time.perf_counter() - started) * 1000,
                )

        response = StreamingResponse(
            relay(),
            status_code=upstream.status_code,
            headers=response_headers,
        )
        response.upstream_close = upstream.aclose
        return response

    @app.post("/v1/messages")
    async def messages(request: Request):
        return await tracked(forward_messages, request)

    async def forward_count_tokens(request: Request):
        snap = request.app.state.snapshot
        config, secrets, available = snap.config, snap.secrets, snap.available
        try:
            master_key = secrets.get_master_key()
        except SecretError:
            return _error_response(500, "api_error", "gateway secret store is unavailable")
        if not _authorized(request, master_key):
            return _error_response(401, "authentication_error", "invalid local gateway key")

        try:
            body = json.loads(await _read_bounded_body(request, max_request_bytes))
        except _PayloadTooLargeError:
            return _error_response(413, "request_too_large", "request body exceeds the limit")
        except (json.JSONDecodeError, UnicodeDecodeError):
            return _error_response(400, "invalid_request_error", "request body must be valid JSON")
        if not isinstance(body, dict):
            return _error_response(400, "invalid_request_error", "request body must be a JSON object")

        alias = body.get("model")
        if not isinstance(alias, str) or alias not in config.models:
            return _error_response(400, "invalid_request_error", "unknown local model alias")

        provider = config.provider(alias)
        try:
            provider_key = available[alias]
        except KeyError:
            return _error_response(503, "api_error", f"provider key unavailable for {alias}")

        payload, _repaired = _prepare_payload(body, provider)
        url = f"{provider.api_base}/v1/messages/count_tokens"
        if request.url.query:
            url = f"{url}?{request.url.query}"
        headers = _upstream_headers(request, config, provider_key)
        headers["accept"] = "application/json"

        client_instance: httpx.AsyncClient = request.app.state.client
        try:
            upstream_request = client_instance.build_request(
                "POST",
                url,
                json=payload,
                headers=headers,
                timeout=httpx.Timeout(30.0, connect=10.0),
            )
            response = await client_instance.send(upstream_request, stream=True)
            try:
                content = await _read_bounded_response(response, max_nonstream_bytes)
                if response.is_success:
                    result = json.loads(content)
                    if isinstance(result, dict) and isinstance(result.get("input_tokens"), int):
                        return JSONResponse(result)
            finally:
                await response.aclose()
        except _PayloadTooLargeError:
            return _error_response(502, "upstream_response_too_large", "upstream response exceeds the limit")
        except (httpx.RequestError, ValueError):
            pass

        estimated = _estimate_input_tokens(payload)
        LOGGER.info("model=%s result=count_tokens_local input_tokens=%s", alias, estimated)
        return {"input_tokens": estimated, "litellm_count_source": "local_estimate"}

    @app.post("/v1/messages/count_tokens")
    async def count_tokens(request: Request):
        return await tracked(forward_count_tokens, request)

    return app

