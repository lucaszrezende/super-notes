import Foundation
import Combine

// MARK: - Utilitários de texto compartilhados

/// Normalização/tokenização usadas pela busca textual, pelo `bestMatch` e pelo
/// `SemanticIndex`. Ficam aqui porque a busca lexical é parte do armazenamento:
/// evita duplicar as mesmas regras de acento/stopword em dois arquivos.
enum NoteText {

    /// Dobra acentos, caixa e largura. Locale pt_BR porque o app é PT-first.
    static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                  locale: Locale(identifier: "pt_BR"))
    }

    /// Quebra em tokens alfanuméricos já dobrados. Descarta tokens de 1 caractere
    /// (preposições soltas e ruído de transcrição).
    static func tokens(_ s: String) -> [String] {
        var out: [String] = []
        var current = ""
        for scalar in fold(s).unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                if current.count > 1 { out.append(current) }
                current = ""
            }
        }
        if current.count > 1 { out.append(current) }
        return out
    }

    /// Tokens sem stopwords — o que realmente carrega significado.
    static func contentTokens(_ s: String) -> [String] {
        tokens(s).filter { !stopwords.contains($0) }
    }

    /// Stopwords PT + EN + palavras de comando que aparecem em ditados
    /// ("lembrete do dentista" → o alvo é "dentista").
    static let stopwords: Set<String> = [
        // português
        "a", "as", "ao", "aos", "com", "como", "da", "das", "de", "dele", "dela", "do", "dos",
        "e", "em", "essa", "esse", "esta", "este", "eu", "foi", "isso", "isto", "ja", "la",
        "mais", "mas", "me", "meu", "minha", "meus", "minhas", "na", "nas", "no", "nos", "num",
        "numa", "o", "os", "ou", "para", "pela", "pelo", "por", "pra", "pro", "que", "qual",
        "quando", "se", "sem", "ser", "seu", "sua", "tem", "um", "uma", "uns", "umas", "ate",
        "sobre", "muito", "todo", "toda", "todos", "todas", "aquele", "aquela", "nao", "sim",
        // ruído de comando de voz
        "lembrete", "lembrar", "nota", "anotacao", "compromisso", "tarefa", "evento", "coisa",
        "reminder", "note", "task", "event", "thing",
        // inglês
        "an", "and", "are", "at", "be", "but", "by", "for", "from", "has", "have", "he", "her",
        "his", "how", "i", "if", "in", "is", "it", "its", "my", "of", "on", "or", "our", "she",
        "that", "the", "their", "them", "there", "they", "this", "to", "was", "we", "were",
        "what", "when", "where", "which", "who", "will", "with", "you", "your", "not", "yes"
    ]

    /// Trigramas de caractere com padding — tolera erro de transcrição
    /// ("dentista" vs "dentísta") melhor que comparação de palavras inteiras.
    static func trigrams(_ s: String) -> Set<String> {
        let normalized = fold(s)
            .replacingOccurrences(of: "[^a-z0-9]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !normalized.isEmpty else { return [] }
        let padded = Array("  " + normalized + "  ")
        guard padded.count >= 3 else { return [] }
        var set = Set<String>()
        set.reserveCapacity(padded.count)
        for i in 0...(padded.count - 3) {
            set.insert(String(padded[i..<(i + 3)]))
        }
        return set
    }

    /// Hash estável entre execuções (FNV-1a 64). `String.hashValue` é semeado por
    /// processo e não serve para cache em disco.
    static func stableHash(_ s: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in Array(s.utf8) {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}

// MARK: - Formato de arquivo

/// Envelope versionado usado tanto pelo arquivo vivo (`Paths.notesFile`) quanto
/// pelos backups e pelas exportações JSON. A decodificação aceita também um
/// array cru de notas, e é tolerante a elementos individuais quebrados.
enum NotesArchive {
    static let currentVersion = 1

    struct Decoded: Sendable {
        var notes: [Note]
        /// Quantas entradas do arquivo não puderam ser decodificadas.
        var skipped: Int
    }

    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        // Aceita ISO8601 com e sem fração de segundo, e timestamp numérico —
        // arquivos exportados por outras ferramentas não quebram o import.
        d.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let raw = try? container.decode(String.self) {
                if let date = isoFractional.date(from: raw) { return date }
                if let date = isoPlain.date(from: raw) { return date }
                if let seconds = Double(raw) { return Date(timeIntervalSince1970: seconds) }
            }
            if let seconds = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: seconds)
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Data inválida")
        }
        return d
    }

    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Elemento tolerante: uma nota corrompida vira `nil` em vez de derrubar o
    /// arquivo inteiro.
    private struct LossyNote: Decodable {
        let note: Note?
        init(from decoder: Decoder) throws {
            note = try? Note(from: decoder)
        }
    }

    private struct Envelope: Decodable {
        let notes: [LossyNote]
    }

    static func encode(_ notes: [Note]) throws -> Data {
        var root: [String: Any] = [:]
        // Monta o envelope manualmente para não precisar de um tipo Encodable
        // extra só por causa dos metadados.
        let notesData = try encoder().encode(notes)
        guard let notesJSON = try JSONSerialization.jsonObject(with: notesData) as? [Any] else {
            throw AppError.downloadFailed("Falha ao serializar notas.")
        }
        root["version"] = currentVersion
        root["savedAt"] = isoPlain.string(from: Date())
        root["appVersion"] = AppInfo.version
        root["notes"] = notesJSON
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    static func decode(_ data: Data) throws -> Decoded {
        let dec = decoder()
        if let envelope = try? dec.decode(Envelope.self, from: data) {
            let notes = envelope.notes.compactMap(\.note)
            return Decoded(notes: notes, skipped: envelope.notes.count - notes.count)
        }
        let list = try dec.decode([LossyNote].self, from: data)
        let notes = list.compactMap(\.note)
        return Decoded(notes: notes, skipped: list.count - notes.count)
    }
}

// MARK: - Camada de disco

/// Toda a E/S do NoteStore vive fora da classe `@MainActor` para poder rodar em
/// background sem discussão de isolamento.
fileprivate enum NoteDisk {

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        return f
    }()

    static let backupPrefix = "notes-backup-"

    /// Último backup feito nesta execução — evita gerar um backup a cada
    /// tecla digitada; com retenção 10 isso cobriria só alguns minutos.
    private static let lastBackupAt = Locked<Date?>(nil)
    private static let minimumBackupInterval: TimeInterval = 900 // 15 min

    struct LoadResult: Sendable {
        var notes: [Note] = []
        var recoveredFromBackup: Bool = false
        var skipped: Int = 0
    }

    /// Lê as preferências direto do arquivo: o NoteStore é construído sem
    /// SettingsStore (assinatura do contrato), então não há injeção possível.
    private static func currentSettings() -> Settings {
        guard let data = try? Data(contentsOf: Paths.settingsFile),
              let decoded = try? JSONDecoder().decode(Settings.self, from: data) else {
            return Settings()
        }
        return decoded
    }

    static func load() -> LoadResult {
        let url = Paths.notesFile
        guard FileManager.default.fileExists(atPath: url.path) else { return LoadResult() }
        do {
            let data = try Data(contentsOf: url)
            if data.isEmpty { return LoadResult() }
            let decoded = try NotesArchive.decode(data)
            if decoded.skipped > 0 {
                Log.warn("\(decoded.skipped) nota(s) ilegíveis foram ignoradas", category: "store")
            }
            return LoadResult(notes: decoded.notes, recoveredFromBackup: false, skipped: decoded.skipped)
        } catch {
            Log.error(error, context: "notes.json ilegível", category: "store")
            quarantineCorruptedFile()
            return recoverFromBackups()
        }
    }

    /// Nunca apaga o arquivo problemático: move para o lado para o usuário poder
    /// recuperar manualmente (ou mandar num relatório de bug).
    private static func quarantineCorruptedFile() {
        let fm = FileManager.default
        let src = Paths.notesFile
        guard fm.fileExists(atPath: src.path) else { return }
        let dst = Paths.support.appendingPathComponent("notes.corrupted-\(stamp.string(from: Date())).json")
        do {
            try fm.moveItem(at: src, to: dst)
            Log.warn("notes.json corrompido movido para \(dst.lastPathComponent)", category: "store")
        } catch {
            Log.error(error, context: "isolando notes.json corrompido", category: "store")
        }
    }

    private static func recoverFromBackups() -> LoadResult {
        for backup in listBackups() {
            guard let data = try? Data(contentsOf: backup),
                  let decoded = try? NotesArchive.decode(data), !decoded.notes.isEmpty else { continue }
            Log.info("recuperado de backup \(backup.lastPathComponent): \(decoded.notes.count) notas", category: "store")
            return LoadResult(notes: decoded.notes, recoveredFromBackup: true, skipped: decoded.skipped)
        }
        Log.warn("nenhum backup utilizável — começando vazio", category: "store")
        return LoadResult()
    }

    /// Backups mais recentes primeiro (o nome carrega o timestamp ordenável).
    static func listBackups() -> [URL] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: Paths.backups,
                                                 includingPropertiesForKeys: [.contentModificationDateKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if da == db { return a.lastPathComponent > b.lastPathComponent }
                return da > db
            }
    }

    @discardableResult
    static func makeBackupOfCurrentFile(force: Bool) -> URL? {
        let settings = currentSettings()
        guard settings.autoBackupEnabled || force else { return nil }
        let fm = FileManager.default
        let src = Paths.notesFile
        guard fm.fileExists(atPath: src.path) else { return nil }

        if !force {
            let last = lastBackupAt.get()
            if let last, Date().timeIntervalSince(last) < minimumBackupInterval { return nil }
        }

        let dst = Paths.backups.appendingPathComponent("\(backupPrefix)\(stamp.string(from: Date())).json")
        guard !fm.fileExists(atPath: dst.path) else { return dst }
        do {
            try fm.copyItem(at: src, to: dst)
            lastBackupAt.set(Date())
            prune(retention: settings.backupRetentionCount)
            return dst
        } catch {
            Log.error(error, context: "criando backup", category: "store")
            return nil
        }
    }

    /// Escreve um snapshot arbitrário como backup (usado pelo Exporter).
    static func writeBackup(_ notes: [Note]) throws -> URL {
        let dst = Paths.backups.appendingPathComponent("\(backupPrefix)\(stamp.string(from: Date())).json")
        try Paths.writeAtomically(try NotesArchive.encode(notes), to: dst)
        lastBackupAt.set(Date())
        prune(retention: currentSettings().backupRetentionCount)
        return dst
    }

    static func prune(retention: Int) {
        let keep = max(1, retention)
        let backups = listBackups().filter { $0.lastPathComponent.hasPrefix(backupPrefix) }
        guard backups.count > keep else { return }
        for url in backups.dropFirst(keep) {
            do { try FileManager.default.removeItem(at: url) }
            catch { Log.error(error, context: "removendo backup antigo", category: "store") }
        }
    }

    static func persist(_ notes: [Note]) {
        do {
            let data = try NotesArchive.encode(notes)
            makeBackupOfCurrentFile(force: false)
            try Paths.writeAtomically(data, to: Paths.notesFile)
        } catch {
            Log.error(error, context: "salvando notas", category: "store")
        }
    }
}

// MARK: - Estatísticas

struct NoteStats: Hashable {
    var total: Int = 0
    var open: Int = 0
    var done: Int = 0
    var overdue: Int = 0
    var thisWeek: Int = 0
    var completionRate: Double = 0
    var byKind: [CaptureKind: Int] = [:]
}

// MARK: - NoteStore

/// Fonte de verdade das notas. Mantém tudo em memória (a coleção é pequena por
/// natureza) e persiste em JSON com debounce + escrita atômica + backup rotativo.
@MainActor
final class NoteStore: ObservableObject {

    @Published private(set) var notes: [Note] = []

    private var saveTask: Task<Void, Never>?
    private let debounce: TimeInterval = 0.3

    init() {}

    // MARK: Ciclo de vida

    func load() async {
        let result = await Task.detached(priority: .userInitiated) { NoteDisk.load() }.value
        notes = result.notes
        if result.recoveredFromBackup {
            // O arquivo vivo foi posto em quarentena; regrava já para que a
            // próxima abertura não dependa de novo do backup.
            saveNow()
        }
        Log.info("notas carregadas: \(notes.count)", category: "store")
    }

    /// Agenda a gravação (debounce de 300 ms). Retorna imediatamente: quem chama
    /// não deve ficar preso esperando disco.
    func save() async {
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.debounce ?? 0.3) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            let snapshot = self.notes
            await Task.detached(priority: .utility) { NoteDisk.persist(snapshot) }.value
        }
    }

    /// Gravação síncrona, para o encerramento do app (`applicationWillTerminate`),
    /// onde não há tempo de esperar uma task assíncrona.
    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        NoteDisk.persist(notes)
    }

    // MARK: Mutação

    @discardableResult
    func add(_ note: Note) -> Note {
        var incoming = note
        incoming.updatedAt = Date()
        if let idx = notes.firstIndex(where: { $0.id == incoming.id }) {
            notes[idx] = incoming
        } else {
            notes.append(incoming)
        }
        scheduleSave()
        return incoming
    }

    func update(_ note: Note) {
        guard let idx = notes.firstIndex(where: { $0.id == note.id }) else {
            // Update em nota inexistente é tratado como inserção: não faz sentido
            // descartar silenciosamente o trabalho do usuário.
            add(note)
            return
        }
        var updated = note
        updated.updatedAt = Date()
        notes[idx] = updated
        scheduleSave()
    }

    func delete(id: UUID) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        notes.remove(at: idx)
        scheduleSave()
    }

    func note(id: UUID) -> Note? {
        notes.first { $0.id == id }
    }

    func setStatus(_ status: NoteStatus, for id: UUID) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[idx].status = status
        notes[idx].updatedAt = Date()
        if status != .snoozed { notes[idx].snoozedUntil = nil }
        scheduleSave()
    }

    func snooze(id: UUID, until: Date) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[idx].status = .snoozed
        notes[idx].snoozedUntil = until
        // Empurra também a data alvo: é ela que alimenta agenda, notificações e
        // sincronização. Sem isso o item continuaria aparecendo como atrasado.
        if notes[idx].dueDate != nil {
            let duration = notes[idx].endDate.map { $0.timeIntervalSince(notes[idx].dueDate ?? $0) }
            notes[idx].dueDate = until
            if let duration, duration > 0 { notes[idx].endDate = until.addingTimeInterval(duration) }
        }
        notes[idx].updatedAt = Date()
        scheduleSave()
    }

    // MARK: Consultas

    func inbox() -> [Note] {
        notes.filter { $0.status == .open || $0.status == .snoozed }
            .sorted(by: Self.dueThenCreated)
    }

    func scheduled(from: Date, to: Date) -> [Note] {
        notes.filter { note in
            guard let due = note.dueDate else { return false }
            guard note.status != .cancelled && note.status != .archived else { return false }
            return due >= from && due < to
        }
        .sorted { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }
    }

    func overdue(now: Date = Date()) -> [Note] {
        notes.filter { note in
            guard note.status == .open, let due = note.dueDate else { return false }
            return due < now
        }
        .sorted { ($0.dueDate ?? .distantPast) < ($1.dueDate ?? .distantPast) }
    }

    func today(now: Date = Date()) -> [Note] {
        let cal = Calendar.current
        let start = cal.startOfDay(for: now)
        guard let end = cal.date(byAdding: .day, value: 1, to: start) else { return [] }
        return scheduled(from: start, to: end)
    }

    func byKind(_ kind: CaptureKind) -> [Note] {
        notes.filter { $0.kind == kind }.sorted(by: Self.dueThenCreated)
    }

    /// Busca textual simples: todos os termos precisam aparecer (acento/caixa
    /// insensível). A busca semântica fica no `SemanticIndex`.
    func search(_ query: String) -> [Note] {
        let terms = NoteText.tokens(query)
        guard !terms.isEmpty else { return [] }
        var scored: [(Note, Double)] = []
        for note in notes {
            let haystack = NoteText.fold(note.searchableText)
            var score = 0.0
            var matchedAll = true
            for term in terms {
                if haystack.contains(term) {
                    score += 1
                    // Casamento no título vale mais que no corpo/transcrição.
                    if NoteText.fold(note.title).contains(term) { score += 1.5 }
                } else {
                    matchedAll = false
                    break
                }
            }
            guard matchedAll else { continue }
            if note.status == .open { score += 0.5 }
            scored.append((note, score))
        }
        return scored
            .sorted { a, b in
                if a.1 != b.1 { return a.1 > b.1 }
                return a.0.updatedAt > b.0.updatedAt
            }
            .map(\.0)
    }

    func allTags() -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for note in notes {
            for tag in note.tags {
                let key = NoteText.fold(tag)
                guard !key.isEmpty, !seen.contains(key) else { continue }
                seen.insert(key)
                out.append(tag)
            }
        }
        return out.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Calcula tudo numa passada só — a UI chama isso a cada redraw da barra
    /// lateral, então não vale iterar sete vezes.
    func stats() -> NoteStats {
        var s = NoteStats()
        let now = Date()
        let cal = Calendar.current
        let week = cal.dateInterval(of: .weekOfYear, for: now)
        s.total = notes.count
        for note in notes {
            s.byKind[note.kind, default: 0] += 1
            switch note.status {
            case .open, .snoozed: s.open += 1
            case .done: s.done += 1
            case .archived, .cancelled: break
            }
            if let due = note.dueDate {
                if note.status == .open && due < now { s.overdue += 1 }
                if let week, week.contains(due), note.status != .cancelled, note.status != .archived {
                    s.thisWeek += 1
                }
            }
        }
        let closed = s.done
        let considered = s.done + s.open
        s.completionRate = considered > 0 ? Double(closed) / Double(considered) : 0
        return s
    }

    // MARK: Casamento por voz

    /// Encontra a nota que melhor casa com um alvo falado ("o dentista").
    /// Combina trigramas (tolerante a erro de transcrição), casamento de palavras
    /// e recência. Devolve `nil` quando nada casa bem — é melhor perguntar do que
    /// marcar a nota errada como concluída.
    func bestMatch(for target: String, among: [Note]? = nil) -> Note? {
        let pool = among ?? notes
        let cleaned = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !pool.isEmpty else { return nil }

        let targetTokens = NoteText.contentTokens(cleaned)
        let targetTrigrams = NoteText.trigrams(cleaned)
        guard !targetTrigrams.isEmpty else { return nil }
        let foldedTarget = NoteText.fold(cleaned)
        let now = Date()

        var best: (note: Note, score: Double)?
        for note in pool {
            let score = matchScore(note: note,
                                   foldedTarget: foldedTarget,
                                   targetTokens: targetTokens,
                                   targetTrigrams: targetTrigrams,
                                   now: now)
            if score > (best?.score ?? 0) { best = (note, score) }
        }
        guard let best, best.score >= Self.matchThreshold else { return nil }
        return best.note
    }

    /// Limiar calibrado para aceitar "dentista" → "Consulta no dentista" e
    /// rejeitar alvos sem relação nenhuma.
    private static let matchThreshold: Double = 0.42

    private func matchScore(note: Note,
                            foldedTarget: String,
                            targetTokens: [String],
                            targetTrigrams: Set<String>,
                            now: Date) -> Double {
        let haystack = [note.title, note.body, note.tags.joined(separator: " "),
                        note.people.joined(separator: " "), note.location ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let foldedHay = NoteText.fold(haystack)
        guard !foldedHay.isEmpty else { return 0 }

        // 1) Trigramas: cobertura do alvo dentro da nota + similaridade global.
        let hayTrigrams = NoteText.trigrams(haystack)
        guard !hayTrigrams.isEmpty else { return 0 }
        let intersection = targetTrigrams.intersection(hayTrigrams).count
        let containment = Double(intersection) / Double(targetTrigrams.count)
        let dice = 2.0 * Double(intersection) / Double(targetTrigrams.count + hayTrigrams.count)
        let trigramScore = 0.7 * containment + 0.3 * dice

        // 2) Palavras: quantas palavras significativas do alvo aparecem.
        let hayTokens = Set(NoteText.tokens(haystack))
        var wordScore = 0.0
        if !targetTokens.isEmpty {
            var hits = 0.0
            for token in targetTokens {
                if hayTokens.contains(token) { hits += 1 }
                else if token.count >= 4 && hayTokens.contains(where: { $0.hasPrefix(token) || token.hasPrefix($0) }) {
                    hits += 0.75
                }
            }
            wordScore = min(1.0, hits / Double(targetTokens.count))
        } else if foldedHay.contains(foldedTarget) {
            wordScore = 1.0
        }

        // 3) Recência/proximidade: entre dois candidatos parecidos, o mais
        // próximo no tempo é quase sempre o que o usuário quis dizer.
        let reference = note.dueDate ?? note.updatedAt
        let days = abs(reference.timeIntervalSince(now)) / 86_400
        let recency = 1.0 / (1.0 + days / 7.0)

        var score = 0.45 * trigramScore + 0.40 * wordScore + 0.15 * recency
        // Frase inteira contida no título é sinal forte.
        if NoteText.fold(note.title).contains(foldedTarget) { score = min(1.0, score + 0.20) }
        // Itens já fechados são candidatos piores para "marcar como feito".
        switch note.status {
        case .done, .cancelled, .archived: score *= 0.7
        case .open, .snoozed: break
        }
        return score
    }

    // MARK: Ordenação compartilhada

    /// Agendadas primeiro (por data), depois as sem data (mais novas antes).
    private static func dueThenCreated(_ a: Note, _ b: Note) -> Bool {
        switch (a.dueDate, b.dueDate) {
        case let (da?, db?): return da == db ? a.createdAt > b.createdAt : da < db
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return a.createdAt > b.createdAt
        }
    }
}

// MARK: - Ponte de disco para o Exporter
//
// O Exporter precisa criar/listar backups com exatamente as mesmas regras de
// nomenclatura e retenção usadas aqui; expor por estes helpers evita duplicar.
extension NoteStore {
    nonisolated static func writeBackupFile(_ notes: [Note]) throws -> URL {
        try NoteDisk.writeBackup(notes)
    }
    nonisolated static func backupFiles() -> [URL] {
        NoteDisk.listBackups()
    }
    nonisolated static func pruneBackupFiles(retention: Int) {
        NoteDisk.prune(retention: retention)
    }
}
