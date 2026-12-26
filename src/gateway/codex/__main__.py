"""Command line runner for the local Lite Gateway for Codex service.

Two modes are supported:
  --snapshot <file>    experiment/development route snapshot (raw credentials
                       only in that temporary test file);
  --state-dir <dir>    production state directory: DPAPI-protected secure.json,
                       active generation pointer, immutable routes.<N>.json.
                       Optional --staging-id/--generation starts a standby
                       preflight-only instance before formal files are committed.
                       Secrets never appear on the command line or in logs.
"""

from __future__ import annotations

import argparse
import json
import math
import sys
import threading
import time
from pathlib import Path

import uvicorn

from . import VERSION
from .app import create_app
from .routing import RouteConfigError, RouteSnapshot, snapshot_from_dict
from ..common.process import is_process_alive
from ..common.server import build_uvicorn_config
from .state import ControlPipeServer, GatewayState, GatewayStateError


def load_snapshot_file(path: Path):
    raw = path.read_text(encoding="utf-8")
    doc = json.loads(raw)
    if not isinstance(doc, dict):
        raise RouteConfigError("snapshot file must contain a JSON object")
    local_token = doc.get("localToken")
    if not isinstance(local_token, str) or not local_token:
        raise RouteConfigError("snapshot localToken is missing")
    snapshot = snapshot_from_dict(doc)
    return snapshot, local_token


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Lite Gateway for Codex local gateway")
    parser.add_argument("--snapshot", help="path to an experimental route snapshot JSON file")
    parser.add_argument("--state-dir", help="production gateway state directory")
    parser.add_argument("--staging-id", help="optional staging id for preflight-only startup")
    parser.add_argument("--generation", type=int, default=0, help="staged candidate generation")
    parser.add_argument("--parent-pid", type=int, default=0, help="parent tray pid for preflight lease cleanup")
    parser.add_argument("--parent-start-ticks", default="", help="parent tray start ticks for preflight lease cleanup")
    parser.add_argument("--preflight-ttl", type=float, default=90.0, help="bounded preflight lease seconds")
    parser.add_argument("--port", type=int, default=4200)
    args = parser.parse_args(argv)
    if not (1 <= args.port <= 65535):
        print("invalid port", file=sys.stderr)
        return 2
    if math.isnan(args.preflight_ttl) or math.isinf(args.preflight_ttl) or args.preflight_ttl < 0:
        print("invalid preflight ttl", file=sys.stderr)
        return 2
    if bool(args.snapshot) == bool(args.state_dir):
        print("provide exactly one of --snapshot or --state-dir", file=sys.stderr)
        return 2
    if args.staging_id and not args.state_dir:
        print("--staging-id requires --state-dir", file=sys.stderr)
        return 2

    state = None
    control_token = None
    reload_fn = None
    preflight_fn = None
    token_reload_fn = None
    activate_hook = None
    preflight_mode = False
    if args.state_dir:
        state = GatewayState(Path(args.state_dir), port=args.port)
        try:
            if args.staging_id:
                if args.generation < 1:
                    raise GatewayStateError("staged generation must be >= 1")
                staged_snap, local_token, control_token = state.load_staged_active(
                    args.staging_id, args.generation
                )
                snapshot = RouteSnapshot(
                    instance_id=staged_snap.instance_id,
                    version=VERSION,
                    generation=0,
                    ready=False,
                    routes=(),
                    credentials={},
                )
                preflight_mode = True
            else:
                snapshot, local_token, control_token = state.load_active()
        except GatewayStateError as exc:
            print("failed to load state: " + str(exc), file=sys.stderr)
            return 2

        def reload_callback(generation: int) -> RouteSnapshot:
            return state.load_generation(generation)

        def preflight_callback(staging_id: str, generation: int) -> RouteSnapshot:
            return state.load_staged_generation(staging_id, generation)

        def token_reload_callback() -> tuple[str, str]:
            sec = state.load_secure()
            return str(sec["localToken"]), str(sec["controlToken"])

        def on_activate(snap: RouteSnapshot) -> None:
            state.write_runtime(snap.instance_id, snap.generation, preflight=False)

        reload_fn = reload_callback
        preflight_fn = preflight_callback
        token_reload_fn = token_reload_callback
        activate_hook = on_activate
    else:
        try:
            snapshot, local_token = load_snapshot_file(Path(args.snapshot))
        except Exception as exc:
            print("failed to load snapshot: " + type(exc).__name__, file=sys.stderr)
            return 2

    app = create_app(
        snapshot,
        local_token,
        port=args.port,
        version=VERSION,
        control_token=control_token,
        reload_callback=reload_fn,
        preflight_callback=preflight_fn,
        activate_hook=activate_hook,
        token_reload_callback=token_reload_fn,
        preflight_mode=preflight_mode,
    )
    config = build_uvicorn_config(app, host="127.0.0.1", port=args.port, log_level="warning")
    server = uvicorn.Server(config)

    if state is None:
        print(
            "READY instance={0} generation={1} port={2} models={3}".format(
                snapshot.instance_id, snapshot.generation, args.port, len(snapshot.routes)
            ),
            flush=True,
        )
        server.run()
        return 0

    def pipe_status() -> dict[str, object]:
        snap: RouteSnapshot = app.state.snapshot
        return {
            "version": app.state.version,
            "instanceId": snap.instance_id,
            "generation": snap.generation,
            "port": args.port,
            "ready": bool(snap.ready),
            "preflight": bool(app.state.preflight_mode),
        }

    pipe_server = ControlPipeServer(state.state_dir, args.port, pipe_status)
    server_thread = threading.Thread(target=server.run, name="lite-gateway", daemon=True)
    server_thread.start()
    deadline = time.monotonic() + 15
    while not server.started and server_thread.is_alive() and time.monotonic() < deadline:
        time.sleep(0.02)
    if not server.started:
        print("failed to bind gateway port", file=sys.stderr)
        return 2
    try:
        pipe_server.start()
        state.write_runtime(snapshot.instance_id, snapshot.generation, preflight=preflight_mode)
        print(
            "READY instance={0} generation={1} port={2} models={3}".format(
                snapshot.instance_id, snapshot.generation, args.port, len(snapshot.routes)
            ),
            flush=True,
        )
        if preflight_mode:
            preflight_deadline = (time.monotonic() + float(args.preflight_ttl)) if args.preflight_ttl > 0 else None
            while server_thread.is_alive() and app.state.preflight_mode:
                parent_gone = (
                    args.parent_pid > 0
                    and not is_process_alive(args.parent_pid, str(args.parent_start_ticks or ""))
                )
                ttl_expired = preflight_deadline is not None and time.monotonic() >= preflight_deadline
                if parent_gone or ttl_expired:
                    with app.state.control_lock:
                        if app.state.preflight_mode:
                            app.state.preflight_expired = True
                            server.should_exit = True
                            break
                server_thread.join(timeout=0.1)
        while server_thread.is_alive():
            server_thread.join(timeout=0.5)
    except KeyboardInterrupt:
        server.should_exit = True
        server_thread.join(timeout=5)
    except Exception as exc:
        print("gateway runtime failed: " + type(exc).__name__, file=sys.stderr)
        server.should_exit = True
        server_thread.join(timeout=5)
        return 2
    finally:
        server.should_exit = True
        pipe_server.stop()
        state.remove_runtime()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
