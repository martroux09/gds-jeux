import os
import sys
import tempfile
from pathlib import Path

import pytest

_TMP = Path(tempfile.mkdtemp(prefix="gdsweb-tests-"))
os.environ["GDS_DATA_DIR"] = str(_TMP / "data")
os.environ["GDS_SERVERS_DIR"] = str(_TMP / "serveurs")
os.environ["GDS_NO_SCHEDULER"] = "1"
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from gdsweb import config, process  # noqa: E402


class FakeBackend:
    def __init__(self):
        self.states = {}
        self.started = []

    def state(self, unit):
        return self.states.get(unit, "inactive")

    def info(self, unit):
        return {"state": self.state(unit), "pid": None, "memory": None, "since": None, "result": None}

    def start(self, unit, spec):
        self.started.append((unit, spec))
        self.states[unit] = "active"

    def stop(self, unit):
        self.states[unit] = "inactive"

    def kill(self, unit):
        self.states[unit] = "inactive"


@pytest.fixture(autouse=True)
def clean_data():
    import shutil
    for d in (config.DATA_DIR, config.SERVERS_ROOT):
        if d.exists():
            shutil.rmtree(d)
    config.ensure_dirs()
    fb = FakeBackend()
    process.set_backend(fb)
    yield fb


@pytest.fixture
def rust_profile(tmp_path):
    from gdsweb import store
    from gdsweb.games import adapter
    a = adapter("rust")
    sd = tmp_path / "rust1"
    sd.mkdir()
    p = store._with_defaults({"name": "rust1", "game": "rust", "server_dir": str(sd),
                              "fields": a.default_fields("rust1", set())})
    store.save_profile(p)
    return store.get_profile("rust1")
