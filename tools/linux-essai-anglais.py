"""Essai du panneau Linux en anglais (runner GitHub) : parcourt chaque page avec un vrai navigateur,
liste les textes visibles restes en francais et garde des captures d'ecran (affichees en base64
dans le journal, entre des reperes, pour pouvoir les recuperer sans telechargement d'artefact).
Usage : python linux-essai-anglais.py URL MOT_DE_PASSE DOSSIER_CAPTURES
"""
import base64
import functools
import re
import sys

print = functools.partial(print, flush=True)
from pathlib import Path

from playwright.sync_api import sync_playwright

URL, PW, OUT = sys.argv[1], sys.argv[2], Path(sys.argv[3])
OUT.mkdir(parents=True, exist_ok=True)
FR = re.compile(r"(?i)(?<![\w'])(le|la|les|des|du|est|pas|pour|sur|une|serveurs?|dans|avec|sans|cette|aucun|aucune|deja|puis|fichier|dossier|reglages?|joueurs?|arret|demarrer|demarrage|mettre a jour|introuvable|echec|erreur|cliquez|ajouter|supprimer|enregistrer|annuler|fermer|creer|profil|redemarrer|sauvegardes?|nom|mot de passe|connexion|ouvrir|verifier|en cours|tous|toutes|ou|et|de)(?![\w'])")
# textes du jeu ou des donnees, jamais traduits
IGNORE = re.compile(r"^(Essai\d|[A-Z][a-z]+\d|https?://|/|\d)")
found: dict[str, str] = {}

JS_TEXTS = """() => {
  const out = [];
  const skip = (e) => { for (; e; e = e.parentElement) { if (['TEXTAREA','PRE','CODE','SCRIPT','STYLE','SELECT'].includes(e.tagName) || e.hasAttribute('data-notr')) return true; } return false; };
  const w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  let n; while ((n = w.nextNode())) {
    const t = n.nodeValue.replace(/\\s+/g, ' ').trim();
    if (!t || skip(n.parentElement)) continue;
    const r = n.parentElement.getBoundingClientRect();
    if (r.width === 0 && r.height === 0) continue;
    out.push(t);
  }
  document.querySelectorAll('[title],[placeholder]').forEach((e) => { if (!skip(e) || e.tagName === 'INPUT') { for (const a of ['title','placeholder']) { const v = e.getAttribute(a); if (v) out.push(v); } } });
  return out;
}"""


def scan(page, where):
    print("  page :", where)
    page.wait_for_timeout(1200)
    for t in page.evaluate(JS_TEXTS):
        if FR.search(t) and not IGNORE.match(t) and t not in found:
            found[t] = where


def shot(page, name):
    f = OUT / f"{name}.png"
    page.screenshot(path=str(f), full_page=False)
    return f


with sync_playwright() as p:
    b = p.chromium.launch()
    page = b.new_page(viewport={"width": 1440, "height": 900})
    page.set_default_timeout(20000)
    page.goto(URL + "/login")
    page.wait_for_timeout(1500)
    scan(page, "login")
    shot(page, "anglais-0-connexion")
    page.fill("#pw", PW)
    page.click("button[type=submit]")
    page.wait_for_url(URL + "/")
    page.wait_for_timeout(2500)
    scan(page, "accueil")
    page.click("#btnCreate")
    scan(page, "creer un profil")
    page.keyboard.press("Escape")
    page.wait_for_timeout(500)
    names = page.evaluate("() => [...document.querySelectorAll('[data-tab]')].map(e => e.dataset.tab)")
    print("Onglets :", names)
    for name in names:
        page.click(f"[data-tab='{name}']")
        page.wait_for_timeout(2000)
        subs = page.evaluate("() => [...document.querySelectorAll('[data-sub]')].map(e => e.dataset.sub)")
        for sub in subs:
            page.click(f"[data-sub='{sub}']")
            scan(page, f"{name} / {sub}")
            if name == names[0] and sub in ("dash", "config", "settings"):
                shot(page, f"anglais-{ {'dash': 1, 'config': 2, 'settings': 3}[sub] }-{sub}")
    page.click("#btnGlobalSettings")
    scan(page, "reglages generaux")
    shot(page, "anglais-4-reglages")
    page.keyboard.press("Escape")
    b.close()

print(f"\n=== TEXTES EN FRANCAIS RESTANTS : {len(found)} ===")
for t, w in found.items():
    print(f"  [{w}] {t}")
for f in sorted(OUT.glob("*.png")):
    data = base64.b64encode(f.read_bytes()).decode()
    print(f"\n==CAPTURE {f.name} {len(data)}==")
    for i in range(0, len(data), 8000):
        print("B64:" + data[i:i + 8000])
    print(f"==FIN {f.name}==")
