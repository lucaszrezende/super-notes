import Foundation
import Combine

/// Decide se a fala é uma nova captura ou um comando sobre algo que já existe.
///
/// A heurística por palavras-chave decide sozinha na esmagadora maioria dos
/// casos; a LLM só é chamada quando a heurística fica em cima do muro, porque
/// classificar errado tem custo assimétrico: transformar uma captura em comando
/// perde a nota do usuário. Por isso o padrão, em qualquer dúvida, é `.create`.
@MainActor
final class VoiceCommandRouter: ObservableObject {

    @Published private(set) var lastCommand: VoiceCommand?

    private let llm: LLMService
    private let settings: SettingsStore

    /// Abaixo disso a heurística não confia em si mesma e consulta a LLM.
    private let confidentThreshold: Double = 0.75

    init(llm: LLMService, settings: SettingsStore) {
        self.llm = llm
        self.settings = settings
    }

    // MARK: - Classificação

    func classify(transcript: String, now: Date = Date()) async -> VoiceCommand {
        let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            let empty = VoiceCommand(kind: .create, target: nil, when: .none, confidence: 0)
            lastCommand = empty
            return empty
        }

        let heuristic = heuristicClassify(clean)
        if heuristic.confidence >= confidentThreshold || llm.client() == nil {
            lastCommand = heuristic
            return heuristic
        }

        // Zona cinzenta: pede uma segunda opinião à LLM.
        if let refined = await classifyWithLLM(clean, now: now, fallback: heuristic) {
            lastCommand = refined
            return refined
        }
        lastCommand = heuristic
        return heuristic
    }

    func heuristicClassify(_ transcript: String) -> VoiceCommand {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return VoiceCommand(kind: .create, target: nil, when: .none, confidence: 0)
        }
        let folded = RouterText.fold(text)

        // Um verbo de ditado logo no começo é decisivo: "me lembra de cancelar o
        // plano" é uma captura, não um comando de cancelamento.
        if let dictation = RouterText.earliestMatch(of: RouterText.dictationTriggers, in: folded),
           dictation.location <= 12 {
            return VoiceCommand(kind: .create, target: nil, when: .none, confidence: 0.95)
        }

        var best: (kind: VoiceCommandKind, phrase: String, location: Int)?
        for group in RouterText.triggerGroups {
            guard let hit = RouterText.earliestMatch(of: group.phrases, in: folded) else { continue }
            if group.requiresAll.isEmpty == false,
               !group.requiresAll.contains(where: { folded.contains($0) }) { continue }
            if best == nil || hit.location < (best?.location ?? Int.max) {
                best = (group.kind, hit.phrase, hit.location)
            }
        }

        guard let match = best else {
            return VoiceCommand(kind: .create, target: nil, when: .none, confidence: 0.6)
        }

        // Gatilho no início da frase = comando de verdade. No meio, é ambíguo
        // ("preciso cancelar o plano de saúde") e vale consultar a LLM.
        let atStart = match.location <= 18
        let confidence = atStart ? 0.9 : 0.5

        let s = settings.settings
        let parser = DateParser(now: Date(), calendar: Calendar.current,
                                defaultHour: s.defaultTimeOfDayHour,
                                defaultMinute: s.defaultTimeOfDayMinute)
        let resolved = parser.parse(text)
        let matchedTemporal = resolved?.matchedText

        var when = DateSpec.none
        if let phrase = matchedTemporal?.trimmingCharacters(in: .whitespacesAndNewlines), !phrase.isEmpty {
            when = DateSpec(kind: .phrase, phrase: phrase)
        }

        var target: String?
        if match.kind != .queryAgenda {
            target = RouterText.target(in: text,
                                       afterTrigger: match.phrase,
                                       removingTemporal: matchedTemporal)
        }

        return VoiceCommand(kind: match.kind, target: target, when: when, confidence: confidence)
    }

    // MARK: - Desempate via LLM

    private func classifyWithLLM(_ transcript: String, now: Date, fallback: VoiceCommand) async -> VoiceCommand? {
        guard let client = llm.client() else { return nil }
        let s = settings.settings
        do {
            let system = Prompts.commandSystem(now: now)
            let messages = [
                LLMMessage(role: .system, content: system),
                LLMMessage(role: .user, content: "Fala do usuário: \(transcript)")
            ]
            let raw = try await client.complete(
                messages: messages,
                model: activeModel(),
                jsonSchema: Prompts.commandSchema,
                temperature: 0,
                maxTokens: 300,
                timeout: min(max(8, s.llmTimeoutSeconds), 25)
            )
            guard let objectText = Prompts.extractJSONObject(from: raw),
                  let data = objectText.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                Log.warn("classificação de comando: JSON inválido", category: "command")
                return nil
            }
            return command(from: object, fallback: fallback)
        } catch {
            Log.warn("classificação de comando via LLM falhou: \(error)", category: "command")
            return nil
        }
    }

    private func command(from object: [String: Any], fallback: VoiceCommand) -> VoiceCommand {
        let kind = RouterText.commandKind(from: object["kind"] as? String) ?? .unknown
        let confidence = min(max(RouterText.double(object["confidence"]) ?? 0.6, 0), 1)

        // Comando destrutivo com confiança baixa vira captura: perder uma nota é
        // pior do que ignorar um comando.
        guard kind != .unknown, kind != .create, confidence >= 0.6 else {
            return VoiceCommand(kind: .create, target: nil, when: fallback.when, confidence: max(confidence, 0.5))
        }

        var target = (object["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let t = target, t.isEmpty || RouterText.fold(t) == "null" { target = nil }

        var when = DateSpec.none
        if let dict = object["when"] as? [String: Any] {
            if let phrase = (dict["phrase"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !phrase.isEmpty, RouterText.fold(phrase) != "null" {
                when = DateSpec(kind: .phrase, phrase: phrase)
            }
        }
        if when.isEmpty { when = fallback.when }
        if target == nil { target = fallback.target }

        return VoiceCommand(kind: kind, target: target, when: when, confidence: confidence)
    }

    private func activeModel() -> String {
        let s = settings.settings
        switch s.llmBackend {
        case .ollama: return s.ollamaModel
        case .llamaServer: return s.llamaServerModel
        case .none: return ""
        }
    }
}

// MARK: - Tabelas e utilidades de texto (privadas a este arquivo)

private enum RouterText {

    struct TriggerGroup {
        var kind: VoiceCommandKind
        var phrases: [String]
        /// Termos que precisam aparecer em algum lugar da fala para o gatilho
        /// valer (evita "marca uma reunião" virar "marcar como feito").
        var requiresAll: [String] = []
    }

    static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive],
                  locale: Locale(identifier: "pt_BR"))
    }

    static func double(_ any: Any?) -> Double? {
        switch any {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.replacingOccurrences(of: ",", with: "."))
        default: return nil
        }
    }

    /// Verbos que indicam ditado de conteúdo novo — têm prioridade absoluta.
    static let dictationTriggers: [String] = [
        "me lembra", "me lembre", "me lembrar", "lembra de", "lembrar de", "lembrete de",
        "lembrete para", "lembrete pra", "anota", "anote", "anotar", "toma nota",
        "guarda que", "cria um lembrete", "criar lembrete", "adiciona um lembrete",
        "nova nota", "nova tarefa", "nao esquecer", "nao esquece",
        "remind me", "reminder to", "note that", "note to self", "make a note",
        "add a reminder", "new note", "new task", "don't forget", "dont forget"
    ]

    static let triggerGroups: [TriggerGroup] = [
        TriggerGroup(kind: .queryAgenda, phrases: [
            "o que eu tenho", "o que tenho", "o que que eu tenho", "que eu tenho",
            "o que ta marcado", "o que esta marcado", "o que tem marcado",
            "qual minha agenda", "qual e minha agenda", "qual a minha agenda",
            "como esta minha agenda", "como ta minha agenda", "minha agenda",
            "meus compromissos", "quais meus compromissos", "quais sao meus compromissos",
            "meus lembretes", "quais lembretes", "meus proximos",
            "agenda de hoje", "agenda de amanha", "agenda da semana",
            "what do i have", "what's on my", "whats on my", "what is on my",
            "my agenda", "my schedule", "my day", "show my agenda", "what's scheduled"
        ]),
        TriggerGroup(kind: .complete, phrases: [
            "marca ", "marcar ", "marque ", "da como", "de como"
        ], requiresAll: [
            "como feito", "como concluido", "como concluida", "como pronto", "como pronta",
            "como finalizado", "como finalizada", "como resolvido", "como feita",
            "as done", "as complete", "as completed", "as finished"
        ]),
        TriggerGroup(kind: .complete, phrases: [
            "ja fiz", "ja terminei", "ja concluí", "ja conclui", "conclui o", "conclui a",
            "concluí o", "concluí a", "terminei o", "terminei a", "terminei de",
            "finalizei o", "finalizei a", "fiz o ", "fiz a ", "resolvi o", "resolvi a",
            "i already did", "i finished", "i completed", "i did the", "done with"
        ]),
        TriggerGroup(kind: .snooze, phrases: [
            "adia ", "adiar ", "adie ", "adia o", "adia a", "empurra ", "empurrar ",
            "remarca ", "remarcar ", "reagenda ", "reagendar ", "passa o", "passa a",
            "muda o ", "muda a ", "transfere ", "deixa pra", "deixa para",
            "snooze", "postpone", "push the", "reschedule", "move the", "delay the"
        ]),
        TriggerGroup(kind: .cancel, phrases: [
            "cancela ", "cancelar ", "cancele ", "apaga ", "apagar ", "apague ",
            "remove ", "remover ", "remova ", "deleta ", "deletar ", "delete ",
            "exclui ", "excluir ", "tira o lembrete", "tira a tarefa", "esquece o",
            "cancel the", "cancel my", "delete the", "remove the", "drop the"
        ]),
        TriggerGroup(kind: .search, phrases: [
            "procura ", "procurar ", "procure ", "busca ", "buscar ", "busque ",
            "encontra ", "encontrar ", "acha ", "achar ", "pesquisa ", "pesquisar ",
            "me mostra tudo", "mostra tudo sobre", "o que eu falei sobre",
            "search for", "search ", "find all", "find everything", "look for",
            "show me all", "show everything about"
        ])
    ]

    /// Frase de gatilho que aparece mais cedo no texto já normalizado, com a
    /// posição para medir se ela está no começo da fala.
    static func earliestMatch(of phrases: [String], in folded: String) -> (phrase: String, location: Int)? {
        let ns = folded as NSString
        var best: (phrase: String, location: Int)?
        for phrase in phrases {
            let r = ns.range(of: phrase)
            guard r.location != NSNotFound else { continue }
            if best == nil || r.location < (best?.location ?? Int.max) {
                best = (phrase, r.location)
            }
        }
        return best
    }

    /// Artigos e possessivos: sempre descartáveis no começo do alvo.
    private static let articles: Set<String> = [
        "o", "a", "os", "as", "um", "uma", "uns", "umas",
        "meu", "minha", "meus", "minhas", "esse", "essa", "este", "esta",
        "aquele", "aquela", "the", "my", "that", "this", "all", "about"
    ]

    /// Substantivos genéricos de contêiner. Só somem quando seguidos de genitivo
    /// ("lembrete DO dentista"), senão são conteúdo ("reunião com a Marina").
    private static let containerNouns: Set<String> = [
        "lembrete", "lembretes", "tarefa", "tarefas", "nota", "notas",
        "compromisso", "compromissos", "evento", "eventos", "item", "coisa",
        "reminder", "task", "note", "event"
    ]

    private static let genitives: Set<String> = ["de", "do", "da", "dos", "das", "of"]

    private static let completionTails: [String] = [
        "como feito", "como feita", "como concluido", "como concluida", "como pronto",
        "como pronta", "como finalizado", "como finalizada", "como resolvido",
        "as done", "as complete", "as completed", "as finished"
    ]

    /// Extrai o alvo removendo o gatilho, a expressão temporal e as palavras
    /// funcionais, sobrando só o nome do item ("dentista").
    static func target(in original: String, afterTrigger trigger: String, removingTemporal temporal: String?) -> String? {
        // Localiza o gatilho no texto ORIGINAL (a busca insensível a acento faz
        // o casamento) para não depender do alinhamento com a versão normalizada.
        var working: String
        if let r = original.range(of: trigger, options: [.caseInsensitive, .diacriticInsensitive]) {
            working = String(original[r.upperBound...])
        } else {
            working = original
        }

        if let t = temporal?.trimmingCharacters(in: .whitespacesAndNewlines), t.count >= 2,
           let r = working.range(of: t, options: [.caseInsensitive, .diacriticInsensitive]) {
            working.removeSubrange(r)
        }

        for tail in completionTails {
            if let r = working.range(of: tail, options: [.caseInsensitive, .diacriticInsensitive]) {
                working.removeSubrange(r.lowerBound..<working.endIndex)
                break
            }
        }

        // Preposição que sobrou antes do horário removido ("pra", "para", "até").
        var words = working
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map(String.init)

        while let first = words.first {
            let head = fold(trimEdges(first))
            if head.isEmpty || articles.contains(head) {
                words.removeFirst()
                continue
            }
            if containerNouns.contains(head), words.count >= 2,
               genitives.contains(fold(trimEdges(words[1]))) {
                words.removeFirst(2)
                continue
            }
            break
        }
        let trailing: Set<String> = ["pra", "para", "pro", "ate", "de", "do", "da", "em", "no", "na",
                                     "as", "ao", "to", "for", "at", "on", "in", "by"]
        while let last = words.last,
              trailing.contains(fold(trimEdges(last))) || trimEdges(last).isEmpty {
            words.removeLast()
        }

        let joined = trimEdges(words.joined(separator: " "))
        guard joined.count >= 2, joined.count <= 80 else { return nil }
        return joined
    }

    private static func trimEdges(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n.,;:!?-–—\"'"))
    }

    static func commandKind(from raw: String?) -> VoiceCommandKind? {
        guard let raw else { return nil }
        let key = fold(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        switch key {
        case "create", "criar", "nova", "new": return .create
        case "queryagenda", "query_agenda", "agenda", "query": return .queryAgenda
        case "complete", "completar", "concluir", "done": return .complete
        case "snooze", "adiar", "postpone": return .snooze
        case "cancel", "cancelar", "delete", "apagar": return .cancel
        case "search", "buscar", "procurar", "find": return .search
        case "unknown", "desconhecido": return .unknown
        default: return VoiceCommandKind(rawValue: raw)
        }
    }
}
