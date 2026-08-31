# Arquitetura

Documento para quem vai mexer no código. Explica as decisões que não são óbvias
olhando os arquivos.

## Visão geral

```
┌──────────────┐   hold ⌥Space   ┌──────────────┐
│ HotkeyManager│ ───────────────►│AudioRecorder │  AVAudioEngine → WAV 16 kHz mono
└──────────────┘                 └──────┬───────┘
                                        │ URL do WAV
                                        ▼
                              ┌────────────────────┐
                              │TranscriptionService│  escolhe o motor + fallback
                              └─────────┬──────────┘
                        ┌───────────────┴───────────────┐
                        ▼                               ▼
              ┌──────────────────┐            ┌──────────────────┐
              │ WhisperCppEngine │            │ AppleSpeechEngine│
              │ (subprocesso)    │            │ (on-device)      │
              └────────┬─────────┘            └────────┬─────────┘
                       └──────────────┬────────────────┘
                                      ▼ TranscriptionResult
                          ┌───────────────────────┐
                          │  VoiceCommandRouter   │ é comando ou nota nova?
                          └───────────┬───────────┘
                            comando ◄─┤─► nota nova
                                      ▼
                          ┌───────────────────────┐
                          │    IntentExtractor    │
                          │  ┌─────────────────┐  │
                          │  │   LLMService    │  │  Ollama / llama.cpp
                          │  │  (só semântica) │  │  JSON Schema estrito
                          │  └────────┬────────┘  │
                          │           ▼           │
                          │  ┌─────────────────┐  │
                          │  │   DateParser    │  │  ← quem resolve a data
                          │  │(determinístico) │  │
                          │  └─────────────────┘  │
                          └───────────┬───────────┘
                                      ▼ Note
              ┌───────────────────────┼───────────────────────┐
              ▼                       ▼                       ▼
       ┌───────────┐         ┌────────────────┐      ┌────────────────┐
       │ NoteStore │         │SyncCoordinator │      │NotificationSch.│
       │  + índice │         └───────┬────────┘      └────────────────┘
       └───────────┘                 │
                    ┌────────┬───────┼────────┬────────┐
                    ▼        ▼       ▼        ▼        ▼
                 Apple    Apple   Google    .ics   Webhook
               Calendar Lembretes Calendar
```

## A decisão central: a LLM não calcula datas

Modelos de 1–4 B erram aritmética de calendário com frequência alta o bastante para
tornar o app inútil — “quinta que vem” vira a quinta errada, “daqui a duas horas”
vira um horário aleatório, e o erro é silencioso.

Por isso o `ExtractedIntent.when` é um **`DateSpec` descritivo**, não uma data:

```swift
DateSpec(kind: .phrase, phrase: "quinta que vem às três da tarde")
```

O prompt instrui explicitamente a copiar a expressão temporal literal. O
`DateParser` — código puro, sem IA, com ~70 asserções no `SelfTest` — converte para
`Date` usando `Calendar`. Resultado: a LLM faz o que faz bem (entender linguagem) e
o código faz o que faz bem (contar dias).

O mesmo parser é o **fallback completo** quando não há LLM instalada, o que faz o app
ser útil desde o primeiro segundo, antes de qualquer download de modelo.

## Contrato de integração

`App/AppEnvironment.swift` é o contêiner de injeção de dependência e também o
contrato: a ordem de construção ali fixa as assinaturas de `init` de todo serviço.
Mexeu num `init`, mexa nele.

Convenção de isolamento:

- **`@MainActor final class X: ObservableObject`** — serviços com `@Published` que a UI observa.
- **`final class X: Protocolo, @unchecked Sendable`** — implementações de
  `TranscriptionEngine`, `LLMClient` e `ReminderTarget`. Estado mutável protegido por
  `NSLock`/`Locked<T>`. Não tocam a main thread.

O módulo compila em **Swift language mode v5** de propósito: concorrência estrita
transformaria o wiring de EventKit, Carbon e AVFoundation num campo minado sem
ganho real de segurança aqui.

## Por que subprocesso para o Whisper

`whisper.cpp` tem `Package.swift`, mas ele usa `unsafeFlags`, e o SwiftPM recusa
depender de um pacote com flags inseguras. Vendorizar os fontes do ggml funcionaria,
mas custa minutos de build a cada compilação e prende o projeto a uma versão.

Chamar o binário `whisper-cli` via `Shell.run`:

- mantém o projeto com **zero dependências**;
- deixa o usuário atualizar o whisper.cpp pelo Homebrew sem recompilar o app;
- isola crash do decoder do processo do app;
- dá progresso em tempo real de graça (parse do stderr).

O custo é depender de um binário externo — mitigado pelo fallback automático para
o `AppleSpeechEngine`, que não precisa de nada instalado.

## Atalho global sem permissão de Acessibilidade

“Segurar para falar” exige eventos de *key down* **e** *key up*. `NSEvent.addGlobalMonitor`
dá os dois, mas exige permissão de Acessibilidade — um atrito enorme no primeiro uso.

A API Carbon `RegisterEventHotKey` entrega `kEventHotKeyPressed` **e**
`kEventHotKeyReleased` sem permissão nenhuma. É legada, mas não foi substituída para
esse caso de uso. Por isso é o caminho primário.

O modo “segurar modificador puro” (ex.: ⌥ direito) não tem como funcionar por Carbon
e aí sim pede Acessibilidade — é opcional e degrada avisando.

## Persistência

`notes.json` gravado com `Paths.writeAtomically` (temp + `replaceItemAt`), backup
rotativo antes de sobrescrever. Se o arquivo estiver corrompido na leitura, ele é
renomeado para `notes.corrupted-<timestamp>.json` e o backup mais recente assume —
o app nunca começa vazio em silêncio.

JSON em vez de Core Data/SwiftData porque o volume é pequeno (milhares de notas),
o formato é inspecionável e exportável, e não há migração de schema para manter.
`Settings` tem `init(from decoder:)` tolerante: campo ausente volta ao default e
campo desconhecido é ignorado, então versões novas não quebram o arquivo do usuário.

## Sincronização

`SyncCoordinator` publica em paralelo com `TaskGroup` e **isola falhas**: um provedor
que cai não impede os outros. Cada `Note` guarda `ExternalRef` por provedor com o
`contentHash` do que foi enviado; `syncAllPending` compara com `note.syncHash` e
reenvia só o que mudou.

`update` em qualquer provedor **recria** o item se ele sumiu do destino — o usuário
apagar o evento no Calendário não pode quebrar o app.

## Segurança

- Token do Google no **Keychain**, nunca em disco claro. OAuth com PKCE e loopback,
  sem client secret embutido no binário.
- Webhook assinado com **HMAC-SHA256** para o receptor conseguir verificar origem.
- Sem sandbox: o app precisa lançar subprocessos (`whisper-cli`, `ollama`) e ler
  modelos em caminhos arbitrários. Em troca, não pede nenhuma permissão que não use.

## Testes

`SuperNotes --self-test` roda a bateria embutida (`Core/SelfTest.swift`) com data-base
fixa. Está no CI e é pré-requisito de release. Não existe target de teste do SwiftPM
porque testar um target executável com `@main` é frágil; a bateria embutida dá o mesmo
sinal com menos atrito e ainda serve de diagnóstico na máquina do usuário.
