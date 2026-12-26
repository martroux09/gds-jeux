"""Adaptateur ARK: Survival Ascended (serveur Windows sous Proton, app 2430930).

Wildcard ne publie aucun serveur Linux ; GE-Proton le fait tourner, AsaApi compris (meme methode
que les images communautaires ARK pour Linux). Regles reprises de GDS Jeux : mot de passe admin,
RCON et liste de mods ne sont fiables QUE dans GameUserSettings.ini, reecrits a chaque demarrage.
"""
from __future__ import annotations

import re
import shutil
import tempfile
import time
from pathlib import Path

from .. import config, ini, net, proton
from ..process import StartSpec
from .base import GameAdapter, check_id, gen_password, live, next_free_port_block, remember_live, split_args
from .gds_fields import ARK
from .rust import _copy_tree_preserving, _safe_extract_zip

MAPS = ["TheIsland_WP", "ScorchedEarth_WP", "TheCenter_WP", "Aberration_WP", "Extinction_WP", "Ragnarok_WP",
        "Valguero_WP", "Astraeos_WP", "LostColony_WP", "Genesis_wp"]
MODE = "/Script/ShooterGame.ShooterGameMode"
STAT_PREFIXES = ("PerLevelStatsMultiplier_Player", "PlayerBaseStatMultipliers", "PerLevelStatsMultiplier_DinoWild",
                 "PerLevelStatsMultiplier_DinoTamed", "PerLevelStatsMultiplier_DinoTamed_Add",
                 "PerLevelStatsMultiplier_DinoTamed_Affinity")


def ids(value) -> list[str]:
    """Liste d'identifiants CurseForge / Workshop separes par virgules, sans doublon."""
    out = [x for x in re.split(r"[\s,;]+", str(value or "")) if x]
    if any(not x.isdigit() for x in out):
        raise ValueError("Les mods sont des numeros (ID), separes par des virgules.")
    return list(dict.fromkeys(out))


def plugin_name(name: str) -> str:
    if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_. -]*", name or ""):
        raise ValueError("Nom de plugin invalide.")
    return name


class ArkAdapter(GameAdapter):
    id = "ark"
    display_name = "ARK Ascended"
    steam_app_id = "2430930"
    windows_platform = True
    uses_proton = True
    experimental = True
    create_hint = "Serveur Windows, lance ici grace a Proton (installe automatiquement). Prevoyez environ 16 Go de RAM par carte."
    features = {"players": True, "bans": True, "console": True, "mods": True, "broadcast": True, "chat": True, "ark": True}
    console_help = "Commandes RCON envoyees directement au serveur ARK (ex. SaveWorld, ListPlayers, DestroyWildDinos)."
    quick_commands = ["ListPlayers", "SaveWorld", "GetGameLog"]
    fields = [
        {"key": "MapName", "label": "Carte", "type": "string", "group": "General", "suggest": MAPS,
         "help": "Choisissez dans la liste, ou tapez le nom d'une carte de mod."},
        *ARK,
        {"key": "AsaApiDisabled", "label": "Demarrer sans l'API (ni plugins, ni boutique)", "type": "bool", "group": "Avance",
         "help": "Utile quand AsaApi n'est pas encore compatible avec la derniere version du jeu."},
    ]

    def default_fields(self, name: str, used_ports: set[int]) -> dict:
        port = next_free_port_block(7777, used_ports, count=4)
        return {"MapName": MAPS[0], "SessionName": name, "AdminPassword": gen_password(), "Culture": "fr",
                "Port": port, "QueryPort": port + 2, "RCONPort": port + 3, "MaxPlayers": 70, "ClusterId": "",
                "ClusterDirOverride": "", "Mods": "", "DisabledMods": "", "ExtraArgs": "", "AsaApiDisabled": False}

    # ---------- chemins ----------
    def bin_dir(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "ShooterGame/Binaries/Win64"

    def saved(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "ShooterGame/Saved"

    def gus(self, p: dict) -> Path:
        return self.saved(p) / "Config/WindowsServer/GameUserSettings.ini"

    def game_ini(self, p: dict) -> Path:
        return self.gus(p).with_name("Game.ini")

    def log_path(self, p: dict) -> Path:
        return self.saved(p) / "Logs/ShooterGame.log"

    def is_installed(self, p: dict) -> bool:
        return (self.bin_dir(p) / "ArkAscendedServer.exe").exists()

    def before_install(self, p: dict, log) -> None:
        proton.ensure(log)

    def after_install(self, p: dict, log) -> None:
        if self.api_status(p)["installed"]:
            try:
                self.install_api(p, log)
            except Exception as e:  # noqa: BLE001 - le jeu est a jour, l'API peut attendre
                log(f"ATTENTION AsaApi non mis a jour : {e}")

    # ---------- configuration ----------
    def write_fields(self, p: dict, values: dict) -> None:
        trial = {"fields": dict(p["fields"])}
        super().write_fields(trial, values)
        f = trial["fields"]
        if not re.fullmatch(r"[A-Za-z0-9_]+", f.get("MapName") or ""):
            raise ValueError("Nom de carte invalide (ex. TheIsland_WP).")
        if not f.get("AdminPassword") or not f.get("RCONPort") or not f.get("Port"):
            raise ValueError("Le mot de passe admin, le port de jeu et le port RCON sont obligatoires.")
        active = ids(f.get("Mods"))
        f["Mods"] = ",".join(active)
        f["DisabledMods"] = ",".join(x for x in ids(f.get("DisabledMods")) if x not in active)
        p["fields"] = f

    def adopt_files(self, p: dict) -> None:
        text = ini.read_text(self.gus(p))
        for key, name, section in (
                ("SessionName", "SessionName", "SessionSettings"), ("AdminPassword", "ServerAdminPassword", "ServerSettings"),
                ("RCONPort", "RCONPort", "ServerSettings"), ("MaxPlayers", "MaxPlayers", "/Script/Engine.GameSession"),
                ("Mods", "ActiveMods", "ServerSettings")):
            v = ini.get_key(text, name, section)
            if not v:
                continue
            if key in ("RCONPort", "MaxPlayers"):
                if v.isdigit():
                    p["fields"][key] = int(v)
            else:
                p["fields"][key] = v

    def editable_files(self, p: dict) -> list[dict]:
        return [{"id": "GameUserSettings.ini", "label": "GameUserSettings.ini", "path": str(self.gus(p)), "stopped": True},
                {"id": "Game.ini", "label": "Game.ini", "path": str(self.game_ini(p))}]

    # ---------- cycle de vie ----------
    def cluster_dir(self, p: dict) -> Path:
        return Path(p["fields"].get("ClusterDirOverride") or config.SERVERS_ROOT / "_cluster_ark")

    def start_spec(self, p: dict) -> StartSpec:
        if not self.is_installed(p):
            raise RuntimeError("ARK n'est pas installe : cliquez d'abord sur « Installer ».")
        f = p["fields"]
        program = self.bin_dir(p) / "AsaApiLoader.exe"
        if f.get("AsaApiDisabled") or not program.exists():
            program = self.bin_dir(p) / "ArkAscendedServer.exe"
        # le nom de session passe par le .ini : ses espaces et accents cassent la ligne de commande
        args = [f"{f['MapName']}?listen?Port={f['Port']}?RCONEnabled=True?RCONPort={f['RCONPort']}", f"-port={f['Port']}"]
        if f.get("QueryPort"):
            args.append(f"-queryport={f['QueryPort']}")
        if f.get("MaxPlayers"):
            args.append(f"-WinLiveMaxPlayers={f['MaxPlayers']}")
        if f.get("Mods"):
            args.append(f"-mods={f['Mods']}")
        if f.get("ClusterId"):
            args += [f"-clusterid={f['ClusterId']}", f"-ClusterDirOverride={proton.win_path(self.cluster_dir(p))}"]
        if f.get("Culture"):
            args.append(f"-culture={f['Culture']}")
        args += ["-ServerPlatform=ALL", "-NoTransferFromFiltering", "-servergamelog", *split_args(f.get("ExtraArgs"))]
        return proton.spec(p, program, args, config.LOGS_DIR / f"{p['name']}.console.log")

    def before_start(self, p: dict) -> None:
        f = p["fields"]
        s = "ServerSettings"
        changes = [(s, "ServerAdminPassword", f["AdminPassword"]), (s, "RCONEnabled", "True"), (s, "RCONPort", f["RCONPort"]),
                   (s, "ActiveMods", f.get("Mods", "")), (s, "LogChatMessages", "True"), (s, "ChatLogFlushIntervalSeconds", "5"),
                   ("SessionSettings", "SessionName", f.get("SessionName") or p["name"])]
        if f.get("MaxPlayers"):
            changes.append(("/Script/Engine.GameSession", "MaxPlayers", f["MaxPlayers"]))
        ini.update(self.gus(p), changes)
        remember_live(p, "RCONPort", "AdminPassword")
        proton.prefix(p).mkdir(parents=True, exist_ok=True)
        if f.get("ClusterId"):
            self.cluster_dir(p).mkdir(parents=True, exist_ok=True)
        # livre par erreur avec le jeu, il fait planter le serveur sous Proton
        (self.bin_dir(p) / "steamclient64.dll").unlink(missing_ok=True)

    def command(self, p: dict, cmd: str, timeout: float = 10) -> str:
        return net.source_rcon("127.0.0.1", int(live(p, "RCONPort")), str(live(p, "AdminPassword")), cmd, timeout)

    def stop_graceful(self, p: dict, log) -> bool:
        try:
            self.save_world(p)
            log("Monde sauvegarde.")
            time.sleep(2)
        except Exception as e:  # noqa: BLE001 - DoExit sauvegarde aussi
            log(f"SaveWorld sans reponse : {e}")
        self.command(p, "DoExit")
        return True

    def is_ready(self, p: dict) -> bool:
        try:
            self.command(p, "ListPlayers", 1.5)  # jamais GetChat ici : il vide le tampon du chat
            return True
        except Exception:  # noqa: BLE001
            return False

    def save_world(self, p: dict) -> None:
        self.command(p, "SaveWorld", 60)

    # ---------- joueurs ----------
    def players(self, p: dict) -> list[dict]:
        return [{"id": m.group(2), "name": m.group(1).strip()}
                for m in re.finditer(r"(?m)^\s*\d+\.\s*(.+?),\s*([0-9a-fA-F]+)\s*$", self.command(p, "ListPlayers", 3))]

    def player_count(self, p: dict) -> int | None:
        return len(self.players(p))

    def kick(self, p: dict, player_id: str, reason: str) -> None:
        self.command(p, f"KickPlayer {check_id(player_id)}")

    def ban(self, p: dict, player_id: str, reason: str) -> None:
        self.command(p, f"BanPlayer {check_id(player_id)}")

    def unban(self, p: dict, player_id: str) -> None:
        self.command(p, f"UnbanPlayer {check_id(player_id)}")

    def banlist(self, p: dict) -> list[dict]:
        for f in (self.saved(p) / "BanList.txt", Path(p["server_dir"]) / "BanList.txt", self.bin_dir(p) / "BanList.txt"):
            if f.exists():
                return [{"id": x.strip().strip('"'), "name": "", "reason": ""} for x in ini.read_text(f).splitlines() if x.strip()]
        return []

    def say(self, p: dict, message: str) -> None:
        self.command(p, "ServerChat " + ini.clean(message))

    def chat(self, p: dict) -> list[dict]:
        logs = sorted((self.saved(p) / "Logs").glob("ServerGame*.log"), key=lambda f: f.stat().st_mtime)
        out = []
        for line in config.tail(logs[-1], 3000) if logs else []:
            m = re.match(r"^(?:\[[^\]]*\]\[[^\]]*\])?(\d{4}\.\d\d\.\d\d_\d\d\.\d\d\.\d\d):\s+([^:]+):\s*(.+)$", line)
            if not m or "[UniqueNetId:" in line or re.match(r"(World Save Complete|Saving world|Server received)", m.group(2)):
                continue
            if re.match(r"(joined this ARK!|left this ARK!|was killed!|Server received)", m.group(3)):
                continue
            out.append({"time": m.group(1).replace("_", " "), "player": m.group(2).strip(), "message": m.group(3)})
        return out[-200:]

    # ---------- sauvegardes ----------
    def world_files(self, p: dict) -> list[Path]:
        name = p["fields"].get("MapName") or ""
        for d in (self.saved(p) / "SavedArks" / name, self.saved(p) / "SavedArks"):
            if (d / f"{name}.ark").exists():
                players = [x for e in ("arkprofile", "arktribe", "arktributetribe") for x in sorted(d.glob(f"*.{e}"))]
                return [d / f"{name}.ark", *players]
        return []

    def backup_sources(self, p: dict) -> list[Path]:
        return self.world_files(p)

    # ---------- AsaApi et plugins ----------
    def plugins_dir(self, p: dict) -> Path:
        return self.bin_dir(p) / "ArkApi/Plugins"

    def api_status(self, p: dict) -> dict:
        return {"installed": (self.bin_dir(p) / "AsaApiLoader.exe").exists(), "enabled": not p["fields"].get("AsaApiDisabled"),
                "version": ini.read_text(self.bin_dir(p) / "GdSAsaApiVersion.txt").strip() or None}

    def install_api(self, p: dict, log) -> str:
        rel = net.http_json("https://api.github.com/repos/ArkServerApi/AsaApi/releases/latest")
        asset = next((a for a in rel.get("assets", []) if a["name"].endswith(".zip")), None)
        if not asset:
            raise RuntimeError("Aucune archive dans la derniere version d'AsaApi.")
        st = self.api_status(p)
        if st["installed"] and st["version"] == rel["tag_name"]:
            return f"AsaApi deja a jour ({rel['tag_name']})."
        log(f"Telechargement d'AsaApi {rel['tag_name']}...")
        with tempfile.TemporaryDirectory() as tmp:
            net.download(asset["browser_download_url"], Path(tmp) / "a.zip")
            _safe_extract_zip(Path(tmp) / "a.zip", Path(tmp) / "x")
            _copy_tree_preserving(Path(tmp) / "x", self.bin_dir(p))
        ini.write_text(self.bin_dir(p) / "GdSAsaApiVersion.txt", rel["tag_name"])
        return f"AsaApi {rel['tag_name']} installe."

    def install_plugin(self, p: dict, filename: str, data: bytes) -> str:
        if not self.api_status(p)["installed"]:
            raise RuntimeError("Installez d'abord AsaApi sur ce serveur.")
        if not filename.lower().endswith(".zip"):
            raise ValueError("Un plugin ARK doit etre un fichier .zip.")
        with tempfile.TemporaryDirectory() as tmp:
            zpath, extract = Path(tmp) / "p.zip", Path(tmp) / "x"
            zpath.write_bytes(data)
            _safe_extract_zip(zpath, extract)
            top = list(extract.iterdir())
            single = len(top) == 1 and top[0].is_dir()
            name = plugin_name(top[0].name if single else Path(filename).stem)
            _copy_tree_preserving(top[0] if single else extract, self.plugins_dir(p) / name)
        return name

    def list_plugins(self, p: dict) -> list[dict]:
        d = self.plugins_dir(p)
        if not d.exists():
            return []
        return [{"name": x.name, "config": (x / "config.json").exists()} for x in sorted(d.iterdir()) if x.is_dir()]

    def plugin_config(self, p: dict, name: str) -> Path:
        return self.plugins_dir(p) / plugin_name(name) / "config.json"

    # ---------- assistant Game.ini ----------
    def setting_file(self, p: dict, body: dict) -> Path:
        return self.gus(p) if body.get("op") == "setting" and body.get("file") == "GameUserSettings" else self.game_ini(p)

    def apply_setting(self, p: dict, body: dict) -> str:
        op, value, cls = body.get("op"), str(body.get("value", "")).strip(), str(body.get("class", ""))
        path, section = self.setting_file(p, body), MODE
        if op == "stack":
            if not re.fullmatch(r"PrimalItem\w+_C", cls) or not value.isdigit() or int(value) < 1:
                raise ValueError("Objet ou quantite invalide.")
            line = (f'ConfigOverrideItemMaxQuantity=(ItemClassString="{cls}",'
                    f'Quantity=(MaxItemQuantity={int(value)},bIgnoreMultiplier=True))')
            pattern = rf'^\s*ConfigOverrideItemMaxQuantity=\(ItemClassString="{cls}"'
        elif op == "stat":
            index = int(body.get("index", -1))
            if cls not in STAT_PREFIXES or not 0 <= index <= 11:
                raise ValueError("Statistique invalide.")
            line = f"{cls}[{index}]={float(value.replace(',', '.')):g}"
            pattern = rf"^\s*{cls}\[{index}\]\s*="
        elif op in ("engram_hide", "engram_show"):
            if not re.fullmatch(r"EngramEntry_\w+_C", cls):
                raise ValueError("Engramme invalide.")
            line = f'OverrideNamedEngramEntries=(EngramClassName="{cls}",EngramHidden=True)'
            pattern = rf'^\s*OverrideNamedEngramEntries=\(EngramClassName="{cls}"'
        elif op == "setting":
            section = str(body.get("section", ""))
            if not re.fullmatch(r"\w+", cls) or not re.fullmatch(r"[\w/. ]+", section) or value == "":
                raise ValueError("Reglage invalide.")
            line, pattern = f"{cls}={ini.clean(value)}", rf"^\s*{cls}\s*="
        else:
            raise ValueError("Operation inconnue.")
        text = ini.read_text(path)
        if op == "engram_show":
            new = "\n".join(x for x in text.splitlines() if not re.match(pattern, x)) + "\n"
        else:
            new = ini.set_line(text, section, line, pattern)
        if path.exists():
            shutil.copyfile(path, path.with_name(path.name + ".bak"))
        ini.write_text(path, new)
        return f"Enregistre dans {path.name}."

    def extra_info(self, p: dict) -> dict:
        version = None
        try:
            with open(self.log_path(p), encoding="utf-8", errors="replace") as f:
                for _, line in zip(range(400), f):
                    m = re.search(r"ARK Version:\s*([\d.]+)", line)
                    if m:
                        version = m.group(1)
                        break
        except OSError:
            pass
        return {"api": self.api_status(p), "game_version": version}
