# Contribuindo

Obrigado pelo interesse! Este é um projeto pessoal aberto — issues e PRs são bem-vindos.

## Ambiente

- macOS 14 ou superior
- Swift 6.0+ (Command Line Tools bastam — **não precisa de Xcode**)
- Opcional: `brew install whisper-cpp` e [Ollama](https://ollama.com) para testar o fluxo completo

```bash
git clone <este-repo> && cd super-notes
make build      # compila
make test       # roda a bateria de auto-testes
make run        # compila, monta o .app e abre
```

## Estrutura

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

## Regras do código

- Só frameworks da Apple. Zero dependências externas — é uma decisão de projeto, não um acidente.
- Alvo macOS 14.0. Nada de API mais nova sem `if #available`.
- Sem `fatalError`, `try!`, `as!` ou force unwrap em caminho de runtime. Erros viram `AppError`.
- Comentários em português explicando o **porquê**; nomes de símbolos em inglês.
- **A LLM nunca calcula datas.** Ela extrai a expressão temporal literal; quem resolve é o `DateParser`.
  Se você mexer no parser, adicione casos em `Core/SelfTest.swift` — eles rodam no CI.

## Antes de abrir o PR

```bash
make test    # precisa sair com 0 falhas
make app     # o bundle precisa ser gerado e assinar ad-hoc sem erro
```

Descreva no PR o que muda para o usuário, não só o que muda no código.
