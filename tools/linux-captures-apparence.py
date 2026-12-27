"""Captures du panneau Linux avec plusieurs apparences (theme, couleur, image de fond), affichees
en base64 dans le journal entre des reperes. Usage : python linux-captures-apparence.py URL MDP DOSSIER
"""
import base64
import functools
import sys
from pathlib import Path

from playwright.sync_api import sync_playwright

print = functools.partial(print, flush=True)
URL, PW, OUT = sys.argv[1], sys.argv[2], Path(sys.argv[3])
OUT.mkdir(parents=True, exist_ok=True)
CASES = [
    ("origine", {"theme": "sombre", "accent": "#7ed957", "background": "auto", "background_fit": "coin", "background_opacity": 12}),
    ("sombre-bleu", {"theme": "sombre", "accent": "#4fa3f7", "background": "auto", "background_fit": "remplir", "background_opacity": 15}),
    ("clair-violet", {"theme": "clair", "accent": "#a98bf5", "background": "bg_palworld.png", "background_fit": "coin-grand", "background_opacity": 20}),
]

with sync_playwright() as p:
    b = p.chromium.launch()
    page = b.new_page(viewport={"width": 1440, "height": 900})
    page.set_default_timeout(20000)
    page.goto(URL + "/login")
    page.fill("#pw", PW)
    page.click("button[type=submit]")
    page.wait_for_url(URL + "/")
    for name, look in CASES:
        r = page.request.put(URL + "/api/settings", data={"appearance": look}, headers={"X-GDS": "1"})
        print(name, r.status)
        page.goto(URL + "/")
        page.wait_for_timeout(2500)
        page.screenshot(path=str(OUT / f"linux-{name}-tableau.png"))
        page.click("#btnGlobalSettings")
        page.wait_for_timeout(800)
        page.screenshot(path=str(OUT / f"linux-{name}-reglages.png"))
        page.keyboard.press("Escape")
        page.wait_for_timeout(300)
    b.close()

for f in sorted(OUT.glob("*.png")):
    data = base64.b64encode(f.read_bytes()).decode()
    print(f"===CAPTURE-DEBUT {f.stem}")
    for i in range(0, len(data), 8000):
        print(data[i:i + 8000])
    print("===CAPTURE-FIN")
