"""Actions serveur (installer, demarrer, arreter, redemarrer, mettre a jour, sauvegarder).

Chaque action longue passe par jobs.start() : un seul traitement a la fois par serveur, journal
visible en direct dans l'interface. Les regles de GDS Jeux sont reprises :
  - "Mettre a jour" = jeu + API (Oxide) + verification du resultat, jamais seulement SteamCMD ;
  - arret = arret PROPRE d'abord (sauvegarde du monde), force seulement apres le delai ;
  - suppression d'un profil = le serveur est d'abord arrete (bug "serveur fantome" GdS 2026-09-09).
"""
from __future__ import annotations

import os
import signal
import threading
import time
from pathlib import Path

from . import backups, discord, i18n, jobs, net, process, steam, store
from .games import adapter
from .games import rust as rust_mod


def unit(p: dict) -> str:
    return process.unit_name(p["name"])


def state(p: dict) -> str:
    try:
        return process.backend().state(unit(p))
    except Exception:  # noqa: BLE001
        return "unknown"


def is_running(p: dict) -> bool:
    return state(p) in ("active", "activating", "reloading")


def notify(p: dict, title: str, description: str = "", level: str = "info", minutes: int | None = None) -> None:
    hook = (p.get("discord") or {}).get("webhook") or store.load_settings().get("discord_webhook", "")
    if not hook:
        return
    event = discord.BY_TITLE.get(title)
    text = ((p.get("discord") or {}).get("messages") or {}).get(event) or description
    if minutes is not None:
        text = discord.fill(text, minutes)
    # langue choisie (Reglages) : traduit au moment de l'envoi ; un texte ecrit par l'admin reste tel quel
    title, text = i18n.t(title), i18n.t(text)
    try:
        net.discord_send(hook, f"{p['name']} - {title}", text, level, image=discord.image(p["name"], event) if event else None)
    except OSError:  # image illisible : le message part quand meme
        net.discord_send(hook, f"{p['name']} - {title}", text, level)


def _set_desired(name: str, running: bool) -> None:
    def mut(prof: dict) -> None:
        prof["desired_running"] = running
    store.update_profile(name, mut)


# ------------------------------------------------------------------ installer / mettre a jour

RETRY_DELAY = 10  # secondes entre l'echec SteamCMD et la nouvelle tentative avec validate


def _game_pids(p: dict) -> list[int]:
    try:
        return process.processes_in(adapter(p["game"]).install_dir(p))
    except Exception:  # noqa: BLE001 - lecture de /proc impossible : on se fie a systemd
        return []


def _wait_pids_gone(p: dict, seconds: float) -> list[int]:
    end = time.time() + seconds
    while True:
        pids = _game_pids(p)
        if not pids or time.time() >= end:
            return pids
        time.sleep(2)


def ensure_stopped(p: dict, log) -> bool:
    """Avant SteamCMD : plus AUCUN processus du jeu ne doit tourner dans son dossier, sinon ses
    fichiers sont verrouilles et SteamCMD echoue (code 8, vu en vrai le 2026-12-04).
    Arret propre (save + quit RCON), puis SIGTERM, puis SIGKILL en dernier recours, y compris
    pour un serveur lance a la main hors de GdS. Renvoie True si un serveur tournait."""
    was_running = is_running(p)
    if was_running:
        log("Le serveur tourne : arret propre avant la mise a jour.")
        stop_server(p, log)
    pids = _game_pids(p)
    if not pids:
        return was_running
    log(f"Processus du jeu encore actif hors de GdS (PID {', '.join(map(str, pids))}) : arret.")
    if not was_running:
        try:
            if adapter(p["game"]).stop_graceful(p, log):
                log("Arret propre demande par RCON, attente...")
                pids = _wait_pids_gone(p, int(p.get("graceful_seconds", 60)))
        except Exception as e:  # noqa: BLE001
            log(f"Arret propre impossible : {e}")
    if pids:
        log("Envoi de SIGTERM...")
        process.signal_pids(pids, signal.SIGTERM)
        pids = _wait_pids_gone(p, 60)
    if pids:
        log("Le processus resiste : SIGKILL.")
        process.signal_pids(pids, signal.SIGKILL)
        pids = _wait_pids_gone(p, 15)
    if pids:
        raise RuntimeError(f"Impossible d'arreter le processus du jeu (PID {', '.join(map(str, pids))}) : "
                           "mise a jour annulee pour ne pas abimer les fichiers.")
    log("Plus aucun processus du jeu : la mise a jour peut commencer.")
    return True


def do_install(name: str, log, validate: bool = False) -> str:
    """Installer / mettre a jour / verifier les fichiers. Si le serveur tourne (par GdS ou lance a
    la main), il est d'abord arrete proprement, puis redemarre a la fin, meme si la mise a jour echoue."""
    p = store.get_profile(name)
    a = adapter(p["game"])
    login = "anonymous"
    if a.needs_steam_login:
        login = str(p["fields"].get("SteamUsername") or "").strip()
        if not login:
            raise RuntimeError("Renseignez d'abord le compte Steam proprietaire du jeu (onglet Configuration).")
    was_running = False
    if is_running(p) or _game_pids(p):
        # config validee AVANT d'arreter (lecon GdS 2026-09-11), comme pour le redemarrage
        if a.is_installed(p):
            a.start_spec(p)
        notify(p, "Arret pour mise a jour",
               "Le serveur s'arrete proprement pour installer la mise a jour du jeu. Retour dans quelques minutes.", "warn")
        was_running = ensure_stopped(p, log)
    try:
        msg = _install(p, a, login, log, validate)
    except Exception as e:  # noqa: BLE001
        if was_running:
            log(f"Mise a jour echouee ({e}) : redemarrage avec la version actuelle.")
            notify(p, "Mise a jour echouee", f"{e}. Le serveur redemarre avec la version actuelle.", "error")
            do_start(name, log)
        raise
    if was_running:
        log("Le serveur tournait avant la mise a jour : redemarrage.")
        do_start(name, log)
    return msg


def _install(p: dict, a, login: str, log, validate: bool) -> str:
    name = p["name"]
    oxide_before = rust_mod.oxide_status(p)["installed"] if a.id == "rust" else False
    a.before_install(p, log)
    log(f"Installation / mise a jour de {a.display_name} dans {a.install_dir(p)}")

    def run(do_validate: bool) -> dict:
        return steam.app_update(a.steam_app_id, a.install_dir(p), log, login=login,
                                windows_platform=a.windows_platform, validate=do_validate)
    try:
        res = run(validate)
    except steam.SteamCmdError as e:
        if validate or not e.retryable:
            raise
        log(f"{e} : nouvelle tentative avec validate (verification complete des fichiers)...")
        notify(p, "Mise a jour : nouvelle tentative",
               f"SteamCMD a echoue (code {e.code}). Nouvelle tentative avec verification des fichiers.", "warn")
        ensure_stopped(p, log)  # au cas ou un processus aurait ete relance entre-temps
        time.sleep(RETRY_DELAY)
        res = run(True)
    msg = (f"Build {res['before'] or i18n.t('aucune')} -> {res['after']}" if res["changed"]
           else f"Deja a jour (build {res['after']}).")
    log(msg)
    if a.id == "rust":
        a.sync_server_cfg(p, create=True)
        # une mise a jour du jeu remplace les DLL patchees par Oxide : il faut le reinstaller
        if oxide_before:
            log("Oxide etait installe : reinstallation apres la mise a jour du jeu...")
            try:
                rust_mod.install_oxide(p, log, force=res["changed"])
            except Exception as e:  # noqa: BLE001
                log(f"ATTENTION Oxide non mis a jour : {e}")
                notify(p, "Oxide non mis a jour", str(e), "warn")
    if not a.is_installed(p):
        raise RuntimeError("SteamCMD dit avoir termine mais l'executable du serveur est introuvable.")
    a.after_install(p, log)
    store.update_state(name, last_update=time.time(), buildid=res["after"])
    if res["changed"]:
        notify(p, "Mise a jour installee", msg, "ok")
    return msg


def do_update(name: str, log) -> str:
    """Bouton « Mettre a jour » : serveur arrete -> mise a jour directe ; serveur en marche ->
    arret propre, mise a jour (jeu + Oxide), redemarrage."""
    p = store.get_profile(name)
    if is_running(p) or _game_pids(p):
        return do_restart(name, log, update=True)
    return do_install(name, log)


def update_available(p: dict, log=lambda _m: None) -> dict:
    a = adapter(p["game"])
    current = steam.installed_buildid(a.install_dir(p), a.steam_app_id)
    latest = steam.latest_buildid(a.steam_app_id, log)
    st = {"current": current, "latest": latest, "checked": time.time(),
          "available": bool(current and latest and current != latest)}
    store.update_state(p["name"], update_check=st)
    return st


# ------------------------------------------------------------------ demarrer / arreter

def _rotate(log_path: str) -> None:
    f = Path(log_path) if log_path else None
    if f and f.exists() and f.stat().st_size > 20_000_000:
        os.replace(f, f.with_name(f.name + ".precedent"))

def do_start(name: str, log, wait_ready: bool = True) -> str:
    p = store.get_profile(name)
    a = adapter(p["game"])
    if is_running(p):
        return "Le serveur tourne deja."
    spec = a.start_spec(p)
    a.before_start(p)
    _set_desired(name, True)
    store.update_state(name, last_start=time.time(), crash_gave_up=False)
    _rotate(spec.log_path)
    log("Demarrage : " + process.describe(spec))
    process.backend().start(unit(p), spec)
    if not wait_ready:
        return "Demarrage lance."
    grace = int(p["automation"]["anticrash"].get("startup_grace_minutes", 15)) * 60
    deadline = time.time() + grace
    log("En attente que le serveur reponde (peut prendre plusieurs minutes)...")
    last_note = 0.0
    while time.time() < deadline:
        st = state(p)
        if st not in ("active", "activating"):
            raise RuntimeError(f"Le serveur s'est arrete pendant le demarrage (etat : {st}). Consultez le journal.")
        if a.is_ready(p):
            notify(p, "Serveur en ligne", level="ok")
            return "Serveur en ligne."
        if time.time() - last_note > 60:
            log("... toujours en chargement")
            last_note = time.time()
        time.sleep(5)
    return "Le serveur tourne mais ne repond pas encore (delai depasse) - verifiez le journal."


def _wait_stopped(p: dict, seconds: float) -> bool:
    end = time.time() + seconds
    while time.time() < end:
        if not is_running(p):
            return True
        time.sleep(2)
    return not is_running(p)


def stop_server(p: dict, log, reason: str = "") -> None:
    """Arret propre puis force si necessaire. Ne touche pas desired_running."""
    if not is_running(p):
        log("Le serveur est deja arrete.")
        return
    a = adapter(p["game"])
    graceful = int(p.get("graceful_seconds", 60))
    asked = False
    try:
        asked = a.stop_graceful(p, log)
    except Exception as e:  # noqa: BLE001
        log(f"Arret propre impossible : {e}")
    if asked:
        log(f"Arret propre demande, attente jusqu'a {graceful} s...")
        if _wait_stopped(p, graceful):
            log("Serveur arrete proprement.")
            return
        log("Delai depasse : arret force.")
    process.backend().stop(unit(p))
    if not _wait_stopped(p, 60):
        log("Le processus resiste : SIGKILL.")
        process.backend().kill(unit(p))
    log("Serveur arrete.")


def do_stop(name: str, log, warn: list[int] | None = None) -> str:
    p = store.get_profile(name)
    if warn and is_running(p):
        warn_players(p, warn, "Arret du serveur", log, "stop_soon")
    _set_desired(name, False)
    stop_server(p, log)
    notify(p, "Serveur arrete", level="warn")
    return "Serveur arrete."


def warn_players(p: dict, minutes_list: list[int], what: str, log, event: str) -> None:
    """Annonce en jeu et sur Discord avant un arret ou un redemarrage (15, 5, 1 min...) - bloque
    pendant l'attente. Discord part meme si le serveur ne repond pas au RCON."""
    title, text = discord.EVENTS[event]
    a = adapter(p["game"])
    mins = sorted({int(m) for m in minutes_list if int(m) > 0}, reverse=True)
    for i, m in enumerate(mins):
        notify(p, title, text, "warn", minutes=m)
        try:
            a.say(p, i18n.t(f"{what} dans {m} minute{'s' if m > 1 else ''}."))
            log(f"Annonce en jeu : {what} dans {m} min")
        except Exception as e:  # noqa: BLE001
            log(f"Annonce impossible : {e}")
        nxt = mins[i + 1] if i + 1 < len(mins) else 0
        try:
            getattr(log, "sleep", time.sleep)((m - nxt) * 60)
        except jobs.JobCancelled:
            notify(p, f"{what} annule", "Le serveur reste en ligne.", "ok")
            try:
                a.say(p, i18n.t(f"{what} annule."))
            except Exception:  # noqa: BLE001
                pass
            raise


def do_restart(name: str, log, update: bool = False, warn: list[int] | None = None) -> str:
    p = store.get_profile(name)
    if warn and is_running(p):
        warn_players(p, warn, "Redemarrage du serveur", log, "restart_soon")
    a = adapter(p["game"])
    # on construit/valide la commande AVANT d'arreter (lecon GdS 2026-09-11 : une config
    # cassee doit faire echouer le bouton sans couper le serveur qui tourne)
    if a.is_installed(p) or not update:
        a.start_spec(p)
    if is_running(p):
        notify(p, "Redemarrage du serveur", "Redemarrage du serveur en cours...", "warn")
    if update:
        ensure_stopped(p, log)  # aussi un RustDedicated lance hors de GdS : sinon SteamCMD code 8
        try:
            do_install(name, log)
        except Exception as e:  # noqa: BLE001
            log(f"Mise a jour echouee ({e}) : redemarrage avec la version actuelle.")
            notify(p, "Mise a jour echouee", f"{e}. Le serveur redemarre avec la version actuelle.", "error")
    else:
        stop_server(p, log)
    return do_start(name, log)


def do_backup(name: str, log, reason: str = "manuelle", label: str = "") -> str:
    p = store.get_profile(name)
    a = adapter(p["game"])
    if is_running(p):
        try:
            a.save_world(p)
            log("Monde sauvegarde par le serveur avant l'archive.")
            time.sleep(3)
        except Exception as e:  # noqa: BLE001
            log(f"Sauvegarde en jeu impossible ({e}) - archive des fichiers actuels.")
    m = backups.create(p, a, reason=reason, label=label, log=log)
    if reason == "auto":
        backups.prune(p, int(p["automation"]["auto_backup"].get("keep", 48)), log)
        store.update_state(name, last_auto_backup=time.time())
    return f"Sauvegarde {m['file']} creee."


def do_restore(name: str, filename: str, log) -> str:
    p = store.get_profile(name)
    if is_running(p):
        raise RuntimeError("Arretez le serveur avant de restaurer une sauvegarde.")
    backups.restore(p, adapter(p["game"]), filename, log)
    notify(p, "Sauvegarde restauree", filename, "warn")
    return "Restauration terminee. Vous pouvez redemarrer le serveur."


def do_clear_map(name: str, log) -> str:
    """Nouvelle carte ARK vierge : sauvegarde de securite obligatoire, puis effacement du monde."""
    p = store.get_profile(name)
    if is_running(p):
        raise RuntimeError("Arretez le serveur avant de vider la carte.")
    a = adapter(p["game"])
    m = backups.create(p, a, reason="avant-vidage", log=log)
    files = a.world_files(p)
    for f in files:
        f.unlink()
    log(f"{len(files)} fichier(s) efface(s).")
    return f"Carte videe. Retour possible avec la sauvegarde {m['file']}."


def do_delete_profile(name: str, log, delete_files: bool = False) -> str:
    p = store.get_profile(name)
    _set_desired(name, False)
    stop_server(p, log)
    store.delete_profile(name)
    discord.forget(name)
    if delete_files:
        import shutil
        d = Path(p["server_dir"])
        if d.exists() and len(d.parts) > 3:
            shutil.rmtree(d)
            log(f"Dossier supprime : {d}")
    return "Profil supprime."


# ------------------------------------------------------------------ actions groupees par jeu
_wave_token: dict[str, int] = {}


def launch_waves(key: str, items: list[tuple], first: int = 5, max_wait: float = 300) -> list[dict]:
    """Les 5 premiers serveurs tout de suite, les autres des que ceux-la repondent (5 min au plus) :
    11 cartes ARK lancees d'un coup saturent la machine. items = [(nom, type, libelle, fonction)]."""
    token = _wave_token[key] = _wave_token.get(key, 0) + 1
    wave: list[jobs.Job] = []

    def launch(item: tuple) -> dict:
        name, kind, label, fn = item
        try:
            job = jobs.start(name, kind, label, lambda log: fn(name, log))
            wave.append(job)
            return {"profile": name, "job": job.id}
        except jobs.JobBusy as e:
            return {"profile": name, "error": str(e)}

    out = [launch(i) for i in items[:first]]
    rest = items[first:]
    if rest:
        def later() -> None:
            end = time.time() + max_wait
            while time.time() < end and any(j.status == "running" for j in wave):
                time.sleep(1)
            for i in rest:
                if _wave_token.get(key) != token:  # une autre action groupee a pris le dessus
                    return
                launch(i)
        threading.Thread(target=later, name=f"vague-{key}", daemon=True).start()
    return out + [{"profile": i[0], "queued": True} for i in rest]

BULK = {"start": ("Demarrage", do_start), "restart": ("Redemarrage", do_restart),
        "stop": ("Arret", do_stop), "update": ("Mise a jour", do_update)}


def bulk(game: str, action: str) -> list[dict]:
    if action not in BULK:
        raise ValueError("Action inconnue.")
    label, fn = BULK[action]
    items = [(p["name"], action, label, fn) for p in store.list_profiles() if p["game"] == game and not p.get("closed")]
    return launch_waves(game, items, first=len(items) if action == "stop" else 5)
