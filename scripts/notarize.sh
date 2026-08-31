#!/usr/bin/env bash
# Notariza o DMG na Apple. Requer conta Apple Developer.
# Variáveis necessárias:
#   AC_USERNAME  = seu Apple ID
#   AC_PASSWORD  = senha específica de app (appleid.apple.com → Segurança)
#   AC_TEAM_ID   = seu Team ID (10 caracteres)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
DMG="${1:-$ROOT/.dist/SuperNotes-$VERSION.dmg}"

: "${AC_USERNAME:?defina AC_USERNAME}"
: "${AC_PASSWORD:?defina AC_PASSWORD}"
: "${AC_TEAM_ID:?defina AC_TEAM_ID}"

echo "▸ enviando para notarização: $DMG"
xcrun notarytool submit "$DMG" \
  --apple-id "$AC_USERNAME" --password "$AC_PASSWORD" --team-id "$AC_TEAM_ID" \
  --wait --timeout 30m

echo "▸ grampeando o ticket"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
echo "▸ notarização concluída"
