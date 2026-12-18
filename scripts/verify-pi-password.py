#!/usr/bin/env python3
"""Verifica la contraseña real del usuario de Raspberry Pi OS contra PAM (sin guardar clave alguna).
Se invoca vía sudo -n desde backend/auth.py leyendo la contraseña por stdin (nunca por argv).
"""
import ctypes
import ctypes.util
import sys

def pam_verify(username: str, password: str) -> bool:
    try:
        import pam  # type: ignore
        return bool(pam.pam().authenticate(username, password, service="login"))
    except Exception:
        pass

    # Fallback con libpam vía ctypes (sin dependencias extra)
    libpam_name = ctypes.util.find_library("pam")
    libc_name = ctypes.util.find_library("c")
    if not libpam_name or not libc_name:
        return False

    libpam = ctypes.CDLL(libpam_name)
    libc = ctypes.CDLL(libc_name)
    libc.strdup.argtypes = [ctypes.c_char_p]
    libc.strdup.restype = ctypes.c_void_p

    class PamMessage(ctypes.Structure):
        _fields_ = [("msg_style", ctypes.c_int), ("msg", ctypes.c_char_p)]

    class PamResponse(ctypes.Structure):
        _fields_ = [("resp", ctypes.c_void_p), ("resp_retcode", ctypes.c_int)]

    CONV_FUNC = ctypes.CFUNCTYPE(
        ctypes.c_int, ctypes.c_int,
        ctypes.POINTER(ctypes.POINTER(PamMessage)),
        ctypes.POINTER(ctypes.POINTER(PamResponse)),
        ctypes.c_void_p,
    )

    class PamConv(ctypes.Structure):
        _fields_ = [("conv", CONV_FUNC), ("appdata_ptr", ctypes.c_void_p)]

    pw_bytes = password.encode("utf-8")

    def my_conv(n_msg, msg, resp, appdata_ptr):
        arr = (PamResponse * n_msg)()
        for i in range(n_msg):
            if msg[i].contents.msg_style in (1, 2):  # PAM_PROMPT_ECHO_OFF / ON
                arr[i].resp = libc.strdup(pw_bytes)
                arr[i].resp_retcode = 0
        resp_ptr = libc.calloc(n_msg, ctypes.sizeof(PamResponse))
        ctypes.memmove(resp_ptr, arr, n_msg * ctypes.sizeof(PamResponse))
        resp[0] = ctypes.cast(resp_ptr, ctypes.POINTER(PamResponse))
        return 0

    conv = PamConv(CONV_FUNC(my_conv), None)
    handle = ctypes.c_void_p()
    rc = libpam.pam_start(b"login", username.encode("utf-8"), ctypes.byref(conv), ctypes.byref(handle))
    if rc != 0:
        return False
    auth_rc = libpam.pam_authenticate(handle, 0)
    libpam.pam_end(handle, auth_rc)
    return auth_rc == 0


def main() -> int:
    if len(sys.argv) < 2:
        return 2
    username = sys.argv[1]
    password = sys.stdin.read().rstrip("\r\n")
    return 0 if pam_verify(username, password) else 1


if __name__ == "__main__":
    sys.exit(main())
