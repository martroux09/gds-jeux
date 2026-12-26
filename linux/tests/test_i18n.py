"""Langue du panneau : francais par defaut, anglais au choix (un seul reglage pour tout)."""
import json
import re

import pytest
from fastapi.testclient import TestClient

from gdsweb import auth, config, i18n, store
from gdsweb.main import app

H = {"X-GDS": "1"}


@pytest.fixture
def client():
    auth.set_password("motdepasse1")
    with TestClient(app) as c:
        c.post("/api/login", json={"password": "motdepasse1"})
        yield c


def test_francais_par_defaut():
    assert i18n.language() == "fr"
    assert i18n.t("Profil supprime.") == "Profil supprime."


def test_anglais_et_textes_a_trous():
    store.save_settings({"language": "en"})
    assert i18n.t("Profil supprime.") == "Profile deleted."
    assert i18n.t("Profil Essai1 cree.") == "Profile Essai1 created."
    assert i18n.t("Arret du serveur dans 5 minutes.") == "Server shutdown in 5 minutes."
    assert i18n.t("Le serveur redemarre dans 1 minute.") == "The server restarts in 1 minute."
    assert i18n.t("Texte inconnu") == "Texte inconnu"
    store.save_settings({"language": "fr"})
    assert i18n.t("Profil supprime.") == "Profil supprime."


def test_reglage_de_langue_et_page_de_connexion(client):
    assert client.get("/api/settings").json()["language"] == "fr"
    assert client.put("/api/settings", json={"language": "de"}, headers=H).status_code == 400
    assert client.put("/api/settings", json={"language": "en"}, headers=H).status_code == 200
    anon = TestClient(app)
    d = anon.get("/api/lang").json()
    assert d["language"] == "en" and d["table"]["Connexion"] == "Sign in"
    r = client.post("/api/profiles", json={"game": "rust", "name": "a b"}, headers=H)
    assert r.status_code == 400 and r.json()["detail"].startswith("Invalid name")


def test_table_valide():
    data = json.loads((config.APP_DIR / "gdsweb" / "lang" / "en.json").read_text(encoding="utf-8"))
    bad = [k for k, v in data.items() if sorted(re.findall(r"\{\d\}", k)) != sorted(re.findall(r"\{\d\}", v))]
    assert bad == []


def test_texte_deja_traduit_reste_le_meme(tmp_path, monkeypatch):
    """Un texte deja en anglais n'est jamais retraduit (ex. Installed ne devient pas Installedd)."""
    from gdsweb import i18n
    tab = i18n.table("en")
    st = {"lang": "en"}
    full, templates, out = i18n._build(tab)
    st.update(table=full, templates=templates, out=out)
    for en in list(tab.values()):
        assert i18n._t(i18n._t(en, st, 0), st, 0) == i18n._t(en, st, 0)
    assert i18n._t("Installe - 2.0", st, 0) == "Installed - 2.0"
    assert i18n._t("Installed", st, 0) == "Installed"


def test_page_ne_retraduit_jamais():
    import shutil
    import subprocess
    from pathlib import Path
    import pytest
    node = shutil.which("node")
    if not node:
        pytest.skip("node absent")
    r = subprocess.run([node, str(Path(__file__).with_name("i18n_idem.js"))], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
