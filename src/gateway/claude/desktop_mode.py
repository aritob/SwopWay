"""Inspect and switch Claude Desktop's local third-party inference library.

The desktop application must be stopped by the caller before switching or
explicit synchronization. This module never returns credentials to the bridge.
"""
from __future__ import annotations

import json
import hashlib
import os
import re
import sys
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

from ..common.fs import write_json_atomic
from .config import GatewayConfig, load_config
from .config_store import needs_initialization, snapshot
from .secrets import ProviderBindingError, validate_master_key

POLICY_REASON = "检测到系统策略托管的 Claude 推理配置，禁止覆盖。"
CORRUPT_REASON = "Claude 桌面版配置文件 _meta.json 损坏，已暂停切换。"
UNMANAGED_REASON = "检测到自定义第三方推理配置（非本机网关），为保护原有配置已暂停自动切换。"
INITIALIZE_REASON = "请先完成 Claude Code 初始化主口令并至少配置一个可用模型后，再切换为 API接入。"


class DesktopModeError(Exception):
    """A safe, user-visible failure to inspect or switch the desktop mode."""


def default_config_library_dir() -> Path:
    return Path(os.environ.get("LOCALAPPDATA", Path.home())) / "Claude-3p" / "configLibrary"


def detect_policy_managed() -> tuple[bool, str]:
    if sys.platform != "win32":
        return False, ""
    import winreg

    for hive in (winreg.HKEY_LOCAL_MACHINE, winreg.HKEY_CURRENT_USER):
        try:
            with winreg.OpenKey(hive, r"SOFTWARE\Policies\Claude") as key:
                for name in ("inferenceProvider", "inferenceGatewayBaseUrl"):
                    try:
                        value, _ = winreg.QueryValueEx(key, name)
                    except FileNotFoundError:
                        continue
                    if value is not None and str(value).strip():
                        return True, POLICY_REASON
        except FileNotFoundError:
            continue
        except OSError as exc:
            # A policy that cannot be read must not be treated as absent.
            raise DesktopModeError("无法读取 Claude 系统策略，已暂停切换。") from exc
    return False, ""


def is_local_gateway_entry(doc: dict[str, Any], expected_port: int) -> bool:
    if not isinstance(doc, dict) or doc.get("inferenceProvider") != "gateway":
        return False
    value = doc.get("inferenceGatewayBaseUrl")
    if not isinstance(value, str):
        return False
    try:
        url = urlsplit(value)
        return (url.scheme == "http" and url.hostname in ("127.0.0.1", "localhost")
                and url.port == expected_port and url.username is None and url.password is None
                and url.path in ("", "/") and not url.query and not url.fragment)
    except ValueError:
        return False


def _entry_path(library: Path, entry_id: Any) -> Path | None:
    if not isinstance(entry_id, str) or not entry_id or entry_id in (".", ".."):
        return None
    if any(char in entry_id for char in '\\/:*?"<>|') or entry_id[-1] in (" ", "."):
        return None
    return library / (entry_id + ".json")


def _read_object(path: Path) -> dict[str, Any]:
    with path.open("r", encoding="utf-8-sig") as handle:
        value = json.load(handle)
    if not isinstance(value, dict):
        raise ValueError("not an object")
    return value


def _read_meta_bytes(path: Path) -> bytes | None:
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise DesktopModeError("无法读取 Claude 桌面版配置，已暂停切换。") from exc


def _verify_meta_unchanged(path: Path, original: bytes | None) -> None:
    if _read_meta_bytes(path) != original:
        raise DesktopModeError("Claude 桌面版配置已变化，请刷新后重试。")


def inspect_desktop_mode(config_path: Path, *, library_dir: Path | None = None,
                         check_policy: bool = True) -> dict[str, Any]:
    library = Path(library_dir) if library_dir is not None else default_config_library_dir()
    result = {"mode": "official", "can_switch": True, "reason": "",
              "applied_id": None, "managed_entry_id": None}
    if check_policy:
        try:
            managed, reason = detect_policy_managed()
        except DesktopModeError as exc:
            return {**result, "mode": "policy", "can_switch": False, "reason": str(exc)}
        if managed:
            return {**result, "mode": "policy", "can_switch": False, "reason": reason}

    meta_path = library / "_meta.json"
    if not meta_path.exists():
        return result
    try:
        meta = _read_object(meta_path)
        entries = meta.get("entries")
        applied = meta.get("appliedId")
        if not isinstance(entries, list) or (applied is not None and not isinstance(applied, str)):
            raise ValueError("invalid metadata")
        if applied == "":
            applied = None
        if applied is not None and _entry_path(library, applied) is None:
            raise ValueError("invalid applied id")
        config = Path(config_path)
        port = load_config(config).port if config.exists() else 4100
        if applied is not None:
            applied_doc = _read_object(_entry_path(library, applied))
            if not is_local_gateway_entry(applied_doc, port):
                return {**result, "mode": "unmanaged", "can_switch": False,
                        "reason": UNMANAGED_REASON, "applied_id": applied}
            return {**result, "mode": "api", "applied_id": applied, "managed_entry_id": applied}
        for row in entries:
            entry_id = row.get("id") if isinstance(row, dict) else None
            path = _entry_path(library, entry_id)
            if path is None:
                continue
            try:
                doc = _read_object(path)
            except (OSError, ValueError, UnicodeError):
                continue
            if is_local_gateway_entry(doc, port):
                result["managed_entry_id"] = entry_id
                break
        return result
    except (OSError, ValueError, UnicodeError, TypeError):
        return {**result, "mode": "corrupt", "can_switch": False, "reason": CORRUPT_REASON}


def _model_label(alias: str) -> str:
    words = alias.split("-")
    tail = []
    while words and words[-1].isdigit():
        tail.insert(0, words.pop())
    return " ".join([*(word.capitalize() for word in words), *([".".join(tail)] if tail else [])])


def build_local_gateway_entry(config: GatewayConfig, master_key: str) -> dict[str, Any]:
    models = []
    seen: set[str] = set()
    for alias in config.models:
        name = alias.lower()
        tier = "haiku" if "haiku" in name else "opus" if "opus" in name else "sonnet"
        label = _model_label(alias)
        models.append({"name": alias, "labelOverride": label, "anthropicFamilyTier": tier,
                       "isFamilyDefault": tier not in seen, "behavesAs": label, "maxEffort": "max"})
        seen.add(tier)
    return {"inferenceProvider": "gateway", "inferenceCredentialKind": "static",
            "inferenceGatewayBaseUrl": f"http://127.0.0.1:{config.port}",
            "inferenceGatewayApiKey": master_key, "inferenceModels": models}


def default_desktop_backup_dir() -> Path:
    return Path(os.environ.get("LOCALAPPDATA", Path.home())) / "LiteGateway" / "backups" / "claude-3p"


def _compute_sync_fingerprint(entry_id: str, meta_bytes: bytes | None, entry_bytes: bytes,
                              config_version: str, master_mismatch: bool, target_models: list[str]) -> str:
    digest = hashlib.sha256()
    for value in (entry_id.encode(), meta_bytes or b"", entry_bytes, config_version.encode(),
                  json.dumps([master_mismatch, target_models], ensure_ascii=False).encode()):
        digest.update(len(value).to_bytes(8, "big"))
        digest.update(value)
    return digest.hexdigest()


def _prune_entry_backups(backup_dir: Path, entry_id: str, keep: int = 3) -> None:
    # Match literal entry IDs, never glob metacharacters supplied by a user.
    pattern = re.compile(re.escape(entry_id) + r"\.\d{8}T\d{12}\.[0-9a-f]{32}\.json\.bak\Z")
    backups = sorted((p for p in backup_dir.iterdir() if p.is_file() and pattern.fullmatch(p.name)
                      and not p.is_symlink()),
                     key=lambda p: p.name, reverse=True)
    for path in backups[keep:]:
        path.unlink()


def inspect_desktop_sync(config_path: Path, *, library_dir: Path | None = None,
                         check_policy: bool = True) -> dict[str, Any]:
    library = Path(library_dir) if library_dir is not None else default_config_library_dir()
    state = inspect_desktop_mode(config_path, library_dir=library, check_policy=check_policy)
    if not state["can_switch"]:
        return {"status": "blocked", "can_sync": False, "reason": state["reason"]}
    entry_id = state["managed_entry_id"]
    if entry_id is None:
        return {"status": "no_entry", "can_sync": False, "reason": "尚未创建本机网关桌面条目，切换至 API接入 时将自动创建。"}
    try:
        if not Path(config_path).exists() or needs_initialization(config_path):
            return {"status": "uninitialized", "can_sync": False, "reason": INITIALIZE_REASON}
        store = snapshot(config_path, readonly=True)
        master = validate_master_key(store.payload.get("master_key"))
    except Exception:
        return {"status": "uninitialized", "can_sync": False, "reason": INITIALIZE_REASON}
    try:
        entry_bytes = _read_meta_bytes(_entry_path(library, entry_id))
        if entry_bytes is None:
            raise ValueError("missing entry")
        entry = json.loads(entry_bytes.decode("utf-8-sig"))
        if not isinstance(entry, dict):
            raise ValueError("not an object")
    except (OSError, ValueError, UnicodeError, TypeError, DesktopModeError):
        return {"status": "corrupt", "can_sync": False, "reason": CORRUPT_REASON}
    models = entry.get("inferenceModels")
    existing = [m["name"] for m in models if isinstance(m, dict) and isinstance(m.get("name"), str)] if isinstance(models, list) else []
    target = list(store.config.models)
    added = [m for m in target if m not in set(existing)]
    removed = [m for m in existing if m not in set(target)]
    reordered = not added and not removed and existing != target
    mismatch = entry.get("inferenceGatewayApiKey") != master
    parts = []
    if mismatch: parts.append("主口令已变更")
    if added: parts.append(f"新增 {len(added)} 个模型")
    if removed: parts.append(f"移除 {len(removed)} 个模型")
    if reordered: parts.append("模型顺序已调整")
    fingerprint = _compute_sync_fingerprint(entry_id, _read_meta_bytes(library / "_meta.json"),
                                            entry_bytes,
                                            store.version, mismatch, target) if parts else ""
    return {"status": "out_of_sync" if parts else "in_sync", "can_sync": True, "entry_id": entry_id.replace(master, "[已隐藏]"),
            "preview_fingerprint": fingerprint,
            "master_key_mismatch": mismatch, "models_added": [m.replace(master, "[已隐藏]") for m in added],
            "models_removed": [m.replace(master, "[已隐藏]") for m in removed],
            "models_reordered": reordered, "summary": "；".join(parts) if parts else "已与当前网关配置同步"}


def merge_local_gateway_entry(existing_doc: dict[str, Any], config: GatewayConfig, master_key: str) -> dict[str, Any]:
    result = dict(existing_doc)
    result.update(inferenceProvider="gateway", inferenceCredentialKind="static", inferenceGatewayApiKey=master_key)
    old = existing_doc.get("inferenceModels")
    by_name = {item["name"]: item for item in old if isinstance(item, dict) and isinstance(item.get("name"), str)} if isinstance(old, list) else {}
    defaults = build_local_gateway_entry(config, master_key)["inferenceModels"]
    models = [dict(by_name.get(item["name"], item)) for item in defaults]
    tiers = {}
    for item in models:
        tier = item.get("anthropicFamilyTier")
        if tier is not None:
            tiers.setdefault(tier, []).append(item)
    for items in tiers.values():
        chosen = next((item for item in items if item.get("isFamilyDefault") is True), items[0])
        for item in items:
            item["isFamilyDefault"] = item is chosen
    result["inferenceModels"] = models
    return result


def sync_desktop_entry(config_path: Path, *, library_dir: Path | None = None,
                       backup_dir: Path | None = None, check_policy: bool = True,
                       expected_entry_id: str | None = None, expected_fingerprint: str | None = None) -> dict[str, Any]:
    library = Path(library_dir) if library_dir is not None else default_config_library_dir()
    meta_path = library / "_meta.json"
    original_meta = _read_meta_bytes(meta_path)
    initial = inspect_desktop_mode(config_path, library_dir=library, check_policy=check_policy)
    entry_id = initial.get("managed_entry_id")
    entry_path = _entry_path(library, entry_id)
    original_entry = _read_meta_bytes(entry_path) if entry_path is not None else None
    status = inspect_desktop_sync(config_path, library_dir=library, check_policy=check_policy)
    current = inspect_desktop_mode(config_path, library_dir=library, check_policy=check_policy)
    # The public ID may be redacted when it contains a credential.  Compare
    # the same safe representation shown in the preview; the fingerprint
    # independently binds the original ID and entry bytes.
    if ((expected_entry_id is not None and status.get("entry_id") != expected_entry_id) or
            (expected_fingerprint is not None and status.get("preview_fingerprint") != expected_fingerprint)):
        raise DesktopModeError("配置或目标桌面条目在确认后已变化，请刷新预览后重新同步。")
    if not status.get("can_sync") or status.get("status") not in ("in_sync", "out_of_sync") or current.get("managed_entry_id") != entry_id:
        raise DesktopModeError(status.get("reason") or "Claude 桌面版配置已变化，请刷新后重试。")
    if status["status"] == "in_sync":
        return {"synced": False, "changed": False, "entry_id": status["entry_id"], "message": "Claude 桌面应用配置已是最新，无需同步。"}
    store = snapshot(config_path, readonly=True)
    master = validate_master_key(store.payload.get("master_key"))
    if expected_fingerprint is not None:
        entry_doc = json.loads(original_entry.decode("utf-8-sig"))
        fingerprint = _compute_sync_fingerprint(entry_id, original_meta, original_entry, store.version,
                    entry_doc.get("inferenceGatewayApiKey") != master, list(store.config.models))
        if fingerprint != expected_fingerprint:
            raise DesktopModeError("配置或目标桌面条目在确认后已变化，请刷新预览后重新同步。")
    merged = merge_local_gateway_entry(json.loads(original_entry.decode("utf-8-sig")), store.config, master)
    _verify_meta_unchanged(meta_path, original_meta)
    if _read_meta_bytes(entry_path) != original_entry:
        raise DesktopModeError("Claude 桌面版配置已变化，请刷新后重试。")
    backups = Path(backup_dir) if backup_dir is not None else default_desktop_backup_dir()
    resolved_library = library.resolve()
    resolved_backups = backups.resolve()
    if resolved_backups == resolved_library or resolved_library in resolved_backups.parents:
        raise DesktopModeError("备份目录不能位于 Claude 桌面配置目录内。")
    backups.mkdir(parents=True, exist_ok=True)
    backup = backups / f"{entry_id}.{datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S%f')}.{uuid.uuid4().hex}.json.bak"
    with backup.open("xb") as handle:
        handle.write(original_entry)
    _prune_entry_backups(backups, entry_id)
    _verify_meta_unchanged(meta_path, original_meta)
    if _read_meta_bytes(entry_path) != original_entry:
        raise DesktopModeError("Claude 桌面版配置已变化，请刷新后重试。")
    write_json_atomic(entry_path, merged, indent=2)
    return {"synced": True, "changed": True, "entry_id": entry_id.replace(master, "[已隐藏]"),
            "backup_path": str(backup).replace(master, "[已隐藏]"), "summary": status["summary"]}


def switch_desktop_mode(config_path: Path, target_mode: str, *, library_dir: Path | None = None,
                        check_policy: bool = True) -> dict[str, Any]:
    if target_mode not in ("official", "api"):
        raise DesktopModeError("无效的 Claude Code 运行模式。")
    library = Path(library_dir) if library_dir is not None else default_config_library_dir()
    meta_path = library / "_meta.json"
    original_meta = _read_meta_bytes(meta_path)
    state = inspect_desktop_mode(config_path, library_dir=library, check_policy=check_policy)
    if not state["can_switch"]:
        raise DesktopModeError(state["reason"])
    _verify_meta_unchanged(meta_path, original_meta)
    if target_mode == "official":
        if state["applied_id"] is None:
            return {"mode": "official", "changed": False}
        meta = json.loads(original_meta.decode("utf-8-sig"))
        meta["appliedId"] = None
        _verify_meta_unchanged(meta_path, original_meta)
        write_json_atomic(meta_path, meta, indent=2)
        return {"mode": "official", "changed": True}

    try:
        if not Path(config_path).exists() or needs_initialization(config_path):
            raise DesktopModeError(INITIALIZE_REASON)
        store = snapshot(config_path, readonly=True)
        master = validate_master_key(store.payload.get("master_key"))
        available = False
        for alias in store.config.models:
            try:
                store.key(alias)
                available = True
                break
            except ProviderBindingError:
                continue
        if not available:
            raise DesktopModeError(INITIALIZE_REASON)
    except DesktopModeError:
        raise
    except Exception as exc:
        raise DesktopModeError(INITIALIZE_REASON) from exc

    _verify_meta_unchanged(meta_path, original_meta)
    entry_id = state["managed_entry_id"]
    if state["applied_id"] == entry_id and entry_id is not None:
        return {"mode": "api", "changed": False, "entry_id": entry_id}
    meta = json.loads(original_meta.decode("utf-8-sig")) if original_meta is not None else {"appliedId": None, "entries": []}
    created = False
    if entry_id is None:
        entry_id = str(uuid.uuid4())
        write_json_atomic(library / (entry_id + ".json"), build_local_gateway_entry(store.config, master), indent=2)
        meta["entries"].append({"id": entry_id, "name": "Lite Gateway"})
        created = True
    meta["appliedId"] = entry_id
    _verify_meta_unchanged(meta_path, original_meta)
    write_json_atomic(meta_path, meta, indent=2)
    result = {"mode": "api", "changed": True, "entry_id": entry_id}
    if created:
        result["created"] = True
    return result
