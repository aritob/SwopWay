"""Private, one-request stdio adapter for the native settings window.

No HTTP listener, alternate schema, credential backend, or gateway lifecycle lives
here. Mutations call the same helpers used by the legacy settings window.
"""
from __future__ import annotations

import json
import argparse
import logging
import os
import re
import sys
import time
from urllib.parse import quote
from pathlib import Path
from typing import Any

import httpx

from .config import KNOWN_PROVIDERS, ConfigError
from .config_store import (
    ModelKeyError,
    delete_model,
    initialize_store,
    move_model,
    needs_initialization,
    snapshot,
    update_keys,
    upsert_model,
)
from .secrets import ProviderBindingError, SecretError, validate_master_key
from .desktop_mode import DesktopModeError, inspect_desktop_mode, switch_desktop_mode, inspect_desktop_sync, sync_desktop_entry
CONFIG = os.environ.get("SWOPWAY_CLAUDE_CONFIG") or os.environ.get("LITE_GATEWAY_CLAUDE_CONFIG")
LOG = Path(os.environ.get("LOCALAPPDATA", Path.home())) / "SwopWay" / "logs" / "claude-gateway.log"

PROTOCOL = 1
MAX_REQUEST_BYTES = 1024 * 1024
MAX_TEST_RESPONSE_BYTES = 64 * 1024


def _redact_secret_detail(detail: str, secret: str) -> str:
    detail = re.sub(r"(?i)Bearer\s+\S+", "Bearer [已隐藏]", detail)
    if not secret:
        return detail
    if len(secret) < 6:
        return "[已隐藏]" if secret in detail else detail
    encoded = quote(secret, safe="")
    detail = detail.replace(secret, "[已隐藏]")
    if encoded != secret:
        detail = re.sub(re.escape(encoded), "[已隐藏]", detail, flags=re.IGNORECASE)
    for i in range(len(secret) - 5):
        detail = detail.replace(secret[i:i + 6], "[已隐藏]")
    return detail


class ActionError(Exception):
    def __init__(self, code: str, message: str, *, config_written: bool = False):
        super().__init__(message)
        self.code = code
        self.config_written = config_written


class SettingsActions:
    def __init__(self, config_path: Path | str | None = CONFIG):
        self.config_path = Path(config_path) if config_path else None
        self._private_values: list[str] = []

    def redact(self, message: str) -> str:
        for value in sorted(set(self._private_values), key=len, reverse=True):
            if value:
                message = message.replace(value, "[已隐藏]")
        return message

    def remember_private(self, value: str) -> None:
        if value:
            self._private_values.extend((value, repr(value)[1:-1], repr(value.encode("utf-8"))[2:-1]))

    def confirm(self, args):
        update_keys(self.config_path, args["version"], confirm=True)
        return {"updated": True}

    def list_models(self, _args: dict[str, Any]) -> dict[str, Any]:
        presets = [
            {"name": name, "model": model, "endpoint": endpoint}
            for name, model, endpoint in (*KNOWN_PROVIDERS, ("Custom", "", ""))
        ]
        if needs_initialization(self.config_path):
            return {
                "initialized": False,
                "models": [],
                "version": "",
                "presets": presets,
            }
        store = snapshot(self.config_path)
        config = store.config
        try:
            validate_master_key(store.payload.get("master_key"))
            master_valid = True
        except SecretError:
            master_valid = False
        models = []
        for alias, provider in config.models.items():
            try:
                store.key(alias)
                has_key = True
            except ProviderBindingError:
                has_key = False
            models.append({
                "alias": alias,
                "provider": provider.display_provider,
                "upstream_model": provider.upstream_model,
                "api_base": provider.api_base,
                # Text preserves Python's existing timeout conversion/validation.
                "timeout_seconds": str(provider.timeout_seconds),
                "has_key": has_key,
                "pending": alias in store.pending(),
            })
        # Keep the protocol response usable by settings windows opened before this update.
        return {
            "initialized": True,
            "master_valid": master_valid,
            "models": models,
            "version": store.version,
            "presets": presets,
        }

    def init_store(self, args: dict[str, Any]) -> dict[str, Any]:
        first, second = args["first"], args["second"]
        if not first or first != second:
            raise ActionError("invalid_master", "两次输入的口令必须非空且完全一致。")
        try:
            validate_master_key(first)
        except SecretError as exc:
            raise ActionError("invalid_master", str(exc)) from exc
        initialize_store(self.config_path, first)
        return {"initialized": True}

    def save_model(self, args: dict[str, Any]) -> dict[str, Any]:
        alias = args["alias"].strip()
        if not alias.startswith("claude-"):
            raise ActionError("invalid_alias", "模型别名必须以 claude- 开头。")
        original_alias = args.get("original_alias")
        key = args.get("api_key", "").strip()
        try:
            timeout = float(args["timeout_seconds"].strip())
        except ValueError as exc:
            raise ActionError("invalid_timeout", "超时（秒）必须为有效数值。") from exc
        try:
            upsert_model(
                self.config_path,
                alias,
                upstream_model=args["upstream_model"],
                api_base=args["api_base"],
                timeout_seconds=timeout,
                provider_name=args.get("provider_name"),
                original_alias=original_alias,
                rename_key=key, version=args.get("version"),
            )
        except ModelKeyError as exc:
            raise ActionError("key_update_failed", str(exc), config_written=exc.config_written) from exc
        return {"alias": alias, "config_written": True, "key_updated": bool(key)}

    def move_model(self, args: dict[str, Any]) -> dict[str, Any]:
        move_model(self.config_path, args["alias"], args["direction"], args["expected"], version=args.get("version"))
        return {"config_written": True}

    def remove_model(self, args: dict[str, Any]) -> dict[str, Any]:
        alias = args["alias"]
        delete_model(self.config_path, alias, version=args.get("version"))
        return {"alias": alias, "config_written": True}

    def set_master(self, args: dict[str, Any]) -> dict[str, Any]:
        first, second = args["first"], args["second"]
        if not first or first != second:
            raise ActionError("invalid_master", "两次输入的口令必须非空且完全一致。")
        try:
            validate_master_key(first)
        except SecretError as exc:
            raise ActionError("invalid_master", str(exc)) from exc
        update_keys(self.config_path, args.get("version"), master=first)
        return {"updated": True}

    def test_provider(self, args: dict[str, Any]) -> dict[str, Any]:
        alias = args["alias"]
        store = snapshot(self.config_path)
        config = store.config
        provider = config.provider(alias)
        key = store.key(alias)
        self.remember_private(key)
        started = time.perf_counter()
        try:
            with httpx.Client(timeout=httpx.Timeout(30.0, connect=10.0), follow_redirects=False) as client:
                with client.stream(
                    "POST", f"{provider.api_base}/v1/messages",
                    headers={"x-api-key": key, "anthropic-version": "2023-06-01"},
                    json={"model": provider.upstream_model, "max_tokens": 32,
                          "messages": [{"role": "user", "content": "Reply with exactly OK."}]},
                ) as response:
                    code = response.status_code
                    content_type = response.headers.get("content-type", "").lower()
                    body = bytearray()
                    for chunk in response.iter_bytes():
                        body.extend(chunk[:MAX_TEST_RESPONSE_BYTES + 1 - len(body)])
                        if len(body) > MAX_TEST_RESPONSE_BYTES:
                            break
        except httpx.TimeoutException:
            return {"success": False, "message": f"{alias}：连接或响应超时"}
        except httpx.ConnectError:
            return {"success": False, "message": f"{alias}：地址不可达或连接失败"}
        except httpx.HTTPError:
            return {"success": False, "message": f"{alias}：连接失败"}
        elapsed = time.perf_counter() - started
        detail = bytes(body[:MAX_TEST_RESPONSE_BYTES]).decode("utf-8", errors="replace")
        if 200 <= code < 300:
            stripped = detail.strip()
            if code == 204 or not stripped:
                return {"success": False, "message": "上游返回空响应（HTTP 204/空正文），无法确认模型可用"}
            if "text/html" in content_type or stripped.lower().startswith(("<!doctype", "<html")):
                return {"success": False, "message": "上游返回网页内容（非 API JSON），请检查接口地址"}
            try:
                parsed = json.loads(detail) if len(body) <= MAX_TEST_RESPONSE_BYTES else None
            except (ValueError, UnicodeError):
                parsed = None
            if not isinstance(parsed, dict):
                return {"success": False, "message": "上游返回非 JSON 响应，无法确认协议可用"}
            if parsed.get("error"):
                error = self.redact(_redact_secret_detail(json.dumps(parsed["error"], ensure_ascii=False), key))[:300]
                return {"success": False, "message": "上游返回业务错误：" + error}
            return {"success": True, "message": f"{alias}：连接正常，用时 {elapsed:.2f} 秒"}
        # Redact before truncation so a boundary cannot expose part of a key.
        detail = self.redact(_redact_secret_detail(detail, key))[:300]
        reason = ("上游返回重定向（HTTP 3xx），已拒绝跟随" if 300 <= code < 400 else
                  "鉴权失败（HTTP 401/403），请检查 API Key 或权限" if code in (401, 403) else
                  "接口地址或模型不可用（HTTP 404）" if code == 404 else
                  "请求触发限流（HTTP 429），请稍后重试" if code == 429 else
                  "上游服务异常（HTTP 5xx）" if 500 <= code < 600 else f"HTTP {code}")
        return {"success": False, "message": f"{alias}：{reason}，{detail}"}

    def open_log(self, _args: dict[str, Any]) -> dict[str, Any]:
        LOG.parent.mkdir(parents=True, exist_ok=True)
        LOG.touch(exist_ok=True)
        os.startfile(LOG)
        return {"opened": True}

    def get_mode(self, args: dict[str, Any]) -> dict[str, Any]:
        library = Path(args["library_dir"]) if "library_dir" in args else None
        return inspect_desktop_mode(self.config_path, library_dir=library)

    def switch_mode(self, args: dict[str, Any]) -> dict[str, Any]:
        library = Path(args["library_dir"]) if "library_dir" in args else None
        try:
            return switch_desktop_mode(self.config_path, args["target_mode"], library_dir=library)
        except DesktopModeError as exc:
            raise ActionError("mode_switch_failed", self.redact(str(exc))) from exc
        except Exception as exc:
            # Never pass through filesystem errors containing configuration data.
            raise ActionError("mode_switch_failed", "模式切换失败，请检查 Claude 桌面版配置及权限。") from exc

    def get_desktop_sync(self, args: dict[str, Any]) -> dict[str, Any]:
        return inspect_desktop_sync(self.config_path, library_dir=Path(args["library_dir"]) if "library_dir" in args else None)

    def sync_desktop_entry(self, args: dict[str, Any]) -> dict[str, Any]:
        try:
            return sync_desktop_entry(self.config_path, library_dir=Path(args["library_dir"]) if "library_dir" in args else None,
                                      backup_dir=Path(args["backup_dir"]) if "backup_dir" in args else None,
                                      expected_entry_id=args.get("expected_entry_id"), expected_fingerprint=args.get("expected_fingerprint"))
        except DesktopModeError as exc:
            raise ActionError("desktop_sync_failed", self.redact(str(exc))) from exc
        except Exception as exc:
            raise ActionError("desktop_sync_failed", "同步失败，请检查桌面配置和权限。") from exc

    def dispatch(self, action: str, args: dict[str, Any]) -> dict[str, Any]:
        contracts = {
            "confirm": (self.confirm, {"version"}, set()),
            "list": (self.list_models, set(), set()),
            "save_model": (
                self.save_model,
                {"alias", "upstream_model", "api_base", "timeout_seconds"},
                {"api_key", "original_alias", "provider_name"},
            ),
            "delete_model": (self.remove_model, {"alias"}, set()),
            "move_model": (self.move_model, {"alias", "direction", "expected"}, set()),
            "set_master": (self.set_master, {"first", "second"}, set()),
            "init_store": (self.init_store, {"first", "second"}, set()),
            "test_provider": (self.test_provider, {"alias"}, set()),
            "open_log": (self.open_log, set(), set()),
            "get_mode": (self.get_mode, set(), {"library_dir"}),
            "switch_mode": (self.switch_mode, {"target_mode"}, {"library_dir"}),
            "get_desktop_sync": (self.get_desktop_sync, set(), {"library_dir"}),
            "sync_desktop_entry": (self.sync_desktop_entry, set(), {"library_dir", "backup_dir", "expected_entry_id", "expected_fingerprint"}),
        }
        if action not in contracts:
            raise ActionError("unsupported_action", "不支持的界面操作。")
        method, required, optional = contracts[action]
        if action in ("save_model", "move_model", "delete_model", "set_master"):
            required.add("version")
        if set(args) - required - optional or not required.issubset(args):
            raise ActionError("invalid_request", "界面请求字段无效。")
        if action == "move_model":
            order = args["expected"]
            if not isinstance(order, list) or not all(isinstance(alias, str) for alias in order):
                raise ActionError("invalid_request", "模型列表格式无效。")
        if any(not isinstance(value, str) for name, value in args.items() if name != "expected"):
            raise ActionError("invalid_request", "界面请求字段必须为文本。")
        for field in ("api_key", "first", "second"):
            if field in args:
                self.remember_private(args[field])
                self.remember_private(args[field].strip())
        return method(args)


def handle_request(text: str, actions: SettingsActions | None = None) -> dict[str, Any]:
    actions = actions or SettingsActions()
    try:
        request = json.loads(text)
        if (
            not isinstance(request, dict)
            or request.get("protocol") != PROTOCOL
            or not isinstance(request.get("action"), str)
            or not isinstance(request.get("args", {}), dict)
        ):
            raise ActionError("invalid_request", "无法解析界面请求。")
        data = actions.dispatch(request["action"], request.get("args", {}))
        return {"protocol": PROTOCOL, "ok": True, "data": data}
    except (json.JSONDecodeError, UnicodeError):
        error = {"code": "invalid_request", "message": "无法解析界面请求。", "config_written": False}
    except ActionError as exc:
        error = {"code": exc.code, "message": actions.redact(str(exc)), "config_written": exc.config_written}
    except ModelKeyError as exc:
        error = {"code": "storage", "message": actions.redact(str(exc)), "config_written": exc.config_written}
    except ProviderBindingError as exc:
        error = {"code": "binding", "message": actions.redact(str(exc)), "config_written": False}
    except SecretError:
        error = {"code": "storage", "message": "无法读取凭据，请检查 Windows 用户和 DPAPI 备份。", "config_written": False}
    except ConfigError as exc:
        error = {"code": "validation_error", "message": actions.redact(str(exc)), "config_written": False}
    except Exception as exc:
        # Never serialize a traceback, request object, or credential payload.
        error = {"code": "operation_failed",
                 "message": f"操作失败（{type(exc).__name__}）。请检查配置、网络或 Windows DPAPI 存储。",
                 "config_written": False}
    return {"protocol": PROTOCOL, "ok": False, "error": error}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Claude settings stdio bridge")
    parser.add_argument("--config", default=os.environ.get("SWOPWAY_CLAUDE_CONFIG") or os.environ.get("LITE_GATEWAY_CLAUDE_CONFIG"))
    args = parser.parse_args(argv)
    if not args.config:
        parser.error("--config or SWOPWAY_CLAUDE_CONFIG is required")
    logging.disable(logging.CRITICAL)
    raw = sys.stdin.buffer.readline(MAX_REQUEST_BYTES + 1)
    if len(raw) > MAX_REQUEST_BYTES:
        reply = {"protocol": PROTOCOL, "ok": False, "error": {"code": "request_too_large", "message": "界面请求过大。", "config_written": False}}
    else:
        try:
            reply = handle_request(raw.decode("utf-8"), SettingsActions(args.config))
        except UnicodeError:
            reply = handle_request("")
    sys.stdout.buffer.write((json.dumps(reply, ensure_ascii=False) + "\n").encode("utf-8"))
    sys.stdout.buffer.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
