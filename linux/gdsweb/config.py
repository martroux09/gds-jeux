"""Chemins et reglages globaux de GDS Jeux.

Tout ce qui est propre a la machine (profils, sauvegardes, SteamCMD, mot de passe) vit sous
DATA_DIR, jamais dans le code publie - une mise a jour ne touche donc jamais aux donnees,
meme principe que config.json/servers.json dans GDS Jeux (Windows).
"""
from __future__ import annotations

import os
import sys
from pathlib import Path

APP_DIR = Path(__file__).resolve().parent.parent
DATA_DIR = Path(os.environ.get("GDS_DATA_DIR", APP_DIR / "data")).resolve()
SERVERS_ROOT = Path(os.environ.get("GDS_SERVERS_DIR", Path.home() / "serveurs")).resolve()
STEAMCMD_DIR = Path(os.environ.get("GDS_STEAMCMD_DIR", DATA_DIR / "steamcmd")).resolve()
BACKUPS_ROOT = Path(os.environ.get("GDS_BACKUPS_DIR", DATA_DIR / "sauvegardes")).resolve()
PROFILES_DIR = DATA_DIR / "profiles"
LOGS_DIR = DATA_DIR / "logs"
STATE_FILE = DATA_DIR / "state.json"
AUTH_FILE = DATA_DIR / "auth.json"
SETTINGS_FILE = DATA_DIR / "settings.json"

IS_LINUX = sys.platform.startswith("linux")


def _read_version() -> str:
    # archive publiee : VERSION a cote de gdsweb/ ; depot : VERSION a la racine, un cran plus haut
    for f in (APP_DIR / "VERSION", APP_DIR.parent / "VERSION"):
        try:
            return f.read_text(encoding="utf-8").strip()
        except OSError:
            continue
    return "0.0.0"


VERSION = _read_version()


def tail(path: Path, lines: int) -> list[str]:
    if not path.exists():
        return []
    with open(path, "rb") as f:
        f.seek(0, os.SEEK_END)
        size = f.tell()
        block = min(size, max(lines, 1) * 400)
        f.seek(size - block)
        data = f.read().decode("utf-8", errors="replace")
    return data.splitlines()[-lines:]


def ensure_dirs() -> None:
    for d in (DATA_DIR, PROFILES_DIR, LOGS_DIR, BACKUPS_ROOT):
        d.mkdir(parents=True, exist_ok=True)
