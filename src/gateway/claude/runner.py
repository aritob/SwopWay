from __future__ import annotations

import argparse
import ctypes
import logging
import os
import json
import secrets as secure_random
import sys
import uuid
from ctypes import wintypes
from logging.handlers import RotatingFileHandler
from pathlib import Path

import uvicorn

from .app import create_app
from .config import ConfigError, GatewayConfig, load_config
from .config_store import snapshot
from .secrets import MemorySecretStore, ProviderBindingError, SecretError, validate_master_key
from ..common.fs import write_json_atomic
from ..common.dpapi import protect_text
from ..common.process import get_process_start_ticks
from ..common.server import build_uvicorn_config


DEFAULT_PRODUCTION_PORT = 4100


def instance_mutex_name(port: int) -> str:
    port = int(port)
    if port == DEFAULT_PRODUCTION_PORT:
        return "Local\\SwopWayClaude"
    return f"Local\\SwopWayClaude-{port}"


class GatewayInstanceLock:
    def __init__(self, port: int = DEFAULT_PRODUCTION_PORT) -> None:
        self.mutex_name = instance_mutex_name(port)
        self.handle = None

    def acquire(self) -> bool:
        if os.name != "nt":
            return True
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.CreateMutexW.argtypes = [ctypes.c_void_p, wintypes.BOOL, wintypes.LPCWSTR]
        kernel32.CreateMutexW.restype = wintypes.HANDLE
        kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
        self.handle = kernel32.CreateMutexW(None, False, self.mutex_name)
        if not self.handle:
            raise OSError("cannot create gateway instance mutex")
        if ctypes.get_last_error() == 183:  # ERROR_ALREADY_EXISTS
            kernel32.CloseHandle(self.handle)
            self.handle = None
            return False
        return True

    def release(self) -> None:
        if os.name != "nt" or not self.handle:
            return
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
        kernel32.CloseHandle(self.handle)
        self.handle = None


def configure_logging() -> None:
    formatter = logging.Formatter("%(asctime)s %(levelname)s %(name)s %(message)s")
    console = logging.StreamHandler()
    console.setFormatter(formatter)

    log_root = Path(os.environ.get("LOCALAPPDATA", Path.home())) / "SwopWay" / "logs"
    log_root.mkdir(parents=True, exist_ok=True)
    file_handler = RotatingFileHandler(
        log_root / "claude-gateway.log",
        maxBytes=5 * 1024 * 1024,
        backupCount=3,
        encoding="utf-8",
    )
    file_handler.setFormatter(formatter)

    root = logging.getLogger()
    root.setLevel(logging.INFO)
    root.addHandler(console)
    root.addHandler(file_handler)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Run the lightweight Anthropic-compatible gateway")
    parser.add_argument(
        "--config",
        type=Path,
        default=os.environ.get("SWOPWAY_CLAUDE_CONFIG") or os.environ.get("LITE_GATEWAY_CLAUDE_CONFIG"),
        required=not bool(os.environ.get("SWOPWAY_CLAUDE_CONFIG") or os.environ.get("LITE_GATEWAY_CLAUDE_CONFIG")),
    )
    parser.add_argument("--port", type=int)
    parser.add_argument("--runtime-file", type=Path, default=Path(os.environ.get("LOCALAPPDATA", Path.home())) / "SwopWay" / "claude-runtime.json")
    parser.add_argument("--check", action="store_true", help="validate config and secrets, then exit")
    parser.add_argument("--print-port", action="store_true", help="validate config and print its listen port")
    return parser


def write_runtime(path: Path, port: int, config: Path, *, instance_id: str = "",
                  control_token: str = "") -> dict:
    ticks = get_process_start_ticks()
    if not ticks:
        raise OSError("cannot determine process creation time")
    install_root = (Path(sys.executable).resolve().parent.parent.parent if getattr(sys, "frozen", False)
                    else Path(os.environ.get("SWOPWAY_INSTALL_ROOT") or os.environ.get("LITE_GATEWAY_INSTALL_ROOT") or Path.cwd()).resolve())
    info = {"pid": os.getpid(), "startTicks": str(ticks), "port": port,
            "configPath": str(config.resolve()), "installRoot": str(install_root)}
    if instance_id:
        info["instanceId"] = instance_id
    if control_token and sys.platform == "win32":
        info["controlTokenDpapi"] = protect_text(control_token)
    write_json_atomic(path, info)
    return info


def remove_runtime(path: Path, info: dict) -> None:
    try:
        current = json.loads(path.read_text(encoding="utf-8"))
        if current.get("pid") == info["pid"] and current.get("startTicks") == info["startTicks"]:
            path.unlink(missing_ok=True)
    except (OSError, ValueError, TypeError, AttributeError):
        pass


def load_runtime_state(config_path: Path, *, readonly: bool = True,
                       require_all_keys: bool = False) -> tuple[GatewayConfig, MemorySecretStore]:
    state = snapshot(config_path, readonly=readonly)
    config = state.config
    master = validate_master_key(state.payload.get("master_key"))
    keys = {}
    for alias in config.models:
        try:
            keys[alias] = state.key(alias)
        except ProviderBindingError as exc:
            logging.warning("%s", exc)
    if not keys or (require_all_keys and len(keys) != len(config.models)):
        raise SecretError("no usable provider key configured")
    return config, MemorySecretStore(master, keys)


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.print_port:
        try:
            print(args.port or load_config(args.config).port)
            return 0
        except (ConfigError, OSError, ValueError):
            print("invalid Claude configuration", file=sys.stderr)
            return 2
    configure_logging()

    try:
        config, secrets = load_runtime_state(Path(args.config), readonly=args.check,
                                             require_all_keys=args.check)
    except (ConfigError, SecretError, OSError) as exc:
        logging.error("configuration check failed: %s", exc)
        return 2

    if args.check:
        logging.info(
            "configuration OK: host=%s port=%s models=%s",
            config.host,
            args.port or config.port,
            ",".join(config.model_aliases),
        )
        return 0

    port = args.port or config.port
    instance_lock = GatewayInstanceLock(port)
    if not instance_lock.acquire():
        logging.info("another thin gateway instance is already running")
        return 0

    info = None
    try:
        instance_id = uuid.uuid4().hex
        control_token = secure_random.token_urlsafe(32)
        server = None

        def request_shutdown() -> None:
            if server is not None:
                server.should_exit = True

        app = create_app(
            config, secrets, control_token=control_token, instance_id=instance_id,
            reload_callback=lambda: load_runtime_state(Path(args.config), readonly=True),
            shutdown_callback=request_shutdown,
        )
        server = uvicorn.Server(
            build_uvicorn_config(app, host=config.host, port=port, log_level="info")
        )
        info = write_runtime(args.runtime_file, port, Path(args.config),
                             instance_id=instance_id, control_token=control_token)
        server.run()
    finally:
        if info is not None:
            remove_runtime(args.runtime_file, info)
        instance_lock.release()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

