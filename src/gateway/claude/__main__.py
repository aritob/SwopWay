from __future__ import annotations

import argparse
import ctypes
import logging
import os
from logging.handlers import RotatingFileHandler
from pathlib import Path

import uvicorn

from .app import create_app
from .config import ConfigError
from .config_store import snapshot
from .secrets import MemorySecretStore, ProviderBindingError, SecretError, validate_master_key


class GatewayInstanceLock:
    def __init__(self) -> None:
        self.handle = None

    def acquire(self) -> bool:
        if os.name != "nt":
            return True
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        self.handle = kernel32.CreateMutexW(None, False, "Local\\LiteGatewayThin")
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
        ctypes.WinDLL("kernel32").CloseHandle(self.handle)
        self.handle = None


def configure_logging() -> None:
    formatter = logging.Formatter("%(asctime)s %(levelname)s %(name)s %(message)s")
    console = logging.StreamHandler()
    console.setFormatter(formatter)

    log_root = Path(os.environ.get("LOCALAPPDATA", Path.home())) / "LiteGateway" / "logs"
    log_root.mkdir(parents=True, exist_ok=True)
    file_handler = RotatingFileHandler(
        log_root / "thin-gateway.log",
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
        default=Path(__file__).resolve().parent.parent / "config" / "config.thin.yaml",
    )
    parser.add_argument("--port", type=int)
    parser.add_argument("--check", action="store_true", help="validate config and secrets, then exit")
    return parser


def main() -> int:
    args = build_parser().parse_args()
    configure_logging()

    try:
        state = snapshot(args.config, readonly=args.check)
        config = state.config
        master = validate_master_key(state.payload.get("master_key"))
        keys = {}
        for alias in config.models:
            try:
                keys[alias] = state.key(alias)
            except ProviderBindingError as exc:
                logging.warning("%s", exc)
        if not keys or (args.check and len(keys) != len(config.models)):
            return 2
        secrets = MemorySecretStore(master, keys)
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

    instance_lock = GatewayInstanceLock()
    if not instance_lock.acquire():
        logging.info("another thin gateway instance is already running")
        return 0

    port = args.port or config.port
    app = create_app(config, secrets)
    try:
        uvicorn.run(
            app,
            host=config.host,
            port=port,
            access_log=False,
            log_level="info",
        )
    finally:
        instance_lock.release()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

