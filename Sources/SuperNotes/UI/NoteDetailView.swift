import SwiftUI
import AVFoundation
import AppKit

// MARK: - Detalhe / edição de uma nota

/// Editor completo de uma nota, diagramado como documento: cabeçalho forte,
/// seções em cartões. Grava direto no `NoteStore` (com debounce nos campos de
/// texto) e, a cada gravação, reagenda a notificação e ressincroniza com os
/// provedores externos — o fluxo de persistência é idêntico ao anterior.
struct NoteDetailView: View {
    let note: Note

    @EnvironmentObject private var env: AppEnvironment

    @State private var draft: Note
    @State private var commitTask: Task<Void, Never>?
    @State private var newTagText: String = ""
    @State private var newPersonText: String = ""
    @State private var newChecklistItem: String = ""
    @State private var transcriptExpanded: Bool = false
    @State private var transcriptHovering: Bool = false
    @State private var confirmingDelete: Bool = false
    @StateObject private var audio = AudioPlayerModel()

    init(note: Note) {
        self.note = note
        _draft = State(initialValue: note)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingL) {
                header
                scheduleSection
                checklistSection
                bodySection
                contextSection
                if let attachment = draft.audio { audioSection(attachment) }
                if !draft.rawTranscript.isEmpty { transcriptSection }
                if !draft.externalRefs.isEmpty { refsSection }
                footer
            }
            .padding(Theme.spacingL)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: note.id) { reload(from: note) }
        .onDisappear { flushPendingCommit() }
    }

    // MARK: Recarregar quando a seleção muda

    private func reload(from source: Note) {
        flushPendingCommit()
        draft = source
        newTagText = ""
        newPersonText = ""
        newChecklistItem = ""
        transcriptExpanded = false
        audio.reset()
    }

    // MARK: Gravação

    /// Debounce para não gravar (e ressincronizar) a cada tecla digitada.
    private func scheduleCommit() {
        commitTask?.cancel()
        let snapshot = draft
        commitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            NoteActions.commit(snapshot, env: env)
        }
    }

    private func commitNow() {
        commitTask?.cancel()
        commitTask = nil
        NoteActions.commit(draft, env: env)
    }

    private func flushPendingCommit() {
        guard commitTask != nil else { return }
        commitTask?.cancel()
        commitTask = nil
        NoteActions.commit(draft, env: env)
    }

    // MARK: Cabeçalho

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(alignment: .center, spacing: Theme.spacingM) {
                KindIcon(kind: draft.kind, size: 36)

                VStack(alignment: .leading, spacing: 2) {
                    TextField("Título", text: $draft.title)
                        .textFieldStyle(.plain)
                        .font(.system(size: 18, weight: .semibold, design: .rounded))
                        .onChange(of: draft.title) { scheduleCommit() }
                        .onSubmit { commitNow() }
                        .accessibilityLabel("Título da nota")

                    // Linha de status + criação, discreta, sempre no mesmo lugar.
                    HStack(spacing: Theme.spacingXS) {
                        Circle()
                            .fill(Theme.color(for: draft.status))
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(NoteUI.statusLabel(draft.status))
                        Text("·").accessibilityHidden(true)
                        Text("criada \(Fmt.full.string(from: draft.createdAt))")
                            .monospacedDigit()
                    }
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                }
            }

            // Tipo / estado / prioridade continuam editáveis, mas compactos.
            HStack(spacing: Theme.spacingM) {
                Picker("Tipo", selection: $draft.kind) {
                    ForEach(CaptureKind.allCases, id: \.self) { kind in
                        Label(NoteUI.kindLabel(kind), systemImage: kind.symbolName).tag(kind)
                    }
                }
                .fixedSize()
                .onChange(of: draft.kind) { commitNow() }

                Picker("Estado", selection: $draft.status) {
                    ForEach(NoteStatus.allCases, id: \.self) { st in
                        Text(NoteUI.statusLabel(st)).tag(st)
                    }
                }
                .fixedSize()
                .onChange(of: draft.status) { commitNow() }

                Picker("Prioridade", selection: $draft.priority) {
                    ForEach(Priority.allCases, id: \.self) { p in
                        Text(NoteUI.priorityLabel(p)).tag(p)
                    }
                }
                .fixedSize()
                .onChange(of: draft.priority) { commitNow() }

                Spacer(minLength: 0)
            }
            .controlSize(.small)
            .font(Theme.bodyFont)

            if draft.needsReview {
                Label(reviewWarningText, systemImage: "exclamationmark.triangle")
                    .font(Theme.captionFont)
                    .foregroundStyle(.orange)
                    .standardTransition()
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: draft.needsReview)
    }

    private var reviewWarningText: String {
        let base = "Esta nota precisa de revisão"
        guard !draft.missingFields.isEmpty else { return base }
        return base + " — falta: " + draft.missingFields.joined(separator: ", ")
    }

    // MARK: Quando (data, duração, repetição, alarmes)

    private var hasDueDate: Binding<Bool> {
        Binding(
            get: { draft.dueDate != nil },
            set: { enabled in
                if enabled {
                    let cal = Calendar.current
                    let s = env.settingsStore.settings
                    let base = cal.date(bySettingHour: min(max(s.defaultTimeOfDayHour, 0), 23),
                                        minute: min(max(s.defaultTimeOfDayMinute, 0), 59),
                                        second: 0, of: Date()) ?? Date()
                    draft.dueDate = base > Date() ? base : base.addingTimeInterval(86_400)
                } else {
                    draft.dueDate = nil
                    draft.endDate = nil
                    draft.recurrence = nil
                }
                commitNow()
            }
        )
    }

    private var dueBinding: Binding<Date> {
        Binding(
            get: { draft.dueDate ?? Date() },
            set: { newValue in
                let delta = draft.endDate.map { $0.timeIntervalSince(draft.dueDate ?? newValue) }
                draft.dueDate = newValue
                if let delta, delta > 0 { draft.endDate = newValue.addingTimeInterval(delta) }
            }
        )
    }

    private var durationMinutes: Binding<Int> {
        Binding(
            get: {
                guard let due = draft.dueDate else { return 0 }
                guard let end = draft.endDate else {
                    return draft.kind == .event || draft.kind == .meeting
                        ? env.settingsStore.settings.defaultEventDurationMinutes : 0
                }
                return max(0, Int(end.timeIntervalSince(due) / 60))
            },
            set: { minutes in
                guard let due = draft.dueDate else { return }
                draft.endDate = minutes <= 0 ? nil : due.addingTimeInterval(TimeInterval(minutes) * 60)
            }
        )
    }

    private var scheduleSection: some View {
        DetailCard(title: "Quando", symbol: "calendar") {
            Toggle("Tem data e hora", isOn: hasDueDate)
                .toggleStyle(.switch)

            if draft.dueDate != nil {
                Group {
                    HStack(spacing: Theme.spacingM) {
                        DatePicker(
                            "Início",
                            selection: dueBinding,
                            displayedComponents: draft.isAllDay ? [.date] : [.date, .hourAndMinute]
                        )
                        .onChange(of: draft.dueDate) { scheduleCommit() }

                        Toggle("Dia inteiro", isOn: $draft.isAllDay)
                            .toggleStyle(.checkbox)
                            .onChange(of: draft.isAllDay) { commitNow() }
                    }

                    if !draft.isAllDay {
                        HStack(spacing: Theme.spacingS) {
                            Text("Duração").font(Theme.bodyFont)
                            Stepper(value: durationMinutes, in: 0...(60 * 12), step: 15) {
                                Text(durationMinutes.wrappedValue == 0
                                     ? "sem duração"
                                     : durationText(durationMinutes.wrappedValue))
                                    .monospacedDigit()
                            }
                            .onChange(of: draft.endDate) { scheduleCommit() }
                            Spacer()
                            if let end = draft.endDate {
                                Text("termina \(Fmt.time.string(from: end))")
                                    .font(Theme.captionFont)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    if let snoozed = draft.snoozedUntil {
                        Label("Adiado até \(Fmt.full.string(from: snoozed))",
                              systemImage: "moon.zzz")
                            .font(Theme.captionFont)
                            .foregroundStyle(.orange)
                    }

                    Divider()
                    recurrenceRows
                    Divider()
                    alarmRows
                }
                .standardTransition()
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: draft.dueDate != nil)
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: draft.recurrence != nil)
    }

    private func durationText(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) min" }
        let h = minutes / 60, m = minutes % 60
        return m == 0 ? "\(h) h" : "\(h) h \(m) min"
    }

    // MARK: Repetição (dentro de "Quando")

    private var recurrenceEnabled: Binding<Bool> {
        Binding(
            get: { draft.recurrence != nil },
            set: { enabled in
                if enabled {
                    var spec = RecurrenceSpec()
                    // Semanal por padrão, no dia da semana da própria data.
                    if let due = draft.dueDate {
                        spec.weekdays = [Calendar.current.component(.weekday, from: due)]
                    }
                    draft.recurrence = spec
                } else {
                    draft.recurrence = nil
                }
                commitNow()
            }
        )
    }

    @ViewBuilder private var recurrenceRows: some View {
        Toggle("Repetir", isOn: recurrenceEnabled).toggleStyle(.switch)

        if let spec = draft.recurrence {
            Group {
                HStack(spacing: Theme.spacingM) {
                    Picker("Frequência", selection: Binding(
                        get: { spec.frequency },
                        set: { draft.recurrence?.frequency = $0; commitNow() }
                    )) {
                        Text("Diária").tag(RecurrenceFrequency.daily)
                        Text("Semanal").tag(RecurrenceFrequency.weekly)
                        Text("Mensal").tag(RecurrenceFrequency.monthly)
                        Text("Anual").tag(RecurrenceFrequency.yearly)
                    }
                    .fixedSize()

                    Stepper(value: Binding(
                        get: { spec.interval },
                        set: { draft.recurrence?.interval = max(1, $0); scheduleCommit() }
                    ), in: 1...52) {
                        Text("a cada \(spec.interval)").monospacedDigit()
                    }
                    Spacer()
                }

                if spec.frequency == .weekly {
                    HStack(spacing: Theme.spacingXS) {
                        ForEach(1...7, id: \.self) { day in
                            weekdayToggle(day: day, selected: spec.weekdays.contains(day))
                        }
                    }
                }

                // Frase legível no lugar da RRULE crua; a RRULE fica no tooltip
                // para quem precisar depurar a sincronização.
                Label(recurrencePhrase(spec), systemImage: "repeat")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .help(spec.rrule)
            }
            .standardTransition()
        }
    }

    /// "Repete toda semana · seg, qua" — a leitura humana da RecurrenceSpec.
    private func recurrencePhrase(_ spec: RecurrenceSpec) -> String {
        let every: String
        switch spec.frequency {
        case .daily: every = spec.interval == 1 ? "todos os dias" : "a cada \(spec.interval) dias"
        case .weekly: every = spec.interval == 1 ? "toda semana" : "a cada \(spec.interval) semanas"
        case .monthly: every = spec.interval == 1 ? "todo mês" : "a cada \(spec.interval) meses"
        case .yearly: every = spec.interval == 1 ? "todo ano" : "a cada \(spec.interval) anos"
        }
        var phrase = "Repete " + every
        if spec.frequency == .weekly, !spec.weekdays.isEmpty {
            let symbols = Calendar.current.shortWeekdaySymbols
            let names = spec.weekdays.compactMap { (1...7).contains($0) ? symbols[$0 - 1] : nil }
            if !names.isEmpty { phrase += " · " + names.joined(separator: ", ") }
        }
        if let d = spec.dayOfMonth { phrase += " · dia \(d)" }
        if let c = spec.count { phrase += " · \(c) vezes" }
        else if let u = spec.untilDate { phrase += " · até \(u)" }
        return phrase
    }

    private func weekdayToggle(day: Int, selected: Bool) -> some View {
        let symbols = Calendar.current.veryShortWeekdaySymbols
        let label = (day - 1) < symbols.count ? symbols[day - 1] : "\(day)"
        return Button {
            var days = draft.recurrence?.weekdays ?? []
            if let idx = days.firstIndex(of: day) { days.remove(at: idx) } else { days.append(day) }
            draft.recurrence?.weekdays = days.sorted()
            commitNow()
        } label: {
            Text(label)
                .font(Theme.captionFont)
                .frame(width: 30, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                        .fill(selected ? Color.accentColor.opacity(0.85) : Color.secondary.opacity(0.12))
                )
                .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(PressableButtonStyle())
        .animation(Theme.Motion.ok(Theme.Motion.quick), value: selected)
        .help("Repetir na \(label)")
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Alarmes (dentro de "Quando")

    private static let alarmPresets: [Int] = [0, 5, 10, 15, 30, 60, 120, 1440]

    private func alarmLabel(_ minutes: Int) -> String {
        switch minutes {
        case 0: return "na hora"
        case 1440: return "1 dia antes"
        case let m where m % 60 == 0: return "\(m / 60) h antes"
        default: return "\(minutes) min antes"
        }
    }

    @ViewBuilder private var alarmRows: some View {
        HStack(spacing: Theme.spacingXS) {
            Image(systemName: "bell")
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(draft.alarmsMinutesBefore.isEmpty ? "Sem alarmes" : "Alarmes")
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
        }

        FlowRow(spacing: Theme.spacingXS) {
            ForEach(draft.alarmsMinutesBefore.sorted(), id: \.self) { minutes in
                RemovableChip(
                    text: alarmLabel(minutes),
                    removeAccessibilityLabel: "Remover alarme \(alarmLabel(minutes))"
                ) {
                    withAnimation(Theme.Motion.ok(Theme.Motion.standard)) {
                        draft.alarmsMinutesBefore.removeAll { $0 == minutes }
                    }
                    commitNow()
                }
            }

            Menu {
                ForEach(Self.alarmPresets, id: \.self) { preset in
                    Button(alarmLabel(preset)) {
                        guard !draft.alarmsMinutesBefore.contains(preset) else { return }
                        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) {
                            draft.alarmsMinutesBefore.append(preset)
                            draft.alarmsMinutesBefore.sort()
                        }
                        commitNow()
                    }
                }
            } label: {
                Label("Adicionar", systemImage: "plus")
                    .font(Theme.captionFont)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Adicionar alarme antes do horário")
        }
    }

    // MARK: Checklist

    private var checklistSection: some View {
        DetailCard(title: "Checklist", symbol: "checklist") {
            ForEach(Array(draft.checklist.enumerated()), id: \.element.id) { index, item in
                HStack(spacing: Theme.spacingS) {
                    Button {
                        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) {
                            draft.checklist[index].done.toggle()
                        }
                        commitNow()
                    } label: {
                        Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(item.done ? Color.green : Color.secondary)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(PressableButtonStyle())
                    .help(item.done ? "Desmarcar item" : "Marcar como feito")
                    .accessibilityLabel(item.done ? "Desmarcar item" : "Marcar item")

                    TextField("Item", text: Binding(
                        get: { index < draft.checklist.count ? draft.checklist[index].text : "" },
                        set: { if index < draft.checklist.count { draft.checklist[index].text = $0 } }
                    ))
                    .textFieldStyle(.plain)
                    .strikethrough(item.done, color: .secondary)
                    .foregroundStyle(item.done ? Color.secondary : Color.primary)
                    .onSubmit { commitNow() }
                    .onChange(of: draft.checklist) { scheduleCommit() }

                    Button { move(from: index, by: -1) } label: {
                        Image(systemName: "chevron.up").font(Theme.captionFont)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(index == 0)
                    .help("Mover para cima")
                    .accessibilityLabel("Mover para cima")

                    Button { move(from: index, by: 1) } label: {
                        Image(systemName: "chevron.down").font(Theme.captionFont)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(index >= draft.checklist.count - 1)
                    .help("Mover para baixo")
                    .accessibilityLabel("Mover para baixo")

                    Button(role: .destructive) {
                        guard index < draft.checklist.count else { return }
                        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) {
                            _ = draft.checklist.remove(at: index)
                        }
                        commitNow()
                    } label: {
                        Image(systemName: "trash").font(Theme.captionFont)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Remover item")
                    .accessibilityLabel("Remover item")
                }
                .font(Theme.bodyFont)
                .padding(.vertical, 2)
                .hoverHighlight(radius: Theme.radiusS, padding: Theme.spacingXS)
            }

            // Adição inline no fim, no ritmo dos itens acima.
            HStack(spacing: Theme.spacingS) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Novo item…", text: $newChecklistItem)
                    .textFieldStyle(.plain)
                    .onSubmit(addChecklistItem)
                Button("Adicionar", action: addChecklistItem)
                    .controlSize(.small)
                    .disabled(newChecklistItem.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .font(Theme.bodyFont)
            .padding(.vertical, 2)
            .padding(.horizontal, Theme.spacingXS)
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: draft.checklist)
    }

    private func move(from index: Int, by delta: Int) {
        let target = index + delta
        guard index >= 0, index < draft.checklist.count,
              target >= 0, target < draft.checklist.count else { return }
        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) {
            draft.checklist.swapAt(index, target)
        }
        commitNow()
    }

    private func addChecklistItem() {
        let text = newChecklistItem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) {
            draft.checklist.append(ChecklistItem(text: text))
        }
        newChecklistItem = ""
        commitNow()
    }

    // MARK: Detalhes (corpo)

    private var bodySection: some View {
        DetailCard(title: "Detalhes", symbol: "text.alignleft") {
            TextEditor(text: $draft.body)
                .font(Theme.bodyFont)
                .frame(minHeight: 90)
                .scrollContentBackground(.hidden)
                .overlay(alignment: .topLeading) {
                    if draft.body.isEmpty {
                        // Placeholder desenhado por cima: TextEditor não tem prompt.
                        Text("Escreva os detalhes…")
                            .font(Theme.bodyFont)
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .onChange(of: draft.body) { scheduleCommit() }
                .accessibilityLabel("Detalhes da nota")
        }
    }

    // MARK: Contexto (etiquetas, pessoas, local)

    private var contextSection: some View {
        DetailCard(title: "Contexto", symbol: "tag") {
            // Etiquetas como chips: remoção no hover, adição inline.
            FlowRow(spacing: Theme.spacingXS) {
                ForEach(draft.tags, id: \.self) { tag in
                    RemovableChip(
                        text: tag,
                        systemImage: "number",
                        removeAccessibilityLabel: "Remover etiqueta \(tag)"
                    ) { removeTag(tag) }
                }
                inlineAddField("Etiqueta…", text: $newTagText, action: addTag)
                    .accessibilityLabel("Adicionar etiqueta")
            }

            FlowRow(spacing: Theme.spacingXS) {
                ForEach(draft.people, id: \.self) { person in
                    RemovableChip(
                        text: person,
                        systemImage: "person",
                        removeAccessibilityLabel: "Remover pessoa \(person)"
                    ) { removePerson(person) }
                }
                inlineAddField("Pessoa…", text: $newPersonText, action: addPerson)
                    .accessibilityLabel("Adicionar pessoa")
            }

            HStack(spacing: Theme.spacingS) {
                Image(systemName: "mappin.and.ellipse")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                TextField("Local", text: Binding(
                    get: { draft.location ?? "" },
                    set: { draft.location = $0.isEmpty ? nil : $0 }
                ))
                .textFieldStyle(.plain)
                .font(Theme.bodyFont)
                .onChange(of: draft.location) { scheduleCommit() }
                .onSubmit { commitNow() }
                .accessibilityLabel("Local")
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: draft.tags)
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: draft.people)
    }

    /// Campo compacto de adição, no tamanho dos chips ao lado.
    private func inlineAddField(_ prompt: String, text: Binding<String>, action: @escaping () -> Void) -> some View {
        HStack(spacing: 2) {
            Image(systemName: "plus")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: text)
                .textFieldStyle(.plain)
                .font(Theme.captionFont)
                .frame(minWidth: 60, maxWidth: 120)
                .onSubmit(action)
        }
        .padding(.horizontal, Theme.spacingS)
        .padding(.vertical, 4)
        .background(
            Capsule().strokeBorder(Color.secondary.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        )
    }

    private func addTag() {
        let items = splitList(newTagText).filter { !draft.tags.contains($0) }
        guard !items.isEmpty else { newTagText = ""; return }
        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) { draft.tags.append(contentsOf: items) }
        newTagText = ""
        commitNow()
    }

    private func removeTag(_ tag: String) {
        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) { draft.tags.removeAll { $0 == tag } }
        commitNow()
    }

    private func addPerson() {
        let items = splitList(newPersonText).filter { !draft.people.contains($0) }
        guard !items.isEmpty else { newPersonText = ""; return }
        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) { draft.people.append(contentsOf: items) }
        newPersonText = ""
        commitNow()
    }

    private func removePerson(_ person: String) {
        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) { draft.people.removeAll { $0 == person } }
        commitNow()
    }

    private func splitList(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: Áudio

    private func audioSection(_ attachment: AudioAttachment) -> some View {
        DetailCard(title: "Áudio original", symbol: "waveform") {
            let url = env.audioArchive.url(for: attachment)

            HStack(alignment: .center, spacing: Theme.spacingM) {
                Button {
                    audio.toggle()
                } label: {
                    Image(systemName: audio.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(audio.isLoaded ? Theme.accent(for: draft.kind) : Color.secondary)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(!audio.isLoaded)
                .help(audio.isPlaying ? "Pausar" : "Reproduzir")
                .accessibilityLabel(audio.isPlaying ? "Pausar áudio" : "Reproduzir áudio")
                .animation(Theme.Motion.ok(Theme.Motion.quick), value: audio.isPlaying)

                VStack(alignment: .leading, spacing: Theme.spacingXS) {
                    // Waveform estática (sem timer): só dá corpo visual ao player.
                    WaveformView(
                        level: 0.8,
                        barCount: 56,
                        color: Theme.accent(for: draft.kind).opacity(0.7),
                        barWidth: 2.5,
                        spacing: 2.5,
                        isActive: false
                    )
                    .frame(height: 24)

                    HStack(spacing: Theme.spacingS) {
                        Text(Fmt.duration(audio.position))
                            .monospacedDigit()
                        Slider(
                            value: Binding(get: { audio.position }, set: { audio.seek(to: $0) }),
                            in: 0...max(audio.duration, 0.1)
                        )
                        .controlSize(.small)
                        .disabled(!audio.isLoaded)
                        .accessibilityLabel("Posição do áudio")
                        Text(Fmt.duration(audio.duration > 0 ? audio.duration : attachment.duration))
                            .monospacedDigit()
                    }
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                }

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Mostrar no Finder")
                .accessibilityLabel("Mostrar arquivo no Finder")
            }

            HStack(spacing: Theme.spacingS) {
                Text(Fmt.bytes(attachment.byteSize)).monospacedDigit()
                Text("·").accessibilityHidden(true)
                Text(Fmt.full.string(from: attachment.createdAt)).monospacedDigit()
            }
            .font(Theme.captionFont)
            .foregroundStyle(.secondary)

            if let error = audio.errorText {
                Text(error).font(Theme.captionFont).foregroundStyle(.red)
            }
        }
        .onAppear { audio.load(url: env.audioArchive.url(for: attachment), fallbackDuration: attachment.duration) }
        .onDisappear { audio.stop() }
    }

    // MARK: Transcrição literal

    private var transcriptSection: some View {
        DetailCard(title: "Transcrição literal", symbol: "quote.opening") {
            Text(draft.rawTranscript)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(transcriptExpanded ? nil : 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.spacingS)
                .padding(.trailing, Theme.spacingL)   // reserva o canto do botão copiar
                .background(
                    RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                        .fill(Color.secondary.opacity(0.08))
                )
                .overlay(alignment: .topTrailing) {
                    // Botão copiar aparece no hover do bloco, sem mover o texto.
                    Button(action: copyTranscript) {
                        Image(systemName: "doc.on.doc")
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(PressableButtonStyle())
                    .padding(Theme.spacingXS)
                    .opacity(transcriptHovering ? 1 : 0)
                    .help("Copiar transcrição")
                    .accessibilityLabel("Copiar transcrição")
                }
                .onHover { inside in
                    withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { transcriptHovering = inside }
                }

            HStack(spacing: Theme.spacingM) {
                Button(transcriptExpanded ? "Mostrar menos" : "Mostrar tudo") {
                    withAnimation(Theme.Motion.ok(Theme.Motion.standard)) { transcriptExpanded.toggle() }
                }
                Button("Copiar", action: copyTranscript)
                if let lang = draft.language {
                    Text("idioma: \(lang)").font(Theme.captionFont).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .font(Theme.captionFont)
        }
    }

    private func copyTranscript() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(draft.rawTranscript, forType: .string)
        env.show(Toast.success("Transcrição copiada"))
    }

    // MARK: Sincronizado em

    private var refsSection: some View {
        DetailCard(title: "Sincronizado em", symbol: "link") {
            FlowRow(spacing: Theme.spacingS) {
                ForEach(draft.externalRefs) { ref in
                    providerCard(ref)
                }
            }
        }
    }

    /// Cartãozinho por provedor: ícone, nome, estado colorido e link de abrir.
    private func providerCard(_ ref: ExternalRef) -> some View {
        HStack(spacing: Theme.spacingS) {
            Image(systemName: NoteUI.providerSymbol(ref.provider))
                .font(Theme.bodyFont)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(ref.provider.displayName).font(Theme.captionFont)
                HStack(spacing: Theme.spacingXS) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                    Text("sincronizado \(Fmt.relative(ref.syncedAt))")
                        .font(Theme.captionFont)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            if let raw = ref.url, let url = URL(string: raw) {
                Button {
                    if !NSWorkspace.shared.open(url) {
                        env.show(Toast.warning("Não foi possível abrir o link", raw))
                    }
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                        .font(Theme.captionFont)
                }
                .buttonStyle(.borderless)
                .help("Abrir em \(ref.provider.displayName)")
                .accessibilityLabel("Abrir em \(ref.provider.displayName)")
            }
        }
        .padding(.horizontal, Theme.spacingM)
        .padding(.vertical, Theme.spacingS)
        .cardBackground(radius: Theme.radiusM)
        .hoverHighlight(radius: Theme.radiusM)
    }

    // MARK: Rodapé (ações + metadados)

    private var isDone: Bool { draft.status == .done }

    private var footer: some View {
        HStack(alignment: .top, spacing: Theme.spacingM) {
            Button {
                // Mesmo fluxo de gravação de qualquer edição: muda o draft e commit.
                withAnimation(Theme.Motion.ok(Theme.Motion.standard)) {
                    draft.status = isDone ? .open : .done
                    draft.snoozedUntil = nil
                }
                commitNow()
            } label: {
                Label(isDone ? "Reabrir" : "Concluir",
                      systemImage: isDone ? "arrow.uturn.backward.circle" : "checkmark.circle")
            }
            .help(isDone ? "Reabrir a nota" : "Marcar como concluída")

            Menu {
                Button("1 hora") { snooze(minutes: 60) }
                Button("3 horas") { snooze(minutes: 180) }
                Button("Amanhã") { snoozeTomorrow() }
            } label: {
                Label("Adiar", systemImage: "moon.zzz")
            }
            .fixedSize()
            .disabled(draft.dueDate == nil)
            .help("Adiar o horário desta nota")

            Button {
                flushPendingCommit()
                NoteActions.resync(draft, env: env)
            } label: {
                Label("Reenviar aos calendários", systemImage: "arrow.triangle.2.circlepath")
            }
            .help("Reenviar aos provedores habilitados")

            Button(role: .destructive) {
                confirmingDelete = true
            } label: {
                Label(L10n.t("action.delete"), systemImage: "trash")
            }
            .help("Apagar esta nota")
            .confirmationDialog("Apagar esta nota?", isPresented: $confirmingDelete) {
                Button("Apagar", role: .destructive) {
                    // Cancela qualquer gravação pendente para não recriar a nota.
                    commitTask?.cancel()
                    commitTask = nil
                    NoteActions.delete(draft, env: env)
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Ela também será removida dos calendários sincronizados.")
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 1) {
                Text("Criada \(Fmt.full.string(from: draft.createdAt))").monospacedDigit()
                Text("Atualizada \(Fmt.full.string(from: draft.updatedAt))").monospacedDigit()
                if draft.confidence < 0.999 {
                    Text("Confiança \(Int((draft.confidence * 100).rounded()))%").monospacedDigit()
                }
            }
            .font(Theme.captionFont)
            .foregroundStyle(.secondary)
        }
        .controlSize(.regular)
    }

    private func snooze(minutes: Int) {
        flushPendingCommit()
        NoteActions.snooze(draft, minutes: minutes, env: env)
        if let refreshed = env.noteStore.note(id: draft.id) { draft = refreshed }
    }

    private func snoozeTomorrow() {
        flushPendingCommit()
        NoteActions.snoozeToTomorrow(draft, env: env)
        if let refreshed = env.noteStore.note(id: draft.id) { draft = refreshed }
    }
}

// MARK: - Cartão de seção

/// Cartão padrão do detalhe: título pequeno em caps + conteúdo, sobre a
/// superfície `cardBackground` compartilhada com o resto do app.
private struct DetailCard<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            Label(title, systemImage: symbol)
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .kerning(0.5)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.spacingM)
        .cardBackground(radius: Theme.radiusM)
    }
}

// MARK: - Chip removível

/// Chip accent suave com × que aparece no hover. O × ocupa espaço sempre
/// (só muda a opacidade) para o chip não "pular" quando o mouse entra.
private struct RemovableChip: View {
    let text: String
    var systemImage: String?
    var removeAccessibilityLabel: String
    let onRemove: () -> Void

    @State private var hovering = false

    init(text: String,
         systemImage: String? = nil,
         removeAccessibilityLabel: String,
         onRemove: @escaping () -> Void) {
        self.text = text
        self.systemImage = systemImage
        self.removeAccessibilityLabel = removeAccessibilityLabel
        self.onRemove = onRemove
    }

    var body: some View {
        HStack(spacing: Theme.spacingXS) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
            }
            Text(text).font(Theme.captionFont)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .opacity(hovering ? 1 : 0)   // clicar exige hover, então nunca fica inacessível
            .help("Remover")
            .accessibilityLabel(removeAccessibilityLabel)
        }
        .padding(.horizontal, Theme.spacingS)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.accentColor.opacity(hovering ? 0.22 : 0.14)))
        .onHover { inside in
            withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { hovering = inside }
        }
    }
}

// MARK: - Layout de chips que quebra linha

/// `Layout` nativo (macOS 13+) para chips não estourarem a largura.
private struct FlowRow: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0; y += rowHeight + spacing; rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX; y += rowHeight + spacing; rowHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Player de áudio

/// Wrapper mínimo de `AVAudioPlayer`. Vive só na main thread (criado por
/// `@StateObject` numa View), então publicar direto do timer é seguro.
private final class AudioPlayerModel: ObservableObject {
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var position: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var errorText: String?
    @Published private(set) var isLoaded: Bool = false

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var loadedURL: URL?

    deinit {
        timer?.invalidate()
        player?.stop()
    }

    func load(url: URL, fallbackDuration: TimeInterval) {
        guard loadedURL != url else { return }
        stop()
        loadedURL = url
        duration = fallbackDuration
        position = 0

        guard FileManager.default.fileExists(atPath: url.path) else {
            player = nil
            isLoaded = false
            errorText = "O arquivo de áudio não está mais no disco."
            return
        }
        do {
            let created = try AVAudioPlayer(contentsOf: url)
            created.prepareToPlay()
            player = created
            duration = created.duration > 0 ? created.duration : fallbackDuration
            isLoaded = true
            errorText = nil
        } catch {
            Log.error(error, context: "abrindo áudio \(url.lastPathComponent)", category: "ui")
            player = nil
            isLoaded = false
            errorText = "Não foi possível abrir o áudio."
        }
    }

    func reset() {
        stop()
        loadedURL = nil
        player = nil
        isLoaded = false
        position = 0
        duration = 0
        errorText = nil
    }

    func toggle() { isPlaying ? pause() : play() }

    func play() {
        guard let player else { return }
        if position >= max(duration - 0.05, 0) { position = 0 }
        player.currentTime = position
        guard player.play() else {
            errorText = "A reprodução falhou."
            return
        }
        isPlaying = true
        startTimer()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        timer?.invalidate()
        timer = nil
    }

    func stop() {
        player?.stop()
        player?.currentTime = 0
        isPlaying = false
        position = 0
        timer?.invalidate()
        timer = nil
    }

    func seek(to time: TimeInterval) {
        let clamped = min(max(0, time), max(duration, 0))
        position = clamped
        player?.currentTime = clamped
    }

    private func startTimer() {
        timer?.invalidate()
        // Timer no run loop principal: o modelo só é tocado pela UI.
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, let player = self.player else { return }
            self.position = player.currentTime
            if !player.isPlaying {
                self.isPlaying = false
                self.timer?.invalidate()
                self.timer = nil
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}
