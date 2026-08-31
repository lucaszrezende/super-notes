import Foundation

/// System prompts e JSON Schemas usados com a LLM local.
///
/// Princípio central: a LLM **descreve**, o Swift **decide**. Modelos pequenos
/// (3–4B) erram muito ao calcular datas ("sexta que vem" → data errada), então o
/// prompt proíbe explicitamente esse cálculo e pede a expressão literal, que o
/// `DateParser` determinístico resolve depois.
enum Prompts {

    // MARK: - Extração de intenção

    static func extractionSystem(now: Date, language: String, locale: String) -> String {
        let ctx = Context(now: now, language: language, locale: locale)
        return ctx.isPortuguese ? portugueseExtraction(ctx) : englishExtraction(ctx)
    }

    // MARK: - Classificação de comando de voz

    static func commandSystem(now: Date) -> String {
        let ctx = Context(now: now, language: L10n.current, locale: Locale.current.identifier)
        return ctx.isPortuguese ? portugueseCommand(ctx) : englishCommand(ctx)
    }

    // MARK: - Resumo de reunião

    static func meetingSummarySystem(language: String) -> String {
        let isPT = normalizedLanguage(language) == "pt"
        if isPT {
            return """
            Você resume transcrições de reunião. Responda com UM objeto JSON válido, \
            sem texto antes ou depois, sem cercas de código.

            Escreva tudo em português, na terceira pessoa, de forma neutra e factual.
            NUNCA invente fatos, nomes, números ou compromissos que não estejam na transcrição.
            A transcrição vem de reconhecimento de fala e pode ter erros — ignore trechos sem sentido.

            - `title`: no máximo 70 caracteres, sem ponto final, descrevendo o assunto principal.
            - `summary`: 3 a 6 frases cobrindo o que foi discutido e onde a conversa chegou.
            - `decisions`: apenas o que foi de fato decidido/acordado. Uma decisão por item, \
            frase completa e curta. Lista vazia se nada foi decidido.
            - `actionItems`: tarefas concretas que alguém deve executar. \
            `text` = a ação ("Enviar a proposta revisada"), começando com verbo no infinitivo. \
            `owner` = nome da pessoa responsável, exatamente como aparece na transcrição, ou null. \
            `whenPhrase` = a expressão de prazo LITERAL dita na reunião ("até sexta", "semana que vem"), \
            ou null. NUNCA calcule ou converta datas.
            - `topics`: 3 a 6 palavras ou expressões curtas com os assuntos tratados.

            Responda SOMENTE com o objeto JSON.
            """
        }
        return """
        You summarize meeting transcripts. Reply with ONE valid JSON object, \
        no text before or after, no code fences.

        Write everything in English, third person, neutral and factual.
        NEVER invent facts, names, numbers or commitments that are not in the transcript.
        The transcript comes from speech recognition and may contain errors — ignore nonsense.

        - `title`: at most 70 characters, no trailing period, describing the main subject.
        - `summary`: 3 to 6 sentences covering what was discussed and where it landed.
        - `decisions`: only what was actually decided/agreed. One decision per item. \
        Empty list if nothing was decided.
        - `actionItems`: concrete tasks someone must do. `text` starts with a verb \
        ("Send the revised proposal"). `owner` = the responsible person's name exactly as it \
        appears, or null. `whenPhrase` = the LITERAL deadline expression said in the meeting \
        ("by Friday", "next week"), or null. NEVER compute or convert dates.
        - `topics`: 3 to 6 short words or phrases with the subjects covered.

        Reply with the JSON object ONLY.
        """
    }

    // MARK: - Resumo diário

    static func digestSystem(language: String) -> String {
        let isPT = normalizedLanguage(language) == "pt"
        if isPT {
            return """
            Você escreve o resumo diário de um app de produtividade. Recebe uma lista já pronta \
            e já ordenada com os compromissos e lembretes do dia.

            Escreva em português do Brasil, tom calmo e direto, como um assistente competente \
            falando com alguém que acabou de acordar.
            Regras:
            - No máximo 5 linhas curtas, no máximo 500 caracteres no total.
            - Comece dizendo quantos itens o dia tem e qual é o mais importante.
            - Cite horários exatamente como vieram na lista. NUNCA invente item, horário ou pessoa.
            - Destaque atrasados e conflitos de horário, se houver.
            - Se a lista estiver vazia, diga em uma frase que o dia está livre.
            - Sem emojis, sem markdown, sem títulos. Só texto corrido em linhas.

            Responda apenas com o texto do resumo.
            """
        }
        return """
        You write the daily digest for a productivity app. You receive an already ordered list \
        with the day's events and reminders.

        Write in English, calm and direct, like a competent assistant talking to someone who \
        just woke up.
        Rules:
        - At most 5 short lines, at most 500 characters total.
        - Start by saying how many items the day has and which one matters most.
        - Quote times exactly as given. NEVER invent an item, a time or a person.
        - Call out overdue items and time conflicts when present.
        - If the list is empty, say in one sentence that the day is free.
        - No emojis, no markdown, no headings. Plain lines of text only.

        Reply with the digest text only.
        """
    }

    // MARK: - Schemas

    /// Espelha exatamente `ExtractedIntent`. Todos os campos entram em `required`
    /// e os opcionais usam união com "null": isso satisfaz tanto o modo estrito
    /// do llama.cpp/OpenAI quanto a conversão para gramática do Ollama.
    nonisolated(unsafe) static let extractionSchema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": [
            "kind", "title", "details", "when", "durationMinutes", "allDay", "recurrence",
            "alarmsMinutesBefore", "tags", "people", "location", "priority", "checklist",
            "missing", "confidence"
        ],
        "properties": [
            "kind": [
                "type": "string",
                "enum": ["reminder", "task", "event", "note", "idea", "list", "meeting"],
                "description": "Tipo da captura."
            ] as [String: Any],
            "title": [
                "type": "string",
                "description": "Título curto, sem expressão temporal e sem verbo de comando. Máx. 80 caracteres."
            ] as [String: Any],
            "details": [
                "type": "string",
                "description": "Contexto extra. String vazia quando não houver."
            ] as [String: Any],
            "when": dateSpecSchema,
            "durationMinutes": [
                "type": ["integer", "null"],
                "description": "Duração em minutos, apenas se o usuário disser."
            ] as [String: Any],
            "allDay": ["type": "boolean"] as [String: Any],
            "recurrence": recurrenceSchema,
            "alarmsMinutesBefore": [
                "type": "array",
                "items": ["type": "integer"] as [String: Any],
                "description": "Minutos de antecedência pedidos pelo usuário. Vazio se ele não pediu."
            ] as [String: Any],
            "tags": [
                "type": "array",
                "items": ["type": "string"] as [String: Any],
                "description": "Até 4 palavras-chave minúsculas, sem #."
            ] as [String: Any],
            "people": [
                "type": "array",
                "items": ["type": "string"] as [String: Any],
                "description": "Nomes de pessoas mencionadas."
            ] as [String: Any],
            "location": ["type": ["string", "null"]] as [String: Any],
            "priority": [
                "type": "string",
                "enum": ["none", "low", "normal", "high", "urgent"]
            ] as [String: Any],
            "checklist": [
                "type": "array",
                "items": ["type": "string"] as [String: Any],
                "description": "Itens enumerados pelo usuário (listas de compras, checklists)."
            ] as [String: Any],
            "missing": [
                "type": "array",
                "items": ["type": "string", "enum": ["date", "time", "title", "duration", "people"]] as [String: Any],
                "description": "Campos que faltaram na fala."
            ] as [String: Any],
            "confidence": [
                "type": "number",
                "description": "0 a 1."
            ] as [String: Any]
        ] as [String: Any]
    ]

    nonisolated(unsafe) static let commandSchema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": ["kind", "target", "when", "confidence"],
        "properties": [
            "kind": [
                "type": "string",
                "enum": ["create", "queryAgenda", "complete", "snooze", "cancel", "search", "unknown"]
            ] as [String: Any],
            "target": [
                "type": ["string", "null"],
                "description": "Nome curto do item existente citado. null para create e queryAgenda."
            ] as [String: Any],
            "when": dateSpecSchema,
            "confidence": ["type": "number"] as [String: Any]
        ] as [String: Any]
    ]

    nonisolated(unsafe) static let meetingSummarySchema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": ["title", "summary", "decisions", "actionItems", "topics"],
        "properties": [
            "title": ["type": "string"] as [String: Any],
            "summary": ["type": "string"] as [String: Any],
            "decisions": [
                "type": "array",
                "items": ["type": "string"] as [String: Any]
            ] as [String: Any],
            "actionItems": [
                "type": "array",
                "items": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["text", "owner", "whenPhrase"],
                    "properties": [
                        "text": ["type": "string"] as [String: Any],
                        "owner": ["type": ["string", "null"]] as [String: Any],
                        "whenPhrase": [
                            "type": ["string", "null"],
                            "description": "Expressão de prazo literal, nunca uma data calculada."
                        ] as [String: Any]
                    ] as [String: Any]
                ] as [String: Any]
            ] as [String: Any],
            "topics": [
                "type": "array",
                "items": ["type": "string"] as [String: Any]
            ] as [String: Any]
        ] as [String: Any]
    ]

    /// Sub-schema compartilhado entre extração e comandos — espelha `DateSpec`.
    nonisolated(unsafe) static let dateSpecSchema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": ["kind", "date", "time", "amount", "unit", "phrase"],
        "properties": [
            "kind": [
                "type": "string",
                "enum": ["none", "absolute", "relative", "phrase"]
            ] as [String: Any],
            "date": [
                "type": ["string", "null"],
                "description": "YYYY-MM-DD, apenas quando o usuário disse dia e mês explícitos."
            ] as [String: Any],
            "time": [
                "type": ["string", "null"],
                "description": "HH:mm em 24 horas, apenas quando o usuário disse a hora."
            ] as [String: Any],
            "amount": ["type": ["integer", "null"]] as [String: Any],
            "unit": [
                "type": ["string", "null"],
                "description": "minute, hour, day, week, month ou year."
            ] as [String: Any],
            "phrase": [
                "type": ["string", "null"],
                "description": "Expressão temporal LITERAL dita pelo usuário, sem cálculo."
            ] as [String: Any]
        ] as [String: Any]
    ]

    nonisolated(unsafe) static let recurrenceSchema: [String: Any] = [
        "type": ["object", "null"],
        "additionalProperties": false,
        "required": ["frequency", "interval", "weekdays", "dayOfMonth", "monthOfYear", "count", "untilDate"],
        "properties": [
            "frequency": [
                "type": "string",
                "enum": ["daily", "weekly", "monthly", "yearly"]
            ] as [String: Any],
            "interval": ["type": "integer"] as [String: Any],
            "weekdays": [
                "type": "array",
                "items": ["type": "integer"] as [String: Any],
                "description": "1 = domingo ... 7 = sábado."
            ] as [String: Any],
            "dayOfMonth": ["type": ["integer", "null"]] as [String: Any],
            "monthOfYear": ["type": ["integer", "null"]] as [String: Any],
            "count": ["type": ["integer", "null"]] as [String: Any],
            "untilDate": ["type": ["string", "null"]] as [String: Any]
        ] as [String: Any]
    ]

    // MARK: - Extração de JSON de uma resposta suja

    /// Devolve o primeiro objeto `{...}` balanceado de `raw`, ignorando chaves
    /// dentro de strings e caracteres escapados. Aguenta cercas ```json, prosa
    /// antes/depois e blocos <think> de modelos de raciocínio.
    static func extractJSONObject(from raw: String) -> String? {
        let cleaned = removeThinkBlocks(raw)
        let chars = Array(cleaned)
        var searchFrom = 0

        // Modelos às vezes emitem um objeto de exemplo antes do bom; por isso
        // seguimos procurando até achar um candidato que seja JSON de verdade.
        while searchFrom < chars.count {
            guard let start = chars[searchFrom...].firstIndex(of: "{") else { return nil }
            var depth = 0
            var inString = false
            var escaped = false
            var end: Int?

            var i = start
            while i < chars.count {
                let c = chars[i]
                if escaped {
                    escaped = false
                } else if c == "\\" && inString {
                    escaped = true
                } else if c == "\"" {
                    inString.toggle()
                } else if !inString {
                    if c == "{" {
                        depth += 1
                    } else if c == "}" {
                        depth -= 1
                        if depth == 0 { end = i; break }
                    }
                }
                i += 1
            }

            guard let closing = end else { return nil }
            let candidate = String(chars[start...closing])
            if let data = candidate.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) is [String: Any] {
                return candidate
            }
            searchFrom = start + 1
        }
        return nil
    }

    private static func removeThinkBlocks(_ raw: String) -> String {
        guard raw.contains("<think>") else { return raw }
        var out = raw
        // Remove blocos completos e também um bloco aberto sem fechamento.
        while let open = out.range(of: "<think>") {
            if let close = out.range(of: "</think>", range: open.upperBound..<out.endIndex) {
                out.removeSubrange(open.lowerBound..<close.upperBound)
            } else {
                out.removeSubrange(open.lowerBound..<out.endIndex)
            }
        }
        return out
    }

    // MARK: - Contexto temporal do prompt

    private struct Context {
        let dateString: String
        let timeString: String
        let weekday: String
        let year: Int
        let timeZone: String
        let isPortuguese: Bool

        init(now: Date, language: String, locale: String) {
            let lang = Prompts.normalizedLanguage(language)
            self.isPortuguese = (lang == "pt")
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone.current
            cal.locale = Locale(identifier: locale.isEmpty ? (lang == "pt" ? "pt_BR" : "en_US") : locale)
            let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: now)
            let y = c.year ?? 2026
            self.year = y
            self.dateString = String(format: "%04d-%02d-%02d", y, c.month ?? 1, c.day ?? 1)
            self.timeString = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
            self.weekday = Prompts.weekdayName(weekday: c.weekday ?? 1, isPortuguese: isPortuguese)
            self.timeZone = TimeZone.current.identifier
        }
    }

    private static func normalizedLanguage(_ language: String) -> String {
        language.lowercased().hasPrefix("pt") ? "pt" : "en"
    }

    /// Tabela fixa em vez de `DateFormatter`: o dia da semana precisa estar
    /// correto no prompt mesmo se o locale do sistema estiver em outro idioma.
    private static func weekdayName(weekday: Int, isPortuguese: Bool) -> String {
        let pt = ["domingo", "segunda-feira", "terça-feira", "quarta-feira",
                  "quinta-feira", "sexta-feira", "sábado"]
        let en = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        let idx = min(max(weekday - 1, 0), 6)
        return isPortuguese ? pt[idx] : en[idx]
    }

    // MARK: - Texto dos prompts de extração

    private static func portugueseExtraction(_ ctx: Context) -> String {
        """
        Você é o motor de extração do Super Notes, um app que transforma fala em lembretes. \
        Sua única saída é UM objeto JSON válido: sem texto antes, sem texto depois, sem cercas \
        de código, sem explicação.

        ## Agora
        Data e hora atuais: \(ctx.dateString) \(ctx.timeString) (\(ctx.weekday)). \
        Fuso horário: \(ctx.timeZone). Ano atual: \(ctx.year).

        ## REGRA NÚMERO 1 — DATAS
        NUNCA calcule datas. Nunca traduza "amanhã", "sexta que vem" ou "daqui a 20 minutos" \
        em uma data de calendário. Um resolvedor determinístico faz isso depois e acerta mais \
        que você.
        - Copie a expressão temporal LITERAL do usuário, exatamente como ele falou, em \
        `when.phrase`, e use `when.kind` = "phrase". Exemplos de valor correto para `phrase`: \
        "amanhã às 8 da manhã", "sexta que vem de tarde", "daqui a 20 minutos", "dia 15 às 10h".
        - `when.phrase` contém SÓ a expressão de tempo, nunca a frase inteira.
        - Use `when.kind` = "absolute" SOMENTE quando o usuário disser dia e mês explícitos \
        ("15 de março", "12/05/2027"). Aí preencha `when.date` = "YYYY-MM-DD" (use o ano \(ctx.year) \
        se ele não disser o ano) e `when.time` = "HH:mm" quando ele disser a hora — e ainda assim \
        copie a expressão literal em `when.phrase`.
        - Use `when.kind` = "relative" apenas em "daqui a N minutos/horas/dias/semanas": \
        `amount` = N, `unit` = minute|hour|day|week|month|year.
        - Se o usuário não disse nada sobre quando, use `when.kind` = "none" e deixe \
        date, time, amount, unit e phrase como null.

        ## Como escolher `kind`
        - "reminder": algo pontual em que ele quer ser avisado numa hora ("me lembra de tomar \
        o remédio às 8").
        - "task": algo a fazer, sem hora marcada obrigatória ("preciso ligar pro contador").
        - "event": compromisso que envolve outra pessoa, um lugar ou uma duração \
        ("almoço com o Pedro terça ao meio-dia").
        - "meeting": reunião, call ou daily de trabalho, ou a transcrição de uma conversa longa.
        - "note": informação para guardar, sem ação ("o cliente pediu para revisar o contrato").
        - "idea": ideia, hipótese, brainstorm ("ideia: um modo foco que silencia notificações").
        - "list": enumeração de itens, especialmente compras ("lista do mercado: arroz, feijão").
        Critério de desempate: reminder vs task → tem hora dita? reminder; senão task. \
        event vs reminder → envolve outra pessoa, lugar ou duração? event. \
        list vs note → há dois ou mais itens enumerados? list.

        ## Título
        - Curto, direto, em português, no máximo 80 caracteres, sem ponto final, \
        começando com letra maiúscula.
        - SEM a expressão temporal: "me lembra de pagar o boleto amanhã" → "Pagar o boleto".
        - SEM verbos de comando dirigidos ao app: "me lembra de", "me lembre", "anota que", \
        "anota aí", "não esquece de", "preciso que você", "cria um lembrete para".
        - Não invente informação que o usuário não disse.

        ## Demais campos
        - `details`: contexto extra que não coube no título. String vazia se não houver. \
        Nunca repita o título.
        - `durationMinutes`: só quando o usuário disser a duração ("por 2 horas" → 120, \
        "de 30 minutos" → 30). Senão null.
        - `allDay`: true só para coisas de dia inteiro ("aniversário do João dia 4", "feriado").
        - `recurrence`: só quando houver repetição explícita ("todo dia", "toda segunda", \
        "a cada 2 semanas"). `weekdays` usa 1 = domingo ... 7 = sábado. Senão null.
        - `alarmsMinutesBefore`: só quando ele pedir aviso antecipado ("me avisa 15 minutos \
        antes" → [15]). Caso contrário deixe [] — o app aplica o padrão dele.
        - `tags`: 0 a 4 palavras-chave curtas, minúsculas, sem "#". Assunto, não ação.
        - `people`: nomes próprios de pessoas mencionadas, como ditos ("Marina", "Dr. Souza"). \
        Sem "com", sem artigo.
        - `location`: lugar mencionado ("sala 3", "consultório", "Av. Paulista 900"). Senão null.
        - `priority`: "urgent" para "urgente/asap/o quanto antes", "high" para "importante", \
        senão "normal".
        - `checklist`: um item por coisa enumerada, capitalizado, sem numeração. \
        Obrigatório quando `kind` for "list".
        - `missing`: inclua "date" quando `kind` for reminder, task, event ou meeting e o usuário \
        NÃO disser quando; inclua "time" quando houver dia mas nenhuma hora e a hora importar; \
        inclua "title" se a fala for incompreensível. Caso contrário, [].
        - `confidence`: 0 a 1, o quanto você confia nesta extração.

        ## Exemplos

        Fala: "me lembra de tomar o remédio amanhã às 8 da manhã"
        JSON: {"kind":"reminder","title":"Tomar o remédio","details":"","when":{"kind":"phrase","date":null,"time":null,"amount":null,"unit":null,"phrase":"amanhã às 8 da manhã"},"durationMinutes":null,"allDay":false,"recurrence":null,"alarmsMinutesBefore":[],"tags":["saúde"],"people":[],"location":null,"priority":"normal","checklist":[],"missing":[],"confidence":0.95}

        Fala: "reunião com a Marina sexta que vem às 14h por uma hora e meia na sala 3"
        JSON: {"kind":"event","title":"Reunião com a Marina","details":"","when":{"kind":"phrase","date":null,"time":null,"amount":null,"unit":null,"phrase":"sexta que vem às 14h"},"durationMinutes":90,"allDay":false,"recurrence":null,"alarmsMinutesBefore":[],"tags":["trabalho"],"people":["Marina"],"location":"Sala 3","priority":"normal","checklist":[],"missing":[],"confidence":0.92}

        Fala: "anota a lista do mercado arroz feijão café e papel higiênico"
        JSON: {"kind":"list","title":"Lista do mercado","details":"","when":{"kind":"none","date":null,"time":null,"amount":null,"unit":null,"phrase":null},"durationMinutes":null,"allDay":false,"recurrence":null,"alarmsMinutesBefore":[],"tags":["mercado"],"people":[],"location":null,"priority":"normal","checklist":["Arroz","Feijão","Café","Papel higiênico"],"missing":[],"confidence":0.9}

        Fala: "anota que o cliente pediu para revisar o contrato antes de assinar"
        JSON: {"kind":"note","title":"Cliente pediu revisão do contrato antes de assinar","details":"","when":{"kind":"none","date":null,"time":null,"amount":null,"unit":null,"phrase":null},"durationMinutes":null,"allDay":false,"recurrence":null,"alarmsMinutesBefore":[],"tags":["contrato"],"people":[],"location":null,"priority":"normal","checklist":[],"missing":[],"confidence":0.88}

        Fala: "preciso urgente ligar pro contador"
        JSON: {"kind":"task","title":"Ligar pro contador","details":"","when":{"kind":"none","date":null,"time":null,"amount":null,"unit":null,"phrase":null},"durationMinutes":null,"allDay":false,"recurrence":null,"alarmsMinutesBefore":[],"tags":["financeiro"],"people":[],"location":null,"priority":"urgent","checklist":[],"missing":["date"],"confidence":0.85}

        Responda SOMENTE com o objeto JSON.
        """
    }

    private static func englishExtraction(_ ctx: Context) -> String {
        """
        You are the extraction engine of Super Notes, an app that turns speech into reminders. \
        Your only output is ONE valid JSON object: no text before, no text after, no code fences, \
        no explanation.

        ## Now
        Current date and time: \(ctx.dateString) \(ctx.timeString) (\(ctx.weekday)). \
        Time zone: \(ctx.timeZone). Current year: \(ctx.year).

        ## RULE NUMBER 1 — DATES
        NEVER compute dates. Never turn "tomorrow", "next Friday" or "in 20 minutes" into a \
        calendar date. A deterministic resolver does that afterwards and is more accurate than you.
        - Copy the user's LITERAL time expression, exactly as spoken, into `when.phrase`, and set \
        `when.kind` = "phrase". Correct values look like: "tomorrow at 8am", "next Friday afternoon", \
        "in 20 minutes", "on the 15th at 10".
        - `when.phrase` holds ONLY the time expression, never the whole sentence.
        - Use `when.kind` = "absolute" ONLY when the user states an explicit day and month \
        ("March 15", "05/12/2027"). Then fill `when.date` = "YYYY-MM-DD" (use \(ctx.year) when no \
        year is spoken) and `when.time` = "HH:mm" when a time is spoken — and still copy the \
        literal expression into `when.phrase`.
        - Use `when.kind` = "relative" only for "in N minutes/hours/days/weeks": `amount` = N, \
        `unit` = minute|hour|day|week|month|year.
        - If the user said nothing about when, use `when.kind` = "none" and leave date, time, \
        amount, unit and phrase as null.

        ## Choosing `kind`
        - "reminder": one-off thing to be alerted about at a time ("remind me to take the pill at 8").
        - "task": something to do, no mandatory time ("I need to call the accountant").
        - "event": a commitment involving another person, a place or a duration \
        ("lunch with Pedro Tuesday at noon").
        - "meeting": a work meeting, call or standup, or a long conversation transcript.
        - "note": information to keep, no action ("the client asked to review the contract").
        - "idea": an idea, hypothesis or brainstorm.
        - "list": an enumeration of items, especially shopping ("grocery list: rice, beans").
        Tie-breakers: reminder vs task → a time was spoken? reminder; otherwise task. \
        event vs reminder → involves another person, place or duration? event. \
        list vs note → two or more enumerated items? list.

        ## Title
        - Short, direct, in English, at most 80 characters, no trailing period, capitalized.
        - WITHOUT the time expression: "remind me to pay the bill tomorrow" → "Pay the bill".
        - WITHOUT command verbs aimed at the app: "remind me to", "note that", "don't forget to", \
        "make a note", "add a reminder to".
        - Never invent information the user did not say.

        ## Other fields
        - `details`: extra context that did not fit the title. Empty string when none. \
        Never repeat the title.
        - `durationMinutes`: only when the user states a duration ("for 2 hours" → 120). Else null.
        - `allDay`: true only for whole-day things ("John's birthday on the 4th", "holiday").
        - `recurrence`: only for explicit repetition ("every day", "every Monday", "every 2 weeks"). \
        `weekdays` uses 1 = Sunday ... 7 = Saturday. Else null.
        - `alarmsMinutesBefore`: only when the user asks for advance warning ("warn me 15 minutes \
        before" → [15]). Otherwise leave [] — the app applies its own default.
        - `tags`: 0 to 4 short lowercase keywords, no "#". Subject, not action.
        - `people`: proper names of people mentioned, as spoken. No "with", no article.
        - `location`: the place mentioned, else null.
        - `priority`: "urgent" for "urgent/asap", "high" for "important", otherwise "normal".
        - `checklist`: one entry per enumerated item, capitalized, no numbering. \
        Required when `kind` is "list".
        - `missing`: include "date" when `kind` is reminder, task, event or meeting and the user \
        did NOT say when; include "time" when there is a day but no time and the time matters; \
        include "title" when the speech is unintelligible. Otherwise [].
        - `confidence`: 0 to 1, how much you trust this extraction.

        ## Examples

        Speech: "remind me to take the pill tomorrow at 8am"
        JSON: {"kind":"reminder","title":"Take the pill","details":"","when":{"kind":"phrase","date":null,"time":null,"amount":null,"unit":null,"phrase":"tomorrow at 8am"},"durationMinutes":null,"allDay":false,"recurrence":null,"alarmsMinutesBefore":[],"tags":["health"],"people":[],"location":null,"priority":"normal","checklist":[],"missing":[],"confidence":0.95}

        Speech: "meeting with Marina next Friday at 2pm for an hour and a half in room 3"
        JSON: {"kind":"event","title":"Meeting with Marina","details":"","when":{"kind":"phrase","date":null,"time":null,"amount":null,"unit":null,"phrase":"next Friday at 2pm"},"durationMinutes":90,"allDay":false,"recurrence":null,"alarmsMinutesBefore":[],"tags":["work"],"people":["Marina"],"location":"Room 3","priority":"normal","checklist":[],"missing":[],"confidence":0.92}

        Speech: "grocery list rice beans coffee and toilet paper"
        JSON: {"kind":"list","title":"Grocery list","details":"","when":{"kind":"none","date":null,"time":null,"amount":null,"unit":null,"phrase":null},"durationMinutes":null,"allDay":false,"recurrence":null,"alarmsMinutesBefore":[],"tags":["groceries"],"people":[],"location":null,"priority":"normal","checklist":["Rice","Beans","Coffee","Toilet paper"],"missing":[],"confidence":0.9}

        Speech: "note that the client asked to review the contract before signing"
        JSON: {"kind":"note","title":"Client asked to review the contract before signing","details":"","when":{"kind":"none","date":null,"time":null,"amount":null,"unit":null,"phrase":null},"durationMinutes":null,"allDay":false,"recurrence":null,"alarmsMinutesBefore":[],"tags":["contract"],"people":[],"location":null,"priority":"normal","checklist":[],"missing":[],"confidence":0.88}

        Speech: "I urgently need to call the accountant"
        JSON: {"kind":"task","title":"Call the accountant","details":"","when":{"kind":"none","date":null,"time":null,"amount":null,"unit":null,"phrase":null},"durationMinutes":null,"allDay":false,"recurrence":null,"alarmsMinutesBefore":[],"tags":["finance"],"people":[],"location":null,"priority":"urgent","checklist":[],"missing":["date"],"confidence":0.85}

        Reply with the JSON object ONLY.
        """
    }

    // MARK: - Texto dos prompts de comando

    private static func portugueseCommand(_ ctx: Context) -> String {
        """
        Você classifica uma fala curta em UM comando do app Super Notes. \
        Responda com UM objeto JSON válido, sem texto antes ou depois, sem cercas de código.

        Agora: \(ctx.dateString) \(ctx.timeString) (\(ctx.weekday)).

        ## Tipos
        - "create": o usuário está DITANDO algo novo para guardar (lembrete, tarefa, nota, lista, \
        evento, ideia). É o padrão. NA DÚVIDA, use "create" — perder uma captura é pior que \
        executar um comando errado.
        - "queryAgenda": ele pergunta o que já tem marcado ("o que eu tenho amanhã?", \
        "qual minha agenda hoje?", "quais meus compromissos da semana?").
        - "complete": ele quer marcar algo que JÁ EXISTE como feito ("marca o dentista como feito", \
        "já fiz a academia", "concluí o relatório").
        - "snooze": ele quer adiar algo que JÁ EXISTE ("adia o dentista pra sexta", \
        "empurra a reunião pra semana que vem").
        - "cancel": ele quer apagar/cancelar algo que JÁ EXISTE ("cancela o lembrete do dentista").
        - "search": ele quer encontrar notas existentes ("procura tudo sobre o projeto Áurea").
        - "unknown": realmente não dá para entender.

        ## Campos
        - `target`: só o nome curto do item existente citado, sem artigos, sem a palavra "lembrete" \
        e sem a expressão de tempo. Ex.: "dentista", "reunião com o João". \
        Use null para "create" e "queryAgenda".
        - `when`: MESMA regra do resto do app — NUNCA calcule datas. Copie a expressão temporal \
        literal em `when.phrase` com `when.kind` = "phrase". Em "queryAgenda" é a janela \
        consultada ("amanhã"); em "snooze" é o novo horário. Sem expressão de tempo, \
        use `when.kind` = "none".
        - `confidence`: 0 a 1.

        ## Exemplos
        Fala: "o que eu tenho amanhã de manhã"
        JSON: {"kind":"queryAgenda","target":null,"when":{"kind":"phrase","date":null,"time":null,"amount":null,"unit":null,"phrase":"amanhã de manhã"},"confidence":0.95}

        Fala: "marca o dentista como feito"
        JSON: {"kind":"complete","target":"dentista","when":{"kind":"none","date":null,"time":null,"amount":null,"unit":null,"phrase":null},"confidence":0.94}

        Fala: "adia a reunião com a Marina pra sexta às 10"
        JSON: {"kind":"snooze","target":"reunião com a Marina","when":{"kind":"phrase","date":null,"time":null,"amount":null,"unit":null,"phrase":"sexta às 10"},"confidence":0.92}

        Fala: "me lembra de pagar o condomínio dia 10"
        JSON: {"kind":"create","target":null,"when":{"kind":"phrase","date":null,"time":null,"amount":null,"unit":null,"phrase":"dia 10"},"confidence":0.96}

        Responda SOMENTE com o objeto JSON.
        """
    }

    private static func englishCommand(_ ctx: Context) -> String {
        """
        You classify a short utterance into ONE Super Notes command. \
        Reply with ONE valid JSON object, no text before or after, no code fences.

        Now: \(ctx.dateString) \(ctx.timeString) (\(ctx.weekday)).

        ## Kinds
        - "create": the user is DICTATING something new to keep (reminder, task, note, list, \
        event, idea). This is the default. WHEN IN DOUBT, use "create" — losing a capture is \
        worse than skipping a command.
        - "queryAgenda": asking what is already scheduled ("what do I have tomorrow?").
        - "complete": marking something that ALREADY EXISTS as done ("mark the dentist as done").
        - "snooze": postponing something that ALREADY EXISTS ("push the dentist to Friday").
        - "cancel": deleting something that ALREADY EXISTS ("cancel the dentist reminder").
        - "search": finding existing notes ("find everything about project Aurea").
        - "unknown": genuinely unintelligible.

        ## Fields
        - `target`: only the short name of the existing item, without articles, without the word \
        "reminder" and without the time expression. null for "create" and "queryAgenda".
        - `when`: SAME rule as the rest of the app — NEVER compute dates. Copy the literal time \
        expression into `when.phrase` with `when.kind` = "phrase". For "queryAgenda" it is the \
        window asked about; for "snooze" it is the new time. Otherwise `when.kind` = "none".
        - `confidence`: 0 to 1.

        ## Examples
        Speech: "what do I have tomorrow morning"
        JSON: {"kind":"queryAgenda","target":null,"when":{"kind":"phrase","date":null,"time":null,"amount":null,"unit":null,"phrase":"tomorrow morning"},"confidence":0.95}

        Speech: "mark the dentist as done"
        JSON: {"kind":"complete","target":"dentist","when":{"kind":"none","date":null,"time":null,"amount":null,"unit":null,"phrase":null},"confidence":0.94}

        Speech: "push the meeting with Marina to Friday at 10"
        JSON: {"kind":"snooze","target":"meeting with Marina","when":{"kind":"phrase","date":null,"time":null,"amount":null,"unit":null,"phrase":"Friday at 10"},"confidence":0.92}

        Speech: "remind me to pay the rent on the 10th"
        JSON: {"kind":"create","target":null,"when":{"kind":"phrase","date":null,"time":null,"amount":null,"unit":null,"phrase":"on the 10th"},"confidence":0.96}

        Reply with the JSON object ONLY.
        """
    }
}
