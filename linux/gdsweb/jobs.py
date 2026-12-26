"""Taches longues (installation, mise a jour, sauvegarde, redemarrage...) en arriere-plan.

Equivalent des Start-Job de GDS Jeux : l'interface ne bloque jamais, elle interroge
/api/jobs pour suivre le journal en direct. Une seule tache a la fois par profil (deux
SteamCMD ou une restauration pendant un demarrage sur le meme serveur = corruption assuree).
"""
from __future__ import annotations

import itertools
import threading
import time
import traceback
from collections import deque
from typing import Callable

_counter = itertools.count(1)
_lock = threading.Lock()
_jobs: dict[int, "Job"] = {}
_running_by_profile: dict[str, int] = {}


class JobLog:
    def __init__(self, job: "Job") -> None:
        self._job = job

    def __call__(self, msg: str) -> None:
        stamp = time.strftime("%H:%M:%S")
        for line in str(msg).splitlines() or [""]:
            self._job.lines.append(f"[{stamp}] {line}")


    def sleep(self, seconds: float) -> None:
        """Attente annulable depuis l'interface (preavis d'arret ou de redemarrage)."""
        self._job.cancellable = True
        try:
            if self._job.cancel_event.wait(seconds):
                raise JobCancelled("Annule.")
        finally:
            self._job.cancellable = False


class JobCancelled(RuntimeError):
    pass


class Job:
    def __init__(self, profile: str, kind: str, label: str) -> None:
        self.id = next(_counter)
        self.profile = profile
        self.kind = kind
        self.label = label
        self.status = "running"
        self.result: str = ""
        self.lines: deque[str] = deque(maxlen=3000)
        self.started = time.time()
        self.ended: float | None = None
        self.cancellable = False
        self.cancel_event = threading.Event()

    def to_dict(self, with_log: bool = False) -> dict:
        d = {"id": self.id, "profile": self.profile, "kind": self.kind, "label": self.label,
             "status": self.status, "result": self.result, "started": self.started, "ended": self.ended, "cancellable": self.cancellable}
        if with_log:
            d["log"] = list(self.lines)
        return d


class JobBusy(RuntimeError):
    pass


def start(profile: str, kind: str, label: str, fn: Callable[[JobLog], str | None], exclusive: bool = True) -> Job:
    with _lock:
        if exclusive and profile in _running_by_profile:
            other = _jobs[_running_by_profile[profile]]
            raise JobBusy(f"Une tache est deja en cours sur ce serveur : {other.label}")
        job = Job(profile, kind, label)
        _jobs[job.id] = job
        if exclusive:
            _running_by_profile[profile] = job.id
        # garde-fou memoire : on ne conserve que les 200 dernieres taches
        if len(_jobs) > 200:
            for old in sorted(_jobs)[:-200]:
                if _jobs[old].status != "running":
                    del _jobs[old]

    log = JobLog(job)

    def runner() -> None:
        try:
            res = fn(log)
            job.result = res or "Termine."
            job.status = "ok"
            log(job.result)
        except JobCancelled as e:
            job.status = "ok"
            job.result = str(e)
            log(job.result)
        except Exception as e:  # noqa: BLE001 - toute erreur doit finir dans le journal visible
            job.status = "error"
            job.result = str(e) or e.__class__.__name__
            log(f"ERREUR : {job.result}")
            log(traceback.format_exc(limit=4))
        finally:
            job.ended = time.time()
            with _lock:
                if _running_by_profile.get(profile) == job.id:
                    del _running_by_profile[profile]

    threading.Thread(target=runner, name=f"job-{job.id}-{kind}", daemon=True).start()
    return job


def get(job_id: int) -> Job | None:
    return _jobs.get(job_id)


def running_for(profile: str) -> Job | None:
    with _lock:
        jid = _running_by_profile.get(profile)
        return _jobs.get(jid) if jid else None


def list_jobs(profile: str | None = None, limit: int = 20) -> list[dict]:
    items = [j for j in _jobs.values() if profile is None or j.profile == profile]
    items.sort(key=lambda j: j.id, reverse=True)
    return [j.to_dict() for j in items[:limit]]


def wait(job: Job, timeout: float = 600) -> Job:
    end = time.time() + timeout
    while job.status == "running" and time.time() < end:
        time.sleep(0.1)
    return job
