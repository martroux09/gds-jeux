"""Mise a jour de GDS Jeux (Linux) par les versions publiees sur GitHub (page Releases).

Meme principe que la version Windows : on lit la derniere version publique, on telecharge
l'archive Linux ET son empreinte SHA-256, on verifie, puis on remplace seulement le code.
data/ (profils, mot de passe, sauvegardes, SteamCMD) et .venv/ ne sont jamais touches, et
l'ancien code est garde dans data/update-backups/. Aucune cle ni compte GitHub n'est demande.

  python -m gdsweb.update check   -> dit s'il existe une version plus recente
  python -m gdsweb.update apply   -> l'installe (le service est redemarre par gds.sh)
"""
from __future__ import annotations

import fnmatch
import hashlib
import json
import shutil
import sys
import tarfile
import tempfile
import urllib.error
import urllib.request
from pathlib import Path

from . import config

KEEP = {"data", ".venv"}
UA = {"User-Agent": "GDS-Jeux-Linux", "Accept": "application/vnd.github+json"}


def settings() -> dict:
    try:
        data = json.loads((config.APP_DIR / "update.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        data = {}
    return {"Repository": data.get("Repository", ""), "AssetPattern": data.get("AssetPattern", "GdSJeux-Linux-*.tar.gz")}


def parse_version(text: str) -> tuple[int, ...]:
    text = text.strip().lstrip("vV")
    parts = text.split(".")
    if len(parts) != 3 or not all(p.isdigit() for p in parts):
        raise ValueError(f"Version illisible : {text!r}")
    return tuple(int(p) for p in parts)


def _get_json(url: str, timeout: float = 20) -> dict:
    with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


def latest() -> dict | None:
    """Derniere version publiee, ou None s'il n'y en a pas encore (ou depot pas encore public)."""
    s = settings()
    if not s["Repository"]:
        return None
    try:
        rel = _get_json(f"https://api.github.com/repos/{s['Repository']}/releases/latest")
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None
        raise
    assets = {a.get("name", ""): a.get("browser_download_url", "") for a in rel.get("assets", [])}
    archive = next((n for n in assets if fnmatch.fnmatch(n, s["AssetPattern"])), None)
    if not archive or f"{archive}.sha256" not in assets:
        return None  # une version sans archive Linux ou sans empreinte n'est jamais proposee
    return {"version": str(rel.get("tag_name", "")).lstrip("vV"), "archive": archive,
            "url": assets[archive], "sha256_url": assets[f"{archive}.sha256"]}


def check() -> dict:
    current = config.VERSION
    rel = latest()
    if not rel:
        return {"current": current, "latest": None, "available": False}
    try:
        newer = parse_version(rel["version"]) > parse_version(current)
    except ValueError:
        newer = False
    return {"current": current, "latest": rel["version"], "available": newer, "release": rel}


def _download(url: str, dest: Path, timeout: float = 120) -> None:
    with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": UA["User-Agent"]}), timeout=timeout) as r, open(dest, "wb") as f:
        shutil.copyfileobj(r, f)


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def install_archive(archive: Path, expected_sha256: str, log=print) -> str:
    """Verifie puis installe une archive deja telechargee. Renvoie la version installee."""
    if sha256_of(archive).lower() != expected_sha256.strip().lower():
        raise ValueError("Empreinte SHA-256 differente : archive refusee, rien n'a ete change.")
    with tempfile.TemporaryDirectory(dir=config.DATA_DIR) as tmp:
        tmpdir = Path(tmp)
        with tarfile.open(archive, "r:gz") as tar:
            tar.extractall(tmpdir, filter="data")
        tops = [p for p in tmpdir.iterdir()]
        src = tops[0] if len(tops) == 1 and tops[0].is_dir() else tmpdir
        if not (src / "gdsweb" / "main.py").exists() or not (src / "VERSION").exists():
            raise ValueError("Archive inattendue (gdsweb/main.py ou VERSION absent) : rien n'a ete change.")
        new_version = (src / "VERSION").read_text(encoding="utf-8").strip()
        parse_version(new_version)
        for bad in KEEP:
            if (src / bad).exists():
                raise ValueError(f"L'archive contient {bad}/ : refusee, rien n'a ete change.")
        backups = config.DATA_DIR / "update-backups"
        backups.mkdir(parents=True, exist_ok=True)
        backup = backups / f"gds-jeux-{config.VERSION}.tar.gz"
        with tarfile.open(backup, "w:gz") as tar:
            for item in config.APP_DIR.iterdir():
                if item.name not in KEEP:
                    tar.add(item, arcname=item.name)
        log(f"Ancien code garde dans {backup}")
        for item in src.iterdir():
            dest = config.APP_DIR / item.name
            if item.is_dir():
                if dest.exists():
                    shutil.rmtree(dest)
                shutil.copytree(item, dest)
            else:
                shutil.copy2(item, dest)
    log(f"GDS Jeux {new_version} installe.")
    return new_version


def apply(log=print) -> dict:
    info = check()
    if not info["available"]:
        return {"updated": False, "current": info["current"], "latest": info["latest"]}
    rel = info["release"]
    work = config.DATA_DIR / "maj"
    work.mkdir(parents=True, exist_ok=True)
    archive = work / rel["archive"]
    shafile = work / f"{rel['archive']}.sha256"
    log(f"Telechargement de GDS Jeux {rel['version']}...")
    _download(rel["url"], archive)
    _download(rel["sha256_url"], shafile, timeout=30)
    expected = shafile.read_text(encoding="utf-8").split()[0]
    version = install_archive(archive, expected, log)
    archive.unlink(missing_ok=True)
    shafile.unlink(missing_ok=True)
    return {"updated": True, "current": version, "latest": rel["version"]}


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "check"
    if cmd == "check":
        r = check()
        if r["available"]:
            print(f"Nouvelle version {r['latest']} (installee : {r['current']}). Pour l'installer : ./gds.sh maj")
        else:
            print(f"GDS Jeux {r['current']} est a jour.")
    elif cmd == "apply":
        r = apply()
        if not r["updated"]:
            print(f"GDS Jeux {r['current']} est deja a jour.")
            sys.exit(3)
    else:
        print("Utilisation : python -m gdsweb.update check | apply")
        sys.exit(2)
