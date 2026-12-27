"""Palworld, ARK et Conan : fichiers de config, pilotage (faux serveurs), sauvegardes, automatisations."""
import base64
import json
import socketserver
import sqlite3
import struct
import threading
import time
from datetime import datetime
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from gdsweb import actions, auth, backups, ini, jobs, net, proton, scheduler, store
from gdsweb.games import adapter
from gdsweb.games.palworld import parse_options
from gdsweb.main import app

H = {"X-GDS": "1"}


def quiet(_m):
    pass


def make(game, tmp_path, name="s1"):
    a = adapter(game)
    d = tmp_path / name
    d.mkdir()
    store.save_profile(store._with_defaults({"name": name, "game": game, "server_dir": str(d),
                                             "fields": a.default_fields(name, set())}))
    return a, store.get_profile(name)


def put(path: Path, content="x"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    return path


@pytest.fixture
def client():
    auth.set_password("motdepasse1")
    with TestClient(app) as c:
        c.post("/api/login", json={"password": "motdepasse1"})
        yield c


@pytest.fixture
def rcon():
    """Vrai serveur TCP qui parle le protocole RCON Source."""
    seen = []

    class Handler(socketserver.BaseRequestHandler):
        def packet(self, i, t, body):
            d = struct.pack("<ii", i, t) + body.encode() + b"\0\0"
            self.request.sendall(struct.pack("<i", len(d)) + d)

        def handle(self):
            while True:
                head = self.request.recv(4)
                if len(head) < 4:
                    return
                data = self.request.recv(struct.unpack("<i", head)[0])
                i, t = struct.unpack("<ii", data[:8])
                body = data[8:-2].decode()
                if t == 3:
                    self.packet(i, 0, "")  # paquet vide avant la reponse, comme certains serveurs
                    self.packet(i if body == "bon" else -1, 2, "")
                else:
                    seen.append(body)
                    self.packet(i, 0, "0. Bob Le Grand, 0002abcdef\n" if body == "ListPlayers" else
                                "Idx | Char name | Player name | User ID | Platform ID\n0 | Conan | Bob | U123 | 765"
                                if body == "listplayers" else "ok")

    srv = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    yield srv.server_address[1], seen
    srv.shutdown()


# ---------------------------------------------------------------- ini
def test_ini_sections_and_encodings(tmp_path):
    f = put(tmp_path / "a.ini", "[A]\nX=1\n\n[B]\nX=2\n")
    ini.update(f, [("B", "X", "3"), ("A", "Y", "é\nZ=9"), ("C", "N", "1")])
    t = ini.read_text(f)
    assert ini.get_key(t, "X", "A") == "1" and ini.get_key(t, "X", "B") == "3" and ini.get_key(t, "N", "C") == "1"
    assert ini.get_key(t, "Z") is None and ini.get_key(t, "Y") == "é Z=9"  # pas d'injection de ligne
    assert f.read_bytes()[:3] == b"\xef\xbb\xbf"
    f.write_bytes("[A]\nX=é\n".encode("utf-16"))  # reecrit par le jeu en UTF-16
    ini.update(f, [("A", "Y", "2")])
    assert f.read_bytes()[:2] == b"\xff\xfe" and ini.get_key(ini.read_text(f), "X") == "é"


# ---------------------------------------------------------------- Palworld
DEFAULT_PAL = '[/Script/Pal.PalGameWorldSettings]\nOptionSettings=(Difficulty=None,ExpRate=1.000000,bIsPvP=False,' \
              'ServerName="Default, Server",AdminPassword="",CrossplayPlatforms=(Steam,Xbox),PublicPort=8211,DeathPenalty=All)\n'


def test_palworld_ini_roundtrip(tmp_path):
    a, p = make("palworld", tmp_path)
    put(Path(p["server_dir"]) / "DefaultPalWorldSettings.ini", DEFAULT_PAL)
    put(Path(p["server_dir"]) / "PalServer.sh")
    assert a.read_fields(p)["ExpRate"] == 1.0 and a.read_fields(p)["DeathPenalty"] == "All"
    a.write_fields(p, {"ServerName": 'Le "beau", serveur', "ExpRate": "2,5", "bIsPvP": True})
    a.before_start(p)
    opts = parse_options(ini.read_text(a.ini_path(p)))
    assert opts["ServerName"] == "\"Le 'beau', serveur\"" and opts["ExpRate"] == "2.5" and opts["bIsPvP"] == "True"
    assert opts["CrossplayPlatforms"] == "(Steam,Xbox)" and opts["DeathPenalty"] == "All"
    assert opts["RESTAPIEnabled"] == "True" and "QueryPort" not in opts
    with pytest.raises(ValueError):
        a.write_fields(p, {"RESTAPIEnabled": False})
    with pytest.raises(ValueError):
        a.write_fields(p, {"DeathPenalty": "Autre"})


def test_palworld_api_uses_settings_from_last_start(tmp_path):
    a, p = make("palworld", tmp_path)
    calls = []

    class Api(BaseHTTPRequestHandler):
        def answer(self):
            calls.append((self.command, self.path, self.headers["Authorization"],
                          self.rfile.read(int(self.headers.get("Content-Length") or 0))))
            body = json.dumps({"players": [{"name": "Bob", "userId": "steam_1", "level": 5, "ping": 12.3}]}).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        do_GET = do_POST = answer

        def log_message(self, *a):
            pass

    srv = HTTPServer(("127.0.0.1", 0), Api)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        p["fields"].update(RESTAPIPort=srv.server_port, AdminPassword="secret")
        a.before_start(p)
        p["fields"].update(RESTAPIPort=1, AdminPassword="nouveau")  # change pendant que le serveur tourne
        assert a.players(p)[0]["id"] == "steam_1" and a.is_ready(p)
        assert a.stop_graceful(p, quiet)
        assert [c[1] for c in calls[-2:]] == ["/v1/api/save", "/v1/api/shutdown"]
        assert calls[0][2] == "Basic " + base64.b64encode(b"admin:secret").decode()
    finally:
        srv.shutdown()


def test_palworld_backup_and_restore(tmp_path):
    a, p = make("palworld", tmp_path)
    with pytest.raises(RuntimeError):
        backups.create(p, a, log=quiet)
    world = Path(p["server_dir"]) / "Pal/Saved/SaveGames/0/ABC"
    put(world / "Level.sav", "monde1")
    put(world / "Players/1.sav", "joueur")
    put(world / "backup/vieux.sav", "interne")
    m = backups.create(p, a, log=quiet)
    put(world / "Level.sav", "monde2")
    backups.restore(p, a, m["file"], log=quiet)
    assert (world / "Level.sav").read_text() == "monde1" and (world / "Players/1.sav").exists()
    assert (world / "backup/vieux.sav").exists()  # copies internes du jeu jamais effacees
    assert "intactes" in backups.verify(p, quiet)


# ---------------------------------------------------------------- ARK
def test_source_rcon(rcon):
    port, seen = rcon
    assert net.source_rcon("127.0.0.1", port, "bon", "SaveWorld") == "ok" and seen == ["SaveWorld"]
    with pytest.raises(PermissionError):
        net.source_rcon("127.0.0.1", port, "faux", "x")


def ark_server(tmp_path, monkeypatch, name="s1"):
    a, p = make("ark", tmp_path, name)
    put(a.bin_dir(p) / "ArkAscendedServer.exe")
    monkeypatch.setattr(proton, "installed", lambda: True)
    return a, p


def test_ark_start_command_and_ini(tmp_path, monkeypatch, rcon):
    a, p = ark_server(tmp_path, monkeypatch)
    put(a.bin_dir(p) / "steamclient64.dll")
    a.write_fields(p, {"SessionName": "Île à moi", "Mods": "111, 222,111", "DisabledMods": "222,333", "ClusterId": "qc"})
    p["fields"].update(RCONPort=rcon[0], AdminPassword="bon")
    spec = a.start_spec(p)
    assert spec.args[0] == "run" and spec.args[1].endswith("ArkAscendedServer.exe")
    assert spec.args[2].startswith("TheIsland_WP?listen") and "-mods=111,222" in spec.args
    assert any(x.startswith("-ClusterDirOverride=Z:") for x in spec.args)
    assert p["fields"]["DisabledMods"] == "333"
    a.before_start(p)
    t = ini.read_text(a.gus(p))
    assert ini.get_key(t, "SessionName", "SessionSettings") == "Île à moi"
    assert ini.get_key(t, "ActiveMods", "ServerSettings") == "111,222"
    assert not (a.bin_dir(p) / "steamclient64.dll").exists()
    assert a.players(p) == [{"id": "0002abcdef", "name": "Bob Le Grand"}] and a.is_ready(p)
    put(a.bin_dir(p) / "AsaApiLoader.exe")
    assert a.start_spec(p).args[1].endswith("AsaApiLoader.exe")
    p["fields"]["AsaApiDisabled"] = True
    assert a.start_spec(p).args[1].endswith("ArkAscendedServer.exe")


def test_ark_chat(tmp_path):
    a, p = make("ark", tmp_path)
    put(a.saved(p) / "Logs/ServerGame.1.log",
        "[2026.01.01-01.01.01:111][ 0]2026.01.01_01.01.01: Bob (Bobby): salut\n"
        "[2026.01.01-01.01.02:111][ 0]2026.01.01_01.01.02: Bob joined this ARK!\n")
    assert [(m["player"], m["message"]) for m in a.chat(p)] == [("Bob (Bobby)", "salut")]


def test_ark_clear_map_keeps_a_backup(tmp_path, clean_data):
    a, p = make("ark", tmp_path)
    d = a.saved(p) / "SavedArks/TheIsland_WP"
    put(d / "TheIsland_WP.ark", "monde")
    put(d / "1.arkprofile")
    clean_data.states["gds-s1"] = "active"
    with pytest.raises(RuntimeError):
        actions.do_clear_map("s1", quiet)
    clean_data.states["gds-s1"] = "inactive"
    actions.do_clear_map("s1", quiet)
    assert not list(d.iterdir())
    backups.restore(p, a, backups.list_backups(p)[0]["file"], log=quiet)
    assert (d / "TheIsland_WP.ark").read_text() == "monde" and (d / "1.arkprofile").exists()


def test_ark_assistant(client, tmp_path, clean_data):
    a, p = make("ark", tmp_path)
    u = "/api/profiles/s1/ark/setting"
    for body in ({"op": "stack", "class": "PrimalItemResource_Wood_C", "value": "500"},
                 {"op": "stack", "class": "PrimalItemResource_Wood_C", "value": "900"},
                 {"op": "stat", "class": "PerLevelStatsMultiplier_Player", "index": 7, "value": "2,5"},
                 {"op": "engram_hide", "class": "EngramEntry_Bola_C"}):
        assert client.post(u, json=body, headers=H).status_code == 200
    t = ini.read_text(a.game_ini(p))
    assert t.count("ConfigOverrideItemMaxQuantity") == 1 and "MaxItemQuantity=900" in t
    assert "PerLevelStatsMultiplier_Player[7]=2.5" in t and "EngramEntry_Bola_C" in t
    client.post(u, json={"op": "engram_show", "class": "EngramEntry_Bola_C"}, headers=H)
    assert "EngramEntry_Bola_C" not in ini.read_text(a.game_ini(p))
    gus = {"op": "setting", "file": "GameUserSettings", "section": "ServerSettings", "class": "XPMultiplier", "value": "3"}
    clean_data.states["gds-s1"] = "active"
    assert client.post(u, json=gus, headers=H).status_code == 400  # ARK l'ecraserait a l'arret
    clean_data.states["gds-s1"] = "inactive"
    assert client.post(u, json=gus, headers=H).status_code == 200
    assert client.post(u, json={**gus, "section": "A]\n[B"}, headers=H).status_code == 400


def test_raw_file_edit_updates_profile_without_losing_pending_change(client, tmp_path):
    a, p = make("ark", tmp_path)
    a.before_start(p)
    client.put("/api/profiles/s1/fields", json={"values": {"SessionName": "En attente"}}, headers=H)
    text = client.get("/api/profiles/s1/files/GameUserSettings.ini").json()["content"]
    new = ini.set_key(text, "ServerSettings", "ServerAdminPassword", "modifie")
    assert client.put("/api/profiles/s1/files/GameUserSettings.ini", json={"content": new}, headers=H).status_code == 200
    f = store.get_profile("s1")["fields"]
    assert f["AdminPassword"] == "modifie" and f["SessionName"] == "En attente"


def test_ark_mods_and_sync(client, tmp_path):
    make("ark", tmp_path, "s1")
    make("ark", tmp_path, "s2")
    u = "/api/profiles/s1/mods/id"
    for body in ({"op": "add", "id": "11", "label": "Super mod"}, {"op": "add", "id": "22"}, {"op": "disable", "id": "22"}):
        assert client.post(u, json=body, headers=H).status_code == 200
    assert client.get("/api/profiles/s1/mods").json()["mods"] == [
        {"id": "11", "enabled": True, "name": "Super mod"}, {"id": "22", "enabled": False, "name": ""}]
    assert client.post("/api/profiles/s1/ark/sync-mods", json={"targets": ["s2"]}, headers=H).status_code == 200
    f = store.get_profile("s2")["fields"]
    assert (f["Mods"], f["DisabledMods"]) == ("11", "22")


# ---------------------------------------------------------------- Conan
def test_conan_settings_players_and_live_database_backup(tmp_path, rcon):
    a, p = make("conan", tmp_path)
    with pytest.raises(ValueError):
        a.write_fields(p, {"QueryPort": p["fields"]["Port"] + 1})
    p["fields"].update(RCONPort=rcon[0], RconPassword="bon", HarvestAmountMultiplier=3.0)
    a.before_start(p)
    assert ini.get_key(ini.read_text(a.ini_path(p, "ServerSettings.ini")), "HarvestAmountMultiplier") == "3.0"
    assert a.players(p) == [{"id": "U123", "name": "Conan"}]
    db = sqlite3.connect(a.saved(p) / "game.db")
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("CREATE TABLE t(x)")
    db.execute("INSERT INTO t VALUES (42)")
    db.commit()  # encore dans le journal -wal, base ouverte comme quand le serveur tourne
    m = backups.create(p, a, log=quiet)
    db.execute("DELETE FROM t")
    db.commit()
    db.close()
    backups.restore(p, a, m["file"], log=quiet)
    db = sqlite3.connect(a.saved(p) / "game.db")
    assert db.execute("SELECT x FROM t").fetchall() == [(42,)]
    db.close()


# ---------------------------------------------------------------- commun
@pytest.mark.parametrize("game", ["palworld", "ark", "conan", "rust", "fs25"])
def test_every_game_opens_and_saves_its_own_form(client, game):
    """Ce que fait la page : ouvrir le profil puis « Enregistrer » sans rien changer."""
    assert client.post("/api/profiles", json={"game": game, "name": "Un"}, headers=H).status_code == 200
    d = client.get("/api/profiles/Un").json()
    r = client.put("/api/profiles/Un/fields", json={"values": d["values"]}, headers=H)
    assert r.status_code == 200, r.text
    assert client.get("/api/profiles/Un/mods").status_code == 200
    # un 2e serveur du meme jeu ne doit jamais partager un port
    client.post("/api/profiles", json={"game": game, "name": "Deux"}, headers=H)
    v = client.get("/api/profiles/Deux").json()["values"]
    assert client.put("/api/profiles/Deux/fields", json={"values": v}, headers=H).status_code == 200


def test_delayed_stop_can_be_cancelled(client, tmp_path, clean_data, monkeypatch):
    a, _ = make("palworld", tmp_path)
    said = []
    notes = []
    monkeypatch.setattr(type(a), "say", lambda self, p, m: said.append(m))
    monkeypatch.setattr(actions, "notify", lambda p, t, d="", level="info", minutes=None: notes.append((t, minutes)))
    store.update_profile("s1", lambda q: q.update(desired_running=True))
    clean_data.states["gds-s1"] = "active"
    jid = client.post("/api/profiles/s1/action", json={"action": "stop", "delay": 5}, headers=H).json()["job"]
    for _ in range(50):
        if jobs.get(jid).cancellable:
            break
        time.sleep(0.05)
    assert client.post(f"/api/jobs/{jid}/cancel", headers=H).status_code == 200
    jobs.wait(jobs.get(jid), 5)
    assert clean_data.states["gds-s1"] == "active" and store.get_profile("s1")["desired_running"] is True
    assert said == ["Arret du serveur dans 5 minutes.", "Arret du serveur annule."]
    assert notes == [("Arret annonce", 5), ("Arret du serveur annule", None)]


def test_bulk_start_in_waves():
    gate, started = threading.Event(), []

    def run(name, log):
        started.append(name)
        gate.wait(5)
    out = actions.launch_waves("test", [(f"v{i}", "start", "x", run) for i in range(7)])
    time.sleep(0.3)
    assert len(started) == 5 and [o["profile"] for o in out if o.get("queued")] == ["v5", "v6"]
    gate.set()
    for _ in range(60):
        if len(started) == 7:
            break
        time.sleep(0.1)
    assert len(started) == 7


def test_announces_summary_and_frozen_server(tmp_path, clean_data, monkeypatch):
    a, _ = make("palworld", tmp_path)
    said, notes = [], []
    monkeypatch.setattr(type(a), "say", lambda self, p, m: said.append(m))
    monkeypatch.setattr(type(a), "is_ready", lambda self, p: False)
    monkeypatch.setattr(actions, "notify", lambda p, t, d="", level="info": notes.append(t))
    restarted = []
    monkeypatch.setattr(actions, "do_restart", lambda n, log: restarted.append(n))
    clean_data.states["gds-s1"] = "active"

    def mut(q):
        q["automation"]["auto_announce"].update(enabled=True, messages=["un", "deux"])
        q["automation"]["backup_summary"].update(enabled=True, time="09:00")
        q["automation"]["anticrash"].update(check_responsive=True, failures=3)
        q["automation"]["auto_backup"].update(enabled=False)
    store.update_profile("s1", mut)
    for _ in range(3):
        store.update_state("s1", last_announce=0)
        scheduler._frozen.update({k: (0.0, v[1]) for k, v in scheduler._frozen.items()})
        scheduler.tick(datetime(2026, 1, 1, 9, 1))
    time.sleep(0.2)
    assert said == ["un", "deux", "un"]
    assert notes.count("Resume des sauvegardes") == 1 and "Serveur bloque" in notes and restarted == ["s1"]


# ---------------------------------------------------------------- Valheim
def test_valheim_creation_et_lancement(tmp_path):
    from gdsweb.games.valheim import ValheimAdapter
    a, p = make("valheim", tmp_path)
    assert isinstance(a, ValheimAdapter) and a.steam_app_id == "896660"
    f = p["fields"]
    assert f["Port"] == 2456 and f["QueryPort"] == 2457 and len(f["ServerPassword"]) >= 5
    assert f["ServerPassword"].lower() not in f["ServerName"].lower()
    put(a.exe(p))
    spec = a.start_spec(p)
    line = " ".join(spec.args)
    assert spec.exe.endswith("valheim_server.x86_64")
    assert f"-name s1 -port 2456 -world s1 -password {f['ServerPassword']} -public 1" in line
    assert f"-savedir {tmp_path / 's1' / 'saves'}" in line and "-crossplay" not in line
    assert spec.env["SteamAppId"] == "892970" and spec.env["LD_LIBRARY_PATH"].endswith("linux64")
    # un deuxieme serveur Valheim prend le bloc de ports suivant (Port et Port+1)
    used = {2456, 2457}
    assert a.default_fields("s2", used)["Port"] == 2466


def test_valheim_regles_du_jeu(tmp_path):
    a, p = make("valheim", tmp_path)
    with pytest.raises(ValueError, match="au moins 5"):
        a.write_fields(p, {"ServerPassword": "abc"})
    with pytest.raises(ValueError, match="partie du nom"):
        a.write_fields(p, {"ServerName": "Les Vikings", "ServerPassword": "vikings"})
    with pytest.raises(ValueError, match="nom du monde"):
        a.write_fields(p, {"WorldName": "../autre"})
    with pytest.raises(ValueError, match="port de jeu"):
        a.write_fields(p, {"Port": 65535})
    a.write_fields(p, {"Port": 3000, "Public": False, "Crossplay": True, "Preset": "Hard", "ExtraArgs": "-modifier raids none"})
    assert p["fields"]["QueryPort"] == 3001
    put(a.exe(p))
    line = " ".join(a.start_spec(p).args)
    assert "-public 0" in line and "-crossplay" in line and "-preset Hard" in line
    assert line.endswith("-modifier raids none")
    assert a.player_count(p) is None  # multiplateforme : pas de requete Steam


def test_valheim_bannis_et_sauvegarde(tmp_path):
    a, p = make("valheim", tmp_path)
    a.ban(p, "76561198000000001", "")
    a.ban(p, "Steam_76561198000000002", "")
    a.ban(p, "76561198000000001", "")
    assert [b["id"] for b in a.banlist(p)] == ["76561198000000001", "Steam_76561198000000002"]
    assert (a.save_dir(p) / "bannedlist.txt").read_bytes()[:1] == b"7"  # sans BOM
    a.unban(p, "76561198000000001")
    assert [b["id"] for b in a.banlist(p)] == ["Steam_76561198000000002"]
    with pytest.raises(ValueError):
        a.ban(p, "pas bon;", "")
    world = a.save_dir(p) / "worlds_local" / "s1"
    put(world / "_main.1.db2", "monde")
    put(world / "_main.1.fwl2", "meta")
    put(world / "00_00__0_1.chunk", "c")
    assert a.backup_sources(p) == [world]
    info = backups.create(p, a, log=quiet)
    assert info
    # un monde plus recent ne doit pas survivre a la restauration (le jeu chargerait le plus recent)
    put(world / "_main.2.db2", "plus recent")
    a.before_restore(p)
    assert not world.exists()


def test_valheim_pret_selon_le_journal(tmp_path):
    a, p = make("valheim", tmp_path)
    log = a.log_path(p)
    put(log, "Load world: s1\nGame server connected\n")
    a.before_start(p)  # l'ancien journal est mis de cote : il dirait « pret » trop tot
    assert not log.exists() and log.with_name(log.name + ".1").exists()
    assert a.is_ready(p) is False
    put(log, "Load world: s1\n12/27/2026 19:28:44: Game server connected\n")
    assert a.is_ready(p) is True


def test_valheim_lecture_a2s():
    from gdsweb.games.valheim import parse_a2s_players
    pkt = b"\xff\xff\xff\xffI\x11Serveur\x00Monde\x00valheim\x00Valheim\x00\x00\x00\x03\x0a\x00"
    assert parse_a2s_players(pkt) == 3
    assert parse_a2s_players(b"\xff\xff\xff\xffA1234") is None
