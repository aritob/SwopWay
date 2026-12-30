from __future__ import annotations

import argparse
import getpass
import os
import sys
from pathlib import Path

from .config_store import snapshot, update_keys
from .secrets import SecretError, ProviderBindingError


def _prompt_secret(label: str, *, trim: bool = True) -> str:
    value = getpass.getpass(f"{label}: ")
    if trim:
        value = value.strip()
    if not value:
        raise SystemExit(f"{label} must not be empty")
    return value


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Manage SwopWay DPAPI secrets")
    parser.add_argument("--config", type=Path, default=os.environ.get("SWOPWAY_CLAUDE_CONFIG") or os.environ.get("LITE_GATEWAY_CLAUDE_CONFIG"), required=not bool(os.environ.get("SWOPWAY_CLAUDE_CONFIG") or os.environ.get("LITE_GATEWAY_CLAUDE_CONFIG")))
    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("list", help="list configured aliases without revealing keys")
    set_provider = subparsers.add_parser("set-provider", help="set or replace one provider key")
    set_provider.add_argument("--alias", required=True)
    set_provider.add_argument("--delete", action="store_true", help="remove the provider key")
    subparsers.add_parser("set-master", help="set or replace the local gateway key")
    subparsers.add_parser("confirm")
    subparsers.add_parser("recover")
    return parser


def _run(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    state = snapshot(args.config, readonly=args.command != "recover")
    config = state.config
    if args.command == "recover":
        print("恢复检查完成")
        return 0
    if args.command == "list":
        for alias in config.models:
            try:
                state.key(alias)
                print(alias, "已关联")
            except ProviderBindingError as exc:
                print(exc)
        return 0
    if args.command == "confirm":
        if not state.pending():
            print("无待核对关联")
            return 0
        for alias in state.pending():
            print(alias, config.provider(alias).api_base)
        if input("确认上述旧 Key 均属于对应地址？输入 YES 确认：") != "YES":
            return 1
        update_keys(args.config, state.version, confirm=True)
    if args.command == "set-provider":
        if not args.delete:
            print(args.alias, config.provider(args.alias).api_base)
        key = None if args.delete else _prompt_secret("API Key")
        update_keys(args.config, state.version, alias=args.alias, key=key)

    if args.command == "set-master":
        first = _prompt_secret("New local gateway key", trim=False)
        second = _prompt_secret("Confirm local gateway key", trim=False)
        if first != second:
            raise SystemExit("local gateway keys do not match")
        update_keys(args.config, state.version, master=first)
    print("已更新，请重启网关。")
    return 0


def main(argv: list[str] | None = None) -> int:
    try:
        return _run(argv)
    except (ValueError, SecretError, OSError) as exc:
        print(str(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
