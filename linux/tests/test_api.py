import pytest
from fastapi.testclient import TestClient

from gdsweb import auth, jobs, store
from gdsweb.main import app

H = {"X-GDS": "1"}


@pytest.fixture
def client():
    auth.set_password("motdepasse1")
    with TestClient(app) as c:
        yield c


def login(c):
    r = c.post("/api/login", json={"password": "motdepasse1"})
    assert r.status_code == 200


def test_requires_login(client):
    assert client.get("/api/overview").status_code == 401
    assert client.get("/", follow_redirects=False).status_code in (302, 307)
    assert client.post("/api/login", json={"password": "mauvais"}).status_code == 401


def test_csrf_header_required(client):
    login(client)
    r = client.post("/api/profiles", json={"game": "rust", "name": "x"})
    assert r.status_code == 403


def test_create_profile_and_open_it(client):
    login(client)
    r = client.post("/api/profiles", json={"game": "rust", "name": "MonRusT"}, headers=H)
    assert r.status_code == 200, r.text
    ov = client.get("/api/overview").json()["profiles"]
    assert ov[0]["name"] == "MonRusT" and ov[0]["state"] in ("inactive", "unknown")
    d = client.get("/api/profiles/MonRusT").json()
    assert d["installed"] is False
    assert d["values"]["Port"] == 28015
    assert {f["id"] for f in d["files"]} == {"server.cfg", "users.cfg"}
    # doublon refuse
    assert client.post("/api/profiles", json={"game": "rust", "name": "MonRusT"}, headers=H).status_code == 400
    # second profil : ports decales automatiquement
    client.post("/api/profiles", json={"game": "rust", "name": "Rust2"}, headers=H)
    assert client.get("/api/profiles/Rust2").json()["values"]["Port"] == 28025


def test_port_conflict_blocks_save(client):
    login(client)
    client.post("/api/profiles", json={"game": "rust", "name": "A"}, headers=H)
    client.post("/api/profiles", json={"game": "rust", "name": "B"}, headers=H)
    r = client.put("/api/profiles/B/fields", json={"values": {"Port": 28015}}, headers=H)
    assert r.status_code == 400 and "Conflit" in r.json()["detail"]
    assert store.get_profile("B")["fields"]["Port"] == 28025
    r = client.put("/api/profiles/B/fields", json={"values": {"ServerName": "Beau serveur"}}, headers=H)
    assert r.status_code == 200
    assert store.get_profile("B")["fields"]["ServerName"] == "Beau serveur"


def test_install_job_reports_error_without_crashing(client, monkeypatch):
    login(client)
    client.post("/api/profiles", json={"game": "rust", "name": "R"}, headers=H)
    from gdsweb import steam

    def boom(*a, **k):
        raise RuntimeError("pas de reseau")
    monkeypatch.setattr(steam, "app_update", boom)
    r = client.post("/api/profiles/R/action", json={"action": "install"}, headers=H)
    job = jobs.wait(jobs.get(r.json()["job"]), 10)
    assert job.status == "error" and "pas de reseau" in job.result
    d = client.get(f"/api/jobs/{job.id}").json()
    assert any("ERREUR" in line for line in d["log"])


def test_settings_validation_and_close(client):
    login(client)
    client.post("/api/profiles", json={"game": "rust", "name": "S"}, headers=H)
    assert client.put("/api/profiles/S/settings", json={"discord": {"webhook": "http://evil"}}, headers=H).status_code == 400
    r = client.put("/api/profiles/S/settings", json={"automation": {"daily_restart": {"enabled": True, "time": "04:30", "warn_minutes": [1, 15, 5, 99]}}, "closed": True}, headers=H)
    assert r.status_code == 200
    p = store.get_profile("S")
    assert p["automation"]["daily_restart"]["warn_minutes"] == [15, 5, 1]
    assert p["closed"] is True


def test_autostart_setting_saved(client):
    login(client)
    client.post("/api/profiles", json={"game": "rust", "name": "S"}, headers=H)
    r = client.put("/api/profiles/S/settings", json={"automation": {"autostart": {"enabled": True}}}, headers=H)
    assert r.status_code == 200
    assert client.get("/api/profiles/S").json()["profile"]["automation"]["autostart"] == {
        "enabled": True, "only_if_running": False}


def test_delete_requires_typed_name(client):
    login(client)
    client.post("/api/profiles", json={"game": "fs25", "name": "Ferme"}, headers=H)
    assert client.delete("/api/profiles/Ferme?confirm=oui", headers=H).status_code == 400
    r = client.delete("/api/profiles/Ferme?confirm=Ferme", headers=H)
    jobs.wait(jobs.get(r.json()["job"]), 10)
    assert not store.profile_exists("Ferme")


def test_self_update_error_shown_and_no_restart(client, monkeypatch):
    import subprocess
    from gdsweb import config, process, update
    login(client)
    monkeypatch.setattr(config, "IS_LINUX", True)
    monkeypatch.setattr(process.SystemdUserBackend, "_env", lambda self: {})
    calls = []
    monkeypatch.setattr("gdsweb.main.subprocess.run", lambda cmd, **k: calls.append(cmd[0]) or subprocess.CompletedProcess(cmd, 0, "", ""))

    def boom(log=None):
        raise OSError("reseau injoignable")
    monkeypatch.setattr(update, "apply", boom)
    r = client.post("/api/system/update", headers=H)
    assert r.status_code == 502 and "reseau injoignable" in r.json()["detail"]
    assert calls == []  # pas de redemarrage si le telechargement echoue


def test_self_update_nothing_published(client, monkeypatch):
    from gdsweb import config, update
    login(client)
    monkeypatch.setattr(config, "IS_LINUX", True)
    monkeypatch.setattr(update, "apply", lambda log=None: {"updated": False, "current": "1.0.0", "latest": None})
    r = client.post("/api/system/update", headers=H)
    assert r.status_code == 200 and r.json()["updated"] is False


def test_internet_client_refused(client):
    from gdsweb import access
    assert access.client_allowed("192.168.1.20") and access.client_allowed("10.8.0.3")
    assert access.client_allowed("100.101.1.2") and access.client_allowed("127.0.0.1")
    assert access.client_allowed("::ffff:192.168.1.5") and access.client_allowed("fd00::1")
    assert not access.client_allowed("8.8.8.8") and not access.client_allowed("2001:4860::1")
    assert not access.client_allowed("pas-une-adresse")

def test_meta_and_static(client):
    login(client)
    m = client.get("/api/meta").json()
    assert {g["id"] for g in m["games"]} == {"palworld", "ark", "conan", "rust", "fs25", "valheim"}
    page = client.get("/").text
    assert "/static/app.js?v=" in page and "/static/style.css?v=" in page
    assert "/static/style.css?v=" in client.get("/login").text
    js = client.get("/static/app.js")
    assert js.status_code == 200 and js.headers["cache-control"] == "no-cache"
    assert client.get("/").status_code == 200


def test_discord_text_and_image(client, monkeypatch):
    import json
    from http.server import BaseHTTPRequestHandler, HTTPServer
    import threading
    import urllib.request
    from gdsweb import actions, discord
    login(client)
    client.post("/api/profiles", json={"game": "rust", "name": "D"}, headers=H)
    u = "/api/profiles/D/discord/online"
    png = b"\x89PNG\r\n\x1a\n" + bytes(range(256))
    assert client.post(f"{u}/image", files={"file": ("x.png", b"<svg/>")}, headers=H).status_code == 400
    assert client.post(f"{u}/image", files={"file": ("x.txt", png)}, headers=H).status_code == 200
    assert client.get(f"{u}/image").content == png
    assert client.put("/api/profiles/D/settings", json={"discord": {"webhook": "", "messages": {"online": "On est la !"}}},
                      headers=H).status_code == 200
    assert client.put("/api/profiles/D/settings", json={"discord": {"messages": {"../x": "a"}}}, headers=H).status_code == 400

    # vrai envoi HTTP vers un faux Discord
    got, done = [], threading.Event()

    class Fake(BaseHTTPRequestHandler):
        def do_POST(self):
            got.append((self.headers["Content-Type"], self.rfile.read(int(self.headers["Content-Length"]))))
            self.send_response(204)
            self.end_headers()
            done.set()

        def log_message(self, *a):
            pass
    srv = HTTPServer(("127.0.0.1", 0), Fake)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    real = urllib.request.Request
    monkeypatch.setattr(urllib.request, "Request", lambda url, **k: real(
        f"http://127.0.0.1:{srv.server_port}/" if "discord.com" in url else url, **k))
    p = store.get_profile("D")
    p["discord"]["webhook"] = "https://discord.com/api/webhooks/x"
    actions.notify(p, "Serveur en ligne", level="ok")
    assert done.wait(5)
    srv.shutdown()
    ctype, body = got[0]
    parts = body.split(("--" + ctype.split("boundary=")[1]).encode())
    embed = json.loads(parts[1].split(b"\r\n\r\n", 1)[1])["embeds"][0]
    assert embed["description"] == "On est la !" and embed["image"]["url"] == "attachment://image.png"
    assert parts[2].split(b"\r\n\r\n", 1)[1] == png + b"\r\n"
    client.delete(f"{u}/image", headers=H)
    assert discord.image("D", "online") is None
