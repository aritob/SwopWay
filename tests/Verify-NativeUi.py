"""Exercise the resident native UI protocol with isolated fictional data."""
from __future__ import annotations

import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading
import time

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))
from gateway.claude.secrets import write_dpapi_store


def run():
    ui = Path(os.environ.get("LITE_GATEWAY_TEST_UI", ROOT / "runtime" / "ui" / "LiteGateway.NativeUi.exe"))
    gateway = ROOT / "runtime" / "gateway" / "lite-gateway.exe"
    if not ui.is_file() or not gateway.is_file():
        raise AssertionError("build artifacts are missing")
    with tempfile.TemporaryDirectory(prefix="ui-protocol-", dir=ROOT / "build") as temp:
        tmp = Path(temp)
        local, codex = tmp / "local", tmp / "codex"
        local.mkdir(); codex.mkdir()
        config, store = tmp / "config.yaml", tmp / "secrets.dpapi"
        config.write_text(yaml.safe_dump({"version": 1, "server": {"host": "127.0.0.1", "port": 4100,
                          "default_anthropic_version": "2023-06-01"}, "secrets": {"backend": "dpapi", "file": str(store)},
                          "models": {"claude-fixture": {"upstream_model": "fixture", "api_base": "https://example.test",
                                                        "timeout_seconds": 30}}}), encoding="utf-8")
        write_dpapi_store(store, {"master_key": "fixture-master", "providers": {"claude-fixture": "fixture-key"},
                                  "provider_endpoints": {"claude-fixture": "https://example.test"}})
        env = dict(os.environ, LOCALAPPDATA=str(local), CODEX_HOME=str(codex))
        proc = subprocess.Popen([str(ui), "--tray", "--ui-protocol-test"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, encoding="utf-8", env=env, creationflags=subprocess.CREATE_NO_WINDOW)
        messages = queue.Queue()

        def read():
            for line in proc.stdout:
                try:
                    messages.put(json.loads(line))
                except ValueError:
                    messages.put({"type": "invalid"})

        threading.Thread(target=read, daemon=True).start()

        def send(**message):
            proc.stdin.write(json.dumps({"protocol": 1, **message}, ensure_ascii=False) + "\n")
            proc.stdin.flush()

        def wait_for(wanted, timeout=25, auto_respond=True, auto_respond_settings=True, predicate=None):
            end = time.monotonic() + timeout
            while time.monotonic() < end:
                try:
                    message = messages.get(timeout=.2)
                except queue.Empty:
                    if proc.poll() is not None:
                        raise AssertionError(f"native UI exited early: {proc.returncode}")
                    continue
                kind = message.get("type")
                if kind == wanted and (predicate is None or predicate(message)):
                    return message
                if kind == "claudeManage" and auto_respond:
                    send(type="claudeManageResult", requestId=message["requestId"], ok=True,
                         claudeStatus="healthy", claudeSummary="fixture ready", claudeRunning=True)
                elif kind == "claudeSettings" and auto_respond_settings:
                    send(type="claudeSettingsResult", requestId=message["requestId"], ok=True,
                         payload='{"protocol":1,"ok":true,"data":{"initialized":true,"version":"v1","models":[]}}',
                         reloaded=False, needsRestart=False, message="")
            raise AssertionError(f"native UI did not send {wanted}")

        try:
            seen = set()
            deadline = time.monotonic() + 25
            while not {"ready", "trayReady"}.issubset(seen) and time.monotonic() < deadline:
                try:
                    seen.add(messages.get(timeout=.5).get("type"))
                except queue.Empty:
                    if proc.poll() is not None: raise AssertionError("native UI failed during startup")
            if not {"ready", "trayReady"}.issubset(seen):
                raise AssertionError("native UI handshake timed out")
            send(type="init", gatewayExe=str(gateway), claudeConfigPath=str(config))
            send(type="openSettings", sessionId="fixture-session", currentProvider="lite_gateway",
                 initialTab="home", rows=[], official=[], levels=[], gatewayOnline=True,
                 claudeStatus="healthy", claudeSummary="fixture ready", claudePort=4100,
                 claudeRunning=True, claudeCanControl=True)
            status_request = wait_for("claudeManage", auto_respond=False,
                                      predicate=lambda m: m.get("action") == "status")
            status_id = status_request["requestId"]

            # While the status poll is still in flight, the home page restart
            # button must be able to issue a separate control request.
            send(type="uiTestCommand", text="homeClaudeManage")
            restart_request = wait_for("claudeManage", auto_respond=False,
                                       predicate=lambda m: m.get("action") == "restart")
            restart_id = restart_request["requestId"]
            assert restart_id != status_id
            send(type="claudeManageResult", requestId=status_id, ok=True, claudeStatus="healthy",
                 claudeSummary="fixture status", claudePort=4100, claudeRunning=True, claudeCanControl=True)
            send(type="claudeManageResult", requestId=restart_id, ok=True, claudeStatus="healthy",
                 claudeSummary="fixture restarted", claudePort=4100, claudeRunning=True, claudeCanControl=True)

            send(type="uiTestCommand", text="codexStatus")
            codex_status = wait_for("codexStatus")
            assert codex_status.get("requestId", 0) > 0
            assert codex_status.get("sessionId") == "fixture-session" and codex_status.get("refreshRows") is True
            send(type="codexStatusResult", requestId=codex_status["requestId"], ok=True,
                 currentProvider="lite_gateway", gatewayOnline=True, gatewayStatusReason="",
                 sessionId="fixture-session", refreshToken="fixture-token",
                 rows=[{"rowId": "r0", "label": "Reloaded fixture", "provider": "fixture", "models": []}])
            accepted = wait_for("codexAcceptRefresh")
            assert accepted.get("sessionId") == "fixture-session" and accepted.get("refreshToken") == "fixture-token"
            refresh_event = wait_for("uiTestEvent", predicate=lambda m: m.get("action") == "codexRefreshResult")
            assert refresh_event.get("requestSeq") == 1 and refresh_event.get("text") == "Reloaded fixture"
            send(type="uiTestCommand", text="codexEditBusyOn")
            wait_for("uiTestEvent", predicate=lambda m: m.get("action") == "codexEditBusyOn")
            send(type="uiTestCommand", text="codexStatus")
            editing_status = wait_for("codexStatus")
            assert editing_status.get("refreshRows") is False
            send(type="codexStatusResult", requestId=editing_status["requestId"], ok=True,
                 currentProvider="lite_gateway", gatewayOnline=True, sessionId="fixture-session",
                 refreshToken="ignored-token", rows=[{"rowId": "r1", "label": "Must not replace", "provider": "other"}])
            refresh_event = wait_for("uiTestEvent", predicate=lambda m: m.get("action") == "codexRefreshResult")
            assert refresh_event.get("requestSeq") == 1 and refresh_event.get("text") == "Reloaded fixture"
            send(type="uiTestCommand", text="codexEditBusyOff")
            wait_for("uiTestEvent", predicate=lambda m: m.get("action") == "codexEditBusyOff")

            send(type="uiTestCommand", text="homeCodexManage")
            home_codex_manage = wait_for("codexManage")
            assert home_codex_manage.get("action") == "restart"
            send(type="codexManageResult", requestId=home_codex_manage["requestId"], ok=True,
                 currentProvider="lite_gateway", gatewayOnline=True, message="fixture restarted")

            send(type="uiTestCommand", text="codexManage")
            codex_manage = wait_for("codexManage")
            assert codex_manage.get("action") == "restart"
            send(type="codexManageResult", requestId=codex_manage["requestId"], ok=True,
                 currentProvider="lite_gateway", gatewayOnline=True, message="fixture restarted")

            send(type="uiTestCommand", text="codexOpenLog")
            open_log = wait_for("openCodexLog")
            assert open_log.get("type") == "openCodexLog"
            send(type="uiTestCommand", text="codexOpenGatewayLog")
            assert wait_for("openCodexGatewayLog").get("type") == "openCodexGatewayLog"

            send(type="uiTestCommand", text="homeSetStartup")
            set_startup = wait_for("setStartup")
            assert set_startup.get("enabled") is True
            send(type="setStartupResult", requestId=set_startup["requestId"], ok=True, enabled=True, message="ok")

            send(type="uiTestCommand", text="homeSetUiPrefs")
            set_prefs = wait_for("setUiPrefs")
            assert set_prefs.get("uiTheme") == "dark"
            send(type="setUiPrefsResult", requestId=set_prefs["requestId"], ok=True,
                 uiTheme="dark", notificationsEnabled=False, autoStartGateways=False, message="ok")

            send(type="uiTestCommand", text="homeOpenDir")
            open_dir = wait_for("openDir")
            assert open_dir.get("target") == "codex"

            send(type="uiTestCommand", text="homeCreateShortcut")
            create_sc = wait_for("createShortcut")
            assert create_sc.get("target") == "desktop"
            send(type="createShortcutResult", requestId=create_sc["requestId"], ok=True,
                 target="desktop", message="ok")

            send(type="uiTestCommand", text="codexSwitchMode")
            switch_mode = wait_for("codexSwitchMode")
            assert switch_mode.get("modeId") == "api"
            send(type="codexModeResult", requestId=switch_mode["requestId"], ok=True,
                 currentProvider="lite_gateway", gatewayOnline=True, message="ok")

            send(type="codexStatusPush", ok=True, currentProvider="openai", gatewayOnline=False, message="switched")
            send(type="codexStatusPush", ok=True, currentProvider="openai", gatewayOnline=True, message="residual")
            send(type="uiTestCommand", text="homeCodexManage")
            codex_stop = wait_for("codexManage", predicate=lambda m: m.get("action") == "stop")
            send(type="codexManageResult", requestId=codex_stop["requestId"], ok=True,
                 currentProvider="openai", gatewayOnline=True, message="fixture")
            send(type="uiTestCommand", text="codexManage")
            codex_stop_detail = wait_for("codexManage", predicate=lambda m: m.get("action") == "stop")
            send(type="codexManageResult", requestId=codex_stop_detail["requestId"], ok=True,
                 currentProvider="openai", gatewayOnline=False, message="fixture")
            send(type="codexStatusPush", ok=True, currentProvider="lite_gateway", gatewayOnline=True, message="switched")

            send(type="uiTestCommand", text="claudeSwitchMode")
            claude_switch = wait_for("claudeSwitchMode")
            assert claude_switch.get("modeId") == "api" and claude_switch.get("requestId", 0) > 0
            send(type="claudeModeResult", requestId=claude_switch["requestId"], ok=True,
                 claudeMode="api", claudeSummary="fixture ready", claudeCanControl=True)
            result_event = wait_for("uiTestEvent", predicate=lambda m: m.get("action") == "claudeModeResult")
            assert result_event.get("ok") is True and result_event.get("claudeMode") == "api"
            send(type="uiTestCommand", text="claudeSyncDesktop")
            sync = wait_for("claudeSyncDesktop")
            assert sync.get("entryId") == "fixture-entry" and sync.get("previewFingerprint") == "a" * 64
            send(type="claudeSyncDesktopResult", requestId=sync["requestId"], ok=True, message="fixture")
            event = wait_for("uiTestEvent", predicate=lambda m: m.get("action") == "claudeSyncDesktopResult")
            assert event.get("ok") is True
            send(type="uiTestCommand", text="codexTestProvider")
            test = wait_for("codexTestProvider")
            assert test.get("providerId") == "fixture" and test.get("modelName") == "fixture-model"
            send(type="codexTestProviderResult", requestId=test["requestId"], ok=True, message="fixture")
            event = wait_for("uiTestEvent", predicate=lambda m: m.get("action") == "codexTestProviderResult")
            assert event.get("ok") is True
            for action, result_type in [("collectDiagnostics", "diagnosticsResult"), ("checkUpdate", "updateCheckResult"),
                                        ("restoreOfficial", "restoreOfficialResult")]:
                send(type="uiTestCommand", text=action)
                request = wait_for(action)
                send(type=result_type, requestId=request["requestId"], ok=True, message="fixture", text="safe fixture")
                event = wait_for("uiTestEvent", predicate=lambda m: m.get("action") == action + "Result")
                assert event.get("ok") is True
            send(type="claudeStatusPush", ok=True, claudeMode="official", claudeSummary="账号登录，网关仍在运行",
                 claudePort=4100, claudeRunning=True, claudeCanControl=True)
            push_event = wait_for("uiTestEvent", predicate=lambda m: m.get("action") == "claudeStatusPush")
            assert push_event.get("claudeMode") == "official" and push_event.get("text") == "账号登录，网关仍在运行" and push_event.get("enabled") is True
            send(type="uiTestCommand", text="homeClaudeManage")
            stop_request = wait_for("claudeManage", auto_respond=False,
                                    predicate=lambda m: m.get("action") == "stop")
            send(type="claudeManageResult", requestId=stop_request["requestId"], ok=True, claudeMode="official",
                 claudeSummary="Claude账号登录", claudeRunning=False, claudeCanControl=False)
            send(type="claudeStatusPush", ok=True, claudeMode="official", claudeSummary="Claude账号登录",
                 claudeRunning=False, claudeCanControl=False)
            push_event = wait_for("uiTestEvent", predicate=lambda m: m.get("action") == "claudeStatusPush")
            assert push_event.get("claudeMode") == "official" and push_event.get("text") == "Claude账号登录" and push_event.get("enabled") is False
            send(type="claudeStatusPush", ok=True, claudeMode="api", claudeSummary="fixture ready",
                 claudeRunning=True, claudeCanControl=True)
            push_event = wait_for("uiTestEvent", predicate=lambda m: m.get("action") == "claudeStatusPush")
            assert push_event.get("claudeMode") == "api" and push_event.get("text") == "fixture ready" and push_event.get("enabled") is True

            send(type="uiTestCommand", text="codexImmediateSave")
            save_msg = wait_for("settingsSave")
            assert save_msg.get("immediate") is True
            send(type="settingsResult", sessionId=save_msg["sessionId"], ok=True, close=False,
                 rows=[], currentProvider="lite_gateway", gatewayOnline=True, message="ok")

            send(type="uiTestCommand", text="claudeSettingsList")
            cs_msg = wait_for("claudeSettings")
            assert cs_msg.get("action") == "list" and cs_msg.get("payload")
            send(type="claudeSettingsResult", requestId=cs_msg["requestId"], ok=True,
                 payload='{"protocol":1,"ok":true,"data":{"initialized":true,"version":"v1","models":[]}}',
                 reloaded=False, needsRestart=False, message="")

            send(type="uiTestCommand", text="claudeOpenLog")
            claude_log = wait_for("openClaudeLog")
            assert claude_log.get("type") == "openClaudeLog"

            # Three independent mutation requests must release their waiters
            # after 45 seconds even when the host never replies.
            timeout_requests = {}
            for command, kind in [("claudeSwitchMode", "claudeSwitchMode"),
                                  ("codexSwitchMode", "codexSwitchMode"),
                                  ("claudeSyncDesktop", "claudeSyncDesktop")]:
                send(type="uiTestCommand", text=command)
                timeout_requests[kind] = wait_for(kind)["requestId"]
            expected_actions = {"claudeModeResult", "codexModeResult", "claudeSyncDesktopResult"}
            while expected_actions:
                event = wait_for("uiTestEvent", timeout=55,
                                 predicate=lambda m: m.get("action") in expected_actions and not m.get("ok"))
                assert "超时" in event.get("message", "")
                expected_actions.remove(event["action"])
            # Late results are ignored and a fresh request can complete.
            send(type="claudeModeResult", requestId=timeout_requests["claudeSwitchMode"], ok=True, claudeMode="api")
            send(type="uiTestCommand", text="claudeSwitchMode")
            retry = wait_for("claudeSwitchMode")
            assert retry["requestId"] != timeout_requests["claudeSwitchMode"]
            send(type="claudeModeResult", requestId=retry["requestId"], ok=True, claudeMode="api")
            assert wait_for("uiTestEvent", predicate=lambda m: m.get("action") == "claudeModeResult").get("ok") is True

            send(type="quit", requestId=71)
            assert wait_for("quitAcknowledged")["requestId"] == 71
            assert wait_for("bye")["requestId"] == 71
            proc.wait(timeout=15)
            assert proc.returncode == 0
            print("PASS: native UI init, isolated settings bridge, concurrent claudeManage, claudeSettings, claudeSwitchMode/result/status push, openClaudeLog, codexStatus, codexManage, setStartup, setUiPrefs, openDir, createShortcut, codexSwitchMode, immediate settingsSave, openCodexLog and quit handshake")
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=10)


if __name__ == "__main__":
    run()
