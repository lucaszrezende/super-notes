import SwiftUI
import AppKit
import Combine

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

/// Cinza-azulado para eventos de calendários externos — presença discreta,
/// nunca competindo com as cores dos tipos locais. Derivado das cores
/// dinâmicas do sistema (cinza puxado ao azul) em vez de RGB fixo: acompanha
/// aparência clara/escura e mantém a paleta num só lugar.
private var externalTint: Color {
    let base = NSColor.systemGray.blended(withFraction: 0.25, of: .systemBlue) ?? .systemGray
    return Color(nsColor: base)
}

/// Accent do tipo com saturação reduzida (85%) — blocos grandes de cor pura
/// cansam o olho; a versão levemente dessaturada mantém a identidade sem gritar.
private func agendaTint(for kind: CaptureKind) -> Color {
    let base = NSColor(Theme.accent(for: kind))
    guard let srgb = base.usingColorSpace(.sRGB) else { return Theme.accent(for: kind) }
    var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    srgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
    return Color(hue: h, saturation: s * 0.85, brightness: b, opacity: a)
}

/// "MMMM yyyy" cacheado — DateFormatter é caro demais para criar em body.
private let monthYearFmt: DateFormatter = {
    let f = DateFormatter()
    f.setLocalizedDateFormatFromTemplate("MMMM yyyy")
    return f
}()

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

    /// Chave estável do intervalo — dispara o recarregamento dos eventos externos
    /// e a transição de conteúdo ao navegar entre períodos.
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
                tint: agendaTint(for: note.kind)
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
                tint: externalTint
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
        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) {
            external = events
            isLoadingExternal = false
        }
    }

    // MARK: Barra de navegação

    private var toolbar: some View {
        HStack(spacing: Theme.spacingM) {
            Button { step(-1) } label: { Image(systemName: "chevron.left") }
                .help("Período anterior")
                .accessibilityLabel("Período anterior")
            Button("Hoje") { goToToday() }
                .help("Ir para hoje")
            Button { step(1) } label: { Image(systemName: "chevron.right") }
                .help("Próximo período")
                .accessibilityLabel("Próximo período")

            Text(rangeTitle)
                .font(Theme.titleFont)
                .monospacedDigit()
                .padding(.leading, Theme.spacingS)

            if isLoadingExternal {
                ProgressView()
                    .controlSize(.small)
                    .help("Carregando calendários externos")
                    .accessibilityLabel("Carregando calendários")
                    .standardTransition()
            }

            Spacer()

            Picker("Visão", selection: $mode.animation(Theme.Motion.ok(Theme.Motion.standard))) {
                ForEach(AgendaMode.allCases) { m in Text(m.title).tag(m) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 240)
        }
        .padding(.horizontal, Theme.spacingM)
        .padding(.vertical, Theme.spacingS)
        .animation(Theme.Motion.ok(Theme.Motion.quick), value: isLoadingExternal)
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
            return monthYearFmt.string(from: r.start).capitalized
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
        if let next = cal.date(byAdding: component, value: amount, to: anchor) {
            withAnimation(Theme.Motion.ok(Theme.Motion.standard)) { anchor = next }
        }
    }

    private func goToToday() {
        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) { anchor = Date() }
    }

    // MARK: Conteúdo por modo

    private var content: some View {
        // ZStack + id(rangeKey): trocar de período remove a grade antiga e insere
        // a nova com a transição padrão — a navegação "respira" em vez de piscar.
        ZStack {
            switch mode {
            case .day, .week:
                TimeGridView(
                    days: days,
                    items: items,
                    showLoadingPlaceholder: isLoadingExternal && external.isEmpty,
                    onSelect: select
                )
                .id(rangeKey)
                .standardTransition()
            case .month:
                MonthGridView(days: days, monthStart: range.start, items: items) { day in
                    withAnimation(Theme.Motion.ok(Theme.Motion.standard)) {
                        anchor = day
                        mode = .day
                    }
                }
                .id(rangeKey)
                .standardTransition()
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: rangeKey)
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
    let showLoadingPlaceholder: Bool
    let onSelect: (AgendaItem) -> Void

    /// Relógio da linha "agora" — atualizado a cada minuto.
    @State private var now = Date()
    /// Bloco sob o cursor sobe acima dos vizinhos (zIndex) enquanto elevado.
    @State private var hoveredID: String?

    private let ticker = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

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
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        ZStack(alignment: .topLeading) {
                            // Âncoras invisíveis por hora — permitem rolar até a
                            // hora atual ao abrir, sem depender de offsets.
                            VStack(spacing: 0) {
                                ForEach(0..<24, id: \.self) { hour in
                                    Color.clear
                                        .frame(height: agendaHourHeight)
                                        .id("agenda-hour-\(hour)")
                                }
                            }
                            hourLines(width: geo.size.width)
                            loadingPlaceholders(dayWidth: dayWidth)
                            ForEach(Array(days.enumerated()), id: \.element) { index, day in
                                ForEach(place(timed(for: day), day: day)) { placed in
                                    block(placed, day: day, dayIndex: index, dayWidth: dayWidth)
                                        .zIndex(hoveredID == placed.id ? 2 : 1)
                                }
                            }
                            nowIndicator(width: geo.size.width, dayWidth: dayWidth)
                                .zIndex(3)
                        }
                        .frame(height: agendaHourHeight * 24)
                        .padding(.bottom, Theme.spacingL)
                    }
                    .onAppear {
                        // Abre já mostrando o contexto da hora atual, não 00:00.
                        let target = max(0, calendar.component(.hour, from: now) - 2)
                        proxy.scrollTo("agenda-hour-\(target)", anchor: .top)
                    }
                }
            }
            .overlay {
                // Estado vazio do período: mensagem pequena e central em cima da
                // grade — a grade continua visível, nunca um buraco seco.
                if items.isEmpty && !showLoadingPlaceholder {
                    HStack(spacing: Theme.spacingXS) {
                        Image(systemName: "calendar")
                            .font(Theme.captionFont)
                        Text("Nada na agenda")
                            .font(Theme.captionFont)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.spacingM)
                    .padding(.vertical, Theme.spacingS)
                    .background(Capsule(style: .continuous).fill(.thinMaterial))
                    .allowsHitTesting(false)
                    .standardTransition()
                }
            }
        }
        .onReceive(ticker) { now = $0 }
    }

    // MARK: Cabeçalhos

    private func headerRow(dayWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            // height: 1 — Color só com largura fixada é GULOSO em altura e
            // disputava o espaço vertical com a grade: o cabeçalho inteiro
            // inchava e os dias flutuavam centralizados num vão gigante.
            Color.clear.frame(width: agendaGutter, height: 1)
            ForEach(days, id: \.self) { day in
                let isToday = calendar.isDateInToday(day)
                VStack(spacing: 2) {
                    Text(shortWeekday(day))
                        .font(Theme.captionFont)
                        .foregroundStyle(isToday ? Color.accentColor : Color.secondary)
                    // Hoje ganha pílula accent no número — âncora visual imediata.
                    Text("\(calendar.component(.day, from: day))")
                        .font(.system(size: 15, weight: isToday ? .bold : .regular, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isToday ? Color.white : Color.primary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(isToday ? Color.accentColor : Color.clear)
                        )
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
                    // A calha tem largura fixa por projeto (alinha com as
                    // horas); o texto encolhe o necessário em vez de truncar.
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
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
                            .buttonStyle(PressableButtonStyle())
                            .hoverHighlight(radius: 4)
                            .help(tooltip(for: item))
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
                // Linhas hairline; a cada 6 h um traço levemente mais presente
                // para o olho se ancorar sem precisar ler os rótulos.
                Path { path in
                    path.move(to: CGPoint(x: agendaGutter, y: 0))
                    path.addLine(to: CGPoint(x: max(width, agendaGutter), y: 0))
                }
                .stroke(Color.secondary.opacity(hour % 6 == 0 ? 0.26 : 0.12), lineWidth: 1)

                if hour < 24 {
                    Text(String(format: "%02d:00", hour))
                        .font(Theme.captionFont)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: agendaGutter - 6, alignment: .trailing)
                        .offset(y: -6)
                }
            }
            .frame(height: 1, alignment: .topLeading)
            .offset(y: CGFloat(hour) * agendaHourHeight)
        }
    }

    /// Blocos-fantasma esmaecidos enquanto os calendários externos carregam —
    /// a grade nunca aparece "seca" para logo depois pipocar conteúdo.
    @ViewBuilder
    private func loadingPlaceholders(dayWidth: CGFloat) -> some View {
        if showLoadingPlaceholder {
            let columnIndex = days.firstIndex(where: { calendar.isDateInToday($0) }) ?? 0
            let x = agendaGutter + CGFloat(columnIndex) * dayWidth + 3
            let slots: [(hour: CGFloat, duration: CGFloat)] = [(9, 1), (11.5, 0.75), (14, 1.5)]
            ForEach(0..<slots.count, id: \.self) { index in
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .fill(Color.secondary.opacity(0.08))
                    .frame(width: max(24, dayWidth - 8), height: slots[index].duration * agendaHourHeight - 2)
                    .offset(x: x, y: slots[index].hour * agendaHourHeight)
                    .accessibilityHidden(true)
            }
        }
    }

    /// Linha "agora": atravessa a grade inteira esmaecida, ganha corpo na coluna
    /// de hoje e uma bolinha na borda do gutter — igual aos bons calendários.
    @ViewBuilder
    private func nowIndicator(width: CGFloat, dayWidth: CGFloat) -> some View {
        if let index = days.firstIndex(where: { calendar.isDateInToday($0) }) {
            let minutes = CGFloat(calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now))
            let y = minutes / 60 * agendaHourHeight
            Group {
                Rectangle()
                    .fill(Color.red.opacity(0.30))
                    .frame(width: max(width - agendaGutter, 0), height: 1)
                    .offset(x: agendaGutter, y: y)
                Rectangle()
                    .fill(Color.red)
                    .frame(width: dayWidth, height: 2)
                    .offset(x: agendaGutter + CGFloat(index) * dayWidth, y: y - 0.5)
                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
                    .offset(x: agendaGutter - 3.5, y: y - 3)
            }
            .accessibilityHidden(true)
        }
    }

    // MARK: Blocos

    private func tooltip(for item: AgendaItem) -> String {
        var lines = [item.title]
        if item.isAllDay {
            lines.append("Dia inteiro")
        } else {
            lines.append("\(Fmt.time.string(from: item.start)) – \(Fmt.time.string(from: item.end))")
        }
        if let subtitle = item.subtitle, !subtitle.isEmpty { lines.append(subtitle) }
        if item.isExternal { lines.append("Evento de calendário externo") }
        return lines.joined(separator: "\n")
    }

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

        return TimedBlockView(
            placed: placed,
            width: max(24, laneWidth - 2),
            height: height,
            tooltip: tooltip(for: placed.item),
            onSelect: onSelect,
            onHover: { inside in hoveredID = inside ? placed.id : nil }
        )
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

/// Bloco de compromisso na grade. View própria para o hover ter estado local:
/// elevação com sombra de cartão + leve crescimento, tudo no ritmo do Theme.
private struct TimedBlockView: View {
    let placed: PlacedItem
    let width: CGFloat
    let height: CGFloat
    let tooltip: String
    let onSelect: (AgendaItem) -> Void
    let onHover: (Bool) -> Void

    @State private var hovering = false

    private var item: AgendaItem { placed.item }

    var body: some View {
        Button { onSelect(item) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(Theme.captionFont.weight(.semibold))
                    .lineLimit(height > 34 ? 2 : 1)
                if height > 44 {
                    Text(Fmt.time.string(from: item.start))
                        .font(Theme.captionFont)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if let subtitle = item.subtitle, !subtitle.isEmpty, height > 60 {
                        Text(subtitle)
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .frame(width: width, height: height, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .fill(item.tint.opacity(fillOpacity))
            )
            .overlay(alignment: .leading) {
                // Barra lateral distingue nota local (sólida) de evento externo.
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(item.tint.opacity(item.isExternal ? 0.55 : 1.0))
                    .frame(width: 3)
            }
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .strokeBorder(item.tint.opacity(0.45),
                                  style: StrokeStyle(lineWidth: 1, dash: item.isExternal ? [3, 2] : []))
            )
            .shadow(color: hovering ? Theme.Elevation.card.color : .clear,
                    radius: Theme.Elevation.card.radius,
                    y: Theme.Elevation.card.y)
            .scaleEffect(hovering ? 1.02 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { hovering = inside }
            onHover(inside)
        }
        .help(tooltip)
        .accessibilityLabel("\(item.title), \(Fmt.full.string(from: item.start))")
    }

    private var fillOpacity: Double {
        if item.isExternal { return hovering ? 0.24 : 0.16 }
        return hovering ? 0.36 : 0.28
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
                            MonthCellView(
                                day: day,
                                dayItems: buckets[calendar.startOfDay(for: day)] ?? [],
                                inMonth: calendar.isDate(day, equalTo: monthStart, toGranularity: .month),
                                isToday: calendar.isDateInToday(day),
                                height: cellHeight,
                                onSelect: onSelectDay
                            )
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
}

/// Célula do mês: número no canto, até 3 pontinhos coloridos por tipo + "+N",
/// pílula accent no hoje, hover que convida ao clique (que desce para o Dia).
private struct MonthCellView: View {
    let day: Date
    let dayItems: [AgendaItem]
    let inMonth: Bool
    let isToday: Bool
    let height: CGFloat
    let onSelect: (Date) -> Void

    @State private var hovering = false

    private var calendar: Calendar { Calendar.current }

    var body: some View {
        Button { onSelect(day) } label: {
            VStack(alignment: .leading, spacing: Theme.spacingXS) {
                // Número no canto superior esquerdo; hoje com pílula accent.
                Text("\(calendar.component(.day, from: day))")
                    .font(.system(size: 12, weight: isToday ? .bold : .regular, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(isToday ? Color.white : (inMonth ? Color.primary : Color.secondary))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous).fill(isToday ? Color.accentColor : Color.clear)
                    )

                // Pontinhos: até 3, na cor do tipo; o excedente vira "+N".
                if !dayItems.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(dayItems.prefix(3)) { item in
                            Circle()
                                .fill(item.tint.opacity(item.isExternal ? 0.6 : 1.0))
                                .frame(width: 6, height: 6)
                        }
                        if dayItems.count > 3 {
                            Text("+\(dayItems.count - 3)")
                                .font(Theme.captionFont)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let first = dayItems.first {
                    Text(first.title)
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(Theme.spacingXS)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .fill(backgroundFill)
            )
        }
        .buttonStyle(PressableButtonStyle())
        .onHover { inside in
            withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { hovering = inside }
        }
        .help("\(Fmt.weekdayLong.string(from: day).capitalized) — abrir o dia")
        .accessibilityLabel("\(Fmt.weekdayLong.string(from: day)) — \(dayItems.count) item(ns)")
    }

    private var backgroundFill: Color {
        if hovering { return Color.secondary.opacity(inMonth ? 0.14 : 0.09) }
        return Color.secondary.opacity(inMonth ? 0.07 : 0.03)
    }
}
