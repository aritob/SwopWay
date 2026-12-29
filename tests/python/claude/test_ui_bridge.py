import io
import json
import logging
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx
import yaml

from gateway.claude.config import load_config
from gateway.claude.secrets import read_dpapi_store, write_dpapi_store
from gateway.claude import config_store, ui_bridge


@unittest.skipUnless(sys.platform == "win32", "UI credentials use Windows DPAPI")
class UiBridgeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.path = self.root / "config.thin.yaml"
        self.secrets = self.root / "fixture.dpapi"
        self.payload = {
            "master_key": "fixture-master-only",
            "provider_endpoints": dict.fromkeys(("claude-one", "claude-two"), "https://example.com/anthropic"),
            "providers": {"claude-one": "fixture-provider-one", "claude-two": "fixture-provider-two"},
        }
        write_dpapi_store(self.secrets, self.payload)
        config = {
            "version": 1,
            "server": {"host": "127.0.0.1", "port": 4100, "default_anthropic_version": "2023-06-01"},
            "secrets": {"backend": "dpapi", "file": str(self.secrets)},
            "models": {
                alias: {"upstream_model": name, "api_base": "https://example.com/anthropic", "timeout_seconds": 300}
                for alias, name in (("claude-one", "one"), ("claude-two", "two"))
            },
        }
        self.path.write_text(yaml.safe_dump(config), encoding="utf-8")
        self.actions = ui_bridge.SettingsActions(self.path)

    def request(self, action, **args):
        if action in ("save_model", "delete_model", "move_model", "set_master"):
            args.setdefault("version", self.request("list")["data"]["version"])
        return ui_bridge.handle_request(json.dumps({"protocol": 1, "action": action, "args": args}), self.actions)

    def model_args(self, **overrides):
        args = {
            "alias": "claude-one",
            "original_alias": "claude-one",
            "upstream_model": "changed",
            "api_base": "https://example.com/anthropic",
            "timeout_seconds": "42.5",
            "api_key": "",
        }
        args.update(overrides)
        return args

    def test_list_returns_presence_only(self):
        reply = self.request("list")
        self.assertTrue(reply["ok"])
        self.assertTrue(reply["data"]["master_valid"])
        self.assertEqual(len(reply["data"]["models"]), 2)
        self.assertTrue(all(row["has_key"] for row in reply["data"]["models"]))
        serialized = json.dumps(reply)
        self.assertNotIn(self.payload["master_key"], serialized)
        self.assertNotIn("fixture-provider-one", serialized)
        self.assertEqual(reply["data"]["models"][0]["timeout_seconds"], "300.0")
        self.assertEqual(len(reply["data"]["presets"]), 4)

    def test_list_reports_invalid_master_without_exposing_it(self):
        payload = dict(self.payload, master_key="invalid\nfixture-master")
        write_dpapi_store(self.secrets, payload)
        reply = self.request("list")
        self.assertTrue(reply["ok"])
        self.assertFalse(reply["data"]["master_valid"])
        self.assertNotIn("fixture-master", json.dumps(reply))

    def test_supplier_name_round_trips_without_changing_connection_fields(self):
        before = self.secrets.read_bytes()
        args = self.model_args(provider_name=" 自定义供应商 ")
        self.assertTrue(self.request("save_model", **args)["ok"])
        model = self.request("list")["data"]["models"][0]
        self.assertEqual(model["provider"], "自定义供应商")
        self.assertEqual(model["upstream_model"], args["upstream_model"])
        self.assertEqual(model["api_base"], args["api_base"])
        self.assertEqual(self.secrets.read_bytes(), before)

    def test_existing_known_endpoint_supplies_default_name_until_explicitly_cleared(self):
        endpoint = "https://api.deepseek.com/anthropic"
        self.assertTrue(self.request("save_model", **self.model_args(api_base=endpoint, api_key="fixture-next"))["ok"])
        self.assertEqual(self.request("list")["data"]["models"][0]["provider"], "DeepSeek")
        self.assertTrue(self.request("save_model", **self.model_args(api_base=endpoint, provider_name=""))["ok"])
        self.assertEqual(self.request("list")["data"]["models"][0]["provider"], "")

    def test_blank_key_preserves_all_credentials_and_backs_up(self):
        before = self.secrets.read_bytes()
        reply = self.request("save_model", **self.model_args())
        self.assertTrue(reply["ok"])
        self.assertEqual(load_config(self.path).models["claude-one"].timeout_seconds, 42.5)
        self.assertEqual(self.secrets.read_bytes(), before)
        self.assertTrue(list((self.root / "backups").glob("config.thin.*.yaml")))

    def test_new_provider_key_is_trimmed_and_master_preserved(self):
        reply = self.request("save_model", **self.model_args(api_key=" fixture-next-key "))
        self.assertTrue(reply["ok"])
        stored = read_dpapi_store(self.secrets)
        self.assertEqual(stored["providers"]["claude-one"], "fixture-next-key")
        self.assertEqual(stored["master_key"], self.payload["master_key"])
        self.assertNotIn("fixture-next-key", json.dumps(reply))

    def test_rename_moves_or_replaces_provider_key(self):
        for old, new, supplied_key, expected in (
            ("claude-one", "claude-renamed", "", "fixture-provider-one"),
            ("claude-renamed", "claude-new", " fixture-next-key ", "fixture-next-key"),
        ):
            with self.subTest(new=new):
                reply = self.request("save_model", **self.model_args(
                    original_alias=old, alias=new, api_key=supplied_key,
                ))
                self.assertTrue(reply["ok"], reply)
                self.assertEqual(load_config(self.path).model_aliases, (new, "claude-two"))
                stored = read_dpapi_store(self.secrets)
                self.assertTrue(stored.pop("revision"))
                self.assertEqual(stored, {
                    "provider_endpoints": dict.fromkeys((new, "claude-two"), "https://example.com/anthropic"),
                    "master_key": self.payload["master_key"],
                    "providers": {new: expected, "claude-two": "fixture-provider-two"},
                })
                self.assertNotIn(expected, json.dumps(reply))

    def test_rename_rejects_existing_alias(self):
        before = self.path.read_bytes(), self.secrets.read_bytes()
        reply = self.request("save_model", **self.model_args(original_alias="claude-one", alias="claude-two"))
        self.assertFalse(reply["ok"])
        self.assertEqual((self.path.read_bytes(), self.secrets.read_bytes()), before)

    def test_rename_does_not_publish_config_when_key_staging_fails(self):
        before = self.path.read_bytes(), self.secrets.read_bytes()
        with patch.object(config_store, "write_dpapi_store", side_effect=OSError):
            reply = self.request("save_model", **self.model_args(
                original_alias="claude-one", alias="claude-renamed",
            ))
        self.assertFalse(reply["ok"])
        self.assertFalse(reply["error"]["config_written"])
        self.assertEqual((self.path.read_bytes(), self.secrets.read_bytes()), before)

    def test_rename_rolls_back_staged_key_when_config_replace_fails(self):
        before = self.path.read_bytes()
        replace = config_store.os.replace

        def fail_config_only(source, target):
            if target == self.path:
                raise OSError("config is locked")
            replace(source, target)

        with patch.object(config_store.os, "replace", side_effect=fail_config_only):
            reply = self.request("save_model", **self.model_args(
                original_alias="claude-one", alias="claude-renamed",
            ))
        self.assertFalse(reply["ok"])
        self.assertFalse(reply["error"]["config_written"])
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual(read_dpapi_store(self.secrets), self.payload)

    def test_invalid_alias_does_not_write(self):
        before = self.path.read_bytes()
        reply = self.request("save_model", **self.model_args(alias="not-a-claude-alias"))
        self.assertFalse(reply["ok"])
        self.assertEqual(reply["error"]["code"], "invalid_alias")
        self.assertEqual(self.path.read_bytes(), before)

    def test_invalid_timeout_does_not_write(self):
        before = self.path.read_bytes()
        reply = self.request("save_model", **self.model_args(timeout_seconds="bad"))
        self.assertFalse(reply["ok"])
        self.assertEqual(self.path.read_bytes(), before)

    def test_existing_schema_rejects_non_https_without_replacing_config(self):
        before = self.path.read_bytes()
        reply = self.request("save_model", **self.model_args(api_base="http://example.com"))
        self.assertFalse(reply["ok"])
        self.assertEqual(self.path.read_bytes(), before)

    def test_key_failure_preserves_original_and_redacts_input(self):
        with patch.object(config_store, "write_dpapi_store", side_effect=ValueError("fixture-private-input")):
            reply = self.request("save_model", **self.model_args(api_key="fixture-private-input"))
        self.assertFalse(reply["ok"])
        self.assertFalse(reply["error"]["config_written"])
        self.assertEqual(load_config(self.path).models["claude-one"].upstream_model, "one")
        self.assertNotIn("fixture-private-input", json.dumps(reply))
        self.assertEqual(read_dpapi_store(self.secrets), self.payload)

    def test_move_model_persists_order_without_changing_models_or_keys(self):
        original = load_config(self.path)
        keys = self.secrets.read_bytes()
        order = list(original.models)
        for direction in ("down", "up"):
            reply = self.request("move_model", alias="claude-one", direction=direction, expected=order)
            self.assertTrue(reply["ok"], reply)
            order.reverse()
            rows = ui_bridge.SettingsActions(self.path).list_models({})["models"]
            self.assertEqual([row["alias"] for row in rows], order)
            self.assertEqual(load_config(self.path).models, original.models)
            self.assertEqual(self.secrets.read_bytes(), keys)

    def test_move_model_rejects_boundaries_and_stale_order(self):
        before = self.path.read_bytes()
        order = ["claude-one", "claude-two"]
        for alias, direction, expected in (
            ("claude-one", "up", order),
            ("claude-two", "down", order),
            ("claude-one", "down", order[::-1]),
            ("claude-one", "down", "invalid"),
        ):
            reply = self.request("move_model", alias=alias, direction=direction, expected=expected)
            self.assertFalse(reply["ok"])
            self.assertEqual(self.path.read_bytes(), before)

    def test_delete_removes_only_matching_provider(self):
        reply = self.request("delete_model", alias="claude-one")
        self.assertTrue(reply["ok"])
        self.assertNotIn("claude-one", load_config(self.path).models)
        stored = read_dpapi_store(self.secrets)
        self.assertNotIn("claude-one", stored["providers"])
        self.assertEqual(stored["providers"]["claude-two"], "fixture-provider-two")
        self.assertEqual(stored["master_key"], self.payload["master_key"])

    def test_last_model_guard_is_reused(self):
        self.assertTrue(self.request("delete_model", alias="claude-one")["ok"])
        before = self.path.read_bytes()
        reply = self.request("delete_model", alias="claude-two")
        self.assertFalse(reply["ok"])
        self.assertEqual(self.path.read_bytes(), before)

    def test_delete_prepare_failure_preserves_config(self):
        with patch.object(config_store, "write_dpapi_store", side_effect=ValueError("fixture corruption")):
            reply = self.request("delete_model", alias="claude-one")
        self.assertFalse(reply["ok"])
        self.assertFalse(reply["error"]["config_written"])
        self.assertIn("claude-one", load_config(self.path).models)

    def test_master_mismatch_and_empty_do_not_write(self):
        before = self.secrets.read_bytes()
        self.assertFalse(self.request("set_master", first="", second="")["ok"])
        self.assertFalse(self.request("set_master", first="a", second="b")["ok"])
        for invalid in ("  ", " leading", "trailing ", "中文", "tab\t"):
            self.assertFalse(self.request("set_master", first=invalid, second=invalid)["ok"])
        self.assertEqual(self.secrets.read_bytes(), before)

    def test_master_preserves_exact_input_and_provider_keys(self):
        self.assertTrue(self.request("set_master", first="valid key", second="valid key")["ok"])
        stored = read_dpapi_store(self.secrets)
        self.assertEqual(stored["master_key"], "valid key")
        self.assertEqual(stored["providers"], self.payload["providers"])

    def test_provider_request_matches_legacy_probe(self):
        captured = {}
        client_type = httpx.Client

        def handler(request):
            captured["url"] = str(request.url)
            captured["key"] = request.headers["x-api-key"]
            captured["version"] = request.headers["anthropic-version"]
            captured["body"] = json.loads(request.content)
            return httpx.Response(200, json={"content": []})

        with patch.object(ui_bridge.httpx, "Client",
                          side_effect=lambda **kwargs: client_type(transport=httpx.MockTransport(handler), **kwargs)):
            reply = self.request("test_provider", alias="claude-one")
        self.assertTrue(reply["ok"])
        self.assertTrue(reply["data"]["success"])
        self.assertEqual(captured["url"], "https://example.com/anthropic/v1/messages")
        self.assertEqual(captured["key"], "fixture-provider-one")
        self.assertEqual(captured["version"], "2023-06-01")
        self.assertEqual(captured["body"], {
            "model": "one", "max_tokens": 32,
            "messages": [{"role": "user", "content": "Reply with exactly OK."}],
        })

    def test_provider_error_redacts_before_truncation(self):
        client_type = httpx.Client
        response_body = "x" * 290 + "fixture-provider-one" + "y" * 100
        with patch.object(ui_bridge.httpx, "Client",
                          side_effect=lambda **kwargs: client_type(
                              transport=httpx.MockTransport(lambda _request: httpx.Response(401, text=response_body)), **kwargs)):
            reply = self.request("test_provider", alias="claude-one")
        self.assertTrue(reply["ok"])
        self.assertFalse(reply["data"]["success"])
        self.assertNotIn("fixture-provider-one", json.dumps(reply))
        self.assertNotIn("fixture-pr", json.dumps(reply))

    def test_provider_rejects_false_success_and_keeps_readable_errors(self):
        client_type = httpx.Client
        cases = [
            (httpx.Response(200, json={"id": "test", "content": []}), True, "连接正常"),
            (httpx.Response(200, json={"error": {"message": "model_not_found fixture-provider-one fixture-provider"}}), False, "model_not_found"),
            (httpx.Response(200, text="<html>login</html>"), False, "网页内容"),
            (httpx.Response(200, text="plain text"), False, "非 JSON"),
            (httpx.Response(204), False, "空响应"),
            (httpx.Response(200, text="x" * 70000), False, "非 JSON"),
        ]
        for response, success, expected in cases:
            with self.subTest(expected=expected):
                with patch.object(ui_bridge.httpx, "Client", side_effect=lambda **kwargs: client_type(
                        transport=httpx.MockTransport(lambda _request: response), **kwargs)):
                    reply = self.request("test_provider", alias="claude-one")
                self.assertEqual(reply["data"]["success"], success)
                self.assertIn(expected, reply["data"]["message"])
                self.assertNotIn("fixture-provider", reply["data"]["message"])
        safe = ui_bridge._redact_secret_detail("model_not_found key%2Fwith%2Bspecial Bearer leaked", "key/with+special")
        self.assertIn("model_not_found", safe)
        self.assertNotIn("key%2Fwith%2Bspecial", safe)
        self.assertNotIn("leaked", safe)
        self.assertEqual(ui_bridge._redact_secret_detail("model abc missing", "abc"), "[已隐藏]")

    def test_provider_error_classification_and_no_redirect(self):
        client_type = httpx.Client
        for code, expected in [(302, "重定向"), (401, "鉴权失败"), (403, "鉴权失败"),
                               (404, "接口地址或模型不可用"), (429, "限流"), (500, "上游服务异常")]:
            with self.subTest(code=code):
                calls = []
                def handler(request):
                    calls.append(str(request.url))
                    return httpx.Response(code, headers={"Location": "https://example.invalid/redirect"}, text="fixture-provider-one")
                with patch.object(ui_bridge.httpx, "Client", side_effect=lambda **kwargs: client_type(transport=httpx.MockTransport(handler), **kwargs)):
                    reply = self.request("test_provider", alias="claude-one")
                self.assertFalse(reply["data"]["success"])
                self.assertIn(expected, reply["data"]["message"])
                self.assertNotIn("fixture-provider-one", json.dumps(reply))
                self.assertEqual(len(calls), 1)
        for error, expected in [(httpx.ConnectError("fixture"), "地址不可达"), (httpx.ReadTimeout("fixture"), "超时")]:
            with self.subTest(error=type(error).__name__):
                def handler(_request): raise error
                with patch.object(ui_bridge.httpx, "Client", side_effect=lambda **kwargs: client_type(transport=httpx.MockTransport(handler), **kwargs)):
                    reply = self.request("test_provider", alias="claude-one")
                self.assertIn(expected, reply["data"]["message"])
        with patch.object(ui_bridge.httpx, "Client", side_effect=lambda **kwargs: client_type(
                transport=httpx.MockTransport(lambda _request: httpx.Response(401, text="fixture-provider")), **kwargs)):
            reply = self.request("test_provider", alias="claude-one")
        self.assertNotIn("fixture-provider", json.dumps(reply))

    def test_unknown_action_cannot_run_commands(self):
        reply = self.request("restart", command="arbitrary")
        self.assertFalse(reply["ok"])
        self.assertEqual(reply["error"]["code"], "unsupported_action")

    def test_client_cannot_override_filesystem_paths(self):
        reply = self.request("list", config_path="elsewhere")
        self.assertFalse(reply["ok"])
        self.assertEqual(reply["error"]["code"], "invalid_request")

    def test_malformed_request_does_not_echo_input(self):
        reply = ui_bridge.handle_request('{"fixture-secret-unfinished', self.actions)
        self.assertFalse(reply["ok"])
        self.assertNotIn("fixture-secret-unfinished", json.dumps(reply))

    def test_stdio_is_one_json_reply_without_private_values(self):
        stdin = io.TextIOWrapper(io.BytesIO(b'{"protocol":1,"action":"list","args":{}}\n'), encoding="utf-8")
        buffer = io.BytesIO()
        stdout = io.TextIOWrapper(buffer, encoding="utf-8", write_through=True)
        previous_disable = logging.root.manager.disable
        try:
            with patch.object(ui_bridge.sys, "stdin", stdin), patch.object(ui_bridge.sys, "stdout", stdout), \
                    patch.object(ui_bridge, "SettingsActions", return_value=self.actions):
                self.assertEqual(ui_bridge.main(["--config", str(self.path)]), 0)
        finally:
            logging.disable(previous_disable)
        result = buffer.getvalue().decode("utf-8")
        self.assertEqual(len(result.splitlines()), 1)
        self.assertTrue(json.loads(result)["ok"])
        self.assertNotIn("fixture-provider-one", result)


@unittest.skipUnless(sys.platform == "win32", "UI credentials use Windows DPAPI")
class FirstRunInitializationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.local_app_data = self.root / "localappdata"
        self.cfg_path = self.root / "config" / "config.thin.yaml"
        self.default_store = self.local_app_data / "LiteGateway" / "secrets.dpapi"
        self.actions = ui_bridge.SettingsActions(self.cfg_path)

    def call(self, action, **args):
        return ui_bridge.handle_request(
            json.dumps({"protocol": 1, "action": action, "args": args}),
            self.actions,
        )

    def test_blank_environment_list_then_init_store_succeeds(self):
        with patch.dict(os.environ, {"LOCALAPPDATA": str(self.local_app_data)}):
            first_list = self.call("list")
            self.assertTrue(first_list["ok"])
            self.assertFalse(first_list["data"]["initialized"])
            self.assertEqual(first_list["data"]["models"], [])
            self.assertFalse(self.cfg_path.exists())
            self.assertFalse(self.default_store.exists())

            bad = self.call("init_store", first="abc", second="def")
            self.assertFalse(bad["ok"])
            self.assertFalse(self.cfg_path.exists())
            self.assertFalse(self.default_store.exists())

            init_reply = self.call("init_store", first="fresh-master-1", second="fresh-master-1")
            self.assertTrue(init_reply["ok"], init_reply)
            self.assertTrue(init_reply["data"]["initialized"])
            self.assertTrue(self.cfg_path.exists())
            self.assertTrue(self.default_store.exists())
            self.assertNotIn("fresh-master-1", json.dumps(init_reply))

            stored = read_dpapi_store(self.default_store)
            self.assertEqual(stored["master_key"], "fresh-master-1")
            self.assertEqual(stored["providers"], {})
            self.assertEqual(stored["provider_endpoints"], {})
            self.assertTrue(load_config(self.cfg_path).model_aliases == ("claude-example",))

            second_list = self.call("list")
            self.assertTrue(second_list["ok"])
            self.assertTrue(second_list["data"]["initialized"])
            self.assertEqual(len(second_list["data"]["models"]), 1)
            self.assertEqual(second_list["data"]["models"][0]["alias"], "claude-example")

            # Repeat init_store is strictly rejected.
            repeat = self.call("init_store", first="other-master", second="other-master")
            self.assertFalse(repeat["ok"])
            self.assertEqual(read_dpapi_store(self.default_store)["master_key"], "fresh-master-1")

    def test_existing_config_without_store_preserves_config_file(self):
        custom_store = self.root / "custom" / "secrets.dpapi"
        custom_cfg = {
            "version": 1,
            "server": {"host": "127.0.0.1", "port": 4123, "default_anthropic_version": "2023-06-01"},
            "secrets": {"backend": "dpapi", "file": str(custom_store)},
            "models": {
                "claude-custom": {
                    "upstream_model": "custom-m",
                    "api_base": "https://api.example.com/anthropic",
                    "timeout_seconds": 90,
                }
            },
        }
        self.cfg_path.parent.mkdir(parents=True, exist_ok=True)
        raw_cfg = yaml.safe_dump(custom_cfg, sort_keys=False)
        self.cfg_path.write_text(raw_cfg, encoding="utf-8")

        listing = self.call("list")
        self.assertTrue(listing["ok"])
        self.assertFalse(listing["data"]["initialized"])

        init_reply = self.call("init_store", first="custom-master", second="custom-master")
        self.assertTrue(init_reply["ok"], init_reply)
        self.assertEqual(self.cfg_path.read_text(encoding="utf-8"), raw_cfg)
        self.assertEqual(read_dpapi_store(custom_store)["master_key"], "custom-master")

    def test_corrupt_store_or_pending_journal_never_overwritten(self):
        self.cfg_path.parent.mkdir(parents=True, exist_ok=True)
        self.default_store.parent.mkdir(parents=True, exist_ok=True)
        self.cfg_path.write_text(config_store.DEFAULT_INITIAL_CONFIG, encoding="utf-8")
        with patch.dict(os.environ, {"LOCALAPPDATA": str(self.local_app_data)}):
            # Corrupt secrets.dpapi
            self.default_store.write_bytes(b"corrupt-bytes")
            self.assertFalse(config_store.needs_initialization(self.cfg_path))
            refused = self.call("init_store", first="new-master", second="new-master")
            self.assertFalse(refused["ok"])
            self.assertEqual(self.default_store.read_bytes(), b"corrupt-bytes")

            # Pending journal without secrets.dpapi
            self.default_store.unlink()
            journal = self.default_store.with_name(self.default_store.name + ".pending")
            journal.write_bytes(b"pending-journal")
            self.assertFalse(config_store.needs_initialization(self.cfg_path))
            refused_journal = self.call("init_store", first="new-master", second="new-master")
            self.assertFalse(refused_journal["ok"])
            self.assertFalse(self.default_store.exists())
            self.assertEqual(journal.read_bytes(), b"pending-journal")

    def test_corrupt_config_raises_instead_of_claiming_uninitialized(self):
        self.cfg_path.parent.mkdir(parents=True, exist_ok=True)
        self.cfg_path.write_text(":::invalid-yaml:::", encoding="utf-8")
        reply = self.call("list")
        self.assertFalse(reply["ok"])
        self.assertEqual(reply["error"]["code"], "validation_error")


if __name__ == "__main__":
    unittest.main()
