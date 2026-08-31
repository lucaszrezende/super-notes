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
            // 380pt de mínimo: abaixo disso os menus de filtro truncam rótulos
            // (bug já corrigido — não regredir).
            .frame(minWidth: 340, idealWidth: 420)

            detailPane
                .frame(minWidth: 360)
        }
    }

    // MARK: Filtros

    private var anyFilterActive: Bool {
        kindFilter != nil || statusFilter != nil || tagFilter != nil
    }

    private func clearFilters() {
        kindFilter = nil
        statusFilter = nil
        tagFilter = nil
    }

    private var filterBar: some View {
        // Três menus + o seletor de ordenação somam mais que a largura mínima
        // da coluna: numa única linha os menus colapsam para "T...". Duas
        // linhas, com os menus no tamanho natural (fixedSize) dentro de um
        // scroll horizontal, garantem que nenhum rótulo seja truncado em
        // qualquer largura de janela.
        VStack(spacing: Theme.spacingS) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.spacingXS) {
                    kindMenu
                    statusMenu
                    tagMenu

                    if anyFilterActive {
                        Button {
                            withAnimation(Theme.Motion.ok(Theme.Motion.standard)) { clearFilters() }
                        } label: {
                            Label("Limpar filtros", systemImage: "xmark.circle.fill")
                                .font(Theme.captionFont)
                        }
                        .buttonStyle(.accessoryBar)
                        .help("Remover todos os filtros")
                        .accessibilityLabel("Limpar filtros")
                        .standardTransition()
                    }
                }
                .padding(.horizontal, Theme.spacingM)
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: anyFilterActive)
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

    private var kindMenu: some View {
        Menu {
            Picker("Tipo", selection: $kindFilter) {
                Text("Todos os tipos").tag(CaptureKind?.none)
                Divider()
                ForEach(CaptureKind.allCases, id: \.self) { kind in
                    Label(NoteUI.kindLabel(kind), systemImage: kind.symbolName)
                        .tag(CaptureKind?.some(kind))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            filterChip(
                icon: kindFilter?.symbolName ?? "square.grid.2x2",
                title: kindFilter.map(NoteUI.kindLabel) ?? "Tipo",
                active: kindFilter != nil,
                count: kindFilter.map { k in scoped.filter { $0.kind == k }.count }
            )
        }
        .menuStyle(.button)
        .buttonStyle(.accessoryBar)
        .fixedSize()
        .help("Filtrar por tipo")
        .accessibilityLabel("Filtrar por tipo")
    }

    private var statusMenu: some View {
        Menu {
            Picker("Status", selection: $statusFilter) {
                Text("Todos os estados").tag(NoteStatus?.none)
                Divider()
                ForEach(NoteStatus.allCases, id: \.self) { st in
                    Label(NoteUI.statusLabel(st), systemImage: statusSymbol(st))
                        .tag(NoteStatus?.some(st))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            filterChip(
                icon: statusFilter.map(statusSymbol) ?? "circle.dashed",
                title: statusFilter.map(NoteUI.statusLabel) ?? "Estado",
                active: statusFilter != nil,
                count: statusFilter.map { st in scoped.filter { $0.status == st }.count }
            )
        }
        .menuStyle(.button)
        .buttonStyle(.accessoryBar)
        .fixedSize()
        .help("Filtrar por estado")
        .accessibilityLabel("Filtrar por estado")
    }

    private var tagMenu: some View {
        Menu {
            Picker("Etiqueta", selection: $tagFilter) {
                Text("Todas as etiquetas").tag(String?.none)
                Divider()
                ForEach(store.allTags(), id: \.self) { tag in
                    Text("#\(tag)").tag(String?.some(tag))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            filterChip(
                icon: "tag",
                title: tagFilter.map { "#\($0)" } ?? "Etiqueta",
                active: tagFilter != nil,
                count: tagFilter.map { t in scoped.filter { $0.tags.contains(t) }.count }
            )
        }
        .menuStyle(.button)
        .buttonStyle(.accessoryBar)
        .fixedSize()
        .help("Filtrar por etiqueta")
        .accessibilityLabel("Filtrar por etiqueta")
    }

    /// Rótulo compacto de menu de filtro: ícone + rótulo, e contagem de notas
    /// correspondentes quando o filtro está ativo.
    private func filterChip(icon: String, title: String, active: Bool, count: Int?) -> some View {
        HStack(spacing: Theme.spacingXS) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
            Text(title)
                .font(Theme.captionFont)
            if active, let count {
                Text("\(count)")
                    .font(Theme.captionFont)
                    .monospacedDigit()
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            }
        }
        .foregroundStyle(active ? Color.accentColor : Color.primary)
    }

    private func statusSymbol(_ status: NoteStatus) -> String {
        switch status {
        case .open: return "circle"
        case .done: return "checkmark.circle"
        case .snoozed: return "clock"
        case .archived: return "archivebox"
        case .cancelled: return "xmark.circle"
        }
    }

    // MARK: Dados

    /// Notas do escopo atual, antes dos filtros — base para as contagens dos menus.
    private var scoped: [Note] {
        scope == .inbox
            ? store.notes.filter { $0.status == .open || $0.status == .snoozed }
            : store.notes
    }

    private var filtered: [Note] {
        var result = scoped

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
            if anyFilterActive {
                // Estado vazio que ensina: o problema são os filtros, não o app.
                EmptyStateView(
                    symbol: "line.3.horizontal.decrease.circle",
                    title: "Nada com esses filtros",
                    message: "Ajuste os filtros acima ou limpe todos para voltar a ver suas notas.",
                    actionLabel: "Limpar filtros",
                    action: { withAnimation(Theme.Motion.ok(Theme.Motion.standard)) { clearFilters() } }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EmptyStateView(
                    symbol: scope == .inbox ? "tray" : "note.text",
                    title: scope == .inbox ? "Entrada vazia" : "Nenhuma nota",
                    message: L10n.t("empty.notes")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if sort == .due {
            List(selection: $env.selectedNoteID) {
                ForEach(groups, id: \.key) { group in
                    Section {
                        ForEach(group.notes) { note in
                            rowView(note)
                        }
                    } header: {
                        dayHeaderView(group.key, count: group.notes.count)
                    }
                }
            }
            .listStyle(.inset)
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: all.map(\.id))
        } else {
            List(selection: $env.selectedNoteID) {
                ForEach(all) { note in
                    rowView(note)
                }
            }
            .listStyle(.inset)
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: all.map(\.id))
        }
    }

    /// Cabeçalho de dia pequeno em caixa alta, com contagem discreta.
    private func dayHeaderView(_ day: Date?, count: Int) -> some View {
        HStack(spacing: Theme.spacingXS) {
            Text(NoteUI.dayHeader(day))
            Text("\(count)")
                .monospacedDigit()
                .opacity(0.7)
        }
        .font(Theme.captionFont)
        .foregroundStyle(.secondary)
        .textCase(.uppercase)
        .kerning(0.5)
    }

    private func rowView(_ note: Note) -> some View {
        NoteRow(note: note)
            .tag(note.id)
            .contextMenu { contextMenu(for: note) }
            .listRowSeparator(.hidden)
            // Substitui o realce padrão do List por um fundo accent suave —
            // seleção legível sem inverter as cores do texto.
            .listRowBackground(
                RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                    .fill(Color.accentColor.opacity(env.selectedNoteID == note.id ? 0.12 : 0))
                    .padding(.horizontal, Theme.spacingS)
            )
            .standardTransition()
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
    @State private var checkboxHovering = false

    private var isDone: Bool { note.status == .done || note.status == .cancelled }

    var body: some View {
        HStack(alignment: .center, spacing: Theme.spacingM) {
            checkbox

            KindIcon(kind: note.kind)

            VStack(alignment: .leading, spacing: 2) {
                Text(note.title.isEmpty ? "(sem título)" : note.title)
                    .font(Theme.titleFont)
                    .lineLimit(1)
                    .strikethrough(isDone, color: .secondary)
                    .foregroundStyle(isDone ? Color.secondary : Color.primary)

                metadataLine
            }
            // Concluída esmaece inteira — o olho pula direto para o que resta.
            .opacity(isDone ? 0.6 : 1)
            // O título vence a disputa por espaço: pílulas e badges se ajustam,
            // texto truncado cedo é o pior desperdício de largura numa lista.
            .layoutPriority(1)

            Spacer(minLength: Theme.spacingXS)

            if note.needsReview {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                    .help("Faltam informações nesta nota")
                    .accessibilityLabel("Precisa de revisão")
            }

            // fixedSize: pílula e badges NUNCA comprimem — sem isso, dar
            // prioridade de layout ao título faz o texto da pílula quebrar na
            // vertical, um caractere por linha.
            priorityPill
                .fixedSize()

            ProviderBadges(refs: note.externalRefs)
                .fixedSize()
        }
        .padding(.vertical, 4)
        .padding(.horizontal, Theme.spacingXS)
        .contentShape(Rectangle())
        .hoverHighlight(radius: Theme.radiusM)
        // Um só gatilho anima o conjunto: checkbox preenche, título risca,
        // linha esmaece — tudo no mesmo ritmo (Motion.standard).
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: isDone)
    }

    // MARK: Checkbox circular

    private var checkbox: some View {
        Button {
            NoteActions.setDone(note, done: !isDone, env: env)
        } label: {
            ZStack {
                Circle()
                    .strokeBorder(
                        checkboxHovering ? Color.secondary : Color.secondary.opacity(0.5),
                        lineWidth: 1.5
                    )
                    .opacity(isDone ? 0 : 1)
                Circle()
                    .fill(Color.green)
                    .scaleEffect(isDone ? 1 : 0.3)
                    .opacity(isDone ? 1 : 0)
                Image(systemName: "checkmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
                    .scaleEffect(isDone ? 1 : 0.3)
                    .opacity(isDone ? 1 : 0)
            }
            .frame(width: 16, height: 16)
            .padding(2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { checkboxHovering = inside }
        }
        .help(isDone ? "Reabrir" : L10n.t("action.done"))
        .accessibilityLabel(isDone ? "Reabrir" : L10n.t("action.done"))
    }

    // MARK: Metadados (uma linha: quando · local · pessoas)

    @ViewBuilder
    private var metadataLine: some View {
        let trailing = trailingMeta
        let hasDate = note.dueDate != nil
        if hasDate || !trailing.isEmpty || !note.body.isEmpty {
            HStack(spacing: Theme.spacingXS) {
                if let due = note.dueDate {
                    HStack(spacing: 3) {
                        if isOverdue(due) {
                            // Ponto vermelho: atrasado salta à vista mesmo de relance.
                            Circle().fill(Color.red).frame(width: 5, height: 5)
                        }
                        Text(Fmt.relative(due))
                            .foregroundStyle(isOverdue(due) ? Color.red : Color.secondary)
                    }
                    .layoutPriority(1)
                }
                if !trailing.isEmpty {
                    Text((hasDate ? "· " : "") + trailing.joined(separator: " · "))
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if !hasDate, !note.body.isEmpty {
                    Text(note.body)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .font(Theme.captionFont)
            .foregroundStyle(.secondary)
        }
    }

    /// Pedaços textuais depois da data: adiado, local, pessoas, etiquetas.
    private var trailingMeta: [String] {
        var parts: [String] = []
        if let snoozed = note.snoozedUntil, note.status == .snoozed {
            parts.append("adiado \(Fmt.relative(snoozed))")
        }
        if let location = note.location, !location.isEmpty {
            parts.append(location)
        }
        if !note.people.isEmpty {
            let shown = note.people.prefix(2).joined(separator: ", ")
            let extra = note.people.count - 2
            parts.append(extra > 0 ? "\(shown) +\(extra)" : shown)
        }
        if !note.tags.isEmpty {
            parts.append(note.tags.prefix(2).map { "#\($0)" }.joined(separator: " "))
        }
        return parts
    }

    // MARK: Pílula de prioridade (só quando difere do normal)

    @ViewBuilder
    private var priorityPill: some View {
        if note.priority != .normal, note.priority != .none {
            let color = Theme.color(for: note.priority)
            HStack(spacing: 3) {
                Image(systemName: NoteUI.prioritySymbol(note.priority) ?? "arrow.down")
                    .font(.system(size: 8, weight: .bold))
                Text(NoteUI.priorityLabel(note.priority))
                    .font(Theme.captionFont)
            }
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .help(NoteUI.priorityLabel(note.priority))
            .accessibilityLabel("Prioridade \(NoteUI.priorityLabel(note.priority))")
        }
    }

    private func isOverdue(_ date: Date) -> Bool {
        !isDone && date < Date()
    }
}

/// Selinhos indicando em quais provedores a nota já foi publicada.
struct ProviderBadges: View {
    let refs: [ExternalRef]
    var iconSize: CGFloat = 11

    var body: some View {
        HStack(spacing: 3) {
            ForEach(refs) { ref in
                Image(systemName: NoteUI.providerSymbol(ref.provider))
                    .font(.system(size: iconSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.secondary.opacity(0.10))
                    )
                    .help("\(ref.provider.displayName) · \(Fmt.full.string(from: ref.syncedAt))")
                    .accessibilityLabel("Sincronizado com \(ref.provider.displayName)")
            }
        }
    }
}
