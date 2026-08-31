import SwiftUI
import AppKit

/// Conteúdo do `MenuBarExtra` (estilo `.window`). Um mini-dashboard de 320pt:
/// estado da captura no topo, o próximo compromisso de hoje em destaque, os
/// dois seguintes menores e as ações mais usadas como linhas com hover.
struct MenuBarView: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        MenuBarContent(capture: env.capture,
                       store: env.noteStore,
                       settings: env.settingsStore,
                       env: env)
            .frame(width: 320)
    }
}

private struct MenuBarContent: View {
    @ObservedObject var capture: CaptureController
    @ObservedObject var store: NoteStore
    @ObservedObject var settings: SettingsStore
    let env: AppEnvironment

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingM) {
            header
            Divider()
            upcomingSection
            Divider()
            actions
            footer
        }
        .padding(Theme.spacingM)
    }

    // MARK: Cabeçalho

    private var header: some View {
        HStack(alignment: .top, spacing: Theme.spacingS) {
            Image(systemName: statusSymbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(statusColor)
                // Coluna fixa: o símbolo muda de largura entre estados e o
                // texto não pode pular junto.
                .frame(width: 20)
                // Pulso do sistema enquanto grava — respeita Reduzir Movimento.
                .symbolEffect(.pulse, options: .repeating, isActive: isPulsing)
                .contentTransition(.symbolEffect(.replace))
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: statusSymbol)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("app.name"))
                    .font(Theme.titleFont)
                Text(statusText)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            if settings.settings.hotkeyEnabled {
                Text(HotkeyManager.describe(keyCode: settings.settings.hotkeyKeyCode,
                                            modifiers: settings.settings.hotkeyModifiers))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.08), in: Capsule(style: .continuous))
                    .foregroundStyle(.secondary)
                    .help("Atalho global de captura por voz")
                    .accessibilityLabel("Atalho de captura")
            }
        }
    }

    private var isPulsing: Bool {
        if capture.isMeetingMode { return true }
        if case .recording = capture.state { return true }
        return false
    }

    private var statusText: String {
        if capture.isMeetingMode {
            return "Reunião gravando · \(Fmt.duration(capture.meetingElapsed))"
        }
        switch capture.state {
        case .idle:
            let s = settings.settings
            guard s.hotkeyEnabled else { return "Atalho desativado — use os botões abaixo." }
            return "Segure \(HotkeyManager.describe(keyCode: s.hotkeyKeyCode, modifiers: s.hotkeyModifiers)) e fale."
        case .failure(let message, _):
            return message
        default:
            return capture.state.headline
        }
    }

    private var statusSymbol: String {
        if capture.isMeetingMode { return "person.2.wave.2.fill" }
        switch capture.state {
        case .idle: return "mic.circle.fill"
        case .recording: return "waveform.circle.fill"
        case .transcribing, .thinking, .saving: return "hourglass.circle.fill"
        case .awaitingFollowUp, .review: return "questionmark.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .failure: return "exclamationmark.triangle.fill"
        }
    }

    private var statusColor: Color {
        if capture.isMeetingMode { return .pink }
        switch capture.state {
        case .recording: return .red
        case .success: return .green
        case .failure: return .orange
        case .idle: return .accentColor
        default: return .secondary
        }
    }

    // MARK: Próximos de hoje

    private var upcomingSection: some View {
        VStack(alignment: .leading, spacing: Theme.spacingXS) {
            Text(L10n.t("menu.today").uppercased())
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)

            if upcoming.isEmpty {
                Text(L10n.t("empty.agenda"))
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
            } else {
                // O PRÓXIMO item em destaque; os demais em linhas compactas.
                if let first = upcoming.first {
                    featuredRow(first)
                }
                ForEach(Array(upcoming.dropFirst()), id: \.id) { note in
                    compactRow(note)
                }
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: upcoming.map(\.id))
    }

    /// Cartão do próximo compromisso: KindIcon cheio, título forte e "quando".
    private func featuredRow(_ note: Note) -> some View {
        Button {
            open(note)
        } label: {
            HStack(spacing: Theme.spacingS) {
                KindIcon(kind: note.kind, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(note.title)
                        .font(Theme.titleFont)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(whenText(note))
                        .font(Theme.captionFont)
                        .monospacedDigit()
                        .foregroundStyle(isOverdue(note) ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                }
                Spacer(minLength: 0)
            }
            .padding(Theme.spacingS)
            .contentShape(RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverHighlight(radius: Theme.radiusM)
        .cardBackground(radius: Theme.radiusM)
        .help("Abrir na janela principal")
        .accessibilityLabel("Abrir \(note.title)")
    }

    /// Linha compacta dos itens seguintes — mesma identidade, menos peso.
    private func compactRow(_ note: Note) -> some View {
        Button {
            open(note)
        } label: {
            HStack(spacing: Theme.spacingS) {
                KindIcon(kind: note.kind, size: 18)
                Text(note.title)
                    .font(Theme.bodyFont)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: Theme.spacingS)
                Text(whenText(note))
                    .font(Theme.captionFont)
                    .monospacedDigit()
                    .foregroundStyle(isOverdue(note) ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
            }
            .padding(.horizontal, Theme.spacingS)
            .padding(.vertical, 4)
            .contentShape(RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverHighlight(radius: Theme.radiusS)
        .accessibilityLabel("Abrir \(note.title)")
    }

    private func open(_ note: Note) {
        env.selectedNoteID = note.id
        env.openMainWindow(tab: .inbox)
        dismiss()
    }

    private func whenText(_ note: Note) -> String {
        guard let due = note.dueDate else { return "" }
        if note.isAllDay { return "dia todo" }
        return Fmt.time.string(from: due)
    }

    private func isOverdue(_ note: Note) -> Bool {
        guard note.status == .open, let due = note.dueDate, !note.isAllDay else { return false }
        return due < Date()
    }

    /// Os 3 próximos itens abertos de hoje (inclui os já atrasados, que são
    /// justamente os que o usuário precisa ver primeiro).
    private var upcoming: [Note] {
        store.today()
            .filter { $0.status == .open || $0.status == .snoozed }
            .sorted { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }
            .prefix(3)
            .map { $0 }
    }

    // MARK: Ações

    private var actions: some View {
        VStack(spacing: Theme.spacingXS) {
            if isCapturing {
                MenuBarButton(title: "Parar e transcrever", symbol: "stop.circle.fill", prominent: true) {
                    Task { await capture.finishVoiceCapture() }
                    dismiss()
                }
                MenuBarButton(title: L10n.t("action.cancel"), symbol: "xmark.circle") {
                    capture.cancel()
                    dismiss()
                }
            } else {
                MenuBarButton(title: L10n.t("menu.newCapture"), symbol: "mic.fill", prominent: true) {
                    dismiss()
                    Task { await capture.beginVoiceCapture() }
                }
            }

            if capture.isMeetingMode {
                MenuBarButton(title: "Encerrar reunião", symbol: "stop.fill") {
                    Task { await capture.stopMeeting() }
                    dismiss()
                }
            } else {
                MenuBarButton(title: "Modo reunião", symbol: "person.2.wave.2") {
                    dismiss()
                    Task { await capture.startMeeting() }
                }
                .disabled(isCapturing)
            }

            MenuBarButton(title: "Capturar texto selecionado", symbol: "text.viewfinder") {
                dismiss()
                Task { await capture.captureSelectedText() }
            }
            .disabled(isCapturing || capture.isMeetingMode)

            Divider().padding(.vertical, 2)

            MenuBarButton(title: L10n.t("menu.open"), symbol: "macwindow") {
                env.openMainWindow()
                dismiss()
            }
            MenuBarButton(title: L10n.t("menu.settings"), symbol: "gearshape") {
                NSApp.activate(ignoringOtherApps: true)
                NotificationCenter.default.post(name: .superNotesOpenSettings, object: nil)
                dismiss()
            }
            MenuBarButton(title: L10n.t("menu.quit"), symbol: "power") {
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: Rodapé

    private var footer: some View {
        Text("\(L10n.t("app.name")) · \(AppInfo.displayVersion)")
            .font(Theme.captionFont)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 2)
            .accessibilityLabel("Versão \(AppInfo.displayVersion)")
    }

    private var isCapturing: Bool {
        if case .recording = capture.state { return true }
        return false
    }
}

/// Linha clicável do menu — visual de menu nativo, sem depender de Components.
/// A variante `prominent` (Nova captura) leva um véu sutil do gradiente da marca.
private struct MenuBarButton: View {
    let title: String
    let symbol: String
    var prominent: Bool = false
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.spacingS) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: prominent ? .semibold : .regular))
                    .frame(width: 16)
                Text(title)
                    .font(prominent ? Theme.bodyFont.weight(.semibold) : Theme.bodyFont)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.spacingS)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .fill(backgroundStyle)
            )
        }
        .buttonStyle(.plain)
        .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
        .onHover { inside in
            withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { hovering = inside }
        }
        .accessibilityLabel(title)
    }

    private var backgroundStyle: AnyShapeStyle {
        if !isEnabled { return AnyShapeStyle(Color.clear) }
        if prominent {
            // Gradiente da marca, bem diluído: destaca sem gritar.
            return AnyShapeStyle(Theme.brandGradient.opacity(hovering ? 0.30 : 0.16))
        }
        return AnyShapeStyle(Color.primary.opacity(hovering ? 0.08 : 0))
    }
}
