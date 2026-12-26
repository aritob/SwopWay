from __future__ import annotations

import copy
import hashlib
import os
import shutil
import tempfile
import uuid
from contextlib import contextmanager
from datetime import datetime
from functools import wraps
from pathlib import Path

import yaml

from ..common.win32_lock import NamedMutex, store_mutex_name
from .config import ConfigError, canonical_api_base, load_config
from .secrets import SecretError, bound_provider_key, read_dpapi_store, validate_master_key, write_dpapi_store

LOCK_TIMEOUT_MS = 5000

DEFAULT_INITIAL_CONFIG = """version: 1
server:
  host: 127.0.0.1
  port: 4100
  default_anthropic_version: "2023-06-01"
secrets:
  backend: dpapi
  file: "%LOCALAPPDATA%/LiteGateway/secrets.dpapi"
models:
  claude-example:
    upstream_model: example-model
    api_base: https://example.com/anthropic
    timeout_seconds: 300
"""


class ModelKeyError(SecretError):
    def __init__(self, message: str, *, config_written: bool = False):
        super().__init__(message)
        self.config_written = config_written


def _default_secrets_file() -> Path:
    return Path(os.path.expandvars(os.path.expanduser("%LOCALAPPDATA%/LiteGateway/secrets.dpapi"))).resolve()


def needs_initialization(path: str | Path) -> bool:
    config_path = Path(path).resolve()
    if not config_path.exists():
        return True
    config = load_config(config_path)
    store = config.secrets_file.resolve()
    journal = store.with_name(store.name + ".pending")
    return not store.exists() and not journal.exists()


def initialize_store(path: str | Path, master: str) -> None:
    validated = validate_master_key(master)
    config_path = Path(path).resolve()
    config_exists = config_path.exists()
    store = load_config(config_path).secrets_file.resolve() if config_exists else _default_secrets_file()
    mutex = NamedMutex(store_mutex_name(store))
    try:
        if not mutex.acquire(LOCK_TIMEOUT_MS):
            raise ModelKeyError("存储繁忙，请稍后重试。")
        journal = store.with_name(store.name + ".pending")
        if journal.exists() or store.exists():
            raise ModelKeyError("凭据库已存在或存在待恢复事务，禁止覆盖初始化。")
        config_exists = config_path.exists()
        if config_exists:
            resolved_store = load_config(config_path).secrets_file.resolve()
            if resolved_store != store:
                raise ModelKeyError("配置中的凭据库路径已变化，请重试。")
        created_config = False
        temp_path: Path | None = None
        try:
            if not config_exists:
                config_path.parent.mkdir(parents=True, exist_ok=True)
                fd, temp_name = tempfile.mkstemp(prefix="config.thin.", suffix=".tmp", dir=config_path.parent)
                temp_path = Path(temp_name)
                with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
                    handle.write(DEFAULT_INITIAL_CONFIG)
                    handle.flush()
                    os.fsync(handle.fileno())
                load_config(temp_path)
                os.replace(temp_path, config_path)
                temp_path = None
                created_config = True
                load_config(config_path)
            store.parent.mkdir(parents=True, exist_ok=True)
            payload = {
                "master_key": validated,
                "providers": {},
                "provider_endpoints": {},
                "revision": uuid.uuid4().hex,
            }
            write_dpapi_store(store, payload)
            if read_dpapi_store(store) != payload:
                raise ModelKeyError("初始化凭据库复核失败。")
        except Exception:
            if temp_path is not None:
                temp_path.unlink(missing_ok=True)
            if created_config and not store.exists():
                config_path.unlink(missing_ok=True)
            raise
    finally:
        mutex.close()


def fingerprint(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def recover(path, store, journal):
    try:
        record = read_dpapi_store(journal)
        if (record["before"] == record["after"] or not isinstance(record["old"], dict)
                or not isinstance(record["new"], dict) or not record["new"].get("revision")):
            raise ValueError
        if record["path"] != str(path) or record["store"] != str(store):
            raise ValueError
        current = read_dpapi_store(store)
        if current not in (record["old"], record["new"]):
            raise ValueError
        target = {record["before"]: record["old"], record["after"]: record["new"]}[fingerprint(path)]
        if current != target:
            write_dpapi_store(store, target)
        if read_dpapi_store(store) != target:
            raise ValueError
        journal.unlink()
    except Exception as exc:
        raise ModelKeyError("事务待恢复，请保留配置、凭据库和 .pending 文件并检查版本与权限。") from exc


@contextmanager
def locked(path, *, readonly=False, version=None):
    path = Path(path).resolve()
    store = load_config(path).secrets_file.resolve()
    mutex = NamedMutex(store_mutex_name(store))
    try:
        if not mutex.acquire(LOCK_TIMEOUT_MS):
            raise ModelKeyError("存储繁忙，请稍后重试。")
        journal = store.with_name(store.name + ".pending")
        if journal.exists():
            if readonly:
                raise ModelKeyError("存在待恢复事务，请先执行 recover。")
            recover(path, store, journal)
        before = fingerprint(path)
        config = load_config(path)
        if config.secrets_file.resolve() != store or fingerprint(path) != before:
            raise ConfigError("配置已变化，请刷新。")
        payload = read_dpapi_store(store)
        original = copy.deepcopy(payload)
        for field in ("providers", "provider_endpoints"):
            if not isinstance(payload.setdefault(field, {}), dict):
                raise ModelKeyError("凭据库结构损坏。")
        try:
            revision = uuid.UUID(hex=payload["revision"]) if "revision" in payload else store.stat().st_mtime_ns
        except (TypeError, ValueError, AttributeError) as exc:
            raise ModelKeyError("凭据修订号损坏。") from exc
        token = f"{before}.{revision}"
        if version is not None and token != version:
            raise ConfigError("配置或凭据已变化，请刷新后重新核对。")
        yield State(path, config, store, journal, payload, token, original)
    finally:
        mutex.close()


class State:
    def __init__(self, path, config, store, journal, payload, version, original):
        self.original = original
        self.path, self.config, self.store = path, config, store
        self.journal, self.payload, self.version = journal, payload, version
        self.old = copy.deepcopy(payload)
        self.raw = yaml.safe_load(path.read_text(encoding="utf8"))
        if fingerprint(path) != version.split(".")[0]:
            raise ConfigError("配置已变化，请刷新。")
        self.raw["models"] = {k.strip(): v for k, v in self.raw["models"].items()}

    def key(self, alias):
        return bound_provider_key(self.payload, alias, self.config.provider(alias).api_base)

    def pending(self):
        return [name for name in self.config.models if name in self.payload["providers"]
                and name not in self.payload["provider_endpoints"]]

    def remove(self, alias):
        for field in ("providers", "provider_endpoints"):
            self.payload[field].pop(alias, None)

    def bind(self, alias, endpoint, key):
        self.payload["providers"][alias] = key
        self.payload["provider_endpoints"][alias] = canonical_api_base(endpoint)
        bound_provider_key(self.payload, alias, endpoint)

    def commit(self, temp=None):
        before = self.version.split(".")[0]
        after = fingerprint(temp) if temp else before
        changed = self.payload != self.old
        current = read_dpapi_store(self.store)
        if fingerprint(self.path) != before or current != self.original:
            raise ConfigError("配置或凭据已变化，请刷新。")
        try:
            if changed:
                self.payload["revision"] = uuid.uuid4().hex
                if before != after:
                    record = dict(path=str(self.path), store=str(self.store), before=before,
                                  after=after, old=self.original, new=self.payload)
                    write_dpapi_store(self.journal, record)
                    if read_dpapi_store(self.journal) != record:
                        raise ValueError
                write_dpapi_store(self.store, self.payload)
            if before != after:
                if fingerprint(self.path) != before:
                    raise ValueError
                os.replace(temp, self.path)
            expected = self.payload if changed else self.original
            if fingerprint(self.path) != after or read_dpapi_store(self.store) != expected:
                raise ValueError
            if self.journal.exists():
                self.journal.unlink()
        except Exception as exc:
            if before == after:
                raise ModelKeyError("凭据写入或复核失败，请刷新核对当前状态。") from exc
            committed = fingerprint(self.path) == after
            if committed:
                raise ModelKeyError("配置已提交，待复核清理，请执行 recover。", config_written=True) from exc
            if self.journal.exists():
                recover(self.path, self.store, self.journal)
            raise ModelKeyError("保存失败，请刷新核对，双文件更改已回滚。") from exc


def snapshot(path, *, readonly=True, version=None):
    with locked(path, readonly=readonly, version=version) as state:
        return state


def transaction(method):
    @wraps(method)
    def update(path, *args, version=None, **kwargs):
        with locked(path, version=version) as state:
            method(state, *args, **kwargs)
            _write_validated(state)
    return update


def update_keys(path, version, *, master=None, alias=None, key=None, confirm=False):
    with locked(path, version=version) as state:
        if master is not None:
            state.payload["master_key"] = validate_master_key(master)
        if alias is not None:
            if key is None:
                state.remove(alias)
            else:
                state.bind(alias, state.config.provider(alias).api_base, key)
        if confirm:
            for name in state.pending():
                state.bind(name, state.config.provider(name).api_base, state.payload["providers"][name])
        if confirm and state.old != state.payload:
            backup = state.store.with_name(state.store.name + "." + uuid.uuid4().hex + ".bak")
            backup.write_bytes(state.store.read_bytes())
            if read_dpapi_store(backup) != state.original:
                raise ModelKeyError("密文备份校验失败。")
        state.commit()


def _write_validated(state):
    path, raw = state.path, state.raw
    path.parent.mkdir(parents=True, exist_ok=True)
    backup_dir = path.parent / "backups"
    backup_dir.mkdir(parents=True, exist_ok=True)

    serialized = yaml.safe_dump(raw, allow_unicode=True, sort_keys=False)
    fd, temp_name = tempfile.mkstemp(prefix="config.thin.", suffix=".tmp", dir=path.parent)
    temp_path = Path(temp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(serialized)
            handle.flush()
            os.fsync(handle.fileno())
        load_config(temp_path)
        if path.exists():
            stamp = datetime.now().strftime("%Y%m%d-%H%M%S-%f")
            backup = backup_dir / f"config.thin.{stamp}.yaml"
            shutil.copy2(path, backup)
            if fingerprint(backup) != state.version.split(".")[0]:
                raise ConfigError("配置备份不一致，请重新加载。")
        state.commit(temp_path)
    finally:
        temp_path.unlink(missing_ok=True)


@transaction
def upsert_model(
    state: State,
    alias: str,
    *,
    upstream_model: str,
    api_base: str,
    timeout_seconds: float,
    provider_name: str | None = None,
    original_alias: str | None = None,
    rename_key: str = "",
) -> None:
    alias = alias.strip()
    original_alias = (original_alias or "").strip() or None
    raw = state.raw
    models = raw.get("models")
    if not isinstance(models, dict):
        raise ConfigError("models must be a mapping")
    if original_alias is None and any(isinstance(name, str) and name.strip() == alias for name in models):
        raise ConfigError(f"模型别名已存在：{alias}")
    entry = {
        "upstream_model": upstream_model.strip(),
        "api_base": api_base.strip().rstrip("/"),
        "timeout_seconds": timeout_seconds,
    }
    if original_alias is not None and original_alias not in models:
        raise ConfigError(f"原模型别名已不存在：{original_alias}")
    previous = models.get(original_alias or alias, {})
    if provider_name is not None:
        entry["provider_name"] = provider_name.strip()
    elif isinstance(previous, dict) and "provider_name" in previous:
        entry["provider_name"] = previous["provider_name"]
    if alias != original_alias and alias in models:
        raise ConfigError(f"模型别名已存在：{alias}")
    endpoint = canonical_api_base(entry["api_base"])
    key = rename_key.strip()
    if not key:
        if not original_alias or canonical_api_base(state.config.provider(original_alias).api_base) != endpoint:
            raise ModelKeyError("新增或变更端点必须输入 API Key。")
        key = state.key(original_alias)
    if original_alias:
        state.remove(original_alias)
        raw["models"] = {
            (alias if name == original_alias else name): (entry if name == original_alias else value)
            for name, value in models.items()
        }
    else:
        models[alias] = entry
    state.bind(alias, endpoint, key)


@transaction
def move_model(state: State, alias: str, direction: str, expected: list[str]) -> None:
    raw = state.raw
    models = raw.get("models")
    if not isinstance(models, dict) or list(models) != expected or alias not in models:
        raise ConfigError("模型列表已变化，请重新加载后再排序。")
    if direction not in ("up", "down"):
        raise ConfigError("排序方向无效。")
    order = list(models)
    index = order.index(alias)
    target = index + (-1 if direction == "up" else 1)
    if not 0 <= target < len(order):
        raise ConfigError("模型已在列表边界。")
    order[index], order[target] = order[target], order[index]
    raw["models"] = {name: models[name] for name in order}


@transaction
def delete_model(state: State, alias: str) -> None:
    raw = state.raw
    models = raw.get("models")
    if not isinstance(models, dict):
        raise ConfigError("models must be a mapping")
    if alias not in models:
        raise ConfigError(f"unknown model alias: {alias}")
    if len(models) == 1:
        raise ConfigError("cannot delete the last model")
    del models[alias]
    state.remove(alias)

