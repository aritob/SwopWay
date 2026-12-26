"""Immutable route snapshots and URL validation for the local gateway."""

from __future__ import annotations

from dataclasses import dataclass, field
from types import MappingProxyType
from typing import Any, Iterable, Mapping
from urllib.parse import urlsplit


class RouteConfigError(ValueError):
    pass


LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})


def normalize_base_url(url: str, *, allow_loopback_http: bool = True) -> str:
    """Normalize a provider base URL for credential binding and upstream calls.

    The scheme and host are lowercased, default ports and trailing slashes are
    removed, and the path case is preserved. Credentials, query strings,
    fragments, whitespace, and dot-dot path segments are rejected. Remote
    providers must use HTTPS; plain HTTP is only accepted for loopback hosts.
    """
    if not isinstance(url, str):
        raise RouteConfigError("base URL must be a string")
    if url != url.strip():
        raise RouteConfigError("base URL contains surrounding whitespace")
    raw = url
    if not raw:
        raise RouteConfigError("base URL is empty")
    if any(ch.isspace() for ch in raw):
        raise RouteConfigError("base URL contains whitespace")
    try:
        parts = urlsplit(raw)
    except ValueError as exc:
        raise RouteConfigError("base URL cannot be parsed") from exc
    scheme = (parts.scheme or "").lower()
    if scheme not in ("http", "https"):
        raise RouteConfigError("base URL must use https (or loopback http)")
    if parts.username is not None or parts.password is not None:
        raise RouteConfigError("base URL must not contain credentials")
    if parts.query or parts.fragment:
        raise RouteConfigError("base URL must not contain query or fragment")
    host = (parts.hostname or "").lower()
    if not host:
        raise RouteConfigError("base URL has no host")
    try:
        port = parts.port
    except ValueError as exc:
        raise RouteConfigError("base URL has an invalid port") from exc
    if port is not None and not (1 <= port <= 65535):
        raise RouteConfigError("base URL port is out of range")
    if scheme == "http" and (host not in LOOPBACK_HOSTS or not allow_loopback_http):
        raise RouteConfigError("plain HTTP is only allowed for loopback providers")
    path = parts.path or ""
    if any(seg == ".." for seg in path.split("/")):
        raise RouteConfigError("base URL must not contain dot-dot segments")
    if path.endswith("/"):
        path = path.rstrip("/")
    if path == "/":
        path = ""
    default_port = 443 if scheme == "https" else 80
    netloc = "[::1]" if host == "::1" else host
    if port is not None and port != default_port:
        netloc = netloc + ":" + str(port)
    return scheme + "://" + netloc + path


def upstream_responses_url(base_url: str) -> str:
    normalized = normalize_base_url(base_url)
    return normalized + "/responses"


def is_gateway_target(url: str, gateway_port: int = 4200) -> bool:
    """Return True when the URL points at the local gateway listener."""
    try:
        normalized = normalize_base_url(url)
        parts = urlsplit(normalized)
    except RouteConfigError:
        return False
    host = (parts.hostname or "").lower()
    port = parts.port
    if port is None:
        port = 443 if parts.scheme == "https" else 80
    return host in LOOPBACK_HOSTS and port == int(gateway_port)


@dataclass(frozen=True)
class Route:
    slug: str
    provider_id: str
    upstream_model: str
    base_url: str
    credential_ref: str
    available: bool = True
    unavailable_reason: str = ""
    supported_efforts: tuple[str, ...] = ()
    default_effort: str = ""


@dataclass(frozen=True)
class RouteSnapshot:
    instance_id: str
    version: str
    generation: int
    ready: bool
    routes: tuple[Route, ...]
    credentials: Mapping[str, str] = field(default_factory=dict)
    _by_slug: Mapping[str, Route] = field(init=False, repr=False, compare=False)

    def __post_init__(self) -> None:
        frozen_routes = tuple(self.routes)
        object.__setattr__(self, "routes", frozen_routes)
        creds = {}
        for key, value in dict(self.credentials).items():
            if not isinstance(key, str) or not key:
                raise RouteConfigError("credential reference is invalid")
            if not isinstance(value, str) or not value or any(ch in value for ch in "\r\n"):
                raise RouteConfigError("credential value is invalid")
            creds[key] = value
        object.__setattr__(self, "credentials", MappingProxyType(creds))
        by_slug: dict[str, Route] = {}
        folded: dict[str, str] = {}
        for route in frozen_routes:
            if not isinstance(route, Route):
                raise RouteConfigError("route entry is invalid")
            if not route.slug or any(ch.isspace() for ch in route.slug):
                raise RouteConfigError("route model id is invalid")
            if route.slug in by_slug:
                raise RouteConfigError("duplicate model id: " + route.slug)
            folded_key = route.slug.casefold()
            if folded_key in folded:
                raise RouteConfigError("duplicate model id (case-insensitive): " + route.slug)
            folded[folded_key] = route.slug
            if not route.provider_id or any(ch.isspace() for ch in route.provider_id):
                raise RouteConfigError("route provider id is invalid")
            if not route.upstream_model or any(ch.isspace() for ch in route.upstream_model):
                raise RouteConfigError("route upstream model is invalid")
            # Validate every route URL at snapshot creation time.
            normalize_base_url(route.base_url)
            if not route.credential_ref:
                raise RouteConfigError("route credential reference is missing")
            by_slug[route.slug] = route
        object.__setattr__(self, "_by_slug", MappingProxyType(by_slug))

    def resolve(self, model: str) -> Route | None:
        if not isinstance(model, str):
            return None
        return self._by_slug.get(model)

    def credential_for(self, route: Route) -> str | None:
        return self.credentials.get(route.credential_ref)


def _route_from_dict(item: Mapping[str, Any]) -> Route:
    if not isinstance(item, Mapping):
        raise RouteConfigError("route entry must be an object")
    slug = item.get("slug")
    provider_id = item.get("providerId")
    upstream_model = item.get("upstreamModel", slug)
    base_url = item.get("baseUrl")
    credential_ref = item.get("credentialRef")
    if not all(isinstance(v, str) and v for v in (slug, provider_id, upstream_model, base_url, credential_ref)):
        raise RouteConfigError("route entry is missing required fields")
    efforts_raw = item.get("supportedReasoningEfforts", [])
    if not isinstance(efforts_raw, list) or any(not isinstance(v, str) or not v for v in efforts_raw):
        raise RouteConfigError("route reasoning efforts are invalid")
    efforts = tuple(dict.fromkeys(efforts_raw))
    default_effort = item.get("defaultReasoningEffort", "")
    if not isinstance(default_effort, str):
        raise RouteConfigError("route default reasoning effort is invalid")
    if default_effort and efforts and default_effort not in efforts:
        raise RouteConfigError("route default reasoning effort is not supported")
    available = item.get("available", True)
    if not isinstance(available, bool):
        raise RouteConfigError("route availability must be boolean")
    unavailable_reason = item.get("unavailableReason", "")
    if not isinstance(unavailable_reason, str):
        raise RouteConfigError("route unavailable reason is invalid")
    return Route(
        slug=slug,
        provider_id=provider_id,
        upstream_model=upstream_model,
        base_url=normalize_base_url(base_url),
        credential_ref=credential_ref,
        available=available,
        unavailable_reason=unavailable_reason,
        supported_efforts=efforts,
        default_effort=default_effort,
    )


def snapshot_from_dict(
    doc: Mapping[str, Any],
    *,
    credentials: Mapping[str, str] | None = None,
    reserved_slugs: Iterable[str] = (),
) -> RouteSnapshot:
    if not isinstance(doc, Mapping):
        raise RouteConfigError("snapshot document must be an object")
    routes_raw = doc.get("routes", [])
    if not isinstance(routes_raw, list):
        raise RouteConfigError("snapshot routes must be a list")
    reserved = {str(s).casefold() for s in reserved_slugs if str(s)}
    routes = []
    for item in routes_raw:
        route = _route_from_dict(item)
        if route.slug.casefold() in reserved:
            raise RouteConfigError("route conflicts with a reserved model id: " + route.slug)
        routes.append(route)
    merged_credentials: dict[str, str] = {}
    raw_creds = doc.get("credentials", {})
    if raw_creds is not None:
        if not isinstance(raw_creds, Mapping):
            raise RouteConfigError("snapshot credentials must be an object")
        for key, value in raw_creds.items():
            if not isinstance(key, str) or not isinstance(value, str):
                raise RouteConfigError("snapshot credential entry is invalid")
            merged_credentials[key] = value
    if credentials:
        for key, value in credentials.items():
            merged_credentials[str(key)] = str(value)
    instance_id = doc.get("instanceId", "")
    version = doc.get("version", "")
    generation = doc.get("generation", 0)
    ready = doc.get("ready", False)
    if not isinstance(instance_id, str) or not instance_id:
        raise RouteConfigError("snapshot instanceId is missing")
    if not isinstance(version, str) or not version:
        raise RouteConfigError("snapshot version is missing")
    if not isinstance(generation, int) or isinstance(generation, bool) or generation < 0:
        raise RouteConfigError("snapshot generation is invalid")
    if not isinstance(ready, bool):
        raise RouteConfigError("snapshot ready flag is invalid")
    return RouteSnapshot(
        instance_id=instance_id,
        version=version,
        generation=generation,
        ready=ready,
        routes=tuple(routes),
        credentials=merged_credentials,
    )
