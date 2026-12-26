import json
import tarfile
import threading
import time
from pathlib import Path

import pytest

from gdsweb import actions, backups, jobs, net, scheduler, steam, store
from gdsweb.games import adapter
from gdsweb.games import rust as rust_mod


# ---------------------------------------------------------------- store
def test_name_validation():
    assert store.validate_name("Mon_Rust-1") == "Mon_Rust-1"
    for bad in ("", "a b", "../x", "é", "x" * 33):
        with pytest.raises(ValueError):
            store.validate_name(bad)


def test_profile_roundtrip_and_defaults(rust_profile):
    p = store.get_profile("rust1")
    assert p["automation"]["anticrash"]["enabled"] is True
    store.update_profile("rust1", lambda q: q["fields"].update(ServerName="Test"))
    assert store.get_profile("rust1")["fields"]["ServerName"] == "Test"
    store.delete_profile("rust1")
    assert not store.profile_exists("rust1")


# ---------------------------------------------------------------- rust adapter
def test_rust_default_ports_avoid_used():
    a = adapter("rust")
    f = a.default_fields("x", {28015, 28016, 28017})
    assert f["Port"] == 28025 and f["QueryPort"] == 28026 and f["RCONPort"] == 28027
    assert f["RconPassword"].isalnum()


def test_rust_port_checks(rust_profile):
    a = adapter("rust")
    p = rust_profile
    with pytest.raises(ValueError):
        a.write_fields(p, {"QueryPort": p["fields"]["Port"]})
    with pytest.raises(ValueError):
        a.write_fields(p, {"RconPassword": "a/b"})
    # rien n'a ete applique apres un echec de validation
    assert p["fields"]["QueryPort"] == p["fields"]["Port"] + 1


def test_rust_start_spec(rust_profile):
    a = adapter("rust")
    p = rust_profile
    with pytest.raises(RuntimeError):
        a.start_spec(p)  # pas installe
    Path(p["server_dir"], "RustDedicated").write_text("")
    p["fields"]["ExtraArgs"] = '+server.pve true\n+server.url "http://a b"'
    spec = a.start_spec(p)
    args = spec.args
    assert args[args.index("+server.port") + 1] == str(p["fields"]["Port"])
    assert args[args.index("+rcon.web") + 1] == "1"
    assert "+server.pve" in args and "http://a b" in args
    assert "RustDedicated_Data/Plugins/x86_64" in spec.env["LD_LIBRARY_PATH"]


def test_server_cfg_written_before_start(rust_profile):
    a = adapter("rust")
    p = rust_profile
    p["fields"]["ServerName"] = 'Mon "serveur"'
    p["fields"]["Description"] = "ligne1\nligne2"
    a.before_start(p)
    cfg = a.server_cfg(p)
    text = cfg.read_text()
    assert "server.hostname \"Mon 'serveur'\"" in text
    assert 'server.description "ligne1 | ligne2"' in text
    rust_mod.cfg_set(cfg, "server.hostname", "Autre")
    assert rust_mod.cfg_get(cfg, "server.hostname") == "Autre"
    assert text.count("server.description") == 1


def test_rust_banlist_from_users_cfg(rust_profile):
    a = adapter("rust")
    cfg = a.users_cfg(rust_profile)
    cfg.parent.mkdir(parents=True, exist_ok=True)
    cfg.write_text('ownerid 76561198000000001 "moi" "admin"\nbanid 76561198000000002 "Tricheur" "aimbot"\n')
    assert a.banlist(rust_profile) == [{"id": "76561198000000002", "name": "Tricheur", "reason": "aimbot"}]
    with pytest.raises(ValueError):
        a.kick(rust_profile, "1; quit", "")


# ---------------------------------------------------------------- RCON WebSocket (faux serveur Rust)
@pytest.fixture
def fake_rust_rcon():
    from websockets.sync.server import serve

    received = []

    def handler(ws):
        if ws.request.path != "/secret123":
            ws.close()
            return
        for raw in ws:
            msg = json.loads(raw)
            received.append(msg["Message"])
            # bruit : un message de log sans Identifier correspondant
            ws.send(json.dumps({"Identifier": 0, "Message": "log...", "Type": "Generic"}))
            if msg["Message"] == "playerlist":
                out = json.dumps([{"SteamID": "76561198000000003", "DisplayName": "Joueur", "Ping": 42, "ConnectedSeconds": 120}])
            elif msg["Message"] == "serverinfo":
                out = json.dumps({"Hostname": "x", "Players": 1, "MaxPlayers": 50})
            else:
                out = "ok"
            ws.send(json.dumps({"Identifier": msg["Identifier"], "Message": out, "Type": "Generic"}))

    server = serve(handler, "127.0.0.1", 0)
    port = server.socket.getsockname()[1]
    t = threading.Thread(target=server.serve_forever, daemon=True)
    t.start()
    yield port, received
    server.shutdown()


def test_rust_rcon_and_players(rust_profile, fake_rust_rcon):
    port, received = fake_rust_rcon
    a = adapter("rust")
    p = rust_profile
    p["fields"].update(RCONPort=port, RconPassword="secret123")
    assert net.rust_rcon("127.0.0.1", port, "secret123", "status") == "ok"
    players = a.players(p)
    assert players[0]["name"] == "Joueur" and players[0]["id"] == "76561198000000003"
    assert a.player_count(p) == 1
    a.kick(p, "76561198000000003", 'pas "gentil"')
    assert received[-1] == "kick 76561198000000003 \"pas 'gentil'\""
    assert a.is_ready(p)


# ---------------------------------------------------------------- sauvegardes
def _make_world(p):
    a = adapter("rust")
    d = a.identity_dir(p)
    (d / "logs").mkdir(parents=True)
    (d / "logs" / "big.log").write_text("x" * 1000)
    (d / "proceduralmap.1.4000.sav").write_text("monde-v1")
    cfg = Path(p["server_dir"]) / "oxide" / "config"
    cfg.mkdir(parents=True)
    (cfg / "Kits.json").write_text("{}")
    return d


def test_backup_create_restore_prune(rust_profile):
    p = rust_profile
    a = adapter("rust")
    d = _make_world(p)
    m = backups.create(p, a, log=lambda _m: None)
    with tarfile.open(backups.backup_dir(p) / m["file"]) as t:
        names = t.getnames()
    assert any(n.endswith("proceduralmap.1.4000.sav") for n in names)
    assert not any("logs" in Path(n).parts for n in names), "les journaux ne doivent pas etre sauvegardes"
    (d / "proceduralmap.1.4000.sav").write_text("monde-casse")
    (d / "nouveau.txt").write_text("a effacer")
    backups.restore(p, a, m["file"], log=lambda _m: None)
    assert (d / "proceduralmap.1.4000.sav").read_text() == "monde-v1"
    assert not (d / "nouveau.txt").exists()
    reasons = [b["reason"] for b in backups.list_backups(p)]
    assert "avant-restauration" in reasons
    with pytest.raises(ValueError):
        backups.delete(p, "../../etc/passwd")
    for _ in range(3):
        time.sleep(1.05)
        backups.create(p, a, reason="auto", log=lambda _m: None)
    assert backups.prune(p, keep=1, log=lambda _m: None) == 2
    assert len([b for b in backups.list_backups(p) if b["reason"] == "auto"]) == 1


def test_restore_rejects_corrupted_archive(rust_profile):
    p = rust_profile
    a = adapter("rust")
    _make_world(p)
    m = backups.create(p, a, log=lambda _m: None)
    f = backups.backup_dir(p) / m["file"]
    f.write_bytes(f.read_bytes()[:-10] + b"0123456789")
    with pytest.raises(RuntimeError, match="SHA-256"):
        backups.restore(p, a, m["file"], log=lambda _m: None)


# ---------------------------------------------------------------- actions + anticrash
def test_start_stop_and_desired_state(rust_profile, clean_data, monkeypatch):
    p = rust_profile
    Path(p["server_dir"], "RustDedicated").write_text("")
    monkeypatch.setattr(type(adapter("rust")), "is_ready", lambda self, p: True)
    monkeypatch.setattr(type(adapter("rust")), "stop_graceful", lambda self, p, log: False)
    msg = actions.do_start("rust1", lambda _m: None)
    assert msg == "Serveur en ligne."
    assert store.get_profile("rust1")["desired_running"] is True
    assert clean_data.states["gds-rust1"] == "active"
    actions.do_stop("rust1", lambda _m: None)
    assert store.get_profile("rust1")["desired_running"] is False
    assert clean_data.states["gds-rust1"] == "inactive"


def test_restart_validates_config_before_stopping(rust_profile, clean_data):
    p = rust_profile
    clean_data.states["gds-rust1"] = "active"
    # pas d'executable -> start_spec echoue -> le serveur ne doit PAS etre arrete
    with pytest.raises(RuntimeError):
        actions.do_restart("rust1", lambda _m: None)
    assert clean_data.states["gds-rust1"] == "active"


def test_anticrash_restarts_then_gives_up(rust_profile, clean_data, monkeypatch):
    Path(rust_profile["server_dir"], "RustDedicated").write_text("")
    store.update_profile("rust1", lambda q: q.update(desired_running=True))
    monkeypatch.setattr(type(adapter("rust")), "is_ready", lambda self, p: True)
    notes = []
    monkeypatch.setattr(actions, "notify", lambda p, t, d="", level="info": notes.append(t))
    for i in range(3):
        clean_data.states["gds-rust1"] = "failed"
        scheduler.tick()
        job = jobs.running_for("rust1")
        assert job is not None
        jobs.wait(job, 10)
    assert len(clean_data.started) == 3
    clean_data.states["gds-rust1"] = "failed"
    scheduler.tick()
    assert jobs.running_for("rust1") is None
    assert "Anticrash : abandon" in notes
    assert len(clean_data.started) == 3


def test_anticrash_ignores_voluntary_stop(rust_profile, clean_data):
    clean_data.states["gds-rust1"] = "inactive"
    scheduler.tick()
    assert jobs.running_for("rust1") is None and not clean_data.started


# ---------------------------------------------------------------- demarrage automatique
def _autostart_profile(p, **cfg):
    Path(p["server_dir"], "RustDedicated").write_text("")
    store.update_profile("rust1", lambda q: q["automation"]["autostart"].update(cfg))


def test_autostart_off_by_default(rust_profile, clean_data):
    _autostart_profile(rust_profile)
    assert scheduler.autostart() == [] and not clean_data.started


def test_autostart_starts_like_the_button(rust_profile, clean_data, monkeypatch):
    monkeypatch.setattr(type(adapter("rust")), "is_ready", lambda self, p: True)
    _autostart_profile(rust_profile, enabled=True)
    # un abandon de l'anticrash avant le redemarrage de la machine ne doit pas bloquer
    store.update_state("rust1", crash_gave_up=True, crash_restarts=[time.time()] * 3)
    assert scheduler.autostart() == ["rust1"]
    job = jobs.running_for("rust1")
    if job:
        jobs.wait(job, 10)
    assert [u for u, _ in clean_data.started] == ["gds-rust1"]
    assert store.get_profile("rust1")["desired_running"] is True  # anticrash actif ensuite
    assert store.get_state("rust1")["crash_gave_up"] is False
    assert scheduler.autostart() == []  # deja en marche : jamais relance
    assert len(clean_data.started) == 1


def test_autostart_only_if_running_and_closed(rust_profile, clean_data, monkeypatch):
    monkeypatch.setattr(type(adapter("rust")), "is_ready", lambda self, p: True)
    _autostart_profile(rust_profile, enabled=True, only_if_running=True)
    assert scheduler.autostart() == []  # arrete volontairement
    store.update_profile("rust1", lambda q: q.update(desired_running=True, closed=True))
    assert scheduler.autostart() == []  # profil ferme
    store.update_profile("rust1", lambda q: q.update(closed=False))
    assert scheduler.autostart() == ["rust1"]
    job = jobs.running_for("rust1")
    if job:
        jobs.wait(job, 10)


def test_autostart_runs_before_anticrash(rust_profile, clean_data, monkeypatch):
    """Boucle reelle : apres un redemarrage de la machine, un seul lancement et pas de fausse
    alerte de plantage."""
    monkeypatch.setattr(type(adapter("rust")), "is_ready", lambda self, p: True)
    monkeypatch.setattr(scheduler, "BOOT_DELAY", 0.05)
    monkeypatch.setattr(scheduler, "TICK", 0.2)
    notes = []
    monkeypatch.setattr(actions, "notify", lambda p, t, d="", level="info": notes.append(t))
    _autostart_profile(rust_profile, enabled=True)
    store.update_profile("rust1", lambda q: (q.update(desired_running=True),
                                             q["automation"]["auto_backup"].update(enabled=False)))
    scheduler.start()
    try:
        time.sleep(1)
    finally:
        scheduler.stop()
        scheduler._thread.join(5)
    assert len(clean_data.started) == 1
    assert notes == ["Serveur en ligne"]


def test_daily_restart_window():
    from datetime import datetime
    p = {"automation": {"daily_restart": {"enabled": True, "time": "03:55", "warn_minutes": [15, 5, 1]}}}
    assert scheduler._restart_due(p, datetime(2026, 1, 1, 3, 40, 30))[0]
    assert not scheduler._restart_due(p, datetime(2026, 1, 1, 3, 50))[0]
    assert not scheduler._restart_due(p, datetime(2026, 1, 1, 3, 39))[0]


def test_restart_warnings_reach_discord_even_without_rcon(rust_profile, clean_data, monkeypatch):
    sent = []
    monkeypatch.setattr(actions.net, "discord_send", lambda hook, title, text="", level="info", image=None: sent.append((title, text)))
    a = type(actions.adapter("rust"))

    def no_rcon(self, p, m):
        raise OSError("RCON injoignable")
    monkeypatch.setattr(a, "say", no_rcon)
    monkeypatch.setattr(a, "start_spec", lambda self, p: None)
    monkeypatch.setattr(actions, "stop_server", lambda p, log: None)
    monkeypatch.setattr(actions, "do_start", lambda n, log: "ok")
    clean_data.states["gds-rust1"] = "active"

    class Log:
        waits = []

        def __call__(self, m):
            pass

        def sleep(self, s):
            self.waits.append(s)
    store.update_profile("rust1", lambda q: q["discord"].update(webhook="https://discord.com/api/webhooks/x"))
    actions.do_restart("rust1", Log(), warn=[15, 5, 1])
    assert sent == [("rust1 - Redemarrage annonce", "Le serveur redemarre dans 15 minutes."),
                    ("rust1 - Redemarrage annonce", "Le serveur redemarre dans 5 minutes."),
                    ("rust1 - Redemarrage annonce", "Le serveur redemarre dans 1 minute."),
                    ("rust1 - Redemarrage du serveur", "Redemarrage du serveur en cours...")]
    assert Log.waits == [600, 240, 60]
    sent.clear()
    store.update_profile("rust1", lambda q: q["discord"].update(messages={"restart_soon": "On revient ! ({minutes} min)"}))
    actions.do_restart("rust1", Log(), warn=[5])
    assert sent[0][1] == "On revient ! (5 min)"


def test_update_resumes_after_machine_reboot(rust_profile, clean_data, monkeypatch):
    from datetime import datetime
    now = datetime.now().replace(hour=4, minute=25, second=5)
    calls, gate = [], threading.Event()

    def mut(q):
        q["desired_running"] = True
        q["automation"]["daily_restart"].update(enabled=True, time="04:30", warn_minutes=[5])
        q["automation"]["autostart"].update(enabled=True, only_if_running=True)
    store.update_profile("rust1", mut)
    clean_data.states["gds-rust1"] = "active"
    monkeypatch.setattr(actions, "do_restart", lambda n, log, **k: gate.wait(5) and calls.append("restart") or "ok")
    scheduler.tick(now)
    job = jobs.running_for("rust1")
    assert job.kind == "daily_restart" and store.get_state("rust1")["daily_restart_pending"]
    gate.set()
    jobs.wait(job, 5)
    assert calls == ["restart"] and not store.get_state("rust1")["daily_restart_pending"]

    # coupe par la machine : l'etat est reste « en cours », le serveur est arrete
    def broken(n, log):
        calls.append("install")
        raise RuntimeError("steam")
    monkeypatch.setattr(actions, "do_install", broken)
    monkeypatch.setattr(actions, "do_start", lambda n, log: calls.append("start") or "ok")
    clean_data.states["gds-rust1"] = "inactive"
    for pending, expected in ((datetime.now().strftime("%Y-%m-%d"), ["install", "start"]), ("2020-01-01", ["start"])):
        calls.clear()
        store.update_state("rust1", daily_restart_pending=pending)
        assert scheduler.autostart() == ["rust1"]
        for _ in range(50):
            if not jobs.running_for("rust1"):
                break
            time.sleep(0.05)
        assert calls == expected


def test_job_exclusive_per_profile():
    ev = threading.Event()
    j = jobs.start("a", "x", "X", lambda log: ev.wait(5))
    with pytest.raises(jobs.JobBusy):
        jobs.start("a", "y", "Y", lambda log: None)
    ev.set()
    jobs.wait(j, 5)
    assert j.status == "ok"


# ---------------------------------------------------------------- steam
def test_steam_buildids(tmp_path, monkeypatch):
    (tmp_path / "steamapps").mkdir()
    (tmp_path / "steamapps" / "appmanifest_258550.acf").write_text('"AppState"\n{\n\t"buildid"\t\t"1234"\n}')
    assert steam.installed_buildid(tmp_path, "258550") == "1234"
    out = '"258550" { "depots" { "branches" { "public" { "buildid" "5678" "timeupdated" "1" } "staging" { "buildid" "9" } } } }'
    monkeypatch.setattr(steam, "_run_steamcmd", lambda args, log, timeout=0: (0, out))
    assert steam.latest_buildid("258550") == "5678"


def test_app_update_requires_success_line(tmp_path, monkeypatch):
    monkeypatch.setattr(steam, "_run_steamcmd", lambda args, log, timeout=0: (0, "ERROR! Timed out"))
    with pytest.raises(RuntimeError):
        steam.app_update("258550", tmp_path, lambda _m: None)
    calls = []

    def fake(args, log, timeout=0):
        calls.append(args)
        if len(calls) == 1:
            return 0, "Error! App '258550' state is 0x6 after update job."
        return 0, "Success! App '258550' fully installed."
    (tmp_path / "steamapps").mkdir()
    (tmp_path / "steamapps" / "appmanifest_258550.acf").write_text('"buildid" "1"')
    monkeypatch.setattr(steam, "_run_steamcmd", fake)
    steam.app_update("258550", tmp_path, lambda _m: None)
    assert "validate" in calls[1]
    assert not (tmp_path / "steamapps" / "appmanifest_258550.acf").exists()


# ---------------------------------------------------------------- oxide / plugins
def test_plugins_enable_disable(rust_profile):
    p = rust_profile
    with pytest.raises(RuntimeError):
        rust_mod.install_plugin_bytes(p, "Kits.cs", b"//")
    dll = rust_mod.oxide_dll(p)
    dll.parent.mkdir(parents=True)
    dll.write_text("")
    assert rust_mod.install_plugin_bytes(p, "Kits.cs", b"//") == "Kits"
    rust_mod.set_plugin_enabled(p, "Kits.cs", False)
    assert rust_mod.list_plugins(p)[0]["enabled"] is False
    rust_mod.set_plugin_enabled(p, "Kits", True)
    assert rust_mod.list_plugins(p)[0]["enabled"] is True
    with pytest.raises(ValueError):
        rust_mod.install_plugin_bytes(p, "../../evil.cs", b"")
    rust_mod.delete_plugin(p, "Kits.cs")
    assert rust_mod.list_plugins(p) == []


def test_copy_tree_preserves_user_configs(tmp_path):
    src, dst = tmp_path / "s", tmp_path / "d"
    (src / "oxide" / "config").mkdir(parents=True)
    (src / "oxide" / "config" / "x.json").write_text("nouveau")
    (src / "a.dll").write_text("v2")
    (dst / "oxide" / "config").mkdir(parents=True)
    (dst / "oxide" / "config" / "x.json").write_text("reglages")
    (dst / "a.dll").write_text("v1")
    rust_mod._copy_tree_preserving(src, dst)
    assert (dst / "oxide" / "config" / "x.json").read_text() == "reglages"
    assert (dst / "a.dll").read_text() == "v2"


# ---------------------------------------------------------------- FS25
def test_fs25_xml_sync_only_existing_tags(tmp_path):
    a = adapter("fs25")
    p = {"name": "fs", "game": "fs25", "server_dir": str(tmp_path), "fields": a.default_fields("fs", set())}
    xml = a.xml_path(p)
    xml.parent.mkdir(parents=True)
    xml.write_text('<server><initial_admin><username>admin</username><passphrase>old</passphrase></initial_admin><webserver port="8080"/></server>')
    a.write_fields(p, {"WebPort": 8090, "WebAdminPassword": "neuf"})
    text = xml.read_text()
    assert 'port="8090"' in text and "<passphrase>neuf</passphrase>" in text
    with pytest.raises(ValueError):
        a.write_fields(p, {"SavegameIndex": 30})
    assert a.backup_sources(p)[0].name == "savegame1"


# ---------------------------------------------------------------- arret avant mise a jour
def _fake_steam(calls, fail_first_with=None):
    def fake(app_id, install_dir, log, login="anonymous", windows_platform=False, validate=False):
        calls.append(validate)
        if fail_first_with is not None and len(calls) == 1:
            raise fail_first_with
        return {"before": "1", "after": "2", "changed": True}
    return fake


@pytest.fixture
def updatable(rust_profile, clean_data, monkeypatch):
    Path(rust_profile["server_dir"], "RustDedicated").write_text("")
    R = type(adapter("rust"))
    monkeypatch.setattr(R, "is_ready", lambda self, p: True)
    monkeypatch.setattr(R, "stop_graceful", lambda self, p, log: False)
    monkeypatch.setattr(actions, "RETRY_DELAY", 0)
    monkeypatch.setattr(actions, "notify", lambda p, t, d="", level="info": clean_data.notes.append(t))
    clean_data.notes = []
    return clean_data


def test_install_stops_running_server_then_restarts_it(updatable, monkeypatch):
    calls, order = [], []
    updatable.states["gds-rust1"] = "active"
    real_stop = updatable.stop
    monkeypatch.setattr(updatable, "stop", lambda u: (order.append("stop"), real_stop(u)))
    monkeypatch.setattr(steam, "app_update", lambda *a, **k: (order.append("steamcmd"), _fake_steam(calls)(*a, **k))[1])
    actions.do_install("rust1", lambda _m: None)
    assert order == ["stop", "steamcmd"]
    assert updatable.states["gds-rust1"] == "active" and len(updatable.started) == 1
    assert "Arret pour mise a jour" in updatable.notes


def test_install_kills_game_process_started_outside_gds(updatable, monkeypatch):
    """Le cas du code 8 : RustDedicated tourne mais pas dans l'unite systemd de GdS."""
    alive = {4242}
    sent = []

    def sig(pids, s):
        sent.append(s)
        alive.clear()
    monkeypatch.setattr(actions.process, "processes_in", lambda d: sorted(alive))
    monkeypatch.setattr(actions.process, "signal_pids", sig)
    seen_at_update = []
    calls = []

    def fake(*a, **k):
        seen_at_update.append(sorted(alive))
        return _fake_steam(calls)(*a, **k)
    monkeypatch.setattr(steam, "app_update", fake)
    actions.do_install("rust1", lambda _m: None)
    assert sent == [actions.signal.SIGTERM]
    assert seen_at_update == [[]]  # SteamCMD ne demarre qu'une fois le processus mort
    assert len(updatable.started) == 1  # il tournait : il est relance par GdS


def test_install_refuses_when_process_cannot_be_killed(updatable, monkeypatch):
    monkeypatch.setattr(actions.process, "processes_in", lambda d: [4242])
    monkeypatch.setattr(actions.process, "signal_pids", lambda pids, s: None)
    monkeypatch.setattr(actions, "_wait_pids_gone", lambda p, s: [4242])
    monkeypatch.setattr(steam, "app_update", lambda *a, **k: pytest.fail("SteamCMD lance malgre le processus"))
    with pytest.raises(RuntimeError, match="4242"):
        actions.do_install("rust1", lambda _m: None)


def test_steamcmd_failure_is_retried_with_validate(updatable, monkeypatch):
    calls = []
    monkeypatch.setattr(steam, "app_update", _fake_steam(calls, steam.SteamCmdError("code 8", 8, True)))
    actions.do_install("rust1", lambda _m: None)
    assert calls == [False, True]
    assert "Mise a jour : nouvelle tentative" in updatable.notes


def test_steam_login_failure_is_not_retried(updatable, monkeypatch):
    calls = []
    monkeypatch.setattr(steam, "app_update", _fake_steam(calls, steam.SteamCmdError("login", 5, False)))
    with pytest.raises(steam.SteamCmdError):
        actions.do_install("rust1", lambda _m: None)
    assert calls == [False]


def test_failed_update_still_restarts_server(updatable, monkeypatch):
    updatable.states["gds-rust1"] = "active"

    def boom(*a, **k):
        raise steam.SteamCmdError("code 8", 8, True)
    monkeypatch.setattr(steam, "app_update", boom)
    with pytest.raises(steam.SteamCmdError):
        actions.do_install("rust1", lambda _m: None)
    assert updatable.states["gds-rust1"] == "active"
    assert "Mise a jour echouee" in updatable.notes


def test_processes_in_finds_own_process(tmp_path):
    import os
    import sys
    if not sys.platform.startswith("linux"):
        pytest.skip("Linux seulement")
    from gdsweb import process
    exe_dir = Path(os.path.realpath(sys.executable)).parent
    assert process.processes_in(tmp_path) == []
    # le processus courant est exclu, mais un enfant lance depuis ce dossier est trouve
    import subprocess
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
    try:
        time.sleep(0.3)
        assert child.pid in process.processes_in(exe_dir)
    finally:
        child.kill()
        child.wait()
