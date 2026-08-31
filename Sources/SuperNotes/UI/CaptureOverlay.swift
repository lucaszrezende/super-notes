import SwiftUI
import AppKit
import Combine

/// Margem em volta da cápsula para a sombra `Elevation.floating` (raio 24 + y 8)
/// não ser cortada pela borda da janela. Compartilhada entre o painel (tamanho)
/// e a view (padding) — uma fonte de verdade só.
private let hudShadowPadding: CGFloat = 34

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

        // Reduzir Movimento: some sem fade nem encolhimento (mesmo critério
        // da entrega de lembretes — animação AppKit também respeita o ajuste).
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil)
            return
        }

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
            } else if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                // Reduzir Movimento: muda de tamanho sem morfar.
                panel.setFrame(frame, display: true)
            } else {
                // Duração casada com o ritmo das springs do Theme.Motion, para
                // janela e conteúdo assentarem juntos (sem corte seco).
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.26
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.0)
                    panel.animator().setFrame(frame, display: true)
                }
            }
        }

        if isFirstAppearance {
            // Reduzir Movimento: aparece de uma vez, sem fade.
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            panel.alphaValue = reduceMotion ? 1 : 0
            panel.orderFrontRegardless()
            if !reduceMotion {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.18
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1
                }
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
        // Mesma altura da gravação: a transição mais frequente do app acontece
        // sem a janela se mexer — a waveform apenas congela no lugar.
        case .transcribing: height = 132
        case .thinking, .saving: height = 108
        case .awaitingFollowUp: height = 140
        case .review: height = 356
        case .success: height = 140
        case .failure: height = 164
        }
        return CGSize(width: Theme.hudWidth + hudShadowPadding * 2,
                      height: height + hudShadowPadding * 2)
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
            .padding(hudShadowPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct OverlayCapsule: View {
    @ObservedObject var capture: CaptureController
    @ObservedObject var recorder: AudioRecorder
    @ObservedObject var settings: SettingsStore

    @State private var appeared = false
    private let cornerRadius: CGFloat = 20

    var body: some View {
        content
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(HUDVisualEffect())
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
            )
            .overlay(
                // Fio de luz no topo: vidro de verdade pega luz de cima.
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(colors: [Color.white.opacity(0.18), .clear],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 1
                    )
            )
            .shadow(color: Theme.Elevation.floating.color,
                    radius: Theme.Elevation.floating.radius,
                    y: Theme.Elevation.floating.y)
            .scaleEffect(appeared ? 1 : 0.92)
            .offset(y: appeared ? 0 : 10)
            .opacity(appeared ? 1 : 0)
            .onAppear {
                withAnimation(Theme.Motion.ok(Theme.Motion.emphasized)) { appeared = true }
            }
            // A troca de "página" respira com a spring de destaque — nunca um
            // corte seco entre estados.
            .animation(Theme.Motion.ok(Theme.Motion.emphasized), value: stateKey)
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
                .standardTransition()

        case .transcribing(let fraction, let message):
            TranscribingContent(fraction: fraction,
                                message: message,
                                waveform: recorder.waveform,
                                liveTranscript: capture.liveTranscript)
                .standardTransition()

        case .thinking:
            ThinkingContent(headline: L10n.t("capture.thinking"))
                .standardTransition()

        case .saving:
            SavingContent(headline: L10n.t("capture.saving"))
                .standardTransition()

        case .awaitingFollowUp(let question, let draft):
            FollowUpContent(question: question, draft: draft) {
                Task { await capture.answerFollowUp() }
            } onSkip: {
                capture.editFollowUpDraft()
            }
            .standardTransition()

        case .review(let note):
            ReviewForm(note: note,
                       providers: orderedProviders,
                       defaultDuration: settings.settings.defaultEventDurationMinutes) { edited in
                Task { await capture.confirmReview(edited) }
            } onDiscard: {
                capture.discardReview()
            }
            .id(note.id)
            .standardTransition()

        case .success(let note, let targets):
            SuccessContent(note: note, targets: targets)
                .standardTransition()

        case .failure(let message, let recovery):
            FailureContent(message: message, recovery: recovery) {
                Task { await capture.retry() }
            } onDismiss: {
                capture.dismissFailure()
            }
            .standardTransition()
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
                RecordingDot(level: level)
                Text(isMeeting ? "Reunião em andamento" : L10n.t("capture.listening"))
                    .font(Theme.hudFont)
                Spacer(minLength: Theme.spacingS)
                // Cronômetro em dígitos monoespaçados: o texto não "dança"
                // enquanto os segundos correm.
                Text(Fmt.duration(isMeeting ? meetingElapsed : elapsed))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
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

/// Ponto vermelho de gravação: respiração lenta (~2 s) somada a uma resposta
/// sutil ao nível da voz. Sem `repeatForever` — o tempo vem do TimelineView,
/// e com Reduzir Movimento o ponto fica estático.
private struct RecordingDot: View {
    let level: Float
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                dot(scale: 1, glow: 0.35)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    let breath = 0.5 + 0.5 * sin(t * .pi)          // período 2 s
                    let voice = Double(min(1, max(0, level)))
                    dot(scale: 0.90 + 0.10 * breath + 0.08 * voice,
                        glow: 0.20 + 0.30 * breath + 0.35 * voice)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func dot(scale: Double, glow: Double) -> some View {
        Circle()
            .fill(Color.red)
            .frame(width: 9, height: 9)
            .scaleEffect(scale)
            .shadow(color: .red.opacity(glow), radius: 4)
    }
}

private struct TranscribingContent: View {
    let fraction: Double
    let message: String
    let waveform: [Float]
    let liveTranscript: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(spacing: Theme.spacingS) {
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(L10n.t("capture.transcribing"))
                    .font(Theme.hudFont)
                Spacer(minLength: Theme.spacingS)
                if fraction >= 0 {
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            // Continuidade visual: a MESMA waveform da gravação, congelada,
            // vira a barra de progresso — nada é substituído, só muda de papel.
            HUDWaveform(samples: waveform, level: 0, progress: fraction)
                .frame(height: 36)
                .accessibilityLabel("Progresso da transcrição")
                .accessibilityValue(fraction >= 0 ? "\(Int((fraction * 100).rounded())) por cento" : "em andamento")

            Text(liveTranscript.isEmpty ? message : liveTranscript)
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ThinkingContent: View {
    let headline: String

    var body: some View {
        HStack(spacing: Theme.spacingM) {
            ThinkingDots()
            Text(headline)
                .font(Theme.hudFont)
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(headline)
    }
}

/// Três pontos com pulso defasado, dirigidos pelo relógio do TimelineView —
/// determinístico, sem estado e imune a reinícios de animação.
private struct ThinkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                dots { _ in 0.7 }
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    dots { i in
                        // Cada ponto atrasado 0,18 s em relação ao anterior.
                        0.5 + 0.5 * sin((t - Double(i) * 0.18) * 2 * .pi / 1.1)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    // @escaping: o closure vive dentro do ForEach (escapa do escopo da função).
    private func dots(intensity: @escaping (Int) -> Double) -> some View {
        HStack(spacing: 6) {
            ForEach(0..<3, id: \.self) { i in
                let k = intensity(i)
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 8, height: 8)
                    .scaleEffect(0.55 + 0.45 * k)
                    .opacity(0.35 + 0.65 * k)
            }
        }
    }
}

private struct SavingContent: View {
    let headline: String

    var body: some View {
        HStack(spacing: Theme.spacingM) {
            ProgressView()
                .controlSize(.small)
            Text(headline)
                .font(Theme.hudFont)
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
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
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(question)
                    .font(Theme.hudFont)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            HStack(spacing: Theme.spacingXS + 2) {
                KindIcon(kind: draft.kind, size: 18)
                Text(draft.title)
                    .font(Theme.bodyFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: Theme.spacingS) {
                Button(action: onSpeak) {
                    Label("Responder por voz", systemImage: "mic.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .help("Segure o atalho de captura e fale a resposta")

                Button("Preencher à mão", action: onSkip)
                    .buttonStyle(.bordered)
                    .help("Abrir a revisão para completar manualmente")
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
        HStack(alignment: .top, spacing: Theme.spacingM) {
            DrawnCheckmark()
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: Theme.spacingXS + 2) {
                Text(note.title)
                    .font(Theme.hudFont)
                    .lineLimit(1)

                if !note.body.isEmpty {
                    Text(note.body)
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                // Destinos como mini-badges: onde a nota foi parar, de relance.
                HStack(spacing: Theme.spacingXS + 2) {
                    if let due = note.dueDate {
                        MiniBadge(text: Fmt.relative(due), symbol: "clock")
                    }
                    if targets.isEmpty {
                        MiniBadge(text: "Super Notes", symbol: "tray.full")
                            .accessibilityLabel("Salvo apenas no Super Notes")
                    } else {
                        ForEach(Array(targets.prefix(3)), id: \.self) { provider in
                            MiniBadge(text: shortProviderName(provider),
                                      symbol: providerSymbol(provider))
                                .accessibilityLabel(provider.displayName)
                        }
                        if targets.count > 3 {
                            MiniBadge(text: "+\(targets.count - 3)", symbol: "ellipsis")
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
    }
}

/// Círculo verde com o checkmark que se DESENHA (trim 0→1) — o momento de
/// recompensa da captura. Com Reduzir Movimento, aparece pronto.
private struct DrawnCheckmark: View {
    @State private var shown = false
    @State private var drawn = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.green.gradient)
            CheckmarkShape()
                .trim(from: 0, to: drawn ? 1 : 0)
                .stroke(.white, style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
                .padding(8)
        }
        .frame(width: 32, height: 32)
        .scaleEffect(shown ? 1 : 0.4)
        .opacity(shown ? 1 : 0)
        .onAppear {
            withAnimation(Theme.Motion.ok(Theme.Motion.emphasized)) { shown = true }
            // O traço começa quando o círculo já quase assentou.
            withAnimation(Theme.Motion.ok(Theme.Motion.emphasized.delay(0.10))) { drawn = true }
        }
        .accessibilityLabel("Salvo")
    }
}

/// Traço do checkmark em coordenadas relativas, para o trim animar o desenho.
private struct CheckmarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + rect.width * 0.05, y: rect.minY + rect.height * 0.55))
        p.addLine(to: CGPoint(x: rect.minX + rect.width * 0.38, y: rect.minY + rect.height * 0.85))
        p.addLine(to: CGPoint(x: rect.minX + rect.width * 0.95, y: rect.minY + rect.height * 0.18))
        return p
    }
}

private struct FailureContent: View {
    let message: String
    let recovery: String?
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Theme.spacingM) {
            // Âmbar, não vermelho: o erro é um contratempo, não uma catástrofe.
            ZStack {
                Circle().fill(Color.orange.opacity(0.16))
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.orange)
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Theme.spacingS) {
                Text(message)
                    .font(Theme.bodyFont.weight(.medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if let recovery, !recovery.isEmpty {
                    Text(recovery)
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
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
        .frame(maxHeight: .infinity)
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

    private var trimmedTitleEmpty: Bool {
        draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingM) {
            header
            titleField
            kindRow
            dateSection
            providersRow

            Spacer(minLength: 0)

            footer
        }
        .onAppear {
            // Foco no título, que é o campo que o usuário mais corrige.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { titleFocused = true }
        }
    }

    private var header: some View {
        HStack(spacing: Theme.spacingS) {
            // KindIcon: a mesma âncora de identidade das listas, trocando com
            // uma transição suave quando o tipo muda no picker.
            ZStack {
                KindIcon(kind: draft.kind, size: 26)
                    .id(draft.kind)
                    .standardTransition()
            }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: draft.kind)

            Text(L10n.t("review.title"))
                .font(Theme.hudFont)
            Spacer(minLength: 0)
            if draft.needsReview {
                Label {
                    Text(L10n.t("review.missingDate")).font(Theme.captionFont)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill").font(.system(size: 11))
                }
                .foregroundStyle(.orange)
                .lineLimit(1)
            }
        }
    }

    /// Campo grande, com anel de foco próprio — o título é o protagonista.
    private var titleField: some View {
        TextField("Título", text: $draft.title, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .lineLimit(1...2)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                    .fill(Color.primary.opacity(titleFocused ? 0.06 : 0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                    .strokeBorder(titleFocused ? Color.accentColor.opacity(0.7)
                                               : Color.primary.opacity(0.10),
                                  lineWidth: 1)
            )
            .animation(Theme.Motion.ok(Theme.Motion.quick), value: titleFocused)
            .focused($titleFocused)
            .accessibilityLabel("Título do lembrete")
    }

    private var kindRow: some View {
        HStack(spacing: Theme.spacingM) {
            Picker("Tipo", selection: $draft.kind) {
                ForEach(CaptureKind.allCases, id: \.self) { kind in
                    Label(hudKindName(kind), systemImage: kind.symbolName).tag(kind)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(maxWidth: 170)
            .help("Tipo da captura")
            .accessibilityLabel("Tipo de captura")

            Picker("Prioridade", selection: $draft.priority) {
                ForEach(Priority.allCases, id: \.self) { p in
                    Text(hudPriorityName(p)).tag(p)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(maxWidth: 130)
            .help("Prioridade")
            .accessibilityLabel("Prioridade")

            Spacer(minLength: 0)
        }
    }

    private var dateSection: some View {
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
                        .help("Quando o lembrete deve tocar")
                        .accessibilityLabel("Quando")
                    Toggle("Dia todo", isOn: $draft.isAllDay)
                        .toggleStyle(.checkbox)
                        .font(Theme.captionFont)
                        .help("Sem horário — vale o dia inteiro")
                    Spacer(minLength: 0)
                }
                .standardTransition()
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: hasDate)
    }

    private var providersRow: some View {
        HStack(spacing: Theme.spacingXS + 2) {
            Text("Vai para")
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
            if providers.isEmpty {
                MiniBadge(text: "apenas o Super Notes", symbol: "tray.full")
            } else {
                ForEach(Array(providers.prefix(4)), id: \.self) { provider in
                    MiniBadge(text: shortProviderName(provider),
                              symbol: providerSymbol(provider))
                        .help("Destino ativo — configure em Ajustes › Integrações")
                        .accessibilityLabel(provider.displayName)
                }
                if providers.count > 4 {
                    MiniBadge(text: "+\(providers.count - 4)", symbol: "ellipsis")
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var footer: some View {
        HStack(spacing: Theme.spacingS) {
            Button(L10n.t("action.save")) { onSave(normalized()) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedTitleEmpty)

            Button("Descartar", action: onDiscard)
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)

            Spacer(minLength: 0)
            Text("Enter salva · Esc descarta")
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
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

/// 32 barras derivadas das últimas amostras do gravador, acesas pelo
/// `brandGradient` varrendo o conjunto inteiro (como no ícone do app).
///
/// Dois papéis, uma forma só:
/// - `progress == nil`: waveform VIVA, seguindo o áudio.
/// - `progress != nil`: a mesma forma CONGELADA, revelada da esquerda para a
///   direita como barra de progresso (`< 0` = varredura indeterminada).
private struct HUDWaveform: View {
    let samples: [Float]
    let level: Float
    var progress: Double? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let barCount = 32

    var body: some View {
        GeometryReader { geo in
            let values = Self.buckets(from: samples, level: level)
            ZStack(alignment: .leading) {
                if let progress {
                    // Trilho: a forma apagada por baixo…
                    WaveformBars(values: values, tint: .primary)
                        .opacity(0.20)
                    // …e a mesma forma acesa, revelada pelo progresso.
                    litBars(values: values, fraction: progress, width: geo.size.width)
                } else {
                    Theme.brandGradient
                        .mask { WaveformBars(values: values, tint: .black) }
                        .animation(Theme.Motion.ok(Theme.Motion.quick), value: samples)
                }
            }
        }
    }

    @ViewBuilder
    private func litBars(values: [Float], fraction: Double, width: CGFloat) -> some View {
        let lit = Theme.brandGradient.mask { WaveformBars(values: values, tint: .black) }
        if fraction >= 0 {
            lit
                .mask(alignment: .leading) {
                    // Frente com desvanecimento curto, para o avanço não
                    // "acender" uma barra com corte seco no meio.
                    HStack(spacing: 0) {
                        Rectangle()
                        LinearGradient(colors: [.black, .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: 14)
                    }
                    .frame(width: max(0, width * min(1, fraction) + 14), alignment: .leading)
                }
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: fraction)
        } else if reduceMotion {
            lit.opacity(0.45)
        } else {
            // Indeterminado: uma janela de luz varre a forma congelada.
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let phase = t.truncatingRemainder(dividingBy: 1.6) / 1.6
                let span = width * 0.35
                lit.mask(alignment: .leading) {
                    LinearGradient(colors: [.clear, .black, .black, .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: span)
                        .offset(x: (width + span) * phase - span)
                }
            }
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

/// As barras em si. A opacidade de cada barra codifica a intensidade — usada
/// como máscara, vira brilho no gradiente; usada direta, vira o trilho apagado.
private struct WaveformBars: View {
    let values: [Float]
    var tint: Color = .black

    var body: some View {
        GeometryReader { geo in
            let spacing: CGFloat = 3
            let count = max(1, values.count)
            let barWidth = max(2, (geo.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            HStack(alignment: .center, spacing: spacing) {
                ForEach(values.indices, id: \.self) { i in
                    Capsule(style: .continuous)
                        .fill(tint.opacity(0.35 + Double(values[i]) * 0.65))
                        .frame(width: barWidth,
                               height: max(3, CGFloat(values[i]) * (geo.size.height - 4) + 3))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
        }
    }
}

/// Cápsula mínima de metadado (destino, data) — icone + texto em caption.
private struct MiniBadge: View {
    let text: String
    let symbol: String

    var body: some View {
        Label {
            Text(text).font(Theme.captionFont)
        } icon: {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
        }
        .lineLimit(1)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.06), in: Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))
        .foregroundStyle(.secondary)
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
