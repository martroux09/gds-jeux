"""Apparence du panneau (Reglages generaux > Apparence) : theme, couleur d'accent, image de fond.

Memes choix que la version Windows (Parametres > Apparence). Garde dans les reglages du panneau ;
une valeur inconnue reprend la valeur d'origine (theme sombre, accent vert, image selon le jeu,
petite dans le coin). Les couleurs elles-memes sont calculees par la page (static/app.js).
"""
import re

from . import config

THEMES = ("sombre", "clair")
FITS = ("coin", "coin-grand", "remplir", "ajuster", "centre")
DEFAULTS = {"theme": "sombre", "accent": "#7ed957", "background": "auto", "background_fit": "coin",
            "background_opacity": 12}
_HEX = re.compile(r"^#[0-9a-f]{6}$")


def background_choices() -> list[str]:
    """Images de fond proposees : les illustrations bg_*.png de static/assets."""
    d = config.APP_DIR / "static" / "assets"
    return sorted(p.name for p in d.glob("bg_*.png")) if d.is_dir() else []


def current(settings: dict) -> dict:
    """Reglages d'apparence valides, d'apres les reglages enregistres."""
    a = dict(DEFAULTS)
    s = settings.get("appearance") if isinstance(settings.get("appearance"), dict) else {}
    if s.get("theme") in THEMES:
        a["theme"] = s["theme"]
    acc = str(s.get("accent", "")).strip().lower()
    if _HEX.match(acc):
        a["accent"] = acc
    bg = s.get("background")
    if bg in ("auto", "aucune") or bg in background_choices():
        a["background"] = bg
    if s.get("background_fit") in FITS:
        a["background_fit"] = s["background_fit"]
    try:
        a["background_opacity"] = max(0, min(60, int(s.get("background_opacity", DEFAULTS["background_opacity"]))))
    except (TypeError, ValueError):
        pass
    return a


def check(body: dict) -> dict:
    """Valide un changement d'apparence envoye par la page. Refuse toute valeur inconnue."""
    if not isinstance(body, dict):
        raise ValueError("Apparence invalide.")
    out = {}
    if "theme" in body:
        if body["theme"] not in THEMES:
            raise ValueError("Theme inconnu.")
        out["theme"] = body["theme"]
    if "accent" in body:
        acc = str(body["accent"]).strip().lower()
        if not _HEX.match(acc):
            raise ValueError("Couleur invalide.")
        out["accent"] = acc
    if "background" in body:
        if body["background"] not in ("auto", "aucune") and body["background"] not in background_choices():
            raise ValueError("Image de fond inconnue.")
        out["background"] = body["background"]
    if "background_fit" in body:
        if body["background_fit"] not in FITS:
            raise ValueError("Ajustement inconnu.")
        out["background_fit"] = body["background_fit"]
    if "background_opacity" in body:
        try:
            v = int(body["background_opacity"])
        except (TypeError, ValueError):
            raise ValueError("Visibilite invalide.") from None
        if not 0 <= v <= 60:
            raise ValueError("Visibilite invalide.")
        out["background_opacity"] = v
    return out
