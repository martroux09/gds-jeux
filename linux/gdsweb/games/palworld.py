"""Adaptateur Palworld (serveur dedie Linux natif, SteamCMD anonyme, app 2394010).

Pilote par l'API REST officielle du serveur, comme GDS Jeux. PalDefender (anti-triche) n'existe
que pour Windows : les alertes triche/degats de GDS Jeux n'ont pas d'equivalent ici.
"""
from __future__ import annotations

import base64
import json
import re
import shutil
import urllib.request
from pathlib import Path

from .. import config, ini
from ..process import StartSpec
from .base import GameAdapter, gen_password, live, next_free_port_block, remember_live, split_args
from .gds_fields import PALWORLD

SECTION = "/Script/Pal.PalGameWorldSettings"
QUOTED = {"ServerName", "ServerDescription", "AdminPassword", "ServerPassword", "PublicIP", "Region", "BanListURL"}
LOCAL_KEYS = {"QueryPort", "PublicLobby", "ExtraArgs"}  # reglages de lancement, pas du .ini


def parse_options(text: str) -> dict[str, str]:
    """OptionSettings=(Cle=Valeur,Cle="texte, avec virgule",Liste=(A,B)) -> {cle: valeur brute}."""
    m = re.search(r"(?m)^\s*OptionSettings=\((.*)\)\s*$", text)
    out: dict[str, str] = {}
    if not m:
        return out
    depth, quoted, cur, parts = 0, False, "", []
    for c in m.group(1):
        if c == '"':
            quoted = not quoted
        elif not quoted and c in "()":
            depth += 1 if c == "(" else -1
        if c == "," and not quoted and depth == 0:
            parts.append(cur)
            cur = ""
        else:
            cur += c
    for part in [*parts, cur]:
        k, sep, v = part.partition("=")
        if sep:
            out[k.strip()] = v.strip()
    return out


def format_options(opts: dict[str, str]) -> str:
    return "OptionSettings=(" + ",".join(f"{k}={v}" for k, v in opts.items()) + ")"


class PalworldAdapter(GameAdapter):
    id = "palworld"
    display_name = "Palworld"
    steam_app_id = "2394010"
    create_hint = "Serveur Linux natif. Les ports et le mot de passe admin sont remplis automatiquement."
    features = {"players": True, "bans": True, "console": True, "mods": False, "broadcast": True, "chat": True}
    console_help = "Commandes de l'API Palworld : info, metrics, settings, players, save, announce <message>."
    quick_commands = ["info", "metrics", "players", "settings", "save"]
    fields = [
        *PALWORLD,
        {"key": "PublicIP", "label": "IP publique (vide = automatique)", "type": "string", "group": "Reseau",
         "help": "Peut etre tenue a jour automatiquement : onglet Parametres."},
        {"key": "PublicLobby", "label": "Afficher dans la liste communautaire (-publiclobby)", "type": "bool", "group": "Reseau"},
        {"key": "ExtraArgs", "label": "Arguments de lancement supplementaires (un par ligne)", "type": "text", "group": "Avance"},
    ]

    def default_fields(self, name: str, used_ports: set[int]) -> dict:
        port = next_free_port_block(8211, used_ports, count=4)
        f = {x["key"]: "" for x in self.fields}
        f.update({
            "ServerName": name, "AdminPassword": gen_password(), "PublicPort": port, "RESTAPIPort": port + 1,
            "RCONPort": port + 2, "QueryPort": port + 3, "RESTAPIEnabled": True, "RCONEnabled": False,
            "ServerPlayerMaxNum": 32, "bIsPvP": False, "bEnablePlayerToPlayerDamage": False,
            "bEnableFriendlyFire": False, "bHardcore": False, "bAllowClientMod": True, "PublicLobby": False,
            "ExtraArgs": "-useperfthreads\n-NoAsyncLoadingThread\n-UseMultithreadForDS",
        })
        return f

    # ---------- chemins ----------
    def exe(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "PalServer.sh"

    def ini_path(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "Pal/Saved/Config/LinuxServer/PalWorldSettings.ini"

    def is_installed(self, p: dict) -> bool:
        return self.exe(p).exists()

    def log_path(self, p: dict) -> Path:
        return config.LOGS_DIR / f"{p['name']}.console.log"

    # ---------- configuration ----------
    def _options(self, p: dict) -> dict[str, str]:
        opts = parse_options(ini.read_text(self.ini_path(p)))
        return opts or parse_options(ini.read_text(Path(p["server_dir"]) / "DefaultPalWorldSettings.ini"))

    def _from_options(self, opts: dict[str, str]) -> dict:
        out = {}
        for f in self.fields:
            if f["key"] in LOCAL_KEYS or f["key"] not in opts:
                continue
            raw = opts[f["key"]].strip('"')
            try:
                if f["type"] == "bool":
                    out[f["key"]] = raw.lower() == "true"
                elif f["type"] == "int" and raw:
                    out[f["key"]] = int(float(raw))
                elif f["type"] == "float" and raw:
                    out[f["key"]] = float(raw)
                else:
                    out[f["key"]] = raw
            except ValueError:
                continue
        return out

    def read_fields(self, p: dict) -> dict:
        current = self._from_options(self._options(p))
        return {k: (current.get(k, "") if v == "" else v) for k, v in super().read_fields(p).items()}

    def adopt_files(self, p: dict) -> None:
        p["fields"].update(self._from_options(parse_options(ini.read_text(self.ini_path(p)))))

    def write_fields(self, p: dict, values: dict) -> None:
        trial = {"fields": dict(p["fields"])}
        super().write_fields(trial, values)
        f = trial["fields"]
        if not f.get("AdminPassword"):
            raise ValueError("Le mot de passe admin est obligatoire : le panneau s'en sert pour piloter le serveur.")
        if not f.get("RESTAPIEnabled") or not f.get("RESTAPIPort"):
            raise ValueError("L'API REST doit rester activee : le panneau s'en sert pour piloter le serveur.")
        if not f.get("PublicPort") or not f.get("QueryPort"):
            raise ValueError("Le port public et le port de requete sont obligatoires.")
        p["fields"] = f

    def sync_ini(self, p: dict) -> None:
        opts = self._options(p)
        for f in self.fields:
            k, v = f["key"], p["fields"].get(f["key"], "")
            if k in LOCAL_KEYS or (v == "" and k not in QUOTED):
                continue  # vide = garder la valeur du jeu
            if k in QUOTED or opts.get(k, "").startswith('"'):
                opts[k] = '"' + ini.clean(v).replace('"', "'") + '"'
            else:
                opts[k] = str(v)
        path = self.ini_path(p)
        text = ini.read_text(path)
        new = ini.set_line(text, SECTION, format_options(opts), r"^\s*OptionSettings=")
        if new != text:
            ini.write_text(path, new)

    def editable_files(self, p: dict) -> list[dict]:
        return [{"id": "PalWorldSettings.ini", "label": "PalWorldSettings.ini", "path": str(self.ini_path(p)),
                 "stopped": True}]

    # ---------- cycle de vie ----------
    def start_spec(self, p: dict) -> StartSpec:
        if not self.is_installed(p):
            raise RuntimeError("Palworld n'est pas installe : cliquez d'abord sur « Installer ».")
        f = p["fields"]
        args = [f"-port={f['PublicPort']}", f"-queryport={f['QueryPort']}"]
        if f.get("ServerPlayerMaxNum"):
            args.append(f"-players={f['ServerPlayerMaxNum']}")
        if f.get("PublicLobby"):
            args.append("-publiclobby")
        return StartSpec(exe=str(self.exe(p)), args=args + split_args(f.get("ExtraArgs")), cwd=p["server_dir"],
                         log_path=str(self.log_path(p)))

    def before_start(self, p: dict) -> None:
        self.sync_ini(p)
        remember_live(p, "RESTAPIPort", "AdminPassword")
        # le serveur cherche la bibliotheque Steam a cet endroit precis
        src = config.STEAMCMD_DIR / "linux64" / "steamclient.so"
        dst = Path.home() / ".steam" / "sdk64" / "steamclient.so"
        if src.exists() and not dst.exists():
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src, dst)

    def _api(self, p: dict, endpoint: str, body: dict | None = None, timeout: float = 15):
        token = base64.b64encode(f"admin:{live(p, 'AdminPassword')}".encode()).decode()
        req = urllib.request.Request(
            f"http://127.0.0.1:{int(live(p, 'RESTAPIPort'))}/v1/api/{endpoint}",
            data=None if body is None else json.dumps(body).encode(), method="GET" if body is None else "POST",
            headers={"Authorization": f"Basic {token}", "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read().decode("utf-8", errors="replace")
        try:
            return json.loads(raw)
        except ValueError:
            return raw

    def stop_graceful(self, p: dict, log) -> bool:
        try:
            self.save_world(p)
            log("Monde sauvegarde.")
        except Exception as e:  # noqa: BLE001 - l'arret propre sauvegarde aussi
            log(f"Sauvegarde sans reponse : {e}")
        self._api(p, "shutdown", {"waittime": 5, "message": "Arret du serveur."})
        return True

    def is_ready(self, p: dict) -> bool:
        try:
            self._api(p, "info", timeout=2)
            return True
        except Exception:  # noqa: BLE001
            return False

    def save_world(self, p: dict) -> None:
        self._api(p, "save", {}, timeout=60)

    # ---------- joueurs ----------
    def players(self, p: dict) -> list[dict]:
        return [{"id": x.get("userId", ""), "name": x.get("name") or x.get("userId", ""), "level": x.get("level"),
                 "ping": round(x.get("ping") or 0), "address": x.get("ip", ""),
                 "location": f"{x.get('location_x') or 0:.0f}, {x.get('location_y') or 0:.0f}"}
                for x in self._api(p, "players", timeout=5).get("players", [])]

    def player_count(self, p: dict) -> int | None:
        return len(self._api(p, "players", timeout=3).get("players", []))

    def kick(self, p: dict, player_id: str, reason: str) -> None:
        self._api(p, "kick", {"userid": player_id, "message": reason or "Exclu par GdS"})

    def ban(self, p: dict, player_id: str, reason: str) -> None:
        self._api(p, "ban", {"userid": player_id, "message": reason or "Banni par GdS"})

    def unban(self, p: dict, player_id: str) -> None:
        self._api(p, "unban", {"userid": player_id})

    def banlist(self, p: dict) -> list[dict]:
        out = []
        for line in ini.read_text(Path(p["server_dir"]) / "Pal/Saved/SaveGames/banlist.txt").splitlines():
            name, _, pid = line.strip().rpartition(",")
            if pid:
                out.append({"id": pid.strip(), "name": name.strip(), "reason": ""})
        return out

    def say(self, p: dict, message: str) -> None:
        self._api(p, "announce", {"message": message})

    def chat(self, p: dict) -> list[dict]:
        out = []
        for line in config.tail(self.log_path(p), 2000):
            m = re.search(r"^(?:\[([^\]]*)\]\s*)?\[CHAT\]\s*<([^>]+)>\s*(.*)$", line)
            if m:
                out.append({"time": m.group(1) or "", "player": m.group(2), "message": m.group(3)})
        return out[-200:]

    def command(self, p: dict, cmd: str) -> str:
        word, _, rest = cmd.strip().partition(" ")
        if word in ("info", "metrics", "players", "settings"):
            r = self._api(p, word)
        elif word == "save":
            r = self._api(p, "save", {}, timeout=60) or "Monde sauvegarde."
        elif word == "announce" and rest:
            r = self._api(p, "announce", {"message": rest}) or "Message envoye."
        else:
            raise ValueError("Commande inconnue. " + self.console_help)
        return r if isinstance(r, str) else json.dumps(r, indent=2, ensure_ascii=False)

    # ---------- sauvegardes ----------
    def backup_sources(self, p: dict) -> list[Path]:
        saved = Path(p["server_dir"]) / "Pal/Saved"
        # un dossier par monde ; « backup » = copies internes du jeu, inutile de les archiver
        worlds = [x.parent for x in saved.glob("SaveGames/0/*/Level.sav")]
        if not worlds:
            return []
        out = [c for w in worlds for c in sorted(w.iterdir()) if c.name != "backup"]
        # ce fichier dit au serveur QUEL monde charger : sans lui, il en creerait un nouveau
        return [*out, saved / "Config/LinuxServer/GameUserSettings.ini"]
