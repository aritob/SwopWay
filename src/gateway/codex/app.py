"""FastAPI gateway entry for stateless Responses routing.

The gateway binds only to IPv4 loopback in its runner. It never reads auth.json,
never forwards local tokens or arbitrary client headers, never follows upstream
redirects, and never retries a generation request automatically.
"""

from __future__ import annotations

import asyncio
import json
import logging
import secrets
import threading
import time
from contextlib import asynccontextmanager
from typing import Any, Callable

import httpx
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, Response, StreamingResponse
from starlette.exceptions import HTTPException as StarletteHTTPException

from . import VERSION
from .protocol import RequestError, decode_bounded, parse_json_object, validate_responses_body
from .routing import RouteSnapshot, upstream_responses_url
from .security import SecurityError, authenticate_local, build_upstream_headers, constant_time_equal, validate_local_headers


logger = logging.getLogger("lite_gateway")

DEFAULT_MAX_REQUEST_BYTES = 128 * 1024 * 1024
DEFAULT_MAX_NONSTREAM_BYTES = 128 * 1024 * 1024


def _corr_id(request: Request) -> str:
    return str(getattr(request.state, "corr", "") or secrets.token_hex(4))


def _error_response(
    status: int,
    code: str,
    message: str,
    corr: str,
    headers: dict[str, str] | None = None,
) -> JSONResponse:
    error_type = "invalid_request_error" if 400 <= status < 500 else "gateway_error"
    payload = {
        "error": {
            "message": message,
            "type": error_type,
            "code": code,
            "request_id": corr,
        }
    }
    return JSONResponse(status_code=status, content=payload, headers=headers)


async def _read_bounded_body(request: Request, max_bytes: int) -> bytes:
    chunks: list[bytes] = []
    total = 0
    async for chunk in request.stream():
        if not chunk:
            continue
        total += len(chunk)
        if total > max_bytes:
            raise RequestError(413, "request_too_large", "request body exceeds the limit")
        chunks.append(chunk)
    return b"".join(chunks)


def create_app(
    snapshot: RouteSnapshot,
    local_token: str,
    *,
    port: int = 4200,
    version: str = VERSION,
    http_client: httpx.AsyncClient | None = None,
    http_client_factory: Callable[[], httpx.AsyncClient] | None = None,
    max_request_bytes: int = DEFAULT_MAX_REQUEST_BYTES,
    max_nonstream_bytes: int = DEFAULT_MAX_NONSTREAM_BYTES,
    timeout: httpx.Timeout | None = None,
    control_token: str | None = None,
    reload_callback: Callable[[int], RouteSnapshot] | None = None,
    preflight_callback: Callable[[str, int], RouteSnapshot] | None = None,
    activate_hook: Callable[[RouteSnapshot], None] | None = None,
    token_reload_callback: Callable[[], tuple[str, str]] | None = None,
    preflight_mode: bool = False,
) -> FastAPI:
    if not isinstance(local_token, str) or not local_token:
        raise ValueError("local token is required")
    if not isinstance(snapshot, RouteSnapshot):
        raise TypeError("snapshot must be a RouteSnapshot")
    if control_token is not None and (not isinstance(control_token, str) or not control_token):
        raise ValueError("control token must be non-empty when provided")
    if not (1 <= int(port) <= 65535):
        raise ValueError("port is invalid")
    effective_port = int(port)
    effective_timeout = timeout or httpx.Timeout(connect=10.0, read=120.0, write=120.0, pool=10.0)

    def make_client() -> tuple[httpx.AsyncClient, bool]:
        if http_client_factory is not None:
            client = http_client_factory()
            return client, True
        if http_client is not None:
            return http_client, False
        return (
            httpx.AsyncClient(
                headers={},
                follow_redirects=False,
                trust_env=False,
                timeout=effective_timeout,
            ),
            True,
        )

    client, owns_client = make_client()
    try:
        # Remove httpx's default Accept/Accept-Encoding/User-Agent headers so
        # only explicitly rebuilt headers reach the upstream endpoint.
        client.headers.clear()
    except Exception:
        pass

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        try:
            yield
        finally:
            if owns_client:
                try:
                    await client.aclose()
                except Exception:
                    pass

    app = FastAPI(
        title="Lite Gateway for Codex",
        version=version,
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
        lifespan=lifespan,
    )
    app.state.snapshot = snapshot
    app.state.local_token = local_token
    app.state.port = effective_port
    app.state.version = version
    app.state.http_client = client
    app.state.timeout = effective_timeout
    app.state.control_token = control_token
    app.state.reload_callback = reload_callback
    app.state.preflight_callback = preflight_callback
    app.state.activate_hook = activate_hook
    app.state.token_reload_callback = token_reload_callback
    app.state.preflight_mode = bool(preflight_mode)
    app.state.preflight_expired = False
    app.state.control_lock = threading.Lock()
    app.state.frozen_slugs = set()
    app.state.active_requests = 0

    @app.middleware("http")
    async def _guard(request: Request, call_next):
        corr = secrets.token_hex(4)
        request.state.corr = corr
        try:
            validate_local_headers(request.headers, effective_port)
        except SecurityError as exc:
            return _error_response(exc.status, exc.code, exc.message, corr)
        counts_active = request.url.path == "/v1/responses" and request.method == "POST"
        handed_off = False
        if counts_active:
            app.state.active_requests += 1
        try:
            response = await call_next(request)
            if counts_active and hasattr(response, "body_iterator"):
                original_iterator = response.body_iterator

                async def _counted_body():
                    try:
                        async for chunk in original_iterator:
                            yield chunk
                    finally:
                        app.state.active_requests = max(0, app.state.active_requests - 1)

                response.body_iterator = _counted_body()
                handed_off = True
            return response
        except asyncio.CancelledError:
            raise
        except Exception as exc:  # keep internal details out of responses/logs
            logger.error("internal error corr=%s type=%s", corr, type(exc).__name__)
            return _error_response(500, "internal_error", "gateway internal error", corr)
        finally:
            if counts_active and not handed_off:
                app.state.active_requests = max(0, app.state.active_requests - 1)

    @app.exception_handler(StarletteHTTPException)
    async def _http_error(request: Request, exc: StarletteHTTPException):
        corr = _corr_id(request)
        if exc.status_code == 404:
            return _error_response(404, "not_found", "endpoint is not available", corr)
        if exc.status_code == 405:
            return _error_response(405, "method_not_allowed", "method is not allowed", corr)
        return _error_response(int(exc.status_code), "http_error", "request could not be processed", corr)

    @app.exception_handler(RequestError)
    async def _request_error(request: Request, exc: RequestError):
        return _error_response(exc.status, exc.code, exc.message, _corr_id(request))

    def _auth(request: Request) -> JSONResponse | None:
        try:
            authenticate_local(request.headers, str(app.state.local_token))
        except SecurityError as exc:
            return _error_response(exc.status, exc.code, exc.message, _corr_id(request))
        return None

    @app.get("/health")
    async def health(request: Request):
        denied = _auth(request)
        if denied is not None:
            return denied
        snap: RouteSnapshot = app.state.snapshot
        return {
            "instanceId": snap.instance_id,
            "version": app.state.version,
            "generation": snap.generation,
            "ready": bool(snap.ready),
            "modelCount": len(snap.routes),
        }

    @app.get("/v1/models")
    async def models(request: Request):
        denied = _auth(request)
        if denied is not None:
            return denied
        snap: RouteSnapshot = app.state.snapshot
        data = []
        frozen = app.state.frozen_slugs
        for route in snap.routes:
            if not route.available or route.slug in frozen:
                continue
            data.append(
                {
                    "id": route.slug,
                    "object": "model",
                    "created": 0,
                    "owned_by": route.provider_id,
                }
            )
        return {"object": "list", "data": data}

    def _safe_media_type(content_type: str | None) -> str:
        raw = (content_type or "").split(";", 1)[0].strip().lower()
        if raw in ("application/json", "text/event-stream"):
            return raw
        return "application/json"

    @app.post("/v1/responses")
    async def responses(request: Request):
        corr = _corr_id(request)
        started = time.monotonic()
        model = ""
        provider_id = ""
        status_for_log = 500

        denied = _auth(request)
        if denied is not None:
            status_for_log = denied.status_code
            logger.info("responses corr=%s status=%d model= provider= elapsed_ms=%d", corr, status_for_log, int((time.monotonic() - started) * 1000))
            return denied

        snap: RouteSnapshot = app.state.snapshot
        try:
            raw = await _read_bounded_body(request, max_request_bytes)
            decoded = decode_bounded(raw, request.headers.get("content-encoding"), max_request_bytes)
            body = parse_json_object(decoded)
            model = str(body.get("model", ""))
            route = snap.resolve(model)
            if route is None:
                raise RequestError(400, "unknown_model", "requested model is not configured in the gateway snapshot")
            provider_id = route.provider_id
            if model in app.state.frozen_slugs:
                raise RequestError(503, "route_frozen", "requested model route is temporarily frozen while configuration is updated")
            if not snap.ready:
                raise RequestError(503, "gateway_not_ready", "gateway snapshot is not ready")
            if not route.available:
                raise RequestError(503, "model_unavailable", "requested model route is currently unavailable")
            api_key = snap.credential_for(route)
            if not api_key:
                raise RequestError(503, "credential_unavailable", "requested model has no bound credential")
            body = validate_responses_body(body, route)
        except RequestError as exc:
            status_for_log = exc.status
            logger.info(
                "responses corr=%s status=%d model=%s provider=%s code=%s elapsed_ms=%d",
                corr,
                exc.status,
                model,
                provider_id,
                exc.code,
                int((time.monotonic() - started) * 1000),
            )
            return _error_response(exc.status, exc.code, exc.message, corr)

        stream_requested = bool(body.get("stream", False))
        upstream_headers = build_upstream_headers(route, api_key, stream_requested)
        forward_body = json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        target_url = upstream_responses_url(route.base_url)
        upstream_request = client.build_request(
            "POST",
            target_url,
            headers=upstream_headers,
            content=forward_body,
            timeout=app.state.timeout,
        )
        upstream_response: httpx.Response | None = None
        try:
            upstream_response = await client.send(
                upstream_request,
                stream=True,
                follow_redirects=False,
            )
        except httpx.TimeoutException:
            status_for_log = 504
            logger.info(
                "responses corr=%s status=%d model=%s provider=%s code=upstream_timeout elapsed_ms=%d",
                corr,
                status_for_log,
                model,
                provider_id,
                int((time.monotonic() - started) * 1000),
            )
            return _error_response(504, "upstream_timeout", "upstream request timed out", corr)
        except asyncio.CancelledError:
            raise
        except httpx.HTTPError as exc:
            status_for_log = 502
            logger.info(
                "responses corr=%s status=%d model=%s provider=%s code=upstream_unreachable type=%s elapsed_ms=%d",
                corr,
                status_for_log,
                model,
                provider_id,
                type(exc).__name__,
                int((time.monotonic() - started) * 1000),
            )
            return _error_response(502, "upstream_unreachable", "upstream request failed", corr)

        handoff = False
        try:
            upstream_status = upstream_response.status_code
            if 300 <= upstream_status < 400:
                status_for_log = 502
                return _error_response(502, "upstream_redirect_rejected", "upstream redirect was rejected", corr)
            if upstream_status >= 400:
                status_for_log = upstream_status
                retry_after = upstream_response.headers.get("retry-after")
                extra_headers = None
                if retry_after and len(retry_after) <= 128:
                    extra_headers = {"Retry-After": retry_after}
                # Upstream error bodies are intentionally not forwarded.
                return _error_response(
                    upstream_status,
                    "upstream_" + str(upstream_status),
                    "upstream request failed",
                    corr,
                    extra_headers,
                )
            upstream_content_type = upstream_response.headers.get("content-type", "")
            is_stream = stream_requested or upstream_content_type.lower().startswith("text/event-stream")
            status_for_log = upstream_status
            if is_stream:
                logger.info(
                    "responses corr=%s status=%d model=%s provider=%s stream=true elapsed_ms=%d",
                    corr,
                    upstream_status,
                    model,
                    provider_id,
                    int((time.monotonic() - started) * 1000),
                )

                async def stream_generator():
                    try:
                        async for chunk in upstream_response.aiter_bytes():
                            if chunk:
                                yield chunk
                    except asyncio.CancelledError:
                        raise
                    except httpx.HTTPError as exc:
                        # A broken or timed-out upstream stream is closed without
                        # fabricating a completion event for the downstream.
                        logger.info(
                            "responses stream aborted corr=%s model=%s provider=%s type=%s",
                            corr,
                            model,
                            provider_id,
                            type(exc).__name__,
                        )
                    finally:
                        try:
                            await upstream_response.aclose()
                        except Exception:
                            pass

                handoff = True
                return StreamingResponse(
                    stream_generator(),
                    status_code=upstream_status,
                    media_type="text/event-stream",
                    headers={"Cache-Control": "no-cache"},
                )

            data = bytearray()
            try:
                async for chunk in upstream_response.aiter_bytes():
                    if len(data) + len(chunk) > max_nonstream_bytes:
                        status_for_log = 502
                        return _error_response(502, "upstream_response_too_large", "upstream response exceeds the limit", corr)
                    data.extend(chunk)
            except asyncio.CancelledError:
                raise
            except httpx.TimeoutException:
                status_for_log = 504
                return _error_response(504, "upstream_timeout", "upstream response timed out", corr)
            except httpx.HTTPError:
                status_for_log = 502
                return _error_response(502, "upstream_unreachable", "upstream response failed", corr)
            status_for_log = upstream_status
            logger.info(
                "responses corr=%s status=%d model=%s provider=%s stream=false elapsed_ms=%d",
                corr,
                upstream_status,
                model,
                provider_id,
                int((time.monotonic() - started) * 1000),
            )
            return Response(
                content=bytes(data),
                status_code=upstream_status,
                media_type=_safe_media_type(upstream_content_type),
            )
        finally:
            # A streaming generator owns the upstream response once handed off.
            if not handoff:
                try:
                    await upstream_response.aclose()
                except Exception:
                    pass

    def _control_auth(request: Request) -> JSONResponse | None:
        expected = app.state.control_token
        if not expected:
            return _error_response(404, "not_found", "endpoint is not available", _corr_id(request))
        header = request.headers.get("authorization", "")
        parts = header.split(" ", 1)
        if len(parts) != 2 or parts[0].lower() != "bearer":
            return _error_response(401, "unauthorized", "control authentication is required", _corr_id(request))
        if not constant_time_equal(parts[1], expected):
            return _error_response(401, "unauthorized", "control authentication failed", _corr_id(request))
        return None

    async def _read_control_json(request: Request) -> dict[str, Any]:
        raw = await _read_bounded_body(request, 64 * 1024)
        try:
            body = json.loads(raw.decode("utf-8"))
        except Exception as exc:
            raise RequestError(400, "invalid_json", "control request must be valid JSON") from exc
        if not isinstance(body, dict):
            raise RequestError(400, "invalid_request", "control request must be a JSON object")
        return body

    @app.get("/control/status")
    async def control_status(request: Request):
        denied = _control_auth(request)
        if denied is not None:
            return denied
        snap: RouteSnapshot = app.state.snapshot
        return {
            "instanceId": snap.instance_id,
            "version": app.state.version,
            "generation": snap.generation,
            "ready": bool(snap.ready),
            "preflight": bool(app.state.preflight_mode),
            "modelCount": len(snap.routes),
            "frozenCount": len(app.state.frozen_slugs),
            "activeRequests": int(app.state.active_requests),
        }

    def _candidate_for(body: dict[str, Any], *, allow_staging: bool = False) -> RouteSnapshot:
        generation = body.get("generation")
        if not isinstance(generation, int) or isinstance(generation, bool) or generation < 0:
            raise RequestError(400, "invalid_generation", "generation must be a non-negative integer")
        staging_id = body.get("stagingId")
        if staging_id is not None:
            if not allow_staging:
                raise RequestError(400, "invalid_request", "stagingId is not allowed for activation")
            if not isinstance(staging_id, str) or not staging_id:
                raise RequestError(400, "invalid_staging_id", "stagingId must be a non-empty string")
            preflight_cb = app.state.preflight_callback
            if preflight_cb is None:
                raise RequestError(503, "reload_unavailable", "gateway preflight is not configured")
            try:
                candidate = preflight_cb(staging_id, generation)
            except Exception as exc:
                logger.info("control preflight failed generation=%s type=%s", generation, type(exc).__name__)
                raise RequestError(400, "reload_rejected", "staged candidate generation could not be loaded") from exc
            if not isinstance(candidate, RouteSnapshot) or candidate.generation != generation:
                raise RequestError(400, "reload_rejected", "staged candidate generation did not match")
            return candidate
        callback = app.state.reload_callback
        if callback is None:
            raise RequestError(503, "reload_unavailable", "gateway reload is not configured")
        try:
            candidate = callback(generation)
        except Exception as exc:
            logger.info("control reload failed generation=%s type=%s", generation, type(exc).__name__)
            raise RequestError(400, "reload_rejected", "candidate generation could not be loaded") from exc
        if not isinstance(candidate, RouteSnapshot) or candidate.generation != generation:
            raise RequestError(400, "reload_rejected", "candidate generation did not match")
        return candidate

    @app.post("/control/preflight")
    async def control_preflight(request: Request):
        denied = _control_auth(request)
        if denied is not None:
            return denied
        try:
            body = await _read_control_json(request)
            candidate = _candidate_for(body, allow_staging=True)
        except RequestError as exc:
            return _error_response(exc.status, exc.code, exc.message, _corr_id(request))
        return {
            "ok": True,
            "generation": candidate.generation,
            "instanceId": candidate.instance_id,
            "modelCount": len(candidate.routes),
            "ready": bool(candidate.ready),
        }

    @app.post("/control/activate")
    async def control_activate(request: Request):
        denied = _control_auth(request)
        if denied is not None:
            return denied
        try:
            body = await _read_control_json(request)
            candidate = _candidate_for(body, allow_staging=False)
        except RequestError as exc:
            return _error_response(exc.status, exc.code, exc.message, _corr_id(request))
        with app.state.control_lock:
            if app.state.preflight_expired:
                return _error_response(503, "preflight_expired", "preflight lease expired", _corr_id(request))
            token_cb = app.state.token_reload_callback
            if token_cb is not None:
                try:
                    new_local, new_control = token_cb()
                    if new_local:
                        app.state.local_token = new_local
                    if new_control:
                        app.state.control_token = new_control
                except Exception as exc:
                    logger.info("control token reload failed type=%s", type(exc).__name__)
                    return _error_response(400, "reload_rejected", "active tokens could not be loaded", _corr_id(request))
            app.state.snapshot = candidate
            app.state.preflight_mode = False
            app.state.frozen_slugs = set()
        hook = app.state.activate_hook
        if hook is not None:
            try:
                hook(candidate)
            except Exception as exc:
                logger.info("activate hook failed type=%s", type(exc).__name__)
        return {
            "ok": True,
            "generation": candidate.generation,
            "instanceId": candidate.instance_id,
            "modelCount": len(candidate.routes),
        }

    @app.post("/control/freeze")
    async def control_freeze(request: Request):
        denied = _control_auth(request)
        if denied is not None:
            return denied
        try:
            body = await _read_control_json(request)
        except RequestError as exc:
            return _error_response(exc.status, exc.code, exc.message, _corr_id(request))
        slugs = body.get("slugs")
        frozen = body.get("frozen")
        if not isinstance(slugs, list) or len(slugs) > 1000 or any(not isinstance(s, str) or not s for s in slugs):
            return _error_response(400, "invalid_request", "slugs must be a list of model ids", _corr_id(request))
        if not isinstance(frozen, bool):
            return _error_response(400, "invalid_request", "frozen must be boolean", _corr_id(request))
        if frozen:
            app.state.frozen_slugs.update(slugs)
        else:
            for slug in slugs:
                app.state.frozen_slugs.discard(slug)
        return {"ok": True, "frozenCount": len(app.state.frozen_slugs)}

    app.state.client = client
    return app
