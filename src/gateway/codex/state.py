"""Production gateway state: protected secrets, generation pointer, runtime identity.

Secrets are stored only as current-user DPAPI blobs (base64). Route snapshots
contain no raw credentials; the gateway resolves each route's credentialRef
against the protected store and verifies that the stored normalized baseUrl
matches the route. Nothing here reads auth.json or logs secret values.
"""

from __future__ import annotations

import base64
import ctypes
import hashlib
import json
import os
import re
import sys
import threading
from ctypes import wintypes
from pathlib import Path
from typing import Any, Callable

from ..common.fs import write_json_atomic
from ..common.process import FILETIME_TO_DOTNET_TICKS, get_process_start_ticks, is_process_alive
from . import VERSION
from .credentials import unprotect_text
from .routing import RouteConfigError, RouteSnapshot, normalize_base_url, snapshot_from_dict

_STAGING_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")

_TOKEN_QUERY = 0x0008
_TOKEN_USER = 1
_PIPE_ACCESS_DUPLEX = 0x00000003
_PIPE_TYPE_BYTE = 0x00000000
_PIPE_READMODE_BYTE = 0x00000000
_PIPE_WAIT = 0x00000000
_PIPE_UNLIMITED_INSTANCES = 255
_ERROR_PIPE_CONNECTED = 535
_INVALID_HANDLE_VALUE = wintypes.HANDLE(-1).value
_GENERIC_READ = 0x80000000
_GENERIC_WRITE = 0x40000000
_OPEN_EXISTING = 3
_SDDL_REVISION_1 = 1


class GatewayStateError(RuntimeError):
    """Raised when the on-disk gateway state cannot be used safely."""


def _read_json(path: Path) -> Any:
    try:
        raw = path.read_text(encoding="utf-8")
        doc = json.loads(raw)
    except FileNotFoundError as exc:
        raise GatewayStateError("state file is missing: " + path.name) from exc
    except (OSError, ValueError) as exc:
        raise GatewayStateError("state file is invalid: " + path.name) from exc
    if not isinstance(doc, dict):
        raise GatewayStateError("state file must contain a JSON object: " + path.name)
    return doc


def _write_json_atomic(path: Path, doc: dict[str, Any]) -> None:
    write_json_atomic(path, doc, indent=2)


class _SidAndAttributes(ctypes.Structure):
    _fields_ = [("Sid", ctypes.c_void_p), ("Attributes", wintypes.DWORD)]


class _TokenUser(ctypes.Structure):
    _fields_ = [("User", _SidAndAttributes)]


class _SecurityAttributes(ctypes.Structure):
    _fields_ = [
        ("nLength", wintypes.DWORD),
        ("lpSecurityDescriptor", ctypes.c_void_p),
        ("bInheritHandle", wintypes.BOOL),
    ]


def get_current_user_sid() -> str:
    """Return the Windows SID string of the current process user."""
    if sys.platform != "win32":
        return ""
    kernel32 = ctypes.windll.kernel32
    advapi32 = ctypes.windll.advapi32
    kernel32.GetCurrentProcess.restype = wintypes.HANDLE
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel32.CloseHandle.restype = wintypes.BOOL
    kernel32.LocalFree.argtypes = [ctypes.c_void_p]
    kernel32.LocalFree.restype = ctypes.c_void_p
    advapi32.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
    advapi32.OpenProcessToken.restype = wintypes.BOOL
    advapi32.GetTokenInformation.argtypes = [
        wintypes.HANDLE,
        ctypes.c_int,
        ctypes.c_void_p,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
    ]
    advapi32.GetTokenInformation.restype = wintypes.BOOL
    advapi32.ConvertSidToStringSidW.argtypes = [ctypes.c_void_p, ctypes.POINTER(wintypes.LPWSTR)]
    advapi32.ConvertSidToStringSidW.restype = wintypes.BOOL

    token = wintypes.HANDLE()
    if not advapi32.OpenProcessToken(kernel32.GetCurrentProcess(), _TOKEN_QUERY, ctypes.byref(token)):
        return ""
    try:
        needed = wintypes.DWORD(0)
        advapi32.GetTokenInformation(token, _TOKEN_USER, None, 0, ctypes.byref(needed))
        if needed.value <= 0:
            return ""
        buf = (ctypes.c_ubyte * needed.value)()
        if not advapi32.GetTokenInformation(token, _TOKEN_USER, ctypes.byref(buf), needed, ctypes.byref(needed)):
            return ""
        user = ctypes.cast(ctypes.byref(buf), ctypes.POINTER(_TokenUser)).contents
        sid_ptr = wintypes.LPWSTR()
        if not advapi32.ConvertSidToStringSidW(user.User.Sid, ctypes.byref(sid_ptr)):
            return ""
        try:
            return str(sid_ptr.value or "")
        finally:
            if sid_ptr:
                kernel32.LocalFree(sid_ptr)
    finally:
        kernel32.CloseHandle(token)


def get_exe_path() -> str:
    try:
        return str(Path(sys.executable).resolve())
    except Exception:
        return str(sys.executable)


def get_control_pipe_name(state_dir: Path, port: int = 4200) -> str:
    try:
        norm = str(Path(state_dir).resolve()).lower()
    except Exception:
        norm = str(state_dir).lower()
    digest = hashlib.sha256((norm + "|" + str(int(port))).encode("utf-8")).hexdigest()
    return "lite-gateway-ctrl-" + digest[:16]


def validate_staging_id(staging_id: Any) -> str:
    if not isinstance(staging_id, str) or not _STAGING_ID_RE.fullmatch(staging_id):
        raise GatewayStateError("staging id is invalid")
    return staging_id


def _decode_protected(value: Any, label: str) -> str:
    if not isinstance(value, str) or not value:
        raise GatewayStateError("protected secret is missing: " + label)
    try:
        text = unprotect_text(value)
    except Exception as exc:
        raise GatewayStateError("protected secret could not be decrypted: " + label) from exc
    if not text:
        raise GatewayStateError("protected secret is empty: " + label)
    return text


def _load_secure_file(path: Path) -> dict[str, Any]:
    doc = _read_json(path)
    if doc.get("protected") is not True:
        raise GatewayStateError("secure store is not marked protected")
    local_token = _decode_protected(doc.get("localToken"), "localToken")
    control_token = _decode_protected(doc.get("controlToken"), "controlToken")
    credentials: dict[str, dict[str, str]] = {}
    raw_creds = doc.get("credentials")
    if not isinstance(raw_creds, dict):
        raise GatewayStateError("credential store is missing")
    for provider_id, item in raw_creds.items():
        if not isinstance(provider_id, str) or not provider_id or not isinstance(item, dict):
            raise GatewayStateError("credential entry is invalid")
        if item.get("protected") is not True:
            raise GatewayStateError("credential entry is not marked protected")
        base_url = normalize_base_url(str(item.get("baseUrl", "")))
        token = _decode_protected(item.get("token"), "credential " + provider_id)
        credentials[provider_id] = {"baseUrl": base_url, "token": token}
    return {
        "localToken": local_token,
        "controlToken": control_token,
        "credentials": credentials,
    }


class GatewayState:
    def __init__(self, state_dir: Path, port: int = 4200) -> None:
        self.state_dir = Path(state_dir)
        self.port = int(port)
        self.secure_path = self.state_dir / "secure.json"
        self.active_path = self.state_dir / "active.json"
        self.runtime_path = self.state_dir / "runtime.json"

    def load_secure(self) -> dict[str, Any]:
        return _load_secure_file(self.secure_path)

    def _load_generation_from_dir(self, base_dir: Path, generation: int, secure: dict[str, Any]) -> RouteSnapshot:
        if not isinstance(generation, int) or isinstance(generation, bool) or generation < 0:
            raise GatewayStateError("generation is invalid")
        route_path = base_dir / ("routes.{0}.json".format(generation))
        doc = _read_json(route_path)
        if doc.get("generation") != generation:
            raise GatewayStateError("route snapshot generation mismatch")
        doc.pop("credentials", None)
        creds: dict[str, str] = {}
        routes = doc.get("routes")
        if not isinstance(routes, list):
            raise GatewayStateError("route snapshot routes are invalid")
        secure_creds = secure.get("credentials", {})
        for route in routes:
            if not isinstance(route, dict):
                raise GatewayStateError("route entry is invalid")
            ref = route.get("credentialRef")
            try:
                base_url = normalize_base_url(str(route.get("baseUrl", "")))
            except RouteConfigError as exc:
                raise GatewayStateError("route baseUrl is invalid") from exc
            entry = secure_creds.get(ref) if isinstance(ref, str) else None
            if entry is None or entry.get("baseUrl") != base_url or not entry.get("token"):
                route["available"] = False
                route["unavailableReason"] = "credential unavailable"
            else:
                creds[ref] = entry["token"]
        try:
            snapshot = snapshot_from_dict(doc, credentials=creds)
        except RouteConfigError as exc:
            raise GatewayStateError("route snapshot is invalid: " + str(exc)) from exc
        if not snapshot.ready:
            raise GatewayStateError("route snapshot is not ready")
        return snapshot

    def load_generation(self, generation: int, secure: dict[str, Any] | None = None) -> RouteSnapshot:
        if secure is None:
            secure = self.load_secure()
        return self._load_generation_from_dir(self.state_dir, generation, secure)

    def load_staged_generation(self, staging_id: str, generation: int) -> RouteSnapshot:
        sid = validate_staging_id(staging_id)
        stage_dir = self.state_dir / "staging" / sid
        secure = _load_secure_file(stage_dir / "secure.json")
        return self._load_generation_from_dir(stage_dir, generation, secure)

    def load_staged_active(self, staging_id: str, generation: int) -> tuple[RouteSnapshot, str, str]:
        sid = validate_staging_id(staging_id)
        stage_dir = self.state_dir / "staging" / sid
        secure = _load_secure_file(stage_dir / "secure.json")
        snapshot = self._load_generation_from_dir(stage_dir, generation, secure)
        return snapshot, str(secure["localToken"]), str(secure["controlToken"])

    def load_active(self) -> tuple[RouteSnapshot, str, str]:
        pointer = _read_json(self.active_path)
        generation = pointer.get("generation")
        if not isinstance(generation, int) or isinstance(generation, bool) or generation < 0:
            raise GatewayStateError("active generation is invalid")
        secure = self.load_secure()
        snapshot = self.load_generation(generation, secure)
        return snapshot, str(secure["localToken"]), str(secure["controlToken"])

    def write_runtime(self, instance_id: str, generation: int, *, preflight: bool = False) -> None:
        doc = {
            "pid": os.getpid(),
            "startTicks": str(get_process_start_ticks()),
            "exePath": get_exe_path(),
            "userSid": get_current_user_sid(),
            "version": VERSION,
            "instanceId": instance_id,
            "generation": generation,
            "port": self.port,
            "pipeName": get_control_pipe_name(self.state_dir, self.port),
            "preflight": bool(preflight),
            "ready": True,
        }
        _write_json_atomic(self.runtime_path, doc)

    def remove_runtime(self) -> None:
        try:
            doc = _read_json(self.runtime_path)
            if doc.get("pid") != os.getpid():
                return
            self.runtime_path.unlink(missing_ok=True)
        except Exception:
            pass


class ControlPipeServer:
    """Current-user-only Windows named pipe for gateway identity handshakes."""

    def __init__(self, state_dir: Path, port: int, status_fn: Callable[[], dict[str, Any]]) -> None:
        self.state_dir = Path(state_dir)
        self.port = int(port)
        self.pipe_name = get_control_pipe_name(self.state_dir, self.port)
        self.pipe_path = r"\\.\pipe\\" + self.pipe_name
        self.status_fn = status_fn
        self._stopping = threading.Event()
        self._thread: threading.Thread | None = None
        self._user_sid = get_current_user_sid()
        self._kernel32 = None
        self._advapi32 = None
        self._first_pipe = None

    def _init_win32(self) -> None:
        if sys.platform != "win32":
            raise GatewayStateError("control pipe requires Windows")
        if not self._user_sid:
            raise GatewayStateError("current user SID is unavailable")
        k32 = ctypes.windll.kernel32
        adv = ctypes.windll.advapi32
        k32.CreateNamedPipeW.argtypes = [
            wintypes.LPCWSTR,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.DWORD,
            ctypes.POINTER(_SecurityAttributes),
        ]
        k32.CreateNamedPipeW.restype = wintypes.HANDLE
        k32.ConnectNamedPipe.argtypes = [wintypes.HANDLE, ctypes.c_void_p]
        k32.ConnectNamedPipe.restype = wintypes.BOOL
        k32.DisconnectNamedPipe.argtypes = [wintypes.HANDLE]
        k32.DisconnectNamedPipe.restype = wintypes.BOOL
        k32.ReadFile.argtypes = [
            wintypes.HANDLE,
            ctypes.c_void_p,
            wintypes.DWORD,
            ctypes.POINTER(wintypes.DWORD),
            ctypes.c_void_p,
        ]
        k32.ReadFile.restype = wintypes.BOOL
        k32.WriteFile.argtypes = [
            wintypes.HANDLE,
            ctypes.c_void_p,
            wintypes.DWORD,
            ctypes.POINTER(wintypes.DWORD),
            ctypes.c_void_p,
        ]
        k32.WriteFile.restype = wintypes.BOOL
        k32.FlushFileBuffers.argtypes = [wintypes.HANDLE]
        k32.FlushFileBuffers.restype = wintypes.BOOL
        k32.CloseHandle.argtypes = [wintypes.HANDLE]
        k32.CloseHandle.restype = wintypes.BOOL
        k32.LocalFree.argtypes = [ctypes.c_void_p]
        k32.LocalFree.restype = ctypes.c_void_p
        k32.CreateFileW.argtypes = [
            wintypes.LPCWSTR,
            wintypes.DWORD,
            wintypes.DWORD,
            ctypes.c_void_p,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.HANDLE,
        ]
        k32.CreateFileW.restype = wintypes.HANDLE
        adv.ConvertStringSecurityDescriptorToSecurityDescriptorW.argtypes = [
            wintypes.LPCWSTR,
            wintypes.DWORD,
            ctypes.POINTER(ctypes.c_void_p),
            ctypes.c_void_p,
        ]
        adv.ConvertStringSecurityDescriptorToSecurityDescriptorW.restype = wintypes.BOOL
        self._kernel32 = k32
        self._advapi32 = adv

    def _create_pipe_instance(self):
        sddl = "D:P(A;;GA;;;" + self._user_sid + ")"
        sd_ptr = ctypes.c_void_p()
        ok = self._advapi32.ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl,
            _SDDL_REVISION_1,
            ctypes.byref(sd_ptr),
            None,
        )
        if not ok:
            raise GatewayStateError("failed to build control pipe security descriptor")
        try:
            sa = _SecurityAttributes(ctypes.sizeof(_SecurityAttributes), sd_ptr, False)
            handle = self._kernel32.CreateNamedPipeW(
                self.pipe_path,
                _PIPE_ACCESS_DUPLEX,
                _PIPE_TYPE_BYTE | _PIPE_READMODE_BYTE | _PIPE_WAIT,
                _PIPE_UNLIMITED_INSTANCES,
                4096,
                4096,
                1000,
                ctypes.byref(sa),
            )
            if handle == _INVALID_HANDLE_VALUE or not handle:
                raise GatewayStateError("failed to create control pipe")
            return handle
        finally:
            if sd_ptr:
                self._kernel32.LocalFree(sd_ptr)

    def _handle_client(self, handle) -> None:
        buf = (ctypes.c_char * 4096)()
        read_bytes = wintypes.DWORD(0)
        ok = self._kernel32.ReadFile(handle, ctypes.byref(buf), 4096, ctypes.byref(read_bytes), None)
        if not ok or read_bytes.value <= 0:
            return
        raw = bytes(buf[: read_bytes.value]).split(b"\n", 1)[0]
        try:
            req = json.loads(raw.decode("utf-8"))
        except Exception:
            req = {}
        if not isinstance(req, dict) or req.get("op") != "handshake":
            resp = {"ok": False, "error": "invalid_request"}
        else:
            nonce = req.get("nonce")
            if not isinstance(nonce, str) or len(nonce) > 128:
                resp = {"ok": False, "error": "invalid_nonce"}
            else:
                info = dict(self.status_fn())
                info["ok"] = True
                info["nonce"] = nonce
                info["pid"] = os.getpid()
                info["startTicks"] = str(get_process_start_ticks())
                info["exePath"] = get_exe_path()
                info["userSid"] = self._user_sid
                resp = info
        out = (json.dumps(resp, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
        written = wintypes.DWORD(0)
        self._kernel32.WriteFile(handle, out, len(out), ctypes.byref(written), None)
        self._kernel32.FlushFileBuffers(handle)

    def _serve_loop(self) -> None:
        pending = self._first_pipe
        self._first_pipe = None
        while not self._stopping.is_set():
            handle = pending
            pending = None
            if handle is None:
                try:
                    handle = self._create_pipe_instance()
                except Exception:
                    break
            try:
                connected = self._kernel32.ConnectNamedPipe(handle, None)
                if not connected:
                    err = ctypes.GetLastError()
                    if err != _ERROR_PIPE_CONNECTED:
                        continue
                if self._stopping.is_set():
                    break
                try:
                    self._handle_client(handle)
                except Exception:
                    pass
                try:
                    self._kernel32.DisconnectNamedPipe(handle)
                except Exception:
                    pass
            finally:
                try:
                    self._kernel32.CloseHandle(handle)
                except Exception:
                    pass

    def start(self) -> None:
        self._init_win32()
        self._first_pipe = self._create_pipe_instance()
        self._thread = threading.Thread(target=self._serve_loop, name="lite-gateway-pipe", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stopping.set()
        if self._kernel32 is not None:
            try:
                h = self._kernel32.CreateFileW(
                    self.pipe_path,
                    _GENERIC_READ | _GENERIC_WRITE,
                    0,
                    None,
                    _OPEN_EXISTING,
                    0,
                    None,
                )
                if h != _INVALID_HANDLE_VALUE and h:
                    self._kernel32.CloseHandle(h)
            except Exception:
                pass
        if self._thread is not None:
            self._thread.join(timeout=2.0)
            self._thread = None
