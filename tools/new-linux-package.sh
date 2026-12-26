#!/usr/bin/env bash
# Fabrique dist/GdSJeux-Linux-<version>.tar.gz et son empreinte SHA-256 (version Linux de GDS Jeux).
# Le contenu est celui du dossier linux/ (sans les tests), avec VERSION, LICENSE et update.json.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "VERSION invalide : $VERSION"; exit 1; }
OUT="${1:-$ROOT/dist}"
NAME="GdSJeux-Linux-$VERSION"
STAGE="$(mktemp -d)"
TOP="$STAGE/gds-jeux-linux"
mkdir -p "$TOP" "$OUT"
cp -r "$ROOT/linux/gdsweb" "$ROOT/linux/static" "$TOP/"
cp "$ROOT/linux/install.sh" "$ROOT/linux/gds.sh" "$ROOT/linux/requirements.txt" "$ROOT/linux/README.md" "$ROOT/linux/update.json" "$TOP/"
cp "$ROOT/VERSION" "$ROOT/LICENSE" "$TOP/"
mkdir -p "$TOP/docs" && cp "$ROOT/docs/GUIDE.md" "$ROOT/docs/GUIDE.en.md" "$TOP/docs/"
chmod 755 "$TOP/install.sh" "$TOP/gds.sh"
find "$TOP" -name '__pycache__' -type d -prune -exec rm -rf {} +
# Garde-fou : aucune donnee propre a une installation ne doit partir dans l'archive.
for bad in data .venv auth.json machines.json; do
  if find "$TOP" -name "$bad" | grep -q .; then echo "$bad ne doit pas etre dans l'archive."; exit 1; fi
done
tar -C "$STAGE" --owner=0 --group=0 -czf "$OUT/$NAME.tar.gz" gds-jeux-linux
(cd "$OUT" && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256")
rm -rf "$STAGE"
echo "$OUT/$NAME.tar.gz"
