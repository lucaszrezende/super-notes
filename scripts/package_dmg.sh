#!/usr/bin/env bash
# Empacota o .app em um DMG com atalho para /Applications. Usa apenas hdiutil.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VERSION="$(tr -d '[:space:]' < VERSION)"
DIST="$ROOT/.dist"
APP="$DIST/Super Notes.app"
DMG="$DIST/SuperNotes-$VERSION.dmg"
STAGE="$DIST/dmg-stage"

[[ -d "$APP" ]] || { echo "erro: $APP não existe. Rode ./scripts/build_app.sh antes."; exit 1; }

rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

cat > "$STAGE/LEIA-ME.txt" <<'TXT'
Super Notes — instalação

1. Arraste "Super Notes.app" para a pasta Applications ao lado.
2. Na PRIMEIRA vez, abra com clique direito → Abrir → Abrir.
   (Necessário porque o app ainda não é notarizado pela Apple.)
3. Conceda as permissões de Microfone e Calendário quando pedidas.

Se o macOS bloquear mesmo assim, rode no Terminal:
   xattr -dr com.apple.quarantine "/Applications/Super Notes.app"

Tudo roda 100% local. Nenhum áudio sai do seu Mac.
TXT

hdiutil create -volname "Super Notes $VERSION" \
  -srcfolder "$STAGE" -ov -format UDZO -fs HFS+ "$DMG" >/dev/null

rm -rf "$STAGE"
shasum -a 256 "$DMG" | tee "$DMG.sha256"
echo "$DMG"
