import tempfile
import unittest
from pathlib import Path

from gateway.claude.secrets import write_dpapi_store
from gateway.claude.config import ConfigError, load_config
from gateway.claude.config_store import delete_model, upsert_model


CONFIG = """\
version: 1
server:
  host: 127.0.0.1
  port: 4100
  default_anthropic_version: "2023-06-01"
secrets:
  backend: dpapi
  file: "%LOCALAPPDATA%/LiteGateway/secrets.dpapi"
models:
  claude-one:
    upstream_model: one
    api_base: https://one.example/anthropic
    timeout_seconds: 30
"""


class ConfigStoreTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / "config.thin.yaml"
        store = self.path.with_suffix(".dpapi")
        write_dpapi_store(store, {"providers": {}, "master_key": "test"})
        self.path.write_text(CONFIG.replace("%LOCALAPPDATA%/LiteGateway/secrets.dpapi", store.as_posix()), encoding="utf-8")

    def test_upsert_adds_model_and_backup(self):
        upsert_model(
            self.path,
            "claude-two",
            upstream_model="two",
            api_base="https://two.example/anthropic",
            timeout_seconds=45, rename_key="test",
        )
        config = load_config(self.path)
        self.assertEqual(config.models["claude-two"].upstream_model, "two")
        self.assertTrue(list((self.path.parent / "backups").glob("config.thin.*.yaml")))

    def test_duplicate_add_does_not_overwrite(self):
        before = self.path.read_bytes()
        with self.assertRaises(ConfigError):
            upsert_model(self.path, " claude-one ", upstream_model="other",
                         api_base="https://other.example", timeout_seconds=30,
                         original_alias="")
        self.assertEqual(self.path.read_bytes(), before)

    def test_invalid_update_does_not_replace_config(self):
        original = self.path.read_text(encoding="utf-8")
        with self.assertRaises(ConfigError):
            upsert_model(
                self.path,
                "claude-two",
                upstream_model="two",
                api_base="http://not-https.example",
                timeout_seconds=45, rename_key="test",
            )
        self.assertEqual(self.path.read_text(encoding="utf-8"), original)

    def test_delete_model(self):
        upsert_model(
            self.path,
            "claude-two",
            upstream_model="two",
            api_base="https://two.example/anthropic",
            timeout_seconds=45, rename_key="test",
        )
        delete_model(self.path, "claude-one")
        self.assertNotIn("claude-one", load_config(self.path).models)

    def test_last_model_cannot_be_deleted(self):
        with self.assertRaises(ConfigError):
            delete_model(self.path, "claude-one")


if __name__ == "__main__":
    unittest.main()
