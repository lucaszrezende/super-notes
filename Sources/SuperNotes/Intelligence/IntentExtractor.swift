import Foundation
import Combine

/// Pipeline de extração: LLM (quando disponível) → validação tolerante →
/// `DateParser` determinístico → `Note` pronta.
///
/// A LLM nunca resolve datas e nunca é o único caminho: a heurística roda
/// sempre, serve de rede de segurança para os campos que a LLM deixou vazios e
/// é o resultado final quando não há backend ou quando o JSON vem quebrado.
@MainActor
final class IntentExtractor: ObservableObject {

    @Published private(set) var isExtracting: Bool = false
    /// Última resposta crua da LLM — a tela de Ajustes mostra isso no botão "Testar".
    @Published private(set) var lastRawResponse: String?

    private let llm: LLMService
    private let settings: SettingsStore

    init(llm: LLMService, settings: SettingsStore) {
        self.llm = llm
        self.settings = settings
    }

    // MARK: - Pipeline completo

    func extract(transcript: String, language: String?, source: CaptureSource, now: Date = Date()) async -> Note {
        let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !clean.isEmpty else {
            // Áudio sem fala: devolve uma nota vazia marcada para revisão em vez
            // de sumir com a captura do usuário.
            var empty = Note()
            empty.createdAt = now
            empty.updatedAt = now
            empty.kind = .note
            empty.title = "Captura sem conteúdo"
            empty.rawTranscript = transcript
            empty.language = language
            empty.confidence = 0
            empty.needsReview = true
            empty.missingFields = ["title"]
            return empty
        }

        isExtracting = true
        defer { isExtracting = false }

        let heuristic = heuristicIntent(transcript: clean, now: now)
        var intent = heuristic

        if llm.client() != nil {
            do {
                let fromLLM = try await extractIntent(transcript: clean, now: now)
                intent = merged(llm: fromLLM, heuristic: heuristic)
            } catch {
                Log.warn("extração via LLM falhou (\(error)); usando heurística determinística",
                         category: "intent")
            }
        }

        return buildNote(from: intent, transcript: clean, rawTranscript: transcript,
                         language: language, source: source, now: now)
    }

    // MARK: - Só a parte da LLM

    func extractIntent(transcript: String, now: Date) async throws -> ExtractedIntent {
        let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw AppError.emptyTranscript }
        guard let client = llm.client() else {
            throw AppError.llmUnavailable("nenhum backend de LLM configurado")
        }

        let s = settings.settings
        let system = Prompts.extractionSystem(
            now: now, language: L10n.current, locale: Locale.current.identifier
        )
        let user = "Fala do usuário: \(clean)"

        let first = try await llm.complete(system: system, user: user, jsonSchema: Prompts.extractionSchema)
        lastRawResponse = first
        if let intent = Self.decodeIntent(from: first) { return intent }

        // Uma única retentativa, com temperatura 0 e instrução extra. Modelos
        // pequenos quase sempre acertam o JSON no determinístico.
        Log.warn("JSON inválido na 1ª tentativa; repetindo com temperatura 0", category: "intent")
        let strictSystem = system + "\n\n" + Self.retryInstruction()
        let messages = [
            LLMMessage(role: .system, content: strictSystem),
            LLMMessage(role: .user, content: user)
        ]
        let second = try await client.complete(
            messages: messages,
            model: activeModel(),
            jsonSchema: Prompts.extractionSchema,
            temperature: 0,
            maxTokens: 900,
            timeout: max(10, s.llmTimeoutSeconds)
        )
        lastRawResponse = second
        guard let intent = Self.decodeIntent(from: second) else {
            throw AppError.invalidLLMResponse(String(second.prefix(240)))
        }
        return intent
    }

    private static func retryInstruction() -> String {
        L10n.current == "pt"
            ? "IMPORTANTE: sua resposta anterior não era JSON válido. Responda AGORA apenas com o objeto JSON, começando com { e terminando com }. Sem cercas de código, sem comentários, sem texto explicativo, sem raciocínio."
            : "IMPORTANT: your previous answer was not valid JSON. Answer NOW with the JSON object only, starting with { and ending with }. No code fences, no comments, no explanation, no reasoning."
    }

    private func activeModel() -> String {
        let s = settings.settings
        switch s.llmBackend {
        case .ollama: return s.ollamaModel
        case .llamaServer: return s.llamaServerModel
        case .none: return ""
        }
    }

    // MARK: - Fallback 100% determinístico

    func heuristicIntent(transcript: String, now: Date) -> ExtractedIntent {
        var intent = ExtractedIntent()
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            intent.kind = .note
            intent.missing = ["title"]
            intent.confidence = 0
            return intent
        }

        let s = settings.settings
        let folded = IntentText.fold(text)
        let parser = DateParser(now: now, calendar: Calendar.current,
                                defaultHour: s.defaultTimeOfDayHour,
                                defaultMinute: s.defaultTimeOfDayMinute)
        let resolved = parser.parse(text)
        let hasExplicitTime = resolved?.hadExplicitTime ?? false

        let kind = IntentText.detectKind(folded: folded, hasDate: resolved != nil, hasTime: hasExplicitTime)
        intent.kind = kind

        // `when` volta como frase para que o `extract` use o mesmo caminho de
        // resolução da LLM (e para que o título perca a expressão temporal).
        if let r = resolved {
            if let matched = r.matchedText, !matched.trimmingCharacters(in: .whitespaces).isEmpty {
                intent.when = DateSpec(kind: .phrase, phrase: matched)
            } else {
                var spec = DateSpec(kind: .absolute)
                spec.date = IntentText.isoDate(r.date)
                if r.hadExplicitTime { spec.time = IntentText.isoTime(r.date) }
                intent.when = spec
            }
        }

        intent.recurrence = parser.parseRecurrence(text)
        intent.durationMinutes = parser.parseDuration(text)
        intent.allDay = IntentText.containsAny(folded, IntentText.allDayMarkers)
        intent.priority = IntentText.detectPriority(folded)
        intent.tags = IntentText.hashTags(in: text)
        intent.people = IntentText.people(in: text)

        if kind == .list {
            intent.checklist = IntentText.checklistItems(in: text, removingTemporal: resolved?.matchedText)
        }

        var title = IntentText.cleanTitle(text, removingTemporal: resolved?.matchedText)
        if kind == .list {
            let head = IntentText.listTitle(in: text)
            if !head.isEmpty { title = head }
        }
        intent.title = title

        // Confiança modesta: é um parser de palavras-chave, não compreensão.
        var confidence = 0.5
        if resolved != nil { confidence += 0.1 }
        if kind != .note { confidence += 0.1 }
        intent.confidence = min(confidence, 0.75)

        if kind.expectsDate && intent.when.isEmpty { intent.missing = ["date"] }
        return intent
    }

    // MARK: - Fusão LLM + heurística

    /// A LLM manda no que ela entendeu; a heurística preenche o que ela deixou
    /// em branco. Nunca sobrescreve um valor que a LLM produziu.
    private func merged(llm result: ExtractedIntent, heuristic: ExtractedIntent) -> ExtractedIntent {
        var out = result
        if out.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.title = heuristic.title }
        if out.when.isEmpty { out.when = heuristic.when }
        if out.recurrence == nil { out.recurrence = heuristic.recurrence }
        if out.durationMinutes == nil { out.durationMinutes = heuristic.durationMinutes }
        if out.tags.isEmpty { out.tags = heuristic.tags }
        if out.people.isEmpty { out.people = heuristic.people }
        if out.location == nil { out.location = heuristic.location }
        if out.checklist.isEmpty && heuristic.kind == .list { out.checklist = heuristic.checklist }
        if out.priority == .normal && heuristic.priority != .normal { out.priority = heuristic.priority }
        if !out.allDay { out.allDay = heuristic.allDay }
        return out
    }

    // MARK: - Montagem da Note

    private func buildNote(from intent: ExtractedIntent,
                           transcript: String,
                           rawTranscript: String,
                           language: String?,
                           source: CaptureSource,
                           now: Date) -> Note {
        let s = settings.settings
        var note = Note()
        note.createdAt = now
        note.updatedAt = now
        note.rawTranscript = rawTranscript
        note.language = language
        note.status = .open

        var kind = intent.kind
        if source == .meeting { kind = .meeting }

        let parser = DateParser(now: now, calendar: Calendar.current,
                                defaultHour: s.defaultTimeOfDayHour,
                                defaultMinute: s.defaultTimeOfDayMinute)

        var resolved = intent.when.isEmpty ? nil : parser.resolve(intent.when)
        if resolved == nil, kind.expectsDate {
            // Rede de segurança: a LLM pode ter ignorado a data que o usuário disse.
            resolved = parser.parse(transcript)
        }

        // Texto colado/digitado sem data nenhuma é anotação, não lembrete órfão.
        if resolved == nil, source == .selectedText, kind != .list, kind != .idea {
            kind = .note
        }
        note.kind = kind

        if let r = resolved {
            note.dueDate = r.date
            note.isAllDay = r.isAllDay || intent.allDay
        } else {
            note.isAllDay = intent.allDay
        }

        note.recurrence = intent.recurrence ?? parser.parseRecurrence(transcript)

        var duration = intent.durationMinutes ?? parser.parseDuration(transcript)
        if duration == nil, kind == .event || kind == .meeting {
            duration = s.defaultEventDurationMinutes
        }
        if let due = note.dueDate, let minutes = duration, minutes > 0, !note.isAllDay {
            note.endDate = due.addingTimeInterval(TimeInterval(minutes * 60))
        }

        var alarms = intent.alarmsMinutesBefore.filter { $0 >= 0 && $0 <= 60 * 24 * 14 }
        if alarms.isEmpty, note.dueDate != nil {
            alarms = s.defaultAlarmsMinutesBefore.filter { $0 >= 0 }
        }
        note.alarmsMinutesBefore = Array(Set(alarms)).sorted()

        // Título: o que a LLM deu, ou a fala inteira, sempre passando pela mesma
        // limpeza (expressão temporal, verbos de comando, corte em 80).
        let matched = resolved?.matchedText
        var title = IntentText.cleanTitle(
            intent.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? transcript : intent.title,
            removingTemporal: matched
        )
        if title.isEmpty { title = IntentText.cleanTitle(transcript, removingTemporal: nil) }
        if title.isEmpty { title = L10n.current == "pt" ? "Nota sem título" : "Untitled note" }
        note.title = title

        var body = intent.details.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty, source == .meeting || source == .selectedText { body = transcript }
        if body.compare(note.title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
            body = ""
        }
        note.body = body

        note.tags = IntentText.normalizeTags(intent.tags)
        note.people = IntentText.normalizePeople(intent.people)
        note.location = IntentText.sanitizeLocation(intent.location,
                                                    transcript: transcript,
                                                    title: note.title)
        note.priority = intent.priority
        note.checklist = intent.checklist
            .map { IntentText.capitalizeFirst(IntentText.trimPunctuation($0)) }
            .filter { !$0.isEmpty }
            .prefix(50)
            .map { ChecklistItem(text: $0) }

        note.confidence = min(max(intent.confidence, 0), 1)

        var missing = Set(intent.missing.map { $0.lowercased() })
        if kind.expectsDate && note.dueDate == nil { missing.insert("date") } else { missing.remove("date") }
        if note.dueDate != nil, resolved?.hadExplicitTime == false, kind == .event || kind == .meeting {
            missing.insert("time")
        } else if resolved?.hadExplicitTime == true {
            missing.remove("time")
        }
        if !note.title.isEmpty { missing.remove("title") }
        note.missingFields = missing.sorted()

        // Revisão obrigatória quando falta a data de algo que precisa de data,
        // ou quando a extração ficou fraca demais para salvar às cegas.
        note.needsReview = (kind.expectsDate && note.dueDate == nil) || note.confidence < 0.4
        return note
    }

    // MARK: - Decodificação tolerante do JSON da LLM

    nonisolated static func decodeIntent(from raw: String) -> ExtractedIntent? {
        guard let objectText = Prompts.extractJSONObject(from: raw),
              let data = objectText.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return intent(from: object)
    }

    nonisolated private static func intent(from object: [String: Any]) -> ExtractedIntent? {
        var intent = ExtractedIntent()
        intent.kind = IntentText.kind(from: JSONValue.string(object["kind"])) ?? .reminder
        intent.title = JSONValue.string(object["title"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        intent.details = JSONValue.string(object["details"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        intent.when = IntentText.dateSpec(from: object["when"])
        intent.durationMinutes = JSONValue.int(object["durationMinutes"]).flatMap { $0 > 0 ? $0 : nil }
        intent.allDay = JSONValue.bool(object["allDay"]) ?? false
        intent.recurrence = IntentText.recurrence(from: object["recurrence"])
        intent.alarmsMinutesBefore = JSONValue.ints(object["alarmsMinutesBefore"])
        intent.tags = JSONValue.strings(object["tags"])
        intent.people = JSONValue.strings(object["people"])
        intent.location = JSONValue.string(object["location"]).flatMap {
            let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        intent.priority = IntentText.priority(from: JSONValue.string(object["priority"])) ?? .normal
        intent.checklist = JSONValue.strings(object["checklist"])
        intent.missing = JSONValue.strings(object["missing"]).map { $0.lowercased() }
        intent.confidence = min(max(JSONValue.double(object["confidence"]) ?? 0.8, 0), 1)

        // Um objeto sintaticamente válido mas totalmente vazio não serve — vale
        // mais a pena tentar de novo (ou cair na heurística).
        if intent.title.isEmpty && intent.details.isEmpty && intent.checklist.isEmpty {
            return nil
        }
        return intent
    }
}

// MARK: - Helpers de JSON tolerante

private enum JSONValue {
    static func string(_ any: Any?) -> String? {
        switch any {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    static func int(_ any: Any?) -> Int? {
        switch any {
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    static func double(_ any: Any?) -> Double? {
        switch any {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.replacingOccurrences(of: ",", with: "."))
        default: return nil
        }
    }

    static func bool(_ any: Any?) -> Bool? {
        switch any {
        case let b as Bool: return b
        case let n as NSNumber: return n.boolValue
        case let s as String:
            let l = s.lowercased()
            if ["true", "sim", "yes", "1"].contains(l) { return true }
            if ["false", "nao", "não", "no", "0"].contains(l) { return false }
            return nil
        default: return nil
        }
    }

    /// Aceita array de strings, array de objetos com "text"/"item"/"name",
    /// e string única separada por vírgulas — modelos pequenos usam as três.
    static func strings(_ any: Any?) -> [String] {
        var out: [String] = []
        switch any {
        case let arr as [Any]:
            for element in arr {
                if let s = string(element) {
                    out.append(s)
                } else if let dict = element as? [String: Any] {
                    for key in ["text", "item", "name", "value", "title"] {
                        if let s = string(dict[key]) { out.append(s); break }
                    }
                }
            }
        case let s as String:
            out = s.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" }).map(String.init)
        default:
            break
        }
        return out
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\"'#-•·")) }
            .filter { !$0.isEmpty && $0.count <= 120 }
    }

    static func ints(_ any: Any?) -> [Int] {
        switch any {
        case let arr as [Any]: return arr.compactMap { int($0) }
        case let n as NSNumber: return [n.intValue]
        default: return []
        }
    }
}

// MARK: - Helpers de texto (privados a este arquivo)

enum IntentText {

    // MARK: Normalização

    static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive],
                  locale: Locale(identifier: "pt_BR"))
    }

    static func collapseWhitespace(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func containsAny(_ folded: String, _ needles: [String]) -> Bool {
        needles.contains { folded.contains($0) }
    }

    static func capitalizeFirst(_ s: String) -> String {
        guard let first = s.first else { return s }
        return String(first).uppercased() + s.dropFirst()
    }

    static func trimPunctuation(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n.,;:!?-–—•·\"'"))
    }

    /// Um `location` só vale se for mesmo um lugar. Modelos pequenos costumam
    /// ecoar a frase inteira ("Daqui a duas horas ligar para o contador.") ou
    /// repetir o título nesse campo, e esse lixo vai parar no LOCATION: do
    /// evento no Calendário e no .ics. Mesma defesa que o `body` já tem.
    static func sanitizeLocation(_ raw: String?, transcript: String, title: String) -> String? {
        guard let raw else { return nil }
        let value = collapseWhitespace(raw)
        guard !value.isEmpty else { return nil }

        let key = fold(trimPunctuation(value))
        guard !key.isEmpty else { return nil }

        // Medido com qwen3:4b real: o modelo escreve o texto de "não sei" em vez
        // de devolver null. Sem isso, o evento no Calendário nasce com
        // LOCATION:não especificado.
        guard !Self.placeholderValues.contains(key) else { return nil }

        for other in [transcript, title] {
            if key == fold(trimPunctuation(collapseWhitespace(other))) { return nil }
        }
        return value
    }

    /// Textos que modelos pequenos usam no lugar de `null`. Já normalizados
    /// (minúsculos, sem acento, sem pontuação nas bordas).
    static let placeholderValues: Set<String> = [
        "n a", "na", "n/a", "none", "null", "nil", "nenhum", "nenhuma",
        "nao especificado", "nao informado", "nao mencionado", "nao definido",
        "sem local", "sem localizacao", "indefinido", "desconhecido",
        "unknown", "not specified", "not mentioned", "unspecified",
        "tbd", "a definir", "a confirmar", "vazio", "empty"
    ]

    static func isoDate(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 2026, c.month ?? 1, c.day ?? 1)
    }

    static func isoTime(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    // MARK: Título

    static func cleanTitle(_ raw: String, removingTemporal matched: String?) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let m = matched?.trimmingCharacters(in: .whitespacesAndNewlines), m.count >= 2 {
            text = removeOccurrence(of: m, in: text)
        }
        text = stripCommandPrefixes(text)
        text = collapseWhitespace(text)
        text = stripDanglingConnectors(text)
        text = trimPunctuation(text)
        text = collapseWhitespace(text)
        text = capitalizeFirst(text)
        return truncateOnWordBoundary(text, limit: 80)
    }

    static func removeOccurrence(of needle: String, in haystack: String) -> String {
        guard let range = haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return haystack
        }
        var out = haystack
        out.removeSubrange(range)
        return out
    }

    /// Verbos de comando dirigidos ao app. Removidos em cadeia (até 3 níveis)
    /// porque a fala costuma empilhar: "ó, me lembra de…".
    private static let commandPrefixes: [String] = [
        "por favor ", "ó ", "oi ", "ei ",
        "me lembra de ", "me lembra da ", "me lembra do ", "me lembra que ", "me lembra pra ",
        "me lembre de ", "me lembre que ", "me lembrar de ", "me lembra ",
        "lembra de ", "lembrar de ", "lembre de ", "lembre-me de ",
        "lembrete de ", "lembrete para ", "lembrete pra ", "lembrete: ",
        "nao esquecer de ", "nao esquece de ", "nao esqueca de ", "nao posso esquecer de ",
        "anota que ", "anota ai que ", "anota ai ", "anota a ", "anota o ", "anota ",
        "anote que ", "anote ", "anotar que ", "anotar ",
        "toma nota de ", "tomar nota de ", "guarda que ", "guarda ai ",
        "cria um lembrete para ", "cria um lembrete pra ", "criar lembrete de ",
        "adiciona um lembrete para ", "adiciona ",
        "remind me to ", "remind me that ", "remind me ", "reminder to ", "reminder: ",
        "remember to ", "don't forget to ", "dont forget to ", "do not forget to ",
        "note that ", "note to self ", "note to self: ", "make a note that ",
        "make a note of ", "add a reminder to ", "add a note "
    ]

    static func stripCommandPrefixes(_ text: String) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<3 {
            var changed = false
            for prefix in commandPrefixes {
                if let range = out.range(of: prefix,
                                         options: [.caseInsensitive, .diacriticInsensitive, .anchored]) {
                    out = String(out[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                    break
                }
            }
            if !changed { break }
        }
        return out
    }

    /// Preposições órfãs deixadas pela remoção da expressão temporal
    /// ("Pagar o boleto às" → "Pagar o boleto").
    private static let connectors: Set<String> = [
        "as", "a", "ao", "aos", "no", "na", "nos", "nas", "em", "de", "do", "da",
        "para", "pra", "pro", "ate", "e", "que", "at", "on", "in", "by", "to", "the", "for"
    ]

    static func stripDanglingConnectors(_ text: String) -> String {
        var words = text.split(separator: " ").map(String.init)
        while let last = words.last, connectors.contains(fold(trimPunctuation(last))) {
            words.removeLast()
        }
        // Na frente só removemos conectores tipicamente temporais, para não
        // comer o artigo de títulos legítimos ("A reunião").
        let leading: Set<String> = ["as", "ao", "no", "na", "em", "ate", "at", "on", "in", "para", "pra", "pro"]
        while let first = words.first, leading.contains(fold(trimPunctuation(first))) {
            words.removeFirst()
        }
        return words.joined(separator: " ")
    }

    static func truncateOnWordBoundary(_ s: String, limit: Int) -> String {
        guard s.count > limit else { return s }
        let head = String(s.prefix(limit - 1))
        if let space = head.lastIndex(of: " "),
           head.distance(from: head.startIndex, to: space) > limit / 2 {
            return String(head[head.startIndex..<space]).trimmingCharacters(in: .whitespaces) + "…"
        }
        return head.trimmingCharacters(in: .whitespaces) + "…"
    }

    // MARK: Detecção de tipo

    private static let meetingWords = ["reuniao", "reunião", "meeting", "call ", "daily", "stand up",
                                       "standup", "one on one", "1:1", "alinhamento", "retrospectiva"]
    private static let listWords = ["lista de compras", "lista do mercado", "lista de", "lista do",
                                    "lista da", "comprar ", "compra de", "mercado", "supermercado",
                                    "feira", "farmacia", "shopping list", "grocery", "groceries", "buy "]
    private static let eventWords = ["consulta", "dentista", "medico", "exame", "almoco", "jantar",
                                     "cafe da manha", "aniversario", "voo", "viagem", "compromisso",
                                     "encontro", "show", "aula", "treino", "appointment", "lunch",
                                     "dinner", "flight", "party", "class"]
    private static let reminderWords = ["me lembra", "me lembre", "lembrar", "lembrete", "nao esquecer",
                                        "nao esquece", "remind", "reminder", "don't forget", "dont forget"]
    private static let taskWords = ["preciso", "tenho que", "temos que", "tenho de", "fazer ", "resolver",
                                    "ligar para", "ligar pro", "ligar pra", "enviar", "mandar", "pagar",
                                    "comprar passagem", "task", "todo", "to do", "need to", "have to",
                                    "i must", "i should"]
    private static let ideaWords = ["ideia", "ideias", "e se a gente", "e se eu", "brainstorm",
                                    "conceito", "idea:", "what if"]
    static let allDayMarkers = ["dia inteiro", "o dia todo", "dia todo", "all day", "feriado", "holiday"]

    static func detectKind(folded: String, hasDate: Bool, hasTime: Bool) -> CaptureKind {
        if containsAny(folded, meetingWords) { return .meeting }
        if containsAny(folded, listWords) { return .list }
        if containsAny(folded, eventWords) { return .event }
        if containsAny(folded, ideaWords) { return .idea }
        if containsAny(folded, reminderWords) { return hasTime ? .reminder : .task }
        if containsAny(folded, taskWords) { return hasTime ? .reminder : .task }
        return hasDate ? .reminder : .note
    }

    static func detectPriority(_ folded: String) -> Priority {
        if containsAny(folded, ["urgente", "urgent", "asap", "o quanto antes", "pra ontem",
                                "emergencia", "imediatamente", "right away"]) { return .urgent }
        if containsAny(folded, ["importante", "important", "prioridade", "priority", "critico",
                                "nao pode atrasar"]) { return .high }
        if containsAny(folded, ["quando der", "sem pressa", "qualquer hora", "whenever",
                                "no rush", "low priority"]) { return .low }
        return .normal
    }

    // MARK: Tags e pessoas

    static func hashTags(in text: String) -> [String] {
        matches(pattern: "#([\\p{L}\\p{N}_-]{2,30})", in: text, group: 1)
            .map { $0.lowercased() }
    }

    static func people(in text: String) -> [String] {
        var found = matches(pattern: "@([\\p{L}][\\p{L}\\p{N}._-]{1,30})", in: text, group: 1)
        // "com o João", "com a Dra. Marina", "com Pedro"
        found += matches(
            pattern: "\\bcom\\s+(?:o\\s+|a\\s+|os\\s+|as\\s+)?((?:Dr\\.|Dra\\.|Sr\\.|Sra\\.)?\\s?\\p{Lu}[\\p{L}]{1,20}(?:\\s\\p{Lu}[\\p{L}]{1,20})?)",
            in: text, group: 1
        )
        return normalizePeople(found)
    }

    static func normalizePeople(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for name in raw {
            let clean = trimPunctuation(collapseWhitespace(name))
            guard clean.count >= 2, clean.count <= 40 else { continue }
            let key = fold(clean)
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            out.append(clean)
            if out.count >= 8 { break }
        }
        return out
    }

    static func normalizeTags(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for tag in raw {
            let clean = collapseWhitespace(tag)
                .trimmingCharacters(in: CharacterSet(charactersIn: "# .,;:"))
                .lowercased()
            guard clean.count >= 2, clean.count <= 30 else { continue }
            guard !seen.contains(clean) else { continue }
            seen.insert(clean)
            out.append(clean)
            if out.count >= 6 { break }
        }
        return out
    }

    private static func matches(pattern: String, in text: String, group: Int) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let ns = text as NSString
        let results = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        return results.compactMap { match in
            guard group < match.numberOfRanges else { return nil }
            let r = match.range(at: group)
            guard r.location != NSNotFound, r.length > 0 else { return nil }
            return ns.substring(with: r).trimmingCharacters(in: .whitespaces)
        }
    }

    // MARK: Listas

    private static let listMarkers = ["lista de compras", "lista do mercado", "lista de", "lista do",
                                      "lista da", "lista:", "comprar", "compra de", "mercado:",
                                      "supermercado:", "shopping list", "grocery list", "buy"]

    static func listTitle(in text: String) -> String {
        let folded = fold(text)
        for marker in listMarkers where folded.contains(marker) {
            if let r = text.range(of: marker, options: [.caseInsensitive, .diacriticInsensitive]) {
                let head = String(text[..<r.upperBound])
                return cleanTitle(head, removingTemporal: nil)
            }
        }
        return ""
    }

    static func checklistItems(in text: String, removingTemporal matched: String?) -> [String] {
        var working = text
        if let m = matched, m.count >= 2 { working = removeOccurrence(of: m, in: working) }

        // Corta tudo antes do marcador de lista: o miolo é a enumeração.
        var body = working
        for marker in listMarkers {
            if let r = working.range(of: marker, options: [.caseInsensitive, .diacriticInsensitive]) {
                body = String(working[r.upperBound...])
                break
            }
        }

        let separators = CharacterSet(charactersIn: ",;\n/")
        var pieces = body.components(separatedBy: separators)
        // " e " também separa itens em português falado.
        pieces = pieces.flatMap { piece -> [String] in
            piece.replacingOccurrences(of: " e ", with: "\u{1}", options: [.caseInsensitive, .diacriticInsensitive])
                .replacingOccurrences(of: " and ", with: "\u{1}", options: [.caseInsensitive, .diacriticInsensitive])
                .components(separatedBy: "\u{1}")
        }

        var seen = Set<String>()
        var out: [String] = []
        for piece in pieces {
            // #tags e @pessoas já viraram campos próprios — não repetir no item.
            let withoutMarkers = piece
                .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
                .filter { !$0.hasPrefix("#") && !$0.hasPrefix("@") }
                .joined(separator: " ")
            let clean = capitalizeFirst(trimPunctuation(collapseWhitespace(withoutMarkers)))
            guard clean.count >= 2, clean.count <= 60 else { continue }
            let key = fold(clean)
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            out.append(clean)
            if out.count >= 30 { break }
        }
        return out
    }

    // MARK: Mapeamentos vindos da LLM

    private static let kindMap: [String: CaptureKind] = [
        "reminder": .reminder, "lembrete": .reminder, "alarme": .reminder,
        "task": .task, "tarefa": .task, "todo": .task, "to-do": .task, "afazer": .task,
        "event": .event, "evento": .event, "compromisso": .event, "appointment": .event,
        "note": .note, "nota": .note, "anotacao": .note, "anotação": .note, "memo": .note,
        "idea": .idea, "ideia": .idea, "brainstorm": .idea,
        "list": .list, "lista": .list, "checklist": .list, "shopping": .list,
        "meeting": .meeting, "reuniao": .meeting, "reunião": .meeting, "call": .meeting
    ]

    static func kind(from raw: String?) -> CaptureKind? {
        guard let raw else { return nil }
        let key = fold(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = kindMap[key] { return direct }
        if let native = CaptureKind(rawValue: key) { return native }
        return nil
    }

    private static let priorityMap: [String: Priority] = [
        "none": .none, "nenhuma": .none, "nenhum": .none,
        "low": .low, "baixa": .low, "baixo": .low,
        "normal": .normal, "media": .normal, "medium": .normal, "medio": .normal,
        "high": .high, "alta": .high, "alto": .high,
        "urgent": .urgent, "urgente": .urgent, "critical": .urgent, "critica": .urgent
    ]

    static func priority(from raw: String?) -> Priority? {
        guard let raw else { return nil }
        return priorityMap[fold(raw).trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    private static let unitMap: [String: RelativeUnit] = [
        "minute": .minute, "minutes": .minute, "minuto": .minute, "minutos": .minute, "min": .minute,
        "hour": .hour, "hours": .hour, "hora": .hour, "horas": .hour, "h": .hour,
        "day": .day, "days": .day, "dia": .day, "dias": .day, "d": .day,
        "week": .week, "weeks": .week, "semana": .week, "semanas": .week,
        "month": .month, "months": .month, "mes": .month, "meses": .month,
        "year": .year, "years": .year, "ano": .year, "anos": .year
    ]

    static func dateSpec(from any: Any?) -> DateSpec {
        // Alguns modelos devolvem `when` como string solta — tratamos como frase.
        if let s = any as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? .none : DateSpec(kind: .phrase, phrase: t)
        }
        guard let dict = any as? [String: Any] else { return .none }

        var spec = DateSpec()
        spec.date = normalizedDate(JSONValue.string(dict["date"]))
        spec.time = normalizedTime(JSONValue.string(dict["time"]))
        spec.amount = JSONValue.int(dict["amount"])
        if let unitRaw = JSONValue.string(dict["unit"]) {
            spec.unit = unitMap[fold(unitRaw).trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        if let phrase = JSONValue.string(dict["phrase"])?.trimmingCharacters(in: .whitespacesAndNewlines),
           !phrase.isEmpty, fold(phrase) != "null" {
            spec.phrase = phrase
        }

        let rawKind = fold(JSONValue.string(dict["kind"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch rawKind {
        case "phrase", "frase", "natural", "text", "texto", "relative_text":
            spec.kind = .phrase
        case "absolute", "absoluta", "absoluto", "exact", "date", "data":
            spec.kind = .absolute
        case "relative", "relativa", "relativo":
            spec.kind = .relative
        case "none", "nenhum", "nenhuma", "null", "":
            spec.kind = .none
        default:
            spec.kind = .none
        }

        // Coerência: o kind declarado nem sempre bate com o que veio preenchido.
        if spec.kind == .none || spec.isEmpty {
            if spec.phrase != nil { spec.kind = .phrase }
            else if spec.date != nil || spec.time != nil { spec.kind = .absolute }
            else if spec.amount != nil && spec.unit != nil { spec.kind = .relative }
            else { return .none }
        }
        if spec.kind == .absolute, spec.date == nil, spec.time == nil, spec.phrase != nil {
            spec.kind = .phrase
        }
        return spec
    }

    /// Aceita "2026-3-5", "05/03/2026" e "2026-03-05" e devolve sempre ISO.
    static func normalizedDate(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              fold(raw) != "null" else { return nil }
        if let m = firstMatch(pattern: "^(\\d{4})[-/](\\d{1,2})[-/](\\d{1,2})", in: raw),
           let y = Int(m[1]), let mo = Int(m[2]), let d = Int(m[3]),
           (1...12).contains(mo), (1...31).contains(d) {
            return String(format: "%04d-%02d-%02d", y, mo, d)
        }
        if let m = firstMatch(pattern: "^(\\d{1,2})[-/](\\d{1,2})[-/](\\d{4})", in: raw),
           let d = Int(m[1]), let mo = Int(m[2]), let y = Int(m[3]),
           (1...12).contains(mo), (1...31).contains(d) {
            return String(format: "%04d-%02d-%02d", y, mo, d)
        }
        return nil
    }

    /// Aceita "8", "8h", "08:00", "8:5", "20h30" e devolve "HH:mm".
    static func normalizedTime(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              fold(raw) != "null" else { return nil }
        guard let m = firstMatch(pattern: "^(\\d{1,2})\\s*[:hH.]?\\s*(\\d{1,2})?", in: raw) else { return nil }
        guard var hour = Int(m[1]) else { return nil }
        let minute = m.count > 2 ? (Int(m[2]) ?? 0) : 0
        let folded = fold(raw)
        if folded.contains("pm"), hour < 12 { hour += 12 }
        if folded.contains("am"), hour == 12 { hour = 0 }
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return String(format: "%02d:%02d", hour, minute)
    }

    private static func firstMatch(pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, options: [],
                                           range: NSRange(location: 0, length: ns.length)) else { return nil }
        var groups: [String] = []
        for i in 0..<match.numberOfRanges {
            let r = match.range(at: i)
            groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
        }
        return groups
    }

    static func recurrence(from any: Any?) -> RecurrenceSpec? {
        guard let dict = any as? [String: Any] else { return nil }
        var spec = RecurrenceSpec()
        let freqRaw = fold(JSONValue.string(dict["frequency"]) ?? "")
        switch freqRaw {
        case "daily", "diaria", "diario", "day", "dia": spec.frequency = .daily
        case "weekly", "semanal", "week", "semana": spec.frequency = .weekly
        case "monthly", "mensal", "month", "mes": spec.frequency = .monthly
        case "yearly", "anual", "annual", "year", "ano": spec.frequency = .yearly
        default:
            guard let native = RecurrenceFrequency(rawValue: freqRaw) else { return nil }
            spec.frequency = native
        }
        spec.interval = max(1, JSONValue.int(dict["interval"]) ?? 1)
        spec.weekdays = JSONValue.ints(dict["weekdays"]).filter { (1...7).contains($0) }.sorted()
        spec.dayOfMonth = JSONValue.int(dict["dayOfMonth"]).flatMap { (1...31).contains($0) ? $0 : nil }
        spec.monthOfYear = JSONValue.int(dict["monthOfYear"]).flatMap { (1...12).contains($0) ? $0 : nil }
        spec.count = JSONValue.int(dict["count"]).flatMap { $0 > 0 ? $0 : nil }
        spec.untilDate = normalizedDate(JSONValue.string(dict["untilDate"]))
        return spec
    }
}

/// Ponte para o `SelfTest` conseguir verificar a lista de placeholders sem
/// tornar `IntentText` internal.
enum IntentPlaceholders {
    static func contains(_ normalized: String) -> Bool {
        IntentText.placeholderValues.contains(normalized)
    }
}
