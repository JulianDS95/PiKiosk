#!/usr/bin/env python3
"""Verifica la contraseña real del usuario de Raspberry Pi OS contra PAM (sin guardar clave alguna).
Compatible con armhf (32-bit) y aarch64 (64-bit). Se invoca vía sudo -n leyendo clave por stdin.
"""
import ctypes
import ctypes.util
import sys


def pam_verify(username: str, password: str) -> bool:
    # 1) Preferir python3-pam / python-pam si está instalado
    try:
        import pam  # type: ignore
        return bool(pam.pam().authenticate(username, password, service="sshd")) or bool(
            pam.pam().authenticate(username, password, service="login")
        )
    except Exception:
        pass

    # 2) Fallback seguro con libpam vía ctypes (firmas explícitas obligatorias en 64-bit aarch64)
    libpam_name = ctypes.util.find_library("pam")
    libc_name = ctypes.util.find_library("c")
    if not libpam_name or not libc_name:
        return False

    libpam = ctypes.CDLL(libpam_name)
    libc = ctypes.CDLL(libc_name)

    libc.strdup.argtypes = [ctypes.c_char_p]
    libc.strdup.restype = ctypes.c_void_p
    libc.calloc.argtypes = [ctypes.c_size_t, ctypes.c_size_t]
    libc.calloc.restype = ctypes.c_void_p

    class PamMessage(ctypes.Structure):
        _fields_ = [("msg_style", ctypes.c_int), ("msg", ctypes.c_char_p)]

    class PamResponse(ctypes.Structure):
        _fields_ = [("resp", ctypes.c_void_p), ("resp_retcode", ctypes.c_int)]

    CONV_FUNC = ctypes.CFUNCTYPE(
        ctypes.c_int,
        ctypes.c_int,
        ctypes.POINTER(ctypes.POINTER(PamMessage)),
        ctypes.POINTER(ctypes.POINTER(PamResponse)),
        ctypes.c_void_p,
    )

    class PamConv(ctypes.Structure):
        _fields_ = [("conv", CONV_FUNC), ("appdata_ptr", ctypes.c_void_p)]

    libpam.pam_start.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.POINTER(PamConv), ctypes.POINTER(ctypes.c_void_p)]
    libpam.pam_start.restype = ctypes.c_int
    libpam.pam_authenticate.argtypes = [ctypes.c_void_p, ctypes.c_int]
    libpam.pam_authenticate.restype = ctypes.c_int
    libpam.pam_end.argtypes = [ctypes.c_void_p, ctypes.c_int]
    libpam.pam_end.restype = ctypes.c_int

    pw_bytes = password.encode("utf-8")

    def my_conv(n_msg, msg, resp, appdata_ptr):
        resp_ptr = libc.calloc(n_msg, ctypes.sizeof(PamResponse))
        if not resp_ptr:
            return 1
        arr = (PamResponse * n_msg).from_address(resp_ptr)
        for i in range(n_msg):
            if msg[i].contents.msg_style in (1, 2):  # PAM_PROMPT_ECHO_OFF / ON
                arr[i].resp = libc.strdup(pw_bytes)
                arr[i].resp_retcode = 0
        resp[0] = ctypes.cast(resp_ptr, ctypes.POINTER(PamResponse))
        return 0

    conv_cb = CONV_FUNC(my_conv)
    conv = PamConv(conv_cb, None)

    for service in (b"sshd", b"login", b"passwd"):
        handle = ctypes.c_void_p()
        rc = libpam.pam_start(service, username.encode("utf-8"), ctypes.byref(conv), ctypes.byref(handle))
        if rc != 0:
            continue
        auth_rc = libpam.pam_authenticate(handle, 0)
        libpam.pam_end(handle, auth_rc)
        if auth_rc == 0:
            return True
    return False


def main() -> int:
    if len(sys.argv) < 2:
        return 2
    username = sys.argv[1].strip()
    password = sys.stdin.read().rstrip("\r\n")
    return 0 if pam_verify(username, password) else 1


if __name__ == "__main__":
    sys.exit(main())
