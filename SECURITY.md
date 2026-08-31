# Política de segurança

## Versões com suporte

A versão mais recente publicada em Releases.

## Reportando uma vulnerabilidade

Não abra issue pública para vulnerabilidades. Use
**Security → Report a vulnerability** no GitHub (GitHub Security Advisories),
ou entre em contato pelo perfil do mantenedor.

Retorno esperado em até 7 dias.

## Superfície de ataque relevante

O Super Notes é um app local sem servidor. Os pontos que mais importam:

- **Subprocessos** — o app executa `whisper-cli` e fala com o Ollama em `localhost`.
  Um caminho de binário configurado pelo usuário é executado como o usuário.
- **Keychain** — o refresh token do Google fica no Keychain sob o serviço
  `com.lucasrezende.supernotes`.
- **Servidor loopback do OAuth** — sobe temporariamente em `127.0.0.1` numa porta
  efêmera, aceita **uma** requisição, valida o parâmetro `state` contra CSRF e encerra.
- **Webhook** — envia dados para uma URL definida pelo usuário, assinada com HMAC-SHA256.
- **Sem sandbox** — necessário para lançar subprocessos e ler modelos em caminhos
  arbitrários. O app não pede nenhuma permissão do macOS que não use.

## O que não é vulnerabilidade

- O aviso do Gatekeeper em builds não notarizadas (conhecido e documentado).
- O app conseguir ler os próprios arquivos em `~/Library/Application Support/SuperNotes/`.
