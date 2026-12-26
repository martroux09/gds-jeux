"""Lecture/ecriture des .ini des jeux Unreal (ARK, Conan, Palworld).

Le moteur reecrit lui-meme ces fichiers en UTF-16 des qu'ils contiennent un accent : on garde
toujours l'encodage trouve, et un .ini accentue est ecrit avec BOM (sinon Unreal le lit mal).
"""
from __future__ import annotations

import os
import re
from pathlib import Path


def read_text(path: Path) -> str:
    try:
        raw = Path(path).read_bytes()
    except OSError:
        return ""
    if raw[:2] in (b"\xff\xfe", b"\xfe\xff"):
        text = raw.decode("utf-16", errors="replace")
    else:
        text = raw.decode("utf-8-sig", errors="replace")
    return text.replace("\r\n", "\n")


def write_text(path: Path, text: str) -> None:
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    encoding = "utf-8"
    try:
        head = path.open("rb").read(3)
    except OSError:
        head = b""
    if head[:2] == b"\xff\xfe" or head[:2] == b"\xfe\xff":
        encoding = "utf-16"
    elif head == b"\xef\xbb\xbf" or (path.suffix == ".ini" and not text.isascii()):
        encoding = "utf-8-sig"
    tmp = path.with_name(path.name + ".gds-tmp")
    tmp.write_bytes(text.replace("\r\n", "\n").encode(encoding))
    os.replace(tmp, path)


def clean(value) -> str:
    """Une valeur multiligne ajouterait des lignes (donc des reglages) au fichier."""
    return re.sub(r"[\r\n]+", " ", str(value)).strip()


def get_key(text: str, key: str, section: str | None = None) -> str | None:
    current = None
    for line in text.splitlines():
        s = line.strip()
        if s.startswith("[") and s.endswith("]"):
            current = s[1:-1]
            continue
        if section is not None and (current or "").lower() != section.lower():
            continue
        k, sep, v = s.partition("=")
        if sep and k.strip().lower() == key.lower():
            return v.strip().strip('"')
    return None


def set_key(text: str, section: str, key: str, value) -> str:
    """Remplace cle=valeur dans la section, sinon l'ajoute a la fin de la section (creee au besoin)."""
    return set_line(text, section, f"{key}={clean(value)}", rf"^\s*{re.escape(key)}\s*=")


def set_line(text: str, section: str, line: str, pattern: str) -> str:
    lines = text.splitlines()
    start = next((i for i, x in enumerate(lines) if x.strip().lower() == f"[{section}]".lower()), None)
    if start is None:
        if lines and lines[-1].strip():
            lines.append("")
        lines += [f"[{section}]", line]
        return "\n".join(lines) + "\n"
    end = next((i for i in range(start + 1, len(lines)) if lines[i].lstrip().startswith("[")), len(lines))
    for i in range(start + 1, end):
        if re.match(pattern, lines[i], re.I):
            lines[i] = line
            break
    else:
        while end > start + 1 and not lines[end - 1].strip():
            end -= 1
        lines.insert(end, line)
    return "\n".join(lines) + "\n"


def update(path: Path, changes: list[tuple[str, str, object]]) -> None:
    """changes = [(section, cle, valeur)] ; n'ecrit que si quelque chose change."""
    before = text = read_text(path)
    for section, key, value in changes:
        text = set_key(text, section, key, value)
    if text != before:
        write_text(path, text)
