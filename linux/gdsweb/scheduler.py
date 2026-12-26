"""Automatisations (equivalent du Planificateur de taches Windows dans GDS Jeux) :
  - redemarrage quotidien a heure fixe, avec annonces en jeu (15/5/1 min) et mise a jour
    optionnelle avant de relancer ;
  - sauvegarde automatique toutes les N minutes (serveur en marche seulement) ;
  - anticrash : un serveur qui DEVRAIT tourner (desired_running) mais dont le processus est
    mort est relance - jamais un serveur arrete volontairement depuis l'interface. Delai de
    grace au demarrage + plafond de relances par heure pour ne jamais boucler ;
  - demarrage automatique : au lancement de GDS Jeux (donc apres un redemarrage de la machine),
    les serveurs dont l'option est cochee et qui ne tournent pas sont demarres.

Une boucle unique toutes les 20 s dans un thread, tant que GDS Jeux tourne (service systemd).
"""
from __future__ import annotations

import threading
import time
import traceback
from datetime import datetime, timedelta

from . import actions, backups, i18n, jobs, net, store
from .games import adapter

TICK = 20
BOOT_DELAY = 30  # laisse le reseau monter apres un redemarrage de la machine
_stop = threading.Event()
_thread: threading.Thread | None = None


def _restart_due(p: dict, now: datetime) -> tuple[bool, datetime | None]:
    cfg = p["automation"]["daily_restart"]
    if not cfg.get("enabled"):
        return False, None
    try:
        hh, mm = (int(x) for x in str(cfg.get("time", "03:55")).split(":", 1))
    except ValueError:
        return False, None
    target = now.replace(hour=hh, minute=mm, second=0, microsecond=0)
    warn = max([int(m) for m in cfg.get("warn_minutes", [])] + [0])
    window_start = target - timedelta(minutes=warn)
    # on declenche au debut de la fenetre d'annonces (le job gere ensuite l'attente)
    return window_start <= now < window_start + timedelta(minutes=2), target


def tick(now: datetime | None = None) -> None:
    now = now or datetime.now()
    for p in store.list_profiles():
        name = p["name"]
        # messages et resumes a part : une erreur la-dedans ne doit jamais priver d'anticrash
        for step in (_tick_profile, _tick_messages):
            try:
                step(p, now)
            except Exception as e:  # noqa: BLE001 - un profil en erreur ne bloque jamais les autres
                store.update_state(name, scheduler_error=f"{now:%H:%M:%S} {e}")


def _tick_messages(p: dict, now: datetime) -> None:
    st = store.get_state(p["name"])
    running = actions.is_running(p)
    _announce(p, st, running)
    _backup_summary(p, st, now, running)
    _public_ip(p, st)


def _tick_profile(p: dict, now: datetime) -> None:
    name = p["name"]
    st = store.get_state(name)
    busy = jobs.running_for(name) is not None
    running = actions.is_running(p)

    # --- redemarrage quotidien ---
    due, target = _restart_due(p, now)
    today = now.strftime("%Y-%m-%d")
    if due and st.get("last_daily_restart") != today and running and not busy:
        cfg = p["automation"]["daily_restart"]
        store.update_state(name, last_daily_restart=today, daily_restart_pending=today)
        jobs.start(name, "daily_restart", "Redemarrage quotidien", lambda log: _daily_restart(name, log, cfg))
        return

    # --- anticrash ---
    ac = p["automation"]["anticrash"]
    if ac.get("enabled") and p.get("desired_running") and not running and not busy:
        state_now = actions.state(p)
        if state_now in ("deactivating",):
            return
        _recover(p, st, "Plantage detecte", "Le serveur ne tournait plus : relance automatique.", actions.do_start)
        return
    if ac.get("enabled") and ac.get("check_responsive") and running and not busy and _is_frozen(p, st):
        _recover(p, st, "Serveur bloque", "Le serveur tournait mais ne repondait plus : redemarrage automatique.",
                 actions.do_restart)
        return

    # --- sauvegarde automatique ---
    ab = p["automation"]["auto_backup"]
    if ab.get("enabled") and running and not busy:
        interval = max(int(ab.get("interval_minutes", 60)), 5) * 60
        last = float(st.get("last_auto_backup", 0) or 0)
        started = float(st.get("last_start", 0) or 0)
        # pas de sauvegarde pendant les premieres minutes (monde pas encore charge)
        if time.time() - last >= interval and time.time() - started > 600:
            store.update_state(name, last_auto_backup=time.time())
            jobs.start(name, "auto_backup", "Sauvegarde automatique", lambda log: _auto_backup(name, log))


def _daily_restart(name: str, log, cfg: dict) -> str:
    try:
        msg = actions.do_restart(name, log, update=bool(cfg.get("update_before")), warn=cfg.get("warn_minutes", []))
    except jobs.JobCancelled:
        store.update_state(name, daily_restart_pending=None)
        raise
    store.update_state(name, daily_restart_pending=None)
    return msg


def _start_with_update(name: str, log) -> str:
    """La machine a redemarre pendant le redemarrage quotidien (mises a jour d'Ubuntu a la meme
    heure) : on fait la mise a jour du jeu qui a ete coupee, puis on demarre dans tous les cas."""
    store.update_state(name, daily_restart_pending=None)
    log("Redemarrage quotidien coupe par celui de la machine : mise a jour du jeu avant de demarrer.")
    try:
        actions.do_install(name, log)
    except Exception as e:  # noqa: BLE001
        log(f"Mise a jour echouee ({e}) : demarrage avec la version actuelle.")
        actions.notify(store.get_profile(name), "Mise a jour echouee",
                       f"{e}. Le serveur demarre avec la version actuelle.", "error")
    return actions.do_start(name, log)


def _auto_backup(name: str, log) -> str:
    try:
        return actions.do_backup(name, log, reason="auto")
    except Exception as e:
        errors = [x for x in store.get_state(name).get("backup_errors", []) if time.time() - x["t"] < 86400]
        store.update_state(name, backup_errors=[*errors, {"t": time.time(), "error": str(e)}])
        raise


_frozen: dict[str, tuple[float, int]] = {}


def _is_frozen(p: dict, st: dict) -> bool:
    """Vrai apres N verifications ratees de suite (une par minute), jamais pendant le chargement."""
    name, ac = p["name"], p["automation"]["anticrash"]
    last, fails = _frozen.get(name, (0.0, 0))
    if time.time() - float(st.get("last_start", 0) or 0) < int(ac.get("startup_grace_minutes", 15)) * 60:
        _frozen.pop(name, None)
        return False
    if time.time() - last < 60:
        return False
    fails = 0 if adapter(p["game"]).is_ready(p) else fails + 1
    _frozen[name] = (time.time(), fails)
    if fails < max(int(ac.get("failures", 5)), 2):
        return False
    _frozen.pop(name, None)
    return True


def _recover(p: dict, st: dict, title: str, text: str, fn) -> None:
    name, ac = p["name"], p["automation"]["anticrash"]
    recent = [t for t in st.get("crash_restarts", []) if time.time() - t < 3600]
    if len(recent) >= int(ac.get("max_restarts_per_hour", 3)):
        if not st.get("crash_gave_up"):
            store.update_state(name, crash_gave_up=True)
            actions.notify(p, "Anticrash : abandon",
                           f"Le serveur a plante {len(recent)} fois en une heure. Relance automatique "
                           "suspendue : verifiez le journal puis redemarrez-le a la main.", "error")
        return
    store.update_state(name, crash_restarts=[*recent, time.time()], crash_gave_up=False, last_crash=time.time())
    actions.notify(p, title, text, "error")
    jobs.start(name, "anticrash", "Relance apres plantage", lambda log: fn(name, log))


def _announce(p: dict, st: dict, running: bool) -> None:
    cfg = p["automation"]["auto_announce"]
    messages = [m for m in cfg.get("messages", []) if str(m).strip()]
    if not cfg.get("enabled") or not running or not messages:
        return
    if time.time() - float(st.get("last_announce", 0) or 0) < max(int(cfg.get("interval_minutes", 30)), 1) * 60:
        return
    index = int(st.get("announce_index", 0)) % len(messages)
    store.update_state(p["name"], last_announce=time.time(), announce_index=index + 1)
    try:
        adapter(p["game"]).say(p, messages[index])
    except Exception:  # noqa: BLE001 - serveur en chargement : le message suivant passera
        pass


def _backup_summary(p: dict, st: dict, now: datetime, running: bool) -> None:
    cfg = p["automation"]["backup_summary"]
    today = now.strftime("%Y-%m-%d")
    if not cfg.get("enabled") or st.get("last_backup_summary") == today:
        return
    hh, mm = (int(x) for x in str(cfg.get("time", "09:00")).split(":", 1))
    target = now.replace(hour=hh, minute=mm, second=0, microsecond=0)
    if not target <= now < target + timedelta(minutes=10):
        return
    store.update_state(p["name"], last_backup_summary=today)
    since = time.time() - 86400
    ok = sum(1 for b in backups.list_backups(p) if b.get("reason") == "auto" and b.get("created", 0) >= since)
    errors = [e["error"] for e in st.get("backup_errors", []) if e["t"] >= since]
    if errors:
        text = f"{ok} sauvegarde(s) automatique(s) reussie(s), {len(errors)} en erreur :\n" + "\n".join(errors[-5:])
    elif ok:
        text = f"{ok} sauvegarde(s) automatique(s) reussie(s) dans les dernieres 24 h. Tout est en ordre."
    else:
        text = "Aucune sauvegarde automatique dans les dernieres 24 h."
    actions.notify(p, "Resume des sauvegardes", text, "ok" if ok and not errors else "warn")
    if running and ok and not errors:
        try:
            adapter(p["game"]).say(p, i18n.t("Sauvegardes : tout est en ordre."))
        except Exception:  # noqa: BLE001
            pass


def _public_ip(p: dict, st: dict) -> None:
    cfg = p["automation"]["public_ip"]
    if p["game"] != "palworld" or not cfg.get("enabled"):
        return
    if time.time() - float(st.get("last_ip_check", 0) or 0) < max(int(cfg.get("interval_minutes", 15)), 5) * 60:
        return
    store.update_state(p["name"], last_ip_check=time.time())
    threading.Thread(target=check_public_ip, args=(p["name"],), daemon=True).start()


def check_public_ip(name: str) -> str:
    ip = net.public_ip()
    if not ip:
        return "Adresse IP publique introuvable (pas de reponse)."
    p = store.get_profile(name)
    old = p["fields"].get("PublicIP") or "(vide)"
    if old == ip:
        return f"IP publique inchangee ({ip})."
    store.update_profile(name, lambda q: q["fields"].update(PublicIP=ip))
    text = f"{old} -> {ip}. Appliquee au prochain demarrage du serveur."
    actions.notify(p, "IP publique mise a jour", text, "warn")
    return text


def autostart() -> list[str]:
    """Demarre les serveurs en demarrage automatique qui ne tournent pas deja, avec la meme
    action que le bouton Demarrer. Renvoie les noms des serveurs lances."""
    items = []
    for p in store.list_profiles():
        name = p["name"]
        cfg = p["automation"]["autostart"]
        if not cfg.get("enabled") or p.get("closed"):
            continue
        # desired_running survit au redemarrage : faux seulement si l'arret etait volontaire
        if cfg.get("only_if_running") and not p.get("desired_running"):
            continue
        try:
            if actions.is_running(p):
                continue
            cut = store.get_state(name).get("daily_restart_pending") == datetime.now().strftime("%Y-%m-%d")
            resume = cut and p["automation"]["daily_restart"].get("update_before")
            items.append((name, "start", "Demarrage automatique", _start_with_update if resume else actions.do_start))
        except Exception as e:  # noqa: BLE001 - un profil en erreur ne bloque jamais les autres
            store.update_state(name, scheduler_error=f"demarrage automatique : {e}")
    return [r["profile"] for r in actions.launch_waves("demarrage-auto", items) if "error" not in r]


def _loop() -> None:
    # avant le premier tick : sinon l'anticrash prendrait le redemarrage de la machine pour un plantage
    if _stop.wait(BOOT_DELAY):
        return
    try:
        autostart()
    except Exception:  # noqa: BLE001 - ne doit jamais empecher les autres automatisations
        traceback.print_exc()
    while not _stop.wait(TICK):
        tick()


def start() -> None:
    global _thread
    if _thread and _thread.is_alive():
        return
    _stop.clear()
    _thread = threading.Thread(target=_loop, name="gds-scheduler", daemon=True)
    _thread.start()


def stop() -> None:
    _stop.set()
