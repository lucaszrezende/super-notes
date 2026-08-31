import Foundation
import Combine
import NaturalLanguage

// MARK: - Motor de embeddings

/// Encapsula o `NLEmbedding`. Fica fora do `@MainActor` (e com lock) para que o
/// cálculo de vetores rode em background sem travar a interface.
private final class EmbeddingEngine: @unchecked Sendable {

    private let lock = NSLock()
    private var didLoad = false
    private var portuguese: NLEmbedding?
    private var english: NLEmbedding?

    /// Carrega sob demanda: `sentenceEmbedding(for:)` custa dezenas de ms e nem
    /// sempre está presente na máquina do usuário.
    private func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        portuguese = NLEmbedding.sentenceEmbedding(for: .portuguese)
        english = NLEmbedding.sentenceEmbedding(for: .english)
        if portuguese == nil && english == nil {
            Log.warn("NLEmbedding indisponível — busca cai para modo lexical", category: "index")
        }
    }

    var isAvailable: Bool {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        return portuguese != nil || english != nil
    }

    /// Idioma dominante do texto; só distinguimos PT de "o resto" porque só há
    /// dois modelos carregados.
    static func language(of text: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let dominant = recognizer.dominantLanguage else { return "en" }
        return dominant == .portuguese ? "pt" : "en"
    }

    /// Vetor da frase + o código do modelo usado. Vetores de modelos diferentes
    /// não são comparáveis, por isso o código volta junto.
    func vector(for text: String, languageHint: String?) -> (vector: [Float], language: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Frases muito longas degradam o embedding e custam caro; o começo do
        // texto (título + início do corpo) carrega o assunto.
        let clipped = trimmed.count > 900 ? String(trimmed.prefix(900)) : trimmed

        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        let wanted = languageHint.map { $0.hasPrefix("pt") ? "pt" : "en" } ?? Self.language(of: clipped)

        var chosen: NLEmbedding?
        var code = wanted
        if wanted == "pt", let portuguese { chosen = portuguese }
        else if wanted == "en", let english { chosen = english }
        if chosen == nil {
            // Degrada para o modelo que existir, marcando o código real usado.
            if let portuguese { chosen = portuguese; code = "pt" }
            else if let english { chosen = english; code = "en" }
        }
        guard let embedding = chosen, let raw = embedding.vector(for: clipped) else { return nil }
        return (raw.map { Float($0) }, code)
    }
}

// MARK: - Cache em disco

private struct IndexEntry: Codable, Sendable {
    var id: UUID
    /// Hash do texto indexado — muda quando a nota é editada, forçando reindex.
    var hash: String
    var language: String
    var vector: [Float]
}

private struct IndexFile: Codable, Sendable {
    var version: Int = 1
    var entries: [IndexEntry] = []
}

// MARK: - SemanticIndex

/// Índice híbrido: embeddings de frase (quando disponíveis) somados a um score
/// lexical estilo BM25. Sem `NLEmbedding` o índice continua servindo buscas,
/// apenas com `isReady = false`.
@MainActor
final class SemanticIndex: ObservableObject {

    @Published private(set) var isReady: Bool = false

    private let engine = EmbeddingEngine()
    private var entries: [UUID: IndexEntry] = [:]
    private var persistTask: Task<Void, Never>?
    private var backfillTask: Task<Void, Never>?

    private static let semanticWeight = 0.65
    private static let lexicalWeight = 0.35

    init() {}

    // MARK: Carregamento

    func load(notes: [Note]) async {
        let cached = await Task.detached(priority: .utility) { Self.readCache() }.value
        var map: [UUID: IndexEntry] = [:]
        map.reserveCapacity(cached.entries.count)
        for entry in cached.entries { map[entry.id] = entry }

        // Descarta vetores de notas que não existem mais.
        let liveIDs = Set(notes.map(\.id))
        map = map.filter { liveIDs.contains($0.key) }
        entries = map

        // Aproveita embeddings já salvos dentro das próprias notas.
        for note in notes where entries[note.id] == nil {
            guard let vector = note.embedding, !vector.isEmpty else { continue }
            entries[note.id] = IndexEntry(id: note.id,
                                          hash: Self.hash(for: note),
                                          language: note.language?.hasPrefix("pt") == true ? "pt" : "en",
                                          vector: vector)
        }

        let engine = self.engine
        isReady = await Task.detached(priority: .utility) { engine.isAvailable }.value

        // O backfill não bloqueia o bootstrap: a busca lexical já funciona e os
        // vetores vão entrando conforme ficam prontos.
        if isReady { scheduleBackfill(for: notes) }
        else { schedulePersist() }
    }

    private func scheduleBackfill(for notes: [Note]) {
        let pending = notes.filter { note in
            guard let entry = entries[note.id] else { return true }
            return entry.hash != Self.hash(for: note)
        }
        guard !pending.isEmpty else { return }
        backfillTask?.cancel()
        backfillTask = Task { [weak self] in
            guard let self else { return }
            for note in pending {
                if Task.isCancelled { return }
                _ = await self.index(note)
            }
            Log.info("índice semântico atualizado (\(pending.count) notas)", category: "index")
        }
    }

    // MARK: Indexação

    @discardableResult
    func index(_ note: Note) async -> [Float]? {
        let text = Self.indexableText(for: note)
        guard !text.isEmpty else {
            entries.removeValue(forKey: note.id)
            schedulePersist()
            return nil
        }
        let hash = Self.hash(for: note)
        if let existing = entries[note.id], existing.hash == hash { return existing.vector }

        let engine = self.engine
        let hint = note.language
        let computed = await Task.detached(priority: .utility) {
            engine.vector(for: text, languageHint: hint)
        }.value

        guard let computed else { return nil }
        entries[note.id] = IndexEntry(id: note.id, hash: hash, language: computed.language, vector: computed.vector)
        schedulePersist()
        return computed.vector
    }

    func remove(id: UUID) {
        guard entries.removeValue(forKey: id) != nil else { return }
        schedulePersist()
    }

    // MARK: Busca

    /// Busca híbrida. Os dois scores são normalizados para 0...1 dentro do
    /// conjunto avaliado antes da soma ponderada — senão a escala do cosseno
    /// (que raramente passa de 0,6) esmagaria o componente lexical.
    func search(_ query: String, in notes: [Note], limit: Int = 30) -> [(note: Note, score: Double)] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !notes.isEmpty else { return [] }

        let lexical = Self.bm25Scores(query: trimmed, notes: notes)

        var semantic = [Double](repeating: 0, count: notes.count)
        var hasSemantic = false
        if isReady, let q = engine.vector(for: trimmed, languageHint: nil) {
            for (i, note) in notes.enumerated() {
                guard let entry = entries[note.id],
                      entry.language == q.language,
                      entry.vector.count == q.vector.count else { continue }
                let similarity = Self.cosine(entry.vector, q.vector)
                if similarity > 0 { semantic[i] = similarity; hasSemantic = true }
            }
        }

        let lexMax = lexical.max() ?? 0
        let semMax = semantic.max() ?? 0
        let wSem = hasSemantic ? Self.semanticWeight : 0
        let wLex = hasSemantic ? Self.lexicalWeight : 1.0

        var results: [(note: Note, score: Double)] = []
        results.reserveCapacity(notes.count)
        for (i, note) in notes.enumerated() {
            let lex = lexMax > 0 ? lexical[i] / lexMax : 0
            let sem = semMax > 0 ? semantic[i] / semMax : 0
            let score = wSem * sem + wLex * lex
            guard score > 0.02 else { continue }
            results.append((note, score))
        }
        results.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.note.updatedAt > b.note.updatedAt
        }
        return Array(results.prefix(max(0, limit)))
    }

    // MARK: Score lexical (BM25 simplificado)

    private static func bm25Scores(query: String, notes: [Note]) -> [Double] {
        let queryTokens = NoteText.contentTokens(query)
        let terms = queryTokens.isEmpty ? NoteText.tokens(query) : queryTokens
        guard !terms.isEmpty else { return [Double](repeating: 0, count: notes.count) }

        // Documento = título repetido (peso) + corpo + transcrição + tags.
        var docs: [[String: Int]] = []
        var lengths: [Double] = []
        docs.reserveCapacity(notes.count)
        for note in notes {
            let weighted = [note.title, note.title, note.body, note.rawTranscript,
                            note.tags.joined(separator: " "), note.people.joined(separator: " "),
                            note.location ?? ""]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            var counts: [String: Int] = [:]
            var length = 0
            for token in NoteText.tokens(weighted) where !NoteText.stopwords.contains(token) {
                counts[token, default: 0] += 1
                length += 1
            }
            docs.append(counts)
            lengths.append(Double(max(1, length)))
        }
        let n = Double(notes.count)
        let avgLen = lengths.reduce(0, +) / n
        let k1 = 1.5, b = 0.75

        var scores = [Double](repeating: 0, count: notes.count)
        for term in Set(terms) {
            var df = 0
            for doc in docs where doc[term] != nil { df += 1 }
            // Também conta casamento por prefixo (plural, flexão verbal).
            var prefixDocs = Set<Int>()
            if df == 0 && term.count >= 4 {
                for (i, doc) in docs.enumerated() where doc.keys.contains(where: { $0.hasPrefix(term) }) {
                    prefixDocs.insert(i)
                }
                df = prefixDocs.count
            }
            guard df > 0 else { continue }
            let idf = log(1 + (n - Double(df) + 0.5) / (Double(df) + 0.5))
            for i in 0..<notes.count {
                var tf = Double(docs[i][term] ?? 0)
                if tf == 0 && prefixDocs.contains(i) { tf = 0.5 }
                guard tf > 0 else { continue }
                let norm = tf * (k1 + 1) / (tf + k1 * (1 - b + b * lengths[i] / avgLen))
                scores[i] += idf * norm
            }
        }
        return scores
    }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Double = 0, na: Double = 0, nb: Double = 0
        for i in 0..<a.count {
            let x = Double(a[i]), y = Double(b[i])
            dot += x * y; na += x * x; nb += y * y
        }
        guard na > 0, nb > 0 else { return 0 }
        return dot / (na.squareRoot() * nb.squareRoot())
    }

    // MARK: Texto indexado

    private static func indexableText(for note: Note) -> String {
        [note.title, note.body, note.tags.joined(separator: " "), note.location ?? ""]
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .joined(separator: ". ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func hash(for note: Note) -> String {
        NoteText.stableHash(indexableText(for: note))
    }

    // MARK: Persistência do cache

    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            let snapshot = IndexFile(version: 1, entries: Array(self.entries.values))
            await Task.detached(priority: .utility) { Self.writeCache(snapshot) }.value
        }
    }

    private nonisolated static func readCache() -> IndexFile {
        guard FileManager.default.fileExists(atPath: Paths.indexFile.path) else { return IndexFile() }
        do {
            let data = try Data(contentsOf: Paths.indexFile)
            return try JSONDecoder().decode(IndexFile.self, from: data)
        } catch {
            // Cache é descartável: perder o índice só custa recomputar.
            Log.warn("cache de índice ilegível, recriando: \(error)", category: "index")
            try? FileManager.default.removeItem(at: Paths.indexFile)
            return IndexFile()
        }
    }

    private nonisolated static func writeCache(_ file: IndexFile) {
        do {
            let data = try JSONEncoder().encode(file)
            try Paths.writeAtomically(data, to: Paths.indexFile)
        } catch {
            Log.error(error, context: "gravando cache do índice", category: "index")
        }
    }
}
