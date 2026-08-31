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

/// Fase visual dos resultados — dirige as transições entre estados.
private enum ResultsPhase: Equatable {
    case idle       // antes de digitar
    case empty      // busca sem resultados
    case list       // resultados na tela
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
        // Foco automático ao entrar na aba: buscar é a única razão de estar aqui.
        // Com um adiamento deliberado: pedir first responder DURANTE a montagem
        // da janela impede o NavigationSplitView de instalar o chrome — a
        // sidebar e a toolbar simplesmente não aparecem (mesma família dos
        // bugs de ciclo de janela já documentados neste app).
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { focused = true }
        }
        // Canal de verificação visual (screenshots sem Acessibilidade).
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("com.supernotes.debug.query.local"))) { note in
            if let q = note.object as? String { query = q }
        }
    }

    // MARK: Campo

    private var searchField: some View {
        HStack(spacing: Theme.spacingS) {
            Image(systemName: "sparkle.magnifyingglass")
                .font(.system(size: 15))
                .foregroundStyle(focused ? Color.accentColor : Color.secondary)
                .frame(width: 20) // coluna fixa — o campo não pula ao focar
                .accessibilityHidden(true)
            TextField("Buscar por significado — “aquilo do dentista”, “ideias sobre o app”", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .focused($focused)
            if !query.isEmpty {
                Button {
                    query = ""
                    focused = true // limpou? continua digitando sem pegar o mouse
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(PressableButtonStyle())
                .help("Limpar busca")
                .accessibilityLabel("Limpar busca")
            }
        }
        .padding(Theme.spacingM)
        .background(
            RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                .strokeBorder(focused ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.08), lineWidth: 1)
        )
        .animation(Theme.Motion.ok(Theme.Motion.quick), value: focused)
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
            .help("Ordenar resultados")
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
            .contentShape(Capsule())
        }
        .buttonStyle(PressableButtonStyle())
        .hoverHighlight(radius: Theme.radiusPill)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: Resultados

    private var results: some View {
        // Calcula os hits UMA vez por render; a fase dirige a transição.
        let found = trimmedQuery.isEmpty ? [] : hits
        let phase: ResultsPhase = trimmedQuery.isEmpty ? .idle : (found.isEmpty ? .empty : .list)

        return ZStack {
            switch phase {
            case .idle:
                idleState.standardTransition()
            case .empty:
                noResultsState.standardTransition()
            case .list:
                resultsList(found).standardTransition()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: phase)
    }

    /// Estado pré-busca que ENSINA: a busca é por sentido, e os exemplos são
    /// clicáveis — um toque já demonstra o comportamento.
    private var idleState: some View {
        VStack(spacing: Theme.spacingM) {
            Image(systemName: "sparkle.magnifyingglass")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(Theme.brandGradient)
                .accessibilityHidden(true)
            Text("Busque pelo sentido, não só pelas palavras")
                .font(Theme.titleFont)
                .multilineTextAlignment(.center)
            Text(index.isReady
                 ? "Descreva o que você lembra — “o que combinei com a Ana” encontra a nota certa mesmo sem essas palavras exatas."
                 : "O índice semântico não está disponível — a busca funciona por palavras do texto.")
                .font(Theme.bodyFont)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                // SEM fixedSize aqui: texto multilinha com fixedSize(vertical)
                // direto no detail de um NavigationSplitView impede o macOS 14
                // de instalar o chrome da janela — sidebar e toolbar somem.
                // Reproduzido e isolado com bisecção visual (E2–E6). O
                // maxWidth sozinho já produz a quebra de linha correta.
                .frame(maxWidth: 380)

            HStack(spacing: Theme.spacingS) {
                Text("Experimente:")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                ForEach(["aquilo do dentista", "ideias sobre o app", "decisões da semana"], id: \.self) { example in
                    Button {
                        query = example
                        focused = true
                    } label: {
                        Text("“\(example)”")
                            .font(Theme.captionFont)
                            .padding(.horizontal, Theme.spacingS)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .hoverHighlight(radius: Theme.radiusPill)
                }
            }
            .padding(.top, Theme.spacingXS)
        }
        .padding(Theme.spacingXL)
    }

    private var noResultsState: some View {
        EmptyStateView(
            symbol: "questionmark.folder",
            title: "Nada encontrado",
            message: hasActiveFilters
                ? "Nenhuma nota corresponde a “\(trimmedQuery)” com os filtros ativos. Limpe os filtros ou tente um sinônimo."
                : "Nenhuma nota corresponde a “\(trimmedQuery)”. Tente menos palavras ou descreva de outro jeito.",
            actionLabel: hasActiveFilters ? "Limpar filtros" : nil,
            action: hasActiveFilters ? { kindFilter = nil; statusFilter = nil } : nil
        )
    }

    private var hasActiveFilters: Bool { kindFilter != nil || statusFilter != nil }

    private func resultsList(_ found: [SearchHit]) -> some View {
        List(selection: $env.selectedNoteID) {
            Section(header: Text(headerText(count: found.count)).monospacedDigit()) {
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
            // Identidade por tipo: a mesma âncora visual do resto do app.
            KindIcon(kind: hit.note.kind, size: 26)
                .padding(.top, 1)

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
                    relevanceBars
                }
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .hoverHighlight()
    }

    // MARK: Relevância

    /// 1–3 barrinhas em vez de porcentagem crua: o usuário só precisa de
    /// "muito / mais ou menos / pouco" — o número exato fica no tooltip.
    private var relevanceLevel: Int {
        let s = min(max(hit.score, 0), 1)
        if s >= 0.66 { return 3 }
        if s >= 0.33 { return 2 }
        return 1
    }

    private var relevanceBars: some View {
        HStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { i in
                Capsule()
                    .fill(i < relevanceLevel ? Color.accentColor.opacity(0.8) : Color.secondary.opacity(0.25))
                    .frame(width: 9, height: 4)
            }
        }
        .help("Relevância: \(Int(min(max(hit.score, 0), 1) * 100))%")
        .accessibilityLabel("Relevância \(["baixa", "média", "alta"][relevanceLevel - 1])")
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

    /// Cada ocorrência dos termos buscados vira **bold** dentro do trecho —
    /// destaque tipográfico, sem marca-texto berrante.
    static func highlighted(snippet: String, terms: [String]) -> AttributedString {
        var attributed = AttributedString(snippet)
        for term in terms {
            var cursor = attributed.startIndex
            while cursor < attributed.endIndex,
                  let range = attributed[cursor...].range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
                attributed[range].font = Theme.bodyFont.bold()
                attributed[range].foregroundColor = Color.primary
                cursor = range.upperBound
            }
        }
        return attributed
    }
}
