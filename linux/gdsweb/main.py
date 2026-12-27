"""GDS Jeux - API + interface. Lancement : uvicorn gdsweb.main:app --host 0.0.0.0 --port 8001"""
from __future__ import annotations

import os
import shutil
import subprocess
import threading
import time
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any

from fastapi import Body, FastAPI, File, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse
from fastapi.staticfiles import StaticFiles

from . import access, actions, appearance, auth, backups, config, discord, i18n, ini, jobs, net, process, scheduler, store, update
from .games import ADAPTERS, NotSupported, adapter
from .games import rust as rust_mod
from .games.ark import ids as mod_ids
from .games.base import PORT_KEYS

STATIC = config.APP_DIR / "static"
MAX_UPLOAD = 200 * 1024 * 1024


# ------------------------------------------------------------------ statut en arriere-plan
# Les sondes (A2S, RCON serverinfo, HTTP) peuvent prendre ~1-2 s par serveur : elles tournent
# dans un thread toutes les 10 s, l'interface lit seulement le cache (jamais de clic qui gele,
# meme lecon que les optimisations de GDS Jeux 2026-11-02).
_status: dict[str, dict] = {}
_status_stop = threading.Event()


def _poll_status_once() -> None:
    for p in store.list_profiles():
        name = p["name"]
        a = ADAPTERS.get(p["game"])
        if not a:
            continue
        try:
            info = process.backend().info(actions.unit(p))
        except Exception:  # noqa: BLE001
            info = {"state": "unknown"}
        entry: dict[str, Any] = {"state": info.get("state"), "memory": info.get("memory"),
                                 "since": info.get("since"), "pid": info.get("pid"), "checked": time.time()}
        if info.get("state") == "active":
            try:
                entry["ready"] = bool(a.is_ready(p))
            except Exception:  # noqa: BLE001
                entry["ready"] = False
            if entry["ready"]:
                try:
                    entry["players"] = a.player_count(p)
                except Exception:  # noqa: BLE001
                    entry["players"] = None
        else:
            entry["ready"] = False
        _status[name] = entry


def _status_loop() -> None:
    while True:
        try:
            _poll_status_once()
        except Exception:  # noqa: BLE001
            pass
        if _status_stop.wait(10):
            return


@asynccontextmanager
async def lifespan(_app: FastAPI):
    config.ensure_dirs()
    threading.Thread(target=_status_loop, name="gds-status", daemon=True).start()
    if os.environ.get("GDS_NO_SCHEDULER") != "1":
        scheduler.start()
    yield
    scheduler.stop()
    _status_stop.set()


app = FastAPI(title="GDS Jeux", lifespan=lifespan, docs_url=None, redoc_url=None, openapi_url=None)
app.mount("/static", StaticFiles(directory=STATIC), name="static")


# ------------------------------------------------------------------ securite
OPEN_PATHS = {"/login", "/api/login", "/api/auth-state", "/api/lang", "/favicon.ico"}


@app.middleware("http")
async def guard(request: Request, call_next):
    path = request.url.path
    # le panneau repond seulement au reseau local / VPN (jamais a Internet), meme avec mot de passe
    client = request.client.host if request.client else ""
    if not access.client_allowed(client):
        return JSONResponse({"detail": "Acces refuse : GDS Jeux accepte seulement les connexions "
                                       "du reseau local ou d'un VPN."}, status_code=403)
    if path.startswith("/static/") or path in OPEN_PATHS:
        response = await call_next(request)
        if path.startswith("/static/"):
            # revalidation a chaque chargement : sinon l'ancienne page reste apres une mise a jour
            response.headers["Cache-Control"] = "no-cache"
        return response
    if not auth.valid_session(request.cookies.get(auth.SESSION_COOKIE)):
        if path.startswith("/api/"):
            return JSONResponse({"detail": "Non connecte."}, status_code=401)
        return RedirectResponse("/login")
    # protection CSRF : toute ecriture doit venir de notre propre JS (en-tete personnalise)
    if request.method not in ("GET", "HEAD") and request.headers.get("x-gds") != "1":
        return JSONResponse({"detail": "Requete refusee."}, status_code=403)
    response = await call_next(request)
    return response


@app.exception_handler(KeyError)
async def _key_error(_r, e: KeyError):
    return JSONResponse({"detail": i18n.t(str(e).strip("'\""))}, status_code=404)


@app.exception_handler(ValueError)
async def _value_error(_r, e: ValueError):
    return JSONResponse({"detail": i18n.t(str(e))}, status_code=400)


@app.exception_handler(NotSupported)
async def _not_supported(_r, e: NotSupported):
    return JSONResponse({"detail": i18n.t(str(e))}, status_code=400)


@app.exception_handler(jobs.JobBusy)
async def _busy(_r, e: jobs.JobBusy):
    return JSONResponse({"detail": i18n.t(str(e))}, status_code=409)


@app.exception_handler(FileNotFoundError)
async def _nf(_r, e: FileNotFoundError):
    return JSONResponse({"detail": i18n.t(str(e))}, status_code=404)


def _page(name: str) -> HTMLResponse:
    """Ajoute la date de chaque fichier a son adresse : apres une mise a jour, le navigateur ne peut
    plus melanger la nouvelle page avec l'ancien style ou l'ancien script."""
    html = (STATIC / name).read_text(encoding="utf-8")
    for asset in ("style.css", "i18n.js", "app.js"):
        html = html.replace(f'/static/{asset}"', f'/static/{asset}?v={(STATIC / asset).stat().st_mtime_ns}"')
    return HTMLResponse(html, headers={"Cache-Control": "no-store"})


def _client_ip(request: Request) -> str:
    return request.client.host if request.client else "?"


# ------------------------------------------------------------------ pages
@app.get("/")
def index():
    return _page("index.html")


@app.get("/login")
def login_page():
    return _page("login.html")


@app.get("/favicon.ico")
def favicon():
    return FileResponse(STATIC / "assets" / "icon.svg", media_type="image/svg+xml")


@app.get("/api/auth-state")
def auth_state():
    return {"configured": auth.is_configured()}


@app.get("/api/lang")
def lang():
    # ouverte sans connexion : la page de connexion s'affiche aussi dans la langue choisie
    return i18n.payload()


@app.post("/api/login")
def login(request: Request, body: dict = Body(...)):
    ip = _client_ip(request)
    if auth.too_many_failures(ip):
        raise HTTPException(429, "Trop d'essais. Reessayez dans quelques minutes.")
    pw = str(body.get("password", ""))
    if not auth.is_configured():
        # premiere connexion : uniquement depuis la machine elle-meme (install.sh le fait)
        raise HTTPException(400, "Aucun mot de passe defini : lancez « ./gds.sh motdepasse » sur le serveur.")
    if not auth.check_password(pw):
        auth.record_failure(ip)
        time.sleep(1)
        raise HTTPException(401, "Mot de passe incorrect.")
    token = auth.new_session()
    resp = JSONResponse({"ok": True})
    resp.set_cookie(auth.SESSION_COOKIE, token, httponly=True, samesite="strict",
                    max_age=auth.SESSION_DAYS * 86400, secure=request.url.scheme == "https")
    return resp


@app.post("/api/logout")
def logout(request: Request):
    auth.end_session(request.cookies.get(auth.SESSION_COOKIE))
    resp = JSONResponse({"ok": True})
    resp.delete_cookie(auth.SESSION_COOKIE)
    return resp


# ------------------------------------------------------------------ infos generales
def _host_stats() -> dict:
    out: dict[str, Any] = {"cpus": os.cpu_count()}
    try:
        out["load"] = os.getloadavg()[0]
    except (OSError, AttributeError):
        out["load"] = None
    try:
        mem = {}
        for line in Path("/proc/meminfo").read_text().splitlines():
            k, v = line.split(":", 1)
            mem[k] = int(v.strip().split()[0]) * 1024
        out["mem_total"], out["mem_available"] = mem.get("MemTotal"), mem.get("MemAvailable")
    except OSError:
        out["mem_total"] = out["mem_available"] = None
    try:
        root = config.SERVERS_ROOT if config.SERVERS_ROOT.exists() else Path.home()
        du = shutil.disk_usage(root)
        out["disk_total"], out["disk_free"] = du.total, du.free
    except OSError:
        out["disk_total"] = out["disk_free"] = None
    return out


@app.get("/api/meta")
def meta():
    games = []
    for a in ADAPTERS.values():
        games.append({"id": a.id, "name": a.display_name, "fields": a.fields, "features": a.features,
                      "experimental": a.experimental, "needs_steam_login": a.needs_steam_login, "proton": a.uses_proton,
                      "windows": a.windows_platform,
                      "create_hint": a.create_hint, "console_help": a.console_help, "quick_commands": a.quick_commands})
    return {"version": config.VERSION, "games": games, "servers_root": str(config.SERVERS_ROOT),
            "host": _host_stats(), "linux": config.IS_LINUX, "appearance": appearance.current(store.load_settings()),
            "backgrounds": appearance.background_choices()}


def _brief(p: dict) -> dict:
    st = _status.get(p["name"])
    if st is None:
        # profil cree depuis la derniere sonde : etat direct (rapide) plutot que « inconnu »
        try:
            st = {"state": process.backend().state(actions.unit(p))}
        except Exception:  # noqa: BLE001
            st = {}
    job = jobs.running_for(p["name"])
    return {
        "name": p["name"], "game": p["game"], "closed": p.get("closed", False),
        "state": st.get("state", "unknown"), "ready": st.get("ready", False),
        "players": st.get("players"), "memory": st.get("memory"), "since": st.get("since"),
        "desired_running": p.get("desired_running", False),
        "job": job.to_dict() if job else None,
        "max_players": p["fields"].get("MaxPlayers"),
    }


@app.get("/api/overview")
def overview():
    return {"profiles": [_brief(p) for p in store.list_profiles()], "remote": [],
            "host": _host_stats()}


# ------------------------------------------------------------------ profils
@app.post("/api/profiles")
def create_profile(body: dict = Body(...)):
    game = str(body.get("game", ""))
    a = adapter(game)
    name = store.validate_name(str(body.get("name", "")))
    if store.profile_exists(name):
        raise ValueError("Un profil porte deja ce nom.")
    server_dir = str(body.get("server_dir") or (config.SERVERS_ROOT / name)).strip()
    sd = Path(os.path.expanduser(server_dir))
    if not sd.is_absolute():
        raise ValueError("Le dossier du serveur doit etre un chemin absolu (ex. /home/moi/serveurs/rust1).")
    if " " in str(sd):
        raise ValueError("Le dossier du serveur ne doit pas contenir d'espace.")
    for other in store.list_profiles():
        if Path(other["server_dir"]).resolve() == sd.resolve():
            raise ValueError(f"Ce dossier est deja utilise par le profil {other['name']}.")
    used: set[int] = set()
    for other in store.list_profiles():
        for k in PORT_KEYS:
            v = other["fields"].get(k)
            if isinstance(v, int) and v > 0:
                used.add(v)
    fields = a.default_fields(name, used)
    for k, v in (body.get("fields") or {}).items():
        if k in fields:
            fields[k] = v
    sd.mkdir(parents=True, exist_ok=True)
    p = {"name": name, "game": game, "server_dir": str(sd), "created": time.time(), "fields": fields}
    a.adopt_files(p)  # serveur deja installe : on garde ses reglages
    store.save_profile(store._with_defaults(p))
    return {"ok": True, "name": name}


def _ports_conflicts(name: str, fields: dict) -> list[str]:
    mine = {k: fields.get(k) for k in PORT_KEYS}
    issues = []
    for other in store.list_profiles():
        if other["name"] == name:
            continue
        for ok_, ov in other["fields"].items():
            if ok_ not in mine or not isinstance(ov, int) or ov <= 0:
                continue
            for mk, mv in mine.items():
                if mv and int(mv) == ov:
                    issues.append(f"{mk} {mv} deja utilise par {other['name']} ({ok_})")
    return issues


@app.get("/api/profiles/{name}")
def get_profile(name: str):
    p = store.get_profile(name)
    a = adapter(p["game"])
    st = store.get_state(name)
    from . import steam
    try:
        launch = process.describe(a.start_spec(p))
    except Exception as e:  # noqa: BLE001
        launch = f"({i18n.t(str(e))})"
    return {
        "launch": launch,
        "profile": p,
        "values": a.read_fields(p),
        "installed": a.is_installed(p),
        "status": _brief(p),
        "buildid": steam.installed_buildid(a.install_dir(p), a.steam_app_id),
        "update_check": st.get("update_check"),
        "state": {k: st.get(k) for k in ("last_auto_backup", "last_start", "last_update", "last_daily_restart",
                                          "last_crash", "crash_gave_up", "scheduler_error")},
        "extra": a.extra_info(p),
        "files": [{k: f[k] for k in ("id", "label", "path")} | {"exists": Path(f["path"]).exists()}
                  for f in a.editable_files(p)],
        "jobs": jobs.list_jobs(name, 10),
        "unit": actions.unit(p),
        "discord_events": [{"id": e, "title": t, "default": d, "image": bool(discord.image(name, e))}
                           for e, (t, d) in discord.EVENTS.items()],
        "log_path": str(a.log_path(p)),
    }


@app.put("/api/profiles/{name}/fields")
def save_fields(name: str, body: dict = Body(...)):
    values = body.get("values") or {}
    p = store.get_profile(name)
    a = adapter(p["game"])
    a.write_fields(p, values)
    conflicts = _ports_conflicts(name, p["fields"])
    if conflicts:
        raise ValueError("Conflit de ports : " + " ; ".join(conflicts))
    store.save_profile(p)
    msg = "Configuration enregistree."
    if actions.is_running(p):
        msg += " Redemarrez le serveur pour l'appliquer."
    return {"ok": True, "message": msg}


@app.put("/api/profiles/{name}/settings")
def save_settings(name: str, body: dict = Body(...)):
    def mut(p: dict) -> None:
        if "automation" in body:
            auto = body["automation"]
            dr = auto.get("daily_restart", {})
            if "time" in dr:
                hh, mm = str(dr["time"]).split(":")
                if not (0 <= int(hh) < 24 and 0 <= int(mm) < 60):
                    raise ValueError("Heure invalide.")
            if "warn_minutes" in dr:
                dr["warn_minutes"] = sorted({int(x) for x in dr["warn_minutes"] if 0 < int(x) <= 60}, reverse=True)
            ab = auto.get("auto_backup", {})
            if "interval_minutes" in ab and int(ab["interval_minutes"]) < 5:
                raise ValueError("Intervalle de sauvegarde minimal : 5 minutes.")
            aa = auto.get("auto_announce", {})
            if "messages" in aa:
                aa["messages"] = [str(m).strip()[:300] for m in aa["messages"] if str(m).strip()][:50]
            if "time" in auto.get("backup_summary", {}):
                hh, mm = str(auto["backup_summary"]["time"]).split(":")
                if not (0 <= int(hh) < 24 and 0 <= int(mm) < 60):
                    raise ValueError("Heure invalide.")
            for section, vals in auto.items():
                if section in p["automation"] and isinstance(vals, dict):
                    p["automation"][section].update(vals)
        if "discord" in body:
            for event, text in (body["discord"].get("messages") or {}).items():
                p["discord"].setdefault("messages", {})[discord.check(event)] = str(text).strip()[:2000]
            hook = str(body["discord"].get("webhook", "")).strip()
            if hook and not hook.startswith("https://discord.com/api/webhooks/") and not hook.startswith("https://discordapp.com/api/webhooks/"):
                raise ValueError("Le webhook doit commencer par https://discord.com/api/webhooks/")
            p["discord"]["webhook"] = hook
        if "graceful_seconds" in body:
            p["graceful_seconds"] = max(10, min(600, int(body["graceful_seconds"])))
        if "closed" in body:
            p["closed"] = bool(body["closed"])
    store.update_profile(name, mut)
    return {"ok": True}


ACTIONS = {
    "install": ("Installation", lambda n, log: actions.do_install(n, log)),
    "validate": ("Verification des fichiers", lambda n, log: actions.do_install(n, log, validate=True)),
    "update": ("Mise a jour", lambda n, log: actions.do_update(n, log)),
    "start": ("Demarrage", lambda n, log: actions.do_start(n, log)),
    "stop": ("Arret", lambda n, log: actions.do_stop(n, log)),
    "restart": ("Redemarrage", lambda n, log: actions.do_restart(n, log)),
    "backup": ("Sauvegarde", lambda n, log: actions.do_backup(n, log)),
    "check_update": ("Recherche de mise a jour",
                     lambda n, log: _check_update_msg(n, log)),
    "verify_backups": ("Verification des sauvegardes",
                       lambda n, log: backups.verify(store.get_profile(n), log)),
    "clear_map": ("Vidage de la carte", lambda n, log: actions.do_clear_map(n, log) if store.get_profile(n)["game"] == "ark"
                  else _unsupported()),
    "asaapi": ("Installation / mise a jour d'AsaApi", lambda n, log: _asaapi(n, log)),
    "workshop": ("Mise a jour des mods", lambda n, log: _workshop(n, log)),
    "public_ip": ("Verification de l'IP publique", lambda n, log: scheduler.check_public_ip(n)
                  if store.get_profile(n)["game"] == "palworld" else _unsupported()),
    "oxide": ("Installation / mise a jour d'Oxide", lambda n, log: _oxide(n, log)),
}


def _check_update_msg(name: str, log) -> str:
    r = actions.update_available(store.get_profile(name), log)
    if r["latest"] is None:
        return "Impossible de lire la derniere version publiee."
    if r["available"]:
        return f"Mise a jour disponible : build {r['current']} -> {r['latest']}."
    return f"A jour (build {r['current']})."


def _unsupported() -> str:
    raise ValueError("Action non disponible pour ce jeu.")


def _asaapi(name: str, log) -> str:
    p = store.get_profile(name)
    if p["game"] != "ark":
        _unsupported()
    if not adapter("ark").is_installed(p):
        raise RuntimeError("Installez d'abord le serveur ARK.")
    if actions.is_running(p):
        raise RuntimeError("Arretez le serveur avant d'installer ou de mettre a jour l'API.")
    return adapter("ark").install_api(p, log)


def _workshop(name: str, log) -> str:
    p = store.get_profile(name)
    if p["game"] != "conan":
        _unsupported()
    if actions.is_running(p):
        raise RuntimeError("Arretez le serveur avant de mettre a jour les mods.")
    return adapter("conan").sync_mods(p, log)


def _oxide(name: str, log) -> str:
    p = store.get_profile(name)
    if p["game"] != "rust":
        raise ValueError("Oxide ne concerne que Rust.")
    if not adapter("rust").is_installed(p):
        raise RuntimeError("Installez d'abord le serveur Rust.")
    tag = rust_mod.install_oxide(p, log)
    return f"Oxide {tag} installe." + (" Redemarrez le serveur pour le charger." if actions.is_running(p) else "")


@app.post("/api/profiles/{name}/action")
def run_action(name: str, body: dict = Body(...)):
    store.get_profile(name)
    act = str(body.get("action", ""))
    if act == "kill":
        p = store.get_profile(name)
        store.update_profile(name, lambda q: q.update(desired_running=False))
        process.backend().kill(actions.unit(p))
        return {"ok": True, "message": "Processus tue."}
    if act == "backup" and body.get("label"):
        label = str(body["label"])[:40]
        job = jobs.start(name, "backup", "Sauvegarde", lambda log: actions.do_backup(name, log, label=label))
        return {"ok": True, "job": job.id}
    if act not in ACTIONS:
        raise ValueError("Action inconnue.")
    if act in ("stop", "restart") and body.get("delay"):
        delay = max(1, min(60, int(body["delay"])))
        warn = [delay, *(m for m in (30, 15, 10, 5, 1) if m < delay)]
        label, run = ("Arret", actions.do_stop) if act == "stop" else ("Redemarrage", actions.do_restart)
        job = jobs.start(name, act, f"{label} dans {delay} min", lambda log: run(name, log, warn=warn))
        return {"ok": True, "job": job.id}
    label, fn = ACTIONS[act]
    job = jobs.start(name, act, label, lambda log: fn(name, log))
    return {"ok": True, "job": job.id}


@app.delete("/api/profiles/{name}")
def delete_profile(name: str, delete_files: bool = False, confirm: str = ""):
    if confirm != name:
        raise ValueError("Confirmation incorrecte : tapez le nom exact du profil.")
    job = jobs.start(name, "delete", "Suppression du profil",
                     lambda log: actions.do_delete_profile(name, log, delete_files=delete_files))
    return {"ok": True, "job": job.id}


@app.post("/api/bulk")
def bulk(body: dict = Body(...)):
    game = str(body.get("game", ""))
    adapter(game)
    return {"ok": True, "started": actions.bulk(game, str(body.get("action", "")))}


# ------------------------------------------------------------------ journaux
@app.get("/api/profiles/{name}/log")
def get_log(name: str, lines: int = 300, which: str = "game"):
    p = store.get_profile(name)
    a = adapter(p["game"])
    lines = max(10, min(lines, 5000))
    path = a.log_path(p) if which == "game" else config.LOGS_DIR / f"{name}.console.log"
    return {"lines": config.tail(path, lines), "path": str(path)}


# ------------------------------------------------------------------ joueurs / console
def _need_running(p: dict) -> None:
    if not actions.is_running(p):
        raise ValueError("Le serveur est arrete.")


@app.get("/api/profiles/{name}/players")
def players(name: str):
    p = store.get_profile(name)
    _need_running(p)
    return {"players": adapter(p["game"]).players(p)}


@app.get("/api/profiles/{name}/chat")
def chat(name: str):
    p = store.get_profile(name)
    if not actions.is_running(p) and p["game"] == "rust":
        return {"messages": []}
    return {"messages": adapter(p["game"]).chat(p)}


@app.get("/api/profiles/{name}/bans")
def bans(name: str):
    p = store.get_profile(name)
    return {"bans": adapter(p["game"]).banlist(p)}


@app.post("/api/profiles/{name}/players/{op}")
def player_op(name: str, op: str, body: dict = Body(...)):
    p = store.get_profile(name)
    a = adapter(p["game"])
    pid, reason = str(body.get("id", "")), str(body.get("reason", ""))
    _need_running(p)
    if op == "kick":
        a.kick(p, pid, reason or i18n.t("Exclu par GDS Jeux"))
    elif op == "ban":
        a.ban(p, pid, reason or i18n.t("Banni par GDS Jeux"))
    elif op == "unban":
        a.unban(p, pid)
    else:
        raise ValueError("Operation inconnue.")
    return {"ok": True}


@app.post("/api/profiles/{name}/say")
def say(name: str, body: dict = Body(...)):
    p = store.get_profile(name)
    _need_running(p)
    msg = str(body.get("message", "")).strip()
    if not msg:
        raise ValueError("Message vide.")
    adapter(p["game"]).say(p, msg[:300])
    return {"ok": True}


@app.post("/api/profiles/{name}/command")
def command(name: str, body: dict = Body(...)):
    p = store.get_profile(name)
    _need_running(p)
    cmd = str(body.get("command", "")).strip()
    if not cmd:
        raise ValueError("Commande vide.")
    try:
        out = adapter(p["game"]).command(p, cmd)
    except NotSupported:
        raise
    except Exception as e:  # noqa: BLE001
        raise HTTPException(502, f"Pas de reponse du serveur : {e}") from e
    return {"output": out}


# ------------------------------------------------------------------ sauvegardes
@app.get("/api/profiles/{name}/backups")
def list_backups(name: str):
    p = store.get_profile(name)
    items = backups.list_backups(p)
    return {"backups": items, "dir": str(backups.backup_dir(p)),
            "total_size": sum(b.get("size", 0) for b in items)}


@app.post("/api/profiles/{name}/backups/restore")
def restore(name: str, body: dict = Body(...)):
    fn = str(body.get("file", ""))
    backups.path_of(store.get_profile(name), fn)
    job = jobs.start(name, "restore", "Restauration", lambda log: actions.do_restore(name, fn, log))
    return {"ok": True, "job": job.id}


@app.delete("/api/profiles/{name}/backups/{filename}")
def delete_backup(name: str, filename: str):
    backups.delete(store.get_profile(name), filename)
    return {"ok": True}


@app.get("/api/profiles/{name}/backups/{filename}/download")
def download_backup(name: str, filename: str):
    path = backups.path_of(store.get_profile(name), filename)
    return FileResponse(path, filename=filename, media_type="application/gzip")


# ------------------------------------------------------------------ fichiers de config bruts
def _file_entry(p: dict, file_id: str) -> dict:
    for f in adapter(p["game"]).editable_files(p):
        if f["id"] == file_id:
            return f
    raise KeyError("Fichier inconnu.")


def _write_and_adopt(p: dict, write):
    """Ecrit un fichier du jeu puis recopie dans le profil SEULEMENT les reglages que cette ecriture
    a changes : une modification en attente (onglet Configuration) n'est jamais annulee."""
    def in_files() -> dict:
        probe = {**p, "fields": {}}
        adapter(p["game"]).adopt_files(probe)
        return probe["fields"]
    before = in_files()
    result = write()
    changed = {k: v for k, v in in_files().items() if before.get(k) != v}
    if changed:
        store.update_profile(p["name"], lambda q: q["fields"].update(changed))
    return result


@app.get("/api/profiles/{name}/files/{file_id}")
def read_file(name: str, file_id: str):
    f = _file_entry(store.get_profile(name), file_id)
    path = Path(f["path"])
    return {"content": ini.read_text(path),
            "exists": path.exists(), "path": str(path)}


@app.put("/api/profiles/{name}/files/{file_id}")
def write_file(name: str, file_id: str, body: dict = Body(...)):
    p = store.get_profile(name)
    f = _file_entry(p, file_id)
    if f.get("stopped") and actions.is_running(p):
        raise ValueError("Arretez d'abord le serveur : le jeu reecrit ce fichier en s'arretant, la modification serait perdue.")
    path = Path(f["path"])
    content = str(body.get("content", ""))
    if len(content) > 2_000_000:
        raise ValueError("Fichier trop gros.")
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        shutil.copyfile(path, path.with_name(path.name + f".bak_{time.strftime('%Y%m%d_%H%M%S')}"))
    _write_and_adopt(p, lambda: ini.write_text(path, content))
    return {"ok": True}


# ------------------------------------------------------------------ assistant ARK
def _ark(name: str) -> dict:
    p = store.get_profile(name)
    if p["game"] != "ark":
        _unsupported()
    return p


@app.post("/api/profiles/{name}/ark/setting")
def ark_setting(name: str, body: dict = Body(...)):
    p = _ark(name)
    a = adapter("ark")
    if a.setting_file(p, body) == a.gus(p) and actions.is_running(p):
        raise ValueError("Arretez d'abord le serveur : ARK reecrit GameUserSettings.ini en s'arretant.")
    msg = _write_and_adopt(p, lambda: a.apply_setting(p, body))
    return {"ok": True, "message": msg + (" Redemarrez le serveur pour l'appliquer." if actions.is_running(p) else "")}


def _ark_targets(name: str, body: dict) -> list[str]:
    targets = [str(t) for t in body.get("targets") or [] if str(t) != name]
    if not targets:
        raise ValueError("Choisissez au moins un serveur.")
    for t in targets:
        _ark(t)
    return targets


@app.post("/api/profiles/{name}/ark/sync-mods")
def ark_sync_mods(name: str, body: dict = Body(...)):
    """Ajoute les mods de ce serveur aux autres (jamais de retrait, ordre et etat conserves)."""
    src = _ark(name)
    on, off = mod_ids(src["fields"].get("Mods")), mod_ids(src["fields"].get("DisabledMods"))
    added = {}
    for t in _ark_targets(name, body):
        def mut(q: dict) -> None:
            q_on, q_off = mod_ids(q["fields"].get("Mods")), mod_ids(q["fields"].get("DisabledMods"))
            known = {*q_on, *q_off}
            new_on, new_off = [m for m in on if m not in known], [m for m in off if m not in known]
            q["fields"].update(Mods=",".join(q_on + new_on), DisabledMods=",".join(q_off + new_off))
            q["mod_names"] = {**src.get("mod_names", {}), **q.get("mod_names", {})}
            added[q["name"]] = len(new_on) + len(new_off)
        store.update_profile(t, mut)
    return {"ok": True, "message": "Mods ajoutes - " + ", ".join(f"{k} : {v}" for k, v in added.items())
            + ". Pris en compte au prochain demarrage."}


@app.post("/api/profiles/{name}/ark/deploy-config")
def ark_deploy_config(name: str, body: dict = Body(...)):
    """Copie la configuration d'un plugin (ex. la boutique ArkShop) vers d'autres serveurs ARK."""
    a = adapter("ark")
    plugin = str(body.get("plugin", ""))
    src = a.plugin_config(_ark(name), plugin)
    if not src.exists():
        raise FileNotFoundError("Configuration introuvable.")
    done, skipped = [], []
    for t in _ark_targets(name, body):
        dst = a.plugin_config(_ark(t), plugin)
        if not dst.parent.exists():
            skipped.append(t)
            continue
        if dst.exists():
            shutil.copyfile(dst, dst.with_name(f"config.json.bak_{time.strftime('%Y%m%d_%H%M%S')}"))
        shutil.copyfile(src, dst)
        done.append(t)
    msg = f"Copie vers : {', '.join(done) or 'aucun'}."
    return {"ok": True, "message": msg + (f" Plugin absent sur : {', '.join(skipped)}." if skipped else "")}


@app.post("/api/profiles/{name}/mods/id")
def mods_by_id(name: str, body: dict = Body(...)):
    """Mods telecharges par leur numero : CurseForge (ARK) ou Steam Workshop (Conan)."""
    p = store.get_profile(name)
    if p["game"] not in ("ark", "conan"):
        _unsupported()
    on_key = "Mods" if p["game"] == "ark" else "WorkshopMods"
    op, wanted = str(body.get("op", "")), mod_ids(body.get("id"))
    if not wanted or op not in ("add", "remove", "enable", "disable") or (op == "disable" and p["game"] != "ark"):
        raise ValueError("Indiquez le numero du mod.")

    def mut(q: dict) -> None:
        on = mod_ids(q["fields"].get(on_key))
        off = [m for m in mod_ids(q["fields"].get("DisabledMods")) if m not in wanted]
        if op in ("add", "enable"):
            on += [m for m in wanted if m not in on]
        else:
            on = [m for m in on if m not in wanted]
            off += wanted if op == "disable" else []
        q["fields"][on_key] = ",".join(on)
        if p["game"] == "ark":
            q["fields"]["DisabledMods"] = ",".join(off)
        if op == "add" and body.get("label") and len(wanted) == 1:
            q.setdefault("mod_names", {})[wanted[0]] = str(body["label"])[:80]
    store.update_profile(name, mut)
    return {"ok": True}


# ------------------------------------------------------------------ mods / plugins
@app.get("/api/profiles/{name}/mods")
def mods(name: str):
    p = store.get_profile(name)
    if p["game"] == "rust":
        return {"kind": "oxide", "oxide": rust_mod.oxide_status(p), "plugins": rust_mod.list_plugins(p),
                "configs": rust_mod.list_plugin_configs(p)}
    if p["game"] == "fs25":
        a = adapter("fs25")
        return {"kind": "fs25", "mods": a.list_mods(p), "dir": str(a.mods_dir(p))}
    if p["game"] in ("ark", "conan"):
        f, a = p["fields"], adapter(p["game"])
        active = mod_ids(f.get("Mods" if p["game"] == "ark" else "WorkshopMods"))
        items = [{"id": m, "enabled": m in active, "name": p.get("mod_names", {}).get(m, "")}
                 for m in active + mod_ids(f.get("DisabledMods"))]
        out = {"kind": p["game"], "mods": items}
        if p["game"] == "ark":
            plugins = a.list_plugins(p)
            out.update(api=a.api_status(p), plugins=plugins, configs=[x["name"] for x in plugins if x["config"]],
                       others=[o["name"] for o in store.list_profiles() if o["game"] == "ark" and o["name"] != name])
        return out
    return {"kind": "none"}


@app.get("/api/profiles/{name}/mods/search")
def mods_search(name: str, q: str):
    store.get_profile(name)
    if len(q.strip()) < 2:
        raise ValueError("Tapez au moins 2 caracteres.")
    try:
        return {"results": rust_mod.umod_search(q.strip())}
    except Exception as e:  # noqa: BLE001
        raise HTTPException(502, f"umod.org ne repond pas : {e}") from e


@app.post("/api/profiles/{name}/mods/umod")
def mods_umod(name: str, body: dict = Body(...)):
    p = store.get_profile(name)
    plugin = rust_mod.umod_install(p, str(body.get("slug", "")))
    return {"ok": True, "message": f"Plugin {plugin} installe" + (" - Oxide le charge automatiquement." if actions.is_running(p) else ".")}


@app.post("/api/profiles/{name}/mods/upload")
async def mods_upload(name: str, file: UploadFile = File(...)):
    p = store.get_profile(name)
    data = await file.read(MAX_UPLOAD + 1)
    if len(data) > MAX_UPLOAD:
        raise ValueError("Fichier trop gros (200 Mo max).")
    if p["game"] == "rust":
        return {"ok": True, "message": f"Plugin {rust_mod.install_plugin_bytes(p, file.filename or '', data)} installe."}
    if p["game"] == "fs25":
        return {"ok": True, "message": f"Mod {adapter('fs25').add_mod(p, file.filename or '', data)} ajoute."}
    if p["game"] == "ark":
        if actions.is_running(p):
            raise ValueError("Arretez le serveur avant d'installer un plugin.")
        return {"ok": True, "message": f"Plugin {adapter('ark').install_plugin(p, file.filename or '', data)} installe."}
    raise ValueError("Mods non pris en charge pour ce jeu.")


@app.post("/api/profiles/{name}/mods/plugin")
def mods_toggle(name: str, body: dict = Body(...)):
    p = store.get_profile(name)
    rust_mod.set_plugin_enabled(p, str(body.get("name", "")), bool(body.get("enabled")))
    return {"ok": True}


@app.delete("/api/profiles/{name}/mods/item/{item}")
def mods_delete(name: str, item: str):
    p = store.get_profile(name)
    if p["game"] == "rust":
        rust_mod.delete_plugin(p, item)
    elif p["game"] == "fs25":
        adapter("fs25").delete_mod(p, item)
    return {"ok": True}


def _plugin_config(name: str, cfg: str) -> Path:
    p = store.get_profile(name)
    return adapter("ark").plugin_config(p, cfg) if p["game"] == "ark" else rust_mod.plugin_config_path(p, cfg)


@app.get("/api/profiles/{name}/mods/config/{cfg}")
def plugin_config_get(name: str, cfg: str):
    path = _plugin_config(name, cfg)
    if not path.exists():
        raise FileNotFoundError("Configuration introuvable.")
    return {"content": path.read_text(encoding="utf-8", errors="replace")}


@app.put("/api/profiles/{name}/mods/config/{cfg}")
def plugin_config_put(name: str, cfg: str, body: dict = Body(...)):
    import json
    path = _plugin_config(name, cfg)
    content = str(body.get("content", ""))
    try:
        json.loads(content)
    except ValueError as e:
        raise ValueError(f"JSON invalide : {e}") from e
    if path.exists():
        shutil.copyfile(path, path.with_name(path.name + ".bak"))
    path.write_text(content, encoding="utf-8")
    if store.get_profile(name)["game"] == "ark":
        return {"ok": True, "message": "Enregistre. Redemarrez le serveur (ou rechargez le plugin en jeu) pour l'appliquer."}
    return {"ok": True, "message": "Enregistre. Tapez « oxide.reload <plugin> » dans la Console pour l'appliquer sans redemarrer."}


# ------------------------------------------------------------------ taches
@app.get("/api/jobs")
def list_jobs(profile: str | None = None):
    return {"jobs": jobs.list_jobs(profile, 30)}


@app.get("/api/jobs/{job_id}")
def get_job(job_id: int, since: int = 0):
    job = jobs.get(job_id)
    if not job:
        raise KeyError("Tache introuvable.")
    d = job.to_dict(with_log=True)
    d["log"] = d["log"][since:] if since <= len(d["log"]) else d["log"]
    d["log"] = [_t_log(line) for line in d["log"]]
    d["log_total"] = len(job.lines)
    return d


def _t_log(line: str) -> str:
    """Ligne du journal d'une tache dans la langue choisie ; l'heure [HH:MM:SS] reste devant."""
    if len(line) > 11 and line[0] == "[" and line[9:11] == "] ":
        return line[:11] + i18n.t(line[11:])
    return i18n.t(line)


@app.post("/api/jobs/{job_id}/cancel")
def cancel_job(job_id: int):
    job = jobs.get(job_id)
    if not job or not job.cancellable:
        raise ValueError("Cette tache ne peut plus etre annulee.")
    job.cancel_event.set()
    return {"ok": True}


# ------------------------------------------------------------------ reglages globaux
@app.get("/api/settings")
def get_settings():
    s = store.load_settings()
    return {"discord_webhook": s.get("discord_webhook", ""), "language": i18n.language(), "version": config.VERSION,
            "data_dir": str(config.DATA_DIR), "servers_root": str(config.SERVERS_ROOT),
            "appearance": appearance.current(s), "backgrounds": appearance.background_choices()}


@app.put("/api/settings")
def put_settings(body: dict = Body(...)):
    s = store.load_settings()
    if "discord_webhook" in body:
        s["discord_webhook"] = str(body["discord_webhook"]).strip()
    if "language" in body:
        if body["language"] not in i18n.LANGUAGES:
            raise ValueError("Langue inconnue.")
        s["language"] = body["language"]
    if "appearance" in body:
        a = appearance.current(s)
        a.update(appearance.check(body["appearance"]))
        s["appearance"] = a
    store.save_settings(s)
    return {"ok": True}


@app.get("/api/profiles/{name}/discord/{event}/image")
def discord_image(name: str, event: str):
    f = discord.image(store.get_profile(name)["name"], discord.check(event))
    if not f:
        raise FileNotFoundError("Aucune image.")
    return FileResponse(f, media_type=discord.TYPES[f.suffix[1:]],
                        headers={"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"})


@app.post("/api/profiles/{name}/discord/{event}/image")
async def discord_set_image(name: str, event: str, file: UploadFile = File(...)):
    p = store.get_profile(name)
    discord.set_image(p["name"], discord.check(event), await file.read(discord.MAX_IMAGE + 1))
    return {"ok": True}


@app.delete("/api/profiles/{name}/discord/{event}/image")
def discord_remove_image(name: str, event: str):
    discord.remove_image(store.get_profile(name)["name"], discord.check(event))
    return {"ok": True}


@app.post("/api/profiles/{name}/discord/{event}/test")
def discord_event_test(name: str, event: str, body: dict = Body(...)):
    p = store.get_profile(name)
    title, default = discord.EVENTS[discord.check(event)]
    hook = str(body.get("webhook", "")).strip() or store.load_settings().get("discord_webhook", "")
    try:
        net.discord_send(hook, f"[TEST] {p['name']} - {i18n.t(title)}",
                         i18n.t(discord.fill(str(body.get("text", "")).strip() or default, 5)), "info",
                         wait=True, image=discord.image(p["name"], event))
    except Exception as e:  # noqa: BLE001
        raise HTTPException(400, f"Echec de l'envoi : {e}") from e
    return {"ok": True}


@app.post("/api/discord/test")
def discord_test(body: dict = Body(...)):
    hook = str(body.get("webhook", "")).strip() or store.load_settings().get("discord_webhook", "")
    try:
        net.discord_send(hook, i18n.t("Test GDS Jeux"), i18n.t("Les notifications fonctionnent."), "ok", wait=True)
    except Exception as e:  # noqa: BLE001
        raise HTTPException(400, f"Echec de l'envoi : {e}") from e
    return {"ok": True}


@app.post("/api/password")
def change_password(body: dict = Body(...)):
    if not auth.check_password(str(body.get("current", ""))):
        raise HTTPException(401, "Mot de passe actuel incorrect.")
    auth.set_password(str(body.get("new", "")))
    return {"ok": True, "message": "Mot de passe change : reconnectez-vous."}


def _run_update_step(cmd: list[str], env: dict, timeout: float, what: str) -> None:
    try:
        r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=timeout,
                           stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise HTTPException(500, f"{what} : {e}") from e
    if r.returncode != 0:
        raise HTTPException(500, f"{what} : {(r.stderr or r.stdout).strip()[-600:]}")


@app.get("/api/system/update")
def update_check():
    try:
        r = update.check()
    except Exception as e:  # noqa: BLE001
        raise HTTPException(502, f"Verification impossible : {e}") from e
    r.pop("release", None)
    return r


@app.post("/api/system/update")
def self_update():
    """Mise a jour de GDS Jeux lui-meme par les versions publiees (archive + empreinte SHA-256),
    puis redemarrage du panneau. Les serveurs de jeu ne sont pas touches (ils tournent dans
    leurs propres unites systemd)."""
    script = config.APP_DIR / "gds.sh"
    if not config.IS_LINUX or not script.exists():
        raise ValueError("Disponible seulement sur Linux.")
    # telechargement + verification ici, pas en arriere-plan : un echec doit s'afficher dans la page
    try:
        r = update.apply(log=lambda _m: None)
    except ValueError:
        raise
    except Exception as e:  # noqa: BLE001
        raise HTTPException(502, f"Mise a jour impossible : {e}") from e
    if not r["updated"]:
        if not r["latest"]:
            return {"ok": True, "updated": False, "message": f"GDS Jeux {r['current']} : aucune version publiee a installer pour l'instant."}
        return {"ok": True, "updated": False, "message": f"GDS Jeux {r['current']} est deja a jour."}
    env = process.SystemdUserBackend()._env()
    _run_update_step(["systemd-run", "--user", "--collect", "--unit=gds-web-maj", "--quiet",
                      "bash", str(script), "apres-maj"], env, 30, "Redemarrage du panneau impossible")
    return {"ok": True, "updated": True, "message": f"GDS Jeux {r['current']} installe : la page se rechargera dans environ 30 secondes."}
