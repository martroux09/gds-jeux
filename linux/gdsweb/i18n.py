"""Langue du panneau (Reglages > Langue / Language) : francais par defaut, anglais au choix.

Un seul reglage pour tout : la page web (traduite dans le navigateur avec la meme table, voir
static/i18n.js), les messages d'erreur et, au moment de l'envoi, les messages aux joueurs et
sur Discord. Les journaux, les fichiers du jeu et les reperes que GDS relit restent en francais.
Meme regle que Get-GdST dans GDS Jeux (Windows) : texte exact, texte a trous {0}, puis ligne
par ligne ; un texte inconnu reste tel quel.
"""
from __future__ import annotations

import json
import re
import threading

from . import config, store

LANGUAGES = ("fr", "en")
LANG_DIR = config.APP_DIR / "gdsweb" / "lang"
_lock = threading.Lock()
_cache: dict = {"key": None, "lang": "fr", "table": {}, "templates": [], "out": set()}


def _settings_key():
    try:
        return config.SETTINGS_FILE.stat().st_mtime_ns
    except OSError:
        return None


def language() -> str:
    lang = str(store.load_settings().get("language", "fr"))
    return lang if lang in LANGUAGES else "fr"


def table(lang: str) -> dict[str, str]:
    if lang == "fr":
        return {}
    try:
        data = json.loads((LANG_DIR / f"{lang}.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return {str(k): str(v) for k, v in data.items() if isinstance(v, str)}


def _build(tab: dict[str, str]):
    full: dict[str, str] = {}
    templates = []
    for fr, en in tab.items():
        full.setdefault(fr, en)
        core = _norm(fr)
        if core:
            full.setdefault(core, en.strip())
        if re.search(r"\{\d\}", fr):
            parts = re.split(r"(\{\d\})", core)
            pattern, literal, order = "", 0, []
            for part in parts:
                m = re.fullmatch(r"\{(\d)\}", part)
                if m:
                    pattern += "(.*?)"
                    order.append(int(m.group(1)))
                else:
                    pattern += re.escape(part)
                    literal += len(part)
            if literal >= 3:
                templates.append((re.compile("^" + pattern + "$", re.S), en.strip(), order, literal))
    templates.sort(key=lambda x: -x[3])
    # textes deja traduits : jamais retraduits (un message passe deux fois reste le meme)
    out = {v for v in tab.values()} | {_norm(v) for v in tab.values()}
    return full, templates, out


def _norm(s: str) -> str:
    return re.sub(r"[ \t]+", " ", s).strip()


def _state():
    key = _settings_key()
    with _lock:
        if _cache["key"] != key or _cache["key"] is None:
            lang = language()
            full, templates, out = _build(table(lang))
            _cache.update(key=key if key is not None else 0, lang=lang, table=full, templates=templates, out=out)
        return _cache


def t(text, depth: int = 0) -> str:
    """Texte dans la langue choisie (francais tel quel s'il n'y a pas de traduction)."""
    if text is None:
        return text
    text = str(text)
    st = _state()
    if st["lang"] == "fr" or not text:
        return text
    return _t(text, st, depth)


def _t(text: str, st: dict, depth: int) -> str:
    tab = st["table"]
    if text in tab:
        return tab[text]
    core = _norm(text)
    if core and core != text and core in tab:
        lead = text[: len(text) - len(text.lstrip())]
        trail = text[len(text.rstrip()):]
        return lead + tab[core] + trail
    if text in st["out"] or core in st["out"]:
        return text
    if depth > 2:
        return text
    for rx, en, order, _lit in st["templates"]:
        m = rx.match(core)
        if m:
            out = en
            for i, n in enumerate(order):
                out = out.replace("{%d}" % n, _t(m.group(i + 1), st, depth + 1))
            return out
    if "\n" in text:
        return "\n".join(_t(line, st, depth + 1) if line.strip() else line for line in text.split("\n"))
    if len(text) > 1 and text[0].islower():
        cap = text[0].upper() + text[1:]
        if cap in tab and tab[cap]:
            return tab[cap][0].lower() + tab[cap][1:]
    return text


def payload() -> dict:
    """Pour la page web : la langue et sa table (vide en francais)."""
    lang = _state()["lang"]
    return {"language": lang, "table": table(lang)}
