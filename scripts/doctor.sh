#!/usr/bin/env bash
# Diagnóstico do ambiente do Super Notes. Rode antes de abrir uma issue.
set -uo pipefail

ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
head_() { printf '\n\033[1;35m▸ %s\033[0m\n' "$*"; }

SUPPORT="$HOME/Library/Application Support/SuperNotes"

head_ "Sistema"
ok "macOS $(sw_vers -productVersion) · $(uname -m)"
MEM=$(( $(sysctl -n hw.memsize) / 1073741824 ))
[[ $MEM -ge 16 ]] && ok "${MEM} GB de RAM" || warn "${MEM} GB de RAM — prefira modelos menores"
FREE=$(df -g "$HOME" | awk 'NR==2{print $4}')
[[ ${FREE:-0} -ge 5 ]] && ok "${FREE} GB livres" || warn "${FREE} GB livres — pode faltar espaço para os modelos"

head_ "Ferramentas de build"
swift --version >/dev/null 2>&1 && ok "Swift $(swift --version 2>&1 | head -1 | sed 's/.*version //;s/ .*//')" || bad "Swift não encontrado — instale as Command Line Tools: xcode-select --install"

head_ "Transcrição"
WHISPER=""
for c in /opt/homebrew/bin/whisper-cli /usr/local/bin/whisper-cli /opt/homebrew/bin/whisper-cpp; do
  [[ -x "$c" ]] && { WHISPER="$c"; break; }
done
if [[ -n "$WHISPER" ]]; then
  ok "whisper-cli em $WHISPER"
else
  warn "whisper-cli não encontrado — instale com: brew install whisper-cpp"
  warn "  (sem ele o app usa o reconhecimento de fala da Apple)"
fi
MODELS="$SUPPORT/models/whisper"
if [[ -d "$MODELS" ]] && compgen -G "$MODELS/*.bin" >/dev/null; then
  for m in "$MODELS"/*.bin; do ok "modelo: $(basename "$m") ($(du -h "$m" | cut -f1))"; done
else
  warn "nenhum modelo Whisper baixado — baixe pelos Ajustes do app"
fi

head_ "LLM local"
if curl -sf -m 3 http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then
  ok "Ollama rodando"
  TAGS=$(curl -sf -m 3 http://127.0.0.1:11434/api/tags | grep -o '"name":"[^"]*"' | sed 's/"name":"//;s/"//' || true)
  if [[ -n "$TAGS" ]]; then
    while IFS= read -r t; do ok "  modelo: $t"; done <<< "$TAGS"
  else
    warn "  nenhum modelo baixado — rode: ollama pull qwen3:4b"
  fi
elif command -v ollama >/dev/null 2>&1; then
  warn "Ollama instalado mas não está rodando — abra o app Ollama ou rode: ollama serve"
elif curl -sf -m 3 http://127.0.0.1:8080/v1/models >/dev/null 2>&1; then
  ok "llama.cpp server rodando em :8080"
else
  warn "nenhuma LLM local detectada — o app cai para o parser determinístico de datas"
  warn "  para o melhor resultado: brew install --cask ollama && ollama pull qwen3:4b"
fi

head_ "Dados do Super Notes"
if [[ -d "$SUPPORT" ]]; then
  ok "pasta de dados: $SUPPORT"
  [[ -f "$SUPPORT/notes.json" ]] && ok "notas: $(grep -o '"id"' "$SUPPORT/notes.json" 2>/dev/null | wc -l | tr -d ' ') registros" || warn "ainda sem notas"
  [[ -d "$SUPPORT/audio" ]] && ok "áudio: $(du -sh "$SUPPORT/audio" 2>/dev/null | cut -f1)"
  [[ -f "$SUPPORT/logs/supernotes.log" ]] && ok "log: $SUPPORT/logs/supernotes.log"
else
  warn "app ainda não foi executado"
fi

head_ "App instalado"
for p in "/Applications/Super Notes.app" "$HOME/Applications/Super Notes.app" "$(pwd)/.dist/Super Notes.app"; do
  if [[ -d "$p" ]]; then
    V=$(defaults read "$p/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo "?")
    ok "$p (versão $V)"
    codesign --verify --deep --strict "$p" 2>/dev/null && ok "  assinatura válida" || bad "  assinatura inválida"
    spctl -a -t exec "$p" 2>/dev/null && ok "  aprovado pelo Gatekeeper" || warn "  não notarizado (clique direito → Abrir na primeira vez)"
  fi
done

printf '\n\033[1;35m▸ Fim do diagnóstico\033[0m\n\n'
