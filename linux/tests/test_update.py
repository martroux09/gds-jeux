import hashlib
import io
import tarfile

import pytest

from gdsweb import config, update


def _archive(tmp_path, files: dict, top="gds-jeux-linux"):
    path = tmp_path / "a.tar.gz"
    with tarfile.open(path, "w:gz") as tar:
        for name, content in files.items():
            data = content.encode()
            info = tarfile.TarInfo(f"{top}/{name}" if top else name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return path, hashlib.sha256(path.read_bytes()).hexdigest()


@pytest.fixture
def app_dir(tmp_path, monkeypatch):
    d = tmp_path / "app"
    (d / "gdsweb").mkdir(parents=True)
    (d / "gdsweb" / "main.py").write_text("ancien")
    (d / "data").mkdir()
    (d / "data" / "auth.json").write_text("secret")
    (d / ".venv").mkdir()
    monkeypatch.setattr(config, "APP_DIR", d)
    monkeypatch.setattr(config, "DATA_DIR", d / "data")
    monkeypatch.setattr(config, "VERSION", "1.0.0")
    return d


def test_versions():
    assert update.parse_version("v1.2.10") > update.parse_version("1.2.9")
    with pytest.raises(ValueError):
        update.parse_version("1.2")


def test_install_replaces_code_keeps_data(tmp_path, app_dir):
    arc, sha = _archive(tmp_path, {"gdsweb/main.py": "nouveau", "VERSION": "1.1.0\n"})
    assert update.install_archive(arc, sha, log=lambda m: None) == "1.1.0"
    assert (app_dir / "gdsweb" / "main.py").read_text() == "nouveau"
    assert (app_dir / "data" / "auth.json").read_text() == "secret"
    assert (app_dir / ".venv").is_dir()
    assert (app_dir / "data" / "update-backups" / "gds-jeux-1.0.0.tar.gz").exists()


def test_bad_hash_changes_nothing(tmp_path, app_dir):
    arc, _sha = _archive(tmp_path, {"gdsweb/main.py": "nouveau", "VERSION": "1.1.0"})
    with pytest.raises(ValueError):
        update.install_archive(arc, "0" * 64, log=lambda m: None)
    assert (app_dir / "gdsweb" / "main.py").read_text() == "ancien"


def test_archive_with_data_refused(tmp_path, app_dir):
    arc, sha = _archive(tmp_path, {"gdsweb/main.py": "x", "VERSION": "1.1.0", "data/auth.json": "autre"})
    with pytest.raises(ValueError):
        update.install_archive(arc, sha, log=lambda m: None)
    assert (app_dir / "data" / "auth.json").read_text() == "secret"


def test_release_without_linux_archive_not_offered(monkeypatch, app_dir):
    (app_dir / "update.json").write_text('{"Repository": "exemple/gds-jeux", "AssetPattern": "GdSJeux-Linux-*.tar.gz"}')
    rel = {"tag_name": "v1.1.0", "assets": [{"name": "GdSJeux-Windows-1.1.0.zip", "browser_download_url": "u"}]}
    monkeypatch.setattr(update, "_get_json", lambda url, timeout=20: rel)
    assert update.check()["available"] is False
    rel["assets"] += [{"name": "GdSJeux-Linux-1.1.0.tar.gz", "browser_download_url": "a"},
                      {"name": "GdSJeux-Linux-1.1.0.tar.gz.sha256", "browser_download_url": "b"}]
    r = update.check()
    assert r["available"] is True and r["latest"] == "1.1.0"
