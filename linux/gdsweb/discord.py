"""Texte et image personnalises des messages Discord, par serveur et par evenement."""
from __future__ import annotations

import shutil
from pathlib import Path

from . import config

# evenement -> (titre du message, texte d'origine)
EVENTS = {
    "online": ("Serveur en ligne", "Le serveur est de retour en ligne !"),
    "restart_soon": ("Redemarrage annonce", "Le serveur redemarre dans {minutes} minutes."),
    "restart": ("Redemarrage du serveur", "Redemarrage du serveur en cours..."),
    "stop_soon": ("Arret annonce", "Le serveur s'arrete dans {minutes} minutes."),
    "stop": ("Serveur arrete", "Le serveur est arrete."),
    "crash": ("Plantage detecte", "Le serveur ne tournait plus : relance automatique."),
    "update": ("Mise a jour installee", "La mise a jour du jeu est installee."),
}
BY_TITLE = {title: event for event, (title, _text) in EVENTS.items()}
MAX_IMAGE = 8 * 1024 * 1024  # au-dela, Discord peut refuser le message entier
TYPES = {"png": "image/png", "jpg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"}


def fill(text: str, minutes: int) -> str:
    """Remplace {minutes} dans un preavis (« 1 minute » au singulier)."""
    if minutes == 1:
        text = text.replace("{minutes} minutes", "1 minute")
    return text.replace("{minutes}", str(minutes))


def _dir(name: str) -> Path:
    return config.DATA_DIR / "discord" / name


def check(event: str) -> str:
    if event not in EVENTS:
        raise ValueError("Evenement Discord inconnu.")
    return event


def image(name: str, event: str) -> Path | None:
    return next((f for ext in TYPES if (f := _dir(name) / f"{event}.{ext}").exists()), None)


def _kind(data: bytes) -> str:
    """Type reel du fichier, d'apres son contenu et non son nom."""
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    if data.startswith(b"\xff\xd8\xff"):
        return "jpg"
    if data[:6] in (b"GIF87a", b"GIF89a"):
        return "gif"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "webp"
    raise ValueError("Choisissez une image PNG, JPG, GIF ou WEBP.")


def set_image(name: str, event: str, data: bytes) -> None:
    if len(data) > MAX_IMAGE:
        raise ValueError("Image trop lourde (8 Mo maximum).")
    ext = _kind(data)
    remove_image(name, event)
    _dir(name).mkdir(parents=True, exist_ok=True)
    (_dir(name) / f"{event}.{ext}").write_bytes(data)


def remove_image(name: str, event: str) -> None:
    for ext in TYPES:
        (_dir(name) / f"{event}.{ext}").unlink(missing_ok=True)


def forget(name: str) -> None:
    shutil.rmtree(_dir(name), ignore_errors=True)
