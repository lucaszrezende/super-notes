# Changelog

Formato baseado em [Keep a Changelog](https://keepachangelog.com/pt-BR/1.1.0/)
e [Versionamento Semântico](https://semver.org/lang/pt-BR/).

## [1.1.0] — 2026-08-31

Revisão profunda de UX/UI em todas as superfícies do app, verificada com capturas de
tela reais de cada aba.

### Adicionado
- Vocabulário único de animação (três curvas, uma identidade), respeitando "Reduzir
  movimento" da Acessibilidade em todo o app.
- Hover em toda superfície clicável; tooltips em todos os botões só de ícone.
- Lista de notas: agrupamento por dia com contagem, checkbox circular com conclusão
  animada, badge de contagem no Inbox (vermelha quando há atrasadas), pílulas de
  prioridade, atrasadas em vermelho.
- Agenda: linha "agora" em vermelho com destaque no dia atual, pílula no hoje,
  blocos com hover elevado e tooltip.
- Busca semântica com estado inicial que ensina, trecho destacado, indicador de
  relevância em três níveis e contagem de resultados.
- Detalhe da nota reorganizado em cartões (Quando, Checklist, Detalhes, Contexto,
  Áudio, Transcrição, Sincronizado em).
- Ajustes com cartões, cartão de modelo recomendado destacado e "Testar extração"
  mostrando uma prévia de nota real em vez de JSON.
- Reuniões com cartão-herói de gravação; onboarding com transições entre passos.
- Barra de status com cápsulas clicáveis que abrem a aba certa dos Ajustes.

### Corrigido
- **A aba Busca derrubava a janela inteira**: sidebar e barra de ferramentas
  simplesmente não apareciam. Causa isolada por bisecção visual: um texto multilinha
  com `fixedSize(vertical:)` direto no detalhe do `NavigationSplitView` impede o
  macOS 14 de instalar o chrome da janela.
- **Agenda com um vão gigante** acima dos cabeçalhos dos dias: a calha de horas usava
  um `Color` só com largura fixada, que é guloso em altura e disputava o espaço
  vertical com a grade.
- Sidebar esmagada e cortada pela esquerda quando a soma das larguras mínimas das
  três colunas excedia a janela mínima.
- Pílulas de prioridade quebravam na vertical (um caractere por linha) quando o
  título da linha vencia a disputa por espaço.
- Popup de atualização: notas da versão entravam roladas no meio e com restos de
  markdown; agora abrem no topo, limpas, priorizando a seção "Mudanças".
- Fades da HUD de captura agora respeitam "Reduzir movimento".

## [1.0.4] — 2026-08-31

### Corrigido
- **Os lembretes não chegavam.** `UNUserNotificationCenter` exige que o app seja assinado
  com um Team Identifier; uma build ad-hoc — que é o que sai até haver um Developer ID —
  recebe `UNErrorDomain Code=1` e nunca entrega notificação. O app falhava calado
  justamente na única coisa que promete fazer.

### Adicionado
- **Entrega dos lembretes dentro do app.** Quando o macOS recusa notificações, um painel
  flutuante avisa na hora, com Concluir, Adiar 10 min e Abrir. Empilha até 4 avisos, não
  ressuscita lembretes de dias atrás ao abrir o app, e respeita o horário silencioso.
- Ajustes → Notificações explica a situação quando ela acontece, mostra quais caminhos de
  entrega estão ativos e leva direto a conectar o Calendário — que dispara alarmes pelo
  sistema e funciona mesmo com o Super Notes fechado.

## [1.0.3] — 2026-08-31

### Adicionado
- **Aviso de nova versão.** Quando sai uma atualização, o app mostra um alerta com o
  número da versão e as novidades, e oferece três saídas: baixar agora, lembrar amanhã ou
  pular esta versão. "Baixar agora" traz o `.dmg` com barra de progresso, revela no Finder
  e monta o volume — só falta arrastar para Aplicativos. Nada é instalado sem o usuário
  ver. A verificação roda no início e a cada 6 horas enquanto o app fica aberto, respeita
  o interruptor em Ajustes → Sobre, e nunca interrompe quem ainda está na introdução.

### Alterado
- A verificação de atualização passou de 24 h para 6 h, então uma versão publicada de
  manhã chega ao usuário no mesmo dia.

## [1.0.2] — 2026-08-31

### Corrigido
- **A introdução nunca era exibida.** A folha (`.sheet`) da raiz do `WindowGroup` tinha o
  conteúdo construído — o `onAppear` disparava — mas nunca chegava à tela, e adiar a
  apresentação não resolveu. Agora o assistente abre numa `NSWindow` própria, o que
  também é melhor: tem título, é redimensionável e não bloqueia a janela principal.
- **Janelas colapsavam para 1728×33** (só a barra de título) quando a introdução era
  criada de dentro do `onAppear`. Criar uma `NSWindow` e chamar `NSApp.activate` no meio
  do ciclo de atualização do SwiftUI destrói o layout das janelas existentes. A
  apresentação passou para o `AppDelegate`, depois do bootstrap.

## [1.0.1] — 2026-08-31

Correções encontradas abrindo o app de verdade pela primeira vez.

### Corrigido
- **Travamento por laço infinito entre cena e ajustes.** O `MenuBarExtra` reescreve o
  binding `isInserted` a cada atualização de cena, sempre com o mesmo valor. Como o
  setter não era idempotente, cada escrita disparava o `objectWillChange` do
  `SettingsStore`, que o `AppEnvironment` republicava, que reavaliava a cena, que
  escrevia de novo — recursão infinita até estourar a pilha (`EXC_BAD_ACCESS` no stack
  guard). Qualquer mudança nos Ajustes podia derrubar o app. Os bindings de cena agora
  ignoram escritas que não mudam o valor.
- **Introdução nunca aparecia na primeira execução.** A folha era apresentada durante o
  primeiro render, quando a `NSWindow` do `WindowGroup` ainda não existe de fato: o
  conteúdo era construído e descartado em silêncio. Agora é apresentada no ciclo
  seguinte ao surgimento da janela.
- **Filtros da lista ilegíveis.** Os três menus e o seletor de ordenação somavam ~720 pt
  numa coluna de 380 pt e colapsavam para "T...". Agora ficam em duas linhas, com
  tamanho natural e rolagem horizontal.
- **Alerta de restauração de janelas.** O app não participa mais da restauração do
  macOS, que fazia aparecer para sempre o alerta "encerrado durante a reabertura das
  janelas" depois de qualquer travamento.
- `location` vindo da LLM agora descarta placeholders ("não especificado", "n/a") e
  valores que só repetem a transcrição ou o título, que iam parar no `LOCATION:` do
  evento no Calendário.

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
