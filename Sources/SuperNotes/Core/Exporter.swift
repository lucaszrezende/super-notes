import Foundation
import Combine

/// Exportação e importação dos dados do usuário. Tudo em formatos abertos:
/// Markdown com frontmatter YAML (compatível com Obsidian), JSON completo e
/// iCalendar. Nada de formato proprietário — os dados são do usuário.
@MainActor
final class Exporter: ObservableObject {

    private let store: NoteStore
    private let settings: SettingsStore

    init(store: NoteStore, settings: SettingsStore) {
        self.store = store
        self.settings = settings
    }

    // MARK: - Markdown (Obsidian)

    /// Grava um `.md` por nota dentro de `directory` e devolve o diretório.
    @discardableResult
    func exportMarkdown(notes: [Note], to directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var used = Set<String>()
        for note in notes {
            let name = Self.uniqueFilename(for: note, used: &used)
            let url = directory.appendingPathComponent(name)
            let text = markdown(for: note)
            guard let data = text.data(using: .utf8) else { continue }
            try Paths.writeAtomically(data, to: url)
        }
        Log.info("exportadas \(notes.count) notas em Markdown para \(directory.path)", category: "export")
        return directory
    }

    /// Documento único de uma nota. Exposto para pré-visualização na UI.
    func markdown(for note: Note) -> String {
        var out = "---\n"
        out += "id: \(note.id.uuidString)\n"
        out += "created: \(Self.isoDate(note.createdAt))\n"
        out += "updated: \(Self.isoDate(note.updatedAt))\n"
        if let due = note.dueDate { out += "due: \(Self.isoDate(due))\n" }
        if let end = note.endDate { out += "end: \(Self.isoDate(end))\n" }
        if note.isAllDay { out += "allDay: true\n" }
        out += "kind: \(note.kind.rawValue)\n"
        out += "status: \(note.status.rawValue)\n"
        out += "priority: \(note.priority.rawValue)\n"
        out += "tags: [\(note.tags.map(Self.yamlInline).joined(separator: ", "))]\n"
        if !note.people.isEmpty {
            out += "people: [\(note.people.map(Self.yamlInline).joined(separator: ", "))]\n"
        }
        if let location = note.location, !location.isEmpty {
            out += "location: \(Self.yamlInline(location))\n"
        }
        if let language = note.language, !language.isEmpty { out += "language: \(language)\n" }
        if let recurrence = note.recurrence { out += "recurrence: \(Self.yamlInline(recurrence.rrule))\n" }
        if !note.alarmsMinutesBefore.isEmpty {
            out += "alarms: [\(note.alarmsMinutesBefore.map(String.init).joined(separator: ", "))]\n"
        }
        out += "confidence: \(String(format: "%.2f", note.confidence))\n"
        out += "---\n\n"

        out += "# \(note.title.isEmpty ? "Sem título" : note.title)\n\n"

        if let due = note.dueDate {
            out += "**Quando:** \(Fmt.full.string(from: due))"
            if let end = note.endDate { out += " → \(Fmt.time.string(from: end))" }
            out += "\n\n"
        }

        let body = note.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { out += body + "\n\n" }

        if !note.checklist.isEmpty {
            out += "## Checklist\n\n"
            for item in note.checklist {
                out += "- [\(item.done ? "x" : " ")] \(item.text)\n"
            }
            out += "\n"
        }

        let transcript = note.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !transcript.isEmpty {
            out += "## Transcrição\n\n"
            // Bloco de citação preserva a fala literal, linha a linha.
            for line in transcript.components(separatedBy: .newlines) {
                out += "> \(line)\n"
            }
            out += "\n"
        }

        if let audio = note.audio {
            let audioURL = Paths.audio.appendingPathComponent(audio.filename)
            out += "## Áudio\n\n"
            out += "[\(audio.filename) · \(Fmt.duration(audio.duration))](\(audioURL.absoluteString))\n\n"
        }

        if !note.externalRefs.isEmpty {
            out += "## Sincronizado em\n\n"
            for ref in note.externalRefs {
                if let link = ref.url, !link.isEmpty {
                    out += "- [\(ref.provider.displayName)](\(link))\n"
                } else {
                    out += "- \(ref.provider.displayName) (`\(ref.identifier)`)\n"
                }
            }
            out += "\n"
        }
        return out
    }

    // MARK: - JSON

    func exportJSON(notes: [Note], to url: URL) throws {
        let data = try NotesArchive.encode(notes)
        try Paths.writeAtomically(data, to: url)
        Log.info("exportadas \(notes.count) notas em JSON para \(url.lastPathComponent)", category: "export")
    }

    /// Lê um JSON (envelope ou array cru) e funde no store deduplicando por `id`:
    /// nota já existente só é substituída se a versão importada for mais nova.
    /// Devolve as notas efetivamente adicionadas ou atualizadas.
    @discardableResult
    func importJSON(from url: URL) throws -> [Note] {
        let data = try Data(contentsOf: url)
        let decoded = try NotesArchive.decode(data)
        if decoded.skipped > 0 {
            Log.warn("\(decoded.skipped) entrada(s) ignoradas no import", category: "export")
        }

        // Dedup dentro do próprio arquivo: mantém a versão mais recente de cada id.
        var byID: [UUID: Note] = [:]
        for note in decoded.notes {
            if let existing = byID[note.id], existing.updatedAt >= note.updatedAt { continue }
            byID[note.id] = note
        }

        var applied: [Note] = []
        for note in byID.values.sorted(by: { $0.createdAt < $1.createdAt }) {
            if let current = store.note(id: note.id) {
                guard note.updatedAt > current.updatedAt else { continue }
                store.update(note)
            } else {
                store.add(note)
            }
            applied.append(note)
        }
        store.saveNow()
        Log.info("importadas \(applied.count) de \(decoded.notes.count) notas", category: "export")
        return applied
    }

    // MARK: - ICS

    func exportICS(notes: [Note], to url: URL) throws {
        // Só faz sentido exportar o que tem data; o ICS.vcalendar já filtra o
        // resto, mas evitamos gerar um arquivo vazio sem avisar.
        let calendar = ICS.vcalendar(for: notes)
        guard let data = calendar.data(using: .utf8) else {
            throw AppError.providerFailed(.ics, "Não foi possível codificar o calendário.")
        }
        try Paths.writeAtomically(data, to: url)
        Log.info("exportado .ics com \(notes.count) notas para \(url.lastPathComponent)", category: "export")
    }

    // MARK: - Backup / restauração

    /// Snapshot completo em `Paths.backups`, respeitando a retenção configurada.
    func createBackup() throws -> URL {
        let url = try NoteStore.writeBackupFile(store.notes)
        // Aplica a retenção com o valor vivo em memória: o SettingsStore grava
        // com debounce e o arquivo em disco pode estar desatualizado.
        NoteStore.pruneBackupFiles(retention: settings.settings.backupRetentionCount)
        Log.info("backup criado: \(url.lastPathComponent)", category: "export")
        return url
    }

    /// Restaura fundindo (nunca apaga notas criadas depois do backup — o usuário
    /// pode apagá-las manualmente, mas não dá para desfazer uma perda).
    @discardableResult
    func restoreBackup(_ url: URL) throws -> [Note] {
        let data = try Data(contentsOf: url)
        let decoded = try NotesArchive.decode(data)
        guard !decoded.notes.isEmpty else {
            throw AppError.downloadFailed("O backup selecionado não contém notas legíveis.")
        }
        for note in decoded.notes {
            if store.note(id: note.id) != nil { store.update(note) } else { store.add(note) }
        }
        store.saveNow()
        Log.info("backup restaurado: \(decoded.notes.count) notas de \(url.lastPathComponent)", category: "export")
        return decoded.notes
    }

    func availableBackups() -> [URL] {
        NoteStore.backupFiles()
    }

    /// Exportação "tudo de uma vez" usada pela aba Privacidade: JSON + Markdown +
    /// ICS numa pasta datada dentro de `Paths.exports`.
    @discardableResult
    func exportEverything() throws -> URL {
        let stamp = Self.folderStamp.string(from: Date())
        let dir = Paths.exports.appendingPathComponent("SuperNotes-\(stamp)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let notes = store.notes
        try exportJSON(notes: notes, to: dir.appendingPathComponent("notes.json"))
        try exportICS(notes: notes, to: dir.appendingPathComponent("notes.ics"))
        try exportMarkdown(notes: notes, to: dir.appendingPathComponent("markdown", isDirectory: true))
        return dir
    }

    // MARK: - Auxiliares

    private static let folderStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let fileDate: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let isoOut: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()

    private static func isoDate(_ date: Date) -> String { isoOut.string(from: date) }

    /// Escapa um valor escalar de YAML. Aspas duplas só quando necessário, para
    /// o frontmatter continuar legível no Obsidian.
    private static func yamlInline(_ value: String) -> String {
        let needsQuotes = value.isEmpty || value.rangeOfCharacter(from: CharacterSet(charactersIn: ":#,[]{}&*!|>'\"%@`\n")) != nil
            || value.hasPrefix(" ") || value.hasSuffix(" ")
        guard needsQuotes else { return value }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }

    /// "2026-03-10 Consulta no dentista.md", com sufixo numérico em caso de
    /// colisão (títulos repetidos são comuns em lembretes recorrentes).
    private static func uniqueFilename(for note: Note, used: inout Set<String>) -> String {
        let date = fileDate.string(from: note.dueDate ?? note.createdAt)
        var slug = note.title.isEmpty ? "Sem título" : note.title
        slug = slug.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if slug.count > 60 { slug = String(slug.prefix(60)).trimmingCharacters(in: .whitespaces) }
        if slug.isEmpty { slug = "Nota" }

        var base = "\(date) \(slug)"
        var candidate = base + ".md"
        var counter = 2
        while used.contains(candidate.lowercased()) {
            candidate = "\(base) (\(counter)).md"
            counter += 1
            if counter > 999 {
                // Última defesa contra loop: o id é único por construção.
                base = "\(date) \(slug) \(note.id.uuidString.prefix(8))"
                candidate = base + ".md"
                break
            }
        }
        used.insert(candidate.lowercased())
        return candidate
    }
}
