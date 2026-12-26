"""GE-Proton : fait tourner les serveurs Windows (ARK Ascended, Conan Exiles) sous Linux.

Version FIXEE : c'est celle utilisee avec succes par l'image Linux communautaire d'ARK Ascended.
Une version plus recente peut casser un serveur sans prevenir : ne changer qu'apres un essai reel.
Chaque profil a son propre prefixe (<dossier du serveur>/compatdata), aucun partage entre serveurs.
"""
from __future__ import annotations

import hashlib
import shutil
import subprocess
import threading
from pathlib import Path

from . import config, net
from .process import StartSpec

VERSION = "GE-Proton10-17"
BASE_URL = f"https://github.com/GloriousEggroll/proton-ge-custom/releases/download/{VERSION}/{VERSION}"
_lock = threading.Lock()


def root() -> Path:
    return config.DATA_DIR / "proton"


def exe() -> Path:
    return root() / VERSION / "proton"


def installed() -> bool:
    return exe().exists()


def ensure(log) -> None:
    with _lock:
        if installed():
            return
        root().mkdir(parents=True, exist_ok=True)
        archive = root() / f"{VERSION}.tar.gz"
        partial = root() / "_extraction"
        try:
            log(f"Telechargement de {VERSION} (environ 500 Mo, une seule fois pour tous les serveurs)...")
            expected = net.http_get(BASE_URL + ".sha512sum").decode().split()[0].lower()
            net.download(BASE_URL + ".tar.gz", archive)
            h = hashlib.sha512()
            with open(archive, "rb") as f:
                for chunk in iter(lambda: f.read(1024 * 1024), b""):
                    h.update(chunk)
            if h.hexdigest() != expected:
                raise RuntimeError("Telechargement de Proton corrompu (empreinte SHA-512 differente) : reessayez.")
            log("Extraction de Proton...")
            shutil.rmtree(partial, ignore_errors=True)
            partial.mkdir()
            # tar du systeme : Proton contient des liens symboliques que tarfile refuserait
            r = subprocess.run(["tar", "-xzf", str(archive), "-C", str(partial)], capture_output=True, text=True)
            if r.returncode != 0:
                raise RuntimeError(f"Extraction de Proton impossible : {r.stderr.strip()[-300:]}")
            shutil.rmtree(root() / VERSION, ignore_errors=True)
            (partial / VERSION).rename(root() / VERSION)
        finally:
            archive.unlink(missing_ok=True)
            shutil.rmtree(partial, ignore_errors=True)
        log("Proton installe.")


def prefix(p: dict) -> Path:
    return Path(p["server_dir"]) / "compatdata"


def win_path(path: Path | str) -> str:
    """Chemin Linux vu depuis Windows : Proton expose / comme le lecteur Z:."""
    return "Z:" + str(path).replace("/", "\\")


def spec(p: dict, program: Path, args: list[str], log_path: Path, display: bool = False) -> StartSpec:
    if not installed():
        raise RuntimeError("Proton n'est pas installe : cliquez sur « Verifier les fichiers du jeu », il sera telecharge.")
    cmd = [str(exe()), "run", str(program), *args]
    if display:
        xvfb = shutil.which("xvfb-run")
        if not xvfb:
            raise RuntimeError("« xvfb-run » est introuvable : dans un terminal, lancez ./install.sh --windows")
        cmd = [xvfb, "-a", *cmd]
    return StartSpec(exe=cmd[0], args=cmd[1:], cwd=str(program.parent), log_path=str(log_path), env={
        "STEAM_COMPAT_CLIENT_INSTALL_PATH": str(config.STEAMCMD_DIR),
        "STEAM_COMPAT_DATA_PATH": str(prefix(p)),
    })
