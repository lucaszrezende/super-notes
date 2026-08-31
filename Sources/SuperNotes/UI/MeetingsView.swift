import SwiftUI
import AppKit

// MARK: - Reuniões

struct MeetingsView: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        MeetingsContent(store: env.noteStore, capture: env.capture)
    }
}

private struct MeetingsContent: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var capture: CaptureController
    @EnvironmentObject private var env: AppEnvironment

    @State private var selectedID: UUID?

    private var meetings: [Note] {
        store.byKind(.meeting).sorted {
            ($0.dueDate ?? $0.createdAt) > ($1.dueDate ?? $1.createdAt)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            recordBar
            Divider()
            if meetings.isEmpty {
                EmptyStateView(
                    symbol: "person.2.wave.2",
                    title: "Nenhuma reunião gravada",
                    message: "Toque em “Gravar reunião” para transcrever uma conversa inteira."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    list.frame(minWidth: 240, idealWidth: 300)
                    detail.frame(minWidth: 420)
                }
            }
        }
        .onAppear {
            if selectedID == nil { selectedID = meetings.first?.id }
        }
    }

    // MARK: Barra de gravação

    private var recordBar: some View {
        HStack(spacing: Theme.spacingM) {
            Button {
                Task { @MainActor in
                    if capture.isMeetingMode {
                        await capture.stopMeeting()
                    } else {
                        await capture.startMeeting()
                    }
                }
            } label: {
                Label(
                    capture.isMeetingMode ? "Parar gravação" : "Gravar reunião",
                    systemImage: capture.isMeetingMode ? "stop.circle.fill" : "record.circle"
                )
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .padding(.horizontal, Theme.spacingM)
                .padding(.vertical, Theme.spacingS)
            }
            .buttonStyle(.borderedProminent)
            .tint(capture.isMeetingMode ? .red : .accentColor)
            .accessibilityLabel(capture.isMeetingMode ? "Parar gravação da reunião" : "Gravar reunião")

            if capture.isMeetingMode {
                HStack(spacing: Theme.spacingS) {
                    Circle().fill(Color.red).frame(width: 8, height: 8)
                    Text(chronometer(capture.meetingElapsed))
                        .font(.system(size: 17, weight: .medium, design: .monospaced))
                }
                if !capture.liveTranscript.isEmpty {
                    Text(capture.liveTranscript)
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.head)
                }
            } else {
                Text("A reunião é transcrita em blocos e resumida ao parar.")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(Theme.spacingM)
    }

    private func chronometer(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    // MARK: Lista

    private var list: some View {
        List(selection: $selectedID) {
            ForEach(meetings) { meeting in
                VStack(alignment: .leading, spacing: 2) {
                    Text(meeting.title.isEmpty ? "Reunião" : meeting.title)
                        .font(Theme.bodyFont)
                        .lineLimit(1)
                    HStack(spacing: Theme.spacingXS) {
                        Text(Fmt.relative(meeting.dueDate ?? meeting.createdAt))
                        if let audio = meeting.audio {
                            Text("· \(Fmt.duration(audio.duration))")
                        }
                        if !meeting.people.isEmpty {
                            Text("· \(meeting.people.prefix(3).joined(separator: ", "))").lineLimit(1)
                        }
                    }
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
                .tag(meeting.id)
                .contextMenu {
                    Button {
                        NoteActions.open(meeting, env: env)
                    } label: { Label(L10n.t("action.edit"), systemImage: "pencil") }
                    Button(role: .destructive) {
                        NoteActions.delete(meeting, env: env)
                        if selectedID == meeting.id { selectedID = nil }
                    } label: { Label(L10n.t("action.delete"), systemImage: "trash") }
                }
            }
        }
        .listStyle(.inset)
    }

    // MARK: Detalhe

    @ViewBuilder
    private var detail: some View {
        if let id = selectedID, let meeting = store.note(id: id) {
            MeetingDetail(meeting: meeting, store: store)
        } else {
            EmptyStateView(
                symbol: "text.bubble",
                title: "Selecione uma reunião",
                message: "O resumo, as decisões e a transcrição aparecem aqui."
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Detalhe de uma reunião

private struct MeetingDetail: View {
    let meeting: Note
    @ObservedObject var store: NoteStore
    @EnvironmentObject private var env: AppEnvironment

    @State private var transcriptExpanded: Bool = false

    private var parsed: MeetingSections { MeetingSections.parse(meeting.body) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingL) {
                header
                summarySection
                if !parsed.decisions.isEmpty { decisionsSection }
                actionItemsSection
                if !meeting.rawTranscript.isEmpty { transcriptSection }
            }
            .padding(Theme.spacingL)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.spacingXS) {
            Text(meeting.title.isEmpty ? "Reunião" : meeting.title)
                .font(.system(size: 20, weight: .semibold, design: .rounded))
            HStack(spacing: Theme.spacingS) {
                Text(Fmt.full.string(from: meeting.dueDate ?? meeting.createdAt))
                if let audio = meeting.audio { Text("· \(Fmt.duration(audio.duration))") }
                if !meeting.people.isEmpty { Text("· \(meeting.people.joined(separator: ", "))") }
                ProviderBadges(refs: meeting.externalRefs)
            }
            .font(Theme.captionFont)
            .foregroundStyle(.secondary)

            Button {
                NoteActions.open(meeting, env: env)
            } label: {
                Label("Abrir no editor", systemImage: "pencil")
            }
            .buttonStyle(.link)
            .padding(.top, Theme.spacingXS)
        }
    }

    private var summarySection: some View {
        MeetingCard(title: "Resumo", symbol: "text.alignleft") {
            if parsed.summary.isEmpty {
                Text("Sem resumo gerado para esta reunião.")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
            } else {
                Text(parsed.summary)
                    .font(Theme.bodyFont)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var decisionsSection: some View {
        MeetingCard(title: "Decisões", symbol: "checkmark.seal") {
            ForEach(Array(parsed.decisions.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: Theme.spacingS) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 5))
                        .padding(.top, 6)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(line).font(Theme.bodyFont).textSelection(.enabled)
                }
            }
        }
    }

    // MARK: Itens de ação

    /// Itens de ação: o checklist da nota é a fonte de verdade; se ele estiver
    /// vazio, caímos no que dá para extrair do corpo do resumo.
    private var actionTexts: [String] {
        meeting.checklist.isEmpty ? parsed.actions : meeting.checklist.map(\.text)
    }

    private var actionItemsSection: some View {
        MeetingCard(title: "Itens de ação", symbol: "checklist") {
            if actionTexts.isEmpty {
                Text("Nenhum item de ação identificado.")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(actionTexts.enumerated()), id: \.offset) { index, text in
                actionRow(index: index, text: text)
            }
        }
    }

    private func actionRow(index: Int, text: String) -> some View {
        let checklistItem = index < meeting.checklist.count ? meeting.checklist[index] : nil
        let linked = linkedTask(for: text)
        let done = checklistItem?.done ?? (linked?.status == .done)

        return HStack(alignment: .top, spacing: Theme.spacingS) {
            Button {
                toggle(index: index, text: text, currentlyDone: done)
            } label: {
                Image(systemName: done ? "checkmark.square.fill" : "square")
                    .foregroundStyle(done ? Color.green : Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(done ? "Reabrir item de ação" : "Concluir item de ação")

            VStack(alignment: .leading, spacing: 1) {
                Text(text)
                    .font(Theme.bodyFont)
                    .strikethrough(done, color: .secondary)
                    .foregroundStyle(done ? Color.secondary : Color.primary)
                if let linked {
                    Button {
                        NoteActions.open(linked, env: env)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.turn.down.right").font(.system(size: 9))
                            Text("tarefa ligada" + (linked.dueDate.map { " · \(Fmt.relative($0))" } ?? ""))
                        }
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer()
        }
    }

    /// Casa o texto do item com uma nota `.task` criada junto da reunião
    /// (mesma janela de tempo) ou que compartilhe etiquetas com ela.
    private func linkedTask(for text: String) -> Note? {
        let candidates = store.byKind(.task).filter { task in
            if abs(task.createdAt.timeIntervalSince(meeting.createdAt)) < 900 { return true }
            return !Set(task.tags).isEmpty && !Set(task.tags).intersection(Set(meeting.tags)).isEmpty
        }
        guard !candidates.isEmpty else { return nil }
        return store.bestMatch(for: text, among: candidates)
    }

    private func toggle(index: Int, text: String, currentlyDone: Bool) {
        var updated = meeting
        if index < updated.checklist.count {
            updated.checklist[index].done = !currentlyDone
            NoteActions.commit(updated, env: env)
        }
        // O checkbox também conclui a tarefa que nasceu deste item de ação.
        if let linked = linkedTask(for: text) {
            NoteActions.setDone(linked, done: !currentlyDone, env: env)
        }
    }

    // MARK: Transcrição

    private var transcriptSection: some View {
        MeetingCard(title: "Transcrição completa", symbol: "quote.opening") {
            DisclosureGroup(isExpanded: $transcriptExpanded) {
                Text(meeting.rawTranscript)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.spacingS)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                            .fill(Color.secondary.opacity(0.08))
                    )
                    .padding(.top, Theme.spacingXS)
            } label: {
                HStack {
                    Text(transcriptExpanded ? "Ocultar transcrição" : "Mostrar transcrição")
                    Text("(\(meeting.rawTranscript.count) caracteres)")
                        .foregroundStyle(.secondary)
                }
                .font(Theme.captionFont)
            }

            Button("Copiar transcrição") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(meeting.rawTranscript, forType: .string)
                env.show(Toast.success("Transcrição copiada"))
            }
            .font(Theme.captionFont)
            .padding(.top, Theme.spacingXS)
        }
    }
}

// MARK: - Cartão

private struct MeetingCard<Content: View>: View {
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

// MARK: - Parser do corpo do resumo
//
// O Summarizer grava o resumo em markdown simples. Aqui separamos as seções
// de decisões e ações sem depender de nenhum campo extra na Note.
private struct MeetingSections {
    var summary: String = ""
    var decisions: [String] = []
    var actions: [String] = []

    private enum Section { case summary, decisions, actions, other }

    static func parse(_ body: String) -> MeetingSections {
        var result = MeetingSections()
        var summaryLines: [String] = []
        var section: Section = .summary

        for rawLine in body.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if let detected = detectHeader(line) {
                section = detected
                continue
            }

            let bullet = stripBullet(line)
            switch section {
            case .summary: summaryLines.append(line)
            case .decisions: result.decisions.append(bullet)
            case .actions: result.actions.append(bullet)
            case .other: continue
            }
        }
        result.summary = summaryLines.joined(separator: "\n")
        return result
    }

    private static func detectHeader(_ line: String) -> Section? {
        let normalized = line
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pt_BR"))
            .trimmingCharacters(in: CharacterSet(charactersIn: "#*_-: "))
        guard normalized.count <= 40 else { return nil }
        if normalized.hasPrefix("decis") || normalized.hasPrefix("decision") { return .decisions }
        if normalized.hasPrefix("acoes") || normalized.hasPrefix("acao")
            || normalized.hasPrefix("itens de acao") || normalized.hasPrefix("action")
            || normalized.hasPrefix("tarefas") || normalized.hasPrefix("next steps") { return .actions }
        if normalized.hasPrefix("resumo") || normalized.hasPrefix("summary") { return .summary }
        if normalized.hasPrefix("topico") || normalized.hasPrefix("topic")
            || normalized.hasPrefix("transcri") { return .other }
        return nil
    }

    private static func stripBullet(_ line: String) -> String {
        var text = line
        for prefix in ["- [ ] ", "- [x] ", "- ", "* ", "• ", "– "] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
            break
        }
        // Remove numeração "1. " / "1) "
        if let match = text.range(of: "^\\d{1,2}[.)]\\s+", options: .regularExpression) {
            text.removeSubrange(match)
        }
        return text.trimmingCharacters(in: .whitespaces)
    }
}
