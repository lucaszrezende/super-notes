#!/usr/bin/env bash
# Teste ponta-a-ponta do pipeline real: áudio → Whisper → LLM → Note.
# Usa os fixtures em Tests/fixtures/ (áudio sintetizado com `say`).
#
#   ./scripts/e2e_test.sh            # roda tudo
#   ./scripts/e2e_test.sh f1         # roda só um fixture
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BIN="./.build/debug/SuperNotes"
[[ -x "$BIN" ]] || { echo "compile antes: swift build"; exit 1; }

FIXTURES="Tests/fixtures"
ONLY="${1:-}"
PASS=0; FAIL=0

printf '\033[1;35m▸ Teste ponta-a-ponta (áudio → Whisper → LLM → Note)\033[0m\n\n'

for wav in "$FIXTURES"/*.wav; do
  name=$(basename "$wav" .wav)
  [[ -n "$ONLY" && "$name" != "$ONLY" ]] && continue

  expected=$(grep -P "^$name\t" "$FIXTURES/expected.tsv" 2>/dev/null || grep "^$name	" "$FIXTURES/expected.tsv")
  printf '\033[1m%s\033[0m  %s\n' "$name" "$(echo "$expected" | cut -f2-)"

  out=$("$BIN" --pipeline "$wav" 2>&1)
  code=$?

  if [[ $code -ne 0 ]]; then
    printf '  \033[31m✗ falhou (exit %d)\033[0m\n%s\n\n' "$code" "$(echo "$out" | head -6 | sed 's/^/    /')"
    FAIL=$((FAIL+1)); continue
  fi

  printf '%s\n\n' "$(echo "$out" | sed 's/^/    /')"
  PASS=$((PASS+1))
done

printf '\033[1;35m▸ %d ok · %d falhas\033[0m\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
