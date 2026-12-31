#!/bin/sh
# Standalone decoupled certificate delivery client installer (latiao-cert)
# Public-safe POSIX sh entry for Debian 12/13 (systemd) and Alpine 3.20+ (OpenRC).
set -eu
umask 077
export PATH=/usr/sbin:/sbin:/usr/bin:/bin:/usr/local/bin LC_ALL=C

PKG_VERSION="1.0.1"
CLIENT_SHA256="e6db5a848cdf5475d87fb1b00957470c4274b316363515333f7f1525802b6416"
INSTALL_LIBEXEC="/usr/local/libexec/latiao-cert"
CLIENT_PATH="$INSTALL_LIBEXEC/client.py"
LOOP_PATH="$INSTALL_LIBEXEC/sync-loop.sh"
BIN_PATH="/usr/local/bin/latiao-cert"
MANIFEST_PATH="$INSTALL_LIBEXEC/manifest.env"
STATE_ROOT="/var/lib/latiao-cert"
LOCK_DIR="/var/lock/latiao-cert-install.lock"
SYSTEMD_SVC="/etc/systemd/system/latiao-cert-sync.service"
SYSTEMD_TMR="/etc/systemd/system/latiao-cert-sync.timer"
OPENRC_SVC="/etc/init.d/latiao-cert-sync"

usage() {
    cat <<'HELP'
Usage: sh install.sh [check|--dry-run|--apply|status|version|uninstall [--purge] [--force]]
  check / --dry-run   Read-only preflight check (default).
  --apply             Install missing runtime packages (if needed), install or atomically upgrade latiao-cert.
  status              Show installed version, managed state, and active certificate leases.
  version             Print installer package version.
  uninstall           Remove latiao-cert binary and sync unit (refuses if active leases exist unless --force).
  --purge             With uninstall: remove /var/lib/latiao-cert after all leases and pending revokes are cleared.
HELP
}

fail() {
    printf 'latiao-cert-install: ERROR: %s\n' "$1" >&2
    exit "${2:-1}"
}

action=""
opt_purge=0
opt_force=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h|help) usage; exit 0 ;;
        version|--version) printf '%s\n' "$PKG_VERSION"; exit 0 ;;
        check|--dry-run) [ -z "$action" ] || fail "multiple_actions" 64; action="check" ;;
        --apply|install|upgrade) [ -z "$action" ] || fail "multiple_actions" 64; action="apply" ;;
        status) [ -z "$action" ] || fail "multiple_actions" 64; action="status" ;;
        uninstall) [ -z "$action" ] || fail "multiple_actions" 64; action="uninstall" ;;
        --purge) opt_purge=1 ;;
        --force) opt_force=1 ;;
        *) fail "unknown_argument:$1" 64 ;;
    esac
    shift
done
[ -n "$action" ] || action="check"

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" | awk '{print $NF}'
    else
        fail "missing_sha256_tool" 2
    fi
}

detect_os() {
    os_id="unknown"
    os_ver="0"
    if [ -r /etc/os-release ]; then
        os_id=$(awk -F= '$1=="ID"{gsub(/"/,"",$2); print $2; exit}' /etc/os-release)
        os_ver=$(awk -F= '$1=="VERSION_ID"{gsub(/"/,"",$2); print $2; exit}' /etc/os-release)
    fi
    init_mgr="none"
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        init_mgr="systemd"
    elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1 && command -v supervise-daemon >/dev/null 2>&1; then
        init_mgr="openrc"
    fi
}

check_missing_deps() {
    missing=""
    for cmd in python3 openssl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing="$missing $cmd"
        fi
    done
    if [ ! -f /etc/ssl/certs/ca-certificates.crt ] && [ ! -d /etc/ssl/certs ]; then
        missing="$missing ca-certificates"
    fi
    missing=$(printf '%s' "$missing" | sed 's/^ //')
}

inspect_existing() {
    install_state="ready"
    installed_ver=""
    if [ -e "$MANIFEST_PATH" ]; then
        if [ -L "$MANIFEST_PATH" ] || [ ! -f "$MANIFEST_PATH" ]; then
            install_state="conflict:invalid_manifest"
            return 0
        fi
        m_ver=$(awk -F= '$1=="VERSION"{print $2; exit}' "$MANIFEST_PATH")
        m_csha=$(awk -F= '$1=="CLIENT_SHA256"{print $2; exit}' "$MANIFEST_PATH")
        m_bsha=$(awk -F= '$1=="BIN_SHA256"{print $2; exit}' "$MANIFEST_PATH")
        m_lsha=$(awk -F= '$1=="LOOP_SHA256"{print $2; exit}' "$MANIFEST_PATH")
        if [ ! -f "$CLIENT_PATH" ] || [ -L "$CLIENT_PATH" ] || [ ! -f "$BIN_PATH" ] || [ -L "$BIN_PATH" ] || [ ! -f "$LOOP_PATH" ] || [ -L "$LOOP_PATH" ]; then
            install_state="conflict:partial_install"
            return 0
        fi
        cur_csha=$(sha256_file "$CLIENT_PATH")
        cur_bsha=$(sha256_file "$BIN_PATH")
        cur_lsha=$(sha256_file "$LOOP_PATH")
        if [ "$cur_csha" != "$m_csha" ] || [ "$cur_bsha" != "$m_bsha" ] || [ "$cur_lsha" != "$m_lsha" ]; then
            install_state="conflict:modified_files"
            return 0
        fi
        installed_ver="$m_ver"
        if [ "$m_csha" = "$CLIENT_SHA256" ] && [ "$m_ver" = "$PKG_VERSION" ]; then
            install_state="active"
        else
            install_state="upgrade-ready"
        fi
    elif [ -e "$CLIENT_PATH" ] || [ -e "$BIN_PATH" ] || [ -e "$SYSTEMD_SVC" ] || [ -e "$OPENRC_SVC" ]; then
        install_state="conflict:unmanaged_existing_files"
    fi
}

acquire_lock() {
    mkdir -p /var/lock
    tries=0
    while ! mkdir "$LOCK_DIR" 2>/dev/null; do
        tries=$((tries + 1))
        if [ "$tries" -ge 100 ]; then
            fail "install_lock_busy" 26
        fi
        sleep 0.1 2>/dev/null || sleep 1
    done
    trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT INT TERM HUP
}

install_missing_packages() {
    check_missing_deps
    [ -n "$missing" ] || return 0
    pkgs=""
    for item in $missing; do
        case "$item" in
            python3) pkgs="$pkgs python3" ;;
            openssl) pkgs="$pkgs openssl" ;;
            ca-certificates) pkgs="$pkgs ca-certificates" ;;
        esac
    done
    pkgs=$(printf '%s' "$pkgs" | sed 's/^ //')
    [ -n "$pkgs" ] || return 0
    case "$os_id" in
        debian|ubuntu)
            command -v apt-get >/dev/null 2>&1 || fail "missing_apt_get" 2
            DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=1 -o Acquire::http::Timeout=20 update >/dev/null
            # shellcheck disable=SC2086
            DEBIAN_FRONTEND=noninteractive apt-get -y --no-install-recommends --no-upgrade --no-remove install $pkgs >/dev/null
            ;;
        alpine)
            command -v apk >/dev/null 2>&1 || fail "missing_apk" 2
            # shellcheck disable=SC2086
            apk add --no-cache $pkgs >/dev/null
            ;;
        *)
            fail "unsupported_os_for_pkg_install:$os_id" 2
            ;;
    esac
    check_missing_deps
    [ -z "$missing" ] || fail "missing_deps_after_install:$missing" 2
}

emit_client() {
    cat > "$1" <<'__LATIAO_CERT_CLIENT_EOF__'
#!/usr/bin/env python3
"""Standalone public-safe certificate delivery client (latiao-cert).

Self-contained: uses ONLY Python 3 standard library + OpenSSL 3.x CLI.
Contains ZERO hardcoded infrastructure domains, credentials, or proxy logic.
Never modifies consumer configurations and never restarts consumer services.
"""

from __future__ import annotations

import argparse
import base64
from contextlib import contextmanager
import datetime as dt
import fcntl
import grp
import hashlib
import hmac
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import signal
import socket
import ssl
import stat
import subprocess
import sys
import tempfile
import time
from typing import Any, Callable, Iterator
import urllib.error
import urllib.parse
import urllib.request
import uuid

CLIENT_VERSION = "1.0.1"
ENVELOPE_SCHEMA = "cert-envelope/v1"
ENROLL_TOKEN_PREFIX = "lce1"
MANAGED_MARKER = ".latiao-cert-managed.json"
DEFAULT_ROOT = Path("/var/lib/latiao-cert")

# Exit codes matching public CLI contract.
EXIT_READY = 0
EXIT_PENDING = 10
EXIT_INVALID_ARGS = 20
EXIT_AUTH_FAILED = 21
EXIT_CONFLICT_LEASE = 22
EXIT_UNMANAGED_TARGET = 23
EXIT_HUB_UNREACHABLE = 24
EXIT_CRYPTO_VERIFY = 25
EXIT_STORAGE_LOCK = 26
EXIT_UNREGISTER_PENDING = 27

# RFC 8410 DER prefixes for 32-byte raw Ed25519 / X25519 keys.
_ED25519_PKCS8_PREFIX = bytes.fromhex("302e020100300506032b657004220420")
_ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")
_X25519_SPKI_PREFIX = bytes.fromhex("302a300506032b656e032100")

_CERT_BLOCK_RE = re.compile(
    rb"-----BEGIN CERTIFICATE-----\r?\n[A-Za-z0-9+/=\r\n]+-----END CERTIFICATE-----"
)
_KEY_BLOCK_RE = re.compile(
    rb"\A\s*-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----\r?\n[A-Za-z0-9+/=\r\n]+-----END (?:[A-Z0-9 ]+ )?PRIVATE KEY-----\s*\Z"
)
_DOMAIN_RE = re.compile(
    r"^(?:\*\.)?(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$"
)
_SAFE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
_FORBIDDEN_TARGET_DIRS = {
    "/", "/bin", "/boot", "/dev", "/etc", "/home", "/lib", "/lib64",
    "/opt", "/proc", "/root", "/run", "/sbin", "/srv", "/sys", "/tmp", "/usr", "/var",
}


class ClientError(Exception):
    def __init__(self, exit_code: int, code: str, message: str = ""):
        super().__init__(message or code)
        self.exit_code = exit_code
        self.code = code
        self.message = message or code


# ---------------- Self-contained stdlib + OpenSSL 3.x primitives ----------------

def _canonical_json(obj: Any) -> bytes:
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def _b64u_encode(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def _b64u_decode(text: str) -> bytes:
    if not isinstance(text, str) or not text or not re.fullmatch(r"[A-Za-z0-9_-]+", text):
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_B64U")
    pad = "=" * (-len(text) % 4)
    try:
        return base64.urlsafe_b64decode(text + pad)
    except (ValueError, TypeError) as exc:
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_B64U") from exc


def _b64_decode(text: str) -> bytes:
    if not isinstance(text, str) or not text:
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_B64")
    try:
        return base64.b64decode(text.encode("ascii"), validate=True)
    except (ValueError, TypeError) as exc:
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_B64") from exc


def _sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _validate_id(value: str, field: str) -> str:
    if not isinstance(value, str) or not _SAFE_ID_RE.fullmatch(value):
        raise ClientError(EXIT_INVALID_ARGS, f"INVALID_{field.upper()}", f"invalid {field}")
    return value


def _normalize_domains(domains: Any) -> list[str]:
    if not isinstance(domains, list) or not domains:
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_DOMAINS")
    out: set[str] = set()
    for d in domains:
        if not isinstance(d, str):
            raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_DOMAINS")
        norm = d.strip().lower().rstrip(".")
        if not _DOMAIN_RE.fullmatch(norm):
            raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_DOMAINS")
        out.add(norm)
    return sorted(out)


def _hkdf_sha256(ikm: bytes, salt: bytes, info: bytes, length: int) -> bytes:
    prk = hmac.new(salt or (b"\x00" * 32), ikm, hashlib.sha256).digest()
    okm = bytearray()
    t = b""
    counter = 1
    while len(okm) < length:
        t = hmac.new(prk, t + info + bytes([counter]), hashlib.sha256).digest()
        okm.extend(t)
        counter += 1
    return bytes(okm[:length])


@contextmanager
def _secret_file(data: bytes, fallback_dir: Path | None = None) -> Iterator[tuple[str, tuple[int, ...]]]:
    if hasattr(os, "memfd_create"):
        try:
            fd = os.memfd_create("lcert")
            try:
                os.fchmod(fd, 0o600)
                view = memoryview(data)
                pos = 0
                while pos < len(view):
                    n = os.write(fd, view[pos:])
                    if n <= 0:
                        raise OSError("short write")
                    pos += n
                os.lseek(fd, 0, os.SEEK_SET)
                yield (f"/proc/self/fd/{fd}", (fd,))
            finally:
                os.close(fd)
            return
        except OSError:
            pass
    base = str(fallback_dir) if fallback_dir is not None else None
    tmp_dir = tempfile.mkdtemp(prefix=".lcert-", dir=base)
    os.chmod(tmp_dir, 0o700)
    fpath = Path(tmp_dir) / "blob"
    try:
        fd = os.open(fpath, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            os.write(fd, data)
        finally:
            os.close(fd)
        yield (str(fpath), ())
    finally:
        try:
            fpath.unlink(missing_ok=True)
        finally:
            try:
                os.rmdir(tmp_dir)
            except OSError:
                pass


def _run_openssl(args: list[str], *, input_bytes: bytes | None = None,
                 pass_fds: tuple[int, ...] = (), timeout: float = 10.0) -> bytes:
    try:
        proc = subprocess.run(
            ["openssl", *args],
            input=input_bytes,
            capture_output=True,
            timeout=timeout,
            pass_fds=pass_fds,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ClientError(EXIT_CRYPTO_VERIFY, "OPENSSL_FAILED", type(exc).__name__) from exc
    if proc.returncode != 0:
        raise ClientError(EXIT_CRYPTO_VERIFY, "OPENSSL_FAILED", f"openssl {args[0]} rc={proc.returncode}")
    return proc.stdout


def _der_to_pem(label: str, der: bytes) -> bytes:
    body = base64.encodebytes(der)
    return f"-----BEGIN {label}-----\n".encode("ascii") + body + f"-----END {label}-----\n".encode("ascii")


def _pem_to_der(pem: bytes) -> bytes:
    lines = [ln.strip() for ln in pem.strip().splitlines() if not ln.startswith(b"-----")]
    return base64.b64decode(b"".join(lines), validate=True)


def _extract_pub_b64(priv_pem: bytes, prefix: bytes, fallback_dir: Path | None) -> str:
    with _secret_file(priv_pem, fallback_dir) as (kp, fds):
        pub_pem = _run_openssl(["pkey", "-in", kp, "-pubout"], pass_fds=fds)
    der = _pem_to_der(pub_pem)
    if not der.startswith(prefix) or len(der) != len(prefix) + 32:
        raise ClientError(EXIT_CRYPTO_VERIFY, "BAD_PUBKEY_DER")
    return _b64u_encode(der[len(prefix):])


def _gen_ed25519(fallback_dir: Path | None) -> tuple[bytes, str]:
    priv = _run_openssl(["genpkey", "-algorithm", "ED25519"])
    return priv, _extract_pub_b64(priv, _ED25519_SPKI_PREFIX, fallback_dir)


def _gen_x25519(fallback_dir: Path | None) -> tuple[bytes, str]:
    priv = _run_openssl(["genpkey", "-algorithm", "X25519"])
    return priv, _extract_pub_b64(priv, _X25519_SPKI_PREFIX, fallback_dir)


def _parse_enroll_token(token_str: str) -> tuple[str, bytes]:
    parts = token_str.strip().split(".")
    if len(parts) != 3 or parts[0] != ENROLL_TOKEN_PREFIX:
        raise ClientError(EXIT_AUTH_FAILED, "MALFORMED_ENROLL_TOKEN")
    tid = _validate_id(parts[1], "token_id")
    try:
        seed = _b64u_decode(parts[2])
    except ClientError:
        raise ClientError(EXIT_AUTH_FAILED, "MALFORMED_ENROLL_TOKEN") from None
    if len(seed) != 32:
        raise ClientError(EXIT_AUTH_FAILED, "MALFORMED_ENROLL_TOKEN")
    return tid, _der_to_pem("PRIVATE KEY", _ED25519_PKCS8_PREFIX + seed)


def _ed25519_sign(priv_pem: bytes, message: bytes, fallback_dir: Path | None) -> str:
    with (
        _secret_file(priv_pem, fallback_dir) as (kp, kfds),
        _secret_file(message, fallback_dir) as (mp, mfds),
    ):
        sig = _run_openssl(["pkeyutl", "-sign", "-inkey", kp, "-rawin", "-in", mp], pass_fds=kfds + mfds)
    if len(sig) != 64:
        raise ClientError(EXIT_CRYPTO_VERIFY, "BAD_SIG_LEN")
    return _b64u_encode(sig)


def _ed25519_verify(pub_b64: str, message: bytes, sig_b64: str, fallback_dir: Path | None) -> bool:
    try:
        raw_pub = _b64u_decode(pub_b64)
        sig = _b64u_decode(sig_b64)
        if len(raw_pub) != 32 or len(sig) != 64:
            return False
        pub_pem = _der_to_pem("PUBLIC KEY", _ED25519_SPKI_PREFIX + raw_pub)
        with (
            _secret_file(pub_pem, fallback_dir) as (pp, pfds),
            _secret_file(message, fallback_dir) as (mp, mfds),
            _secret_file(sig, fallback_dir) as (sp, sfds),
        ):
            _run_openssl(
                ["pkeyutl", "-verify", "-pubin", "-inkey", pp, "-rawin", "-in", mp, "-sigfile", sp],
                pass_fds=pfds + mfds + sfds,
            )
        return True
    except ClientError:
        return False


def _x25519_derive(priv_pem: bytes, peer_pub_b64: str, fallback_dir: Path | None) -> bytes:
    raw_peer = _b64u_decode(peer_pub_b64)
    if len(raw_peer) != 32:
        raise ClientError(EXIT_CRYPTO_VERIFY, "BAD_PEER_PUB")
    peer_pem = _der_to_pem("PUBLIC KEY", _X25519_SPKI_PREFIX + raw_peer)
    with (
        _secret_file(priv_pem, fallback_dir) as (kp, kfds),
        _secret_file(peer_pem, fallback_dir) as (pp, pfds),
    ):
        shared = _run_openssl(["pkeyutl", "-derive", "-inkey", kp, "-peerkey", pp], pass_fds=kfds + pfds)
    if len(shared) != 32 or shared == b"\x00" * 32:
        raise ClientError(EXIT_CRYPTO_VERIFY, "BAD_SHARED_SECRET")
    return shared


def _aes256_cbc_decrypt_pipe(secret_ascii: bytes, ciphertext: bytes) -> bytes:
    r_fd, w_fd = os.pipe()
    try:
        os.write(w_fd, secret_ascii + b"\n")
        os.close(w_fd)
        w_fd = -1
        return _run_openssl(
            ["enc", "-d", "-aes-256-cbc", "-pbkdf2", "-iter", "1", "-md", "sha256", "-pass", f"fd:{r_fd}"],
            input_bytes=ciphertext,
            pass_fds=(r_fd,),
        )
    finally:
        os.close(r_fd)
        if w_fd >= 0:
            os.close(w_fd)


def _sign_input(method: str, path: str, ts: str, nonce: str, raw_body: bytes) -> bytes:
    return f"{method.upper()}\n{path}\n{ts}\n{nonce}\n{_sha256_hex(raw_body)}".encode("utf-8")


def _verify_hub_response(hub_keys: dict[str, str], signed: Any, expected_nonce: str,
                         fallback_dir: Path | None) -> dict[str, Any]:
    if not isinstance(signed, dict):
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_HUB_RESPONSE")
    payload = signed.get("payload")
    sig = signed.get("hub_sig")
    if not isinstance(payload, dict) or not isinstance(sig, str):
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_HUB_RESPONSE")
    kid = payload.get("hub_key_id")
    if not isinstance(kid, str) or kid not in hub_keys:
        raise ClientError(EXIT_CRYPTO_VERIFY, "UNTRUSTED_HUB_KEY")
    if not _ed25519_verify(hub_keys[kid], _canonical_json(payload), sig, fallback_dir):
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_HUB_SIGNATURE")
    if payload.get("req_nonce") != expected_nonce:
        raise ClientError(EXIT_CRYPTO_VERIFY, "HUB_NONCE_MISMATCH")
    return payload


def _open_envelope(
    envelope: Any,
    *,
    hub_keys: dict[str, str],
    enc_priv_pem: bytes,
    instance_uid: str,
    generation: int,
    profile: str,
    client_nonce_hex: str,
    min_force_rotate_epoch: int,
    expected_domains: list[str] | None,
    expected_purpose: str,
    fallback_dir: Path | None,
) -> tuple[dict[str, Any], dict[str, Any]]:
    if not isinstance(envelope, dict):
        raise ClientError(EXIT_CRYPTO_VERIFY, "MALFORMED_ENVELOPE")
    hc = envelope.get("header_core")
    mac_b64 = envelope.get("mac_b64")
    hub_sig = envelope.get("hub_sig")
    ct_b64 = envelope.get("ciphertext_b64")
    if not (isinstance(hc, dict) and isinstance(mac_b64, str) and isinstance(hub_sig, str) and isinstance(ct_b64, str)):
        raise ClientError(EXIT_CRYPTO_VERIFY, "INCOMPLETE_ENVELOPE")
    if "mac_b64" in hc:
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_HEADER_CORE")
    kid = hc.get("hub_key_id")
    if not isinstance(kid, str) or kid not in hub_keys:
        raise ClientError(EXIT_CRYPTO_VERIFY, "UNTRUSTED_HUB_KEY")
    signed_meta = dict(hc, mac_b64=mac_b64)
    if not _ed25519_verify(hub_keys[kid], _canonical_json(signed_meta), hub_sig, fallback_dir):
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_ENVELOPE_SIG")
    if hc.get("schema") != ENVELOPE_SCHEMA:
        raise ClientError(EXIT_CRYPTO_VERIFY, "BAD_ENVELOPE_SCHEMA")
    if hc.get("instance_uid") != instance_uid or hc.get("generation") != int(generation):
        raise ClientError(EXIT_CRYPTO_VERIFY, "ENVELOPE_IDENTITY_MISMATCH")
    if hc.get("profile") != profile or hc.get("purpose") != expected_purpose:
        raise ClientError(EXIT_CRYPTO_VERIFY, "ENVELOPE_PROFILE_MISMATCH")
    if hc.get("client_nonce") != client_nonce_hex:
        raise ClientError(EXIT_CRYPTO_VERIFY, "ENVELOPE_NONCE_MISMATCH")
    env_epoch = hc.get("force_rotate_epoch")
    if not isinstance(env_epoch, int) or isinstance(env_epoch, bool) or env_epoch < int(min_force_rotate_epoch):
        raise ClientError(EXIT_CRYPTO_VERIFY, "EPOCH_DOWNGRADE")
    if expected_domains is not None and _normalize_domains(hc.get("domains")) != _normalize_domains(expected_domains):
        raise ClientError(EXIT_CRYPTO_VERIFY, "ENVELOPE_DOMAINS_MISMATCH")

    ciphertext = _b64_decode(ct_b64)
    if _sha256_hex(ciphertext) != hc.get("ciphertext_sha256"):
        raise ClientError(EXIT_CRYPTO_VERIFY, "CIPHERTEXT_HASH_MISMATCH")

    try:
        c_bytes = bytes.fromhex(str(hc["client_nonce"]))
        s_bytes = bytes.fromhex(str(hc["server_nonce"]))
    except ValueError as exc:
        raise ClientError(EXIT_CRYPTO_VERIFY, "BAD_NONCE_HEX") from exc
    if len(c_bytes) != 32 or len(s_bytes) != 32:
        raise ClientError(EXIT_CRYPTO_VERIFY, "BAD_NONCE_LEN")
    shared = _x25519_derive(enc_priv_pem, str(hc.get("eph_pub_b64") or ""), fallback_dir)
    salt = hashlib.sha256(c_bytes + s_bytes).digest()
    info = f"latiao-cert-envelope/v1|{instance_uid}|{generation}|{profile}|{hc['fingerprint_sha256']}|{env_epoch}".encode("utf-8")
    okm = _hkdf_sha256(shared, salt, info, 64)
    enc_secret = _b64u_encode(okm[:32]).encode("ascii")
    mac_key = okm[32:64]

    expected_mac = hmac.new(mac_key, _canonical_json(hc) + ciphertext, hashlib.sha256).digest()
    actual_mac = _b64u_decode(mac_b64)
    if not hmac.compare_digest(expected_mac, actual_mac):
        raise ClientError(EXIT_CRYPTO_VERIFY, "ENVELOPE_MAC_FAILED")

    plaintext = _aes256_cbc_decrypt_pipe(enc_secret, ciphertext)
    try:
        bundle = json.loads(plaintext.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ClientError(EXIT_CRYPTO_VERIFY, "BAD_DECRYPTED_JSON") from exc
    if not isinstance(bundle, dict) or not isinstance(bundle.get("fullchain_pem"), str) or not isinstance(bundle.get("privkey_pem"), str):
        raise ClientError(EXIT_CRYPTO_VERIFY, "INCOMPLETE_BUNDLE")
    return bundle, hc


def _split_pem_chain(fullchain: bytes) -> list[bytes]:
    matches = list(_CERT_BLOCK_RE.finditer(fullchain))
    if len(matches) < 2:
        raise ClientError(EXIT_CRYPTO_VERIFY, "INCOMPLETE_CERT_CHAIN")
    pos = 0
    blocks: list[bytes] = []
    for m in matches:
        if fullchain[pos:m.start()].strip():
            raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_CERT_CHAIN_GARBAGE")
        blocks.append(m.group(0) + b"\n")
        pos = m.end()
    if fullchain[pos:].strip():
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_CERT_CHAIN_TRAILING")
    return blocks


def _validate_cert_pair(
    fullchain: bytes,
    privkey: bytes,
    *,
    expected_domains: list[str],
    purpose: str = "tls_server",
    ca_file: Path | None = None,
    now_ts: float | None = None,
    min_remaining: int = 86400,
    fallback_dir: Path | None = None,
) -> dict[str, Any]:
    if len(fullchain) > 1048576 or len(privkey) > 131072 or not _KEY_BLOCK_RE.match(privkey):
        raise ClientError(EXIT_CRYPTO_VERIFY, "INVALID_KEY_PEM")
    norm_expected = _normalize_domains(expected_domains)
    blocks = _split_pem_chain(fullchain)
    leaf_pem = blocks[0]
    inter_pem = b"".join(blocks[1:])
    now = float(now_ts if now_ts is not None else time.time())

    x509_out = _run_openssl(
        ["x509", "-noout", "-dates", "-issuer", "-ext", "subjectAltName,extendedKeyUsage,basicConstraints"],
        input_bytes=leaf_pem,
    ).decode("utf-8", errors="replace")
    m_nb = re.search(r"(?m)^notBefore=(.+)$", x509_out)
    m_na = re.search(r"(?m)^notAfter=(.+)$", x509_out)
    if not m_nb or not m_na:
        raise ClientError(EXIT_CRYPTO_VERIFY, "MISSING_CERT_DATES")
    not_before = ssl.cert_time_to_seconds(m_nb.group(1).strip())
    not_after = ssl.cert_time_to_seconds(m_na.group(1).strip())
    if not_before > now + 300 or not_after < now + min_remaining:
        raise ClientError(EXIT_CRYPTO_VERIFY, "CERT_VALIDITY_OUT_OF_RANGE")
    if re.search(r"CA:TRUE", x509_out, re.I):
        raise ClientError(EXIT_CRYPTO_VERIFY, "LEAF_IS_CA")
    if purpose != "tls_server" or "TLS Web Server Authentication" not in x509_out:
        raise ClientError(EXIT_CRYPTO_VERIFY, "CERT_PURPOSE_MISMATCH")
    san_dns = sorted({d.strip().lower().rstrip(".") for d in re.findall(r"DNS:([^,\s]+)", x509_out)})
    if san_dns != norm_expected:
        raise ClientError(EXIT_CRYPTO_VERIFY, "CERT_SAN_MISMATCH")

    leaf_der = _run_openssl(["x509", "-outform", "DER"], input_bytes=leaf_pem)
    leaf_fp = _sha256_hex(leaf_der)
    chain_fp = _sha256_hex(fullchain)

    with (
        _secret_file(fullchain, fallback_dir) as (cp, cfds),
        _secret_file(leaf_pem, fallback_dir) as (lp, lfds),
        _secret_file(inter_pem, fallback_dir) as (ip, ifds),
        _secret_file(privkey, fallback_dir) as (kp, kfds),
    ):
        try:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(cp, kp, password=lambda: b"")
        except (ssl.SSLError, ValueError, OSError) as exc:
            raise ClientError(EXIT_CRYPTO_VERIFY, "CERT_KEY_MISMATCH") from exc
        for dom in norm_expected:
            probe_host = ("probe." + dom[2:]) if dom.startswith("*.") else dom
            v_args = ["verify", "-purpose", "sslserver", "-verify_hostname", probe_host]
            if now_ts is not None:
                v_args.extend(["-attime", str(int(now))])
            if ca_file is not None:
                v_args.extend(["-no-CApath", "-no-CAstore", "-CAfile", str(ca_file)])
            v_args.extend(["-untrusted", ip, lp])
            _run_openssl(v_args, pass_fds=ifds + lfds)

    return {
        "fingerprint_sha256": chain_fp,
        "leaf_sha256": leaf_fp,
        "domains": norm_expected,
        "purpose": purpose,
        "issued_at": dt.datetime.fromtimestamp(not_before, tz=dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "expires_at": dt.datetime.fromtimestamp(not_after, tz=dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "not_before_ts": int(not_before),
        "not_after_ts": int(not_after),
    }


def _atomic_write_json(path: Path, data: Any, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".tmp-", dir=str(path.parent))
    try:
        os.fchmod(fd, mode)
        raw = (json.dumps(data, indent=2, ensure_ascii=False, sort_keys=True) + "\n").encode("utf-8")
        os.write(fd, raw)
        os.fsync(fd)
        os.close(fd)
        fd = -1
        os.replace(tmp_name, path)
        dir_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except BaseException:
        if fd >= 0:
            os.close(fd)
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _fsync_dir(path: Path) -> None:
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req: Any, fp: Any, code: Any, msg: Any, headers: Any, newurl: Any) -> Any:
        raise ClientError(EXIT_HUB_UNREACHABLE, "REDIRECT_REFUSED")


def _http_post_json(url: str, raw_body: bytes, headers: dict[str, str],
                    *, ca_file: Path | None = None, timeout: float = 15.0) -> tuple[int, dict[str, Any]]:
    ctx = ssl.create_default_context(cafile=str(ca_file)) if (url.startswith("https://") and ca_file) else None
    opener = urllib.request.build_opener(
        _NoRedirectHandler(),
        urllib.request.HTTPSHandler(context=ctx) if ctx else urllib.request.HTTPSHandler(),
    )
    req_headers = dict(headers)
    if not any(k.lower() == "user-agent" for k in req_headers):
        req_headers["User-Agent"] = f"latiao-cert/{CLIENT_VERSION}"
    if not any(k.lower() == "accept" for k in req_headers):
        req_headers["Accept"] = "application/json"
    req = urllib.request.Request(url, data=raw_body, headers=req_headers, method="POST")
    try:
        with opener.open(req, timeout=timeout) as resp:
            raw = resp.read(2 * 1024 * 1024)
            return resp.status, json.loads(raw.decode("utf-8")) if raw else {}
    except urllib.error.HTTPError as err:
        try:
            raw = err.read(65536)
            data = json.loads(raw.decode("utf-8")) if raw else {}
        except Exception:
            data = {}
        return err.code, data
    except (urllib.error.URLError, TimeoutError, socket.timeout, OSError, ssl.SSLError) as exc:
        raise ClientError(EXIT_HUB_UNREACHABLE, "HUB_UNREACHABLE", type(exc).__name__) from exc


# ---------------- Core Stateful CertClient ----------------

class CertClient:
    """Decoupled host-side certificate manager with strict atomic & ownership invariants."""

    def __init__(
        self,
        root: Path = DEFAULT_ROOT,
        *,
        manage_timer: bool = True,
        allow_insecure_loopback: bool = False,
        clock_fn: Callable[[], float] | None = None,
        before_commit_hook: Callable[[dict[str, Any]], None] | None = None,
    ):
        self.root = root
        self.state_dir = root / "state"
        self.identities_dir = root / "identities"
        self.store_dir = root / "store"
        self.targets_dir = root / "targets"
        self.pending_dir = self.state_dir / "pending-revokes"
        self.hub_cfg_path = self.state_dir / "hub.json"
        self.leases_path = self.state_dir / "leases.json"
        self.lock_path = self.state_dir / "client.lock"
        self.manage_timer = manage_timer
        self.allow_insecure_loopback = allow_insecure_loopback
        self._now_fn = clock_fn or time.time
        self._before_commit_hook = before_commit_hook

    def now(self) -> float:
        return float(self._now_fn())

    def _ensure_layout(self) -> None:
        self.root.mkdir(parents=True, exist_ok=True)
        os.chmod(self.root, 0o711)
        for d in (self.state_dir, self.identities_dir, self.store_dir, self.pending_dir):
            d.mkdir(parents=True, exist_ok=True)
            os.chmod(d, 0o700)
        self.targets_dir.mkdir(parents=True, exist_ok=True)
        os.chmod(self.targets_dir, 0o711)

    @contextmanager
    def _locked(self) -> Iterator[None]:
        self._ensure_layout()
        fd = os.open(self.lock_path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            deadline = time.monotonic() + 30.0
            while True:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() >= deadline:
                        raise ClientError(EXIT_STORAGE_LOCK, "LOCK_TIMEOUT") from None
                    time.sleep(0.05)
            yield
        finally:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            finally:
                os.close(fd)

    def _validate_hub_url(self, url: str) -> str:
        parsed = urllib.parse.urlparse(url.strip())
        if parsed.scheme == "https" and parsed.netloc:
            return url.strip().rstrip("/")
        if (
            self.allow_insecure_loopback
            and parsed.scheme == "http"
            and parsed.hostname in ("127.0.0.1", "::1", "localhost")
            and parsed.port
        ):
            return url.strip().rstrip("/")
        raise ClientError(EXIT_INVALID_ARGS, "INVALID_HUB_URL", "Hub URL must use https://")

    def _parse_hub_pubkeys(self, entries: list[str]) -> dict[str, str]:
        out: dict[str, str] = {}
        for item in entries:
            kid, sep, pub = item.partition(":")
            if not sep:
                raise ClientError(EXIT_INVALID_ARGS, "INVALID_HUB_PUBKEY", "expected <kid>:<b64url_pub>")
            _validate_id(kid, "hub_key_id")
            raw = _b64u_decode(pub.strip())
            if len(raw) != 32:
                raise ClientError(EXIT_INVALID_ARGS, "INVALID_HUB_PUBKEY")
            out[kid] = pub.strip()
        if not out:
            raise ClientError(EXIT_INVALID_ARGS, "MISSING_HUB_PUBKEY")
        return out

    def _derive_host_key(self, explicit_host_id: str | None, existing: dict[str, Any]) -> str:
        if explicit_host_id:
            return _validate_id(explicit_host_id, "host_id")
        if existing.get("host_key"):
            return str(existing["host_key"])
        mid_path = Path("/etc/machine-id")
        if mid_path.is_file():
            try:
                raw = mid_path.read_text(encoding="utf-8").strip()
                if raw:
                    return "m" + _sha256_hex(raw.encode("utf-8"))[:31]
            except OSError:
                pass
        # Alpine / container fallback without /etc/machine-id: persist random unique host_key!
        return "r" + uuid.uuid4().hex[:31]

    def _read_hub_cfg(self) -> dict[str, Any]:
        if not self.hub_cfg_path.is_file():
            raise ClientError(EXIT_INVALID_ARGS, "HUB_NOT_INITIALIZED", "run `latiao-cert init` or pass --hub-url/--hub-pubkey")
        return json.loads(self.hub_cfg_path.read_text(encoding="utf-8"))

    def _read_leases(self) -> dict[str, dict[str, Any]]:
        if not self.leases_path.is_file():
            return {}
        data = json.loads(self.leases_path.read_text(encoding="utf-8"))
        return data.get("leases") if isinstance(data.get("leases"), dict) else {}

    def _write_leases(self, leases: dict[str, dict[str, Any]]) -> None:
        _atomic_write_json(self.leases_path, {"schema": "latiao-cert-leases/v1", "leases": leases}, mode=0o600)

    def _slot_key(self, consumer: str, instance: str) -> str:
        return f"{consumer}:{instance}"

    def _validate_target_dir(self, target_dir: Path, consumer: str, instance: str, leases: dict[str, dict[str, Any]]) -> Path:
        if not target_dir.is_absolute():
            raise ClientError(EXIT_INVALID_ARGS, "TARGET_DIR_NOT_ABSOLUTE")
        if any(part == ".." for part in target_dir.parts):
            raise ClientError(EXIT_INVALID_ARGS, "TARGET_DIR_TRAVERSAL")
        # Check no existing symlink along path.
        cur = Path("/")
        for part in target_dir.parts[1:]:
            cur = cur / part
            if os.path.lexists(cur) and os.path.islink(cur):
                raise ClientError(EXIT_INVALID_ARGS, "TARGET_DIR_SYMLINK_FORBIDDEN")
        norm = Path(os.path.normpath(str(target_dir)))
        if str(norm) in _FORBIDDEN_TARGET_DIRS:
            raise ClientError(EXIT_INVALID_ARGS, "FORBIDDEN_TARGET_DIR")

        # Reject collision with any OTHER active lease.
        my_slot = self._slot_key(consumer, instance)
        for slot, row in leases.items():
            if slot != my_slot and Path(row["target_dir"]) == norm:
                raise ClientError(EXIT_UNMANAGED_TARGET, "TARGET_OWNED_BY_OTHER_INSTANCE")

        # If target_dir already exists and is non-empty, require matching ownership marker!
        if norm.exists():
            if not norm.is_dir():
                raise ClientError(EXIT_UNMANAGED_TARGET, "TARGET_NOT_DIRECTORY")
            entries = list(norm.iterdir())
            marker = norm / MANAGED_MARKER
            if entries:
                if not marker.is_file() or marker.is_symlink():
                    raise ClientError(EXIT_UNMANAGED_TARGET, "UNMANAGED_TARGET_CONFLICT")
                try:
                    mdata = json.loads(marker.read_text(encoding="utf-8"))
                except (OSError, ValueError):
                    raise ClientError(EXIT_UNMANAGED_TARGET, "UNMANAGED_TARGET_CONFLICT") from None
                if mdata.get("consumer") != consumer or mdata.get("instance") != instance:
                    raise ClientError(EXIT_UNMANAGED_TARGET, "UNMANAGED_TARGET_CONFLICT")
        return norm

    def _resolve_owner_group(self, owner: str | None, group: str | None) -> tuple[int, int]:
        uid = pwd.getpwnam(owner).pw_uid if owner else os.geteuid()
        if group:
            gid = grp.getgrnam(group).gr_gid
        elif owner:
            gid = pwd.getpwnam(owner).pw_gid
        else:
            gid = os.getegid()
        return uid, gid

    def _set_timer_state(self, active: bool) -> None:
        if not self.manage_timer or os.geteuid() != 0:
            return
        if Path("/run/systemd/system").is_dir() and shutil.which("systemctl"):
            unit = "latiao-cert-sync.timer"
            if Path(f"/etc/systemd/system/{unit}").is_file():
                cmd = ["systemctl", "enable", "--now", unit] if active else ["systemctl", "disable", "--now", unit]
                subprocess.run(cmd, capture_output=True, timeout=15)
        elif shutil.which("rc-service") and shutil.which("rc-update"):
            svc = "latiao-cert-sync"
            if Path(f"/etc/init.d/{svc}").is_file():
                if active:
                    subprocess.run(["rc-update", "add", svc, "default"], capture_output=True, timeout=15)
                    subprocess.run(["rc-service", svc, "start"], capture_output=True, timeout=15)
                else:
                    subprocess.run(["rc-service", svc, "stop"], capture_output=True, timeout=15)
                    subprocess.run(["rc-update", "del", svc, "default"], capture_output=True, timeout=15)

    def _maybe_stop_timer_if_idle(self, leases: dict[str, dict[str, Any]]) -> None:
        pending = list(self.pending_dir.glob("*.json")) if self.pending_dir.is_dir() else []
        if not leases and not pending:
            self._set_timer_state(False)

    # ---------------- Public operations ----------------

    def init(
        self,
        *,
        hub_url: str,
        hub_pubkeys: list[str],
        host_id: str | None = None,
        host_label: str | None = None,
        ca_file: Path | None = None,
    ) -> dict[str, Any]:
        clean_url = self._validate_hub_url(hub_url)
        pub_map = self._parse_hub_pubkeys(hub_pubkeys)
        with self._locked():
            existing = json.loads(self.hub_cfg_path.read_text(encoding="utf-8")) if self.hub_cfg_path.is_file() else {}
            host_key = self._derive_host_key(host_id, existing)
            label = _validate_id(host_label or existing.get("host_label") or socket.gethostname().split(".")[0] or host_key, "host_label")
            cfg = {
                "schema": "latiao-cert-hub-config/v1",
                "hub_url": clean_url,
                "hub_pubkeys": pub_map,
                "host_key": host_key,
                "host_label": label,
                "ca_file": str(ca_file) if ca_file else (existing.get("ca_file") or ""),
            }
            _atomic_write_json(self.hub_cfg_path, cfg, mode=0o600)
        return {"ok": True, "hub_url": clean_url, "host_key": host_key, "host_label": label, "hub_key_ids": sorted(pub_map)}

    def _signed_instance_post(
        self,
        hub_cfg: dict[str, Any],
        uid: str,
        generation: int,
        action: str,
        body_obj: dict[str, Any],
        priv_pem: bytes,
        *,
        key_role: str = "auth",
    ) -> tuple[int, dict[str, Any], str]:
        path = f"/v1/instances/{uid}/{action}"
        raw_body = _canonical_json(body_obj)
        ts = str(int(self.now()))
        nonce = os.urandom(16).hex()
        sig = _ed25519_sign(priv_pem, _sign_input("POST", path, ts, nonce, raw_body), self.state_dir)
        headers = {
            "Content-Type": "application/json",
            "X-Instance-Uid": uid,
            "X-Generation": str(int(generation)),
            "X-Key-Role": key_role,
            "X-Timestamp": ts,
            "X-Nonce": nonce,
            "X-Signature": sig,
        }
        ca_path = Path(hub_cfg["ca_file"]) if hub_cfg.get("ca_file") else None
        status, data = _http_post_json(hub_cfg["hub_url"] + path, raw_body, headers, ca_file=ca_path)
        return status, data, nonce

    def _read_enroll_token(self, token_file: Path | None) -> str:
        env_tok = os.environ.pop("LATIAO_CERT_ENROLL_TOKEN", "").strip()
        if token_file is not None:
            if not token_file.is_file() or token_file.is_symlink():
                raise ClientError(EXIT_AUTH_FAILED, "TOKEN_FILE_INVALID")
            st = token_file.stat()
            if st.st_mode & 0o077:
                raise ClientError(EXIT_AUTH_FAILED, "TOKEN_FILE_PERMS_UNSAFE")
            tok = token_file.read_text(encoding="utf-8").strip()
            if not tok:
                raise ClientError(EXIT_AUTH_FAILED, "TOKEN_EMPTY")
            return tok
        if env_tok:
            return env_tok
        raise ClientError(EXIT_AUTH_FAILED, "ENROLL_TOKEN_REQUIRED", "provide LATIAO_CERT_ENROLL_TOKEN or --token-file")

    def _write_managed_bundle(
        self,
        lease: dict[str, Any],
        fullchain_bytes: bytes,
        privkey_bytes: bytes,
        verified: dict[str, Any],
        force_rotate_epoch: int,
    ) -> dict[str, Any]:
        """Atomically stage, fsync, readback-verify, and symlink-swap immutable version directory."""
        profile = lease["profile"]
        fp = verified["fingerprint_sha256"]
        target_dir = Path(lease["target_dir"])
        has_owner = bool(lease.get("owner"))
        has_group = bool(lease.get("group"))
        uid, gid = self._resolve_owner_group(lease.get("owner") or None, lease.get("group") or None)
        key_mode = int(lease.get("key_mode", "0600"), 8)
        cert_mode = 0o644 if key_mode == 0o600 else 0o640

        # Directory isolation model:
        # - target_dir & versions_root stay root-owned (0:gid) so consumers cannot tamper
        #   with `current` symlink or version dirs, with 0751 traverse access when an owner/group
        #   or 0640 key mode is used (allowing non-root --owner traversal even outside --group).
        # - versions/<fp> enforces exact isolation (0700 uid:gid for owner-only 0600;
        #   0750 uid:gid when --group or 0640 is requested; 0755 root:root by default).
        if has_group or key_mode == 0o640:
            ver_dir_mode = 0o750
        elif has_owner:
            ver_dir_mode = 0o700
        else:
            ver_dir_mode = 0o755
        traverse_dir_mode = 0o751 if (has_owner or has_group or key_mode == 0o640) else 0o755

        def _apply_ver_perms(vdir: Path) -> None:
            os.chmod(vdir, ver_dir_mode)
            if os.geteuid() == 0:
                os.chown(vdir, uid, gid)
            for fname, fmode, fuid in (
                ("fullchain.pem", cert_mode, uid),
                ("privkey.pem", key_mode, uid),
                ("meta.json", 0o644, 0),
            ):
                fp_item = vdir / fname
                if fp_item.exists():
                    os.chmod(fp_item, fmode)
                    if os.geteuid() == 0:
                        os.chown(fp_item, fuid, gid)

        now_iso = dt.datetime.fromtimestamp(self.now(), tz=dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        meta = {
            "schema": "latiao-cert-meta/v1",
            "profile": profile,
            "consumer": lease["consumer"],
            "instance": lease["instance"],
            "instance_uid": lease["instance_uid"],
            "generation": int(lease["generation"]),
            "domains": verified["domains"],
            "purpose": verified["purpose"],
            "fingerprint_sha256": fp,
            "leaf_sha256": verified["leaf_sha256"],
            "issued_at": verified["issued_at"],
            "expires_at": verified["expires_at"],
            "not_before_ts": verified["not_before_ts"],
            "not_after_ts": verified["not_after_ts"],
            "force_rotate_epoch": int(force_rotate_epoch),
            "delivered_at": now_iso,
        }
        meta_bytes = (json.dumps(meta, indent=2, ensure_ascii=False, sort_keys=True) + "\n").encode("utf-8")

        # 1. Store managed internal cache in store/<profile>/versions/<fp>/ (0700/0600).
        store_versions = self.store_dir / profile / "versions"
        store_versions.mkdir(parents=True, exist_ok=True)
        os.chmod(self.store_dir / profile, 0o700)
        os.chmod(store_versions, 0o700)
        store_ver = store_versions / fp
        if not store_ver.exists():
            st_stage = Path(tempfile.mkdtemp(prefix=".stage-", dir=str(store_versions)))
            try:
                os.chmod(st_stage, 0o700)
                for name, data in (("fullchain.pem", fullchain_bytes), ("privkey.pem", privkey_bytes), ("meta.json", meta_bytes)):
                    fd = os.open(st_stage / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                    try:
                        os.write(fd, data)
                        os.fsync(fd)
                    finally:
                        os.close(fd)
                _fsync_dir(st_stage)
                os.rename(st_stage, store_ver)
                _fsync_dir(store_versions)
            except BaseException:
                shutil.rmtree(st_stage, ignore_errors=True)
                raise

        # 2. Prepare target directory and ownership marker.
        target_dir.mkdir(parents=True, exist_ok=True)
        if target_dir.parent == self.targets_dir / lease["consumer"]:
            os.chmod(target_dir.parent, 0o711)
        os.chmod(target_dir, traverse_dir_mode)
        if os.geteuid() == 0:
            os.chown(target_dir, 0, gid)
        marker_data = {
            "schema": "latiao-cert-managed/v1",
            "consumer": lease["consumer"],
            "instance": lease["instance"],
            "instance_uid": lease["instance_uid"],
            "profile": profile,
            "managed_entries": ["versions", "current", MANAGED_MARKER],
        }
        _atomic_write_json(target_dir / MANAGED_MARKER, marker_data, mode=0o644)

        versions_root = target_dir / "versions"
        versions_root.mkdir(exist_ok=True)
        os.chmod(versions_root, traverse_dir_mode)
        if os.geteuid() == 0:
            os.chown(versions_root, 0, gid)

        # 3. Stage full version directory inside target filesystem, fsync, and readback-verify.
        dest_ver = versions_root / fp
        stage_dir = Path(tempfile.mkdtemp(prefix=".stage-", dir=str(versions_root)))
        try:
            for name, data, fmode in (
                ("fullchain.pem", fullchain_bytes, cert_mode),
                ("privkey.pem", privkey_bytes, key_mode),
                ("meta.json", meta_bytes, 0o644),
            ):
                fpath = stage_dir / name
                fd = os.open(fpath, os.O_WRONLY | os.O_CREAT | os.O_EXCL, fmode)
                try:
                    os.write(fd, data)
                    os.fsync(fd)
                finally:
                    os.close(fd)
            _apply_ver_perms(stage_dir)
            _fsync_dir(stage_dir)

            # Readback verification before atomic commit!
            if _sha256_hex((stage_dir / "fullchain.pem").read_bytes()) != fp:
                raise ClientError(EXIT_STORAGE_LOCK, "READBACK_CHAIN_MISMATCH")
            if _sha256_hex((stage_dir / "privkey.pem").read_bytes()) != _sha256_hex(privkey_bytes):
                raise ClientError(EXIT_STORAGE_LOCK, "READBACK_KEY_MISMATCH")
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(str(stage_dir / "fullchain.pem"), str(stage_dir / "privkey.pem"), password=lambda: b"")

            # Short atomic commit section protected from SIGHUP/SIGTERM/SIGINT.
            prev_link = os.readlink(target_dir / "current") if (target_dir / "current").is_symlink() else ""
            prev_fp = Path(prev_link).name if prev_link.startswith("versions/") else ""
            sigs = (signal.SIGHUP, signal.SIGTERM, signal.SIGINT)
            old_mask = signal.pthread_sigmask(signal.SIG_BLOCK, sigs)
            try:
                if dest_ver.exists():
                    # Same-fingerprint re-delivery (e.g. --replace-existing changing owner/group/mode
                    # or force_rotate_epoch bump): atomically update meta.json & re-apply permissions
                    # without breaking open FDs of existing readers.
                    if not (dest_ver / "fullchain.pem").is_file():
                        os.replace(stage_dir / "fullchain.pem", dest_ver / "fullchain.pem")
                    if not (dest_ver / "privkey.pem").is_file():
                        os.replace(stage_dir / "privkey.pem", dest_ver / "privkey.pem")
                    os.replace(stage_dir / "meta.json", dest_ver / "meta.json")
                    _apply_ver_perms(dest_ver)
                    _fsync_dir(dest_ver)
                    shutil.rmtree(stage_dir)
                else:
                    os.rename(stage_dir, dest_ver)
                _fsync_dir(versions_root)
                tmp_link = target_dir / f".current.next.{os.getpid()}"
                tmp_link.unlink(missing_ok=True)
                os.symlink(f"versions/{fp}", tmp_link)
                os.replace(tmp_link, target_dir / "current")
                _fsync_dir(target_dir)
            finally:
                signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)

            # Prune older versions, retaining current + 1 previous for in-flight readers.
            keep = {fp}
            if prev_fp and prev_fp != fp:
                keep.add(prev_fp)
            for child in list(versions_root.iterdir()):
                if child.is_dir() and not child.name.startswith(".") and child.name not in keep:
                    shutil.rmtree(child, ignore_errors=True)
            for child in list(store_versions.iterdir()):
                if child.is_dir() and not child.name.startswith(".") and child.name not in keep:
                    shutil.rmtree(child, ignore_errors=True)
        except BaseException:
            if stage_dir.exists():
                shutil.rmtree(stage_dir, ignore_errors=True)
            raise

        return meta

    def _cleanup_managed_target(self, target_dir: Path, consumer: str, instance: str) -> None:
        marker = target_dir / MANAGED_MARKER
        if not target_dir.is_dir() or not marker.is_file() or marker.is_symlink():
            return
        try:
            mdata = json.loads(marker.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return
        if mdata.get("consumer") != consumer or mdata.get("instance") != instance:
            return
        # Delete ONLY managed entries — NEVER touch unmanaged files!
        cur_link = target_dir / "current"
        if cur_link.is_symlink():
            cur_link.unlink(missing_ok=True)
        ver_dir = target_dir / "versions"
        if ver_dir.is_dir() and not ver_dir.is_symlink():
            shutil.rmtree(ver_dir, ignore_errors=True)
        marker.unlink(missing_ok=True)
        try:
            target_dir.rmdir()
        except OSError:
            pass

    def _gc_profile_store_if_unreferenced(self, profile: str, leases: dict[str, dict[str, Any]]) -> None:
        if any(row.get("profile") == profile for row in leases.values()):
            return
        pdir = self.store_dir / profile
        if pdir.is_dir():
            shutil.rmtree(pdir, ignore_errors=True)

    def _queue_pending_revoke(self, uid: str, generation: int, revoke_key_pem: bytes, reason: str) -> None:
        self.pending_dir.mkdir(parents=True, exist_ok=True)
        os.chmod(self.pending_dir, 0o700)
        kpath = self.pending_dir / f"{uid}.key"
        fd = os.open(kpath, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, revoke_key_pem)
            os.fsync(fd)
        finally:
            os.close(fd)
        _atomic_write_json(self.pending_dir / f"{uid}.json", {
            "instance_uid": uid,
            "generation": int(generation),
            "reason": reason,
            "queued_at": int(self.now()),
        }, mode=0o600)

    def retry_pending_revokes(self) -> dict[str, Any]:
        """Attempt remote revocation for any offline-unregistered instances using single-purpose revoke.key."""
        if not self.pending_dir.is_dir():
            return {"retried": 0, "cleared": 0, "remaining": 0}
        try:
            hub_cfg = self._read_hub_cfg()
        except ClientError:
            rem = len(list(self.pending_dir.glob("*.json")))
            return {"retried": 0, "cleared": 0, "remaining": rem}

        retried = cleared = 0
        for meta_path in sorted(self.pending_dir.glob("*.json")):
            retried += 1
            try:
                item = json.loads(meta_path.read_text(encoding="utf-8"))
                uid = str(item["instance_uid"])
                gen = int(item["generation"])
                reason = str(item.get("reason") or "uninstall")
                kpath = self.pending_dir / f"{uid}.key"
                revoke_pem = kpath.read_bytes()
                status, _, _ = self._signed_instance_post(
                    hub_cfg, uid, gen, "revoke", {"reason": reason}, revoke_pem, key_role="revoke"
                )
                if status in (200, 404):
                    meta_path.unlink(missing_ok=True)
                    kpath.unlink(missing_ok=True)
                    cleared += 1
            except (ClientError, OSError, ValueError, KeyError):
                continue
        remaining = len(list(self.pending_dir.glob("*.json")))
        with self._locked():
            self._maybe_stop_timer_if_idle(self._read_leases())
        return {"retried": retried, "cleared": cleared, "remaining": remaining}

    def register(
        self,
        *,
        consumer: str,
        instance: str,
        profile: str,
        target_dir: Path | None = None,
        owner: str | None = None,
        group: str | None = None,
        key_mode: str = "0600",
        hub_url: str | None = None,
        hub_pubkeys: list[str] | None = None,
        host_id: str | None = None,
        host_label: str | None = None,
        ca_file: Path | None = None,
        token_file: Path | None = None,
        replace_existing: bool = False,
    ) -> tuple[int, dict[str, Any]]:
        _validate_id(consumer, "consumer")
        _validate_id(instance, "instance")
        _validate_id(profile, "profile")
        if key_mode not in ("0600", "0640"):
            raise ClientError(EXIT_INVALID_ARGS, "INVALID_KEY_MODE", "key_mode must be 0600 or 0640")
        if hub_url or hub_pubkeys:
            if not (hub_url and hub_pubkeys):
                raise ClientError(EXIT_INVALID_ARGS, "HUB_URL_AND_PUBKEY_REQUIRED_TOGETHER")
            self.init(hub_url=hub_url, hub_pubkeys=hub_pubkeys, host_id=host_id, host_label=host_label, ca_file=ca_file)

        slot = self._slot_key(consumer, instance)
        resolved_target = target_dir if target_dir is not None else (self.targets_dir / consumer / instance)

        with self._locked():
            hub_cfg = self._read_hub_cfg()
            leases = self._read_leases()
            norm_target = self._validate_target_dir(resolved_target, consumer, instance, leases)
            existing = leases.get(slot)
            if existing is not None and not replace_existing:
                same = (
                    existing.get("profile") == profile
                    and Path(existing["target_dir"]) == norm_target
                    and (existing.get("owner") or "") == (owner or "")
                    and (existing.get("group") or "") == (group or "")
                    and existing.get("key_mode", "0600") == key_mode
                )
                if not same:
                    raise ClientError(EXIT_CONFLICT_LEASE, "CONFLICT_EXISTING_LEASE")
                # Idempotent reuse: do NOT consume enrollment token!
                tx = str(existing.get("transaction_id") or "")
                reuse_existing = True
            else:
                reuse_existing = False

        if reuse_existing:
            code, sync_res = self.sync_one(consumer, instance, force=False)
            out = {
                "status": "ready" if code == EXIT_READY else ("pending" if code == EXIT_PENDING else "failed"),
                "registration_action": "reused",
                "transaction_id": tx,
                "consumer": consumer,
                "instance": instance,
                "profile": profile,
                "target_dir": str(norm_target),
                "sync": sync_res,
            }
            return code, out

        # Fresh registration (or explicit --replace-existing).
        token_str = self._read_enroll_token(token_file)
        token_id, enroll_priv_pem = _parse_enroll_token(token_str)
        del token_str

        auth_priv, auth_pub = _gen_ed25519(self.state_dir)
        enc_priv, enc_pub = _gen_x25519(self.state_dir)
        revoke_priv, revoke_pub = _gen_ed25519(self.state_dir)

        reg_body = {
            "host_key": hub_cfg["host_key"],
            "host_label": hub_cfg["host_label"],
            "consumer": consumer,
            "instance": instance,
            "profile": profile,
            "auth_pub": auth_pub,
            "enc_pub": enc_pub,
            "revoke_pub": revoke_pub,
            "replace_existing": bool(replace_existing),
            "target_path_hint": str(norm_target),
        }
        raw_body = _canonical_json(reg_body)
        ts = str(int(self.now()))
        nonce = os.urandom(16).hex()
        sig = _ed25519_sign(enroll_priv_pem, _sign_input("POST", "/v1/register", ts, nonce, raw_body), self.state_dir)
        del enroll_priv_pem

        headers = {
            "Content-Type": "application/json",
            "X-Enroll-Token-Id": token_id,
            "X-Timestamp": ts,
            "X-Nonce": nonce,
            "X-Signature": sig,
        }
        ca_path = Path(hub_cfg["ca_file"]) if hub_cfg.get("ca_file") else None
        status, resp_data = _http_post_json(hub_cfg["hub_url"] + "/v1/register", raw_body, headers, ca_file=ca_path)
        if status in (401, 403):
            raise ClientError(EXIT_AUTH_FAILED, str(resp_data.get("error") or "AUTH_FAILED"))
        if status == 409:
            raise ClientError(EXIT_CONFLICT_LEASE, str(resp_data.get("error") or "SLOT_CONFLICT"))
        if status != 200:
            raise ClientError(EXIT_HUB_UNREACHABLE, str(resp_data.get("error") or f"HTTP_{status}"))

        reg_payload = _verify_hub_response(hub_cfg["hub_pubkeys"], resp_data, nonce, self.state_dir)
        if (
            reg_payload.get("auth_pub") != auth_pub
            or reg_payload.get("enc_pub") != enc_pub
            or reg_payload.get("revoke_pub") != revoke_pub
            or reg_payload.get("host_key") != hub_cfg["host_key"]
            or reg_payload.get("consumer") != consumer
            or reg_payload.get("instance") != instance
            or reg_payload.get("profile") != profile
        ):
            raise ClientError(EXIT_CRYPTO_VERIFY, "REGISTER_RESPONSE_MISMATCH")

        uid = str(reg_payload["instance_uid"])
        generation = int(reg_payload["generation"])
        domains = _normalize_domains(reg_payload["domains"])
        purpose = str(reg_payload.get("purpose") or "tls_server")
        tx_id = str(uuid.uuid4())

        # Save new identity keys + lease atomically (replacing old local identity if --replace-existing).
        old_uid = None
        old_profile = None
        with self._locked():
            leases = self._read_leases()
            prev = leases.get(slot)
            if prev is not None:
                old_uid = prev.get("instance_uid")
                old_profile = prev.get("profile")
            id_dir = self.identities_dir / uid
            id_dir.mkdir(parents=True, exist_ok=True)
            os.chmod(id_dir, 0o700)
            for fname, blob in (("auth.key", auth_priv), ("enc.key", enc_priv), ("revoke.key", revoke_priv)):
                fd = os.open(id_dir / fname, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                try:
                    os.write(fd, blob)
                    os.fsync(fd)
                finally:
                    os.close(fd)
            leases[slot] = {
                "consumer": consumer,
                "instance": instance,
                "profile": profile,
                "instance_uid": uid,
                "generation": generation,
                "transaction_id": tx_id,
                "domains": domains,
                "purpose": purpose,
                "target_dir": str(norm_target),
                "owner": owner or "",
                "group": group or "",
                "key_mode": key_mode,
                "created_at": int(self.now()),
                "delivered_fingerprint": "",
                "delivered_expires_at": 0,
                "delivered_force_rotate_epoch": 0,
                "effective_fingerprint": "",
                "effective_expires_at": 0,
                "last_sync_at": 0,
                "last_sync_status": "registered",
            }
            self._write_leases(leases)
            if old_uid and old_uid != uid:
                shutil.rmtree(self.identities_dir / old_uid, ignore_errors=True)
            if old_profile and old_profile != profile:
                self._gc_profile_store_if_unreferenced(old_profile, leases)

        # Immediately attempt initial sync/delivery.
        try:
            code, sync_res = self.sync_one(consumer, instance, force=True)
        except ClientError as exc:
            # Compensating rollback ONLY for freshly created registration!
            if not replace_existing:
                self._rollback_created_registration(hub_cfg, slot, uid, generation, revoke_priv, norm_target, consumer, instance, profile)
            raise exc

        if code not in (EXIT_READY, EXIT_PENDING):
            if not replace_existing:
                self._rollback_created_registration(hub_cfg, slot, uid, generation, revoke_priv, norm_target, consumer, instance, profile)
            return code, {
                "status": "failed",
                "registration_action": "rolled_back" if not replace_existing else "failed",
                "consumer": consumer,
                "instance": instance,
                "profile": profile,
                "sync": sync_res,
            }

        self._set_timer_state(True)
        return code, {
            "status": "ready" if code == EXIT_READY else "pending",
            "registration_action": "created",
            "transaction_id": tx_id,
            "instance_uid": uid,
            "generation": generation,
            "consumer": consumer,
            "instance": instance,
            "profile": profile,
            "target_dir": str(norm_target),
            "sync": sync_res,
        }

    def _rollback_created_registration(
        self,
        hub_cfg: dict[str, Any],
        slot: str,
        uid: str,
        generation: int,
        revoke_priv: bytes,
        target_dir: Path,
        consumer: str,
        instance: str,
        profile: str,
    ) -> None:
        revoked = False
        try:
            st, _, _ = self._signed_instance_post(
                hub_cfg, uid, generation, "revoke", {"reason": "rollback_failed_install"}, revoke_priv, key_role="revoke"
            )
            revoked = st in (200, 404)
        except ClientError:
            revoked = False
        with self._locked():
            leases = self._read_leases()
            if leases.get(slot, {}).get("instance_uid") == uid:
                leases.pop(slot, None)
                self._write_leases(leases)
            shutil.rmtree(self.identities_dir / uid, ignore_errors=True)
            self._cleanup_managed_target(target_dir, consumer, instance)
            self._gc_profile_store_if_unreferenced(profile, leases)
            if not revoked:
                self._queue_pending_revoke(uid, generation, revoke_priv, "rollback_failed_install")

    def sync_one(self, consumer: str, instance: str, *, force: bool = False) -> tuple[int, dict[str, Any]]:
        slot = self._slot_key(consumer, instance)
        with self._locked():
            hub_cfg = self._read_hub_cfg()
            leases = self._read_leases()
            lease = leases.get(slot)
            if lease is None:
                raise ClientError(EXIT_INVALID_ARGS, "LEASE_NOT_FOUND")
            uid = str(lease["instance_uid"])
            gen = int(lease["generation"])
            id_dir = self.identities_dir / uid
            auth_priv = (id_dir / "auth.key").read_bytes()
            enc_priv = (id_dir / "enc.key").read_bytes()
            snapshot_lease = dict(lease)

        # Check current local disk state (never rely solely on leases.json cache).
        local_fp = ""
        local_exp = 0
        local_epoch = int(snapshot_lease.get("delivered_force_rotate_epoch") or 0)
        cur_dir = Path(snapshot_lease["target_dir"]) / "current"
        if cur_dir.is_dir() and (cur_dir / "fullchain.pem").is_file() and (cur_dir / "privkey.pem").is_file():
            try:
                ca_path = Path(hub_cfg["ca_file"]) if hub_cfg.get("ca_file") else None
                chk = _validate_cert_pair(
                    (cur_dir / "fullchain.pem").read_bytes(),
                    (cur_dir / "privkey.pem").read_bytes(),
                    expected_domains=snapshot_lease["domains"],
                    purpose=snapshot_lease["purpose"],
                    ca_file=ca_path,
                    now_ts=self.now(),
                    min_remaining=0,
                    fallback_dir=self.state_dir,
                )
                local_fp = chk["fingerprint_sha256"]
                local_exp = chk["not_after_ts"]
                if (cur_dir / "meta.json").is_file():
                    m = json.loads((cur_dir / "meta.json").read_text(encoding="utf-8"))
                    local_epoch = max(local_epoch, int(m.get("force_rotate_epoch") or 0))
            except (ClientError, OSError, ValueError):
                local_fp = ""
                local_exp = 0

        # Network step 1: /check (outside client.lock!).
        st, chk_resp, chk_nonce = self._signed_instance_post(
            hub_cfg, uid, gen, "check",
            {
                "local_fingerprint": local_fp,
                "local_expires_at": local_exp,
                "local_force_rotate_epoch": local_epoch,
                "force": bool(force),
            },
            auth_priv,
        )
        if st in (401, 403):
            raise ClientError(EXIT_AUTH_FAILED, str(chk_resp.get("error") or "AUTH_FAILED"))
        if st == 409:
            raise ClientError(EXIT_AUTH_FAILED, "STALE_GENERATION")
        if st != 200:
            raise ClientError(EXIT_HUB_UNREACHABLE, str(chk_resp.get("error") or f"HTTP_{st}"))

        chk_payload = _verify_hub_response(hub_cfg["hub_pubkeys"], chk_resp, chk_nonce, self.state_dir)
        if chk_payload.get("instance_uid") != uid or int(chk_payload.get("generation", -1)) != gen:
            raise ClientError(EXIT_CRYPTO_VERIFY, "CHECK_IDENTITY_MISMATCH")
        action = str(chk_payload.get("action") or "")

        if action in ("up_to_date", "deferred", "pending_upstream"):
            with self._locked():
                leases = self._read_leases()
                cur = leases.get(slot)
                if cur is None or cur.get("instance_uid") != uid or int(cur.get("generation", -1)) != gen:
                    return EXIT_READY, {"action": "late_task_discarded"}
                cur["last_sync_at"] = int(self.now())
                cur["last_sync_status"] = action
                cur["issued_fingerprint"] = str(chk_payload.get("issued_fingerprint") or "")
                cur["issued_expires_at"] = int(chk_payload.get("issued_expires_at") or 0)
                self._write_leases(leases)
            code = EXIT_PENDING if action == "pending_upstream" else EXIT_READY
            return code, {
                "action": action,
                "fingerprint_sha256": local_fp,
                "issued_fingerprint": str(chk_payload.get("issued_fingerprint") or ""),
            }

        if action != "fetch_required":
            raise ClientError(EXIT_CRYPTO_VERIFY, f"UNKNOWN_CHECK_ACTION:{action}")

        # Network step 2: /fetch E2EE envelope (outside client.lock!).
        client_nonce = os.urandom(32).hex()
        fst, fetch_resp, fetch_nonce = self._signed_instance_post(
            hub_cfg, uid, gen, "fetch", {"client_nonce": client_nonce}, auth_priv
        )
        if fst == 202:
            _verify_hub_response(hub_cfg["hub_pubkeys"], fetch_resp, fetch_nonce, self.state_dir)
            return EXIT_PENDING, {"action": "pending_upstream"}
        if fst in (401, 403, 409):
            raise ClientError(EXIT_AUTH_FAILED, str(fetch_resp.get("error") or "AUTH_FAILED"))
        if fst != 200:
            raise ClientError(EXIT_HUB_UNREACHABLE, str(fetch_resp.get("error") or f"HTTP_{fst}"))

        try:
            bundle, header_core = _open_envelope(
                fetch_resp,
                hub_keys=hub_cfg["hub_pubkeys"],
                enc_priv_pem=enc_priv,
                instance_uid=uid,
                generation=gen,
                profile=snapshot_lease["profile"],
                client_nonce_hex=client_nonce,
                min_force_rotate_epoch=local_epoch,
                expected_domains=snapshot_lease["domains"],
                expected_purpose=snapshot_lease["purpose"],
                fallback_dir=self.state_dir,
            )
            fullchain_bytes = bundle["fullchain_pem"].encode("utf-8")
            privkey_bytes = bundle["privkey_pem"].encode("utf-8")
            ca_path = Path(hub_cfg["ca_file"]) if hub_cfg.get("ca_file") else None
            verified = _validate_cert_pair(
                fullchain_bytes,
                privkey_bytes,
                expected_domains=snapshot_lease["domains"],
                purpose=snapshot_lease["purpose"],
                ca_file=ca_path,
                now_ts=self.now(),
                min_remaining=86400,
                fallback_dir=self.state_dir,
            )
            if verified["fingerprint_sha256"] != header_core["fingerprint_sha256"]:
                raise ClientError(EXIT_CRYPTO_VERIFY, "ENVELOPE_FINGERPRINT_MISMATCH")
            env_epoch = int(header_core["force_rotate_epoch"])
            if local_fp and env_epoch == local_epoch:
                if verified["not_after_ts"] < local_exp:
                    raise ClientError(EXIT_CRYPTO_VERIFY, "REFUSE_CERT_DOWNGRADE")
                if verified["not_after_ts"] == local_exp and not (
                    force and verified["fingerprint_sha256"] == local_fp
                ):
                    raise ClientError(EXIT_CRYPTO_VERIFY, "REFUSE_CERT_DOWNGRADE")
        except ClientError as exc:
            try:
                self._signed_instance_post(
                    hub_cfg, uid, gen, "receipt",
                    {"status": "verify_failed", "error_code": exc.code},
                    auth_priv,
                )
            except ClientError:
                pass
            raise

        # Optional deterministic test hook (simulates in-flight task interrupted by uninstall/reinstall).
        if self._before_commit_hook is not None:
            self._before_commit_hook({"instance_uid": uid, "generation": gen, "consumer": consumer, "instance": instance})

        # Step 3: Re-acquire lock and verify instance_uid + generation fencing BEFORE writing disk!
        with self._locked():
            leases = self._read_leases()
            live = leases.get(slot)
            if live is None or live.get("instance_uid") != uid or int(live.get("generation", -1)) != gen:
                return EXIT_READY, {"action": "late_task_discarded", "stale_uid": uid, "stale_generation": gen}
            try:
                meta = self._write_managed_bundle(live, fullchain_bytes, privkey_bytes, verified, env_epoch)
            except (ClientError, OSError) as exc:
                err_code = exc.code if isinstance(exc, ClientError) else type(exc).__name__
                try:
                    self._signed_instance_post(
                        hub_cfg, uid, gen, "receipt",
                        {"status": "write_failed", "error_code": err_code},
                        auth_priv,
                    )
                except ClientError:
                    pass
                raise ClientError(EXIT_STORAGE_LOCK, err_code) from exc

            live["delivered_fingerprint"] = verified["fingerprint_sha256"]
            live["delivered_expires_at"] = verified["not_after_ts"]
            live["delivered_force_rotate_epoch"] = env_epoch
            live["issued_fingerprint"] = verified["fingerprint_sha256"]
            live["issued_expires_at"] = verified["not_after_ts"]
            live["last_sync_at"] = int(self.now())
            live["last_sync_status"] = "delivered"
            self._write_leases(leases)

        # Step 4: Report non-secret delivery receipt to Hub.
        try:
            self._signed_instance_post(
                hub_cfg, uid, gen, "receipt",
                {
                    "status": "delivered",
                    "delivered_fingerprint": verified["fingerprint_sha256"],
                    "delivered_expires_at": verified["not_after_ts"],
                    "delivered_force_rotate_epoch": env_epoch,
                },
                auth_priv,
            )
        except ClientError:
            pass

        return EXIT_READY, {
            "action": "delivered",
            "fingerprint_sha256": verified["fingerprint_sha256"],
            "expires_at": meta["expires_at"],
            "force_rotate_epoch": env_epoch,
        }

    def sync_all(self, *, force: bool = False) -> tuple[int, dict[str, Any]]:
        pending_res = self.retry_pending_revokes()
        with self._locked():
            leases = self._read_leases()
            items = [(row["consumer"], row["instance"]) for row in leases.values()]
        results: dict[str, Any] = {}
        worst = EXIT_READY
        for consumer, instance in items:
            slot = self._slot_key(consumer, instance)
            try:
                code, res = self.sync_one(consumer, instance, force=force)
                results[slot] = {"exit_code": code, **res}
                if code != EXIT_READY and (worst == EXIT_READY or code >= 20):
                    worst = code
            except ClientError as exc:
                results[slot] = {"exit_code": exc.exit_code, "error": exc.code}
                worst = exc.exit_code
        return worst, {"pending_revokes": pending_res, "instances": results}

    def status(self, *, consumer: str | None = None, instance: str | None = None) -> dict[str, Any]:
        hub_cfg = json.loads(self.hub_cfg_path.read_text(encoding="utf-8")) if self.hub_cfg_path.is_file() else {}
        leases = self._read_leases()
        ca_path = Path(hub_cfg["ca_file"]) if hub_cfg.get("ca_file") else None
        out_items: list[dict[str, Any]] = []
        for slot, row in sorted(leases.items()):
            if consumer and row.get("consumer") != consumer:
                continue
            if instance and row.get("instance") != instance:
                continue
            cur_dir = Path(row["target_dir"]) / "current"
            disk_ok = False
            disk_fp = ""
            disk_exp = 0
            if cur_dir.is_dir() and (cur_dir / "fullchain.pem").is_file() and (cur_dir / "privkey.pem").is_file():
                try:
                    chk = _validate_cert_pair(
                        (cur_dir / "fullchain.pem").read_bytes(),
                        (cur_dir / "privkey.pem").read_bytes(),
                        expected_domains=row["domains"],
                        purpose=row["purpose"],
                        ca_file=ca_path,
                        now_ts=self.now(),
                        min_remaining=0,
                        fallback_dir=self.state_dir if self.state_dir.is_dir() else None,
                    )
                    disk_ok = True
                    disk_fp = chk["fingerprint_sha256"]
                    disk_exp = chk["not_after_ts"]
                except (ClientError, OSError):
                    disk_ok = False
            eff_fp = str(row.get("effective_fingerprint") or "")
            eff_matches = bool(disk_fp and eff_fp and disk_fp == eff_fp)
            out_items.append({
                "slot": slot,
                "consumer": row["consumer"],
                "instance": row["instance"],
                "profile": row["profile"],
                "instance_uid": row["instance_uid"],
                "generation": row["generation"],
                "target_dir": row["target_dir"],
                "issued_fingerprint": row.get("issued_fingerprint") or "",
                "issued_expires_at": row.get("issued_expires_at") or 0,
                "delivered_ok": disk_ok,
                "delivered_fingerprint": disk_fp,
                "delivered_expires_at": disk_exp,
                "delivered_force_rotate_epoch": row.get("delivered_force_rotate_epoch") or 0,
                "effective_fingerprint": eff_fp,
                "effective_matches_delivered": eff_matches,
                "effective_status": "effective" if eff_matches else ("pending_load" if disk_fp else "not_delivered"),
                "last_sync_at": row.get("last_sync_at") or 0,
                "last_sync_status": row.get("last_sync_status") or "",
            })
        pending = []
        if self.pending_dir.is_dir():
            for p in sorted(self.pending_dir.glob("*.json")):
                try:
                    d = json.loads(p.read_text(encoding="utf-8"))
                    pending.append({"instance_uid": d.get("instance_uid"), "queued_at": d.get("queued_at"), "reason": d.get("reason")})
                except (OSError, ValueError):
                    pending.append({"file": p.name})
        return {
            "client_version": CLIENT_VERSION,
            "initialized": bool(hub_cfg),
            "host_key": hub_cfg.get("host_key") or "",
            "instances": out_items,
            "pending_revocations": pending,
        }

    def report_effective(self, *, consumer: str, instance: str, fingerprint: str,
                         expires_at: int = 0) -> tuple[int, dict[str, Any]]:
        fp = fingerprint.strip().lower()
        if not re.fullmatch(r"[0-9a-f]{64}", fp):
            raise ClientError(EXIT_INVALID_ARGS, "INVALID_FINGERPRINT")
        slot = self._slot_key(consumer, instance)
        with self._locked():
            hub_cfg = self._read_hub_cfg()
            leases = self._read_leases()
            row = leases.get(slot)
            if row is None:
                raise ClientError(EXIT_INVALID_ARGS, "LEASE_NOT_FOUND")
            uid = str(row["instance_uid"])
            gen = int(row["generation"])
            exp = int(expires_at or row.get("delivered_expires_at") or 0)
            auth_priv = (self.identities_dir / uid / "auth.key").read_bytes()

        st, resp, _ = self._signed_instance_post(
            hub_cfg, uid, gen, "effective",
            {"effective_fingerprint": fp, "effective_expires_at": exp, "source": "consumer_report"},
            auth_priv,
        )
        if st in (401, 403, 409):
            raise ClientError(EXIT_AUTH_FAILED, str(resp.get("error") or "AUTH_FAILED"))
        if st != 200:
            raise ClientError(EXIT_HUB_UNREACHABLE, str(resp.get("error") or f"HTTP_{st}"))
        with self._locked():
            leases = self._read_leases()
            if leases.get(slot, {}).get("instance_uid") == uid:
                leases[slot]["effective_fingerprint"] = fp
                leases[slot]["effective_expires_at"] = exp
                self._write_leases(leases)
        return EXIT_READY, {"ok": True, "consumer": consumer, "instance": instance, "effective_fingerprint": fp}

    def unregister(
        self,
        *,
        consumer: str,
        instance: str,
        only_if_transaction: str | None = None,
        reason: str = "uninstall",
    ) -> tuple[int, dict[str, Any]]:
        _validate_id(consumer, "consumer")
        _validate_id(instance, "instance")
        slot = self._slot_key(consumer, instance)

        with self._locked():
            leases = self._read_leases()
            row = leases.get(slot)
            if row is None:
                rem = len(list(self.pending_dir.glob("*.json"))) if self.pending_dir.is_dir() else 0
                if rem == 0:
                    return EXIT_READY, {"status": "already_unregistered", "consumer": consumer, "instance": instance}
                # Retry any pending revocations before reporting status.
                pending_res = self.retry_pending_revokes()
                code = EXIT_READY if pending_res["remaining"] == 0 else EXIT_UNREGISTER_PENDING
                return code, {"status": "already_unregistered" if code == EXIT_READY else "pending_remote_revoke", "pending": pending_res}

            if only_if_transaction and row.get("transaction_id") != only_if_transaction:
                return EXIT_READY, {
                    "status": "skipped_transaction_mismatch",
                    "consumer": consumer,
                    "instance": instance,
                }

            uid = str(row["instance_uid"])
            gen = int(row["generation"])
            profile = str(row["profile"])
            target_dir = Path(row["target_dir"])
            id_dir = self.identities_dir / uid
            auth_priv = (id_dir / "auth.key").read_bytes() if (id_dir / "auth.key").is_file() else b""
            revoke_priv = (id_dir / "revoke.key").read_bytes() if (id_dir / "revoke.key").is_file() else b""
            hub_cfg = self._read_hub_cfg()

            # Attempt remote revocation FIRST while inside lock (bounded timeout).
            remote_revoked = False
            if auth_priv or revoke_priv:
                try:
                    use_key = auth_priv or revoke_priv
                    role = "auth" if auth_priv else "revoke"
                    st, _, _ = self._signed_instance_post(
                        hub_cfg, uid, gen, "revoke", {"reason": reason}, use_key, key_role=role
                    )
                    remote_revoked = st in (200, 404)
                except ClientError:
                    remote_revoked = False

            # ALWAYS destroy auth.key, enc.key, lease, and managed files IMMEDIATELY!
            leases.pop(slot, None)
            self._write_leases(leases)
            shutil.rmtree(id_dir, ignore_errors=True)
            self._cleanup_managed_target(target_dir, consumer, instance)
            self._gc_profile_store_if_unreferenced(profile, leases)

            if not remote_revoked and revoke_priv:
                # Retain ONLY single-purpose revoke.key in pending-revokes/ — auth.key & enc.key are GONE!
                self._queue_pending_revoke(uid, gen, revoke_priv, reason)
                self._set_timer_state(True)
                return EXIT_UNREGISTER_PENDING, {
                    "status": "pending_remote_revoke",
                    "remote_revoked": False,
                    "local_cleaned": True,
                    "instance_uid": uid,
                    "consumer": consumer,
                    "instance": instance,
                }

            self._maybe_stop_timer_if_idle(leases)
            return EXIT_READY, {
                "status": "unregistered",
                "remote_revoked": True,
                "local_cleaned": True,
                "instance_uid": uid,
                "consumer": consumer,
                "instance": instance,
            }


def self_check() -> tuple[int, dict[str, Any]]:
    try:
        ver = _run_openssl(["version"]).decode("utf-8", errors="replace").strip()
        priv, pub = _gen_ed25519(None)
        sig = _ed25519_sign(priv, b"self-check", None)
        if not _ed25519_verify(pub, b"self-check", sig, None):
            raise ClientError(EXIT_CRYPTO_VERIFY, "SELF_CHECK_ED25519_FAILED")
        x1, xp1 = _gen_x25519(None)
        x2, xp2 = _gen_x25519(None)
        if _x25519_derive(x1, xp2, None) != _x25519_derive(x2, xp1, None):
            raise ClientError(EXIT_CRYPTO_VERIFY, "SELF_CHECK_X25519_FAILED")
        return EXIT_READY, {"ok": True, "client_version": CLIENT_VERSION, "openssl": ver}
    except ClientError as exc:
        return exc.exit_code, {"ok": False, "error": exc.code}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="latiao-cert", description="Decoupled certificate delivery client.")
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    parser.add_argument("--no-timer", action="store_true", help="Do not touch systemd/OpenRC sync unit")
    parser.add_argument("--allow-insecure-loopback", action="store_true", help="Isolated loopback testing only")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("version")
    sub.add_parser("self-check")

    p_init = sub.add_parser("init")
    p_init.add_argument("--hub-url", required=True)
    p_init.add_argument("--hub-pubkey", action="append", required=True, dest="hub_pubkeys")
    p_init.add_argument("--host-id", default=None)
    p_init.add_argument("--host-label", default=None)
    p_init.add_argument("--ca-file", type=Path, default=None)
    p_init.add_argument("--json", action="store_true")

    p_reg = sub.add_parser("register")
    p_reg.add_argument("--consumer", required=True)
    p_reg.add_argument("--instance", required=True)
    p_reg.add_argument("--profile", required=True)
    p_reg.add_argument("--target-dir", type=Path, default=None)
    p_reg.add_argument("--owner", default=None)
    p_reg.add_argument("--group", default=None)
    p_reg.add_argument("--key-mode", default="0600")
    p_reg.add_argument("--hub-url", default=None)
    p_reg.add_argument("--hub-pubkey", action="append", default=None, dest="hub_pubkeys")
    p_reg.add_argument("--host-id", default=None)
    p_reg.add_argument("--host-label", default=None)
    p_reg.add_argument("--ca-file", type=Path, default=None)
    p_reg.add_argument("--token-file", type=Path, default=None)
    p_reg.add_argument("--replace-existing", action="store_true")
    p_reg.add_argument("--json", action="store_true")

    p_sync = sub.add_parser("sync")
    p_sync.add_argument("--consumer", default=None)
    p_sync.add_argument("--instance", default=None)
    p_sync.add_argument("--force", action="store_true")
    p_sync.add_argument("--json", action="store_true")

    p_st = sub.add_parser("status")
    p_st.add_argument("--consumer", default=None)
    p_st.add_argument("--instance", default=None)
    p_st.add_argument("--json", action="store_true")

    p_eff = sub.add_parser("report-effective")
    p_eff.add_argument("--consumer", required=True)
    p_eff.add_argument("--instance", required=True)
    p_eff.add_argument("--fingerprint", required=True)
    p_eff.add_argument("--expires-at", type=int, default=0)
    p_eff.add_argument("--json", action="store_true")

    p_unreg = sub.add_parser("unregister")
    p_unreg.add_argument("--consumer", default=None)
    p_unreg.add_argument("--instance", default=None)
    p_unreg.add_argument("--only-if-transaction", default=None)
    p_unreg.add_argument("--retry-pending", action="store_true")
    p_unreg.add_argument("--reason", default="uninstall")
    p_unreg.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    if args.cmd == "version":
        print(CLIENT_VERSION)
        return EXIT_READY
    if args.cmd == "self-check":
        code, res = self_check()
        print(json.dumps(res, ensure_ascii=False))
        return code

    client = CertClient(
        root=args.root,
        manage_timer=not args.no_timer,
        allow_insecure_loopback=args.allow_insecure_loopback,
    )
    try:
        if args.cmd == "init":
            res = client.init(
                hub_url=args.hub_url,
                hub_pubkeys=args.hub_pubkeys,
                host_id=args.host_id,
                host_label=args.host_label,
                ca_file=args.ca_file,
            )
            print(json.dumps(res, ensure_ascii=False))
            return EXIT_READY
        if args.cmd == "register":
            code, res = client.register(
                consumer=args.consumer,
                instance=args.instance,
                profile=args.profile,
                target_dir=args.target_dir,
                owner=args.owner,
                group=args.group,
                key_mode=args.key_mode,
                hub_url=args.hub_url,
                hub_pubkeys=args.hub_pubkeys,
                host_id=args.host_id,
                host_label=args.host_label,
                ca_file=args.ca_file,
                token_file=args.token_file,
                replace_existing=args.replace_existing,
            )
            print(json.dumps(res, ensure_ascii=False))
            return code
        if args.cmd == "sync":
            if bool(args.consumer) != bool(args.instance):
                raise ClientError(EXIT_INVALID_ARGS, "CONSUMER_AND_INSTANCE_REQUIRED_TOGETHER")
            if args.consumer:
                client.retry_pending_revokes()
                code, res = client.sync_one(args.consumer, args.instance, force=args.force)
            else:
                code, res = client.sync_all(force=args.force)
            print(json.dumps(res, ensure_ascii=False))
            return code
        if args.cmd == "status":
            res = client.status(consumer=args.consumer, instance=args.instance)
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return EXIT_READY
        if args.cmd == "report-effective":
            code, res = client.report_effective(
                consumer=args.consumer,
                instance=args.instance,
                fingerprint=args.fingerprint,
                expires_at=args.expires_at,
            )
            print(json.dumps(res, ensure_ascii=False))
            return code
        if args.cmd == "unregister":
            if args.retry_pending:
                res = client.retry_pending_revokes()
                code = EXIT_READY if res["remaining"] == 0 else EXIT_UNREGISTER_PENDING
                print(json.dumps(res, ensure_ascii=False))
                return code
            if not (args.consumer and args.instance):
                raise ClientError(EXIT_INVALID_ARGS, "CONSUMER_AND_INSTANCE_REQUIRED")
            code, res = client.unregister(
                consumer=args.consumer,
                instance=args.instance,
                only_if_transaction=args.only_if_transaction,
                reason=args.reason,
            )
            print(json.dumps(res, ensure_ascii=False))
            return code
        return EXIT_INVALID_ARGS
    except ClientError as exc:
        print(json.dumps({"status": "failed", "error": exc.code, "message": exc.message}, ensure_ascii=False), file=sys.stderr)
        return exc.exit_code


if __name__ == "__main__":
    raise SystemExit(main())
__LATIAO_CERT_CLIENT_EOF__
}

emit_wrapper() {
    cat > "$1" <<'__WRAPPER_EOF__'
#!/bin/sh
set -eu
exec python3 -I -B /usr/local/libexec/latiao-cert/client.py "$@"
__WRAPPER_EOF__
}

emit_sync_loop() {
    cat > "$1" <<'__LOOP_EOF__'
#!/bin/sh
set -eu
child=""
cleanup_loop() {
    if [ -n "$child" ]; then
        kill "$child" 2>/dev/null || true
    fi
    exit 0
}
trap cleanup_loop TERM INT HUP
jitter=0
if [ -r /var/lib/latiao-cert/state/hub.json ]; then
    jitter=$(python3 -c 'import hashlib,json,sys; hk=json.load(open(sys.argv[1])).get("host_key",""); print(int(hashlib.sha256(hk.encode()).hexdigest()[:8],16)%1800)' /var/lib/latiao-cert/state/hub.json 2>/dev/null || echo 0)
fi
while true; do
    if [ "$jitter" -gt 0 ]; then
        sleep "$jitter" &
        child=$!
        wait "$child" || true
        child=""
        jitter=0
    fi
    timeout 120 /usr/local/bin/latiao-cert sync --json >/dev/null 2>&1 || true
    sleep 21600 &
    child=$!
    wait "$child" || true
    child=""
done
__LOOP_EOF__
}

install_units() {
    if [ "$init_mgr" = "systemd" ]; then
        cat > "$SYSTEMD_SVC.tmp.$$" <<'__UNIT_SVC__'
[Unit]
Description=Decoupled certificate delivery periodic sync
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/latiao-cert sync --json
TimeoutStartSec=120
NoNewPrivileges=yes
__UNIT_SVC__
        chmod 0644 "$SYSTEMD_SVC.tmp.$$"
        mv -f "$SYSTEMD_SVC.tmp.$$" "$SYSTEMD_SVC"

        cat > "$SYSTEMD_TMR.tmp.$$" <<'__UNIT_TMR__'
[Unit]
Description=Run latiao-cert sync every 6 hours with jitter

[Timer]
OnCalendar=*-*-* 00/6:00:00
RandomizedDelaySec=1800
Persistent=true

[Install]
WantedBy=timers.target
__UNIT_TMR__
        chmod 0644 "$SYSTEMD_TMR.tmp.$$"
        mv -f "$SYSTEMD_TMR.tmp.$$" "$SYSTEMD_TMR"
        systemctl daemon-reload
    elif [ "$init_mgr" = "openrc" ]; then
        cat > "$OPENRC_SVC.tmp.$$" <<'__OPENRC_EOF__'
#!/sbin/openrc-run
name="latiao-cert-sync"
description="Decoupled certificate delivery periodic sync loop"
supervisor="supervise-daemon"
command="/usr/local/libexec/latiao-cert/sync-loop.sh"
respawn_delay=30
respawn_max=5
respawn_period=300

depend() {
    need net
}
__OPENRC_EOF__
        chmod 0755 "$OPENRC_SVC.tmp.$$"
        mv -f "$OPENRC_SVC.tmp.$$" "$OPENRC_SVC"
    fi
}

detect_os
check_missing_deps
inspect_existing

if [ "$action" = "check" ]; then
    printf 'state=%s os=%s version=%s init=%s pkg_version=%s installed_version=%s missing=%s\n' \
        "$install_state" "$os_id" "$os_ver" "$init_mgr" "$PKG_VERSION" "${installed_ver:-none}" "${missing:-none}"
    case "$install_state" in
        conflict:*) exit 23 ;;
        *) exit 0 ;;
    esac
fi

if [ "$action" = "status" ]; then
    printf 'state=%s pkg_version=%s installed_version=%s init=%s\n' \
        "$install_state" "$PKG_VERSION" "${installed_ver:-none}" "$init_mgr"
    if [ -x "$BIN_PATH" ]; then
        "$BIN_PATH" status --json
    fi
    exit 0
fi

[ "$(id -u)" -eq 0 ] || fail "root_required" 26
acquire_lock
inspect_existing

if [ "$action" = "uninstall" ]; then
    if [ -x "$BIN_PATH" ] && [ "$opt_force" -eq 0 ]; then
        if [ -f "$STATE_ROOT/state/leases.json" ]; then
            active_cnt=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("leases") or {}))' "$STATE_ROOT/state/leases.json" 2>/dev/null || echo 1)
            [ "$active_cnt" -eq 0 ] || fail "active_leases_exist:$active_cnt" 22
        fi
        if [ -d "$STATE_ROOT/state/pending-revokes" ]; then
            pend_cnt=$(find "$STATE_ROOT/state/pending-revokes" -maxdepth 1 -name '*.json' 2>/dev/null | wc -l | awk '{print $1}')
            [ "$pend_cnt" -eq 0 ] || fail "pending_revocations_exist:$pend_cnt" 27
        fi
    fi
    if [ "$init_mgr" = "systemd" ] && [ -f "$SYSTEMD_TMR" ]; then
        systemctl disable --now latiao-cert-sync.timer >/dev/null 2>&1 || true
        rm -f "$SYSTEMD_TMR" "$SYSTEMD_SVC"
        systemctl daemon-reload || true
    elif [ "$init_mgr" = "openrc" ] && [ -f "$OPENRC_SVC" ]; then
        rc-service latiao-cert-sync stop >/dev/null 2>&1 || true
        rc-update del latiao-cert-sync default >/dev/null 2>&1 || true
        rm -f "$OPENRC_SVC"
    fi
    rm -f "$BIN_PATH" "$CLIENT_PATH" "$LOOP_PATH" "$MANIFEST_PATH"
    rmdir "$INSTALL_LIBEXEC" 2>/dev/null || true
    if [ "$opt_purge" -eq 1 ]; then
        rm -rf "$STATE_ROOT"
    fi
    printf 'status=uninstalled purge=%s\n' "$opt_purge"
    exit 0
fi

# action == apply
case "$install_state" in
    conflict:*) fail "$install_state" 23 ;;
esac

if [ "$install_state" = "active" ]; then
    [ -z "$missing" ] || install_missing_packages
    "$BIN_PATH" self-check >/dev/null || fail "existing_install_self_check_failed" 25
    printf 'status=active version=%s\n' "$PKG_VERSION"
    exit 0
fi

install_missing_packages
mkdir -p "$INSTALL_LIBEXEC" /usr/local/bin
chmod 0755 "$INSTALL_LIBEXEC"

stage_dir=$(mktemp -d "$INSTALL_LIBEXEC/.stage.XXXXXX")
backup_dir=""
cleanup_stage() {
    rm -rf "$stage_dir" 2>/dev/null || true
    if [ -n "$backup_dir" ]; then
        rm -rf "$backup_dir" 2>/dev/null || true
    fi
    rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup_stage EXIT INT TERM HUP

emit_client "$stage_dir/client.py"
chmod 0755 "$stage_dir/client.py"
got_sha=$(sha256_file "$stage_dir/client.py")
[ "$got_sha" = "$CLIENT_SHA256" ] || fail "embedded_client_sha256_mismatch" 25
python3 -I -B "$stage_dir/client.py" self-check >/dev/null || fail "staged_client_self_check_failed" 25

emit_wrapper "$stage_dir/latiao-cert"
chmod 0755 "$stage_dir/latiao-cert"
bin_sha=$(sha256_file "$stage_dir/latiao-cert")

emit_sync_loop "$stage_dir/sync-loop.sh"
chmod 0755 "$stage_dir/sync-loop.sh"
sh -n "$stage_dir/sync-loop.sh" || fail "staged_sync_loop_syntax_failed" 25
loop_sha=$(sha256_file "$stage_dir/sync-loop.sh")

if [ "$install_state" = "upgrade-ready" ]; then
    backup_dir=$(mktemp -d "$INSTALL_LIBEXEC/.backup.XXXXXX")
    cp -p "$CLIENT_PATH" "$backup_dir/client.py"
    cp -p "$BIN_PATH" "$backup_dir/latiao-cert"
    cp -p "$LOOP_PATH" "$backup_dir/sync-loop.sh"
    cp -p "$MANIFEST_PATH" "$backup_dir/manifest.env"
fi

mv -f "$stage_dir/client.py" "$CLIENT_PATH"
mv -f "$stage_dir/latiao-cert" "$BIN_PATH"
mv -f "$stage_dir/sync-loop.sh" "$LOOP_PATH"
cat > "$stage_dir/manifest.env" <<__MAN_EOF__
VERSION=$PKG_VERSION
CLIENT_SHA256=$CLIENT_SHA256
BIN_SHA256=$bin_sha
LOOP_SHA256=$loop_sha
__MAN_EOF__
chmod 0644 "$stage_dir/manifest.env"
mv -f "$stage_dir/manifest.env" "$MANIFEST_PATH"
install_units

if ! "$BIN_PATH" self-check >/dev/null 2>&1; then
    if [ -n "$backup_dir" ]; then
        mv -f "$backup_dir/client.py" "$CLIENT_PATH"
        mv -f "$backup_dir/latiao-cert" "$BIN_PATH"
        mv -f "$backup_dir/sync-loop.sh" "$LOOP_PATH"
        mv -f "$backup_dir/manifest.env" "$MANIFEST_PATH"
    fi
    fail "post_install_self_check_failed_rolled_back" 25
fi

if [ "$install_state" = "upgrade-ready" ]; then
    printf 'status=upgraded version=%s from=%s init=%s\n' "$PKG_VERSION" "$installed_ver" "$init_mgr"
else
    printf 'status=installed version=%s init=%s\n' "$PKG_VERSION" "$init_mgr"
fi
