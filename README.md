<div align="center">

<img src="site/icon.png" width="112" alt="Super Notes">

# Super Notes

**Fale. O resto ele faz.**

Segure um atalho, diga o que precisa lembrar e para quando.
O Super Notes transcreve, entende e cria o lembrete nos seus calendários —
inteiramente dentro do seu Mac.

[![CI](https://github.com/lucaszrezende/super-notes/actions/workflows/ci.yml/badge.svg)](https://github.com/lucaszrezende/super-notes/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/lucaszrezende/super-notes?label=vers%C3%A3o)](https://github.com/lucaszrezende/super-notes/releases/latest)
[![Licença](https://img.shields.io/badge/licen%C3%A7a-MIT-blue)](LICENSE)
[![macOS](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)](#requisitos)

[**⬇️ Baixar**](https://github.com/lucaszrezende/super-notes/releases/latest) ·
[**🌐 Site**](https://whisperpro.com.br/supernotes) ·
[**🔒 Privacidade**](site/privacy.html)

</div>

---

> 🎙️ *“me lembra de levar a Bia no dentista quinta que vem às três da tarde, e avisa meia hora antes”*
>
> 🔔 **Levar a Bia no dentista** — quinta, 10 de setembro, 15:00, alerta 30 min antes
> ✓ Apple Calendar ✓ Google Calendar · `@Bia` `#saúde`

## Por que existe

Anotar lembrete é atrito. Abrir o calendário, achar o dia, digitar o título, configurar o alerta —
são 40 segundos que fazem você simplesmente não anotar. Falar leva 4 segundos.

O que existe pronto para isso ou manda seu áudio para a nuvem, ou entende mal português,
ou erra a data. O Super Notes resolve os três: roda local, usa Whisper de verdade,
e **nunca deixa a IA calcular datas**.

## Como funciona

```
  segurar atalho          whisper.cpp            LLM local           DateParser
  ──────────────►  WAV  ──────────────►  texto ──────────►  intenção ──────────►  Note
     (você fala)          (Metal/GPU)         (Ollama)      (determinístico)        │
                                                                                    ▼
                                            Apple Calendar · Lembretes · Google Calendar
                                            .ics · webhook · notificação do macOS
```

**A decisão de arquitetura que mais importa:** a LLM extrai a *expressão temporal literal*
(`"quinta que vem às três"`) e nunca a data final. Quem converte para um `Date` é um parser
determinístico de português e inglês, coberto por ~70 asserções que rodam no CI.
LLMs pequenas erram aritmética de calendário com frequência; código não erra.

## Recursos

| | |
|---|---|
| 🎙️ **Segurar para falar** | Atalho global em qualquer app. Sem janela, sem quebrar o fluxo. |
| 🧠 **Entende português** | “daqui a duas horas”, “toda segunda”, “fim do mês”, “quinze para as três”. |
| 📅 **Vai onde você já usa** | Apple Calendar, Lembretes, Google Calendar, `.ics`, webhook assinado. |
| 🗣️ **Comandos por voz** | “o que eu tenho amanhã?”, “marca o dentista como feito”, “adia pra sexta”. |
| 👥 **Modo reunião** | Grava, transcreve em blocos e devolve resumo, decisões e itens de ação. |
| 🔍 **Busca semântica** | Acha por ideia, não por palavra exata. Embeddings locais. |
| 📋 **Captura de texto** | Selecione texto em qualquer app e transforme em tarefa com data. |
| ☀️ **Resumo do dia** | Notificação matinal com notas locais + eventos dos seus calendários. |
| 📤 **Sem lock-in** | Exporta em Markdown (Obsidian), JSON e `.ics`. Backups automáticos. |
| 🔒 **Sem nuvem** | Sem conta, sem telemetria, sem servidor. Funciona em modo avião. |

## Instalação

### Pronto para usar

1. Baixe o `.dmg` em [Releases](https://github.com/lucaszrezende/super-notes/releases/latest)
2. Arraste **Super Notes** para `Applications`
3. **Primeira abertura:** clique com o botão direito → **Abrir** → **Abrir**
   *(necessário enquanto o app não for notarizado pela Apple)*
4. Siga o assistente — ele baixa o modelo Whisper e a LLM local

Se o macOS insistir em bloquear:

```bash
xattr -dr com.apple.quarantine "/Applications/Super Notes.app"
```

### Compilando do código-fonte

Não precisa de Xcode — as Command Line Tools bastam.

```bash
git clone https://github.com/lucaszrezende/super-notes.git
cd REPO
make app        # gera .dist/Super Notes.app
make run        # gera e abre
make test       # roda os auto-testes
make dmg        # gera o instalador
```

### Dependências opcionais

```bash
brew install whisper-cpp     # motor de transcrição (o app também aceita o da Apple)
brew install --cask ollama   # LLM local (sem ela, o parser determinístico assume)
ollama pull qwen3:4b         # modelo recomendado
```

O app funciona sem nenhuma das duas — só com menos precisão em frases complexas.

## Escolha dos modelos

### Transcrição — Whisper

| Modelo | Tamanho | Velocidade | Quando usar |
|---|---|---|---|
| **large-v3-turbo** ⭐ | 1,6 GB | ~8× mais rápido | Padrão. Precisão quase igual ao large-v3. |
| large-v3 | 3,1 GB | base | Máxima precisão: áudio ruim, sotaque forte, muitos nomes. |
| large-v3-turbo q5_0 | 574 MB | muito rápido | Pouco espaço em disco. |
| small / base | 488 / 148 MB | instantâneo | Macs modestos, frases curtas. |

### Compreensão — LLM local

| Modelo | Tamanho | Português | Quando usar |
|---|---|---|---|
| **qwen3:4b** ⭐ | 2,6 GB | excelente | Padrão. Melhor equilíbrio PT-BR + JSON estruturado. |
| llama3.2:3b | 2,0 GB | boa | O mais rápido dos bons. Ideal com 8 GB de RAM. |
| gemma3:4b | 3,3 GB | excelente | Ótimo português, mais pesado. |
| qwen3:1.7b | 1,4 GB | boa | Ultraleve, Macs antigos. |

Todos baixáveis direto pelos Ajustes do app.

## Requisitos

- macOS 14 Sonoma ou superior
- Apple Silicon (recomendado, usa Metal) ou Intel — as releases trazem binário universal
- ~2 GB livres no mínimo; ~6 GB para a configuração de máxima qualidade

## Privacidade

Não existe servidor do Super Notes. Áudio, transcrição e notas ficam em
`~/Library/Application Support/SuperNotes/`. O microfone só liga enquanto você segura o atalho.

As únicas conexões de rede: baixar os modelos que você pediu, checar atualização no GitHub
(desligável), e — apenas se você conectar — a API do Google Calendar.
Detalhes na [política de privacidade](site/privacy.html).

## Configurar o Google Calendar

O app usa OAuth 2.0 com PKCE e loopback, sem client secret. Você cria a credencial na sua própria
conta Google, então nenhum terceiro fica no meio:

1. [Google Cloud Console](https://console.cloud.google.com) → crie um projeto
2. **APIs e serviços → Biblioteca** → ative a **Google Calendar API**
3. **Tela de consentimento OAuth** → tipo **Externo** → adicione seu e-mail em *Usuários de teste*
4. **Credenciais → Criar credenciais → ID do cliente OAuth → App para computador**
5. Copie o **Client ID** e cole em *Ajustes → Integrações → Google Calendar*

Se você usa o Google Calendar já sincronizado no app Calendário da Apple,
não precisa disso — o destino Apple Calendar já cobre.

## Desenvolvimento

Veja [CONTRIBUTING.md](CONTRIBUTING.md) para estrutura do projeto e regras de código.

```
Sources/SuperNotes/
  App/            entrada, AppDelegate, injeção de dependência
  Core/           modelos, protocolos, persistência, busca, auto-testes
  Audio/          gravação, atalho global, arquivo de áudio
  Transcription/  motores Whisper e Apple, gerenciador de modelos
  Intelligence/   clientes de LLM, prompts, extração, parser de datas
  Integrations/   EventKit, Google Calendar, ICS, webhook, sincronização
  Notifications/  agendamento e resumo diário
  UI/             SwiftUI: HUD de captura, janela principal, ajustes
```

## Publicando uma versão

```bash
echo "1.0.1" > VERSION
git commit -am "release 1.0.1" && git tag v1.0.1 && git push --tags
```

O workflow de release compila universal, assina, gera o `.dmg`, publica no GitHub Releases
e atualiza o site. Para builds assinadas e notarizadas, adicione os secrets do repositório:

| Secret | O que é |
|---|---|
| `MACOS_CERTIFICATE` | base64 do `.p12` do certificado Developer ID Application |
| `MACOS_CERTIFICATE_PWD` | senha do `.p12` |
| `MACOS_SIGN_IDENTITY` | `Developer ID Application: Seu Nome (TEAMID)` |
| `AC_USERNAME` / `AC_PASSWORD` / `AC_TEAM_ID` | Apple ID, senha específica de app e Team ID |

Sem esses secrets o release sai assinado ad-hoc e funciona — só mostra o aviso do Gatekeeper.

## Licença

[MIT](LICENSE) © 2026 Lucas Rezende
