"""Adaptateur Rust (serveur dedie Linux natif, SteamCMD anonyme, app 258550).

Port Linux de l'adaptateur Rust de GDS Jeux (GdSJeuxCore.psm1). Differences Linux :
  - executable ./RustDedicated (et non RustDedicated.exe) + LD_LIBRARY_PATH obligatoire ;
  - Oxide : c'est l'archive "Oxide.Rust-linux.zip" qu'il faut ici (l'inverse exact du bug
    GdS 2026-09-13 ou la version linux avait ete installee par erreur sur Windows).
"""
from __future__ import annotations

import json
import re
import secrets
import shutil
import string
import tempfile
import zipfile
from pathlib import Path

from .. import config, net
from ..process import StartSpec
from .base import GameAdapter, next_free_port_block


def _gen_password(n: int = 20) -> str:
    alphabet = string.ascii_letters + string.digits
    return "".join(secrets.choice(alphabet) for _ in range(n))


# ---------- server.cfg ("cle valeur", une commande par ligne) ----------

def cfg_get(path: Path, key: str) -> str | None:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    m = re.search(rf'(?m)^{re.escape(key)}\s+"?([^"\r\n]*)"?\s*$', text)
    return m.group(1) if m else None


def cfg_set(path: Path, key: str, value: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines() if path.exists() else []
    # une valeur multiligne casserait les commandes suivantes du fichier
    safe = re.sub(r"(\r\n|\r|\n)+", " | ", str(value)).replace('"', "'")
    new = f'{key} "{safe}"'
    for i, line in enumerate(lines):
        if re.match(rf"^{re.escape(key)}\s", line):
            lines[i] = new
            break
    else:
        lines.append(new)
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


class RustAdapter(GameAdapter):
    id = "rust"
    display_name = "Rust"
    steam_app_id = "258550"
    features = {"players": True, "bans": True, "console": True, "mods": True, "broadcast": True, "chat": True}
    create_hint = "Serveur Linux natif. Les ports, le mot de passe RCON et la carte sont remplis automatiquement."
    console_help = ("Commandes RCON envoyees directement au serveur Rust (ex. oxide.reload NomDuPlugin, "
                    "ownerid 7656... \"nom\", server.writecfg).")
    quick_commands = ["serverinfo", "status", "server.save", "oxide.version", "oxide.plugins", "global.playerlist"]

    fields = [
        {"key": "Identity", "label": "Identite du serveur", "type": "string", "group": "General",
         "help": "Nom du sous-dossier server/<identite>/ (sauvegarde, server.cfg). Le changer = demarrer un serveur vide a cote de l'ancien."},
        {"key": "ServerName", "label": "Nom du serveur (navigateur Steam)", "type": "string", "group": "General"},
        {"key": "Description", "label": "Description", "type": "text", "group": "General"},
        {"key": "ServerUrl", "label": "Page web du serveur", "type": "string", "group": "General"},
        {"key": "HeaderImage", "label": "Image de presentation (URL, 512x256)", "type": "string", "group": "General"},
        {"key": "RconPassword", "label": "Mot de passe RCON", "type": "password", "group": "General",
         "help": "Lettres et chiffres seulement (il passe dans l'adresse du WebSocket)."},
        {"key": "Port", "label": "Port de jeu (UDP)", "type": "int", "group": "Reseau"},
        {"key": "QueryPort", "label": "Port de requete Steam (UDP)", "type": "int", "group": "Reseau"},
        {"key": "RCONPort", "label": "Port RCON (TCP)", "type": "int", "group": "Reseau"},
        {"key": "AppPort", "label": "Port Rust+ (TCP, 0 = desactive)", "type": "int", "group": "Reseau"},
        {"key": "MaxPlayers", "label": "Joueurs max", "type": "int", "group": "Reseau"},
        {"key": "Seed", "label": "Seed de la carte", "type": "int", "group": "Carte",
         "help": "Changer le seed = nouvelle carte (wipe) au prochain demarrage."},
        {"key": "WorldSize", "label": "Taille de la carte (1000-6000)", "type": "int", "group": "Carte"},
        {"key": "LevelUrl", "label": "Carte personnalisee (URL .map, optionnel)", "type": "string", "group": "Carte"},
        {"key": "ExtraArgs", "label": "Arguments supplementaires (un par ligne)", "type": "text", "group": "Avance",
         "help": "Ex. : +server.pve true"},
    ]

    def default_fields(self, name: str, used_ports: set[int]) -> dict:
        port = next_free_port_block(28015, used_ports, count=3)
        return {
            "Identity": re.sub(r"[^a-z0-9_]", "_", name.lower()) or "serveur",
            "ServerName": name,
            "Description": "",
            "ServerUrl": "",
            "HeaderImage": "",
            "RconPassword": _gen_password(),
            "Port": port,
            "QueryPort": port + 1,
            "RCONPort": port + 2,
            "AppPort": 0,
            "MaxPlayers": 100,
            "Seed": secrets.randbelow(2_000_000_000),
            "WorldSize": 4000,
            "LevelUrl": "",
            "ExtraArgs": "",
        }

    # ---------- chemins ----------
    def exe(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "RustDedicated"

    def identity_dir(self, p: dict) -> Path:
        return Path(p["server_dir"]) / "server" / str(p["fields"].get("Identity") or "serveur")

    def server_cfg(self, p: dict) -> Path:
        return self.identity_dir(p) / "cfg" / "server.cfg"

    def users_cfg(self, p: dict) -> Path:
        return self.identity_dir(p) / "cfg" / "users.cfg"

    def log_path(self, p: dict) -> Path:
        return config.LOGS_DIR / f"{p['name']}.log"

    def is_installed(self, p: dict) -> bool:
        return self.exe(p).exists()

    # ---------- validation ----------
    @staticmethod
    def check_ports(f: dict) -> None:
        port, q, r = f.get("Port"), f.get("QueryPort"), f.get("RCONPort")
        if port and q and int(port) == int(q):
            raise ValueError("Le port de requete doit etre different du port de jeu.")
        if q and r and int(q) == int(r):
            raise ValueError("Le port de requete et le port RCON doivent etre differents.")
        pw = str(f.get("RconPassword") or "")
        if pw and not re.fullmatch(r"[A-Za-z0-9]+", pw):
            raise ValueError("Le mot de passe RCON ne doit contenir que des lettres et des chiffres.")
        ws = f.get("WorldSize")
        if ws and not (1000 <= int(ws) <= 6000):
            raise ValueError("La taille de carte doit etre entre 1000 et 6000.")

    def write_fields(self, p: dict, values: dict) -> None:
        trial = dict(p["fields"])
        tmp = {"fields": trial}
        super().write_fields(tmp, values)
        self.check_ports(trial)
        p["fields"] = trial
        self.sync_server_cfg(p, create=self.is_installed(p))

    def sync_server_cfg(self, p: dict, create: bool = True) -> None:
        """Ecrit les champs de presentation dans server.cfg (prioritaire sur la ligne de commande).
        Le premier vrai lancement GdS a montre que sans ca le serveur part en
        "My Untitled Rust Server"."""
        path = self.server_cfg(p)
        if not create and not path.exists():
            return
        f = p["fields"]
        if f.get("ServerName"):
            cfg_set(path, "server.hostname", f["ServerName"])
        cfg_set(path, "server.description", f.get("Description", ""))
        cfg_set(path, "server.url", f.get("ServerUrl", ""))
        cfg_set(path, "server.headerimage", f.get("HeaderImage", ""))
        if f.get("MaxPlayers"):
            cfg_set(path, "server.maxplayers", str(f["MaxPlayers"]))

    # ---------- cycle de vie ----------
    def start_spec(self, p: dict) -> StartSpec:
        f = p["fields"]
        self.check_ports(f)
        if not self.is_installed(p):
            raise RuntimeError("Rust n'est pas installe : cliquez d'abord sur « Installer ».")
        log = self.log_path(p)
        args = ["-batchmode", "-nographics", "-logfile", str(log),
                "+server.identity", str(f["Identity"])]
        for key, conv in (("Port", "+server.port"), ("QueryPort", "+server.queryport"),
                          ("RCONPort", "+rcon.port")):
            if f.get(key):
                args += [conv, str(f[key])]
        if f.get("RconPassword"):
            args += ["+rcon.password", str(f["RconPassword"])]
        args += ["+rcon.web", "1"]
        app_port = f.get("AppPort")
        args += ["+app.port", str(app_port if app_port else -1)]
        if f.get("LevelUrl"):
            args += ["+server.levelurl", str(f["LevelUrl"])]
        else:
            if f.get("Seed") not in (None, ""):
                args += ["+server.seed", str(f["Seed"])]
            if f.get("WorldSize"):
                args += ["+server.worldsize", str(f["WorldSize"])]
        if f.get("MaxPlayers"):
            args += ["+server.maxplayers", str(f["MaxPlayers"])]
        for line in str(f.get("ExtraArgs") or "").splitlines():
            line = line.strip()
            if line:
                args += _split_extra(line)
        d = Path(p["server_dir"])
        env = {"LD_LIBRARY_PATH": f"{d}/RustDedicated_Data/Plugins/x86_64:{d}/RustDedicated_Data/Plugins:{d}"}
        return StartSpec(exe=str(self.exe(p)), args=args, cwd=str(d), env=env,
                         log_path=str(config.LOGS_DIR / f"{p['name']}.console.log"))

    def before_start(self, p: dict) -> None:
        self.sync_server_cfg(p, create=True)
        log = self.log_path(p)
        log.parent.mkdir(parents=True, exist_ok=True)
        if log.exists():
            shutil.copyfile(log, log.with_name(f"{p['name']}.precedent.log"))
            log.write_text("", encoding="utf-8")

    def _rcon(self, p: dict, cmd: str, timeout: float = 4.0) -> str:
        f = p["fields"]
        if not f.get("RCONPort") or not f.get("RconPassword"):
            raise RuntimeError("Port ou mot de passe RCON non configure.")
        return net.rust_rcon("127.0.0.1", int(f["RCONPort"]), str(f["RconPassword"]), cmd, timeout)

    def stop_graceful(self, p: dict, log) -> bool:
        try:
            self._rcon(p, "server.save", timeout=30)
            log("Sauvegarde du monde demandee (server.save).")
        except Exception as e:  # noqa: BLE001
            log(f"server.save sans reponse : {e}")
        try:
            self._rcon(p, "quit", timeout=5)
            return True
        except Exception as e:  # noqa: BLE001
            # le serveur ferme souvent la connexion avant de repondre a "quit" : ce n'est pas
            # forcement un echec, l'appelant verifie de toute facon que le processus s'arrete
            log(f"quit : {e}")
            return True

    def is_ready(self, p: dict) -> bool:
        q = p["fields"].get("QueryPort")
        if q and net.a2s_info(int(q)):
            return True
        # repli RCON (vu en reel : A2S local muet alors que le serveur est sain)
        try:
            raw = self._rcon(p, "serverinfo", timeout=1.5)
            return bool(raw.strip())
        except Exception:  # noqa: BLE001
            return False

    def save_world(self, p: dict) -> None:
        self._rcon(p, "server.save", timeout=60)

    # ---------- joueurs ----------
    def player_count(self, p: dict) -> int | None:
        try:
            data = json.loads(self._rcon(p, "serverinfo", timeout=1.5))
            return int(data.get("Players", 0))
        except Exception:  # noqa: BLE001
            return None

    def server_info(self, p: dict) -> dict | None:
        try:
            return json.loads(self._rcon(p, "serverinfo", timeout=1.5))
        except Exception:  # noqa: BLE001
            return None

    def players(self, p: dict) -> list[dict]:
        raw = self._rcon(p, "playerlist")
        out = []
        try:
            for info in json.loads(raw) or []:
                out.append({
                    "id": str(info.get("SteamID", "")),
                    "name": info.get("DisplayName") or str(info.get("SteamID", "")),
                    "ping": info.get("Ping"),
                    "connected_seconds": info.get("ConnectedSeconds"),
                    "address": (info.get("Address") or "").split(":")[0],
                })
        except ValueError:
            for line in raw.splitlines():
                if line.strip():
                    out.append({"id": line.strip(), "name": line.strip()})
        return out

    def kick(self, p: dict, player_id: str, reason: str) -> None:
        _check_id(player_id)
        self._rcon(p, f'kick {player_id} "{_q(reason or "Exclu par GdS")}"')

    def ban(self, p: dict, player_id: str, reason: str) -> None:
        _check_id(player_id)
        self._rcon(p, f'banid {player_id} "banni" "{_q(reason or "Banni par GdS")}"')
        try:
            self._rcon(p, "server.writecfg")
        except Exception:  # noqa: BLE001
            pass

    def unban(self, p: dict, player_id: str) -> None:
        _check_id(player_id)
        self._rcon(p, f"unban {player_id}")
        try:
            self._rcon(p, "server.writecfg")
        except Exception:  # noqa: BLE001
            pass

    def banlist(self, p: dict) -> list[dict]:
        # Hors ligne on lit users.cfg directement ("banid <id> "<nom>" "<raison>"")
        out: list[dict] = []
        try:
            text = self.users_cfg(p).read_text(encoding="utf-8", errors="replace")
        except OSError:
            text = ""
        for m in re.finditer(r'(?m)^banid\s+(\d+)\s+"([^"]*)"\s+"([^"]*)"', text):
            out.append({"id": m.group(1), "name": m.group(2), "reason": m.group(3)})
        return out

    def say(self, p: dict, message: str) -> None:
        self._rcon(p, f'say "{_q(message)}"')

    def chat(self, p: dict) -> list[dict]:
        return [{"time": m.get("Time"), "player": m.get("Username", ""), "message": m.get("Message", "")}
                for m in json.loads(self._rcon(p, "chat.tail 100") or "[]")]

    def command(self, p: dict, cmd: str) -> str:
        return self._rcon(p, cmd, timeout=10)

    # ---------- fichiers ----------
    def editable_files(self, p: dict) -> list[dict]:
        return [
            {"id": "server.cfg", "label": "server.cfg (convars)", "path": str(self.server_cfg(p))},
            {"id": "users.cfg", "label": "users.cfg (admins / bannis)", "path": str(self.users_cfg(p))},
        ]

    def backup_sources(self, p: dict) -> list[Path]:
        d = Path(p["server_dir"])
        return [self.identity_dir(p), d / "oxide" / "config", d / "oxide" / "data"]

    def extra_info(self, p: dict) -> dict:
        return {"oxide": oxide_status(p)}


def _q(s: str) -> str:
    return str(s).replace('"', "'").replace("\n", " ")


def _check_id(player_id: str) -> None:
    if not re.fullmatch(r"\d{5,20}", str(player_id)):
        raise ValueError("Identifiant Steam invalide (17 chiffres attendus).")


def _split_extra(line: str) -> list[str]:
    import shlex
    try:
        return shlex.split(line)
    except ValueError:
        return line.split()


# ===================== Oxide / uMod =====================

def oxide_dll(p: dict) -> Path:
    return Path(p["server_dir"]) / "RustDedicated_Data" / "Managed" / "Oxide.Rust.dll"


def oxide_marker(p: dict) -> Path:
    return Path(p["server_dir"]) / "oxide" / "GdSOxideVersion.txt"


def plugins_dir(p: dict) -> Path:
    return Path(p["server_dir"]) / "oxide" / "plugins"


def disabled_dir(p: dict) -> Path:
    return plugins_dir(p) / "_desactives"


def plugin_config_dir(p: dict) -> Path:
    return Path(p["server_dir"]) / "oxide" / "config"


def oxide_status(p: dict) -> dict:
    installed = oxide_dll(p).exists()
    version = None
    try:
        version = oxide_marker(p).read_text(encoding="utf-8").strip() or None
    except OSError:
        pass
    return {"installed": installed, "version": version}


def oxide_latest_release() -> dict:
    rel = net.http_json("https://api.github.com/repos/OxideMod/Oxide.Rust/releases/latest")
    assets = [a for a in rel.get("assets", []) if a.get("name", "").endswith(".zip")]
    linux = [a for a in assets if "linux" in a["name"].lower()]
    if not linux:
        raise RuntimeError(f"Aucune archive Linux dans la release Oxide {rel.get('tag_name')}.")
    pick = next((a for a in linux if a["name"] == "Oxide.Rust-linux.zip"), linux[0])
    return {"tag": rel.get("tag_name", ""), "url": pick["browser_download_url"], "name": pick["name"]}


PRESERVE_SUFFIXES = (".json", ".db", ".db-shm", ".db-wal", ".data")


def _copy_tree_preserving(src: Path, dst: Path) -> int:
    """Copie src -> dst sans jamais ecraser une config/une base existante (equivalent de
    Copy-GdSTreePreservingUserFiles)."""
    count = 0
    for item in src.rglob("*"):
        rel = item.relative_to(src)
        target = dst / rel
        if item.is_dir():
            target.mkdir(parents=True, exist_ok=True)
            continue
        if target.exists() and item.name.lower().endswith(PRESERVE_SUFFIXES):
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(item, target)
        count += 1
    return count


def _safe_extract_zip(zip_path: Path, dest: Path) -> None:
    dest = dest.resolve()
    with zipfile.ZipFile(zip_path) as z:
        for member in z.infolist():
            target = (dest / member.filename).resolve()
            if not str(target).startswith(str(dest)):
                raise RuntimeError(f"Archive dangereuse (chemin hors dossier) : {member.filename}")
        z.extractall(dest)


def install_oxide(p: dict, log, force: bool = False) -> str:
    rel = oxide_latest_release()
    current = oxide_status(p)
    if current["installed"] and current["version"] == rel["tag"] and not force:
        log(f"Oxide deja a jour ({rel['tag']}).")
        return rel["tag"]
    log(f"Telechargement de {rel['name']} ({rel['tag']})...")
    with tempfile.TemporaryDirectory() as tmp:
        zpath = Path(tmp) / "oxide.zip"
        net.download(rel["url"], zpath)
        extract = Path(tmp) / "x"
        _safe_extract_zip(zpath, extract)
        n = _copy_tree_preserving(extract, Path(p["server_dir"]))
    oxide_marker(p).parent.mkdir(parents=True, exist_ok=True)
    oxide_marker(p).write_text(rel["tag"], encoding="utf-8")
    log(f"Oxide {rel['tag']} installe ({n} fichiers). Redemarrez le serveur pour le charger.")
    return rel["tag"]


def list_plugins(p: dict) -> list[dict]:
    out = []
    for folder, enabled in ((plugins_dir(p), True), (disabled_dir(p), False)):
        if folder.exists():
            for f in sorted(folder.glob("*.cs")):
                st = f.stat()
                out.append({"name": f.name, "enabled": enabled, "size_kb": round(st.st_size / 1024, 1),
                            "modified": st.st_mtime})
    return out


def _plugin_filename(name: str) -> str:
    if "/" in name or "\\" in name:
        raise ValueError("Nom de plugin invalide.")
    if not name.endswith(".cs"):
        name += ".cs"
    if not re.fullmatch(r"[A-Za-z0-9_.-]+\.cs", name):
        raise ValueError("Nom de plugin invalide.")
    return name


def set_plugin_enabled(p: dict, name: str, enabled: bool) -> None:
    fn = _plugin_filename(name)
    src = (disabled_dir(p) if enabled else plugins_dir(p)) / fn
    dst = (plugins_dir(p) if enabled else disabled_dir(p)) / fn
    if not src.exists():
        raise FileNotFoundError(f"Plugin introuvable : {fn}")
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.move(str(src), str(dst))


def delete_plugin(p: dict, name: str) -> None:
    fn = _plugin_filename(name)
    for folder in (plugins_dir(p), disabled_dir(p)):
        f = folder / fn
        if f.exists():
            f.unlink()
            return
    raise FileNotFoundError(f"Plugin introuvable : {fn}")


def install_plugin_bytes(p: dict, filename: str, data: bytes) -> str:
    if not oxide_dll(p).exists():
        raise RuntimeError("Oxide n'est pas installe sur ce serveur : installez d'abord Oxide.")
    fn = _plugin_filename(filename)
    plugins_dir(p).mkdir(parents=True, exist_ok=True)
    (plugins_dir(p) / fn).write_bytes(data)
    return fn[:-3]


def umod_search(query: str, max_pages: int = 5) -> list[dict]:
    from urllib.parse import quote
    out: list[dict] = []
    for page in range(1, max_pages + 1):
        data = net.http_json(f"https://umod.org/plugins/search.json?query={quote(query)}&game=rust&page={page}")
        for item in data.get("data", []):
            out.append({
                "name": item.get("title", ""), "slug": item.get("slug", ""), "author": item.get("author", ""),
                "description": item.get("description", ""), "version": item.get("latest_release_version_formatted", ""),
                "downloads": item.get("downloads", 0), "url": item.get("url", ""),
            })
        if page >= int(data.get("last_page", 1) or 1):
            break
    return out


def umod_install(p: dict, slug: str) -> str:
    if not re.fullmatch(r"[a-z0-9-]+", slug or ""):
        raise ValueError("Identifiant de plugin invalide.")
    details = net.http_json(f"https://umod.org/plugins/{slug}.json")
    url = details.get("download_url")
    if not url:
        raise RuntimeError(f"Aucune URL de telechargement pour « {slug} ».")
    # le nom officiel (PascalCase) doit correspondre a la classe C# : on le prend de l'URL
    filename = url.rstrip("/").split("/")[-1]
    return install_plugin_bytes(p, filename, net.http_get(url, timeout=30))


def list_plugin_configs(p: dict) -> list[str]:
    d = plugin_config_dir(p)
    return sorted(f.stem for f in d.glob("*.json")) if d.exists() else []


def plugin_config_path(p: dict, name: str) -> Path:
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", name or ""):
        raise ValueError("Nom de configuration invalide.")
    return plugin_config_dir(p) / f"{name}.json"
