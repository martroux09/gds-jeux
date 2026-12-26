"""Stockage des profils serveur (un fichier JSON par profil) + etat persistant.

Ecritures atomiques (fichier temporaire + os.replace) et une copie .bak de la version
precedente : une coupure au mauvais moment ne peut jamais laisser un profil a moitie ecrit
(lecon de l'incident GdS 2026-08-29 ou le dossier servers\\ avait disparu).

IMPORTANT (lecon GdS 2026-09-09/09-11) : toute fonction qui ecrit un profil prend son NOM en
parametre explicite - il n'existe AUCUNE notion de "profil actif" cote serveur, donc impossible
d'ecraser le mauvais profil en bouclant sur plusieurs serveurs.
"""
from __future__ import annotations

import copy
import json
import os
import re
import threading
import time
from pathlib import Path
from typing import Any

from . import config

NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$")
_lock = threading.RLock()

DEFAULT_AUTOMATION: dict[str, Any] = {
    "daily_restart": {"enabled": False, "time": "03:55", "warn_minutes": [15, 5, 1], "update_before": True},
    "auto_backup": {"enabled": True, "interval_minutes": 60, "keep": 48},
    "anticrash": {"enabled": True, "startup_grace_minutes": 15, "max_restarts_per_hour": 3,
                  "check_responsive": False, "failures": 5},
    "autostart": {"enabled": False, "only_if_running": False},
    "auto_announce": {"enabled": False, "interval_minutes": 30, "messages": []},
    "backup_summary": {"enabled": False, "time": "09:00"},
    "public_ip": {"enabled": False, "interval_minutes": 15},
}


def _atomic_write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + f".tmp{os.getpid()}")
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.flush()
        os.fsync(f.fileno())
    if path.exists():
        try:
            bak = path.with_name(path.name + ".bak")
            bak.write_bytes(path.read_bytes())
        except OSError:
            pass
    os.replace(tmp, path)


def _read_json(path: Path, default: Any) -> Any:
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return copy.deepcopy(default)
    except (OSError, ValueError):
        bak = path.with_name(path.name + ".bak")
        try:
            with open(bak, encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return copy.deepcopy(default)


def validate_name(name: str) -> str:
    name = (name or "").strip()
    if not NAME_RE.match(name):
        raise ValueError("Nom invalide : lettres, chiffres, - et _ seulement (32 caracteres max, sans espace).")
    return name


def _profile_path(name: str) -> Path:
    return config.PROFILES_DIR / f"{validate_name(name)}.json"


def _with_defaults(p: dict) -> dict:
    auto = p.setdefault("automation", {})
    for section, defaults in DEFAULT_AUTOMATION.items():
        cur = auto.setdefault(section, {})
        for k, v in defaults.items():
            cur.setdefault(k, copy.deepcopy(v))
    p.setdefault("discord", {"webhook": ""})
    p.setdefault("fields", {})
    p.setdefault("desired_running", False)
    p.setdefault("closed", False)
    p.setdefault("graceful_seconds", 60)
    return p


def list_profiles() -> list[dict]:
    with _lock:
        if not config.PROFILES_DIR.exists():
            return []
        out = []
        for f in sorted(config.PROFILES_DIR.glob("*.json")):
            data = _read_json(f, None)
            if isinstance(data, dict) and data.get("name"):
                out.append(_with_defaults(data))
        return out


def get_profile(name: str) -> dict:
    with _lock:
        path = _profile_path(name)
        if not path.exists():
            raise KeyError(f"Profil introuvable : {name}")
        data = _read_json(path, None)
        if not isinstance(data, dict):
            raise KeyError(f"Profil illisible : {name}")
        return _with_defaults(data)


def profile_exists(name: str) -> bool:
    try:
        return _profile_path(name).exists()
    except ValueError:
        return False


def save_profile(profile: dict) -> None:
    with _lock:
        _atomic_write_json(_profile_path(profile["name"]), profile)


def update_profile(name: str, mutator) -> dict:
    """Lecture-modification-ecriture sous verrou : evite qu'un minuteur (sauvegarde auto,
    anticrash) et une action de l'utilisateur s'ecrasent mutuellement."""
    with _lock:
        p = get_profile(name)
        mutator(p)
        save_profile(p)
        return p


def delete_profile(name: str) -> None:
    with _lock:
        path = _profile_path(name)
        if path.exists():
            trash = config.PROFILES_DIR / "_supprimes"
            trash.mkdir(exist_ok=True)
            os.replace(path, trash / f"{name}_{time.strftime('%Y%m%d_%H%M%S')}.json")


# --- etat runtime persistant (dernieres sauvegardes auto, redemarrages deja faits...) ---

def load_state() -> dict:
    with _lock:
        return _read_json(config.STATE_FILE, {})


def update_state(name: str, **values) -> None:
    with _lock:
        st = _read_json(config.STATE_FILE, {})
        st.setdefault(name, {}).update(values)
        _atomic_write_json(config.STATE_FILE, st)


def get_state(name: str) -> dict:
    return load_state().get(name, {})


def load_settings() -> dict:
    return _read_json(config.SETTINGS_FILE, {})


def save_settings(data: dict) -> None:
    with _lock:
        _atomic_write_json(config.SETTINGS_FILE, data)
