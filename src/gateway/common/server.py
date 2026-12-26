"""Shared loopback server settings."""

from typing import Any

import uvicorn


def build_uvicorn_config(
    app: Any, *, host: str = "127.0.0.1", port: int, log_level: str = "info"
) -> uvicorn.Config:
    return uvicorn.Config(
        app,
        host=host,
        port=int(port),
        access_log=False,
        log_level=log_level,
        proxy_headers=False,
        forwarded_allow_ips="",
        server_header=False,
        date_header=False,
        timeout_keep_alive=5,
    )
