"""Patron "adaptateur de jeu" - meme idee que $script:GameAdapters dans GDS Jeux : tout ce qui
est propre a un jeu vit ici, le reste de l'application (boutons, sauvegardes, minuteurs,
Discord) est commun a tous les jeux."""
from __future__ import annotations

import re
import secrets
import shlex
import string
from pathlib import Path
from typing import Any

from .. import store
from ..process import StartSpec


# champs qui contiennent un port (attribution automatique + detection des conflits)
PORT_KEYS = ("Port", "PublicPort", "QueryPort", "RCONPort", "RESTAPIPort", "WebPort", "AppPort")


class NotSupported(RuntimeError):
    pass


class GameAdapter:
    id = ""
    display_name = ""
    steam_app_id = ""
    needs_steam_login = False
    windows_platform = False
    uses_proton = False
    experimental = False
    create_hint = ""
    console_help = ""
    quick_commands: list[str] = []
    # fonctionnalites affichees dans l'interface
    features: dict[str, bool] = {}
    fields: list[dict[str, Any]] = []

    # --- creation ---
    def default_fields(self, name: str, used_ports: set[int]) -> dict:
        return {}

    # --- installation ---
    def install_dir(self, p: dict) -> Path:
        return Path(p["server_dir"])

    def is_installed(self, p: dict) -> bool:
        raise NotImplementedError

    def before_install(self, p: dict, log) -> None:
        pass

    def after_install(self, p: dict, log) -> None:
        pass

    # --- cycle de vie ---
    def start_spec(self, p: dict) -> StartSpec:
        raise NotImplementedError

    def before_start(self, p: dict) -> None:
        """Preparation juste avant le lancement (rotation du journal, fichiers de config)."""

    def stop_graceful(self, p: dict, log) -> bool:
        """Demande un arret propre. True si la demande a ete envoyee (on attend ensuite que le
        processus s'arrete de lui-meme), False si le jeu n'a aucun mecanisme pour ca."""
        return False

    def is_ready(self, p: dict) -> bool:
        return True

    def save_world(self, p: dict) -> None:
        pass

    # --- joueurs / console ---
    def players(self, p: dict) -> list[dict]:
        raise NotSupported("Liste des joueurs non disponible pour ce jeu.")

    def player_count(self, p: dict) -> int | None:
        return None

    def kick(self, p: dict, player_id: str, reason: str) -> None:
        raise NotSupported("Exclusion non disponible pour ce jeu.")

    def ban(self, p: dict, player_id: str, reason: str) -> None:
        raise NotSupported("Bannissement non disponible pour ce jeu.")

    def unban(self, p: dict, player_id: str) -> None:
        raise NotSupported("Debannissement non disponible pour ce jeu.")

    def banlist(self, p: dict) -> list[dict]:
        raise NotSupported("Liste des bannis non disponible pour ce jeu.")

    def say(self, p: dict, message: str) -> None:
        pass

    def chat(self, p: dict) -> list[dict]:
        """Derniers messages : [{time, player, message}], le plus recent en dernier."""
        raise NotSupported("Chat non disponible pour ce jeu.")

    def command(self, p: dict, cmd: str) -> str:
        raise NotSupported("Console distante non disponible pour ce jeu.")

    # --- configuration ---
    def read_fields(self, p: dict) -> dict:
        return {f["key"]: p["fields"].get(f["key"], "") for f in self.fields}

    def write_fields(self, p: dict, values: dict) -> None:
        """Valide + copie dans p['fields'] (le profil est enregistre par l'appelant) puis
        recopie dans les fichiers du jeu."""
        for f in self.fields:
            if f["key"] not in values:
                continue
            v = values[f["key"]]
            if f["type"] == "int":
                v = int(v) if str(v).strip() != "" else ""
            elif f["type"] == "float":
                v = float(str(v).replace(",", ".")) if str(v).strip() != "" else ""
            elif f["type"] == "bool":
                v = bool(v)
            elif f["type"] == "enum":
                v = str(v)
                if v and v not in f["options"]:
                    raise ValueError(f"Valeur invalide pour « {f['label']} ».")
            else:
                v = str(v)
            p["fields"][f["key"]] = v

    def editable_files(self, p: dict) -> list[dict]:
        """Fichiers de configuration bruts editables depuis l'interface : [{id,label,path}]."""
        return []

    def adopt_files(self, p: dict) -> None:
        """Recopie dans p['fields'] les reglages deja presents dans les fichiers du jeu (serveur
        existant ajoute au panneau, ou fichier modifie a la main). Le profil reste ainsi la seule
        reference : before_start peut le reecrire sans jamais perdre un reglage."""

    # --- sauvegardes ---
    def stage_backup(self, src: Path, tmp: Path) -> Path:
        """Permet d'archiver une copie coherente plutot que le fichier en cours d'utilisation."""
        return src

    def before_restore(self, p: dict) -> None:
        pass

    def backup_sources(self, p: dict) -> list[Path]:
        raise NotImplementedError

    def backup_excludes(self) -> set[str]:
        return {"logs"}

    # --- journaux ---
    def log_path(self, p: dict) -> Path:
        from .. import config
        return config.LOGS_DIR / f"{p['name']}.log"

    # --- liens / infos dashboard ---
    def extra_info(self, p: dict) -> dict:
        return {}


def gen_password(n: int = 20) -> str:
    return "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(n))


def split_args(text) -> list[str]:
    out: list[str] = []
    for line in str(text or "").splitlines():
        try:
            out += shlex.split(line)
        except ValueError:
            out += line.split()
    return out


def check_id(player_id: str) -> str:
    if not re.fullmatch(r"[A-Za-z0-9_-]{3,64}", str(player_id)):
        raise ValueError("Identifiant de joueur invalide.")
    return player_id


def remember_live(p: dict, *keys: str) -> None:
    """Port et mot de passe avec lesquels le serveur DEMARRE : changer la configuration pendant
    qu'il tourne ne doit pas empecher de lui parler (sinon l'arret propre deviendrait un arret force)."""
    store.update_state(p["name"], live={k: p["fields"].get(k) for k in keys})


def live(p: dict, key: str):
    value = (store.get_state(p["name"]).get("live") or {}).get(key)
    return value if value not in (None, "") else p["fields"].get(key)


def next_free_port_block(base: int, used: set[int], count: int = 3, step: int = 10) -> int:
    port = base
    while any((port + i) in used for i in range(count)):
        port += step
    return port
