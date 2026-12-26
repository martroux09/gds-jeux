"""Adaptateur Farming Simulator 25 - EXPERIMENTAL sur Linux.

GIANTS ne publie AUCUN serveur dedie Linux : dedicatedServer.exe (Windows) tourne ici sous
Wine, dans un prefixe Wine propre a chaque profil (<dossier>/wine), avec un ecran virtuel
(xvfb-run) parce que le jeu lance en mode serveur a quand meme besoin d'un affichage.

Comme dans GDS Jeux (adaptateur FarmingSimulator25, lui aussi marque "jamais teste contre un
vrai serveur"), ces points restent A VERIFIER au premier vrai lancement :
  - structure exacte de dedicatedServer.xml (on ne modifie que les balises trouvees) ;
  - flux XML de statistiques (joueurs) ;
  - le jeu se pilote surtout depuis SON panneau web (port WebPort) : demarrer la partie,
    choisir la carte, les mods actifs... GDS Jeux lance/arrete le serveur, sauvegarde les
    parties et gere le dossier mods, mais ne remplace pas ce panneau.
Licence : le telechargement exige un compte Steam qui possede le jeu (pas d'anonyme).
"""
from __future__ import annotations

import getpass
import re
import shutil
import xml.etree.ElementTree as ET
from pathlib import Path

from .. import net
from ..process import StartSpec
from .base import GameAdapter, next_free_port_block


class FS25Adapter(GameAdapter):
    id = "fs25"
    display_name = "Farming Simulator 25"
    steam_app_id = "2300320"
    needs_steam_login = True
    windows_platform = True
    experimental = True
    create_hint = "Pas de serveur Linux officiel : tourne sous Wine (experimental). Demande un compte Steam qui possede le jeu."
    features = {"players": True, "bans": False, "console": False, "mods": True, "broadcast": False}

    fields = [
        {"key": "SteamUsername", "label": "Compte Steam proprietaire du jeu", "type": "string", "group": "General",
         "help": "Nom du compte seulement - jamais le mot de passe. Connexion une premiere fois dans un terminal (voir Tableau de bord)."},
        {"key": "WebPort", "label": "Port du panneau web Farming", "type": "int", "group": "Reseau"},
        {"key": "WebAdminUser", "label": "Utilisateur du panneau web", "type": "string", "group": "General"},
        {"key": "WebAdminPassword", "label": "Mot de passe du panneau web", "type": "password", "group": "General"},
        {"key": "SavegameIndex", "label": "Emplacement de sauvegarde actif (1-20)", "type": "int", "group": "General",
         "help": "Le dossier savegameN sauvegarde par GdS."},
        {"key": "StatsCode", "label": "Code du flux de statistiques (optionnel)", "type": "string", "group": "Avance",
         "help": "Visible dans le panneau web Farming (Parametres). Sert a afficher les joueurs connectes."},
    ]

    def default_fields(self, name: str, used_ports: set[int]) -> dict:
        import secrets
        return {
            "SteamUsername": "",
            "WebPort": next_free_port_block(8080, used_ports, count=1, step=1),
            "WebAdminUser": "admin",
            "WebAdminPassword": secrets.token_urlsafe(12),
            "SavegameIndex": 1,
            "StatsCode": "",
        }

    # ---------- chemins ----------
    def install_dir(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "jeu"

    def prefix(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "wine"

    def exe(self, p: dict) -> Path:
        return self.install_dir(p) / "dedicatedServer.exe"

    def xml_path(self, p: dict) -> Path:
        return self.install_dir(p) / "dedicatedServer.xml"

    def profile_dir(self, p: dict) -> Path:
        return (self.prefix(p) / "drive_c" / "users" / getpass.getuser() / "Documents" / "My Games"
                / "FarmingSimulator2025")

    def mods_dir(self, p: dict) -> Path:
        return self.profile_dir(p) / "mods"

    def is_installed(self, p: dict) -> bool:
        return self.exe(p).exists()

    # ---------- configuration ----------
    def write_fields(self, p: dict, values: dict) -> None:
        # validation sur une copie : une valeur refusee ne doit jamais rester appliquee
        trial = {"fields": dict(p["fields"])}
        super().write_fields(trial, values)
        idx = trial["fields"].get("SavegameIndex")
        if idx not in ("", None) and not (1 <= int(idx) <= 20):
            raise ValueError("L'emplacement de sauvegarde doit etre entre 1 et 20.")
        port = trial["fields"].get("WebPort")
        if port not in ("", None) and not (1024 <= int(port) <= 65535):
            raise ValueError("Port du panneau web invalide (1024-65535).")
        p["fields"] = trial["fields"]
        self.sync_xml(p)

    def sync_xml(self, p: dict) -> None:
        """Ne modifie QUE les balises deja presentes (structure non verifiee : on n'invente rien)."""
        path = self.xml_path(p)
        if not path.exists():
            return
        try:
            tree = ET.parse(path)
        except ET.ParseError:
            return
        root = tree.getroot()
        f = p["fields"]
        changed = False
        web = root.find("webserver")
        if web is not None and f.get("WebPort"):
            web.set("port", str(f["WebPort"]))
            changed = True
        admin = root.find("initial_admin")
        if admin is not None:
            for tag, key in (("username", "WebAdminUser"), ("passphrase", "WebAdminPassword")):
                el = admin.find(tag)
                if el is not None and f.get(key):
                    el.text = str(f[key])
                    changed = True
        if changed:
            shutil.copyfile(path, path.with_suffix(".xml.bak"))
            tree.write(path, encoding="utf-8", xml_declaration=True)

    def editable_files(self, p: dict) -> list[dict]:
        return [{"id": "dedicatedServer.xml", "label": "dedicatedServer.xml", "path": str(self.xml_path(p))}]

    # ---------- cycle de vie ----------
    def start_spec(self, p: dict) -> StartSpec:
        if not self.is_installed(p):
            raise RuntimeError("Farming Simulator 25 n'est pas installe : cliquez d'abord sur « Installer ».")
        for tool in ("wine", "xvfb-run"):
            if not shutil.which(tool):
                raise RuntimeError(f"« {tool} » est introuvable : relancez install.sh avec l'option --farming.")
        env = {"WINEPREFIX": str(self.prefix(p)), "WINEARCH": "win64", "WINEDEBUG": "-all"}
        return StartSpec(exe=shutil.which("xvfb-run") or "xvfb-run",
                         args=["-a", "wine", str(self.exe(p))],
                         cwd=str(self.install_dir(p)), env=env,
                         log_path=str(self.log_path(p)))

    def before_start(self, p: dict) -> None:
        self.prefix(p).mkdir(parents=True, exist_ok=True)
        self.sync_xml(p)

    def _web(self, p: dict) -> str | None:
        port = p["fields"].get("WebPort")
        return f"http://127.0.0.1:{int(port)}" if port else None

    def is_ready(self, p: dict) -> bool:
        base = self._web(p)
        if not base:
            return True
        try:
            net.http_get(base + "/", timeout=3)
            return True
        except Exception as e:  # noqa: BLE001
            # une page de connexion qui repond 401/403 = serveur web vivant
            return getattr(e, "code", None) in (401, 403)

    def _stats(self, p: dict):
        base, code = self._web(p), p["fields"].get("StatsCode")
        if not base or not code:
            return None
        try:
            raw = net.http_get(f"{base}/feed/dedicated-server-stats.xml?code={code}", timeout=3)
            return ET.fromstring(raw)
        except Exception:  # noqa: BLE001
            return None

    def player_count(self, p: dict) -> int | None:
        root = self._stats(p)
        if root is None:
            return None
        slots = root.find(".//Slots")
        if slots is not None and slots.get("numUsed", "").isdigit():
            return int(slots.get("numUsed"))
        return len([pl for pl in root.iter("Player") if pl.get("isUsed") == "true"])

    def players(self, p: dict) -> list[dict]:
        root = self._stats(p)
        if root is None:
            from .base import NotSupported
            raise NotSupported("Renseignez le « Code du flux de statistiques » dans Configuration pour voir les joueurs.")
        out = []
        for pl in root.iter("Player"):
            if pl.get("isUsed") != "true":
                continue
            name = (pl.text or "").strip()
            out.append({"id": name, "name": name, "connected_seconds": int(pl.get("uptime", "0") or 0) * 60})
        return out

    # ---------- sauvegardes ----------
    def backup_sources(self, p: dict) -> list[Path]:
        idx = int(p["fields"].get("SavegameIndex") or 1)
        return [self.profile_dir(p) / f"savegame{idx}"]

    def list_mods(self, p: dict) -> list[dict]:
        d = self.mods_dir(p)
        if not d.exists():
            return []
        return [{"name": f.name, "size_kb": round(f.stat().st_size / 1024, 1), "modified": f.stat().st_mtime}
                for f in sorted(d.glob("*.zip"))]

    def add_mod(self, p: dict, filename: str, data: bytes) -> str:
        fn = Path(filename).name
        if not re.fullmatch(r"[A-Za-z0-9_.\- ]+\.zip", fn):
            raise ValueError("Un mod Farming doit etre un fichier .zip (sans caracteres speciaux).")
        self.mods_dir(p).mkdir(parents=True, exist_ok=True)
        (self.mods_dir(p) / fn).write_bytes(data)
        return fn

    def delete_mod(self, p: dict, filename: str) -> None:
        fn = Path(filename).name
        f = self.mods_dir(p) / fn
        if not fn.endswith(".zip") or not f.exists():
            raise FileNotFoundError("Mod introuvable.")
        f.unlink()

    def extra_info(self, p: dict) -> dict:
        from .. import steam
        return {
            "web_port": p["fields"].get("WebPort"),
            "wine": bool(shutil.which("wine")),
            "xvfb": bool(shutil.which("xvfb-run")),
            "steam_login_cmd": f"{steam.steamcmd_path()} +login {p['fields'].get('SteamUsername') or 'VOTRE_COMPTE'} +quit",
        }
