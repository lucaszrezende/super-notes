# Changelog

Formato baseado em [Keep a Changelog](https://keepachangelog.com/pt-BR/1.1.0/)
e [Versionamento Semântico](https://semver.org/lang/pt-BR/).

## [1.0.0] — 2026-08-31

Primeira versão pública.

### Adicionado
- Captura por voz com atalho global "segurar para falar" (Carbon hotkey, sem exigir Acessibilidade)
- Transcrição local com whisper.cpp — large-v3, large-v3-turbo e variantes quantizadas, com Metal
- Motor alternativo de transcrição usando o reconhecimento on-device da Apple (sem download)
- Extração de intenção com LLM local via Ollama ou llama.cpp server
- Catálogo de modelos recomendados: Qwen3 4B, Llama 3.2 3B, Gemma 3 4B, Qwen3 1.7B, Phi-4 Mini
- Parser determinístico de datas PT-BR/EN — a LLM extrai a expressão, o código resolve a data
- Sincronização com Apple Calendar, Apple Lembretes, Google Calendar (OAuth PKCE), arquivos .ics e webhook assinado
- Notificações com ações de concluir e adiar (10 min / 1 h / amanhã)
- Comandos de voz: consultar agenda, concluir, adiar, cancelar e buscar
- Modo reunião com transcrição incremental, resumo, decisões e itens de ação
- Busca semântica local com NLEmbedding e fallback lexical
- Captura de texto selecionado em qualquer app
- Resumo diário programável
- Exportação em Markdown (Obsidian), JSON e .ics; backups rotativos automáticos
- Horário silencioso, retenção de áudio configurável e verificação opcional de atualização
- Onboarding em 5 passos com download dos modelos embutido
