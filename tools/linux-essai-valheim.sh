#!/usr/bin/env bash
# Essai Valheim de la version Linux sur un Ubuntu jetable (runner GitHub) : installation depuis
# l'archive, creation d'un serveur Valheim, installation SteamCMD, demarrage, attente de l'etat
# pret (requete Steam sur Port+1), redemarrage du panneau sans couper le jeu, arret propre
# (Ctrl+C), monde sauvegarde, sauvegarde GDS Jeux, second demarrage sur le meme monde.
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
etat() { api GET /api/overview | python3 -c 'import json,sys; p=[x for x in json.load(sys.stdin)["profiles"] if x["name"]=="Valheim1"][0]; print(p["state"], p["ready"])'; }

etape "Connexion au panneau"
curl -fsS "$URL/api/auth-state"; echo
curl -fsS -c "$JAR" -H 'Content-Type: application/json' --data "{\"password\": \"$PW\"}" "$URL/api/login" >/dev/null
api GET /api/meta | python3 -c 'import json,sys; d=json.load(sys.stdin); print("Version", d["version"], "- jeux :", [g["id"] for g in d["games"]])'
echo "Mise a jour : $(api GET /api/system/update)"

etape "Creation du serveur Valheim Valheim1"
api POST /api/profiles '{"game": "valheim", "name": "Valheim1", "fields": {"Public": false}}' >/dev/null
api GET /api/profiles/Valheim1 | python3 -c 'import json,sys; f=json.load(sys.stdin)["profile"]["fields"]; print("Port", f["Port"], "requete", f["QueryPort"], "monde", f["WorldName"], "public", f["Public"], "mot de passe de", len(f["ServerPassword"]), "caracteres")'

etape "Installation (SteamCMD + serveur Valheim, app 896660)"
id="$(api POST /api/profiles/Valheim1/action '{"action": "install"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 40
du -sh "$HOME/serveurs/Valheim1" || true

etape "Demarrage"
id="$(api POST /api/profiles/Valheim1/action '{"action": "start"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 10
fin=$(( $(date +%s) + 300 ))
until [ "$(etat)" = "active True" ]; do
  [ "$(date +%s)" -gt "$fin" ] && { echo "Le serveur n'est pas pret apres 5 min : $(etat)"; journalctl --user -n 80 --no-pager || true; exit 1; }
  sleep 10
done
echo "Serveur actif et pret : $(etat)"
systemctl --user list-units 'gds-*' --no-pager --plain
ss -lunp | grep -E ':245[67]\b' && echo "Ports 2456-2457/UDP ouverts"
LOG="$HOME/gds-jeux-linux/data/logs/Valheim1.console.log"
echo "Journal : $LOG"; grep -c 'Game server connected' "$LOG" || true
tail -n 60 "$LOG" || true
api GET /api/overview | python3 -c 'import json,sys; p=[x for x in json.load(sys.stdin)["profiles"] if x["name"]=="Valheim1"][0]; print("Joueurs :", p["players"])'

etape "Redemarrage du panneau : le jeu doit continuer"
systemctl --user restart gds-web.service
sleep 8
until curl -fsS "$URL/api/auth-state" >/dev/null 2>&1; do sleep 2; done
systemctl --user is-active gds-Valheim1.service
sleep 12
echo "Apres redemarrage du panneau : $(etat)"

arreter() {
  local id
  id="$(api POST /api/profiles/Valheim1/action '{"action": "stop"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
  attendre_tache "$id" 5 | tee "$HOME/arret.txt"
  # l'etat du tableau de bord est relu toutes les quelques secondes : on attend au plus 40 s
  local fin=$(( $(date +%s) + 40 ))
  while [ "$(etat | cut -d' ' -f1)" = active ] && [ "$(date +%s)" -lt "$fin" ]; do sleep 4; done
  echo "Apres arret : $(etat) / systemd : $(systemctl --user is-active gds-Valheim1.service || true)"
  [ "$(etat | cut -d' ' -f1)" != active ] || { echo "Le serveur tourne encore"; exit 1; }
  grep -q "arrete proprement" "$HOME/arret.txt" || { echo "Arret pas propre"; exit 1; }
}
etape "Arret propre (Ctrl+C)"
arreter
tail -n 20 "$LOG" || true
MONDE="$HOME/serveurs/Valheim1/saves/worlds_local/Valheim1"
ls -la "$MONDE"
numero() { ls "$MONDE" 2>/dev/null | sed -n 's/^_main\.\([0-9]*\)\.db2$/\1/p' | sort -n | tail -1; }
N1="$(numero)"
[ -n "$N1" ] && [ -s "$MONDE/_main.$N1.db2" ] && [ -s "$MONDE/_main.$N1.fwl2" ] || { echo "Monde non sauvegarde"; exit 1; }
echo "Monde sauvegarde : _main.$N1.db2"

etape "Sauvegarde"
id="$(api POST /api/profiles/Valheim1/action '{"action": "backup"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 5
api GET /api/profiles/Valheim1/backups | head -c 400; echo

etape "Second demarrage sur le meme monde"
id="$(api POST /api/profiles/Valheim1/action '{"action": "start"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 10
fin=$(( $(date +%s) + 300 ))
until [ "$(etat)" = "active True" ]; do
  [ "$(date +%s)" -gt "$fin" ] && { echo "Pas pret au second demarrage : $(etat)"; tail -n 60 "$LOG" || true; exit 1; }
  sleep 10
done
sleep 5
arreter
N2="$(numero)"
echo "Sauvegarde du jeu : $N1 puis $N2"
[ "$N2" -gt "$N1" ] || { echo "Le meme monde aurait du etre recharge puis resauvegarde"; exit 1; }

etape "ESSAI VALHEIM LINUX REUSSI"
