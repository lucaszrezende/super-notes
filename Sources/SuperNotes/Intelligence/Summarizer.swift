import Foundation
import Combine

/// Resumos: reunião, resumo diário e a linha única de notificação.
///
/// Nenhum método lança. Sem LLM (ou quando ela falha) o resultado vem de uma
/// extração determinística por frases — pior que o modelo, mas sempre presente
/// e sempre fiel ao que foi dito, porque só copia trechos da transcrição.
@MainActor
final class Summarizer: ObservableObject {

    struct ActionItem: Codable, Hashable {
        var text: String
        var owner: String?
        var whenPhrase: String?
    }

    struct MeetingSummary: Codable, Hashable {
        var title: String
        var summary: String
        var decisions: [String]
        var actionItems: [ActionItem]
        var topics: [String]
    }

    @Published private(set) var isWorking: Bool = false

    private let llm: LLMService
    private let settings: SettingsStore

    /// Teto de caracteres enviados ao modelo local: acima disso um modelo de
    /// 3–4B com 32k de contexto começa a truncar e a alucinar.
    private let transcriptCharacterBudget = 12_000

    init(llm: LLMService, settings: SettingsStore) {
        self.llm = llm
        self.settings = settings
    }

    // MARK: - Reunião

    func summarizeMeeting(transcript: String, language: String?) async -> MeetingSummary {
        let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let lang = (language?.lowercased().hasPrefix("pt") ?? (L10n.current == "pt")) ? "pt" : "en"
        let baseline = deterministicMeetingSummary(clean, language: lang)
        guard !clean.isEmpty else { return baseline }

        guard let client = llm.client() else { return baseline }

        isWorking = true
        defer { isWorking = false }

        let s = settings.settings
        do {
            let messages = [
                LLMMessage(role: .system, content: Prompts.meetingSummarySystem(language: lang)),
                LLMMessage(role: .user, content: SummaryText.clip(clean, to: transcriptCharacterBudget))
            ]
            let raw = try await client.complete(
                messages: messages,
                model: activeModel(),
                jsonSchema: Prompts.meetingSummarySchema,
                temperature: min(max(s.llmTemperature, 0), 0.4),
                maxTokens: 1400,
                timeout: max(30, s.llmTimeoutSeconds * 2)
            )
            guard let parsed = parseMeetingSummary(raw) else {
                Log.warn("resumo de reunião: JSON inválido, usando extração determinística",
                         category: "summary")
                return baseline
            }
            // Campos vazios do modelo caem para o determinístico em vez de
            // devolver uma reunião "sem nada".
            var out = parsed
            if out.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.title = baseline.title }
            if out.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.summary = baseline.summary }
            if out.actionItems.isEmpty { out.actionItems = baseline.actionItems }
            if out.topics.isEmpty { out.topics = baseline.topics }
            if out.decisions.isEmpty { out.decisions = baseline.decisions }
            return out
        } catch {
            Log.warn("resumo de reunião via LLM falhou: \(error)", category: "summary")
            return baseline
        }
    }

    private func parseMeetingSummary(_ raw: String) -> MeetingSummary? {
        guard let objectText = Prompts.extractJSONObject(from: raw),
              let data = objectText.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let title = SummaryText.string(object["title"]) ?? ""
        let summary = SummaryText.string(object["summary"]) ?? ""
        let decisions = SummaryText.strings(object["decisions"])
        let topics = SummaryText.strings(object["topics"])

        var actions: [ActionItem] = []
        if let arr = object["actionItems"] as? [Any] {
            for element in arr {
                if let dict = element as? [String: Any] {
                    let text = SummaryText.string(dict["text"])
                        ?? SummaryText.string(dict["action"])
                        ?? SummaryText.string(dict["item"]) ?? ""
                    let clean = SummaryText.tidy(text)
                    guard !clean.isEmpty else { continue }
                    actions.append(ActionItem(
                        text: clean,
                        owner: SummaryText.nonEmpty(SummaryText.string(dict["owner"])),
                        whenPhrase: SummaryText.nonEmpty(SummaryText.string(dict["whenPhrase"]))
                    ))
                } else if let s = element as? String {
                    let clean = SummaryText.tidy(s)
                    if !clean.isEmpty { actions.append(ActionItem(text: clean, owner: nil, whenPhrase: nil)) }
                }
                if actions.count >= 30 { break }
            }
        }

        if title.isEmpty && summary.isEmpty && decisions.isEmpty && actions.isEmpty { return nil }
        return MeetingSummary(
            title: SummaryText.truncate(SummaryText.tidy(title), limit: 70),
            summary: SummaryText.tidy(summary),
            decisions: decisions.map { SummaryText.tidy($0) }.filter { !$0.isEmpty },
            actionItems: actions,
            topics: topics.map { SummaryText.tidy($0) }.filter { !$0.isEmpty }
        )
    }

    /// Extração 100% determinística: seleciona frases da própria transcrição.
    /// Nunca inventa conteúdo, só escolhe o que copiar.
    private func deterministicMeetingSummary(_ transcript: String, language: String) -> MeetingSummary {
        let isPT = language == "pt"
        guard !transcript.isEmpty else {
            return MeetingSummary(
                title: isPT ? "Reunião sem conteúdo" : "Empty meeting",
                summary: isPT ? "Nada foi transcrito." : "Nothing was transcribed.",
                decisions: [], actionItems: [], topics: []
            )
        }

        let sentences = SummaryText.sentences(in: transcript)
        let s = settings.settings
        let parser = DateParser(now: Date(), calendar: Calendar.current,
                                defaultHour: s.defaultTimeOfDayHour,
                                defaultMinute: s.defaultTimeOfDayMinute)

        var decisions: [String] = []
        var actions: [ActionItem] = []
        var seenAction = Set<String>()

        for sentence in sentences {
            let folded = SummaryText.fold(sentence)
            if decisions.count < 10, SummaryText.containsAny(folded, SummaryText.decisionMarkers) {
                let clean = SummaryText.truncate(SummaryText.tidy(sentence), limit: 180)
                if !clean.isEmpty && !decisions.contains(clean) { decisions.append(clean) }
                continue
            }
            if actions.count < 20, SummaryText.containsAny(folded, SummaryText.actionMarkers) {
                let clean = SummaryText.truncate(SummaryText.tidy(sentence), limit: 180)
                let key = SummaryText.fold(clean)
                guard !clean.isEmpty, !seenAction.contains(key) else { continue }
                seenAction.insert(key)
                actions.append(ActionItem(
                    text: clean,
                    owner: SummaryText.owner(in: sentence),
                    whenPhrase: parser.parse(sentence)?.matchedText
                ))
            }
        }

        let topics = SummaryText.topics(in: transcript, limit: 5)
        let title: String = {
            if let first = sentences.first {
                let candidate = SummaryText.truncate(SummaryText.tidy(first), limit: 70)
                if candidate.count >= 8 { return candidate }
            }
            let day = Fmt.dayMonth.string(from: Date())
            return isPT ? "Reunião de \(day)" : "Meeting on \(day)"
        }()

        let lead = sentences.prefix(3).map { SummaryText.tidy($0) }.filter { !$0.isEmpty }
        var summary = lead.joined(separator: " ")
        if summary.isEmpty { summary = SummaryText.truncate(SummaryText.tidy(transcript), limit: 400) }
        summary = SummaryText.truncate(summary, limit: 600)
        let tally = isPT
            ? "\n\n\(decisions.count) decisão(ões) e \(actions.count) ação(ões) identificadas automaticamente."
            : "\n\n\(decisions.count) decision(s) and \(actions.count) action item(s) detected automatically."
        summary += tally

        return MeetingSummary(title: title, summary: summary, decisions: decisions,
                              actionItems: actions, topics: topics)
    }

    // MARK: - Resumo diário

    func dailyDigest(notes: [Note], events: [ExternalEvent], for day: Date) async -> String {
        let isPT = L10n.current == "pt"
        let listing = deterministicDigest(notes: notes, events: events, for: day, isPT: isPT)

        guard let client = llm.client(), !listing.items.isEmpty else { return listing.text }

        isWorking = true
        defer { isWorking = false }

        let s = settings.settings
        do {
            let messages = [
                LLMMessage(role: .system, content: Prompts.digestSystem(language: isPT ? "pt" : "en")),
                LLMMessage(role: .user, content: listing.text)
            ]
            let raw = try await client.complete(
                messages: messages,
                model: activeModel(),
                jsonSchema: nil,
                temperature: min(max(s.llmTemperature, 0), 0.5),
                maxTokens: 400,
                timeout: max(20, s.llmTimeoutSeconds)
            )
            let text = SummaryText.stripThink(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 20 else { return listing.text }
            return SummaryText.truncate(text, limit: 600)
        } catch {
            Log.warn("resumo diário via LLM falhou: \(error)", category: "summary")
            return listing.text
        }
    }

    private struct DigestListing {
        var text: String
        var items: [String]
    }

    private func deterministicDigest(notes: [Note], events: [ExternalEvent],
                                     for day: Date, isPT: Bool) -> DigestListing {
        let cal = Calendar.current
        let start = cal.startOfDay(for: day)
        let end = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        let now = Date()

        let active = notes.filter { $0.status == .open || $0.status == .snoozed }

        var timed: [(date: Date, line: String)] = []
        var untimed: [String] = []
        var overdue: [String] = []

        for note in active {
            guard let due = note.dueDate else {
                if note.kind.expectsDate { untimed.append("• \(oneLiner(note))") }
                continue
            }
            if due < start {
                overdue.append("• \(oneLiner(note)) — \(Fmt.relative(due, from: now))")
            } else if due < end {
                if note.isAllDay {
                    untimed.append("• \(oneLiner(note))")
                } else {
                    timed.append((due, "\(Fmt.time.string(from: due)) · \(oneLiner(note))"))
                }
            }
        }

        for event in events where event.start < end && event.start >= start {
            let source = event.calendarName.map { " (\($0))" } ?? ""
            if event.isAllDay {
                untimed.append("• \(event.title)\(source)")
            } else {
                timed.append((event.start, "\(Fmt.time.string(from: event.start)) · \(event.title)\(source)"))
            }
        }

        timed.sort { $0.date < $1.date }
        let timedLines = timed.map(\.line)
        let allItems = timedLines + untimed + overdue

        var lines: [String] = []
        let header = Fmt.weekdayLong.string(from: day)
        lines.append(L10n.t("digest.title") + " — " + header)

        if allItems.isEmpty {
            lines.append(isPT ? "Nada agendado. O dia está livre." : "Nothing scheduled. The day is free.")
            return DigestListing(text: lines.joined(separator: "\n"), items: [])
        }

        let countLine = isPT
            ? "\(allItems.count) item(ns) — \(timedLines.count) com hora marcada."
            : "\(allItems.count) item(s) — \(timedLines.count) with a set time."
        lines.append(countLine)

        if !timedLines.isEmpty {
            lines.append("")
            lines.append(isPT ? "Com hora:" : "Scheduled:")
            lines.append(contentsOf: timedLines)
        }
        if !untimed.isEmpty {
            lines.append("")
            lines.append(isPT ? "Sem hora:" : "No time set:")
            lines.append(contentsOf: untimed)
        }
        if !overdue.isEmpty {
            lines.append("")
            lines.append(isPT ? "Atrasados:" : "Overdue:")
            lines.append(contentsOf: overdue)
        }

        // Conflitos: dois itens com hora a menos de 15 minutos um do outro.
        var conflicts: [String] = []
        for i in 1..<max(timed.count, 1) where timed.count > 1 {
            let gap = timed[i].date.timeIntervalSince(timed[i - 1].date)
            if gap >= 0 && gap < 15 * 60 {
                conflicts.append(isPT
                    ? "• \(timed[i - 1].line) e \(timed[i].line) quase no mesmo horário"
                    : "• \(timed[i - 1].line) and \(timed[i].line) nearly overlap")
            }
        }
        if !conflicts.isEmpty {
            lines.append("")
            lines.append(isPT ? "Atenção:" : "Heads-up:")
            lines.append(contentsOf: conflicts)
        }

        return DigestListing(text: lines.joined(separator: "\n"), items: allItems)
    }

    // MARK: - Linha única

    func oneLiner(_ note: Note) -> String {
        let title = SummaryText.tidy(note.title)
        if !title.isEmpty { return SummaryText.truncate(title, limit: 70) }
        let fallbackSource = note.body.isEmpty ? note.rawTranscript : note.body
        let fallback = SummaryText.tidy(fallbackSource)
        if !fallback.isEmpty { return SummaryText.truncate(fallback, limit: 70) }
        if !note.checklist.isEmpty {
            return SummaryText.truncate(note.checklist.map(\.text).joined(separator: ", "), limit: 70)
        }
        return L10n.t("notification.reminder")
    }

    // MARK: -

    private func activeModel() -> String {
        let s = settings.settings
        switch s.llmBackend {
        case .ollama: return s.ollamaModel
        case .llamaServer: return s.llamaServerModel
        case .none: return ""
        }
    }
}

// MARK: - Utilidades de texto (privadas a este arquivo)

private enum SummaryText {

    static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive],
                  locale: Locale(identifier: "pt_BR"))
    }

    static func containsAny(_ folded: String, _ needles: [String]) -> Bool {
        needles.contains { folded.contains($0) }
    }

    static func tidy(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t\n.,;:-–—•·\"'"))
    }

    static func nonEmpty(_ s: String?) -> String? {
        guard let s else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        if fold(t) == "null" || fold(t) == "none" { return nil }
        return t
    }

    static func string(_ any: Any?) -> String? {
        switch any {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    static func strings(_ any: Any?) -> [String] {
        switch any {
        case let arr as [Any]:
            return arr.compactMap { element -> String? in
                if let s = string(element) { return s }
                if let dict = element as? [String: Any] {
                    for key in ["text", "item", "name", "value"] {
                        if let s = string(dict[key]) { return s }
                    }
                }
                return nil
            }
        case let s as String:
            return s.split(separator: "\n").map(String.init)
        default:
            return []
        }
    }

    static func clip(_ s: String, to limit: Int) -> String {
        s.count <= limit ? s : String(s.prefix(limit))
    }

    static func truncate(_ s: String, limit: Int) -> String {
        guard s.count > limit else { return s }
        let head = String(s.prefix(limit - 1))
        if let space = head.lastIndex(of: " "),
           head.distance(from: head.startIndex, to: space) > limit / 2 {
            return String(head[head.startIndex..<space]).trimmingCharacters(in: .whitespaces) + "…"
        }
        return head.trimmingCharacters(in: .whitespaces) + "…"
    }

    static func stripThink(_ raw: String) -> String {
        guard raw.contains("<think>") else { return raw }
        var out = raw
        while let open = out.range(of: "<think>") {
            if let close = out.range(of: "</think>", range: open.upperBound..<out.endIndex) {
                out.removeSubrange(open.lowerBound..<close.upperBound)
            } else {
                out.removeSubrange(open.lowerBound..<out.endIndex)
            }
        }
        return out
    }

    /// Segmentação simples por pontuação forte. Suficiente para transcrição de
    /// fala, onde o Whisper já pontua razoavelmente.
    static func sentences(in text: String) -> [String] {
        let raw = text.components(separatedBy: CharacterSet(charactersIn: ".!?\n"))
        return raw
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 12 }
    }

    static let decisionMarkers = [
        "decidimos", "ficou decidido", "ficou definido", "definimos", "acordamos",
        "concordamos", "optamos", "escolhemos", "vamos com", "aprovado", "aprovamos",
        "conclusao", "concluimos", "fechado que", "a decisao", "resolvido que",
        "decided", "we agreed", "agreed to", "the decision", "conclusion", "we will go with"
    ]

    static let actionMarkers = [
        "vou ", "vamos ", "voce vai", "ele vai", "ela vai", "fica de", "ficou de",
        "preciso ", "precisamos ", "precisa ", "tem que", "temos que", "tenho que",
        "vai enviar", "vai mandar", "vai preparar", "vai revisar", "vai marcar",
        "enviar ", "mandar ", "preparar ", "revisar ", "marcar ", "agendar ",
        "criar ", "ligar ", "confirmar ", "atualizar ", "providenciar ", "alinhar ",
        "validar ", "testar ", "publicar ", "documentar ", "responder ", "cobrar ",
        "action item", "follow up", "will send", "will prepare", "need to", "needs to",
        "i'll ", "we'll ", "let's ", "should send", "should review"
    ]

    private static let stopWords: Set<String> = [
        "que", "para", "pra", "com", "uma", "uns", "umas", "dos", "das", "nos", "nas",
        "por", "mais", "como", "mas", "isso", "esse", "essa", "aqui", "ali", "entao",
        "porque", "quando", "onde", "quem", "qual", "sobre", "muito", "pouco", "todo",
        "toda", "todos", "todas", "gente", "coisa", "cara", "tipo", "assim", "ate",
        "depois", "antes", "agora", "hoje", "amanha", "ontem", "sim", "nao", "tambem",
        "ser", "estar", "tem", "temos", "tenho", "vai", "vamos", "foi", "era", "esta",
        "eles", "elas", "voce", "voces", "nossa", "nosso", "deu", "fez", "fazer",
        "that", "with", "this", "from", "have", "will", "they", "there", "their",
        "about", "would", "could", "should", "which", "because", "just", "like",
        "were", "been", "what", "when", "then", "them", "than", "into", "over"
    ]

    static func topics(in text: String, limit: Int) -> [String] {
        var counts: [String: Int] = [:]
        var display: [String: String] = [:]
        let words = text.components(separatedBy: CharacterSet.alphanumerics.inverted)
        for word in words {
            let clean = word.trimmingCharacters(in: .whitespaces)
            guard clean.count >= 5 else { continue }
            let key = fold(clean)
            guard !stopWords.contains(key), key.rangeOfCharacter(from: .decimalDigits) == nil else { continue }
            counts[key, default: 0] += 1
            if display[key] == nil { display[key] = clean }
        }
        return counts
            .filter { $0.value >= 2 }
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(limit)
            .compactMap { display[$0.key] }
            .map { $0.lowercased() }
    }

    /// "Marina vai enviar…" → "Marina". Só aceita nome próprio seguido de verbo
    /// de compromisso, para não inventar responsável.
    static func owner(in sentence: String) -> String? {
        let pattern = "\\b(\\p{Lu}[\\p{L}]{2,20})\\s+(vai|fica de|ficou de|vai ficar|assume|will|is going to)\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = sentence as NSString
        guard let match = regex.firstMatch(in: sentence, options: [],
                                           range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        let r = match.range(at: 1)
        guard r.location != NSNotFound else { return nil }
        return ns.substring(with: r)
    }
}
