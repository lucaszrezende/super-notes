# Prompt para o Lovable — página `/supernotes` em whisperpro.com.br

> **Pronto para colar.** Nenhum placeholder — `lucaszrezende/super-notes` já preenchido.
>
> **Antes de colar, confira dois pontos do seu site:**
>
> 1. **O mapa do endpoint de download.** Seu site serve os `.dmg` por um endpoint com um
>    mapa de apps (foi o que quebrou no Quick Cutter: sem registrar a chave, o botão
>    entrega o WhisperPRO.dmg silenciosamente). O prompt abaixo manda registrar
>    `supernotes`. Confira que a chave entrou de verdade e que o arquivo servido é o
>    `SuperNotes-<versão>.dmg`.
> 2. **As três rotas.** Seu site usa `/x`, `/en/x` e `/es/x`. O prompt pede as três.
>
> Suba o `site/icon.png` nos assets do projeto antes de colar.

## PROMPT (copie daqui para baixo)

Crie uma nova página no site, na rota `/supernotes`, que é a página oficial de download
de um app para macOS chamado **Super Notes**. Todo o texto em português do Brasil.

### 1. Contexto

Super Notes é um app nativo de macOS, gratuito e de código aberto. O usuário segura um
atalho de teclado, fala o que precisa lembrar, e o app transcreve com Whisper rodando
localmente, interpreta com uma LLM local e cria o lembrete no Apple Calendar, no app
Lembretes, no Google Calendar, em arquivos .ics ou num webhook. Nada sai do Mac do usuário.

O diferencial que deve ficar claro na página: **é 100% local, sem nuvem, sem conta e sem
mensalidade** — e a IA nunca calcula as datas (quem faz isso é um parser determinístico,
o que torna o resultado confiável).

### 2. Identidade visual e rotas

**Reaproveite o que já existe no site.** Esta página é irmã das páginas do Whisper PRO e
do Quick Cutter: mesmo header, mesmo footer, mesmo seletor de idioma, mesmos componentes
de hero, de tabela e de FAQ, mesmo tratamento do botão de download. Se existir um
componente de página de produto, use ele em vez de criar outro. A página tem que parecer
irmã das outras, não uma landing avulsa.

Crie as **três rotas**, seguindo o padrão do site:

- `/supernotes` — português (idioma base)
- `/en/supernotes` — inglês
- `/es/supernotes` — espanhol

Traduza todo o texto desta página para inglês e espanhol, mantendo o mesmo tom.
Adicione o Super Notes onde os outros apps já aparecem: navegação, footer e qualquer
página de listagem de produtos.

Se precisar de uma cor de acento própria, use o gradiente índigo → violeta
(`#5C4FEF` → `#9E45EB`), que é a cor do ícone do app. Claro e escuro seguindo o site.

### 3. Estrutura da página, seção por seção

Use exatamente estes textos.

---

**HERO**

- Ícone do app (arquivo `icon.png` que subi nos assets), 112×112, cantos arredondados.
- Título grande: **Fale. O resto ele faz.**
- Subtítulo: "Segure um atalho, diga o que precisa lembrar e para quando. O Super Notes
  transcreve, entende e cria o lembrete no seu calendário — inteiramente dentro do seu Mac."
- Botão primário grande: **Baixar para macOS** (comportamento na seção 4).
- Abaixo do botão, em texto pequeno e discreto, um espaço para os metadados da versão
  (tamanho do arquivo, número da versão e data) que o JavaScript vai preencher.
- Botão secundário, contorno apenas: **Ver o código no GitHub** →
  `https://github.com/lucaszrezende/super-notes`
- Três selos pequenos em linha, sem borda pesada: `Grátis e open source` · `macOS 14+` ·
  `Apple Silicon e Intel`

---

**DEMONSTRAÇÃO** (logo abaixo do hero)

Um cartão com aparência de janela do macOS (barra superior com três pontinhos cinza),
mostrando uma conversa em duas partes. **Não é um screenshot** — é uma ilustração feita
em HTML/CSS:

Parte de cima, rotulada "VOCÊ", com um ícone pequeno de onda sonora animada (barras
verticais pulsando suavemente):
> "me lembra de levar a Bia no dentista quinta que vem às três da tarde, e avisa meia
> hora antes"

Parte de baixo, um cartão de resultado com fundo levemente diferente:
> 🔔 **Levar a Bia no dentista**
> Quinta, 10 de setembro · 15:00 · alerta 30 min antes

E abaixo, quatro chips pequenos: `✓ Apple Calendar` `✓ Google Calendar` `@Bia` `#saúde`
(os dois primeiros em verde discreto, os outros neutros).

---

**COMO INSTALAR** — seção com 3 passos numerados, em cards horizontais

1. **Baixe o arquivo** — Clique em Baixar. O download vem do GitHub, direto e sem cadastro.
2. **Arraste para Aplicativos** — Abra o `.dmg` e arraste o Super Notes para a pasta
   Aplicativos.
3. **Abra com o botão direito** — Na primeira vez, clique com o botão direito no app e
   escolha **Abrir**, depois **Abrir** de novo.

Logo abaixo dos passos, uma caixa de aviso em tom âmbar (não vermelho — não é erro, é
esperado), com ícone de informação:

> **Por que o macOS mostra um aviso na primeira abertura?**
> O Super Notes ainda não é notarizado pela Apple, o que exige uma conta paga de
> desenvolvedor. O app é de código aberto e você pode auditar tudo no GitHub. Abrir com o
> botão direito na primeira vez resolve. Se o macOS insistir, rode isto no Terminal:

E um bloco de código com botão de copiar:
```
xattr -dr com.apple.quarantine "/Applications/Super Notes.app"
```

---

**O QUE ELE FAZ** — grid de 9 cards (3 colunas no desktop, 2 no tablet, 1 no celular).
Cada card tem um emoji grande, um título curto e uma frase.

- 🎙️ **Segurar para falar** — Atalho global em qualquer app. Segura, fala, solta. Sem
  abrir janela, sem quebrar o seu fluxo.
- 🧠 **Entende português de verdade** — "quinta que vem às três", "daqui a duas horas",
  "toda segunda", "quinze para as três".
- 📅 **Vai onde você já usa** — Apple Calendar, Lembretes, Google Calendar, arquivos .ics
  e webhook para plugar em qualquer coisa.
- 🗣️ **Comandos por voz** — "o que eu tenho amanhã?", "marca o dentista como feito",
  "adia a reunião pra sexta".
- 👥 **Modo reunião** — Grava, transcreve em blocos e devolve resumo, decisões e itens de
  ação — cada ação já virando uma tarefa.
- 🔍 **Busca semântica** — Procure por ideia, não por palavra exata. Tudo indexado
  localmente.
- 📋 **Captura de texto** — Selecione texto em qualquer app e transforme em tarefa com a
  data já extraída.
- ☀️ **Resumo do dia** — Notificação matinal com o que você tem pela frente, juntando
  notas e calendários.
- 🔒 **Sem nuvem, sem conta** — Áudio, transcrição e notas ficam só no seu Mac. Funciona
  em modo avião.

---

**COMO FUNCIONA** — uma faixa horizontal com 4 etapas ligadas por setas

`Você fala` → `Whisper transcreve` → `LLM entende` → `Lembrete criado`

Abaixo da faixa, um parágrafo destacado em caixa com borda à esquerda:

> **A decisão que faz a diferença:** a IA extrai apenas a expressão de tempo que você
> falou ("quinta que vem às três") e nunca a data final. Quem converte isso em data é um
> parser determinístico, coberto por testes automatizados. Modelos de linguagem pequenos
> erram conta de calendário com frequência; código não erra.

---

**VOCÊ ESCOLHE OS MODELOS** — duas tabelas, com rolagem horizontal no celular

Texto introdutório: "Os modelos são baixados pelo próprio app, com o trade-off explicado
na tela. Dá para trocar quando quiser."

Tabela 1 — cabeçalho "Transcrição (Whisper)", colunas: Modelo · Tamanho · Velocidade ·
Quando usar
| large-v3-turbo ⭐ | 1,6 GB | ~8× mais rápido | O padrão. Precisão quase igual ao large-v3. |
| large-v3 | 3,1 GB | base | Máxima precisão: áudio ruim, sotaque forte, muitos nomes. |
| large-v3-turbo q5_0 | 574 MB | muito rápido | Quando o espaço em disco importa. |
| small / base | 488 / 148 MB | instantâneo | Macs modestos ou frases curtas. |

Tabela 2 — cabeçalho "Compreensão (LLM local)", colunas: Modelo · Tamanho · Português ·
Quando usar
| Qwen3 4B ⭐ | 2,6 GB | excelente | O padrão. Melhor equilíbrio para português. |
| Llama 3.2 3B | 2,0 GB | boa | O mais rápido dos bons. Ideal com 8 GB de RAM. |
| Gemma 3 4B | 3,3 GB | excelente | Ótimo português, um pouco mais pesado. |
| Qwen3 1.7B | 1,4 GB | boa | Ultraleve, para Macs mais antigos. |

Destaque visual sutil (fundo levemente colorido) nas linhas marcadas com ⭐.

Nota abaixo das tabelas: "Sem LLM instalada o app continua funcionando — o parser
determinístico de datas dá conta da maioria das frases."

---

**PRIVACIDADE** — seção com fundo levemente diferente, centralizada

Selo pequeno no topo: `🔒 Nada do que você fala sai do seu Mac`

Título: **Privacidade não é recurso, é arquitetura**

Texto: "Não existe servidor do Super Notes. Não existe conta, telemetria ou analytics. O
áudio é gravado, transcrito e interpretado dentro do seu Mac. As únicas conexões de rede
que o app faz são: baixar os modelos que você pediu, checar se há atualização no GitHub
(desligável), e — só se você ativar — falar com a API do Google Calendar."

---

**REQUISITOS** — lista curta com ícones de check

- macOS 14 Sonoma ou superior (atenção: é mais permissivo que os outros apps do site)
- Apple Silicon ou Intel — o download é universal, roda nos dois
- 2 GB livres no mínimo; 6 GB para a configuração de máxima qualidade
- Opcional: [Ollama](https://ollama.com) para a interpretação com IA

---

**PERGUNTAS FREQUENTES** — accordion, tudo fechado por padrão

- **É gratuito mesmo?** — Sim, e é código aberto sob licença MIT. Sem versão paga, sem
  assinatura, sem limite de uso.
- **Preciso de internet?** — Só para baixar os modelos na primeira vez e, se você quiser,
  para sincronizar com o Google Calendar. A captura e a transcrição funcionam em modo avião.
- **Quanto de espaço ocupa?** — O app em si tem poucos MB. O que pesa são os modelos: de
  cerca de 700 MB a 6 GB, dependendo do que você escolher. Dá para apagar e trocar pelos
  Ajustes a qualquer momento.
- **Funciona em Mac Intel?** — Sim, o download é universal. Mas em Apple Silicon a
  transcrição usa a GPU e fica bem mais rápida. Em Intel, prefira os modelos menores.
- **Onde ficam meus dados?** — Em `~/Library/Application Support/SuperNotes/`. Você pode
  exportar tudo em Markdown, JSON ou .ics quando quiser. Sem aprisionamento.
- **Posso conectar outros serviços?** — Sim. Além dos calendários da Apple e do Google,
  existe um destino de webhook: cada nota dispara um POST JSON assinado para a URL que
  você definir, o que cobre Notion, Todoist, Zapier, n8n ou script próprio.

---

**CHAMADA FINAL**

Título: **Comece agora**
Texto: "Baixe, arraste para Aplicativos e siga o assistente. Leva uns 5 minutos — quase
todos esperando o download do modelo."
Repita o botão de download (mesmo comportamento do hero).

---

### 4. Lógica do botão de download — leia inteiro, é onde dá errado

O arquivo **não fica hospedado no site**. Ele vive no GitHub Releases do projeto.

**Passo obrigatório e fácil de esquecer:** registre a chave `supernotes` no mapa de apps
do endpoint de download que o site já usa para o Whisper PRO e o Quick Cutter. Se a chave
não existir, o endpoint cai no app padrão e o botão entrega o `.dmg` errado **sem dar
nenhum erro** — o visitante baixa outro produto e ninguém percebe. Depois de registrar,
confirme que `supernotes` resolve para um arquivo cujo nome começa com `SuperNotes-`.

Repositório: `lucaszrezende/super-notes`
Release mais recente: `https://api.github.com/repos/lucaszrezende/super-notes/releases/latest`

Ao carregar a página, faça um `fetch` nesse endpoint da API e use a resposta para:

- achar em `assets` o item cujo `name` termina em `.dmg` — o `browser_download_url` dele é
  o destino final, e o `size` (bytes) vira o tamanho em MB exibido;
- usar `tag_name` como versão e `published_at` como data, formatada no idioma da página;
- preencher a linha de metadados abaixo do botão, no formato:
  `7,2 MB · versão v1.0.2 · publicado em 31 de agosto de 2026 · outras versões`
  com "outras versões" linkando `https://github.com/lucaszrezende/super-notes/releases`.

A API é pública e não usa chave. Mantenha o rastreamento de download que as outras
páginas já fazem, com o mesmo nome de evento e o identificador do app.

Comportamento de erro, que precisa estar implementado:

- Enquanto o fetch não voltar, o botão já funciona apontando para
  `https://github.com/lucaszrezende/super-notes/releases/latest`, mostrando só
  "Baixar para macOS", sem metadados. Nunca deixe o botão desabilitado ou sem destino.
- Se o fetch falhar, mantenha esse destino e troque a linha de metadados por
  "Baixar a versão mais recente no GitHub".

Ofereça também, num link de texto discreto, a alternativa **Baixar o .zip** (asset
terminado em `.zip`). E, num detalhe expansível "Verificar integridade do download",
mostre `shasum -a 256 ~/Downloads/SuperNotes-VERSAO.dmg` com o checksum esperado, lido do
asset terminado em `.sha256`.

### 5. Detecção de sistema operacional

Se o visitante **não** estiver num Mac (detecte por `navigator.platform` /
`navigator.userAgent`), mostre acima do botão uma faixa discreta e informativa, sem
bloquear o download:

> "O Super Notes é exclusivo para macOS. Você pode baixar aqui e transferir para o seu Mac."

Não tente adivinhar entre Apple Silicon e Intel — o download é universal e funciona nos dois.

### 6. Requisitos técnicos

- Totalmente responsiva. No celular, as tabelas rolam horizontalmente dentro do próprio
  container; a página nunca rola na horizontal.
- Tema claro e escuro seguindo o resto do site.
- Acessibilidade: contraste adequado, `aria-label` em todo botão que só tem ícone,
  navegação por teclado funcionando no accordion.
- SEO: `<title>` = "Super Notes — lembretes por voz, 100% no seu Mac | WhisperPro".
  Meta description: "App gratuito e open source para macOS. Segure um atalho, fale o que
  precisa lembrar, e o lembrete vai para o seu calendário. Whisper e IA rodando localmente,
  sem nuvem." Adicione as tags Open Graph e Twitter Card usando o `icon.png` como imagem.
- Performance: sem bibliotecas pesadas. O fetch da API do GitHub é a única chamada de rede.

### 7. O que NÃO fazer

- **Não invente depoimentos, avaliações, número de usuários, estrelas ou logos de
  empresas.** O app está sendo lançado agora e não tem nada disso. Prova social inventada
  é o que mais estraga a credibilidade de uma página de produto.
- **Não crie screenshots falsos da interface do app.** A ilustração da seção de
  demonstração é feita em HTML/CSS e deve parecer uma ilustração, não uma captura de tela.
- Não adicione formulário de captura de e-mail, newsletter, popup ou banner de cookie.
- Não invente preços, planos ou versão "Pro". O app é inteiramente gratuito.
- Não hospede o arquivo `.dmg` no projeto do site.
- Não use ícones ou marcas da Apple, nem o texto "Download on the Mac App Store".
- Não copie os requisitos de sistema das páginas do Whisper PRO ou do Quick Cutter: o
  Super Notes roda a partir do macOS 14 e funciona em Intel, o que é diferente deles.
- Não crie um header, um footer ou um seletor de idioma novos — use os que já existem.
