"""SteamCMD (Linux) : installation de SteamCMD lui-meme, installation/mise a jour d'un jeu,
lecture de la version installee et de la derniere version publiee.

Reprend les lecons de tools\\Invoke-GdSSteamUpdate.ps1 (GDS Jeux) :
  - un seul SteamCMD a la fois (verrou), sinon les deux se marchent dessus ;
  - on verifie la VRAIE sortie de SteamCMD ("Success! App ... fully installed") au lieu de
    croire un code de retour ;
  - "state is 0x6" (manifeste perime apres une nouvelle build) -> manifeste mis de cote puis
    nouvelle tentative avec validate, automatiquement.
"""
from __future__ import annotations

import os
import re
import subprocess
import tarfile
import tempfile
import threading
import time
import urllib.request
from pathlib import Path
from typing import Callable

from . import config

STEAMCMD_URL = "https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz"
_steam_lock = threading.Lock()

Log = Callable[[str], None]


class SteamCmdError(RuntimeError):
    """SteamCMD n'a pas confirme l'installation. retryable=False quand une nouvelle tentative
    ne changerait rien (connexion Steam refusee, jeu non possede, mauvais App ID)."""

    def __init__(self, message: str, code: int, retryable: bool) -> None:
        super().__init__(message)
        self.code = code
        self.retryable = retryable


def steamcmd_path() -> Path:
    return config.STEAMCMD_DIR / "steamcmd.sh"


def ensure_steamcmd(log: Log) -> Path:
    exe = steamcmd_path()
    if exe.exists():
        return exe
    log("SteamCMD absent : telechargement...")
    config.STEAMCMD_DIR.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        archive = Path(tmp) / "steamcmd_linux.tar.gz"
        req = urllib.request.Request(STEAMCMD_URL, headers={"User-Agent": "GdSWeb"})
        with urllib.request.urlopen(req, timeout=120) as r, open(archive, "wb") as f:
            f.write(r.read())
        with tarfile.open(archive) as t:
            t.extractall(config.STEAMCMD_DIR, filter="data")
    exe.chmod(0o755)
    linux32 = config.STEAMCMD_DIR / "linux32" / "steamcmd"
    if linux32.exists():
        linux32.chmod(0o755)
    log("SteamCMD installe.")
    return exe


def installed_buildid(install_dir: str | Path, app_id: str) -> str | None:
    acf = Path(install_dir) / "steamapps" / f"appmanifest_{app_id}.acf"
    try:
        m = re.search(r'"buildid"\s+"(\d+)"', acf.read_text(encoding="utf-8", errors="replace"))
        return m.group(1) if m else None
    except OSError:
        return None


def _run_steamcmd(args: list[str], log: Log, timeout: float = 7200) -> tuple[int, str]:
    exe = ensure_steamcmd(log)
    cmd = [str(exe), *args]
    # jamais de mot de passe ici : seul le nom de compte passe en +login (le mot de passe et
    # Steam Guard restent dans le cache de SteamCMD apres une premiere connexion manuelle)
    log("$ " + " ".join(cmd))
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                            errors="replace", stdin=subprocess.DEVNULL)
    out_lines: list[str] = []
    start = time.time()
    assert proc.stdout is not None
    for line in proc.stdout:
        line = line.rstrip()
        if line:
            out_lines.append(line)
            # la progression de telechargement peut faire des milliers de lignes : on n'en
            # garde qu'une partie dans le journal visible
            if "Update state" in line and "downloading" in line and len(out_lines) % 20:
                continue
            log(line)
        if time.time() - start > timeout:
            proc.kill()
            raise TimeoutError("SteamCMD a depasse le delai maximal.")
    proc.wait()
    return proc.returncode, "\n".join(out_lines)


def app_update(app_id: str, install_dir: str | Path, log: Log, login: str = "anonymous",
               windows_platform: bool = False, validate: bool = False) -> dict:
    install_dir = Path(install_dir)
    install_dir.mkdir(parents=True, exist_ok=True)
    with _steam_lock:
        before = installed_buildid(install_dir, app_id)

        def build_args(do_validate: bool) -> list[str]:
            a: list[str] = []
            if windows_platform:
                a += ["+@sSteamCmdForcePlatformType", "windows"]
            a += ["+force_install_dir", str(install_dir), "+login", login, "+app_update", str(app_id)]
            if do_validate:
                a.append("validate")
            a.append("+quit")
            return a

        code, out = _run_steamcmd(build_args(validate), log)
        if "Missing configuration" in out:
            # SteamCMD tout juste installe repond parfois ainsi a la premiere installation d'une
            # app gratuite, puis reussit au lancement suivant (vu a l'essai Valheim sous Windows).
            log("SteamCMD : Missing configuration - nouvel essai dans 10 s.")
            time.sleep(10)
            code, out = _run_steamcmd(build_args(validate), log)
        if re.search(r"state is 0x6", out) and not validate:
            manifest = install_dir / "steamapps" / f"appmanifest_{app_id}.acf"
            if manifest.exists():
                aside = manifest.with_name(manifest.name + f".0x6-{time.strftime('%Y%m%d_%H%M%S')}")
                os.replace(manifest, aside)
                log(f"Erreur 0x6 detectee : manifeste mis de cote ({aside.name}), nouvelle tentative avec validate.")
            code, out = _run_steamcmd(build_args(True), log)

        after = installed_buildid(install_dir, app_id)
        ok = bool(re.search(rf"Success! App '{app_id}' (fully installed|already up to date)", out))
        if not ok:
            hint = ""
            if "Invalid Password" in out or "Login Failure" in out or "Two-factor" in out or "Steam Guard" in out:
                hint = (" - Connexion Steam refusee ou Steam Guard demande : connectez-vous une fois dans un terminal "
                        f"avec : {steamcmd_path()} +login VOTRE_COMPTE +quit")
            elif "No subscription" in out:
                hint = " - Ce compte Steam ne possede pas ce jeu."
            elif "Missing configuration" in out:
                hint = " - Mauvais App ID ou plateforme."
            raise SteamCmdError(f"SteamCMD n'a pas confirme l'installation (code {code}){hint}", code, not hint)
        return {"before": before, "after": after, "changed": before != after}


def workshop_download(app_id: str, item: str, log: Log) -> Path:
    with _steam_lock:
        _code, out = _run_steamcmd(["+login", "anonymous", "+workshop_download_item", str(app_id), str(item), "+quit"], log)
    m = re.search(rf'Success\. Downloaded item {item} to "([^"]+)"', out)
    if not m:
        raise RuntimeError(f"SteamCMD n'a pas pu telecharger le mod {item} (verifiez son numero).")
    return Path(m.group(1))


def latest_buildid(app_id: str, log: Log | None = None, branch: str = "public") -> str | None:
    """Derniere build publiee (best effort). Utilise app_info_print en anonyme."""
    log = log or (lambda _m: None)
    with _steam_lock:
        try:
            _code, out = _run_steamcmd(["+login", "anonymous", "+app_info_update", "1",
                                        "+app_info_print", str(app_id), "+quit"], lambda _m: None, timeout=300)
        except Exception as e:  # noqa: BLE001
            log(f"Lecture de la derniere version impossible : {e}")
            return None
    m = re.search(r'"branches"\s*\{.*?"' + re.escape(branch) + r'"\s*\{\s*"buildid"\s*"(\d+)"', out, re.S)
    return m.group(1) if m else None
