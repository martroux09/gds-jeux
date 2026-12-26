"""Adaptateur Conan Exiles (serveur Windows sous Proton + ecran virtuel, app 443030).

Comme dans GDS Jeux, le format des reponses RCON (joueurs, bannis) reste a confirmer au premier
vrai lancement : on decoupe le tableau « a | b | c » et, a defaut, on montre la ligne telle quelle.
"""
from __future__ import annotations

import re
import shutil
import sqlite3
import time
from pathlib import Path

from .. import config, ini, net, proton, steam
from ..process import StartSpec
from .ark import ids
from .base import GameAdapter, gen_password, live, next_free_port_block, remember_live, split_args
from .gds_fields import CONAN

WORKSHOP_APP = "440900"
# cles de ServerSettings.ini et leurs valeurs par defaut (reprises de GDS Jeux)
RULES: dict = {f["key"]: 1.0 for f in CONAN if f["type"] == "float"}
RULES.update(StaminaRegenerationTime=3.75, StaminaExhaustionTime=3.75, ThrallDamageToPlayersMultiplier=0.5,
             ThrallDamageToNPCsMultiplier=0.5, MaxNudity="0")
# (champ, fichier, section, cle)
INI_MAP = [
    ("ServerName", "Engine.ini", "OnlineSubsystemSteam", "ServerName"),
    ("QueryPort", "Engine.ini", "OnlineSubsystemSteam", "ServerQueryPort"),
    ("Port", "Engine.ini", "URL", "Port"),
    ("MaxPlayers", "Game.ini", "/script/engine.gamesession", "MaxPlayers"),
    ("RconPassword", "Game.ini", "RconPlugin", "RconPassword"),
    ("RCONPort", "Game.ini", "RconPlugin", "RconPort"),
    ("AdminPassword", "ServerSettings.ini", "ServerSettings", "AdminPassword"),
    *((k, "ServerSettings.ini", "ServerSettings", k) for k in RULES),
]


class ConanAdapter(GameAdapter):
    id = "conan"
    display_name = "Conan Exiles"
    steam_app_id = "443030"
    windows_platform = True
    uses_proton = True
    experimental = True
    create_hint = "Serveur Windows, lance ici grace a Proton (installe automatiquement)."
    features = {"players": True, "bans": True, "console": True, "mods": True, "broadcast": True}
    console_help = "Commandes RCON envoyees directement au serveur Conan (ex. listplayers, broadcast Bonjour)."
    quick_commands = ["help", "listplayers", "listbans"]
    fields = CONAN

    def default_fields(self, name: str, used_ports: set[int]) -> dict:
        port = next_free_port_block(7777, used_ports, count=4)
        return {"ServerName": name, "AdminPassword": gen_password(), "RconPassword": gen_password(), "Port": port,
                "QueryPort": port + 2, "RCONPort": port + 3, "MaxPlayers": 40, "WorkshopMods": "", "ExtraArgs": "", **RULES}

    # ---------- chemins ----------
    def exe(self, p: dict) -> Path:
        root = Path(p["server_dir"])
        nested = root / "ConanSandbox/Binaries/Win64"
        options = [root / "ConanSandboxServer.exe", nested / "ConanSandboxServer.exe",
                   nested / "ConanSandboxServer-Win64-Shipping.exe"]
        return next((x for x in options if x.exists()), options[0])

    def saved(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "ConanSandbox/Saved"

    def ini_path(self, p: dict, name: str) -> Path:
        return self.saved(p) / "Config/WindowsServer" / name

    def mods_dir(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "ConanSandbox/Mods"

    def log_path(self, p: dict) -> Path:
        return self.saved(p) / "Logs/ConanSandbox.log"

    def is_installed(self, p: dict) -> bool:
        return self.exe(p).exists()

    def before_install(self, p: dict, log) -> None:
        proton.ensure(log)

    def after_install(self, p: dict, log) -> None:
        self.sync_mods(p, log)

    # ---------- configuration ----------
    def write_fields(self, p: dict, values: dict) -> None:
        trial = {"fields": dict(p["fields"])}
        super().write_fields(trial, values)
        f = trial["fields"]
        if not all(f.get(k) for k in ("Port", "QueryPort", "RCONPort", "RconPassword")):
            raise ValueError("Les ports et le mot de passe RCON sont obligatoires : le panneau s'en sert.")
        if f["QueryPort"] == f["Port"] + 1:
            raise ValueError("Conan reserve automatiquement le port de jeu + 1 : choisissez un autre port de requete.")
        f["WorkshopMods"] = ",".join(ids(f.get("WorkshopMods")))
        p["fields"] = f

    def adopt_files(self, p: dict) -> None:
        convert = {f["key"]: {"int": int, "float": float}.get(f["type"], str) for f in self.fields}
        for field, name, section, key in INI_MAP:
            v = ini.get_key(ini.read_text(self.ini_path(p, name)), key, section)
            if v:
                try:
                    p["fields"][field] = convert[field](v)
                except ValueError:
                    pass

    def editable_files(self, p: dict) -> list[dict]:
        return [{"id": n, "label": n, "path": str(self.ini_path(p, n)), "stopped": True}
                for n in ("ServerSettings.ini", "Engine.ini", "Game.ini")]

    # ---------- cycle de vie ----------
    def start_spec(self, p: dict) -> StartSpec:
        if not self.is_installed(p):
            raise RuntimeError("Conan Exiles n'est pas installe : cliquez d'abord sur « Installer ».")
        f = p["fields"]
        args = ["-log", f"-Port={f['Port']}", f"-QueryPort={f['QueryPort']}"]
        if f.get("MaxPlayers"):
            args.append(f"-MaxPlayers={f['MaxPlayers']}")
        return proton.spec(p, self.exe(p), args + split_args(f.get("ExtraArgs")),
                           config.LOGS_DIR / f"{p['name']}.console.log", display=True)

    def before_start(self, p: dict) -> None:
        for name in ("Engine.ini", "Game.ini", "ServerSettings.ini"):
            changes = [(s, k, p["fields"][f]) for f, n, s, k in INI_MAP if n == name and p["fields"].get(f, "") != ""]
            if name == "Game.ini":
                changes.append(("RconPlugin", "RconEnabled", "1"))
            ini.update(self.ini_path(p, name), changes)
        remember_live(p, "RCONPort", "RconPassword")
        proton.prefix(p).mkdir(parents=True, exist_ok=True)

    def command(self, p: dict, cmd: str, timeout: float = 10) -> str:
        return net.source_rcon("127.0.0.1", int(live(p, "RCONPort")), str(live(p, "RconPassword")), cmd, timeout)

    def stop_graceful(self, p: dict, log) -> bool:
        self.command(p, "shutdownserver")
        return True

    def is_ready(self, p: dict) -> bool:
        return net.a2s_info(int(p["fields"]["QueryPort"]))

    # ---------- joueurs ----------
    @staticmethod
    def _table(raw: str) -> list[list[str]]:
        return [[c.strip() for c in x.split("|")] for x in raw.splitlines()
                if x.strip() and not re.match(r"\s*(No |Idx|-+)", x)]

    def players(self, p: dict) -> list[dict]:
        out = []
        for r in self._table(self.command(p, "listplayers", 3)):
            # Idx | Char name | Player name | User ID | Platform ID | Platform Name
            out.append({"id": r[3], "name": r[1] or r[2]} if len(r) >= 4 else {"id": r[0], "name": " ".join(r)})
        return out

    def player_count(self, p: dict) -> int | None:
        return len(self.players(p))

    def _player_cmd(self, p: dict, verb: str, player_id: str) -> None:
        self.command(p, f'{verb} {ini.clean(player_id)}')

    def kick(self, p: dict, player_id: str, reason: str) -> None:
        self._player_cmd(p, "kickplayer", player_id)

    def ban(self, p: dict, player_id: str, reason: str) -> None:
        self._player_cmd(p, "banplayer", player_id)

    def unban(self, p: dict, player_id: str) -> None:
        self._player_cmd(p, "unbanplayer", player_id)

    def banlist(self, p: dict) -> list[dict]:
        try:
            return [{"id": r[0], "name": " ".join(r[1:]), "reason": ""} for r in self._table(self.command(p, "listbans", 3))]
        except OSError as e:
            raise ValueError("La liste des bannis se lit seulement quand le serveur est en ligne.") from e

    def say(self, p: dict, message: str) -> None:
        self.command(p, "broadcast " + ini.clean(message))

    # ---------- mods Steam Workshop ----------
    def sync_mods(self, p: dict, log) -> str:
        wanted = ids(p["fields"].get("WorkshopMods"))
        lines = []
        for mod in wanted:
            log(f"Telechargement du mod {mod}...")
            paks = sorted(steam.workshop_download(WORKSHOP_APP, mod, log).rglob("*.pak"))
            if not paks:
                raise RuntimeError(f"Le mod {mod} ne contient aucun fichier .pak.")
            self.mods_dir(p).mkdir(parents=True, exist_ok=True)
            for pak in paks:
                shutil.copy2(pak, self.mods_dir(p) / pak.name)
                lines.append("*" + pak.name)
        if wanted or (self.mods_dir(p) / "modlist.txt").exists():
            ini.write_text(self.mods_dir(p) / "modlist.txt", "\n".join(lines) + "\n")
        return f"{len(wanted)} mod(s) a jour. Redemarrez le serveur pour les charger."

    # ---------- sauvegardes ----------
    def backup_sources(self, p: dict) -> list[Path]:
        return [self.saved(p) / "game.db"]

    def stage_backup(self, src: Path, tmp: Path) -> Path:
        """game.db est une base SQLite en cours d'ecriture : on archive une copie verifiee."""
        copy = tmp / src.name
        for attempt in range(4):
            if attempt:
                time.sleep(3)
            for suffix in ("", "-wal", "-shm"):
                Path(f"{copy}{suffix}").unlink(missing_ok=True)
            for suffix in ("", "-wal"):
                if Path(f"{src}{suffix}").exists():
                    shutil.copyfile(f"{src}{suffix}", f"{copy}{suffix}")
            db = sqlite3.connect(copy)
            try:
                if db.execute("PRAGMA quick_check").fetchone()[0] == "ok":
                    db.execute("PRAGMA journal_mode=DELETE").fetchone()  # integre le journal -wal dans la copie
                    return copy
            except sqlite3.DatabaseError:
                pass
            finally:
                db.close()
        raise RuntimeError("La base du monde (game.db) n'a pas pu etre copiee proprement : reessayez.")

    def before_restore(self, p: dict) -> None:
        # un ancien journal applique sur la base restauree la corromprait
        for suffix in ("-wal", "-shm"):
            (self.saved(p) / f"game.db{suffix}").unlink(missing_ok=True)
