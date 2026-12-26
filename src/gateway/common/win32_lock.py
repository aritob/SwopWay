"""Windows user SID and cross-process mutex support, without pywin32."""
from __future__ import annotations

import ctypes
import hashlib
import os
from ctypes import wintypes
from pathlib import Path


def _libraries():
    if os.name != "nt":
        raise OSError("Windows mutexes require Windows")
    k = ctypes.WinDLL("kernel32", use_last_error=True)
    a = ctypes.WinDLL("advapi32", use_last_error=True)
    k.GetCurrentProcess.restype = wintypes.HANDLE
    k.CloseHandle.argtypes = [wintypes.HANDLE]
    k.CloseHandle.restype = wintypes.BOOL
    k.LocalFree.argtypes = [ctypes.c_void_p]
    k.LocalFree.restype = ctypes.c_void_p
    k.CreateMutexW.argtypes = [ctypes.c_void_p, wintypes.BOOL, wintypes.LPCWSTR]
    k.CreateMutexW.restype = wintypes.HANDLE
    k.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
    k.WaitForSingleObject.restype = wintypes.DWORD
    k.ReleaseMutex.argtypes = [wintypes.HANDLE]
    k.ReleaseMutex.restype = wintypes.BOOL
    a.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
    a.OpenProcessToken.restype = wintypes.BOOL
    a.GetTokenInformation.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(wintypes.DWORD)]
    a.GetTokenInformation.restype = wintypes.BOOL
    a.ConvertSidToStringSidW.argtypes = [ctypes.c_void_p, ctypes.POINTER(wintypes.LPWSTR)]
    a.ConvertSidToStringSidW.restype = wintypes.BOOL
    return k, a


def current_user_sid() -> str:
    k, a = _libraries()
    token = wintypes.HANDLE()
    if not a.OpenProcessToken(k.GetCurrentProcess(), 0x0008, ctypes.byref(token)):
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        needed = wintypes.DWORD()
        a.GetTokenInformation(token, 1, None, 0, ctypes.byref(needed))
        if not needed.value:
            raise ctypes.WinError(ctypes.get_last_error())
        buf = ctypes.create_string_buffer(needed.value)
        if not a.GetTokenInformation(token, 1, buf, needed, ctypes.byref(needed)):
            raise ctypes.WinError(ctypes.get_last_error())
        # TOKEN_USER begins with SID_AND_ATTRIBUTES, whose first field is PSID.
        sid = ctypes.cast(buf, ctypes.POINTER(ctypes.c_void_p)).contents.value
        result = wintypes.LPWSTR()
        if not a.ConvertSidToStringSidW(sid, ctypes.byref(result)):
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            return result.value
        finally:
            k.LocalFree(ctypes.cast(result, ctypes.c_void_p))
    finally:
        k.CloseHandle(token)


def store_mutex_name(store: str | Path, sid: str | None = None) -> str:
    identity = ((sid if sid is not None else current_user_sid()) + os.path.normcase(str(store))).encode()
    return "Global\\LiteGateway-" + hashlib.sha256(identity).hexdigest()


class NamedMutex:
    def __init__(self, name: str):
        self.k, _ = _libraries()
        self.handle = self.k.CreateMutexW(None, False, name)
        if not self.handle:
            raise ctypes.WinError(ctypes.get_last_error())
        self.acquired = False

    def acquire(self, timeout_ms: int) -> bool:
        result = self.k.WaitForSingleObject(self.handle, timeout_ms)
        if result in (0, 0x80):
            self.acquired = True
            return True
        if result == 0x102:
            return False
        raise ctypes.WinError(ctypes.get_last_error())

    def close(self) -> None:
        if self.handle:
            try:
                if self.acquired:
                    if not self.k.ReleaseMutex(self.handle):
                        raise ctypes.WinError(ctypes.get_last_error())
            finally:
                self.k.CloseHandle(self.handle)
                self.handle = None
                self.acquired = False
