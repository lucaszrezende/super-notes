import Foundation

/// Geração de iCalendar (RFC 5545) para exportação e para a pasta sincronizada.
///
/// Rigor deliberado: muitos clientes (Fantastical, Thunderbird, Google) rejeitam
/// arquivos com LF puro, com linhas acima de 75 octetos ou com vírgula não
/// escapada dentro de TEXT. Aqui tudo isso é tratado explicitamente.
enum ICS {

    // MARK: - Constantes

    static let productID = "-//Super Notes//PT//"
    static let lineBreak = "\r\n"
    /// Domínio do UID — estável para o mesmo id de nota entre exportações.
    static let uidDomain = "supernotes.app"

    /// Calendário fixo em UTC: converter para componentes manualmente evita
    /// DateFormatter (não é thread-safe) e qualquer influência de locale.
    private static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return c
    }()

    // MARK: - API pública

    /// Documento VCALENDAR completo com um componente por nota.
    static func vcalendar(for notes: [Note]) -> String {
        var out = render([
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "PRODID:\(productID)",
            "CALSCALE:GREGORIAN",
            "METHOD:PUBLISH"
        ])
        for note in notes {
            out += isTodo(note) ? vtodo(for: note) : vevent(for: note)
        }
        out += render(["END:VCALENDAR"])
        return out
    }

    /// Componente VEVENT isolado (já dobrado e com CRLF).
    static func vevent(for note: Note) -> String { render(eventLines(for: note)) }

    /// Componente VTODO isolado (já dobrado e com CRLF).
    static func vtodo(for note: Note) -> String { render(todoLines(for: note)) }

    /// Notas sem data não podem virar VEVENT (DTSTART é obrigatório), e
    /// tarefas/listas são semanticamente VTODO.
    static func isTodo(_ note: Note) -> Bool {
        if note.dueDate == nil { return true }
        switch note.kind {
        case .task, .list: return true
        case .reminder, .event, .meeting, .note, .idea: return false
        }
    }

    static func uid(for note: Note) -> String { "\(note.id.uuidString)@\(uidDomain)" }

    // MARK: - Componentes

    private static func eventLines(for note: Note) -> [String] {
        let start = note.dueDate ?? note.createdAt
        var lines: [String] = ["BEGIN:VEVENT"]
        lines.append("UID:\(uid(for: note))")
        lines.append("DTSTAMP:\(utcStamp(note.updatedAt))")
        lines.append("CREATED:\(utcStamp(note.createdAt))")
        lines.append("LAST-MODIFIED:\(utcStamp(note.updatedAt))")
        lines.append("SEQUENCE:0")

        if note.isAllDay {
            let cal = Calendar.current
            let dayStart = cal.startOfDay(for: start)
            // Em VALUE=DATE o DTEND é exclusivo: soma-se um dia de calendário
            // (não 86400s — horário de verão tem dias de 23 e 25 horas).
            let lastDay = max(cal.startOfDay(for: note.endDate ?? start), dayStart)
            let exclusiveEnd = cal.date(byAdding: .day, value: 1, to: lastDay) ?? lastDay.addingTimeInterval(86_400)
            lines.append("DTSTART;VALUE=DATE:\(dayStamp(dayStart))")
            lines.append("DTEND;VALUE=DATE:\(dayStamp(exclusiveEnd))")
        } else {
            lines.append("DTSTART:\(utcStamp(start))")
            let end = note.endDate ?? note.effectiveEnd ?? start.addingTimeInterval(3600)
            lines.append("DTEND:\(utcStamp(end > start ? end : start.addingTimeInterval(3600)))")
        }

        lines.append("SUMMARY:\(escapeText(summary(for: note)))")
        if let description = description(for: note) {
            lines.append("DESCRIPTION:\(escapeText(description))")
        }
        if let location = note.location, !location.isEmpty {
            lines.append("LOCATION:\(escapeText(location))")
        }
        if !note.tags.isEmpty {
            lines.append("CATEGORIES:\(categories(note.tags))")
        }
        if note.priority.ekPriority > 0 {
            lines.append("PRIORITY:\(note.priority.ekPriority)")
        }
        lines.append("STATUS:\(eventStatus(note.status))")
        lines.append("TRANSP:\(note.kind == .event || note.kind == .meeting ? "OPAQUE" : "TRANSPARENT")")
        if let rule = note.recurrence?.rrule, !rule.isEmpty {
            lines.append(rule)  // RecurrenceSpec.rrule já vem com o prefixo "RRULE:"
        }
        lines.append(contentsOf: alarmLines(for: note, relatedToEnd: false))
        lines.append("END:VEVENT")
        return lines
    }

    private static func todoLines(for note: Note) -> [String] {
        var lines: [String] = ["BEGIN:VTODO"]
        lines.append("UID:\(uid(for: note))")
        lines.append("DTSTAMP:\(utcStamp(note.updatedAt))")
        lines.append("CREATED:\(utcStamp(note.createdAt))")
        lines.append("LAST-MODIFIED:\(utcStamp(note.updatedAt))")
        lines.append("SEQUENCE:0")

        if let due = note.dueDate {
            if note.isAllDay {
                lines.append("DUE;VALUE=DATE:\(dayStamp(Calendar.current.startOfDay(for: due)))")
            } else {
                lines.append("DUE:\(utcStamp(due))")
            }
        }

        lines.append("SUMMARY:\(escapeText(summary(for: note)))")
        if let description = description(for: note) {
            lines.append("DESCRIPTION:\(escapeText(description))")
        }
        if let location = note.location, !location.isEmpty {
            lines.append("LOCATION:\(escapeText(location))")
        }
        if !note.tags.isEmpty {
            lines.append("CATEGORIES:\(categories(note.tags))")
        }
        if note.priority.ekPriority > 0 {
            lines.append("PRIORITY:\(note.priority.ekPriority)")
        }
        lines.append("STATUS:\(todoStatus(note.status))")
        if note.status == .done {
            lines.append("PERCENT-COMPLETE:100")
            lines.append("COMPLETED:\(utcStamp(note.updatedAt))")
        } else if !note.checklist.isEmpty {
            let done = note.checklist.filter(\.done).count
            lines.append("PERCENT-COMPLETE:\(Int((Double(done) / Double(note.checklist.count)) * 100))")
        }
        if let rule = note.recurrence?.rrule, !rule.isEmpty {
            lines.append(rule)
        }
        // Sem DTSTART num VTODO, o gatilho precisa ser ancorado no DUE.
        if note.dueDate != nil {
            lines.append(contentsOf: alarmLines(for: note, relatedToEnd: true))
        }
        lines.append("END:VTODO")
        return lines
    }

    private static func alarmLines(for note: Note, relatedToEnd: Bool) -> [String] {
        let minutes = Array(Set(note.alarmsMinutesBefore.filter { $0 >= 0 })).sorted()
        guard !minutes.isEmpty else { return [] }
        var lines: [String] = []
        let label = escapeText(summary(for: note))
        for m in minutes {
            lines.append("BEGIN:VALARM")
            lines.append("ACTION:DISPLAY")
            lines.append("DESCRIPTION:\(label)")
            let trigger = "TRIGGER" + (relatedToEnd ? ";RELATED=END" : "")
            lines.append("\(trigger):\(triggerDuration(minutesBefore: m))")
            lines.append("END:VALARM")
        }
        return lines
    }

    /// Duração RFC 5545 negativa. Zero não aceita sinal negativo em todos os
    /// parsers, então vira `PT0S`.
    static func triggerDuration(minutesBefore m: Int) -> String {
        guard m > 0 else { return "PT0S" }
        if m % 10080 == 0 { return "-P\(m / 10080)W" }
        if m % 1440 == 0 { return "-P\(m / 1440)D" }
        if m % 60 == 0 { return "-PT\(m / 60)H" }
        return "-PT\(m)M"
    }

    // MARK: - Texto

    private static func summary(for note: Note) -> String {
        let t = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let transcript = note.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        return transcript.isEmpty ? "Super Notes" : String(transcript.prefix(80))
    }

    private static func description(for note: Note) -> String? {
        var parts: [String] = []
        let body = note.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { parts.append(body) }

        if !note.checklist.isEmpty {
            parts.append(note.checklist.map { "\($0.done ? "[x]" : "[ ]") \($0.text)" }.joined(separator: "\n"))
        }
        if !note.people.isEmpty {
            parts.append("Pessoas: " + note.people.joined(separator: ", "))
        }

        let transcript = note.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        // A transcrição literal é o registro do que foi dito; só é omitida
        // quando é idêntica ao título (aí não acrescenta nada).
        if !transcript.isEmpty,
           transcript.compare(title, options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame {
            parts.append("Transcrição:\n\(transcript)")
        }

        parts.append("— criado por Super Notes")
        let joined = parts.joined(separator: "\n\n")
        return joined.isEmpty ? nil : joined
    }

    private static func categories(_ tags: [String]) -> String {
        // As vírgulas que separam os valores da lista NÃO são escapadas; as que
        // estiverem dentro de cada tag, sim.
        tags.map(escapeText).joined(separator: ",")
    }

    private static func eventStatus(_ status: NoteStatus) -> String {
        switch status {
        case .cancelled: return "CANCELLED"
        case .open, .snoozed, .archived, .done: return "CONFIRMED"
        }
    }

    private static func todoStatus(_ status: NoteStatus) -> String {
        switch status {
        case .done: return "COMPLETED"
        case .cancelled: return "CANCELLED"
        case .open, .snoozed, .archived: return "NEEDS-ACTION"
        }
    }

    // MARK: - Escaping / folding / datas

    /// Escaping de valores TEXT (RFC 5545 §3.3.11). A contrabarra vem primeiro,
    /// senão as barras inseridas depois seriam escapadas de novo.
    static func escapeText(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\\", with: "\\\\")
        s = s.replacingOccurrences(of: "\r\n", with: "\n")
        s = s.replacingOccurrences(of: "\r", with: "\n")
        s = s.replacingOccurrences(of: ";", with: "\\;")
        s = s.replacingOccurrences(of: ",", with: "\\,")
        s = s.replacingOccurrences(of: "\n", with: "\\n")
        return s
    }

    /// Alias curto — mesma semântica de `escapeText`.
    static func escape(_ raw: String) -> String { escapeText(raw) }

    /// Content folding em 75 **octetos** (RFC 5545 §3.1). Conta bytes UTF-8 e
    /// nunca quebra no meio de um caractere multibyte (acento em PT-BR
    /// ocuparia 2 bytes e viraria lixo se cortado).
    static func fold(_ line: String) -> String {
        guard line.utf8.count > 75 else { return line }
        var out = ""
        var current = ""
        var bytes = 0
        var isFirstLine = true
        for character in line {
            let size = String(character).utf8.count
            // Linhas de continuação começam com um espaço, que conta no limite.
            let limit = isFirstLine ? 75 : 74
            if bytes + size > limit {
                out += current + lineBreak + " "
                current = ""
                bytes = 0
                isFirstLine = false
            }
            current.append(character)
            bytes += size
        }
        return out + current
    }

    /// Junta linhas lógicas já prontas, dobrando cada uma e fechando com CRLF.
    static func render(_ lines: [String]) -> String {
        guard !lines.isEmpty else { return "" }
        return lines.map(fold).joined(separator: lineBreak) + lineBreak
    }

    /// `yyyyMMdd'T'HHmmss'Z'` em UTC.
    static func utcStamp(_ date: Date) -> String {
        let c = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02dT%02d%02d%02dZ",
            c.year ?? 1970, c.month ?? 1, c.day ?? 1,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    /// `yyyyMMdd` no fuso local — dias inteiros são conceitos de calendário
    /// local, converter para UTC deslocaria a data.
    static func dayStamp(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d%02d%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }
}

// MARK: - Destino: pasta de arquivos .ics

/// Grava um `.ics` por nota numa pasta escolhida pelo usuário. Serve para quem
/// sincroniza por pasta (iCloud Drive, Dropbox, Syncthing) ou assina a pasta
/// num cliente de calendário — sem rede e sem autenticação.
final class ICSTarget: ReminderTarget, @unchecked Sendable {

    let provider: ProviderID = .ics
    var displayName: String { provider.displayName }

    private let directory: () -> URL
    private let queue = DispatchQueue(label: "com.supernotes.ics", qos: .utility)

    init(directory: @escaping () -> URL) {
        self.directory = directory
    }

    // MARK: Autorização (aqui = pasta válida e gravável)

    func requestAuthorization() async throws {
        _ = try await perform { try self.preparedDirectory() }
    }

    func authorizationState() async -> TargetAuthState {
        await withCheckedContinuation { (cont: CheckedContinuation<TargetAuthState, Never>) in
            queue.async {
                guard let url = self.configuredDirectory() else {
                    cont.resume(returning: .notConfigured); return
                }
                let fm = FileManager.default
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &isDir) {
                    guard isDir.boolValue else { cont.resume(returning: .notConfigured); return }
                    cont.resume(returning: fm.isWritableFile(atPath: url.path) ? .authorized : .denied)
                    return
                }
                // A pasta ainda não existe: será criada na primeira gravação,
                // desde que o diretório-pai aceite escrita. Consultar estado
                // não deve criar pastas no disco do usuário.
                let parent = url.deletingLastPathComponent().path
                cont.resume(returning: fm.isWritableFile(atPath: parent) ? .authorized : .denied)
            }
        }
    }

    // MARK: CRUD

    func create(_ note: Note) async throws -> ExternalRef {
        try await write(note)
    }

    func update(_ note: Note, ref: ExternalRef) async throws -> ExternalRef {
        try await perform { [self] in
            let dir = try preparedDirectory()
            let target = Self.filename(for: note)
            // Arquivo com nome antigo (ou renomeado à mão) some silenciosamente
            // se não for removido — evita item duplicado no cliente que assina.
            let previous = Self.sanitized(ref.identifier)
            if let previous, previous != target {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(previous))
            }
            return try writeFile(note, in: dir)
        }
    }

    func delete(ref: ExternalRef) async throws {
        try await perform { [self] in
            guard let dir = configuredDirectory(), let name = Self.sanitized(ref.identifier) else { return }
            let url = dir.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { return }  // apagar é idempotente
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                throw AppError.providerFailed(.ics, error.localizedDescription)
            }
        }
    }

    /// Uma pasta de saída não é fonte de agenda: nada a ler de volta.
    func fetchUpcoming(from: Date, to: Date) async throws -> [ExternalEvent] { [] }

    // MARK: Internos

    private func write(_ note: Note) async throws -> ExternalRef {
        try await perform { [self] in
            let dir = try preparedDirectory()
            return try writeFile(note, in: dir)
        }
    }

    private func writeFile(_ note: Note, in dir: URL) throws -> ExternalRef {
        let name = Self.filename(for: note)
        let url = dir.appendingPathComponent(name)
        let content = ICS.vcalendar(for: [note])
        guard let data = content.data(using: .utf8) else {
            throw AppError.providerFailed(.ics, "não foi possível codificar o arquivo em UTF-8")
        }
        do {
            // Escrita atômica: clientes que observam a pasta não veem arquivo
            // pela metade.
            try Paths.writeAtomically(data, to: url)
        } catch {
            Log.error(error, context: "gravando \(name)", category: "ics")
            throw AppError.providerFailed(.ics, error.localizedDescription)
        }
        return ExternalRef(
            provider: .ics,
            identifier: name,
            url: url.absoluteString,
            syncedAt: Date(),
            contentHash: note.syncHash
        )
    }

    private static func filename(for note: Note) -> String {
        "supernotes-\(note.id.uuidString).ics"
    }

    /// Só aceita um nome de arquivo simples: impede que um identificador
    /// corrompido no JSON aponte para fora da pasta configurada.
    private static func sanitized(_ identifier: String) -> String? {
        let name = (identifier as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix(".") else { return nil }
        return name
    }

    private func configuredDirectory() -> URL? {
        let url = directory()
        let path = url.path
        guard url.isFileURL, !path.isEmpty, path != "/" else { return nil }
        return url.standardizedFileURL
    }

    private func preparedDirectory() throws -> URL {
        guard let url = configuredDirectory() else { throw AppError.providerNotConfigured(.ics) }
        try ensureDirectory(url)
        return url
    }

    private func ensureDirectory(_ url: URL) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw AppError.providerFailed(.ics, "o caminho configurado não é uma pasta")
            }
            return
        }
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            Log.error(error, context: "criando pasta .ics", category: "ics")
            throw AppError.providerFailed(.ics, error.localizedDescription)
        }
    }

    private func perform<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            queue.async {
                do { cont.resume(returning: try body()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }
}
