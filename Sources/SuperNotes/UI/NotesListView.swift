import SwiftUI
import AppKit

// MARK: - Namespace de helpers de UI de notas
//
// Fica num enum sem casos para não poluir o namespace global nem colidir com
// símbolos de outros arquivos do app.
enum NoteUI {

    static func providerSymbol(_ provider: ProviderID) -> String {
        switch provider {
        case .appleCalendar: return "calendar"
        case .appleReminders: return "checklist"
        case .googleCalendar: return "globe"
        case .ics: return "doc.text"
        case .webhook: return "arrow.up.forward.app"
        }
    }

    static func prioritySymbol(_ priority: Priority) -> String? {
        switch priority {
        case .urgent: return "exclamationmark.2"
        case .high: return "exclamationmark"
        case .normal, .low, .none: return nil
        }
    }

    static func priorityLabel(_ priority: Priority) -> String {
        switch priority {
        case .none: return "Sem prioridade"
        case .low: return "Baixa"
        case .normal: return "Normal"
        case .high: return "Alta"
        case .urgent: return "Urgente"
        }
    }

    static func kindLabel(_ kind: CaptureKind) -> String {
        switch kind {
        case .reminder: return "Lembrete"
        case .task: return "Tarefa"
        case .event: return "Compromisso"
        case .note: return "Nota"
        case .idea: return "Ideia"
        case .list: return "Lista"
        case .meeting: return "Reunião"
        }
    }

    static func statusLabel(_ status: NoteStatus) -> String {
        switch status {
        case .open: return L10n.t("status.open")
        case .done: return L10n.t("status.done")
        case .snoozed: return L10n.t("status.snoozed")
        case .archived: return L10n.t("status.archived")
        case .cancelled: return L10n.t("status.cancelled")
        }
    }

    /// Cabeçalho de agrupamento por dia ("Hoje", "Amanhã", "quarta 12 março").
    static func dayHeader(_ day: Date?) -> String {
        guard let day else { return "Sem data" }
        let cal = Calendar.current
        if cal.isDateInToday(day) { return L10n.t("menu.today") }
        if cal.isDateInTomorrow(day) { return "Amanhã" }
        if cal.isDateInYesterday(day) { return "Ontem" }
        return Fmt.weekdayLong.string(from: day).capitalized
    }
}

// MARK: - Ações compartilhadas sobre uma nota
//
// Concentradas aqui para que lista, detalhe, agenda, reuniões e busca façam
// exatamente a mesma coisa (persistir + reagendar notificação + ressincronizar).
@MainActor
enum NoteActions {

    static func setDone(_ note: Note, done: Bool, env: AppEnvironment) {
        var updated = note
        updated.status = done ? .done : .open
        updated.snoozedUntil = nil
        updated.updatedAt = Date()
        env.noteStore.update(updated)
        if done {
            env.notifications.cancel(for: updated.id)
        } else {
            Task { @MainActor in await env.notifications.schedule(for: updated) }
        }
        Task { @MainActor in await env.sync.updateEverywhere(updated) }
    }

    static func snooze(_ note: Note, minutes: Int, env: AppEnvironment) {
        let base = max(Date(), note.dueDate ?? Date())
        snooze(note, until: base.addingTimeInterval(TimeInterval(minutes) * 60), env: env)
    }

    /// "Amanhã" usa a hora padrão configurada pelo usuário.
    static func snoozeToTomorrow(_ note: Note, env: AppEnvironment) {
        let cal = Calendar.current
        let s = env.settingsStore.settings
        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86_400)
        let target = cal.date(
            bySettingHour: min(max(s.defaultTimeOfDayHour, 0), 23),
            minute: min(max(s.defaultTimeOfDayMinute, 0), 59),
            second: 0,
            of: tomorrow
        ) ?? tomorrow
        snooze(note, until: target, env: env)
    }

    static func snooze(_ note: Note, until date: Date, env: AppEnvironment) {
        env.noteStore.snooze(id: note.id, until: date)
        guard let refreshed = env.noteStore.note(id: note.id) else {
            Log.warn("nota \(note.id) sumiu ao adiar", category: "ui")
            return
        }
        Task { @MainActor in await env.notifications.schedule(for: refreshed) }
        Task { @MainActor in await env.sync.updateEverywhere(refreshed) }
        env.show(Toast.info("Adiado", Fmt.full.string(from: date)))
    }

    /// Reenvia a nota para todos os provedores habilitados.
    static func resync(_ note: Note, env: AppEnvironment) {
        Task { @MainActor in
            let accepted = await env.sync.push(note)
            if accepted.isEmpty {
                env.show(Toast.warning("Nenhum destino aceitou", "Verifique Ajustes → Integrações."))
            } else {
                let names = accepted.map(\.displayName).joined(separator: ", ")
                env.show(Toast.success("Reenviado", names))
            }
        }
    }

    static func delete(_ note: Note, env: AppEnvironment) {
        env.notifications.cancel(for: note.id)
        env.semanticIndex.remove(id: note.id)
        env.noteStore.delete(id: note.id)
        if env.selectedNoteID == note.id { env.selectedNoteID = nil }
        Task { @MainActor in await env.sync.deleteEverywhere(note) }
    }

    /// Grava a edição feita no detalhe: persiste, reagenda e ressincroniza.
    static func commit(_ note: Note, env: AppEnvironment) {
        var updated = note
        updated.updatedAt = Date()
        env.noteStore.update(updated)
        if updated.status == .open, updated.dueDate != nil {
            Task { @MainActor in await env.notifications.schedule(for: updated) }
        } else {
            env.notifications.cancel(for: updated.id)
        }
        Task { @MainActor in await env.sync.updateEverywhere(updated) }
    }

    static func open(_ note: Note, env: AppEnvironment) {
        env.selectedNoteID = note.id
        if env.selectedTab != .notes && env.selectedTab != .inbox {
            env.selectedTab = .notes
        }
    }
}

// MARK: - Lista de notas

struct NotesListView: View {
    enum Scope: Hashable {
        case inbox   // só o que está aberto/adiado
        case all
    }

    let scope: Scope

    init(scope: Scope = .all) { self.scope = scope }

    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        NotesListContent(scope: scope, store: env.noteStore)
    }
}

private enum NotesSort: String, CaseIterable, Identifiable {
    case due, created, priority
    var id: String { rawValue }
    var title: String {
        switch self {
        case .due: return "Data"
        case .created: return "Criação"
        case .priority: return "Prioridade"
        }
    }
}

private struct NotesListContent: View {
    let scope: NotesListView.Scope
    @ObservedObject var store: NoteStore
    @EnvironmentObject private var env: AppEnvironment

    @State private var kindFilter: CaptureKind?
    @State private var statusFilter: NoteStatus?
    @State private var tagFilter: String?
    @State private var sort: NotesSort = .due

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                filterBar
                Divider()
                listBody
            }
            .frame(minWidth: 320, idealWidth: 400)

            detailPane
                .frame(minWidth: 380)
        }
    }

    // MARK: Filtros

    private var filterBar: some View {
        // Três menus + o seletor de ordenação somam ~720pt e a coluna da lista
        // tem 380pt de mínimo: numa única linha os menus colapsam para "T...".
        // Duas linhas, com os menus no tamanho natural (fixedSize) dentro de um
        // scroll horizontal, garantem que nenhum rótulo seja truncado em
        // qualquer largura de janela.
        VStack(spacing: Theme.spacingS) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.spacingS) {
                    Picker("Tipo", selection: $kindFilter) {
                        Text("Todos os tipos").tag(CaptureKind?.none)
                        Divider()
                        ForEach(CaptureKind.allCases, id: \.self) { kind in
                            Label(NoteUI.kindLabel(kind), systemImage: kind.symbolName)
                                .tag(CaptureKind?.some(kind))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Filtrar por tipo")

                    Picker("Status", selection: $statusFilter) {
                        Text("Todos os estados").tag(NoteStatus?.none)
                        Divider()
                        ForEach(NoteStatus.allCases, id: \.self) { st in
                            Text(NoteUI.statusLabel(st)).tag(NoteStatus?.some(st))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Filtrar por estado")

                    Picker("Etiqueta", selection: $tagFilter) {
                        Text("Todas as etiquetas").tag(String?.none)
                        Divider()
                        ForEach(store.allTags(), id: \.self) { tag in
                            Text("#\(tag)").tag(String?.some(tag))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Filtrar por etiqueta")
                }
                .padding(.horizontal, Theme.spacingM)
            }

            Picker("Ordenar", selection: $sort) {
                ForEach(NotesSort.allCases) { s in Text(s.title).tag(s) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, Theme.spacingM)
            .accessibilityLabel("Ordenar notas")
        }
        .padding(.vertical, Theme.spacingS)
    }

    // MARK: Dados

    private var filtered: [Note] {
        var result = store.notes

        if scope == .inbox {
            result = result.filter { $0.status == .open || $0.status == .snoozed }
        }
        if let kindFilter { result = result.filter { $0.kind == kindFilter } }
        if let statusFilter { result = result.filter { $0.status == statusFilter } }
        if let tagFilter { result = result.filter { $0.tags.contains(tagFilter) } }

        switch sort {
        case .due:
            // Sem data vai para o fim, preservando ordem por criação.
            result.sort { a, b in
                switch (a.dueDate, b.dueDate) {
                case let (x?, y?): return x == y ? a.createdAt < b.createdAt : x < y
                case (nil, _?): return false
                case (_?, nil): return true
                case (nil, nil): return a.createdAt > b.createdAt
                }
            }
        case .created:
            result.sort { $0.createdAt > $1.createdAt }
        case .priority:
            result.sort { a, b in
                let ra = priorityRank(a.priority), rb = priorityRank(b.priority)
                if ra != rb { return ra < rb }
                switch (a.dueDate, b.dueDate) {
                case let (x?, y?): return x < y
                case (nil, _?): return false
                case (_?, nil): return true
                default: return a.createdAt > b.createdAt
                }
            }
        }
        return result
    }

    private func priorityRank(_ p: Priority) -> Int {
        switch p {
        case .urgent: return 0
        case .high: return 1
        case .normal: return 2
        case .low: return 3
        case .none: return 4
        }
    }

    /// Agrupa por dia só quando a ordenação é por data — senão vira uma lista lisa.
    private var groups: [(key: Date?, notes: [Note])] {
        let items = filtered
        guard sort == .due else { return [(key: nil, notes: items)] }
        let cal = Calendar.current
        var order: [Date?] = []
        var buckets: [Date?: [Note]] = [:]
        for note in items {
            let day = note.dueDate.map { cal.startOfDay(for: $0) }
            if buckets[day] == nil { order.append(day); buckets[day] = [] }
            buckets[day]?.append(note)
        }
        return order.map { (key: $0, notes: buckets[$0] ?? []) }
    }

    // MARK: Lista

    @ViewBuilder
    private var listBody: some View {
        let all = filtered
        if all.isEmpty {
            EmptyStateView(
                symbol: scope == .inbox ? "tray" : "note.text",
                title: scope == .inbox ? "Entrada vazia" : "Nenhuma nota",
                message: L10n.t("empty.notes")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if sort == .due {
            List(selection: $env.selectedNoteID) {
                ForEach(groups, id: \.key) { group in
                    Section(NoteUI.dayHeader(group.key)) {
                        ForEach(group.notes) { note in
                            rowView(note)
                        }
                    }
                }
            }
            .listStyle(.inset)
        } else {
            List(selection: $env.selectedNoteID) {
                ForEach(all) { note in
                    rowView(note)
                }
            }
            .listStyle(.inset)
        }
    }

    private func rowView(_ note: Note) -> some View {
        NoteRow(note: note)
            .tag(note.id)
            .contextMenu { contextMenu(for: note) }
    }

    @ViewBuilder
    private func contextMenu(for note: Note) -> some View {
        if note.status == .done {
            Button {
                NoteActions.setDone(note, done: false, env: env)
            } label: { Label("Reabrir", systemImage: "arrow.uturn.backward") }
        } else {
            Button {
                NoteActions.setDone(note, done: true, env: env)
            } label: { Label(L10n.t("action.done"), systemImage: "checkmark.circle") }
        }

        Menu {
            Button("10 minutos") { NoteActions.snooze(note, minutes: 10, env: env) }
            Button("1 hora") { NoteActions.snooze(note, minutes: 60, env: env) }
            Button("Amanhã") { NoteActions.snoozeToTomorrow(note, env: env) }
        } label: {
            Label(L10n.t("action.snooze"), systemImage: "clock.arrow.circlepath")
        }

        Button {
            NoteActions.open(note, env: env)
        } label: { Label(L10n.t("action.edit"), systemImage: "pencil") }

        Divider()

        Button {
            NoteActions.resync(note, env: env)
        } label: { Label("Reenviar aos calendários", systemImage: "arrow.triangle.2.circlepath") }

        Divider()

        Button(role: .destructive) {
            NoteActions.delete(note, env: env)
        } label: { Label(L10n.t("action.delete"), systemImage: "trash") }
    }

    // MARK: Detalhe

    @ViewBuilder
    private var detailPane: some View {
        if let id = env.selectedNoteID, let note = store.note(id: id) {
            NoteDetailView(note: note)
        } else {
            EmptyStateView(
                symbol: "sidebar.right",
                title: "Nada selecionado",
                message: "Escolha uma nota à esquerda para ver e editar os detalhes."
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Linha compacta

struct NoteRow: View {
    let note: Note
    @EnvironmentObject private var env: AppEnvironment

    private var isDone: Bool { note.status == .done || note.status == .cancelled }

    var body: some View {
        HStack(alignment: .center, spacing: Theme.spacingS) {
            Button {
                NoteActions.setDone(note, done: !isDone, env: env)
            } label: {
                Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(isDone ? Color.green : Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isDone ? "Reabrir" : L10n.t("action.done"))

            Image(systemName: note.kind.symbolName)
                .font(.system(size: 12))
                .foregroundStyle(Theme.accent(for: note.kind))
                .frame(width: 18)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(note.title.isEmpty ? "(sem título)" : note.title)
                    .font(Theme.bodyFont)
                    .lineLimit(1)
                    .strikethrough(isDone, color: .secondary)
                    .foregroundStyle(isDone ? Color.secondary : Color.primary)

                HStack(spacing: Theme.spacingXS) {
                    if let due = note.dueDate {
                        Text(Fmt.relative(due))
                            .foregroundStyle(overdue(due) ? Color.red : Color.secondary)
                    } else if !note.body.isEmpty {
                        Text(note.body).lineLimit(1)
                    }
                    if let snoozed = note.snoozedUntil, note.status == .snoozed {
                        Text("· adiado até \(Fmt.time.string(from: snoozed))")
                    }
                    if !note.tags.isEmpty {
                        Text("· " + note.tags.prefix(3).map { "#\($0)" }.joined(separator: " "))
                            .lineLimit(1)
                    }
                }
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: Theme.spacingXS)

            if note.needsReview {
                Image(systemName: "questionmark.circle")
                    .foregroundStyle(.orange)
                    .help("Faltam informações nesta nota")
                    .accessibilityLabel("Precisa de revisão")
            }

            if let symbol = NoteUI.prioritySymbol(note.priority) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.color(for: note.priority))
                    .help(NoteUI.priorityLabel(note.priority))
                    .accessibilityLabel("Prioridade \(NoteUI.priorityLabel(note.priority))")
            }

            ProviderBadges(refs: note.externalRefs)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private func overdue(_ date: Date) -> Bool {
        !isDone && date < Date()
    }
}

/// Pontinhos indicando em quais provedores a nota já foi publicada.
struct ProviderBadges: View {
    let refs: [ExternalRef]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(refs) { ref in
                Image(systemName: NoteUI.providerSymbol(ref.provider))
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .padding(3)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.secondary.opacity(0.12))
                    )
                    .help("\(ref.provider.displayName) · \(Fmt.full.string(from: ref.syncedAt))")
                    .accessibilityLabel("Sincronizado com \(ref.provider.displayName)")
            }
        }
    }
}
