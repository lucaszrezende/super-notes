import SwiftUI
import AppKit

// MARK: - Busca semântica

struct SearchView: View {
    @Binding var query: String
    @EnvironmentObject private var env: AppEnvironment

    init(query: Binding<String>) { self._query = query }

    var body: some View {
        SearchContent(query: $query, store: env.noteStore, index: env.semanticIndex)
    }
}

private enum SearchSort: String, CaseIterable, Identifiable {
    case relevance, recent, due
    var id: String { rawValue }
    var title: String {
        switch self {
        case .relevance: return "Relevância"
        case .recent: return "Mais recentes"
        case .due: return "Data"
        }
    }
}

private struct SearchHit: Identifiable {
    var id: UUID { note.id }
    var note: Note
    var score: Double
}

private struct SearchContent: View {
    @Binding var query: String
    @ObservedObject var store: NoteStore
    @ObservedObject var index: SemanticIndex
    @EnvironmentObject private var env: AppEnvironment

    @State private var kindFilter: CaptureKind?
    @State private var statusFilter: NoteStatus?
    @State private var sort: SearchSort = .relevance
    @FocusState private var focused: Bool

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var terms: [String] {
        trimmedQuery
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
    }

    /// Filtros rápidos aplicados ANTES da busca, para o score refletir só o
    /// universo que o usuário está olhando.
    private var candidates: [Note] {
        var result = store.notes
        if let kindFilter { result = result.filter { $0.kind == kindFilter } }
        if let statusFilter { result = result.filter { $0.status == statusFilter } }
        return result
    }

    private var hits: [SearchHit] {
        guard !trimmedQuery.isEmpty else { return [] }
        var results = index.search(trimmedQuery, in: candidates, limit: 60)
            .map { SearchHit(note: $0.note, score: $0.score) }

        switch sort {
        case .relevance:
            break // já vem ordenado pelo índice
        case .recent:
            results.sort { $0.note.updatedAt > $1.note.updatedAt }
        case .due:
            results.sort { a, b in
                switch (a.note.dueDate, b.note.dueDate) {
                case let (x?, y?): return x < y
                case (nil, _?): return false
                case (_?, nil): return true
                default: return a.note.createdAt > b.note.createdAt
                }
            }
        }
        return results
    }

    var body: some View {
        VStack(spacing: 0) {
            searchField
            filterBar
            Divider()
            results
        }
        .onAppear { focused = true }
    }

    // MARK: Campo

    private var searchField: some View {
        HStack(spacing: Theme.spacingS) {
            Image(systemName: "sparkle.magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Buscar por significado — “aquilo do dentista”, “ideias sobre o app”", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($focused)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Limpar busca")
            }
        }
        .padding(Theme.spacingM)
    }

    // MARK: Filtros rápidos

    private var filterBar: some View {
        HStack(spacing: Theme.spacingS) {
            quickChip(title: "Tudo", active: kindFilter == nil && statusFilter == nil) {
                kindFilter = nil; statusFilter = nil
            }
            quickChip(title: L10n.t("status.open"), active: statusFilter == .open) {
                statusFilter = statusFilter == .open ? nil : .open
            }
            quickChip(title: L10n.t("status.done"), active: statusFilter == .done) {
                statusFilter = statusFilter == .done ? nil : .done
            }
            Divider().frame(height: 16)
            ForEach([CaptureKind.reminder, .task, .event, .note, .idea, .meeting], id: \.self) { kind in
                quickChip(title: NoteUI.kindLabel(kind), symbol: kind.symbolName, active: kindFilter == kind) {
                    kindFilter = kindFilter == kind ? nil : kind
                }
            }

            Spacer()

            Picker("Ordenar", selection: $sort) {
                ForEach(SearchSort.allCases) { s in Text(s.title).tag(s) }
            }
            .labelsHidden()
            .frame(maxWidth: 160)
        }
        .padding(.horizontal, Theme.spacingM)
        .padding(.bottom, Theme.spacingS)
    }

    private func quickChip(title: String, symbol: String? = nil, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol).font(.system(size: 10)) }
                Text(title).font(Theme.captionFont)
            }
            .padding(.horizontal, Theme.spacingS)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(active ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12))
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: Resultados

    @ViewBuilder
    private var results: some View {
        if trimmedQuery.isEmpty {
            EmptyStateView(
                symbol: "sparkle.magnifyingglass",
                title: "Busque pelo sentido, não só pelas palavras",
                message: index.isReady
                    ? "O índice semântico está pronto: descreva o que você lembra e o app encontra."
                    : "O índice semântico não está disponível — a busca funciona por palavras."
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let found = hits
            if found.isEmpty {
                EmptyStateView(
                    symbol: "questionmark.folder",
                    title: "Nada encontrado",
                    message: "Nenhuma nota corresponde a “\(trimmedQuery)”."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $env.selectedNoteID) {
                    Section(header: Text(headerText(count: found.count))) {
                        ForEach(found) { hit in
                            SearchResultRow(hit: hit, terms: terms)
                                .tag(hit.note.id)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) { NoteActions.open(hit.note, env: env) }
                                .contextMenu {
                                    Button {
                                        NoteActions.open(hit.note, env: env)
                                    } label: { Label("Abrir", systemImage: "arrow.up.forward") }
                                    Button {
                                        NoteActions.setDone(hit.note, done: hit.note.status != .done, env: env)
                                    } label: {
                                        Label(hit.note.status == .done ? "Reabrir" : L10n.t("action.done"),
                                              systemImage: "checkmark.circle")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        NoteActions.delete(hit.note, env: env)
                                    } label: { Label(L10n.t("action.delete"), systemImage: "trash") }
                                }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func headerText(count: Int) -> String {
        let mode = index.isReady ? "semântica + texto" : "somente texto"
        return "\(count) resultado(s) · \(mode)"
    }
}

// MARK: - Linha de resultado

private struct SearchResultRow: View {
    let hit: SearchHit
    let terms: [String]

    var body: some View {
        HStack(alignment: .top, spacing: Theme.spacingS) {
            Image(systemName: hit.note.kind.symbolName)
                .font(.system(size: 13))
                .foregroundStyle(Theme.accent(for: hit.note.kind))
                .frame(width: 20)
                .padding(.top, 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Theme.spacingXS) {
                    Text(hit.note.title.isEmpty ? "(sem título)" : hit.note.title)
                        .font(Theme.titleFont)
                        .lineLimit(1)
                    if hit.note.status == .done {
                        Text(L10n.t("status.done"))
                            .font(.system(size: 9))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.green.opacity(0.2)))
                    }
                    Spacer()
                    ProviderBadges(refs: hit.note.externalRefs)
                }

                Text(Self.highlighted(snippet: Self.snippet(for: hit.note, terms: terms), terms: terms))
                    .font(Theme.bodyFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)

                HStack(spacing: Theme.spacingXS) {
                    if let due = hit.note.dueDate {
                        Label(Fmt.relative(due), systemImage: "clock").labelStyle(.titleAndIcon)
                    }
                    if !hit.note.tags.isEmpty {
                        Text(hit.note.tags.prefix(3).map { "#\($0)" }.joined(separator: " "))
                    }
                    Spacer()
                    scoreView
                }
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private var scoreView: some View {
        HStack(spacing: 4) {
            ProgressView(value: min(max(hit.score, 0), 1))
                .progressViewStyle(.linear)
                .frame(width: 48)
            Text(String(format: "%.0f%%", min(max(hit.score, 0), 1) * 100))
                .monospacedDigit()
        }
        .help("Relevância: \(String(format: "%.3f", hit.score))")
        .accessibilityLabel("Relevância \(Int(min(max(hit.score, 0), 1) * 100)) por cento")
    }

    // MARK: Trecho + destaque

    /// Recorta uma janela de texto em volta da primeira ocorrência de um termo.
    static func snippet(for note: Note, terms: [String]) -> String {
        let source = note.body.isEmpty ? note.rawTranscript : note.body
        let text = source.isEmpty ? note.searchableText : source
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        guard !flat.isEmpty else { return "" }

        var anchor: String.Index?
        for term in terms {
            if let range = flat.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
                anchor = range.lowerBound
                break
            }
        }
        guard let anchor else { return String(flat.prefix(220)) }

        let window = 110
        let startOffset = max(0, flat.distance(from: flat.startIndex, to: anchor) - window)
        let start = flat.index(flat.startIndex, offsetBy: startOffset)
        let end = flat.index(start, offsetBy: min(240, flat.distance(from: start, to: flat.endIndex)))
        var result = String(flat[start..<end])
        if startOffset > 0 { result = "…" + result }
        if end < flat.endIndex { result += "…" }
        return result
    }

    /// Marca cada ocorrência dos termos buscados dentro do trecho.
    static func highlighted(snippet: String, terms: [String]) -> AttributedString {
        var attributed = AttributedString(snippet)
        for term in terms {
            var cursor = attributed.startIndex
            while cursor < attributed.endIndex,
                  let range = attributed[cursor...].range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
                attributed[range].backgroundColor = Color.yellow.opacity(0.35)
                attributed[range].foregroundColor = Color.primary
                cursor = range.upperBound
            }
        }
        return attributed
    }
}
