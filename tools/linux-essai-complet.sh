#!/usr/bin/env bash
# Essai complet de la version Linux sur un Ubuntu jetable (runner GitHub) :
# installation depuis l'archive, connexion, creation d'un serveur Palworld, installation,
# demarrage, reponse de son API, redemarrage du panneau sans couper le jeu, arret.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PW="essai-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
URL="http://127.0.0.1:8001"
JAR="$(mktemp)"
etape() { printf '\n\033[1;36m=== %s ===\033[0m\n' "$*"; }

etape "Archive et installation"
ARC="$("$ROOT/tools/new-linux-package.sh" "$HOME/dist" | tail -1)"
tar -xzf "$ARC" -C "$HOME"
cd "$HOME/gds-jeux-linux"
GDS_ADMIN_PASSWORD="$PW" ./install.sh
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

api() { # api METHODE CHEMIN [JSON]
  local data=()
  [ $# -ge 3 ] && data=(-H 'Content-Type: application/json' --data "$3")
  curl -fsS -b "$JAR" -c "$JAR" -X "$1" -H 'X-GDS: 1' "${data[@]}" "$URL$2"
}
attendre_tache() { # attendre_tache ID MINUTES
  local id="$1" fin=$(( $(date +%s) + $2 * 60 )) since=0 d
  while :; do
    d="$(api GET "/api/jobs/$id?since=$since")"
    echo "$d" | python3 -c 'import json,sys; [print("   ", l) for l in json.load(sys.stdin)["log"]]'
    since="$(echo "$d" | python3 -c 'import json,sys; print(json.load(sys.stdin)["log_total"])')"
    st="$(echo "$d" | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])')"
    [ "$st" = ok ] && return 0
    [ "$st" = error ] && { echo "Tache $id en erreur"; return 1; }
    [ "$(date +%s)" -gt "$fin" ] && { echo "Tache $id trop longue"; return 1; }
    sleep 5
  done
}
etat() { api GET /api/overview | python3 -c 'import json,sys; p=[x for x in json.load(sys.stdin)["profiles"] if x["name"]=="Essai1"][0]; print(p["state"], p["ready"])'; }

etape "Connexion au panneau"
curl -fsS "$URL/api/auth-state"; echo
curl -fsS -c "$JAR" -H 'Content-Type: application/json' --data "{\"password\": \"$PW\"}" "$URL/api/login" >/dev/null
api GET /api/meta | python3 -c 'import json,sys; d=json.load(sys.stdin); print("Version", d["version"], "- jeux :", [g["id"] for g in d["games"]])'
echo "Mise a jour : $(api GET /api/system/update)"

etape "Creation du serveur Palworld Essai1"
api POST /api/profiles '{"game": "palworld", "name": "Essai1"}' >/dev/null

etape "Installation (SteamCMD + serveur Palworld)"
id="$(api POST /api/profiles/Essai1/action '{"action": "install"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 40
du -sh "$HOME/serveurs/Essai1" || true

etape "Demarrage"
id="$(api POST /api/profiles/Essai1/action '{"action": "start"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 10
fin=$(( $(date +%s) + 300 ))
until [ "$(etat)" = "active True" ]; do
  [ "$(date +%s)" -gt "$fin" ] && { echo "Le serveur n'est pas pret apres 5 min : $(etat)"; journalctl --user -n 80 --no-pager || true; exit 1; }
  sleep 10
done
echo "Serveur actif et pret : $(etat)"
systemctl --user list-units 'gds-*' --no-pager --plain
api GET /api/profiles/Essai1/players; echo
ss -lunp | grep -E ':8211\b' && echo "Port de jeu 8211/UDP ouvert"

etape "Redemarrage du panneau : le jeu doit continuer"
systemctl --user restart gds-web.service
sleep 8
until curl -fsS "$URL/api/auth-state" >/dev/null 2>&1; do sleep 2; done
systemctl --user is-active gds-Essai1.service
sleep 12
echo "Apres redemarrage du panneau : $(etat)"

etape "Arret"
id="$(api POST /api/profiles/Essai1/action '{"action": "stop"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 5
sleep 12
echo "Apres arret : $(etat)"
[ "$(etat | cut -d' ' -f1)" != active ] || { echo "Le serveur tourne encore"; exit 1; }

etape "Sauvegarde"
id="$(api POST /api/profiles/Essai1/action '{"action": "backup"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 5
api GET /api/profiles/Essai1/backups | head -c 400; echo

etape "ESSAI COMPLET REUSSI"
