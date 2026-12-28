#!/usr/bin/env bash
# Captures du panneau Linux avec plusieurs apparences (Reglages generaux > Apparence), sur un
# Ubuntu jetable (runner GitHub). Aucun vrai serveur de jeu n'est installe.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PW="essai-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
URL="http://127.0.0.1:8001"
JAR="$(mktemp)"
ARC="$("$ROOT/tools/new-linux-package.sh" "$HOME/dist" | tail -1)"
tar -xzf "$ARC" -C "$HOME"
cd "$HOME/gds-jeux-linux"
GDS_ADMIN_PASSWORD="$PW" ./install.sh
api() { curl -fsS -b "$JAR" -c "$JAR" -X "$1" -H 'X-GDS: 1' -H 'Content-Type: application/json' ${3:+--data "$3"} "$URL$2"; }
curl -fsS -c "$JAR" -H 'Content-Type: application/json' --data "{\"password\": \"$PW\"}" "$URL/api/login" >/dev/null
api POST /api/profiles '{"game": "ark", "name": "Essai1"}' >/dev/null
python3 -m venv "$HOME/pw" && "$HOME/pw/bin/pip" -q install playwright && "$HOME/pw/bin/python" -m playwright install --with-deps chromium >/dev/null
timeout 600 "$HOME/pw/bin/python" -u "$ROOT/tools/linux-captures-apparence.py" "$URL" "$PW" "$HOME/captures"
