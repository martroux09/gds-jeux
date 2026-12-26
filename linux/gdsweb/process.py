"""Lancement/arret des serveurs de jeu.

Sur Ubuntu chaque serveur tourne dans sa propre unite systemd *utilisateur* transitoire
(`systemd-run --user --unit gds-<nom>`), PAS comme processus enfant de GDS Jeux :
  - redemarrer/mettre a jour GDS Jeux ne coupe jamais un serveur de jeu en cours ;
  - pas besoin de sudo (le "linger" du compte, active une fois par install.sh, garde le
    gestionnaire systemd utilisateur vivant meme sans session ouverte) ;
  - memoire/PID/etat lisibles directement via systemctl.

Equivalent Linux du couple Windows "Start-Process + Win32_Process" de GDS Jeux.

Hors Linux (developpement/tests sur Windows) un backend simple a base de subprocess est utilise.
"""
from __future__ import annotations

import os
import shlex
import signal
import subprocess
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path

from . import config


@dataclass
class StartSpec:
    exe: str
    args: list[str]
    cwd: str
    env: dict[str, str] = field(default_factory=dict)
    log_path: str = ""


def unit_name(profile_name: str) -> str:
    return f"gds-{profile_name}"


class SystemdUserBackend:
    def _env(self) -> dict[str, str]:
        env = dict(os.environ)
        uid = os.getuid()  # type: ignore[attr-defined]
        env.setdefault("XDG_RUNTIME_DIR", f"/run/user/{uid}")
        env.setdefault("DBUS_SESSION_BUS_ADDRESS", f"unix:path=/run/user/{uid}/bus")
        return env

    def _run(self, args: list[str], timeout: float = 30) -> subprocess.CompletedProcess:
        return subprocess.run(args, env=self._env(), capture_output=True, text=True, timeout=timeout)

    def state(self, unit: str) -> str:
        r = self._run(["systemctl", "--user", "show", unit, "-p", "ActiveState", "--value"], timeout=10)
        s = (r.stdout or "").strip()
        return s or "inactive"

    def info(self, unit: str) -> dict:
        r = self._run(["systemctl", "--user", "show", unit, "--timestamp=unix",
                       "-p", "ActiveState", "-p", "MainPID", "-p", "MemoryCurrent",
                       "-p", "ActiveEnterTimestamp", "-p", "Result"], timeout=10)
        props = {}
        for line in (r.stdout or "").splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                props[k] = v
        mem = props.get("MemoryCurrent", "")
        since = props.get("ActiveEnterTimestamp", "").lstrip("@")
        return {
            "state": props.get("ActiveState") or "inactive",
            "pid": int(props["MainPID"]) if props.get("MainPID", "0").isdigit() and props.get("MainPID") != "0" else None,
            "memory": int(mem) if mem.isdigit() else None,
            "since": float(since) if since.replace(".", "", 1).isdigit() else None,
            "result": props.get("Result"),
        }

    def start(self, unit: str, spec: StartSpec) -> None:
        if self.state(unit) in ("active", "activating", "deactivating", "reloading"):
            raise RuntimeError("Ce serveur tourne deja.")
        self._run(["systemctl", "--user", "reset-failed", unit], timeout=10)
        cmd = ["systemd-run", "--user", f"--unit={unit}", "--collect", "--quiet",
               f"--property=WorkingDirectory={spec.cwd}",
               "--property=KillMode=mixed", "--property=TimeoutStopSec=90",
               "--property=LimitNOFILE=65536"]
        if spec.log_path:
            Path(spec.log_path).parent.mkdir(parents=True, exist_ok=True)
            cmd += [f"--property=StandardOutput=append:{spec.log_path}",
                    f"--property=StandardError=append:{spec.log_path}"]
        for k, v in spec.env.items():
            cmd.append(f"--setenv={k}={v}")
        cmd += ["--", spec.exe, *spec.args]
        r = self._run(cmd, timeout=30)
        if r.returncode != 0:
            raise RuntimeError(f"systemd-run a echoue : {(r.stderr or r.stdout).strip()}")

    def stop(self, unit: str) -> None:
        self._run(["systemctl", "--user", "stop", unit], timeout=120)

    def kill(self, unit: str) -> None:
        self._run(["systemctl", "--user", "kill", "--signal=SIGKILL", unit], timeout=20)
        self._run(["systemctl", "--user", "stop", unit], timeout=30)


class LocalBackend:
    """Backend de developpement (Windows/tests) : sous-processus suivis en memoire."""

    def __init__(self) -> None:
        self._procs: dict[str, tuple[subprocess.Popen, float]] = {}
        self._lock = threading.Lock()

    def state(self, unit: str) -> str:
        with self._lock:
            item = self._procs.get(unit)
            if not item:
                return "inactive"
            proc, _ = item
            if proc.poll() is None:
                return "active"
            return "failed" if proc.returncode not in (0, None) else "inactive"

    def info(self, unit: str) -> dict:
        st = self.state(unit)
        with self._lock:
            item = self._procs.get(unit)
        return {"state": st, "pid": item[0].pid if item and st == "active" else None,
                "memory": None, "since": item[1] if item and st == "active" else None, "result": None}

    def start(self, unit: str, spec: StartSpec) -> None:
        if self.state(unit) == "active":
            raise RuntimeError("Ce serveur tourne deja.")
        env = dict(os.environ)
        env.update(spec.env)
        log = open(spec.log_path, "ab") if spec.log_path else subprocess.DEVNULL
        proc = subprocess.Popen([spec.exe, *spec.args], cwd=spec.cwd, env=env, stdout=log, stderr=subprocess.STDOUT)
        with self._lock:
            self._procs[unit] = (proc, time.time())

    def stop(self, unit: str) -> None:
        with self._lock:
            item = self._procs.get(unit)
        if not item:
            return
        proc = item[0]
        if proc.poll() is None:
            try:
                proc.send_signal(signal.SIGTERM)
                proc.wait(timeout=30)
            except Exception:
                proc.kill()

    def kill(self, unit: str) -> None:
        with self._lock:
            item = self._procs.get(unit)
        if item and item[0].poll() is None:
            item[0].kill()


_backend = None


def backend():
    global _backend
    if _backend is None:
        _backend = SystemdUserBackend() if config.IS_LINUX and os.environ.get("GDS_BACKEND") != "local" else LocalBackend()
    return _backend


def set_backend(b) -> None:
    global _backend
    _backend = b


def _inside(path: str, root: Path) -> bool:
    try:
        p = Path(path.removesuffix(" (deleted)"))
        return p == root or root in p.parents
    except (ValueError, OSError):
        return False


def processes_in(directory: str | Path) -> list[int]:
    """PID des processus lances depuis ce dossier de jeu (Linux, via /proc), qu'ils aient ete
    demarres par GdS ou a la main. Sert avant une mise a jour : un RustDedicated encore vivant
    verrouille ses fichiers et SteamCMD echoue (code 8). Hors Linux : liste vide."""
    if not config.IS_LINUX:
        return []
    root = Path(directory).resolve()
    steamcmd = config.STEAMCMD_DIR
    me = os.getpid()
    pids: list[int] = []
    for d in Path("/proc").iterdir():
        if not d.name.isdigit() or int(d.name) == me:
            continue
        try:
            exe = os.readlink(d / "exe")
        except OSError:
            continue
        if _inside(exe, steamcmd):  # SteamCMD recoit le dossier en +force_install_dir : ce n'est pas le jeu
            continue
        hit = _inside(exe, root)
        if not hit:  # jeux Windows sous Proton/Wine : l'executable est le .exe passe en argument
            try:
                args = (d / "cmdline").read_bytes().split(b"\0")[:3]
            except OSError:
                continue
            hit = any(a.lower().endswith(b".exe") and _inside(a.decode(errors="replace"), root) for a in args)
        if hit:
            pids.append(int(d.name))
    return pids


def signal_pids(pids: list[int], sig: int) -> None:
    for pid in pids:
        try:
            os.kill(pid, sig)
        except (ProcessLookupError, PermissionError):
            pass


def describe(spec: StartSpec) -> str:
    return " ".join(shlex.quote(x) for x in [spec.exe, *spec.args])
