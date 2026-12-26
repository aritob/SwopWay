from __future__ import annotations

import json
import os
import tempfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Protocol

from .config import canonical_api_base


class SecretError(RuntimeError):
    """Raised when secrets cannot be loaded or validated."""


class ProviderBindingError(SecretError):
    """A provider credential is missing or is not bound to the target endpoint."""


def bound_provider_key(payload: dict[str, object], alias: str, endpoint: str) -> str:
    """Return a key only when its explicitly stored endpoint matches the target.

    Missing bindings in legacy stores are intentionally not inferred from config.
    """
    providers = payload.get("providers")
    bindings = payload.get("provider_endpoints")
    if not isinstance(providers, dict) or not isinstance(bindings, dict):
        raise ProviderBindingError(f"{alias} 的 Key 或端点关联缺失，请重新录入或核对。")
    value, bound = providers.get(alias), bindings.get(alias)
    if not isinstance(value, str) or not value:
        raise ProviderBindingError(f"{alias} 未配置 API Key，请重新录入。")
    if value != value.strip() or not value.isascii() or not value.isprintable():
        raise ProviderBindingError(f"{alias} 的 API Key 格式无效，请重新录入。")
    if not isinstance(bound, str):
        raise ProviderBindingError(f"{alias} 请核对旧 Key 的端点或重新录入。")
    try:
        matches = canonical_api_base(bound, alias) == canonical_api_base(endpoint, alias)
    except ValueError as exc:
        raise ProviderBindingError(f"{alias} 的端点关联无效，请重新核对。") from exc
    if not matches:
        raise ProviderBindingError(f"{alias} 的 Key 与目标端点不匹配，请重新录入或核对。")
    return value


def validate_master_key(value: str) -> str:
    if (not isinstance(value, str) or not value or value != value.strip()
            or any(not 32 <= ord(char) <= 126 for char in value)):
        raise SecretError("主口令须为可打印 ASCII，不能以空格开头或结尾。")
    return value


class SecretStore(Protocol):
    def get_master_key(self) -> str: ...

    def get_provider_key(self, alias: str, endpoint: str) -> str: ...


@dataclass(frozen=True)
class MemorySecretStore:
    master_key: str
    provider_keys: dict[str, str]

    def get_master_key(self) -> str:
        return self.master_key

    def get_provider_key(self, alias: str, endpoint: str) -> str:
        try:
            return self.provider_keys[alias]
        except KeyError as exc:
            raise ProviderBindingError(f"no provider key configured for {alias}") from exc


def protect_bytes(data: bytes) -> bytes:
    from ..common.dpapi import protect_bytes as protect
    return protect(data, description="Lite Gateway thin secrets")


def unprotect_bytes(data: bytes) -> bytes:
    try:
        from ..common.dpapi import unprotect_bytes as unprotect
        return unprotect(data)
    except Exception as exc:
        raise SecretError("无法解密凭据，请检查 Windows 用户和加密备份。") from exc


def write_dpapi_store(path: str | Path, secrets: dict[str, object]) -> None:
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(secrets, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    encrypted = protect_bytes(payload)
    fd, name = tempfile.mkstemp(prefix="secrets.", suffix=".dpapi", dir=target.parent)
    temporary = Path(name)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(encrypted)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, target)
    finally:
        temporary.unlink(missing_ok=True)


def read_dpapi_store(path: str | Path) -> dict[str, object]:
    target = Path(path)
    try:
        payload = unprotect_bytes(target.read_bytes())
        value = json.loads(payload.decode("utf-8"))
    except (OSError, ValueError) as exc:
        raise SecretError(f"cannot load DPAPI secret store: {exc}") from exc
    if not isinstance(value, dict):
        raise SecretError("DPAPI secret store must contain an object")
    return value


@dataclass
class DpapiSecretStore:
    path: Path
    _payload: dict[str, object] | None = field(default=None, init=False, repr=False)

    def _load(self) -> dict[str, object]:
        if self._payload is None:
            self._payload = read_dpapi_store(self.path)
        return self._payload

    def get_master_key(self) -> str:
        value = self._load().get("master_key")
        if not isinstance(value, str) or not value:
            raise SecretError("master_key missing from DPAPI secret store")
        return validate_master_key(value)

    def get_provider_key(self, alias: str, endpoint: str) -> str:
        return bound_provider_key(self._load(), alias, endpoint)
