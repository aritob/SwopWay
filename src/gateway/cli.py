"""Entry point shared by the two independent gateway processes."""
from __future__ import annotations

import argparse
import sys


def main(argv: list[str] | None = None) -> int:
    for stream in (sys.stdin, sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8")
    argv = list(sys.argv[1:] if argv is None else argv)
    if not argv or argv[0] in ("-h", "--help"):
        parser = argparse.ArgumentParser(description="Lite Gateway for AI Agent")
        parser.add_argument("command", choices=("claude", "claude-bridge", "claude-secrets", "codex"))
        parser.print_help()
        return 0 if argv else 2
    command, *rest = argv
    if command == "claude":
        from .claude.runner import main as run
    elif command == "claude-bridge":
        from .claude.ui_bridge import main as run
    elif command == "claude-secrets":
        from .claude.secrets_cli import main as run
    elif command == "codex":
        from .codex.__main__ import main as run
    else:
        print("Unknown command. Use --help for available commands.", file=sys.stderr)
        return 2
    return run(rest)
