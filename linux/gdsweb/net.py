"""Reseau : RCON WebSocket de Rust, sonde A2S, webhooks Discord, petites requetes HTTP."""
from __future__ import annotations

import json
import random
import re
import socket
import struct
import threading
import time
import urllib.request

USER_AGENT = "GdSWeb"


def rust_rcon(host: str, port: int, password: str, command: str, timeout: float = 4.0) -> str:
    """RCON de Rust = WebSocket + JSON (ws://host:port/<motdepasse>), pas le RCON binaire
    Source. Port direct de Invoke-GdSRustRcon (GDS Jeux), valide contre un vrai serveur
    le 2026-09-13 (format playerlist/serverinfo)."""
    from websockets.sync.client import connect

    ident = random.randint(1, 999_999)
    with connect(f"ws://{host}:{int(port)}/{password}", open_timeout=timeout, close_timeout=1,
                 max_size=8 * 1024 * 1024) as ws:
        ws.send(json.dumps({"Identifier": ident, "Message": command, "Name": "GdSWeb"}))
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"Aucune reponse RCON pour « {command} ».")
            raw = ws.recv(timeout=remaining)
            try:
                data = json.loads(raw)
            except ValueError:
                continue
            if data.get("Identifier") == ident:
                return str(data.get("Message", ""))


def source_rcon(host: str, port: int, password: str, command: str, timeout: float = 4.0) -> str:
    """RCON binaire « Source » (ARK, Conan). Port de Invoke-GdSRcon."""
    def packet(ident: int, kind: int, body: str) -> bytes:
        data = struct.pack("<ii", ident, kind) + body.encode("utf-8") + b"\x00\x00"
        return struct.pack("<i", len(data)) + data

    def exactly(s: socket.socket, n: int) -> bytes:
        buf = b""
        while len(buf) < n:
            chunk = s.recv(n - len(buf))
            if not chunk:
                raise ConnectionError("Connexion RCON fermee par le serveur.")
            buf += chunk
        return buf

    def read(s: socket.socket) -> tuple[int, int, str]:
        size = struct.unpack("<i", exactly(s, 4))[0]
        if not 10 <= size <= 4_000_000:
            raise ConnectionError("Reponse RCON invalide.")
        data = exactly(s, size)
        ident, kind = struct.unpack("<ii", data[:8])
        return ident, kind, data[8:-2].decode("utf-8", errors="replace")

    with socket.create_connection((host, int(port)), timeout=timeout) as s:
        s.settimeout(timeout)
        s.sendall(packet(1, 3, password))
        ident, kind, _ = read(s)
        if kind == 0:  # certains serveurs envoient d'abord un paquet vide
            ident, kind, _ = read(s)
        if ident != 1:
            raise PermissionError("Mot de passe RCON refuse.")
        s.sendall(packet(2, 2, command))
        out = read(s)[2]
        if len(out) >= 3500:  # longue reponse : la suite arrive dans d'autres paquets
            s.settimeout(0.4)
            try:
                while True:
                    out += read(s)[2]
            except (OSError, ConnectionError):
                pass
        return out


def public_ip() -> str | None:
    for url in ("https://api.ipify.org", "https://ifconfig.me/ip", "https://icanhazip.com"):
        try:
            ip = http_get(url, timeout=5).decode().strip()
            if re.fullmatch(r"\d{1,3}(\.\d{1,3}){3}", ip):
                return ip
        except Exception:  # noqa: BLE001 - service suivant
            continue
    return None


def a2s_info(port: int, host: str = "127.0.0.1", timeout: float = 0.8) -> bool:
    """Sonde A2S_INFO minimale (avec gestion du challenge 0x41)."""
    base = b"\xff\xff\xff\xffTSource Engine Query\x00"
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    try:
        packet = base
        for _ in range(2):
            s.sendto(packet, (host, int(port)))
            data, _addr = s.recvfrom(4096)
            if len(data) >= 9 and data[4] == 0x41:
                packet = base + data[5:9]
                continue
            return len(data) > 0
        return False
    except OSError:
        return False
    finally:
        s.close()


def port_in_use(port: int, udp: bool = False) -> bool:
    kind = socket.SOCK_DGRAM if udp else socket.SOCK_STREAM
    s = socket.socket(socket.AF_INET, kind)
    try:
        s.bind(("0.0.0.0", int(port)))
        return False
    except OSError:
        return True
    finally:
        s.close()


def http_get(url: str, timeout: float = 20) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def http_json(url: str, timeout: float = 20):
    return json.loads(http_get(url, timeout).decode("utf-8"))


def download(url: str, dest, timeout: float = 300) -> None:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=timeout) as r, open(dest, "wb") as f:
        while True:
            chunk = r.read(1024 * 256)
            if not chunk:
                break
            f.write(chunk)


COLORS = {"ok": 0x7ED957, "warn": 0xF0AD4E, "error": 0xD9534F, "info": 0x5BC0DE}


def discord_send(webhook: str, title: str, description: str = "", level: str = "info",
                 wait: bool = False, image=None) -> None:
    """Envoie un embed Discord. Jamais bloquant pour l'appelant (sauf wait=True pour le bouton
    de test), jamais d'exception : une notification ratee ne doit pas casser une action."""
    if not webhook or not webhook.startswith("https://"):
        if wait:
            raise ValueError("Adresse de webhook Discord invalide.")
        return
    embed = {"title": title[:256], "description": description[:4000], "color": COLORS.get(level, COLORS["info"])}
    content_type = "application/json"
    attachment = None
    if image:
        attachment = (f"image{image.suffix}", image.read_bytes())
        embed["image"] = {"url": f"attachment://{attachment[0]}"}
    payload = json.dumps({"username": "GDS Jeux", "embeds": [embed]}).encode("utf-8")
    if attachment:
        limit = f"gds{random.getrandbits(96):x}"
        content_type = f"multipart/form-data; boundary={limit}"
        payload = b"".join([
            f'--{limit}\r\nContent-Disposition: form-data; name="payload_json"\r\n'
            "Content-Type: application/json\r\n\r\n".encode(), payload,
            f'\r\n--{limit}\r\nContent-Disposition: form-data; name="files[0]"; filename="{attachment[0]}"\r\n'
            "Content-Type: application/octet-stream\r\n\r\n".encode(), attachment[1], f"\r\n--{limit}--\r\n".encode()])

    def send() -> None:
        req = urllib.request.Request(webhook, data=payload, method="POST",
                                     headers={"Content-Type": content_type, "User-Agent": USER_AGENT})
        urllib.request.urlopen(req, timeout=30).read()

    if wait:
        send()
        return

    def safe() -> None:
        try:
            send()
        except Exception as e:  # noqa: BLE001 - visible dans ./gds.sh journal, jamais l'adresse du webhook
            print(f"Discord : message non envoye ({title}) : {type(e).__name__} {getattr(e, 'code', '')}", flush=True)

    threading.Thread(target=safe, daemon=True).start()
