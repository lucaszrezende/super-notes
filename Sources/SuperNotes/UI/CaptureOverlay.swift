import SwiftUI
import AppKit
import Combine

// MARK: - Painel

/// NSPanel borderless que consegue virar key sem ativar o app inteiro — a
/// folha de revisão precisa de teclado (título, Enter/Esc) mesmo o Super Notes
/// não sendo o app da frente.
private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Janela flutuante da HUD de captura. Singleton porque só existe uma HUD e ela
/// precisa sobreviver às trocas de tela/space.
@MainActor
final class CaptureOverlayWindow {

    static let shared = CaptureOverlayWindow()

    private var panel: OverlayPanel?
    private weak var env: AppEnvironment?
    private var stateObserver: AnyCancellable?
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var currentSize: CGSize = .zero
    private var isShowing = false
    private var lastStageKey = ""

    /// Margem em volta da cápsula para a sombra não ser cortada pela janela.
    private static let shadowPadding: CGFloat = 22
    /// Distância do rodapé da tela, como pede o contrato.
    private static let bottomInset: CGFloat = 120

    private init() {}

    // MARK: API

    func show(env: AppEnvironment) {
        attach(env)
        present(for: env.capture.state, env: env)
    }

    func hide() {
        guard let panel, isShowing else {
            isShowing = false
            return
        }
        isShowing = false
        lastStageKey = ""
        removeKeyMonitors()

        let frame = panel.frame
        // Saída: fade + leve encolhimento (a escala vem do frame porque o
        // conteúdo é destruído junto com a janela).
        let shrunk = NSRect(x: frame.midX - frame.width * 0.47,
                            y: frame.midY - frame.height * 0.47,
                            width: frame.width * 0.94,
                            height: frame.height * 0.94)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(shrunk, display: false)
        }, completionHandler: { [weak self] in
            // AppKit chama o completion na main thread; assumeIsolated evita
            // adiar um ciclo (o que faria a HUD piscar ao reaparecer rápido).
            MainActor.assumeIsolated {
                guard let self, !self.isShowing else { return }
                panel.orderOut(nil)
                panel.setFrame(frame, display: false)
                panel.alphaValue = 1
            }
        })
    }

    func updateVisibility(for state: CaptureState, env: AppEnvironment) {
        attach(env)
        if state.isVisible {
            present(for: state, env: env)
        } else {
            hide()
        }
    }

    /// Ponte usada pelo `CaptureController` para abrir uma aba da janela
    /// principal (ele não tem acesso ao AppEnvironment).
    func requestNavigation(tab: MainTab, query: String?) {
        // A query segue no toast emitido pelo controller; aqui só trocamos a aba.
        _ = query
        env?.openMainWindow(tab: tab)
    }

    // MARK: Interno

    /// Guarda o env e passa a acompanhar sozinho as mudanças de estado, para
    /// que a HUD funcione mesmo se ninguém chamar `updateVisibility`.
    private func attach(_ env: AppEnvironment) {
        if self.env !== env { stateObserver = nil }
        self.env = env
        guard stateObserver == nil else { return }
        // objectWillChange dispara ANTES da mudança; lemos no próximo ciclo.
        stateObserver = env.capture.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self, weak env] _ in
                guard let self, let env else { return }
                let state = env.capture.state
                if state.isVisible { self.present(for: state, env: env) } else { self.hide() }
            }
    }

    private func present(for state: CaptureState, env: AppEnvironment) {
        let panel = ensurePanel(env: env)
        let size = Self.panelSize(for: state)
        let isFirstAppearance = !isShowing
        let key = Self.stageKey(for: state)

        // Durante a gravação o estado muda ~15x/s (nível de áudio); só mexemos
        // na janela quando a "página" ou o tamanho realmente mudam.
        if !isFirstAppearance && key == lastStageKey && size == currentSize { return }
        lastStageKey = key

        if size != currentSize || isFirstAppearance {
            currentSize = size
            let frame = Self.frame(for: size)
            if isFirstAppearance {
                panel.setFrame(frame, display: false)
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.18
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    panel.animator().setFrame(frame, display: true)
                }
            }
        }

        if isFirstAppearance {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
        isShowing = true

        // Só a revisão precisa do foco de teclado; os outros estados não podem
        // roubar o cursor do app onde o usuário está trabalhando.
        if case .review = state {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        } else if case .awaitingFollowUp = state {
            panel.orderFrontRegardless()
        } else {
            panel.orderFrontRegardless()
        }

        installKeyMonitors()
    }

    private func ensurePanel(env: AppEnvironment) -> OverlayPanel {
        if let panel { return panel }
        let size = Self.panelSize(for: .idle)
        let created = OverlayPanel(contentRect: NSRect(origin: .zero, size: size),
                                   styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered,
                                   defer: false)
        created.isFloatingPanel = true
        created.level = .floating
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        created.backgroundColor = .clear
        created.isOpaque = false
        created.hasShadow = false            // a sombra é desenhada no SwiftUI, acompanhando os cantos
        created.hidesOnDeactivate = false
        created.isMovableByWindowBackground = false
        created.animationBehavior = .none
        created.becomesKeyOnlyIfNeeded = true
        created.ignoresMouseEvents = false
        created.isReleasedWhenClosed = false

        let host = NSHostingView(rootView: CaptureOverlayView().environmentObject(env))
        host.autoresizingMask = [.width, .height]
        created.contentView = host
        panel = created
        return created
    }

    private static func frame(for size: CGSize) -> NSRect {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = visible.midX - size.width / 2
        let y = visible.minY + bottomInset
        return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    /// Identidade da "página" da HUD (ignora nível/tempo, que mudam sempre).
    private static func stageKey(for state: CaptureState) -> String {
        switch state {
        case .idle: return "idle"
        case .recording: return "recording"
        case .transcribing: return "transcribing"
        case .thinking: return "thinking"
        case .saving: return "saving"
        case .awaitingFollowUp(_, let n): return "followUp-\(n.id)"
        case .review(let n): return "review-\(n.id)"
        case .success(let n, _): return "success-\(n.id)"
        case .failure: return "failure"
        }
    }

    /// Altura determinística por estado — evita brigar com o tamanho intrínseco
    /// do SwiftUI e deixa a animação de resize previsível.
    private static func panelSize(for state: CaptureState) -> CGSize {
        let height: CGFloat
        switch state {
        case .idle: height = 120
        case .recording: height = 132
        case .transcribing: height = 122
        case .thinking, .saving: height = 108
        case .awaitingFollowUp: height = 140
        case .review: height = 356
        case .success: height = 140
        case .failure: height = 164
        }
        return CGSize(width: Theme.hudWidth + shadowPadding * 2,
                      height: height + shadowPadding * 2)
    }

    // MARK: Teclado

    private func installKeyMonitors() {
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 53 else { return event }   // Esc
                Task { @MainActor in CaptureOverlayWindow.shared.handleEscape() }
                return nil
            }
        }
        // Esc funcionando com a HUD sem foco depende de Acessibilidade; sem ela
        // o monitor simplesmente não recebe eventos (degradação silenciosa).
        if globalKeyMonitor == nil {
            globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 53 else { return }
                Task { @MainActor in CaptureOverlayWindow.shared.handleEscape() }
            }
        }
    }

    private func removeKeyMonitors() {
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor) }
        localKeyMonitor = nil
        globalKeyMonitor = nil
    }

    fileprivate func handleEscape() {
        guard let env, isShowing else { return }
        switch env.capture.state {
        case .idle: hide()
        case .review: env.capture.discardReview()
        case .failure: env.capture.dismissFailure()
        default: env.capture.cancel()
        }
    }
}

// MARK: - View raiz

/// Conteúdo da HUD. Fica fininha de propósito: quem observa os serviços são as
/// subviews, para o SwiftUI só redesenhar o que mudou.
struct CaptureOverlayView: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        OverlayCapsule(capture: env.capture,
                       recorder: env.audioRecorder,
                       settings: env.settingsStore)
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct OverlayCapsule: View {
    @ObservedObject var capture: CaptureController
    @ObservedObject var recorder: AudioRecorder
    @ObservedObject var settings: SettingsStore

    @State private var appeared = false

    var body: some View {
        content
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(HUDVisualEffect())
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.30), radius: 16, x: 0, y: 6)
            .scaleEffect(appeared ? 1 : 0.94)
            .opacity(appeared ? 1 : 0)
            .onAppear {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) { appeared = true }
            }
            .animation(.easeInOut(duration: 0.18), value: stateKey)
    }

    /// Chave estável do estado — troca só quando a "página" da HUD muda, para
    /// as animações não reiniciarem a cada frame de nível de áudio.
    private var stateKey: String {
        switch capture.state {
        case .idle: return "idle"
        case .recording: return "recording"
        case .transcribing: return "transcribing"
        case .thinking: return "thinking"
        case .saving: return "saving"
        case .awaitingFollowUp: return "followUp"
        case .review(let n): return "review-\(n.id)"
        case .success(let n, _): return "success-\(n.id)"
        case .failure: return "failure"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch capture.state {
        case .idle:
            EmptyView()

        case .recording(let level, let elapsed):
            RecordingContent(level: level,
                             elapsed: elapsed,
                             waveform: recorder.waveform,
                             isMeeting: capture.isMeetingMode,
                             meetingElapsed: capture.meetingElapsed,
                             liveTranscript: capture.liveTranscript)
                .transition(.opacity)

        case .transcribing(let fraction, let message):
            TranscribingContent(fraction: fraction,
                                message: message,
                                liveTranscript: capture.liveTranscript)
                .transition(.opacity)

        case .thinking:
            ThinkingContent(headline: L10n.t("capture.thinking"))
                .transition(.opacity)

        case .saving:
            ThinkingContent(headline: L10n.t("capture.saving"))
                .transition(.opacity)

        case .awaitingFollowUp(let question, let draft):
            FollowUpContent(question: question, draft: draft) {
                Task { await capture.answerFollowUp() }
            } onSkip: {
                capture.editFollowUpDraft()
            }
            .transition(.opacity)

        case .review(let note):
            ReviewForm(note: note,
                       providers: orderedProviders,
                       defaultDuration: settings.settings.defaultEventDurationMinutes) { edited in
                Task { await capture.confirmReview(edited) }
            } onDiscard: {
                capture.discardReview()
            }
            .id(note.id)
            .transition(.opacity)

        case .success(let note, let targets):
            SuccessContent(note: note, targets: targets)
                .transition(.opacity)

        case .failure(let message, let recovery):
            FailureContent(message: message, recovery: recovery) {
                Task { await capture.retry() }
            } onDismiss: {
                capture.dismissFailure()
            }
            .transition(.opacity)
        }
    }

    private var orderedProviders: [ProviderID] {
        ProviderID.allCases.filter { settings.settings.enabledProviders.contains($0) }
    }
}

// MARK: - Estados

private struct RecordingContent: View {
    let level: Float
    let elapsed: TimeInterval
    let waveform: [Float]
    let isMeeting: Bool
    let meetingElapsed: TimeInterval
    let liveTranscript: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(spacing: Theme.spacingS) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 9, height: 9)
                    .opacity(0.55 + Double(min(1, max(0, level))) * 0.45)
                Text(isMeeting ? "Reunião em andamento" : L10n.t("capture.listening"))
                    .font(Theme.hudFont)
                Spacer(minLength: Theme.spacingS)
                Text(Fmt.duration(isMeeting ? meetingElapsed : elapsed))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            HUDWaveform(samples: waveform, level: level)
                .frame(height: 44)
                .accessibilityLabel("Nível do áudio")

            if isMeeting && !liveTranscript.isEmpty {
                Text(liveTranscript)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            } else {
                Text(isMeeting ? "Pare a reunião para gerar o resumo · Esc descarta"
                               : L10n.t("capture.hint"))
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct TranscribingContent: View {
    let fraction: Double
    let message: String
    let liveTranscript: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(spacing: Theme.spacingS) {
                Image(systemName: "waveform")
                    .foregroundStyle(.tint)
                Text(L10n.t("capture.transcribing"))
                    .font(Theme.hudFont)
                Spacer(minLength: Theme.spacingS)
                if fraction >= 0 {
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            if fraction >= 0 {
                ProgressView(value: min(1, max(0, fraction)))
                    .progressViewStyle(.linear)
                    .animation(.easeOut(duration: 0.25), value: fraction)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }

            Text(liveTranscript.isEmpty ? message : liveTranscript)
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ThinkingContent: View {
    let headline: String
    @State private var pulse = false

    var body: some View {
        HStack(spacing: Theme.spacingM) {
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { i in
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 8, height: 8)
                        .scaleEffect(pulse ? 1.0 : 0.45)
                        .opacity(pulse ? 1.0 : 0.4)
                        .animation(
                            .easeInOut(duration: 0.55)
                                .repeatForever(autoreverses: true)
                                .delay(Double(i) * 0.16),
                            value: pulse
                        )
                }
            }
            Text(headline)
                .font(Theme.hudFont)
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
        .onAppear { pulse = true }
        .accessibilityLabel(headline)
    }
}

private struct FollowUpContent: View {
    let question: String
    let draft: Note
    let onSpeak: () -> Void
    let onSkip: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(spacing: Theme.spacingS) {
                Image(systemName: "questionmark.circle.fill")
                    .foregroundStyle(.orange)
                Text(question)
                    .font(Theme.hudFont)
                Spacer(minLength: 0)
            }
            Text(draft.title)
                .font(Theme.bodyFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(spacing: Theme.spacingS) {
                Button(action: onSpeak) {
                    Label("Responder por voz", systemImage: "mic.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)

                Button("Preencher à mão", action: onSkip)
                    .buttonStyle(.bordered)
                Spacer(minLength: 0)
            }
            Text(L10n.t("review.missingDate"))
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
        }
    }
}

private struct SuccessContent: View {
    let note: Note
    let targets: [ProviderID]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(spacing: Theme.spacingS) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.green)
                Text(note.title)
                    .font(Theme.hudFont)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }

            if !note.body.isEmpty {
                Text(note.body)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: Theme.spacingS) {
                if let due = note.dueDate {
                    Label(Fmt.relative(due), systemImage: "clock")
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                }
                if targets.isEmpty {
                    Text("Salvo localmente")
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(targets, id: \.self) { provider in
                        Image(systemName: providerSymbol(provider))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(provider.displayName)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }
}

private struct FailureContent: View {
    let message: String
    let recovery: String?
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(alignment: .top, spacing: Theme.spacingS) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(Theme.bodyFont)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            if let recovery, !recovery.isEmpty {
                Text(recovery)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Theme.spacingS) {
                Button(L10n.t("action.retry"), action: onRetry)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                Button("Fechar", action: onDismiss)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
            }
        }
    }
}

// MARK: - Folha de revisão

private struct ReviewForm: View {
    let providers: [ProviderID]
    let defaultDuration: Int
    let onSave: (Note) -> Void
    let onDiscard: () -> Void

    @State private var draft: Note
    @State private var hasDate: Bool
    @FocusState private var titleFocused: Bool

    init(note: Note,
         providers: [ProviderID],
         defaultDuration: Int,
         onSave: @escaping (Note) -> Void,
         onDiscard: @escaping () -> Void) {
        self.providers = providers
        self.defaultDuration = defaultDuration
        self.onSave = onSave
        self.onDiscard = onDiscard
        _draft = State(initialValue: note)
        _hasDate = State(initialValue: note.dueDate != nil)
    }

    private var dateBinding: Binding<Date> {
        Binding(
            get: { draft.dueDate ?? Date().addingTimeInterval(3600) },
            set: { draft.dueDate = $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingM) {
            HStack(spacing: Theme.spacingS) {
                Image(systemName: draft.kind.symbolName)
                    .foregroundStyle(Theme.accent(for: draft.kind))
                Text(L10n.t("review.title"))
                    .font(Theme.hudFont)
                Spacer(minLength: 0)
                if draft.needsReview {
                    Text(L10n.t("review.missingDate"))
                        .font(Theme.captionFont)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
            }

            TextField("Título", text: $draft.title, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 14, weight: .medium))
                .lineLimit(1...2)
                .focused($titleFocused)
                .accessibilityLabel("Título do lembrete")

            HStack(spacing: Theme.spacingM) {
                Picker("Tipo", selection: $draft.kind) {
                    ForEach(CaptureKind.allCases, id: \.self) { kind in
                        Label(hudKindName(kind), systemImage: kind.symbolName).tag(kind)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: 170)
                .accessibilityLabel("Tipo de captura")

                Picker("Prioridade", selection: $draft.priority) {
                    ForEach(Priority.allCases, id: \.self) { p in
                        Text(hudPriorityName(p)).tag(p)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: 130)
                .accessibilityLabel("Prioridade")

                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: Theme.spacingXS) {
                Toggle(isOn: $hasDate) {
                    Text("Data e hora").font(Theme.bodyFont)
                }
                .toggleStyle(.checkbox)
                .onChange(of: hasDate) { _, enabled in
                    if enabled {
                        if draft.dueDate == nil { draft.dueDate = Date().addingTimeInterval(3600) }
                    } else {
                        draft.dueDate = nil
                    }
                }

                if hasDate {
                    HStack(spacing: Theme.spacingS) {
                        DatePicker("", selection: dateBinding,
                                   displayedComponents: draft.isAllDay ? [.date] : [.date, .hourAndMinute])
                            .datePickerStyle(.compact)
                            .labelsHidden()
                            .accessibilityLabel("Quando")
                        Toggle("Dia todo", isOn: $draft.isAllDay)
                            .toggleStyle(.checkbox)
                            .font(Theme.captionFont)
                        Spacer(minLength: 0)
                    }
                }
            }

            HStack(spacing: Theme.spacingS) {
                Text("Vai para")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                if providers.isEmpty {
                    Text("apenas o Super Notes")
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(providers, id: \.self) { provider in
                        Label {
                            Text(shortProviderName(provider)).font(Theme.captionFont)
                        } icon: {
                            Image(systemName: providerSymbol(provider)).font(.system(size: 11))
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.07),
                                    in: Capsule(style: .continuous))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(provider.displayName)
                    }
                }
                Spacer(minLength: 0)
            }

            Spacer(minLength: 0)

            HStack(spacing: Theme.spacingS) {
                Button(L10n.t("action.save")) { onSave(normalized()) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button("Descartar", action: onDiscard)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)

                Spacer(minLength: 0)
                Text("Enter salva · Esc descarta")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            // Foco no título, que é o campo que o usuário mais corrige.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { titleFocused = true }
        }
    }

    /// Coerência final antes de salvar: sem data não há revisão pendente, e
    /// eventos ganham fim padrão.
    private func normalized() -> Note {
        var note = draft
        note.title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hasDate { note.dueDate = nil; note.endDate = nil }
        if let due = note.dueDate, note.kind == .event || note.kind == .meeting, note.endDate == nil {
            note.endDate = due.addingTimeInterval(TimeInterval(max(5, defaultDuration) * 60))
        }
        note.needsReview = false
        note.missingFields = []
        note.updatedAt = Date()
        return note
    }
}

// MARK: - Peças visuais

/// Fundo translúcido da cápsula.
private struct HUDVisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.state = .active
        view.blendingMode = .behindWindow
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = .hudWindow
        nsView.state = .active
    }
}

/// 32 barras derivadas das últimas amostras publicadas pelo gravador.
private struct HUDWaveform: View {
    let samples: [Float]
    let level: Float

    private static let barCount = 32

    var body: some View {
        GeometryReader { geo in
            let bars = Self.buckets(from: samples, level: level)
            let spacing: CGFloat = 3
            let barWidth = max(2, (geo.size.width - spacing * CGFloat(Self.barCount - 1)) / CGFloat(Self.barCount))
            HStack(alignment: .center, spacing: spacing) {
                ForEach(Array(bars.enumerated()), id: \.offset) { _, value in
                    Capsule(style: .continuous)
                        .fill(Color.accentColor.opacity(0.35 + Double(value) * 0.65))
                        .frame(width: barWidth,
                               height: max(3, CGFloat(value) * (geo.size.height - 4) + 3))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
            .animation(.spring(response: 0.24, dampingFraction: 0.6), value: samples)
        }
    }

    /// Reduz as amostras para 32 baldes; sem amostras, desenha uma linha viva
    /// baseada só no nível atual (evita a HUD parecer congelada).
    private static func buckets(from samples: [Float], level: Float) -> [Float] {
        guard !samples.isEmpty else {
            let base = min(1, max(0, level))
            return (0..<barCount).map { i in
                let wave = Float(abs(sin(Double(i) / 3.2)))
                return max(0.04, base * (0.35 + 0.65 * wave))
            }
        }
        var out: [Float] = []
        out.reserveCapacity(barCount)
        let bucket = max(1, samples.count / barCount)
        var i = 0
        while out.count < barCount {
            let end = min(samples.count, i + bucket)
            if i >= end {
                out.append(0.04)
            } else {
                let slice = samples[i..<end]
                let avg = slice.reduce(0, +) / Float(slice.count)
                out.append(min(1, max(0.04, avg)))
            }
            i += bucket
        }
        return out
    }
}

// MARK: - Helpers de rótulo (fileprivate para não colidir com Components.swift)

private func providerSymbol(_ provider: ProviderID) -> String {
    switch provider {
    case .appleCalendar: return "calendar"
    case .appleReminders: return "checklist"
    case .googleCalendar: return "globe"
    case .ics: return "doc.text"
    case .webhook: return "antenna.radiowaves.left.and.right"
    }
}

private func shortProviderName(_ provider: ProviderID) -> String {
    switch provider {
    case .appleCalendar: return "Calendário"
    case .appleReminders: return "Lembretes"
    case .googleCalendar: return "Google"
    case .ics: return ".ics"
    case .webhook: return "Webhook"
    }
}

private func hudKindName(_ kind: CaptureKind) -> String {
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

private func hudPriorityName(_ priority: Priority) -> String {
    switch priority {
    case .none: return "Sem prioridade"
    case .low: return "Baixa"
    case .normal: return "Normal"
    case .high: return "Alta"
    case .urgent: return "Urgente"
    }
}
