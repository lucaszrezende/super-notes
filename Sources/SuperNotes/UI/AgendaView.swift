import SwiftUI
import AppKit

// MARK: - Agenda (dia / semana / mês)

struct AgendaView: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        AgendaContent(store: env.noteStore)
    }
}

private enum AgendaMode: String, CaseIterable, Identifiable {
    case day, week, month
    var id: String { rawValue }
    var title: String {
        switch self {
        case .day: return "Dia"
        case .week: return "Semana"
        case .month: return "Mês"
        }
    }
}

/// Item unificado da agenda: pode vir de uma nota local ou de um calendário externo.
private struct AgendaItem: Identifiable, Hashable {
    var id: String
    var title: String
    var start: Date
    var end: Date
    var isAllDay: Bool
    var noteID: UUID?
    var externalURL: String?
    var subtitle: String?
    var isExternal: Bool
    var tint: Color
}

/// Item já posicionado em coluna, para blocos simultâneos não se sobreporem.
private struct PlacedItem: Identifiable {
    var id: String { item.id }
    var item: AgendaItem
    var column: Int
    var columnCount: Int
}

private let agendaHourHeight: CGFloat = 46
private let agendaGutter: CGFloat = 54

// MARK: - Conteúdo

private struct AgendaContent: View {
    @ObservedObject var store: NoteStore
    @EnvironmentObject private var env: AppEnvironment

    @State private var mode: AgendaMode = .week
    @State private var anchor: Date = Date()
    @State private var external: [ExternalEvent] = []
    @State private var isLoadingExternal: Bool = false

    private var calendar: Calendar { Calendar.current }

    // MARK: Intervalo visível

    private var range: (start: Date, end: Date) {
        let cal = calendar
        switch mode {
        case .day:
            let start = cal.startOfDay(for: anchor)
            return (start, cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400))
        case .week:
            let start = cal.dateInterval(of: .weekOfYear, for: anchor)?.start ?? cal.startOfDay(for: anchor)
            return (start, cal.date(byAdding: .day, value: 7, to: start) ?? start.addingTimeInterval(7 * 86_400))
        case .month:
            let start = cal.dateInterval(of: .month, for: anchor)?.start ?? cal.startOfDay(for: anchor)
            let end = cal.date(byAdding: .month, value: 1, to: start) ?? start.addingTimeInterval(31 * 86_400)
            return (start, end)
        }
    }

    /// Chave estável do intervalo — dispara o recarregamento dos eventos externos.
    private var rangeKey: String {
        "\(mode.rawValue)|\(Int(range.start.timeIntervalSince1970))|\(Int(range.end.timeIntervalSince1970))"
    }

    // MARK: Fusão de notas + eventos externos

    private var items: [AgendaItem] {
        let r = range
        let notes = store.scheduled(from: r.start, to: r.end)
            .filter { $0.status != .cancelled && $0.status != .archived }

        var result: [AgendaItem] = notes.compactMap { note in
            guard let due = note.dueDate else { return nil }
            let end = note.effectiveEnd ?? due.addingTimeInterval(1800)
            return AgendaItem(
                id: "note-\(note.id.uuidString)",
                title: note.title.isEmpty ? "(sem título)" : note.title,
                start: due,
                end: max(end, due.addingTimeInterval(600)),
                isAllDay: note.isAllDay,
                noteID: note.id,
                externalURL: nil,
                subtitle: note.location,
                isExternal: false,
                tint: Theme.accent(for: note.kind)
            )
        }

        // Evita mostrar duas vezes o mesmo compromisso: a nota local já
        // representa o evento que ela mesma criou no calendário.
        var ownIdentifiers = Set<String>()
        for note in notes { for ref in note.externalRefs { ownIdentifiers.insert(ref.identifier) } }

        for event in external where !ownIdentifiers.contains(event.id) {
            let end = event.end ?? event.start.addingTimeInterval(3600)
            result.append(AgendaItem(
                id: "ext-\(event.provider.rawValue)-\(event.id)",
                title: event.title,
                start: event.start,
                end: max(end, event.start.addingTimeInterval(600)),
                isAllDay: event.isAllDay,
                noteID: nil,
                externalURL: event.url,
                subtitle: event.location ?? event.calendarName,
                isExternal: true,
                tint: .blue
            ))
        }

        return result.sorted { $0.start < $1.start }
    }

    private var days: [Date] {
        let cal = calendar
        let r = range
        switch mode {
        case .day: return [cal.startOfDay(for: anchor)]
        case .week: return (0..<7).compactMap { cal.date(byAdding: .day, value: $0, to: r.start) }
        case .month: return monthGridDays()
        }
    }

    /// Grade do mês alinhada à semana (inclui dias vizinhos para completar linhas).
    private func monthGridDays() -> [Date] {
        let cal = calendar
        let r = range
        guard let gridStart = cal.dateInterval(of: .weekOfYear, for: r.start)?.start else { return [] }
        var result: [Date] = []
        var cursor = gridStart
        // No máximo 6 semanas cobrem qualquer mês.
        for _ in 0..<42 {
            result.append(cursor)
            guard let next = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
            if cursor >= r.end, cal.component(.weekday, from: cursor) == cal.firstWeekday { break }
        }
        return result
    }

    // MARK: Corpo

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            content
        }
        .task(id: rangeKey) {
            await loadExternal()
        }
    }

    private func loadExternal() async {
        let r = range
        isLoadingExternal = true
        let events = await env.sync.upcoming(from: r.start, to: r.end)
        guard !Task.isCancelled else { return }
        external = events
        isLoadingExternal = false
    }

    // MARK: Barra de navegação

    private var toolbar: some View {
        HStack(spacing: Theme.spacingM) {
            Button { step(-1) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Período anterior")
            Button("Hoje") { anchor = Date() }
            Button { step(1) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Próximo período")

            Text(rangeTitle)
                .font(Theme.titleFont)
                .padding(.leading, Theme.spacingS)

            if isLoadingExternal {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Carregando calendários")
            }

            Spacer()

            Picker("Visão", selection: $mode) {
                ForEach(AgendaMode.allCases) { m in Text(m.title).tag(m) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 240)
        }
        .padding(.horizontal, Theme.spacingM)
        .padding(.vertical, Theme.spacingS)
    }

    private var rangeTitle: String {
        let cal = calendar
        let r = range
        switch mode {
        case .day:
            return Fmt.weekdayLong.string(from: r.start).capitalized
        case .week:
            let last = cal.date(byAdding: .day, value: 6, to: r.start) ?? r.start
            return "\(Fmt.dayMonth.string(from: r.start)) – \(Fmt.dayMonth.string(from: last))"
        case .month:
            let f = DateFormatter()
            f.setLocalizedDateFormatFromTemplate("MMMM yyyy")
            return f.string(from: r.start).capitalized
        }
    }

    private func step(_ direction: Int) {
        let cal = calendar
        let component: Calendar.Component
        let amount: Int
        switch mode {
        case .day: component = .day; amount = direction
        case .week: component = .day; amount = 7 * direction
        case .month: component = .month; amount = direction
        }
        if let next = cal.date(byAdding: component, value: amount, to: anchor) { anchor = next }
    }

    // MARK: Conteúdo por modo

    @ViewBuilder
    private var content: some View {
        let all = items
        switch mode {
        case .day, .week:
            if all.isEmpty && !isLoadingExternal {
                EmptyStateView(
                    symbol: "calendar",
                    title: "Agenda livre",
                    message: L10n.t("empty.agenda")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TimeGridView(days: days, items: all, onSelect: select)
            }
        case .month:
            MonthGridView(days: days, monthStart: range.start, items: all) { day in
                anchor = day
                mode = .day
            }
        }
    }

    private func select(_ item: AgendaItem) {
        if let noteID = item.noteID, let note = store.note(id: noteID) {
            NoteActions.open(note, env: env)
        } else if let raw = item.externalURL, let url = URL(string: raw) {
            if !NSWorkspace.shared.open(url) {
                env.show(Toast.warning("Não foi possível abrir o evento", raw))
            }
        }
    }
}

// MARK: - Grade horária (dia e semana)

private struct TimeGridView: View {
    let days: [Date]
    let items: [AgendaItem]
    let onSelect: (AgendaItem) -> Void

    private var calendar: Calendar { Calendar.current }

    private func timed(for day: Date) -> [AgendaItem] {
        let start = calendar.startOfDay(for: day)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return [] }
        return items.filter { !$0.isAllDay && $0.start < end && $0.end > start }
    }

    private func allDay(for day: Date) -> [AgendaItem] {
        let start = calendar.startOfDay(for: day)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return [] }
        return items.filter { $0.isAllDay && $0.start < end && $0.end > start }
    }

    var body: some View {
        GeometryReader { geo in
            let dayWidth = max(80, (geo.size.width - agendaGutter) / CGFloat(max(days.count, 1)))

            VStack(spacing: 0) {
                headerRow(dayWidth: dayWidth)
                Divider()
                allDayRow(dayWidth: dayWidth)
                Divider()
                ScrollView(.vertical) {
                    ZStack(alignment: .topLeading) {
                        hourLines(width: geo.size.width)
                        ForEach(Array(days.enumerated()), id: \.element) { index, day in
                            ForEach(place(timed(for: day), day: day)) { placed in
                                block(placed, day: day, dayIndex: index, dayWidth: dayWidth)
                            }
                        }
                        nowIndicator(width: geo.size.width, dayWidth: dayWidth)
                    }
                    .frame(height: agendaHourHeight * 24)
                    .padding(.bottom, Theme.spacingL)
                }
            }
        }
    }

    // MARK: Cabeçalhos

    private func headerRow(dayWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: agendaGutter)
            ForEach(days, id: \.self) { day in
                VStack(spacing: 1) {
                    Text(shortWeekday(day))
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                    Text("\(calendar.component(.day, from: day))")
                        .font(.system(size: 15, weight: calendar.isDateInToday(day) ? .bold : .regular, design: .rounded))
                        .foregroundStyle(calendar.isDateInToday(day) ? Color.accentColor : Color.primary)
                }
                .frame(width: dayWidth)
                .padding(.vertical, Theme.spacingXS)
            }
        }
    }

    private func shortWeekday(_ day: Date) -> String {
        let symbols = calendar.shortWeekdaySymbols
        let index = calendar.component(.weekday, from: day) - 1
        return index >= 0 && index < symbols.count ? symbols[index].capitalized : ""
    }

    @ViewBuilder
    private func allDayRow(dayWidth: CGFloat) -> some View {
        let anyAllDay = days.contains { !allDay(for: $0).isEmpty }
        if anyAllDay {
            HStack(spacing: 0) {
                Text("dia inteiro")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .frame(width: agendaGutter, alignment: .trailing)
                    .padding(.trailing, Theme.spacingXS)
                ForEach(days, id: \.self) { day in
                    VStack(spacing: 2) {
                        ForEach(allDay(for: day)) { item in
                            Button { onSelect(item) } label: {
                                Text(item.title)
                                    .font(Theme.captionFont)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 2)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .fill(item.tint.opacity(item.isExternal ? 0.22 : 0.32))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(width: dayWidth)
                    .padding(.vertical, 2)
                }
            }
        }
    }

    // MARK: Grade

    private func hourLines(width: CGFloat) -> some View {
        ForEach(0..<25, id: \.self) { hour in
            ZStack(alignment: .topLeading) {
                Path { path in
                    path.move(to: CGPoint(x: agendaGutter, y: 0))
                    path.addLine(to: CGPoint(x: max(width, agendaGutter), y: 0))
                }
                .stroke(Color.secondary.opacity(hour % 6 == 0 ? 0.28 : 0.14), lineWidth: 1)

                if hour < 24 {
                    Text(String(format: "%02d:00", hour))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: agendaGutter - 6, alignment: .trailing)
                        .offset(y: -6)
                }
            }
            .frame(height: 1, alignment: .topLeading)
            .offset(y: CGFloat(hour) * agendaHourHeight)
        }
    }

    @ViewBuilder
    private func nowIndicator(width: CGFloat, dayWidth: CGFloat) -> some View {
        if let index = days.firstIndex(where: { calendar.isDateInToday($0) }) {
            let now = Date()
            let minutes = CGFloat(calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now))
            let x = agendaGutter + CGFloat(index) * dayWidth
            Rectangle()
                .fill(Color.red.opacity(0.85))
                .frame(width: dayWidth, height: 1.5)
                .offset(x: x, y: minutes / 60 * agendaHourHeight)
                .accessibilityHidden(true)
        }
    }

    // MARK: Blocos

    private func block(_ placed: PlacedItem, day: Date, dayIndex: Int, dayWidth: CGFloat) -> some View {
        let dayStart = calendar.startOfDay(for: day)
        let clampedStart = max(placed.item.start, dayStart)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
        let clampedEnd = min(placed.item.end, dayEnd)

        let offsetMinutes = clampedStart.timeIntervalSince(dayStart) / 60
        let durationMinutes = max(15, clampedEnd.timeIntervalSince(clampedStart) / 60)

        let laneWidth = (dayWidth - 6) / CGFloat(max(placed.columnCount, 1))
        let x = agendaGutter + CGFloat(dayIndex) * dayWidth + CGFloat(placed.column) * laneWidth + 3
        let y = CGFloat(offsetMinutes) / 60 * agendaHourHeight
        let height = max(20, CGFloat(durationMinutes) / 60 * agendaHourHeight - 2)

        return Button { onSelect(placed.item) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(placed.item.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(height > 34 ? 2 : 1)
                if height > 44 {
                    Text(Fmt.time.string(from: placed.item.start))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    if let subtitle = placed.item.subtitle, !subtitle.isEmpty, height > 60 {
                        Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .frame(width: max(24, laneWidth - 2), height: height, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .fill(placed.item.tint.opacity(placed.item.isExternal ? 0.16 : 0.28))
            )
            .overlay(alignment: .leading) {
                // Barra lateral distingue nota local (sólida) de evento externo (tracejada).
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(placed.item.tint.opacity(placed.item.isExternal ? 0.5 : 1.0))
                    .frame(width: 3)
            }
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .strokeBorder(placed.item.tint.opacity(0.45),
                                  style: StrokeStyle(lineWidth: 1, dash: placed.item.isExternal ? [3, 2] : []))
            )
        }
        .buttonStyle(.plain)
        .help("\(placed.item.title) · \(Fmt.full.string(from: placed.item.start))")
        .offset(x: x, y: y)
    }

    /// Empacota blocos simultâneos em colunas paralelas.
    private func place(_ input: [AgendaItem], day: Date) -> [PlacedItem] {
        let sorted = input.sorted { $0.start < $1.start }
        var result: [PlacedItem] = []
        var cluster: [AgendaItem] = []
        var clusterEnd: Date?

        func flush() {
            guard !cluster.isEmpty else { return }
            var lanes: [Date] = []          // fim ocupado de cada coluna
            var assignment: [Int] = []
            for item in cluster {
                if let lane = lanes.firstIndex(where: { $0 <= item.start }) {
                    lanes[lane] = item.end
                    assignment.append(lane)
                } else {
                    lanes.append(item.end)
                    assignment.append(lanes.count - 1)
                }
            }
            for (index, item) in cluster.enumerated() {
                result.append(PlacedItem(item: item, column: assignment[index], columnCount: lanes.count))
            }
            cluster.removeAll()
            clusterEnd = nil
        }

        for item in sorted {
            if let end = clusterEnd, item.start >= end {
                flush()
            }
            cluster.append(item)
            clusterEnd = max(clusterEnd ?? item.end, item.end)
        }
        flush()
        return result
    }
}

// MARK: - Grade do mês

private struct MonthGridView: View {
    let days: [Date]
    let monthStart: Date
    let items: [AgendaItem]
    let onSelectDay: (Date) -> Void

    private var calendar: Calendar { Calendar.current }

    private var itemsByDay: [Date: [AgendaItem]] {
        Dictionary(grouping: items) { calendar.startOfDay(for: $0.start) }
    }

    var body: some View {
        let buckets = itemsByDay
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(orderedWeekdaySymbols(), id: \.self) { symbol in
                    Text(symbol)
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.vertical, Theme.spacingXS)
            Divider()

            GeometryReader { geo in
                let rows = max(1, Int((Double(days.count) / 7.0).rounded(.up)))
                let cellHeight = max(64, geo.size.height / CGFloat(rows))
                ScrollView(.vertical) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 1), count: 7), spacing: 1) {
                        ForEach(days, id: \.self) { day in
                            cell(day: day, dayItems: buckets[calendar.startOfDay(for: day)] ?? [], height: cellHeight)
                        }
                    }
                    .padding(1)
                }
            }
        }
    }

    private func orderedWeekdaySymbols() -> [String] {
        let symbols = calendar.shortWeekdaySymbols
        guard symbols.count == 7 else { return symbols }
        let first = calendar.firstWeekday - 1
        return (0..<7).map { symbols[($0 + first) % 7].capitalized }
    }

    private func cell(day: Date, dayItems: [AgendaItem], height: CGFloat) -> some View {
        let inMonth = calendar.isDate(day, equalTo: monthStart, toGranularity: .month)
        let isToday = calendar.isDateInToday(day)

        return Button { onSelectDay(day) } label: {
            VStack(alignment: .leading, spacing: Theme.spacingXS) {
                HStack {
                    Text("\(calendar.component(.day, from: day))")
                        .font(.system(size: 12, weight: isToday ? .bold : .regular, design: .rounded))
                        .foregroundStyle(isToday ? Color.white : (inMonth ? Color.primary : Color.secondary))
                        .padding(4)
                        .background(
                            Circle().fill(isToday ? Color.accentColor : Color.clear)
                        )
                    Spacer()
                    if dayItems.count > 4 {
                        Text("+\(dayItems.count - 4)")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                }

                // Pontinhos: um por item, até 4, para dar a densidade do dia.
                HStack(spacing: 3) {
                    ForEach(dayItems.prefix(4)) { item in
                        Circle()
                            .fill(item.tint.opacity(item.isExternal ? 0.55 : 1.0))
                            .frame(width: 6, height: 6)
                    }
                }

                if let first = dayItems.first {
                    Text(first.title)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(Theme.spacingXS)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .fill(inMonth ? Color.secondary.opacity(0.07) : Color.secondary.opacity(0.03))
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(Fmt.weekdayLong.string(from: day)) — \(dayItems.count) item(ns)")
    }
}
