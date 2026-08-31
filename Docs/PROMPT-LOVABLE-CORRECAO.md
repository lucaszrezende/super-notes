# Correção da página /supernotes

A página existe e o botão de download já aponta para o lugar certo. Mas o texto descreve
um app de transcrição genérico, não o Super Notes. Corrija os pontos abaixo.

## 1. Créditos errados no rodapé (corrija primeiro — é atribuição incorreta)

O rodapé diz que o app foi "construído com WhisperKit (Argmax), MLX (Apple), emotion2vec+
(Alibaba DAMO Academy), MERaLiON-SER (A*STAR) e FFmpeg". **Nada disso está no Super
Notes** — essas são as tecnologias do Whisper PRO. Afirmar isso é atribuição falsa.

Na página do Super Notes, o rodapé deve dizer:

> Construído com whisper.cpp (MIT) para a transcrição e, opcionalmente, Ollama para o
> modelo de linguagem local. O app em si não usa nenhuma dependência de terceiros.
> Código aberto sob licença MIT.

## 2. Requisitos errados

- Onde diz **"macOS 13+"**, troque por **"macOS 14 Sonoma ou superior"**. Quem tentar
  instalar no 13 baixa um app que não abre.
- Onde diz **"Apple Silicon"**, troque por **"Apple Silicon e Intel"**. O binário é
  universal (`x86_64 arm64`), verificado no `.dmg` publicado.
- A resposta da FAQ "Funciona em Mac com Intel?" está errada. Substitua por:
  > Sim. O download é universal e roda nos dois. Em Apple Silicon a transcrição usa a GPU
  > via Metal e fica bem mais rápida; em Macs Intel, prefira os modelos menores.

## 3. Tabela de modelos do Whisper errada

A tabela lista tiny, base, small e medium. **O app não oferece esses modelos assim.**
Substitua a tabela inteira por:

| Modelo | Tamanho | Velocidade | Quando usar |
|---|---|---|---|
| large-v3-turbo ⭐ | 1,6 GB | ~8× mais rápido | O padrão. Precisão quase igual ao large-v3. |
| large-v3 | 3,1 GB | base | Máxima precisão: áudio ruim, sotaque forte, muitos nomes próprios. |
| large-v3-turbo q5_0 | 574 MB | muito rápido | Quando o espaço em disco importa. |
| small | 466 MB | instantâneo | Macs modestos ou frases curtas. |
| base | 142 MB | instantâneo | O mais leve de todos. |

Destaque visual na linha marcada com ⭐.

## 4. Falta metade do produto

A página descreve um app que grava e transcreve. O Super Notes **cria o lembrete**. Duas
seções inteiras estão ausentes e são o que diferencia o produto.

### Seção nova: "Ele entende o que você disse"

> Depois de transcrever, um modelo de linguagem rodando no seu Mac extrai o título, o
> tipo, as pessoas e o local. A data quem calcula é um parser determinístico — a IA nunca
> faz conta de calendário, porque modelos pequenos erram isso com frequência.

Tabela dos modelos de linguagem, baixados pelo próprio app via Ollama:

| Modelo | Tamanho | Português | Quando usar |
|---|---|---|---|
| Qwen3 4B ⭐ | 2,6 GB | excelente | O padrão. Melhor equilíbrio para português. |
| Llama 3.2 3B | 2,0 GB | boa | O mais rápido dos bons. Ideal com 8 GB de RAM. |
| Gemma 3 4B | 3,3 GB | excelente | Ótimo português, um pouco mais pesado. |
| Qwen3 1.7B | 1,4 GB | boa | Ultraleve, para Macs mais antigos. |

Nota abaixo: "Sem LLM instalada o app continua funcionando — o parser determinístico de
datas em português dá conta da maioria das frases."

### Seção nova: "O lembrete vai para onde você já usa"

> Calendário da Apple, app Lembretes, Google Calendar, arquivos `.ics` e um webhook
> assinado para plugar em qualquer coisa: Notion, Todoist, Zapier, n8n ou script próprio.

## 5. Lista de recursos incompleta

Mantenha os que já existem e acrescente:

- **Comandos por voz** — "o que eu tenho amanhã?", "marca o dentista como feito", "adia a
  reunião pra sexta". Ele age sobre o que já existe, não só cria.
- **Modo reunião** — grava horas de conversa, transcreve em blocos e devolve resumo,
  decisões e itens de ação, cada ação virando uma tarefa.
- **Resumo do dia** — notificação matinal com o que está pela frente, juntando as notas
  locais e os seus calendários.
- **Captura de texto** — selecione texto em qualquer app e transforme em tarefa com a data
  já extraída.

E corrija **"Busca instantânea"**: a busca é **semântica**, não por palavra exata. O texto
certo é "Procure por ideia, não por palavra exata — ele acha a nota mesmo que você não
lembre as palavras usadas."

## 6. Posicionamento do hero

O título atual ("Fale agora. Leia depois.") vende um gravador. O produto é outro. Use:

- Título: **Fale. O resto ele faz.**
- Subtítulo: "Segure um atalho, diga o que precisa lembrar e para quando. O Super Notes
  transcreve, entende e cria o lembrete no seu calendário — inteiramente dentro do seu Mac."
- Linha sob o botão: "Última versão · macOS 14+ · Apple Silicon e Intel"

## 7. Passo de instalação mais amigável

O passo 3 manda direto para o Terminal. A maioria resolve sem isso. Reescreva:

3. Na primeira vez, clique com o **botão direito** no app e escolha **Abrir**, depois
   **Abrir** de novo. Só isso.

E deixe o comando do Terminal como alternativa recolhida, com o rótulo "Se o macOS
insistir em bloquear":
```
xattr -dr com.apple.quarantine "/Applications/Super Notes.app"
```

## 8. Rotas em inglês e espanhol

`/en/supernotes` e `/es/supernotes` estão devolvendo **404**. Crie as duas, com o conteúdo
traduzido, seguindo o mesmo padrão de `/en/quickcutter` e `/es/quickcutter`.

## 9. Botão de download: mostre versão e tamanho

Hoje o botão manda para a página de releases e o usuário ainda precisa achar o arquivo.
Faça um `fetch` em

```
https://api.github.com/repos/lucaszrezende/super-notes/releases/latest
```

e use o asset terminado em `.dmg`: aponte o botão direto para o `browser_download_url` e
mostre abaixo `tamanho · versão · data`. Mantenha o link atual
(`/releases/latest`) como destino inicial e como fallback se o fetch falhar — assim o
botão nunca fica sem destino.

## O que NÃO mudar

O botão já aponta para `github.com/lucaszrezende/super-notes/releases/latest`, que está
correto. Não troque por um endpoint interno de download: este app é servido direto pelo
GitHub Releases.
