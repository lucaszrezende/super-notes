#!/usr/bin/env bash
# Build + abre o app, mostrando o log ao vivo.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${CONFIG:-debug}" "$ROOT/scripts/build_app.sh"
pkill -x SuperNotes 2>/dev/null || true
open "$ROOT/.dist/Super Notes.app"
echo "▸ log: tail -f ~/Library/Application\\ Support/SuperNotes/logs/supernotes.log"
