"""Connexion au panneau : un mot de passe administrateur (hache scrypt) + cookie de session.

Le panneau peut demarrer/arreter des serveurs et lire des mots de passe RCON : il ne doit
JAMAIS etre ouvert sans mot de passe, meme en reseau local / Tailscale.
"""
from __future__ import annotations

import hashlib
import hmac
import json
import os
import secrets
import threading
import time

from . import config

SESSION_COOKIE = "gds_session"
SESSION_DAYS = 14
_lock = threading.Lock()
_failures: dict[str, list[float]] = {}


def _load() -> dict:
    try:
        return json.loads(config.AUTH_FILE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def _save(data: dict) -> None:
    config.AUTH_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = config.AUTH_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, indent=2), encoding="utf-8")
    try:
        os.chmod(tmp, 0o600)
    except OSError:
        pass
    os.replace(tmp, config.AUTH_FILE)


def _hash(password: str, salt: bytes) -> str:
    return hashlib.scrypt(password.encode("utf-8"), salt=salt, n=2 ** 14, r=8, p=1, dklen=32).hex()


def is_configured() -> bool:
    return bool(_load().get("hash"))


def set_password(password: str) -> None:
    if len(password) < 8:
        raise ValueError("Le mot de passe doit faire au moins 8 caracteres.")
    salt = secrets.token_bytes(16)
    with _lock:
        data = _load()
        data.update({"salt": salt.hex(), "hash": _hash(password, salt), "sessions": {}})
        _save(data)


def check_password(password: str) -> bool:
    data = _load()
    if not data.get("hash"):
        return False
    return hmac.compare_digest(_hash(password, bytes.fromhex(data["salt"])), data["hash"])


def too_many_failures(ip: str) -> bool:
    now = time.time()
    with _lock:
        recent = [t for t in _failures.get(ip, []) if now - t < 300]
        _failures[ip] = recent
        return len(recent) >= 8


def record_failure(ip: str) -> None:
    with _lock:
        _failures.setdefault(ip, []).append(time.time())


def new_session() -> str:
    token = secrets.token_urlsafe(32)
    key = hashlib.sha256(token.encode()).hexdigest()
    with _lock:
        data = _load()
        sessions = {k: v for k, v in data.get("sessions", {}).items() if v > time.time()}
        sessions[key] = time.time() + SESSION_DAYS * 86400
        data["sessions"] = sessions
        _save(data)
    return token


def valid_session(token: str | None) -> bool:
    if not token:
        return False
    key = hashlib.sha256(token.encode()).hexdigest()
    exp = _load().get("sessions", {}).get(key)
    return bool(exp and exp > time.time())


def end_session(token: str | None) -> None:
    if not token:
        return
    key = hashlib.sha256(token.encode()).hexdigest()
    with _lock:
        data = _load()
        data.get("sessions", {}).pop(key, None)
        _save(data)


if __name__ == "__main__":  # python -m gdsweb.auth  -> definir / changer le mot de passe
    import getpass
    import sys

    pw = os.environ.get("GDS_ADMIN_PASSWORD") or getpass.getpass("Nouveau mot de passe du panneau GDS Jeux : ")
    if not os.environ.get("GDS_ADMIN_PASSWORD"):
        if getpass.getpass("Confirmez : ") != pw:
            print("Les deux mots de passe ne correspondent pas.")
            sys.exit(1)
    config.ensure_dirs()
    set_password(pw)
    print("Mot de passe enregistre.")
