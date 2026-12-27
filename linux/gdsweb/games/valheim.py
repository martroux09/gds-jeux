"""Adaptateur Valheim (serveur dedie Linux natif, SteamCMD anonyme, app 896660).

Meme regles que GDS Jeux sous Windows (adaptateur Valheim de GdSJeuxCore.psm1), d'apres le guide
officiel « A Guide to Dedicated Servers » (valheimgame.com) et start_server.sh livre avec le jeu :
  - lancement : valheim_server.x86_64 -name -port -world -password -public -savedir ... avec
    LD_LIBRARY_PATH=./linux64 et SteamAppId=892970 ;
  - le jeu prend le port choisi ET le suivant (requete Steam) ;
  - mot de passe : 5 caracteres minimum, jamais contenu dans le nom du serveur ;
  - arret propre : Ctrl+C (SIGINT), le monde est sauvegarde avant de quitter. Pas de RCON ni
    d'API : pas de liste de joueurs, pas d'annonce en jeu ;
  - bannis/admins : bannedlist.txt, adminlist.txt, permittedlist.txt dans le dossier -savedir.
"""
from __future__ import annotations

import re
import signal
import socket
from pathlib import Path

from .. import config, ini, net, process
from ..process import StartSpec
from .base import GameAdapter, gen_password, next_free_port_block, split_args

PRESETS = ["Normal", "Casual", "Easy", "Hard", "Hardcore", "Immersive", "Hammer"]
LISTS = ("adminlist.txt", "bannedlist.txt", "permittedlist.txt")

FIELDS = [
    {"key": "ServerName", "label": "Nom du serveur (liste des serveurs)", "type": "string", "group": "General",
     "help": "Nom affiche dans la liste des serveurs Valheim (-name)."},
    {"key": "WorldName", "label": "Nom du monde", "type": "string", "group": "General",
     "help": "Monde a charger (-world). Un nom qui n'existe pas encore cree un NOUVEAU monde au prochain demarrage : "
             "ne pas le changer sur un serveur existant sans le vouloir."},
    {"key": "ServerPassword", "label": "Mot de passe du serveur", "type": "password", "group": "General",
     "help": "Mot de passe demande aux joueurs (-password) : 5 caracteres minimum, et il ne doit pas faire partie du "
             "nom du serveur, sinon Valheim refuse de demarrer."},
    {"key": "Public", "label": "Visible dans la liste publique", "type": "bool", "group": "General",
     "help": "Coche : le serveur apparait dans la liste des serveurs de la communaute (-public 1). Decoche : on le "
             "rejoint seulement par son adresse IP."},
    {"key": "Port", "label": "Port de jeu (UDP, utilise aussi le port suivant)", "type": "int", "group": "Reseau",
     "help": "Port UDP du serveur (-port, 2456 par defaut). Valheim utilise aussi le port suivant (Port+1) pour la "
             "liste Steam : ouvre les deux dans le pare-feu et le routeur."},
    {"key": "Crossplay", "label": "Multiplateforme (Xbox / Game Pass)", "type": "bool", "group": "Reseau",
     "help": "Active le mode multiplateforme (-crossplay, service PlayFab) : les joueurs Xbox/Game Pass peuvent "
             "rejoindre et aucune redirection de port n'est necessaire. Le nombre de joueurs ne peut alors plus etre "
             "lu par GDS Jeux."},
    {"key": "Preset", "label": "Difficulte du monde (preset)", "type": "enum", "group": "Monde", "options": PRESETS,
     "help": "Preset officiel des modificateurs du monde (-preset). Normal = jeu de base."},
    {"key": "SaveInterval", "label": "Intervalle de sauvegarde du jeu (secondes)", "type": "int", "group": "Monde",
     "help": "Frequence a laquelle Valheim sauvegarde lui-meme le monde (-saveinterval, 1800 par defaut = 30 minutes)."},
    {"key": "Backups", "label": "Copies automatiques gardees par le jeu", "type": "int", "group": "Monde",
     "help": "Nombre de copies automatiques du monde gardees par Valheim lui-meme (-backups, 4 par defaut). "
             "Independant des sauvegardes de GDS Jeux."},
    {"key": "ExtraArgs", "label": "Arguments de lancement supplementaires (un par ligne)", "type": "text", "group": "Avance",
     "help": "Arguments ajoutes au lancement du serveur, un par ligne (ex. -modifier raids none)."},
]


def check(f: dict) -> None:
    """Regles du jeu verifiees avant d'enregistrer ou de lancer (message clair plutot qu'un serveur
    qui s'arrete tout seul)."""
    name, world, password = str(f.get("ServerName") or ""), str(f.get("WorldName") or ""), str(f.get("ServerPassword") or "")
    if not name.strip():
        raise ValueError("Valheim : le nom du serveur est obligatoire.")
    if not world.strip():
        raise ValueError("Valheim : le nom du monde est obligatoire.")
    if not re.fullmatch(r"[\w -]+", world):
        raise ValueError("Valheim : le nom du monde ne peut contenir que des lettres, des chiffres, des espaces, "
                         "des tirets ou des soulignes.")
    if len(password) < 5:
        raise ValueError("Valheim : le mot de passe du serveur doit contenir au moins 5 caracteres.")
    if password.lower() in name.lower():
        raise ValueError("Valheim : le mot de passe ne doit pas faire partie du nom du serveur (regle du jeu).")
    try:
        port = int(f.get("Port") or 0)
    except (TypeError, ValueError):
        port = 0
    if not 1 <= port <= 65534:
        raise ValueError("Valheim : port de jeu invalide (1 a 65534, le jeu utilise aussi le port suivant).")


def a2s_players(port: int, host: str = "127.0.0.1", timeout: float = 1.5) -> int | None:
    """Nombre de joueurs lu dans la reponse A2S_INFO (seule source pour Valheim)."""
    base = b"\xff\xff\xff\xffTSource Engine Query\x00"
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    try:
        packet = base
        for _ in range(2):
            s.sendto(packet, (host, int(port)))
            data, _addr = s.recvfrom(4096)
            if len(data) >= 9 and data[4] == 0x41:
                packet = base + data[5:9]
                continue
            return parse_a2s_players(data)
        return None
    except OSError:
        return None
    finally:
        s.close()


def parse_a2s_players(data: bytes) -> int | None:
    if len(data) < 6 or data[4] != 0x49:
        return None
    pos = 6
    for _ in range(4):  # nom, carte, dossier, jeu
        end = data.find(b"\x00", pos)
        if end < 0:
            return None
        pos = end + 1
    return data[pos + 2] if len(data) >= pos + 4 else None


class ValheimAdapter(GameAdapter):
    id = "valheim"
    display_name = "Valheim"
    steam_app_id = "896660"
    # installe, demarre, s'arrete et sauvegarde pour de vrai ; pas encore essaye avec un joueur
    experimental = True
    create_hint = "Serveur Linux natif et gratuit. Le mot de passe (5 caracteres minimum) est rempli automatiquement."
    features = {"bans": True}
    fields = FIELDS

    def default_fields(self, name: str, used_ports: set[int]) -> dict:
        port = next_free_port_block(2456, used_ports, count=2)
        return {"ServerName": name, "WorldName": name, "ServerPassword": gen_password(10), "Public": True,
                "Port": port, "QueryPort": port + 1, "Crossplay": False, "Preset": "Normal", "SaveInterval": 1800,
                "Backups": 4, "ExtraArgs": ""}

    # ---------- chemins ----------
    def exe(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "valheim_server.x86_64"

    def save_dir(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "saves"

    def world_files(self, p: dict) -> list[Path]:
        """Valheim 1.0 (vu a l'essai du 2026-12-27) : un dossier par monde, worlds_local/<Monde>/
        (_main.<N>.db2, .fwl2, .chunks, .ok et des *.chunk, N augmente a chaque sauvegarde).
        Ancien format : <Monde>.db + <Monde>.fwl a cote."""
        world = p["fields"].get("WorldName") or "Dedicated"
        d = self.save_dir(p) / "worlds_local"
        return [d / world, d / f"{world}.db", d / f"{world}.fwl"]

    def log_path(self, p: dict) -> Path:
        return config.LOGS_DIR / f"{p['name']}.console.log"

    def is_installed(self, p: dict) -> bool:
        return self.exe(p).exists()

    # ---------- configuration ----------
    def write_fields(self, p: dict, values: dict) -> None:
        trial = {"fields": dict(p["fields"])}
        super().write_fields(trial, values)
        f = trial["fields"]
        check(f)
        f["QueryPort"] = int(f["Port"]) + 1  # pas un reglage : sert a la detection des conflits de ports
        p["fields"] = f

    def editable_files(self, p: dict) -> list[dict]:
        return [{"id": n, "label": n, "path": str(self.save_dir(p) / n), "stopped": False} for n in LISTS]

    # ---------- cycle de vie ----------
    def start_spec(self, p: dict) -> StartSpec:
        if not self.is_installed(p):
            raise RuntimeError("Valheim n'est pas installe : cliquez d'abord sur « Installer ».")
        f = p["fields"]
        check(f)
        args = ["-nographics", "-batchmode", "-name", str(f["ServerName"]), "-port", str(f["Port"]),
                "-world", str(f["WorldName"]), "-password", str(f["ServerPassword"]),
                "-public", "1" if f.get("Public") else "0", "-savedir", str(self.save_dir(p))]
        if f.get("SaveInterval"):
            args += ["-saveinterval", str(f["SaveInterval"])]
        if str(f.get("Backups", "")) != "":
            args += ["-backups", str(f["Backups"])]
        if f.get("Preset") and f["Preset"] != "Normal":
            args += ["-preset", str(f["Preset"])]
        if f.get("Crossplay"):
            args.append("-crossplay")
        root = Path(p["server_dir"])
        env = {"LD_LIBRARY_PATH": f"{root / 'linux64'}", "SteamAppId": "892970"}
        return StartSpec(exe=str(self.exe(p)), args=args + split_args(f.get("ExtraArgs")), cwd=str(root),
                         env=env, log_path=str(self.log_path(p)))

    def stop_graceful(self, p: dict, log) -> bool:
        """Ctrl+C (SIGINT) = arret propre officiel : Valheim sauvegarde le monde puis quitte."""
        pids = process.processes_in(self.install_dir(p))
        if not pids:
            return False
        process.signal_pids(pids, signal.SIGINT)
        log("Ctrl+C envoye : Valheim sauvegarde le monde puis s'arrete.")
        return True

    def before_start(self, p: dict) -> None:
        self.save_dir(p).mkdir(parents=True, exist_ok=True)
        # le journal de la session precedente dirait « pret » trop tot
        log = self.log_path(p)
        if log.exists():
            log.replace(log.with_name(log.name + ".1"))

    def is_ready(self, p: dict) -> bool:
        """Vu a l'essai : un serveur prive (-public 0) ne repond pas a la requete Steam, meme
        pret. La ligne « Game server connected » du journal de la session fait foi."""
        if not p["fields"].get("Crossplay") and net.a2s_info(int(p["fields"]["Port"]) + 1):
            return True
        return any("Game server connected" in x for x in config.tail(self.log_path(p), 2000))

    def player_count(self, p: dict) -> int | None:
        if p["fields"].get("Crossplay"):
            return None
        return a2s_players(int(p["fields"]["Port"]) + 1)

    # ---------- bannis ----------
    def _list(self, p: dict, name: str) -> list[str]:
        return [x.strip() for x in ini.read_text(self.save_dir(p) / name).splitlines()
                if x.strip() and not x.strip().startswith("//")]

    def ban(self, p: dict, player_id: str, reason: str) -> None:
        player_id = str(player_id).strip()
        if not re.fullmatch(r"[A-Za-z0-9_]{3,64}", player_id):
            raise ValueError("Identifiant de joueur invalide.")
        ids = self._list(p, "bannedlist.txt")
        if player_id not in ids:
            ini.write_text(self.save_dir(p) / "bannedlist.txt", "\n".join([*ids, player_id]) + "\n")

    def unban(self, p: dict, player_id: str) -> None:
        ids = [x for x in self._list(p, "bannedlist.txt") if x != str(player_id).strip()]
        ini.write_text(self.save_dir(p) / "bannedlist.txt", "\n".join(ids) + ("\n" if ids else ""))

    def banlist(self, p: dict) -> list[dict]:
        return [{"id": x, "name": "", "reason": ""} for x in self._list(p, "bannedlist.txt")]

    # ---------- sauvegardes ----------
    def backup_sources(self, p: dict) -> list[Path]:
        return [x for x in self.world_files(p) if x.exists()]

    def before_restore(self, p: dict) -> None:
        """Le jeu charge la sauvegarde _main.<N> la plus recente : sans ce menage, un monde plus
        recent que la sauvegarde restauree resterait celui qui charge."""
        import shutil
        for x in self.world_files(p):
            if x.is_dir():
                shutil.rmtree(x)
            elif x.exists():
                x.unlink()
