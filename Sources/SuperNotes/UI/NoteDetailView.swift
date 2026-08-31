import SwiftUI
import AVFoundation
import AppKit

// MARK: - Detalhe / edição de uma nota

/// Editor completo de uma nota. Grava direto no `NoteStore` (com debounce nos
/// campos de texto) e, a cada gravação, reagenda a notificação e ressincroniza
/// com os provedores externos.
struct NoteDetailView: View {
    let note: Note

    @EnvironmentObject private var env: AppEnvironment

    @State private var draft: Note
    @State private var commitTask: Task<Void, Never>?
    @State private var tagsText: String = ""
    @State private var peopleText: String = ""
    @State private var newChecklistItem: String = ""
    @State private var transcriptExpanded: Bool = false
    @StateObject private var audio = AudioPlayerModel()

    init(note: Note) {
        self.note = note
        _draft = State(initialValue: note)
        _tagsText = State(initialValue: note.tags.joined(separator: ", "))
        _peopleText = State(initialValue: note.people.joined(separator: ", "))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingL) {
                header
                scheduleSection
                if draft.dueDate != nil {
                    recurrenceSection
                    alarmsSection
                }
                metadataSection
                bodySection
                checklistSection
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
        tagsText = source.tags.joined(separator: ", ")
        peopleText = source.people.joined(separator: ", ")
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
            HStack(spacing: Theme.spacingS) {
                Image(systemName: draft.kind.symbolName)
                    .font(.system(size: 20))
                    .foregroundStyle(Theme.accent(for: draft.kind))
                    .accessibilityHidden(true)

                TextField("Título", text: $draft.title)
                    .textFieldStyle(.plain)
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .onChange(of: draft.title) { scheduleCommit() }
            }

            HStack(spacing: Theme.spacingM) {
                Picker("Tipo", selection: $draft.kind) {
                    ForEach(CaptureKind.allCases, id: \.self) { kind in
                        Label(NoteUI.kindLabel(kind), systemImage: kind.symbolName).tag(kind)
                    }
                }
                .frame(maxWidth: 210)
                .onChange(of: draft.kind) { commitNow() }

                Picker("Estado", selection: $draft.status) {
                    ForEach(NoteStatus.allCases, id: \.self) { st in
                        Text(NoteUI.statusLabel(st)).tag(st)
                    }
                }
                .frame(maxWidth: 190)
                .onChange(of: draft.status) { commitNow() }

                Picker("Prioridade", selection: $draft.priority) {
                    ForEach(Priority.allCases, id: \.self) { p in
                        Text(NoteUI.priorityLabel(p)).tag(p)
                    }
                }
                .frame(maxWidth: 200)
                .onChange(of: draft.priority) { commitNow() }
            }
            .font(Theme.bodyFont)

            if draft.needsReview {
                Label(reviewWarningText, systemImage: "exclamationmark.triangle")
                    .font(Theme.captionFont)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var reviewWarningText: String {
        let base = "Esta nota precisa de revisão"
        guard !draft.missingFields.isEmpty else { return base }
        return base + " — falta: " + draft.missingFields.joined(separator: ", ")
    }

    // MARK: Data / horário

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
                        Text("Duração")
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
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let snoozed = draft.snoozedUntil {
                    Text("Adiado até \(Fmt.full.string(from: snoozed))")
                        .font(Theme.captionFont)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func durationText(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) min" }
        let h = minutes / 60, m = minutes % 60
        return m == 0 ? "\(h) h" : "\(h) h \(m) min"
    }

    // MARK: Recorrência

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

    private var recurrenceSection: some View {
        DetailCard(title: "Repetição", symbol: "repeat") {
            Toggle("Repetir", isOn: recurrenceEnabled).toggleStyle(.switch)

            if let spec = draft.recurrence {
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
                    .frame(maxWidth: 190)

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

                Text(spec.rrule)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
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
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Alarmes

    private static let alarmPresets: [Int] = [0, 5, 10, 15, 30, 60, 120, 1440]

    private func alarmLabel(_ minutes: Int) -> String {
        switch minutes {
        case 0: return "na hora"
        case 1440: return "1 dia antes"
        case let m where m % 60 == 0: return "\(m / 60) h antes"
        default: return "\(minutes) min antes"
        }
    }

    private var alarmsSection: some View {
        DetailCard(title: "Alarmes", symbol: "bell") {
            if draft.alarmsMinutesBefore.isEmpty {
                Text("Nenhum alarme.").font(Theme.captionFont).foregroundStyle(.secondary)
            }
            FlowRow(spacing: Theme.spacingXS) {
                ForEach(draft.alarmsMinutesBefore.sorted(), id: \.self) { minutes in
                    HStack(spacing: Theme.spacingXS) {
                        Text(alarmLabel(minutes)).font(Theme.captionFont)
                        Button {
                            draft.alarmsMinutesBefore.removeAll { $0 == minutes }
                            commitNow()
                        } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remover alarme \(alarmLabel(minutes))")
                    }
                    .padding(.horizontal, Theme.spacingS)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(Color.accentColor.opacity(0.16))
                    )
                }

                Menu {
                    ForEach(Self.alarmPresets, id: \.self) { preset in
                        Button(alarmLabel(preset)) {
                            guard !draft.alarmsMinutesBefore.contains(preset) else { return }
                            draft.alarmsMinutesBefore.append(preset)
                            draft.alarmsMinutesBefore.sort()
                            commitNow()
                        }
                    }
                } label: {
                    Label("Adicionar", systemImage: "plus")
                        .font(Theme.captionFont)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }

    // MARK: Metadados

    private var metadataSection: some View {
        DetailCard(title: "Detalhes", symbol: "tag") {
            LabeledContent("Etiquetas") {
                TextField("trabalho, casa", text: $tagsText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { applyTags() }
                    .onChange(of: tagsText) { applyTagsDebounced() }
            }
            LabeledContent("Pessoas") {
                TextField("João, Maria", text: $peopleText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { applyPeople() }
                    .onChange(of: peopleText) { applyPeopleDebounced() }
            }
            LabeledContent("Local") {
                TextField("Onde", text: Binding(
                    get: { draft.location ?? "" },
                    set: { draft.location = $0.isEmpty ? nil : $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .onChange(of: draft.location) { scheduleCommit() }
            }
        }
    }

    private func applyTags() {
        draft.tags = splitList(tagsText)
        commitNow()
    }

    private func applyTagsDebounced() {
        draft.tags = splitList(tagsText)
        scheduleCommit()
    }

    private func applyPeople() {
        draft.people = splitList(peopleText)
        commitNow()
    }

    private func applyPeopleDebounced() {
        draft.people = splitList(peopleText)
        scheduleCommit()
    }

    private func splitList(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: Corpo

    private var bodySection: some View {
        DetailCard(title: "Anotação", symbol: "text.alignleft") {
            TextEditor(text: $draft.body)
                .font(Theme.bodyFont)
                .frame(minHeight: 90)
                .scrollContentBackground(.hidden)
                .padding(Theme.spacingXS)
                .background(
                    RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor).opacity(0.5))
                )
                .onChange(of: draft.body) { scheduleCommit() }
        }
    }

    // MARK: Checklist

    private var checklistSection: some View {
        DetailCard(title: "Checklist", symbol: "checklist") {
            ForEach(Array(draft.checklist.enumerated()), id: \.element.id) { index, item in
                HStack(spacing: Theme.spacingS) {
                    Button {
                        draft.checklist[index].done.toggle()
                        commitNow()
                    } label: {
                        Image(systemName: item.done ? "checkmark.square.fill" : "square")
                            .foregroundStyle(item.done ? Color.green : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.done ? "Desmarcar item" : "Marcar item")

                    TextField("Item", text: Binding(
                        get: { index < draft.checklist.count ? draft.checklist[index].text : "" },
                        set: { if index < draft.checklist.count { draft.checklist[index].text = $0 } }
                    ))
                    .textFieldStyle(.plain)
                    .strikethrough(item.done, color: .secondary)
                    .onSubmit { commitNow() }
                    .onChange(of: draft.checklist) { scheduleCommit() }

                    Button {
                        move(from: index, by: -1)
                    } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.plain)
                        .disabled(index == 0)
                        .accessibilityLabel("Mover para cima")

                    Button {
                        move(from: index, by: 1)
                    } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.plain)
                        .disabled(index >= draft.checklist.count - 1)
                        .accessibilityLabel("Mover para baixo")

                    Button(role: .destructive) {
                        guard index < draft.checklist.count else { return }
                        draft.checklist.remove(at: index)
                        commitNow()
                    } label: { Image(systemName: "trash") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remover item")
                }
                .font(Theme.bodyFont)
            }

            HStack(spacing: Theme.spacingS) {
                Image(systemName: "plus.circle").foregroundStyle(.secondary)
                TextField("Novo item", text: $newChecklistItem)
                    .textFieldStyle(.plain)
                    .onSubmit(addChecklistItem)
                Button("Adicionar", action: addChecklistItem)
                    .disabled(newChecklistItem.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .font(Theme.bodyFont)
        }
    }

    private func move(from index: Int, by delta: Int) {
        let target = index + delta
        guard index >= 0, index < draft.checklist.count,
              target >= 0, target < draft.checklist.count else { return }
        draft.checklist.swapAt(index, target)
        commitNow()
    }

    private func addChecklistItem() {
        let text = newChecklistItem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft.checklist.append(ChecklistItem(text: text))
        newChecklistItem = ""
        commitNow()
    }

    // MARK: Áudio

    private func audioSection(_ attachment: AudioAttachment) -> some View {
        DetailCard(title: "Áudio original", symbol: "waveform") {
            let url = env.audioArchive.url(for: attachment)

            HStack(spacing: Theme.spacingM) {
                Button {
                    audio.toggle()
                } label: {
                    Image(systemName: audio.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 28))
                }
                .buttonStyle(.plain)
                .disabled(!audio.isLoaded)
                .accessibilityLabel(audio.isPlaying ? "Pausar áudio" : "Reproduzir áudio")

                VStack(alignment: .leading, spacing: 2) {
                    Slider(
                        value: Binding(get: { audio.position }, set: { audio.seek(to: $0) }),
                        in: 0...max(audio.duration, 0.1)
                    )
                    .disabled(!audio.isLoaded)

                    HStack {
                        Text(Fmt.duration(audio.position)).monospacedDigit()
                        Spacer()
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
                .accessibilityLabel("Mostrar arquivo no Finder")
            }

            HStack(spacing: Theme.spacingS) {
                Text(Fmt.bytes(attachment.byteSize))
                Text("·")
                Text(Fmt.full.string(from: attachment.createdAt))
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
                .textSelection(.enabled)
                .lineLimit(transcriptExpanded ? nil : 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.spacingS)
                .background(
                    RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                        .fill(Color.secondary.opacity(0.08))
                )

            HStack(spacing: Theme.spacingM) {
                Button(transcriptExpanded ? "Mostrar menos" : "Mostrar tudo") {
                    transcriptExpanded.toggle()
                }
                Button("Copiar") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(draft.rawTranscript, forType: .string)
                    env.show(Toast.success("Transcrição copiada"))
                }
                if let lang = draft.language {
                    Text("idioma: \(lang)").font(Theme.captionFont).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .font(Theme.captionFont)
        }
    }

    // MARK: Referências externas

    private var refsSection: some View {
        DetailCard(title: "Sincronizado com", symbol: "link") {
            ForEach(draft.externalRefs) { ref in
                HStack(spacing: Theme.spacingS) {
                    Image(systemName: NoteUI.providerSymbol(ref.provider))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ref.provider.displayName).font(Theme.bodyFont)
                        Text(Fmt.full.string(from: ref.syncedAt))
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let raw = ref.url, let url = URL(string: raw) {
                        Button {
                            if !NSWorkspace.shared.open(url) {
                                env.show(Toast.warning("Não foi possível abrir o link", raw))
                            }
                        } label: {
                            Image(systemName: "arrow.up.forward.square")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Abrir em \(ref.provider.displayName)")
                    }
                }
            }
        }
    }

    // MARK: Rodapé

    private var footer: some View {
        HStack(spacing: Theme.spacingM) {
            Button {
                NoteActions.resync(draft, env: env)
            } label: {
                Label("Reenviar aos calendários", systemImage: "arrow.triangle.2.circlepath")
            }

            Button(role: .destructive) {
                NoteActions.delete(draft, env: env)
            } label: {
                Label(L10n.t("action.delete"), systemImage: "trash")
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 1) {
                Text("Criada \(Fmt.full.string(from: draft.createdAt))")
                Text("Atualizada \(Fmt.full.string(from: draft.updatedAt))")
                if draft.confidence < 0.999 {
                    Text("Confiança \(Int((draft.confidence * 100).rounded()))%")
                }
            }
            .font(Theme.captionFont)
            .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Cartão de seção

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
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.spacingM)
        .background(
            RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                .fill(Color.secondary.opacity(0.07))
        )
    }
}

// MARK: - Layout de chips que quebra linha

/// `Layout` nativo (macOS 13+) para os chips de alarme não estourarem a largura.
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
