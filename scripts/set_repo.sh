#!/usr/bin/env bash
# Aponta o projeto para o seu repositório no GitHub.
#   ./scripts/set_repo.sh <owner> [repo] [url-do-site]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

OWNER="${1:?uso: ./scripts/set_repo.sh <owner-do-github> [nome-do-repo]}"
REPO="${2:-super-notes}"
SITE="${3:-https://whisperpro.com.br/supernotes}"

echo "▸ apontando para github.com/$OWNER/$REPO"

# README (badges e links)
sed -i '' -e "s|OWNER/REPO|$OWNER/$REPO|g" -e "s|OWNER\.github\.io/REPO|$OWNER.github.io/$REPO|g" README.md

# AppInfo, no código Swift
FILE="Sources/SuperNotes/Core/Paths.swift"
sed -i '' \
  -e "s|https://github.com/[^\"]*/super-notes|https://github.com/$OWNER/$REPO|g" \
  -e "s|static let siteURL = \"[^\"]*\"|static let siteURL = \"$SITE\"|" \
  -e "s|https://api.github.com/repos/[^\"]*/super-notes/releases/latest|https://api.github.com/repos/$OWNER/$REPO/releases/latest|g" \
  "$FILE"

# Fallback do site para domínio próprio
sed -i '' -e "s|owner = 'lucasrezende'; repo = 'super-notes';|owner = '$OWNER'; repo = '$REPO';|" site/index.html

echo "▸ pronto. Confira:"
grep -n "github" Sources/SuperNotes/Core/Paths.swift | head -5
