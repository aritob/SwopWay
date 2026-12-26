from __future__ import annotations

import ipaddress
import os
import idna
from dataclasses import dataclass
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

import yaml
from yaml.constructor import ConstructorError
from yaml.nodes import MappingNode


class ConfigError(ValueError):
    """Raised when the gateway configuration is invalid."""


class _UniqueKeyLoader(yaml.SafeLoader):
    pass


def _construct_unique_mapping(loader: _UniqueKeyLoader, node: MappingNode, deep: bool = False):
    mapping: dict[Any, Any] = {}
    for key_node, value_node in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in mapping:
            raise ConstructorError(
                "while constructing a mapping",
                node.start_mark,
                f"found duplicate key {key!r}",
                key_node.start_mark,
            )
        mapping[key] = loader.construct_object(value_node, deep=deep)
    return mapping


_UniqueKeyLoader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG,
    _construct_unique_mapping,
)


KNOWN_PROVIDERS = (
    ("DeepSeek", "deepseek-flash", "https://api.deepseek.com/anthropic"),
    ("GLM", "glm-5.3-flash", "https://open.bigmodel.cn/api/anthropic"),
    ("MiniMax", "MiniMax-M4", "https://api.minimax.cn/anthropic"),
)


@dataclass(frozen=True)
class ProviderConfig:
    alias: str
    upstream_model: str
    api_base: str
    timeout_seconds: float = 300.0
    provider_name: str | None = None

    @property
    def display_provider(self) -> str:
        if self.provider_name is not None:
            return self.provider_name
        return next((name for name, _model, endpoint in KNOWN_PROVIDERS if endpoint == self.api_base), "")


@dataclass(frozen=True)
class GatewayConfig:
    host: str
    port: int
    secrets_backend: str
    secrets_file: Path
    default_anthropic_version: str
    models: dict[str, ProviderConfig]

    @property
    def model_aliases(self) -> tuple[str, ...]:
        return tuple(self.models)

    def provider(self, alias: str) -> ProviderConfig:
        try:
            return self.models[alias]
        except KeyError as exc:
            raise ConfigError(f"unknown model alias: {alias}") from exc


def _require_mapping(value: Any, name: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise ConfigError(f"{name} must be a mapping")
    return value


def _require_nonempty_string(value: Any, name: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ConfigError(f"{name} must be a non-empty string")
    return value.strip()


def _validate_loopback(host: str) -> None:
    if host.lower() == "localhost":
        return
    try:
        if ipaddress.ip_address(host).is_loopback:
            return
    except ValueError:
        pass
    raise ConfigError("server.host must be a loopback address")


def canonical_api_base(api_base: str, alias: str = "") -> str:
    """Validate and normalize an endpoint for credential association."""
    error = f"models.{alias}.api_base must be a valid HTTPS URL without credentials, query or fragment"
    try:
        parsed = urlsplit(api_base)
        host, port = parsed.hostname, parsed.port
        if (parsed.scheme.lower() != "https" or not host or parsed.username is not None
                or parsed.password is not None or "?" in api_base or "#" in api_base
                or any(c.isspace() or ord(c) < 32 for c in api_base)
                or parsed.netloc.endswith(":") or port == 0):
            raise ValueError(error)
        if any(char in host for char in ("%", "\\", "[", "]")):
            raise ValueError(error)
        hostname = host if host.isascii() else idna.encode(host.lower()).decode("ascii")
        if ":" in hostname:
            hostname = f"[{hostname}]"
        authority = hostname + (f":{port}" if port not in (None, 443) else "")
        return f"https://{authority}{parsed.path.rstrip('/')}"
    except (ValueError, UnicodeError) as exc:
        raise ConfigError(error) from exc


def load_config(path: str | Path) -> GatewayConfig:
    config_path = Path(path)
    try:
        with config_path.open("r", encoding="utf-8") as handle:
            raw = yaml.load(handle, Loader=_UniqueKeyLoader)
    except (OSError, yaml.YAMLError) as exc:
        raise ConfigError(f"cannot load config: {exc}") from exc

    top = _require_mapping(raw, "config")
    if top.get("version") != 1:
        raise ConfigError("config.version must be 1")

    server = _require_mapping(top.get("server"), "server")
    host = _require_nonempty_string(server.get("host"), "server.host")
    _validate_loopback(host)

    port = server.get("port")
    if not isinstance(port, int) or isinstance(port, bool) or not 1 <= port <= 65535:
        raise ConfigError("server.port must be an integer from 1 to 65535")

    version = _require_nonempty_string(
        server.get("default_anthropic_version"),
        "server.default_anthropic_version",
    )

    secrets = _require_mapping(top.get("secrets"), "secrets")
    backend = _require_nonempty_string(secrets.get("backend"), "secrets.backend")
    if backend != "dpapi":
        raise ConfigError("secrets.backend must be dpapi")
    secrets_file_raw = _require_nonempty_string(secrets.get("file"), "secrets.file")
    secrets_file = Path(os.path.expandvars(os.path.expanduser(secrets_file_raw)))

    model_block = _require_mapping(top.get("models"), "models")
    if not model_block:
        raise ConfigError("models must not be empty")

    providers: dict[str, ProviderConfig] = {}
    allowed_model_keys = {"upstream_model", "api_base", "timeout_seconds", "provider_name"}
    for raw_alias, raw_provider in model_block.items():
        alias = _require_nonempty_string(raw_alias, "model alias")
        if not alias.startswith("claude-"):
            raise ConfigError(f"model alias must start with claude-: {alias}")
        provider_block = _require_mapping(raw_provider, f"models.{alias}")
        unknown = set(provider_block) - allowed_model_keys
        if unknown:
            raise ConfigError(f"unknown keys for models.{alias}: {sorted(unknown)}")

        provider_name = provider_block.get("provider_name")
        if "provider_name" in provider_block and not isinstance(provider_name, str):
            raise ConfigError(f"models.{alias}.provider_name must be text")
        upstream_model = _require_nonempty_string(
            provider_block.get("upstream_model"),
            f"models.{alias}.upstream_model",
        )
        api_base = _require_nonempty_string(
            provider_block.get("api_base"),
            f"models.{alias}.api_base",
        ).rstrip("/")
        canonical_api_base(api_base, alias)

        timeout = provider_block.get("timeout_seconds", 300)
        if not isinstance(timeout, (int, float)) or isinstance(timeout, bool) or timeout <= 0:
            raise ConfigError(f"models.{alias}.timeout_seconds must be positive")

        if alias in providers:
            raise ConfigError(f"duplicate model alias: {alias}")
        providers[alias] = ProviderConfig(
            alias=alias,
            upstream_model=upstream_model,
            api_base=api_base,
            timeout_seconds=float(timeout),
            provider_name=provider_name.strip() if provider_name is not None else None,
        )

    return GatewayConfig(
        host=host,
        port=port,
        secrets_backend=backend,
        secrets_file=secrets_file,
        default_anthropic_version=version,
        models=providers,
    )

