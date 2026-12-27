"""Run the standalone suite against an untouched LOCALAPPDATA sentinel."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]


def inventory(directory: Path) -> dict[str, str]:
    result = {}
    for path in directory.rglob("*"):
        relative = path.relative_to(directory).as_posix()
        result[relative] = "directory" if path.is_dir() else hashlib.sha256(path.read_bytes()).hexdigest()
    return result


def main() -> int:
    (ROOT / "build").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="claude-isolation-", dir=ROOT / "build") as temp:
        root = Path(temp)
        local = root / "local"
        gateway = local / "LiteGateway"
        (gateway / "logs").mkdir(parents=True)
        (gateway / "claude-runtime.json").write_text('{"fixture":"do-not-touch"}', encoding="utf-8")
        (gateway / "logs" / "thin-gateway.log").write_text("fixture-log-do-not-touch\n", encoding="utf-8")
        (gateway / "logs" / "unrelated.log").write_text("fixture-other\n", encoding="utf-8")
        before = inventory(gateway)
        env = {**os.environ, "LOCALAPPDATA": str(local), "PYTHONPATH": str(ROOT / "src"),
               "TEMP": str(root), "TMP": str(root), "PYTHONIOENCODING": "utf-8"}
        proc = subprocess.run([sys.executable, "-B", "-m", "unittest", "discover", "-s", "tests/python/claude"],
                              cwd=ROOT, env=env, capture_output=True, text=True, encoding="utf-8", timeout=180)
        if proc.returncode != 0:
            print(proc.stderr[-8000:], file=sys.stderr)
            return proc.returncode or 1
        if inventory(gateway) != before:
            print("FAIL: standalone Claude tests modified the LOCALAPPDATA sentinel", file=sys.stderr)
            return 1
        print("PASS: standalone Claude suite leaves runtime and log sentinels byte-identical")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
