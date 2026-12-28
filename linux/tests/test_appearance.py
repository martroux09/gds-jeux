"""Apparence du panneau (Reglages generaux > Apparence) : theme, couleur, image de fond."""
import pytest
from fastapi.testclient import TestClient

from gdsweb import appearance, auth, store
from gdsweb.main import app

H = {"X-GDS": "1"}


@pytest.fixture
def client():
    auth.set_password("motdepasse1")
    with TestClient(app) as c:
        c.post("/api/login", json={"password": "motdepasse1"})
        yield c


def test_sans_reglage_apparence_d_origine():
    a = appearance.current({})
    assert a == appearance.DEFAULTS


def test_valeurs_inconnues_reprennent_l_origine():
    a = appearance.current({"appearance": {"theme": "fluo", "accent": "rouge", "background": "../../x.png",
                                           "background_fit": "x", "background_opacity": 999}})
    assert a["theme"] == "sombre" and a["accent"] == "#7ed957" and a["background"] == "auto"
    assert a["background_fit"] == "coin" and a["background_opacity"] == 60


def test_images_de_fond_proposees():
    files = appearance.background_choices()
    assert "bg_ark.png" in files and all(f.startswith("bg_") for f in files)


def test_enregistre_et_relit(client):
    body = {"appearance": {"theme": "clair", "accent": "#4FA3F7", "background": "bg_rust.png",
                           "background_fit": "remplir", "background_opacity": 25}}
    assert client.put("/api/settings", json=body, headers=H).status_code == 200
    a = client.get("/api/settings").json()["appearance"]
    assert a == {"theme": "clair", "accent": "#4fa3f7", "background": "bg_rust.png", "background_fit": "remplir",
                 "background_opacity": 25}
    assert client.get("/api/meta").json()["appearance"]["theme"] == "clair"
    # un changement partiel garde le reste
    assert client.put("/api/settings", json={"appearance": {"theme": "sombre"}}, headers=H).status_code == 200
    a = client.get("/api/settings").json()["appearance"]
    assert a["theme"] == "sombre" and a["accent"] == "#4fa3f7"
    store.save_settings({})


@pytest.mark.parametrize("bad", [{"theme": "x"}, {"accent": "javascript:1"}, {"background": "../etc/passwd"},
                                 {"background_fit": "x"}, {"background_opacity": 80}, {"background_opacity": "a"}])
def test_refuse_une_valeur_inconnue(client, bad):
    assert client.put("/api/settings", json={"appearance": bad}, headers=H).status_code == 400
    store.save_settings({})


def test_banniere_gds_jeux_dans_la_barre_du_haut(client):
    assert client.get("/static/assets/gdsjeux-banniere.jpg").status_code == 200
    page = (appearance.config.APP_DIR / "static" / "index.html").read_text(encoding="utf-8")
    assert 'class="gds-banner"' in page and "gdsjeux-banniere.jpg" in page
