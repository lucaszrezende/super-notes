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

    private var meetings: [Note] {
        store.byKind(.meeting).sorted {
            ($0.dueDate ?? $0.createdAt) > ($1.dueDate ?? $1.createdAt)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.spacingL) {
                heroCard
                if meetings.isEmpty {
                    emptyState
                } else {
                    ForEach(meetings) { meeting in
                        MeetingCardView(meeting: meeting, store: store)
                            .standardTransition()
                    }
                }
            }
            .padding(Theme.spacingL)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity) // centraliza a coluna de cartões
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: capture.isMeetingMode)
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: meetings.map(\.id))
    }

    // MARK: Cartão-herói de gravação

    /// Um só cartão que alterna entre convite ("Gravar reunião") e estado de
    /// gravação com cronômetro — assim o olho sempre volta ao mesmo lugar.
    @ViewBuilder
    private var heroCard: some View {
        if capture.isMeetingMode {
            recordingCard.standardTransition()
        } else {
            idleCard.standardTransition()
        }
    }

    private var idleCard: some View {
        Button {
            Task { @MainActor in await capture.startMeeting() }
        } label: {
            HStack(spacing: Theme.spacingM) {
                // Gradiente da marca SÓ no ícone — o cartão fica calmo.
                Image(systemName: "record.circle")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(Theme.brandGradient)
                    )
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Gravar reunião")
                        .font(Theme.titleFont)
                        .foregroundStyle(.primary)
                    Text("Transcrita em blocos e resumida ao parar — com decisões e itens de ação.")
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(Theme.spacingM)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .hoverHighlight(radius: Theme.radiusL)
        .cardBackground()
        .accessibilityLabel("Gravar reunião")
    }

    private var recordingCard: some View {
        HStack(spacing: Theme.spacingM) {
            Image(systemName: "waveform")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(Theme.brandGradient)
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Theme.spacingS) {
                    PulsingDot()
                    Text("Gravando reunião")
                        .font(Theme.titleFont)
                    Text(chronometer(capture.meetingElapsed))
                        .font(.system(size: 15, weight: .medium, design: .monospaced))
                        .monospacedDigit() // sem salto de layout a cada segundo
                        .foregroundStyle(.secondary)
                }
                if capture.liveTranscript.isEmpty {
                    Text("Ouvindo… a transcrição aparece aqui em tempo real.")
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                } else {
                    Text(capture.liveTranscript)
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.head)
                }
            }

            Spacer()

            Button {
                Task { @MainActor in await capture.stopMeeting() }
            } label: {
                Label("Parar", systemImage: "stop.fill")
                    .font(Theme.captionFont)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .help("Parar e transcrever a reunião")
            .accessibilityLabel("Parar gravação da reunião")
        }
        .padding(Theme.spacingM)
        .cardBackground()
    }

    private var emptyState: some View {
        EmptyStateView(
            symbol: "person.2.wave.2",
            title: "Nenhuma reunião gravada",
            message: "Grave uma conversa inteira: o app transcreve, resume e separa decisões e itens de ação.",
            actionLabel: "Gravar reunião",
            action: { Task { @MainActor in await capture.startMeeting() } }
        )
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.spacingXL)
    }

    private func chronometer(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}

/// Ponto vermelho pulsante do estado "gravando". Respeita Reduzir Movimento:
/// nesse caso fica estático (a informação continua no texto e no cronômetro).
private struct PulsingDot: View {
    @State private var on = false

    var body: some View {
        Circle()
            .fill(Color.red)
            .frame(width: 9, height: 9)
            .scaleEffect(on ? 1 : 0.75)
            .opacity(on ? 1 : 0.4)
            .onAppear {
                guard let anim = Theme.Motion.ok(Theme.Motion.emphasized) else {
                    on = true
                    return
                }
                withAnimation(anim.repeatForever(autoreverses: true)) { on = true }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Cartão de uma reunião

private struct MeetingCardView: View {
    let meeting: Note
    @ObservedObject var store: NoteStore
    @EnvironmentObject private var env: AppEnvironment

    @State private var transcriptExpanded = false

    private var parsed: MeetingSections { MeetingSections.parse(meeting.body) }

    /// Itens de ação: o checklist da nota é a fonte de verdade; se ele estiver
    /// vazio, caímos no que dá para extrair do corpo do resumo.
    private var actionTexts: [String] {
        meeting.checklist.isEmpty ? parsed.actions : meeting.checklist.map(\.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingM) {
            header
            if !parsed.summary.isEmpty { summarySection }
            if !parsed.decisions.isEmpty { decisionsSection }
            if !actionTexts.isEmpty { actionItemsSection }
            if !meeting.rawTranscript.isEmpty { transcriptSection }
        }
        .padding(Theme.spacingL)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
        .contextMenu {
            Button {
                NoteActions.open(meeting, env: env)
            } label: { Label(L10n.t("action.edit"), systemImage: "pencil") }
            Button(role: .destructive) {
                NoteActions.delete(meeting, env: env)
            } label: { Label(L10n.t("action.delete"), systemImage: "trash") }
        }
    }

    // MARK: Cabeçalho

    private var header: some View {
        HStack(alignment: .top, spacing: Theme.spacingM) {
            KindIcon(kind: .meeting, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(meeting.title.isEmpty ? "Reunião" : meeting.title)
                    .font(Theme.titleFont)
                    .lineLimit(2)
                HStack(spacing: Theme.spacingXS) {
                    Text(Fmt.relative(meeting.dueDate ?? meeting.createdAt))
                    if let audio = meeting.audio {
                        Text("· \(Fmt.duration(audio.duration))").monospacedDigit()
                    }
                    if !meeting.people.isEmpty {
                        Text("· \(meeting.people.prefix(3).joined(separator: ", "))").lineLimit(1)
                    }
                    ProviderBadges(refs: meeting.externalRefs)
                }
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                NoteActions.open(meeting, env: env)
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(PressableButtonStyle())
            .hoverHighlight(radius: Theme.radiusS)
            .help("Abrir no editor")
            .accessibilityLabel("Abrir reunião no editor")
        }
    }

    // MARK: Seções

    private func sectionLabel(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(Theme.captionFont)
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
    }

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: Theme.spacingXS) {
            sectionLabel("Resumo", symbol: "text.alignleft")
            Text(parsed.summary)
                .font(Theme.bodyFont)
                .lineLimit(3) // o cartão mostra a essência; o editor mostra tudo
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var decisionsSection: some View {
        VStack(alignment: .leading, spacing: Theme.spacingXS) {
            sectionLabel("Decisões", symbol: "checkmark.seal")
            ForEach(Array(parsed.decisions.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: Theme.spacingS) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.teal)
                        .frame(width: 16) // coluna fixa: linhas alinhadas, sem salto
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                    Text(line).font(Theme.bodyFont).textSelection(.enabled)
                }
            }
        }
    }

    private var actionItemsSection: some View {
        VStack(alignment: .leading, spacing: Theme.spacingXS) {
            sectionLabel("Itens de ação", symbol: "checklist")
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
                    .frame(width: 16)
            }
            .buttonStyle(PressableButtonStyle())
            .help(done ? "Reabrir este item" : "Concluir este item (e a tarefa ligada)")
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
                    .help("Abrir a tarefa criada a partir deste item")
                }
            }
            Spacer()
        }
        .animation(Theme.Motion.ok(Theme.Motion.quick), value: done)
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
        VStack(alignment: .leading, spacing: Theme.spacingXS) {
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
                Button("Copiar transcrição") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(meeting.rawTranscript, forType: .string)
                    env.show(Toast.success("Transcrição copiada"))
                }
                .font(Theme.captionFont)
                .padding(.top, Theme.spacingXS)
            } label: {
                HStack(spacing: Theme.spacingXS) {
                    Image(systemName: "quote.opening")
                        .font(.system(size: 10))
                        .accessibilityHidden(true)
                    Text("Transcrição completa")
                    Text("· \(meeting.rawTranscript.count) caracteres")
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: transcriptExpanded)
        }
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
