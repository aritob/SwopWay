import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import yaml

from gateway.claude import desktop_mode, ui_bridge
from gateway.claude.secrets import write_dpapi_store


@unittest.skipUnless(sys.platform == "win32", "Desktop credentials use Windows DPAPI")
class DesktopModeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.library = self.root / "library"
        self.library.mkdir()
        self.config = self.root / "config.yaml"
        self.secrets = self.root / "secrets.dpapi"
        aliases = ("claude-haiku-4-5", "claude-sonnet-5-5", "claude-sonnet-4-5", "claude-opus-4-5")
        config = {"version": 1, "server": {"host": "127.0.0.1", "port": 4100,
                                           "default_anthropic_version": "2023-06-01"},
                  "secrets": {"backend": "dpapi", "file": str(self.secrets)},
                  "models": {alias: {"upstream_model": alias, "api_base": "https://example.com/anthropic"}
                             for alias in aliases}}
        self.config.write_text(yaml.safe_dump(config, sort_keys=False), encoding="utf-8")
        write_dpapi_store(self.secrets, {"master_key": "fixture-master-secret", "providers": {aliases[0]: "fixture-key"},
                                       "provider_endpoints": {aliases[0]: "https://example.com/anthropic"}})

    def inspect(self):
        return desktop_mode.inspect_desktop_mode(self.config, library_dir=self.library, check_policy=False)

    def switch(self, mode):
        return desktop_mode.switch_desktop_mode(self.config, mode, library_dir=self.library, check_policy=False)

    def write_json(self, name, data):
        (self.library / name).write_text(json.dumps(data), encoding="utf-8")

    def entry(self, name="existing", base="http://localhost:4100/", applied=None):
        self.write_json(name + ".json", {"inferenceProvider": "gateway", "inferenceGatewayBaseUrl": base,
                                         "userField": "preserve"})
        self.write_json("_meta.json", {"appliedId": applied, "entries": [{"id": name, "name": "Custom"}],
                                       "extra": "preserve"})

    def test_missing_and_null_are_official_and_existing_entry_is_detected(self):
        self.assertEqual(self.inspect()["mode"], "official")
        self.assertFalse(self.switch("official")["changed"])
        self.entry()
        state = self.inspect()
        self.assertEqual((state["mode"], state["managed_entry_id"]), ("official", "existing"))

    def test_api_official_and_reuse_preserve_existing_documents(self):
        self.entry(applied="existing")
        before = (self.library / "existing.json").read_bytes()
        self.assertEqual(self.inspect()["mode"], "api")
        self.assertTrue(self.switch("official")["changed"])
        meta = json.loads((self.library / "_meta.json").read_text(encoding="utf-8"))
        self.assertIsNone(meta["appliedId"])
        self.assertEqual(meta["entries"], [{"id": "existing", "name": "Custom"}])
        self.assertEqual(meta["extra"], "preserve")
        self.assertEqual((self.library / "existing.json").read_bytes(), before)
        self.assertEqual(self.switch("api")["entry_id"], "existing")
        self.assertEqual((self.library / "existing.json").read_bytes(), before)
        self.assertEqual(self.inspect()["mode"], "api")
        self.assertFalse(self.switch("api")["changed"])

    def test_new_entry_contains_model_tiers_and_master_without_bridge_leak(self):
        actions = ui_bridge.SettingsActions(self.config)
        request = {"protocol": 1, "action": "switch_mode", "args": {"target_mode": "api", "library_dir": str(self.library)}}
        with patch.object(desktop_mode, "detect_policy_managed", return_value=(False, "")):
            reply = ui_bridge.handle_request(json.dumps(request), actions)
            self.assertTrue(reply["ok"], reply)
            status = ui_bridge.handle_request(json.dumps({"protocol": 1, "action": "get_mode",
                                                         "args": {"library_dir": str(self.library)}}), actions)
        self.assertEqual(status["data"]["mode"], "api")
        self.assertNotIn("fixture-master-secret", json.dumps([reply, status]))
        entry = json.loads((self.library / (reply["data"]["entry_id"] + ".json")).read_text(encoding="utf-8"))
        self.assertEqual(entry["inferenceGatewayApiKey"], "fixture-master-secret")
        self.assertEqual(entry["inferenceGatewayBaseUrl"], "http://127.0.0.1:4100")
        self.assertEqual([m["anthropicFamilyTier"] for m in entry["inferenceModels"]], ["haiku", "sonnet", "sonnet", "opus"])
        self.assertEqual([m["isFamilyDefault"] for m in entry["inferenceModels"]], [True, True, False, True])
        self.assertEqual(entry["inferenceModels"][1]["labelOverride"], "Claude Sonnet 5.5")

    def test_external_and_bedrock_are_unmanaged_and_never_overwritten(self):
        for doc in ({"inferenceProvider": "gateway", "inferenceGatewayBaseUrl": "http://example.com:4100"},
                    {"inferenceProvider": "bedrock"}):
            with self.subTest(doc=doc):
                self.entry(applied="existing")
                self.write_json("existing.json", doc)
                before = (self.library / "_meta.json").read_bytes()
                self.assertEqual(self.inspect()["mode"], "unmanaged")
                with self.assertRaises(desktop_mode.DesktopModeError):
                    self.switch("official")
                self.assertEqual((self.library / "_meta.json").read_bytes(), before)

    def test_policy_and_corruption_fail_closed(self):
        self.entry(applied="existing")
        before = (self.library / "_meta.json").read_bytes()
        with patch.object(desktop_mode, "detect_policy_managed", return_value=(True, desktop_mode.POLICY_REASON)):
            self.assertEqual(desktop_mode.inspect_desktop_mode(self.config, library_dir=self.library)["mode"], "policy")
            with self.assertRaises(desktop_mode.DesktopModeError):
                desktop_mode.switch_desktop_mode(self.config, "official", library_dir=self.library)
        self.assertEqual((self.library / "_meta.json").read_bytes(), before)
        for broken in ("{broken", "[]", '{"entries":[],"appliedId":"../bad"}'):
            (self.library / "_meta.json").write_text(broken, encoding="utf-8")
            self.assertEqual(self.inspect()["mode"], "corrupt")
            with self.assertRaises(desktop_mode.DesktopModeError):
                self.switch("api")
            self.assertEqual((self.library / "_meta.json").read_text(encoding="utf-8"), broken)

    def test_missing_or_corrupt_applied_entry_is_corrupt(self):
        self.write_json("_meta.json", {"entries": [], "appliedId": "missing"})
        self.assertEqual(self.inspect()["mode"], "corrupt")
        (self.library / "missing.json").write_text("[]", encoding="utf-8")
        self.assertEqual(self.inspect()["mode"], "corrupt")

    def test_uninitialized_store_and_invalid_binding_are_rejected(self):
        self.secrets.unlink()
        with self.assertRaisesRegex(desktop_mode.DesktopModeError, "请先完成"):
            self.switch("api")
        self.assertFalse((self.library / "_meta.json").exists())
        write_dpapi_store(self.secrets, {"master_key": "fixture-master-secret", "providers": {}, "provider_endpoints": {}})
        with self.assertRaisesRegex(desktop_mode.DesktopModeError, "请先完成"):
            self.switch("api")
        self.assertFalse((self.library / "_meta.json").exists())

    def test_bridge_failures_are_redacted_and_use_mode_error(self):
        actions = ui_bridge.SettingsActions(self.config)
        request = json.dumps({"protocol": 1, "action": "switch_mode", "args": {"target_mode": "api", "library_dir": str(self.library)}})
        with patch.object(ui_bridge, "switch_desktop_mode", side_effect=OSError("fixture-master-secret")):
            reply = ui_bridge.handle_request(request, actions)
        self.assertEqual(reply["error"]["code"], "mode_switch_failed")
        self.assertNotIn("fixture-master-secret", json.dumps(reply))

    def test_external_metadata_change_during_validation_is_preserved(self):
        self.entry()
        original_snapshot = desktop_mode.snapshot
        replacement = '{"entries":[{"id":"external"}],"appliedId":"external"}'

        def change_meta(*args, **kwargs):
            result = original_snapshot(*args, **kwargs)
            (self.library / "_meta.json").write_text(replacement, encoding="utf-8")
            return result

        with patch.object(desktop_mode, "snapshot", side_effect=change_meta):
            with self.assertRaises(desktop_mode.DesktopModeError):
                self.switch("api")
        self.assertEqual((self.library / "_meta.json").read_text(encoding="utf-8"), replacement)

    def test_local_url_requires_exact_safe_origin_and_port(self):
        for url in ("http://127.0.0.1:4100", "http://localhost:4100/"):
            self.assertTrue(desktop_mode.is_local_gateway_entry({"inferenceProvider": "gateway", "inferenceGatewayBaseUrl": url}, 4100))
        for url in ("https://localhost:4100", "http://localhost:4101", "http://user@localhost:4100",
                    "http://localhost:4100/path", "http://localhost:4100?query", "http://example.com:4100"):
            self.assertFalse(desktop_mode.is_local_gateway_entry({"inferenceProvider": "gateway", "inferenceGatewayBaseUrl": url}, 4100))


if __name__ == "__main__":
    unittest.main()
