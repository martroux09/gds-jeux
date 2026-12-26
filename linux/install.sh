#!/usr/bin/env bash
# Installation de GDS Jeux (version Linux) sur Ubuntu (24.04 teste en priorite).
#   ./install.sh            -> panneau + jeux avec serveur Linux (Palworld, Rust)
#   ./install.sh --windows  -> ajoute Wine pour les jeux experimentaux sans serveur Linux (ARK, Conan, Farming)
#   ./install.sh --port 8002
# A lancer avec votre compte normal (PAS root) : sudo est demande seulement pour apt et le "linger".
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT=8001
FARMING=0
while [ $# -gt 0 ]; do
  case "$1" in
    --windows|--farming) FARMING=1 ;;
    --port) PORT="$2"; shift ;;
    *) echo "Option inconnue : $1"; exit 1 ;;
  esac
  shift
done

vert() { printf '\033[1;32m%s\033[0m\n' "$*"; }
jaune() { printf '\033[1;33m%s\033[0m\n' "$*"; }
rouge() { printf '\033[1;31m%s\033[0m\n' "$*"; }

if [ "$(id -u)" -eq 0 ]; then
  rouge "Ne lancez pas ce script en root : utilisez votre compte normal (sudo sera demande au besoin)."
  exit 1
fi

vert "== GDS Jeux : installation dans $APP_DIR (port $PORT) =="

# ---------------------------------------------------------------- paquets
vert "1/7 Paquets systeme (sudo)"
sudo apt-get update -y
sudo apt-get install -y python3 python3-venv python3-pip git curl tar ca-certificates lib32gcc-s1 lib32stdc++6
if [ "$FARMING" -eq 1 ]; then
  vert "    + Wine et ecran virtuel (ARK Ascended, Conan Exiles, Farming Simulator 25)"
  sudo dpkg --add-architecture i386
  sudo apt-get update -y
  sudo apt-get install -y wine wine64 wine32:i386 xvfb xauth winbind
fi

# ---------------------------------------------------------------- linger
vert "2/7 Services utilisateur permanents (loginctl enable-linger)"
# sans ca, systemd arrete les serveurs de jeu quand vous fermez votre session SSH
sudo loginctl enable-linger "$USER"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

# ---------------------------------------------------------------- python
vert "3/7 Environnement Python"
if [ ! -x "$APP_DIR/.venv/bin/python" ]; then
  python3 -m venv "$APP_DIR/.venv"
fi
"$APP_DIR/.venv/bin/pip" install --upgrade pip -q
"$APP_DIR/.venv/bin/pip" install -r "$APP_DIR/requirements.txt" -q
mkdir -p "$APP_DIR/data" "$HOME/serveurs"
chmod 700 "$APP_DIR/data"

# ---------------------------------------------------------------- mot de passe
vert "4/7 Mot de passe du panneau"
if [ -f "$APP_DIR/data/auth.json" ] && grep -q '"hash"' "$APP_DIR/data/auth.json"; then
  echo "    Mot de passe deja defini (le changer : ./gds.sh motdepasse)."
else
  (cd "$APP_DIR" && .venv/bin/python -m gdsweb.auth)
fi

vert "5/7 Verification du port $PORT"
if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$PORT\$"; then
  if ! systemctl --user is-active --quiet gds-web.service; then
    rouge "    Le port $PORT est deja utilise par un autre programme. Relancez avec : ./install.sh --port 8002"
    exit 1
  fi
fi

# ---------------------------------------------------------------- service
vert "6/7 Service systemd (gds-web, demarre automatiquement)"
mkdir -p "$HOME/.config/systemd/user"
cat > "$HOME/.config/systemd/user/gds-web.service" <<EOF
[Unit]
Description=GDS Jeux - gestionnaire de serveurs de jeux
After=network-online.target

[Service]
WorkingDirectory=$APP_DIR
ExecStart=$APP_DIR/.venv/bin/python -m uvicorn gdsweb.main:app --host 0.0.0.0 --port $PORT --proxy-headers
Restart=on-failure
RestartSec=5
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=default.target
EOF
echo "$PORT" > "$APP_DIR/data/port"
systemctl --user daemon-reload
systemctl --user enable gds-web.service >/dev/null
systemctl --user restart gds-web.service
sleep 3
if systemctl --user is-active --quiet gds-web.service; then
  echo "    Service actif."
else
  rouge "    Le service ne demarre pas. Journal :"
  journalctl --user -u gds-web.service -n 30 --no-pager || true
  exit 1
fi

# ---------------------------------------------------------------- pare-feu
vert "7/7 Pare-feu"
if command -v ufw >/dev/null && sudo ufw status | grep -q "Status: active"; then
  jaune "    ufw est actif. Ouverture du panneau ($PORT/tcp) et des ports de jeu par defaut."
  sudo ufw allow "$PORT/tcp" >/dev/null
  sudo ufw allow 28015:28016/udp >/dev/null
  # Palworld (8211, 8214), ARK et Conan (7777-7779)
  sudo ufw allow 8211/udp >/dev/null
  sudo ufw allow 8214/udp >/dev/null
  sudo ufw allow 7777:7779/udp >/dev/null
  sudo ufw allow 28017/tcp >/dev/null
else
  echo "    ufw inactif : rien a faire."
fi

echo
vert "== Termine ! =="
jaune "Le panneau repond seulement au reseau local et aux VPN. N'ouvrez JAMAIS le port $PORT dans votre routeur."
echo "Ouvrez le panneau dans un navigateur :"
for ip in $(hostname -I 2>/dev/null); do
  case "$ip" in *:*) ;; *) echo "    http://$ip:$PORT" ;; esac
done
if command -v tailscale >/dev/null; then
  ts=$(tailscale ip -4 2>/dev/null | head -n1 || true)
  [ -n "$ts" ] && echo "    http://$ts:$PORT   (Tailscale)"
fi
echo
echo "Pour que des joueurs d'Internet rejoignent un serveur Rust : redirigez sur votre routeur"
echo "les ports UDP du serveur (28015 et 28016 par defaut) vers cette machine."
echo "N'ouvrez JAMAIS le port du panneau ($PORT) ni le port RCON sur Internet."
echo
echo "Commandes utiles : ./gds.sh statut | journal | maj | motdepasse | redemarrer"
