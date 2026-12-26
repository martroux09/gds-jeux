"""Qui peut ouvrir le panneau : par defaut, seulement cette machine, le reseau local et les
reseaux de VPN courants. Internet est refuse meme avec le bon mot de passe.

Pour ajouter un reseau : variable GDS_ALLOWED_NETWORKS (ex. "203.0.113.7/32,10.20.0.0/16")
dans le service, ou la cle "allowed_networks" de data/settings.json (meme format).
"""
from __future__ import annotations

import ipaddress
import json
import os
from functools import lru_cache

from . import config

# 100.64.0.0/10 : adresses de VPN comme Tailscale (jamais routees sur Internet)
DEFAULT_EXTRA = ("100.64.0.0/10",)


def _extra_networks() -> tuple[str, ...]:
    raw = os.environ.get("GDS_ALLOWED_NETWORKS", "")
    try:
        data = json.loads(config.SETTINGS_FILE.read_text(encoding="utf-8"))
        raw += "," + str(data.get("allowed_networks", ""))
    except (OSError, ValueError):
        pass
    return tuple(x.strip() for x in raw.split(",") if x.strip())


@lru_cache(maxsize=8)
def _parse(items: tuple[str, ...]) -> tuple:
    nets = []
    for item in items:
        try:
            net = ipaddress.ip_network(item, strict=False)
        except ValueError:
            continue
        if net.prefixlen < (8 if net.version == 4 else 16):
            continue  # jamais "tout Internet" par erreur (0.0.0.0/0, /1...)
        nets.append(net)
    return tuple(nets)


def client_allowed(host: str) -> bool:
    if host in ("testclient", "localhost"):
        return True
    try:
        ip = ipaddress.ip_address(host.split("%")[0])
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
        ip = ip.ipv4_mapped
    if ip.is_loopback or ip.is_private or ip.is_link_local:
        return True
    return any(ip in n for n in _parse(DEFAULT_EXTRA + _extra_networks()) if n.version == ip.version)
