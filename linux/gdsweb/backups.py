"""Sauvegardes : archives .tar.gz + petit manifeste JSON (taille, SHA-256, raison).

Regles reprises de GDS Jeux :
  - les sauvegardes automatiques sont purgees au-dela de "keep", jamais les manuelles ;
  - une restauration exige le serveur ARRETE et cree d'abord une sauvegarde "avant
    restauration" de l'etat actuel (on peut toujours revenir en arriere) ;
  - extraction filtree (pas de chemin absolu, pas de ../) et integrite verifiee par SHA-256.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import tarfile
import tempfile
import time
from pathlib import Path

from . import config

NAME_RE = re.compile(r"^[A-Za-z0-9_-]+_\d{8}_\d{6}(_[a-z0-9-]+)?\.tar\.gz$")


def backup_dir(p: dict) -> Path:
    custom = p.get("backups_dir")
    d = Path(custom) if custom else config.BACKUPS_ROOT / p["name"]
    d.mkdir(parents=True, exist_ok=True)
    return d


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", (text or "").lower()).strip("-")[:30]


def create(p: dict, adapter, reason: str = "manuelle", label: str = "", log=print) -> dict:
    server_dir = Path(p["server_dir"]).resolve()
    sources = [s for s in adapter.backup_sources(p) if Path(s).exists()]
    if not sources:
        raise RuntimeError("Rien a sauvegarder : aucune donnee de monde trouvee (le serveur a-t-il deja ete lance ?).")
    excludes = adapter.backup_excludes()
    stamp = time.strftime("%Y%m%d_%H%M%S")
    suffix = _slug(label or ("" if reason == "manuelle" else reason))
    name = f"{p['name']}_{stamp}" + (f"_{suffix}" if suffix else "") + ".tar.gz"
    dest = backup_dir(p) / name
    tmp = dest.with_name(dest.name + ".part")

    def flt(info: tarfile.TarInfo):
        parts = Path(info.name).parts
        if any(part in excludes for part in parts):
            return None
        return info

    rels = []
    with tarfile.open(tmp, "w:gz", compresslevel=6) as tar:
        for src in sources:
            src = Path(src).resolve()
            try:
                rel = src.relative_to(server_dir)
            except ValueError:
                raise RuntimeError(f"Source de sauvegarde hors du dossier serveur : {src}") from None
            with tempfile.TemporaryDirectory(dir=dest.parent) as staging:
                tar.add(adapter.stage_backup(src, Path(staging)), arcname=str(rel), filter=flt)
            rels.append(str(rel))
            if len(sources) <= 20:
                log(f"Ajoute : {rel}")
    if len(sources) > 20:
        log(f"{len(sources)} fichiers ajoutes.")
    os.replace(tmp, dest)
    manifest = {"file": name, "created": time.time(), "reason": reason, "label": label,
                "size": dest.stat().st_size, "sha256": _sha256(dest), "sources": rels,
                "game": p["game"]}
    dest.with_name(dest.name + ".json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False), encoding="utf-8")
    log(f"Sauvegarde creee : {name} ({manifest['size'] / 1_048_576:.1f} Mo)")
    return manifest


def list_backups(p: dict) -> list[dict]:
    d = backup_dir(p)
    out = []
    for f in d.glob("*.tar.gz"):
        mf = f.with_name(f.name + ".json")
        try:
            meta = json.loads(mf.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            st = f.stat()
            meta = {"file": f.name, "created": st.st_mtime, "reason": "inconnue", "label": "", "size": st.st_size}
        out.append(meta)
    out.sort(key=lambda m: m.get("created", 0), reverse=True)
    return out


def _resolve(p: dict, filename: str) -> Path:
    if not NAME_RE.match(filename or ""):
        raise ValueError("Nom de sauvegarde invalide.")
    f = backup_dir(p) / filename
    if not f.exists():
        raise FileNotFoundError("Sauvegarde introuvable.")
    return f


def path_of(p: dict, filename: str) -> Path:
    return _resolve(p, filename)


def delete(p: dict, filename: str) -> None:
    f = _resolve(p, filename)
    f.unlink()
    mf = f.with_name(f.name + ".json")
    if mf.exists():
        mf.unlink()


def prune(p: dict, keep: int, log=print) -> int:
    autos = [b for b in list_backups(p) if b.get("reason") == "auto"]
    removed = 0
    for b in autos[max(int(keep), 1):]:
        try:
            delete(p, b["file"])
            removed += 1
        except (OSError, ValueError):
            pass
    if removed:
        log(f"{removed} ancienne(s) sauvegarde(s) automatique(s) supprimee(s).")
    return removed


def verify(p: dict, log=print) -> str:
    """Relit chaque archive : empreinte SHA-256, sinon lecture complete."""
    items, bad = list_backups(p), []
    for b in items:
        f = backup_dir(p) / b["file"]
        try:
            if b.get("sha256"):
                ok = b["sha256"] == _sha256(f)
            else:
                with tarfile.open(f) as t:
                    ok = all(True for _ in t)
        except (OSError, tarfile.TarError, EOFError):
            ok = False
        log(f"{'OK' if ok else 'ERREUR : archive corrompue'} - {b['file']}")
        if not ok:
            bad.append(b["file"])
    if bad:
        raise RuntimeError(f"{len(bad)} sauvegarde(s) corrompue(s) sur {len(items)} : {', '.join(bad)}")
    return f"{len(items)} sauvegarde(s) verifiee(s), toutes intactes."


def restore(p: dict, adapter, filename: str, log=print) -> None:
    f = _resolve(p, filename)
    mf = f.with_name(f.name + ".json")
    if mf.exists():
        meta = json.loads(mf.read_text(encoding="utf-8"))
        if meta.get("sha256") and meta["sha256"] != _sha256(f):
            raise RuntimeError("Archive corrompue : l'empreinte SHA-256 ne correspond pas, restauration annulee.")
        sources = meta.get("sources", [])
    else:
        with tarfile.open(f) as t:
            sources = sorted({Path(m.name).parts[0] for m in t.getmembers() if m.name})
    server_dir = Path(p["server_dir"]).resolve()

    # securite : sauvegarde de l'etat actuel d'abord (si quelque chose existe)
    try:
        create(p, adapter, reason="avant-restauration", log=log)
    except RuntimeError:
        log("Aucun etat actuel a sauvegarder avant la restauration.")

    adapter.before_restore(p)
    for rel in sources:
        target = (server_dir / rel).resolve()
        if not str(target).startswith(str(server_dir)):
            raise RuntimeError(f"Chemin de restauration refuse : {rel}")
        if target.exists():
            shutil.rmtree(target) if target.is_dir() else target.unlink()
            log(f"Efface (sera remplace) : {rel}")
    with tarfile.open(f) as t:
        t.extractall(server_dir, filter="data")
    log(f"Sauvegarde {filename} restauree.")
