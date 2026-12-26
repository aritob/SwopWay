import tempfile
import unittest
from pathlib import Path

from gateway.claude.config import ConfigError, canonical_api_base, load_config


VALID = """\
version: 1
server:
  host: 127.0.0.1
  port: 4100
  default_anthropic_version: "2023-06-01"
secrets:
  backend: dpapi
  file: "%LOCALAPPDATA%/LiteGateway/secrets.dpapi"
models:
  claude-test:
    upstream_model: test-model
    api_base: https://example.com/anthropic
    timeout_seconds: 30
"""


class ConfigTests(unittest.TestCase):
    def test_endpoint_canonicalization_and_invalid_urls(self):
        self.assertEqual(canonical_api_base("https://EXAMPLE.com:443/Tenant/"),
                         "https://example.com/Tenant")
        self.assertNotEqual(canonical_api_base("https://example.com/Tenant"),
                            canonical_api_base("https://example.com/tenant"))
        for endpoint in ("https://:443/path", "https://example.com:bad", "https://user@example.com",
                         "https://example.com?", "https://example.com#", "https://example.com:0"):
            with self.subTest(endpoint=endpoint), self.assertRaises(ConfigError):
                canonical_api_base(endpoint)

    def write_config(self, text: str) -> Path:
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        path = Path(root.name) / "config.yaml"
        path.write_text(text, encoding="utf-8")
        return path

    def test_valid_config(self):
        config = load_config(self.write_config(VALID))
        self.assertEqual(config.host, "127.0.0.1")
        self.assertEqual(config.port, 4100)
        self.assertEqual(config.models["claude-test"].upstream_model, "test-model")

    def test_non_loopback_host_is_rejected(self):
        path = self.write_config(VALID.replace("host: 127.0.0.1", "host: 0.0.0.0"))
        with self.assertRaises(ConfigError):
            load_config(path)

    def test_duplicate_keys_are_rejected(self):
        duplicate = VALID + "  claude-test:\n    upstream_model: second\n"
        path = self.write_config(duplicate)
        with self.assertRaises(ConfigError):
            load_config(path)

    def test_unknown_model_key_is_rejected(self):
        invalid = VALID.replace("timeout_seconds: 30", "timeout_seconds: 30\n    typo_key: true")
        path = self.write_config(invalid)
        with self.assertRaises(ConfigError):
            load_config(path)


if __name__ == "__main__":
    unittest.main()

