#!/usr/bin/env bash
# Essai du panneau Linux EN ANGLAIS sur un Ubuntu jetable (runner GitHub) : installation depuis
# l'archive, langue mise sur English, un profil par jeu, parcours de toutes les pages avec un vrai
# navigateur (textes restes en francais + captures), puis vrai serveur Palworld : installation,
# demarrage, arret, sauvegarde, avec les messages des taches affiches.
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

api() {
  local data=()
  [ $# -ge 3 ] && data=(-H 'Content-Type: application/json' --data "$3")
  curl -fsS -b "$JAR" -c "$JAR" -X "$1" -H 'X-GDS: 1' "${data[@]}" "$URL$2"
}
attendre_tache() {
  local id="$1" fin=$(( $(date +%s) + $2 * 60 )) since=0 d
  while :; do
    d="$(api GET "/api/jobs/$id?since=$since")"
    echo "$d" | python3 -c 'import json,sys; [print("   ", l) for l in json.load(sys.stdin)["log"]]'
    since="$(echo "$d" | python3 -c 'import json,sys; print(json.load(sys.stdin)["log_total"])')"
    st="$(echo "$d" | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])')"
    [ "$st" = ok ] && return 0
    [ "$st" = error ] && { echo "Task $id failed"; return 1; }
    [ "$(date +%s)" -gt "$fin" ] && { echo "Task $id too long"; return 1; }
    sleep 5
  done
}
etat() { api GET /api/overview | python3 -c 'import json,sys; p=[x for x in json.load(sys.stdin)["profiles"] if x["name"]=="Essai1"][0]; print(p["state"], p["ready"])'; }

etape "Connexion et langue English"
curl -fsS -c "$JAR" -H 'Content-Type: application/json' --data "{\"password\": \"$PW\"}" "$URL/api/login" >/dev/null
api PUT /api/settings '{"language": "en"}'; echo
api GET /api/settings; echo
echo "Erreur attendue en anglais :"
curl -sS -b "$JAR" -X POST -H 'X-GDS: 1' -H 'Content-Type: application/json' --data '{"game": "rust", "name": "a b"}' "$URL/api/profiles"; echo

etape "Un profil par jeu"
api POST /api/profiles '{"game": "palworld", "name": "Essai1"}' >/dev/null
for g in rust ark conan fs25; do api POST /api/profiles "{\"game\": \"$g\", \"name\": \"Essai_$g\"}" >/dev/null || true; done

etape "Parcours des pages en anglais (navigateur)"
python3 -m venv "$HOME/pw" && "$HOME/pw/bin/pip" -q install playwright && "$HOME/pw/bin/python" -m playwright install --with-deps chromium >/dev/null
timeout 900 "$HOME/pw/bin/python" -u "$ROOT/tools/linux-essai-anglais.py" "$URL" "$PW" "$HOME/captures"

etape "Installation Palworld (messages en anglais)"
id="$(api POST /api/profiles/Essai1/action '{"action": "install"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 40

etape "Demarrage"
id="$(api POST /api/profiles/Essai1/action '{"action": "start"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 10
fin=$(( $(date +%s) + 300 ))
until [ "$(etat)" = "active True" ]; do
  [ "$(date +%s)" -gt "$fin" ] && { echo "Not ready after 5 min: $(etat)"; exit 1; }
  sleep 10
done
echo "Server active and ready: $(etat)"

etape "Arret"
id="$(api POST /api/profiles/Essai1/action '{"action": "stop"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 5
sleep 12
[ "$(etat | cut -d' ' -f1)" != active ] || { echo "Server still running"; exit 1; }

etape "Sauvegarde"
id="$(api POST /api/profiles/Essai1/action '{"action": "backup"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["job"])')"
attendre_tache "$id" 5

etape "Retour au francais (reglage par defaut)"
api PUT /api/settings '{"language": "fr"}'; echo
curl -sS -b "$JAR" -X POST -H 'X-GDS: 1' -H 'Content-Type: application/json' --data '{"game": "rust", "name": "a b"}' "$URL/api/profiles"; echo

etape "ESSAI ANGLAIS REUSSI"
