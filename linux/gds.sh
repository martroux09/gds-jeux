#!/usr/bin/env bash
# Petites commandes d'entretien de GDS Jeux.
set -euo pipefail
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
cd "$APP_DIR"

case "${1:-aide}" in
  statut)
    systemctl --user status gds-web.service --no-pager || true
    echo
    echo "Serveurs de jeu en cours :"
    systemctl --user list-units 'gds-*' --no-pager --plain | grep -v '^gds-web' || echo "  (aucun)"
    ;;
  journal)
    journalctl --user -u gds-web.service -n 100 -f
    ;;
  redemarrer)
    systemctl --user restart gds-web.service
    echo "Panneau redemarre (les serveurs de jeu continuent de tourner)."
    ;;
  motdepasse)
    .venv/bin/python -m gdsweb.auth
    ;;
  verifier)
    .venv/bin/python -m gdsweb.update check
    ;;
  maj)
    echo "Mise a jour de GDS Jeux..."
    set +e
    .venv/bin/python -m gdsweb.update apply
    rc=$?
    set -e
    if [ "$rc" -eq 3 ]; then exit 0; fi
    if [ "$rc" -ne 0 ]; then echo "Mise a jour impossible (rien n'a ete change)."; exit "$rc"; fi
    .venv/bin/pip install -r requirements.txt -q
    systemctl --user restart gds-web.service
    echo "GDS Jeux mis a jour et redemarre."
    ;;
  apres-maj)
    # lance par le bouton de la page, une fois le nouveau code installe
    .venv/bin/pip install -r requirements.txt -q
    systemctl --user restart gds-web.service
    ;;
  *)
    echo "Utilisation : ./gds.sh statut | journal | redemarrer | motdepasse | verifier | maj"
    ;;
esac
