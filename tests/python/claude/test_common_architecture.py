import ast
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from gateway.common.fs import write_json_atomic
from gateway.common.process import get_process_start_ticks, is_process_alive
from gateway.common.server import build_uvicorn_config


GATEWAY = Path(__file__).resolve().parents[3] / "src" / "gateway"


class CommonArchitectureTests(unittest.TestCase):
    @unittest.skipUnless(os.name == "nt", "Windows process identity")
    def test_process_identity(self):
        ticks = get_process_start_ticks()
        self.assertGreater(ticks, 0)
        self.assertTrue(is_process_alive(os.getpid(), str(ticks)))
        self.assertFalse(is_process_alive(os.getpid(), str(ticks + 1)))

    def test_atomic_json(self):
        with tempfile.TemporaryDirectory() as root:
            target = Path(root) / "nested" / "runtime.json"
            doc = {"label": "模型"}
            write_json_atomic(str(target), doc, indent=2)
            original = target.read_bytes()
            self.assertEqual(json.loads(original), doc)
            self.assertNotIn(b"\r", original)
            self.assertEqual(list(target.parent.iterdir()), [target])
            with patch("gateway.common.fs.os.replace", side_effect=OSError):
                with self.assertRaises(OSError):
                    write_json_atomic(target, {"other": 1})
            self.assertEqual(target.read_bytes(), original)
            self.assertEqual(list(target.parent.iterdir()), [target])

    def test_loopback_config(self):
        config = build_uvicorn_config(object(), port=14100)
        self.assertEqual((config.host, config.port), ("127.0.0.1", 14100))
        self.assertFalse(config.access_log)
        self.assertFalse(config.proxy_headers)
        self.assertEqual(config.forwarded_allow_ips, "")
        self.assertFalse(config.server_header)
        self.assertFalse(config.date_header)
        self.assertEqual(config.timeout_keep_alive, 5)

    def test_engines_are_independent(self):
        for engine, other in (("claude", "codex"), ("codex", "claude")):
            for path in (GATEWAY / engine).glob("*.py"):
                for node in ast.walk(ast.parse(path.read_text(encoding="utf-8-sig"))):
                    if isinstance(node, ast.Import):
                        names = [alias.name for alias in node.names]
                    elif isinstance(node, ast.ImportFrom):
                        names = [node.module or ""]
                        if node.module in (None, "gateway"):
                            names.extend(alias.name for alias in node.names)
                    else:
                        continue
                    for name in names:
                        self.assertNotIn(other, name.split("."), f"{path}:{node.lineno}")

    def test_legacy_modules_removed(self):
        for name in ("tray.py", "settings.py", "ui_launcher.py", "dpi.py"):
            self.assertFalse((GATEWAY / "claude" / name).exists(), name)
