#!/usr/bin/env bash
# Monta SuperNotes.app a partir do build SwiftPM. Funciona apenas com as
# Command Line Tools — não requer Xcode.
#
#   ./scripts/build_app.sh                  # release, arm64, assinatura ad-hoc
#   UNIVERSAL=1 ./scripts/build_app.sh      # binário universal (arm64 + x86_64)
#   CONFIG=debug ./scripts/build_app.sh     # build de debug
#   SIGN_IDENTITY="Developer ID Application: Fulano (TEAMID)" ./scripts/build_app.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIG="${CONFIG:-release}"
UNIVERSAL="${UNIVERSAL:-0}"
BUNDLE_ID="${BUNDLE_ID:-com.lucasrezende.supernotes}"
VERSION="$(tr -d '[:space:]' < VERSION)"
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
DIST="$ROOT/.dist"
APP="$DIST/Super Notes.app"

log() { printf '\033[1;35m▸\033[0m %s\n' "$*"; }

log "Super Notes $VERSION (build $BUILD_NUMBER) — config=$CONFIG universal=$UNIVERSAL"

# ---------------------------------------------------------------- compilação
BUILD_ARGS=(build -c "$CONFIG" --disable-sandbox)
if [[ "$UNIVERSAL" == "1" ]]; then
  BUILD_ARGS+=(--arch arm64 --arch x86_64)
fi
log "swift ${BUILD_ARGS[*]}"
swift "${BUILD_ARGS[@]}"

BIN_PATH="$(swift build -c "$CONFIG" $([[ "$UNIVERSAL" == "1" ]] && echo "--arch arm64 --arch x86_64") --show-bin-path)"
EXECUTABLE="$BIN_PATH/SuperNotes"
[[ -f "$EXECUTABLE" ]] || { echo "executável não encontrado em $EXECUTABLE"; exit 1; }

# ------------------------------------------------------------ estrutura .app
log "montando bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$EXECUTABLE" "$APP/Contents/MacOS/SuperNotes"
chmod +x "$APP/Contents/MacOS/SuperNotes"

sed -e "s|__VERSION__|$VERSION|g" \
    -e "s|__BUILD__|$BUILD_NUMBER|g" \
    -e "s|__BUNDLE_ID__|$BUNDLE_ID|g" \
    Resources/Info.plist.template > "$APP/Contents/Info.plist"

printf 'APPL????' > "$APP/Contents/PkgInfo"

# ----------------------------------------------------------------- ícone
log "gerando ícone"
ICON_TMP="$ROOT/.build/icon"
rm -rf "$ICON_TMP"; mkdir -p "$ICON_TMP"
if swift scripts/make_icon.swift "$ICON_TMP" >/dev/null 2>&1; then
  iconutil -c icns "$ICON_TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
else
  echo "  aviso: geração de ícone falhou; seguindo sem ícone"
fi

# ------------------------------------------------------------------ assinatura
if [[ -n "$SIGN_IDENTITY" ]]; then
  log "assinando com Developer ID: $SIGN_IDENTITY"
  codesign --force --deep --options runtime --timestamp \
    --entitlements Resources/SuperNotes.entitlements \
    --sign "$SIGN_IDENTITY" "$APP"
else
  log "assinando ad-hoc (sem Developer ID)"
  codesign --force --deep \
    --entitlements Resources/SuperNotes.entitlements \
    --sign - "$APP"
fi
codesign --verify --deep --strict "$APP" && log "assinatura verificada"

log "pronto: $APP"
echo "$APP"
