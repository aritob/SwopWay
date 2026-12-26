"""Local request guards and header reconstruction for the gateway."""

from __future__ import annotations

import hmac
import re
from typing import Mapping, Sequence

from .routing import Route


_BEARER_RE = re.compile(r"^bearer[ \t]+([^\s]+)$", re.IGNORECASE)


class SecurityError(ValueError):
    def __init__(self, status: int, code: str, message: str) -> None:
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message


def allowed_host(port: int) -> str:
    return "127.0.0.1:" + str(int(port))


def local_origin(port: int) -> str:
    return "http://127.0.0.1:" + str(int(port))


def validate_local_headers(headers: Mapping[str, str], port: int) -> None:
    """Reject foreign Host headers, browser cross-site calls, and CORS probes."""
    expected_host = allowed_host(port)
    host = ""
    if hasattr(headers, "getlist"):
        hosts = headers.getlist("host")
        if len(hosts) != 1:
            raise SecurityError(403, "invalid_host", "Host header is missing or duplicated")
        host = str(hosts[0]).strip().lower()
    else:
        for key, value in headers.items():
            if key.lower() == "host":
                host = str(value).strip().lower()
                break
    if host != expected_host:
        raise SecurityError(403, "invalid_host", "Host header is not allowed")

    if hasattr(headers, "getlist"):
        origins = [str(v).strip().lower() for v in headers.getlist("origin")]
        fetch_sites = [str(v).strip().lower() for v in headers.getlist("sec-fetch-site")]
        preflight = headers.getlist("access-control-request-method")
    else:
        origins = [str(v).strip().lower() for k, v in headers.items() if k.lower() == "origin"]
        fetch_sites = [str(v).strip().lower() for k, v in headers.items() if k.lower() == "sec-fetch-site"]
        preflight = [v for k, v in headers.items() if k.lower() == "access-control-request-method"]
    allowed = local_origin(port)
    for origin in origins:
        if origin != allowed:
            raise SecurityError(403, "cross_site_rejected", "cross-site browser request is not allowed")
    for site in fetch_sites:
        if site not in ("none", "same-origin"):
            raise SecurityError(403, "cross_site_rejected", "cross-site browser request is not allowed")
    if preflight:
        raise SecurityError(403, "cross_site_rejected", "CORS preflight is not allowed")


def extract_bearer_token(headers: Mapping[str, str]) -> str | None:
    if hasattr(headers, "getlist"):
        values = headers.getlist("authorization")
    else:
        values = [str(v) for k, v in headers.items() if k.lower() == "authorization"]
    if len(values) != 1:
        return None
    match = _BEARER_RE.match(str(values[0]).strip())
    if not match:
        return None
    return match.group(1)


def constant_time_equal(expected: str, provided: str) -> bool:
    if not isinstance(expected, str) or not isinstance(provided, str):
        return False
    return hmac.compare_digest(expected.encode("utf-8"), provided.encode("utf-8"))


def authenticate_local(headers: Mapping[str, str], local_token: str) -> None:
    token = extract_bearer_token(headers)
    if token is None or not constant_time_equal(local_token, token):
        raise SecurityError(401, "invalid_token", "local gateway token is missing or invalid")


def build_upstream_headers(route: Route, api_key: str, stream: bool) -> dict[str, str]:
    # Only endpoint credentials and the two protocol content headers are sent.
    return {
        "Authorization": "Bearer " + api_key,
        "Content-Type": "application/json",
        "Accept": "text/event-stream" if stream else "application/json",
    }


def ensure_api_key_not_echoed(text: str, api_key: str) -> bool:
    return not api_key or api_key not in text
