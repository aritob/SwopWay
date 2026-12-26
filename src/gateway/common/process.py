"""Windows process identity and liveness checks."""

import ctypes
import sys
from ctypes import wintypes

FILETIME_TO_DOTNET_TICKS = 504911232000000000
_PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
_SYNCHRONIZE = 0x00100000
_STILL_ACTIVE = 259
_WAIT_TIMEOUT = 0x00000102


def _get_handle_start_ticks(handle) -> int:
    if sys.platform != "win32" or not handle:
        return 0
    kernel32 = ctypes.windll.kernel32
    kernel32.GetProcessTimes.argtypes = [
        wintypes.HANDLE,
        ctypes.POINTER(wintypes.FILETIME),
        ctypes.POINTER(wintypes.FILETIME),
        ctypes.POINTER(wintypes.FILETIME),
        ctypes.POINTER(wintypes.FILETIME),
    ]
    kernel32.GetProcessTimes.restype = wintypes.BOOL
    creation = wintypes.FILETIME()
    exit_time = wintypes.FILETIME()
    kernel_time = wintypes.FILETIME()
    user_time = wintypes.FILETIME()
    ok = kernel32.GetProcessTimes(
        handle,
        ctypes.byref(creation),
        ctypes.byref(exit_time),
        ctypes.byref(kernel_time),
        ctypes.byref(user_time),
    )
    if not ok:
        return 0
    ticks = (int(creation.dwHighDateTime) << 32) | int(creation.dwLowDateTime)
    return ticks + FILETIME_TO_DOTNET_TICKS


def get_process_start_ticks() -> int:
    """Return the current process creation time in .NET UTC ticks."""
    if sys.platform != "win32":
        return 0
    kernel32 = ctypes.windll.kernel32
    kernel32.GetCurrentProcess.restype = wintypes.HANDLE
    return _get_handle_start_ticks(kernel32.GetCurrentProcess())


def is_process_alive(pid: int, expected_start_ticks: str = "") -> bool:
    """Return True when the given PID is running and matches expected start ticks."""
    if sys.platform != "win32":
        return False
    try:
        pid_int = int(pid)
    except (TypeError, ValueError):
        return False
    if pid_int <= 0:
        return False
    kernel32 = ctypes.windll.kernel32
    kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel32.OpenProcess.restype = wintypes.HANDLE
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel32.CloseHandle.restype = wintypes.BOOL
    kernel32.GetExitCodeProcess.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
    kernel32.GetExitCodeProcess.restype = wintypes.BOOL
    kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
    kernel32.WaitForSingleObject.restype = wintypes.DWORD

    handle = kernel32.OpenProcess(_PROCESS_QUERY_LIMITED_INFORMATION | _SYNCHRONIZE, False, pid_int)
    can_wait = True
    if not handle:
        handle = kernel32.OpenProcess(_PROCESS_QUERY_LIMITED_INFORMATION, False, pid_int)
        can_wait = False
    if not handle:
        return False
    try:
        exit_code = wintypes.DWORD(0)
        if not kernel32.GetExitCodeProcess(handle, ctypes.byref(exit_code)):
            return False
        if exit_code.value != _STILL_ACTIVE:
            return False
        if can_wait:
            wait_res = kernel32.WaitForSingleObject(handle, 0)
            if wait_res != _WAIT_TIMEOUT:
                return False
        if expected_start_ticks:
            actual_ticks = _get_handle_start_ticks(handle)
            if actual_ticks <= 0 or str(actual_ticks) != str(expected_start_ticks):
                return False
        return True
    finally:
        kernel32.CloseHandle(handle)
