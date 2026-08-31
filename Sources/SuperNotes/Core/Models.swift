import Foundation

// MARK: - Enumerations

enum CaptureKind: String, Codable, CaseIterable, Hashable, Sendable {
    case reminder   // lembrete simples com hora
    case task       // tarefa (vai para Lembretes/Reminders)
    case event      // compromisso com duração (vai para o calendário)
    case note       // anotação sem data
    case idea       // ideia / brainstorm
    case list       // lista de itens (compras, checklist)
    case meeting    // transcrição longa de reunião

    var symbolName: String {
        switch self {
        case .reminder: return "bell.fill"
        case .task: return "checkmark.circle"
        case .event: return "calendar"
        case .note: return "note.text"
        case .idea: return "lightbulb"
        case .list: return "checklist"
        case .meeting: return "person.2.wave.2"
        }
    }

    /// Tipos que naturalmente pedem uma data/hora.
    var expectsDate: Bool {
        switch self {
        case .reminder, .task, .event, .meeting: return true
        case .note, .idea, .list: return false
        }
    }
}

enum Priority: String, Codable, CaseIterable, Hashable, Sendable {
    case none, low, normal, high, urgent

    /// Mapeamento para EKReminder.priority (0 = nenhuma, 1 = alta ... 9 = baixa)
    var ekPriority: Int {
        switch self {
        case .none: return 0
        case .urgent: return 1
        case .high: return 3
        case .normal: return 5
        case .low: return 9
        }
    }
}

enum NoteStatus: String, Codable, CaseIterable, Hashable, Sendable {
    case open, done, snoozed, archived, cancelled
}

enum RelativeUnit: String, Codable, Hashable, Sendable {
    case minute, hour, day, week, month, year
}

enum DateSpecKind: String, Codable, Hashable, Sendable {
    case none       // sem data
    case absolute   // data e/ou hora explícitas
    case relative   // "daqui a N unidades"
    case phrase     // frase natural, resolvida pelo DateParser
}

enum RecurrenceFrequency: String, Codable, CaseIterable, Hashable, Sendable {
    case daily, weekly, monthly, yearly
}

enum ProviderID: String, Codable, CaseIterable, Hashable, Sendable {
    case appleCalendar   = "apple.calendar"
    case appleReminders  = "apple.reminders"
    case googleCalendar  = "google.calendar"
    case ics             = "ics.file"
    case webhook         = "webhook"

    var displayName: String {
        switch self {
        case .appleCalendar: return "Apple Calendar"
        case .appleReminders: return "Apple Reminders"
        case .googleCalendar: return "Google Calendar"
        case .ics: return "Arquivo .ics"
        case .webhook: return "Webhook"
        }
    }
}

// MARK: - Date specification
//
// IMPORTANTE: a LLM NUNCA calcula datas. Ela devolve `DateSpec` descritivo
// (absoluto parcial, relativo, ou a frase crua) e o `DateParser` determinístico
// resolve para um `Date` real usando a data/hora corrente. Isso elimina a maior
// fonte de erro em extração de lembretes por LLM.

struct DateSpec: Codable, Hashable, Sendable {
    var kind: DateSpecKind = .none
    /// "YYYY-MM-DD" quando `kind == .absolute`
    var date: String?
    /// "HH:mm" (24h) quando `kind == .absolute`
    var time: String?
    /// quantidade quando `kind == .relative`
    var amount: Int?
    /// unidade quando `kind == .relative`
    var unit: RelativeUnit?
    /// frase natural crua ("amanhã às 15h", "próxima terça de manhã")
    var phrase: String?

    static let none = DateSpec(kind: .none)

    var isEmpty: Bool {
        switch kind {
        case .none: return true
        case .absolute: return (date == nil && time == nil)
        case .relative: return (amount == nil || unit == nil)
        case .phrase: return (phrase?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
    }
}

struct RecurrenceSpec: Codable, Hashable, Sendable {
    var frequency: RecurrenceFrequency = .weekly
    var interval: Int = 1
    /// 1 = domingo ... 7 = sábado (convenção do `Calendar` da Apple)
    var weekdays: [Int] = []
    var dayOfMonth: Int?
    var monthOfYear: Int?
    /// Número de ocorrências (mutuamente exclusivo com `untilDate`)
    var count: Int?
    /// "YYYY-MM-DD"
    var untilDate: String?

    /// Representação RRULE (RFC 5545) usada por Google Calendar e ICS.
    var rrule: String {
        var parts: [String] = ["FREQ=\(frequency.rawValue.uppercased())"]
        if interval > 1 { parts.append("INTERVAL=\(interval)") }
        if !weekdays.isEmpty {
            let names = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]
            let days = weekdays.compactMap { (1...7).contains($0) ? names[$0 - 1] : nil }
            if !days.isEmpty { parts.append("BYDAY=\(days.joined(separator: ","))") }
        }
        if let d = dayOfMonth { parts.append("BYMONTHDAY=\(d)") }
        if let m = monthOfYear { parts.append("BYMONTH=\(m)") }
        if let c = count { parts.append("COUNT=\(c)") }
        else if let u = untilDate?.replacingOccurrences(of: "-", with: "") { parts.append("UNTIL=\(u)T235959Z") }
        return "RRULE:" + parts.joined(separator: ";")
    }
}

// MARK: - External references

struct ExternalRef: Codable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var provider: ProviderID
    /// Identificador no sistema externo (EKEvent.eventIdentifier, Google event id, etc.)
    var identifier: String
    /// URL para abrir o item no app externo, quando existir
    var url: String?
    var syncedAt: Date = Date()
    /// Hash do conteúdo enviado, para detectar necessidade de update
    var contentHash: String?
}

struct ExternalEvent: Identifiable, Hashable, Sendable {
    var id: String
    var provider: ProviderID
    var title: String
    var start: Date
    var end: Date?
    var isAllDay: Bool
    var location: String?
    var calendarName: String?
    var url: String?
}

// MARK: - Checklist

struct ChecklistItem: Codable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var text: String
    var done: Bool = false
}

// MARK: - Attachment (áudio original)

struct AudioAttachment: Codable, Hashable, Sendable {
    /// Nome do arquivo dentro de ~/Library/Application Support/SuperNotes/audio/
    var filename: String
    var duration: TimeInterval
    var createdAt: Date
    var byteSize: Int64
}

// MARK: - Note (entidade central)

struct Note: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    var kind: CaptureKind = .reminder
    var title: String = ""
    var body: String = ""

    /// Transcrição literal do que foi falado (nunca é alterada pela LLM)
    var rawTranscript: String = ""
    /// Código ISO da língua detectada pelo Whisper ("pt", "en", ...)
    var language: String?

    var dueDate: Date?
    var endDate: Date?
    var isAllDay: Bool = false
    var recurrence: RecurrenceSpec?
    /// Alarmes em minutos ANTES de `dueDate` (ex.: [0, 15] = na hora e 15min antes)
    var alarmsMinutesBefore: [Int] = []

    var tags: [String] = []
    var people: [String] = []
    var location: String?
    var priority: Priority = .normal
    var status: NoteStatus = .open
    var checklist: [ChecklistItem] = []

    var audio: AudioAttachment?
    var externalRefs: [ExternalRef] = []

    /// Confiança combinada (transcrição × extração). 0...1
    var confidence: Double = 1.0
    /// true quando faltou informação (ex.: data) e o usuário deve revisar
    var needsReview: Bool = false
    /// Campos que a LLM marcou como ausentes ("date", "time", "title"...)
    var missingFields: [String] = []

    var snoozedUntil: Date?
    /// Vetor de embedding para busca semântica (preenchido pelo SemanticIndex)
    var embedding: [Float]?

    // MARK: Derived

    var isScheduled: Bool { dueDate != nil }

    var effectiveEnd: Date? {
        if let endDate { return endDate }
        guard let dueDate else { return nil }
        return kind == .event || kind == .meeting ? dueDate.addingTimeInterval(3600) : nil
    }

    var searchableText: String {
        [title, body, rawTranscript, tags.joined(separator: " "), people.joined(separator: " "), location ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    func ref(for provider: ProviderID) -> ExternalRef? {
        externalRefs.first { $0.provider == provider }
    }

    mutating func setRef(_ ref: ExternalRef) {
        externalRefs.removeAll { $0.provider == ref.provider }
        externalRefs.append(ref)
    }

    /// Hash estável do conteúdo relevante para sincronização externa.
    var syncHash: String {
        let s = [
            title, body, location ?? "",
            dueDate.map { String(Int($0.timeIntervalSince1970)) } ?? "",
            endDate.map { String(Int($0.timeIntervalSince1970)) } ?? "",
            String(isAllDay), recurrence?.rrule ?? "",
            alarmsMinutesBefore.map(String.init).joined(separator: ","),
            status.rawValue
        ].joined(separator: "|")
        return String(format: "%08x", s.hashValue & 0xFFFFFFFF)
    }
}

// MARK: - Extração da LLM

/// Resultado bruto da extração feita pela LLM local. Só descreve; não resolve datas.
struct ExtractedIntent: Codable, Hashable, Sendable {
    var kind: CaptureKind = .reminder
    var title: String = ""
    var details: String = ""
    var when: DateSpec = .none
    var durationMinutes: Int?
    var allDay: Bool = false
    var recurrence: RecurrenceSpec?
    var alarmsMinutesBefore: [Int] = []
    var tags: [String] = []
    var people: [String] = []
    var location: String?
    var priority: Priority = .normal
    var checklist: [String] = []
    /// Campos que a LLM não conseguiu determinar ("date", "time", ...)
    var missing: [String] = []
    /// Confiança auto-reportada 0...1
    var confidence: Double = 0.8

    static let empty = ExtractedIntent()
}

// MARK: - Comandos de voz

enum VoiceCommandKind: String, Codable, Hashable, Sendable {
    case create          // criar lembrete/nota (padrão)
    case queryAgenda     // "o que eu tenho amanhã?"
    case complete        // "marca o dentista como feito"
    case snooze          // "adia o dentista pra amanhã"
    case cancel          // "cancela o lembrete do dentista"
    case search          // "procura tudo sobre o projeto X"
    case unknown
}

struct VoiceCommand: Codable, Hashable, Sendable {
    var kind: VoiceCommandKind = .create
    /// Alvo textual quando aplicável ("dentista", "reunião com João")
    var target: String?
    /// Janela temporal para queryAgenda / novo horário para snooze
    var when: DateSpec = .none
    var confidence: Double = 0.5
}

// MARK: - Transcrição

struct TranscriptSegment: Codable, Hashable, Sendable {
    var start: TimeInterval
    var end: TimeInterval
    var text: String
}

struct TranscriptionResult: Codable, Hashable, Sendable {
    var text: String
    var language: String?
    var segments: [TranscriptSegment] = []
    var audioDuration: TimeInterval = 0
    var engineID: String = ""
    var modelID: String = ""
    var elapsed: TimeInterval = 0
    /// Confiança estimada 0...1
    var confidence: Double = 1.0
}

// MARK: - Catálogos de modelo

struct WhisperModelInfo: Identifiable, Hashable, Sendable {
    var id: String              // "large-v3-turbo"
    var displayName: String     // "Whisper large-v3 turbo"
    var filename: String        // "ggml-large-v3-turbo.bin"
    var approxBytes: Int64
    var url: URL
    var sha256: String?
    var notes: String           // trade-off resumido para a UI
    var recommended: Bool = false
}

struct LLMModelInfo: Identifiable, Hashable, Sendable {
    var id: String              // tag do Ollama, ex.: "qwen3:4b"
    var displayName: String
    var approxBytes: Int64
    var contextTokens: Int
    var notes: String
    var multilingualQuality: Int   // 1...5, foco em PT-BR
    var speed: Int                 // 1...5
    var recommended: Bool = false
}
