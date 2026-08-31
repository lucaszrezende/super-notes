import Foundation
import SwiftUI
import Combine

/// Contêiner de injeção de dependência do app. É o CONTRATO de integração:
/// cada serviço listado aqui precisa existir com exatamente esta assinatura de
/// init. Construído uma única vez, no início do ciclo de vida do app.
@MainActor
final class AppEnvironment: ObservableObject {

    // MARK: Serviços (ordem = ordem de dependência)
    let settingsStore: SettingsStore
    let noteStore: NoteStore
    let semanticIndex: SemanticIndex
    let audioArchive: AudioArchive
    let audioRecorder: AudioRecorder
    let hotkeys: HotkeyManager
    let whisperModels: WhisperModelManager
    let transcription: TranscriptionService
    let llm: LLMService
    let intentExtractor: IntentExtractor
    let summarizer: Summarizer
    let voiceCommands: VoiceCommandRouter
    let notifications: NotificationScheduler
    let fallbackDelivery: FallbackReminderDelivery
    let sync: SyncCoordinator
    let exporter: Exporter
    let digest: DigestScheduler
    let updateChecker: UpdateChecker
    let capture: CaptureController

    // MARK: Estado global de UI
    @Published var toast: Toast?
    @Published var selectedTab: MainTab = .inbox
    @Published var selectedSettingsTab: SettingsTab = .transcription
    @Published var selectedNoteID: UUID?
    @Published var isMainWindowVisible: Bool = false
    @Published var showOnboarding: Bool = false

    private var cancellables = Set<AnyCancellable>()
    private var toastDismissTask: Task<Void, Never>?
    private var updateTimer: Timer?

    init() {
        let settingsStore = SettingsStore()
        L10n.override = settingsStore.settings.uiLanguage

        let noteStore = NoteStore()
        let semanticIndex = SemanticIndex()
        let audioArchive = AudioArchive(settings: settingsStore)
        let audioRecorder = AudioRecorder()
        let hotkeys = HotkeyManager()
        let whisperModels = WhisperModelManager()
        let transcription = TranscriptionService(settings: settingsStore, models: whisperModels)
        let llm = LLMService(settings: settingsStore)
        let intentExtractor = IntentExtractor(llm: llm, settings: settingsStore)
        let summarizer = Summarizer(llm: llm, settings: settingsStore)
        let voiceCommands = VoiceCommandRouter(llm: llm, settings: settingsStore)
        let notifications = NotificationScheduler(settings: settingsStore)
        let fallbackDelivery = FallbackReminderDelivery(
            store: noteStore, settings: settingsStore, scheduler: notifications
        )
        let sync = SyncCoordinator(settings: settingsStore, store: noteStore)
        let exporter = Exporter(store: noteStore, settings: settingsStore)
        let digest = DigestScheduler(
            store: noteStore, settings: settingsStore,
            notifications: notifications, summarizer: summarizer, sync: sync
        )
        let updateChecker = UpdateChecker(settings: settingsStore)
        let capture = CaptureController(
            settings: settingsStore,
            store: noteStore,
            index: semanticIndex,
            recorder: audioRecorder,
            archive: audioArchive,
            transcription: transcription,
            extractor: intentExtractor,
            voiceCommands: voiceCommands,
            summarizer: summarizer,
            notifications: notifications,
            sync: sync
        )

        self.settingsStore = settingsStore
        self.noteStore = noteStore
        self.semanticIndex = semanticIndex
        self.audioArchive = audioArchive
        self.audioRecorder = audioRecorder
        self.hotkeys = hotkeys
        self.whisperModels = whisperModels
        self.transcription = transcription
        self.llm = llm
        self.intentExtractor = intentExtractor
        self.summarizer = summarizer
        self.voiceCommands = voiceCommands
        self.notifications = notifications
        self.fallbackDelivery = fallbackDelivery
        self.sync = sync
        self.exporter = exporter
        self.digest = digest
        self.updateChecker = updateChecker
        self.capture = capture

        // NÃO apresentar aqui: no primeiro render a NSWindow do WindowGroup
        // ainda não existe de verdade, e uma folha apresentada nesse instante é
        // construída mas nunca chega à tela. Quem dispara é
        // `presentOnboardingIfNeeded()`, chamado do onAppear da janela.
        self.showOnboarding = false
        wireUp()
    }

    private func wireUp() {
        // Repropaga mudanças dos serviços observáveis para as views que só
        // observam o AppEnvironment.
        settingsStore.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Idioma da interface acompanha os ajustes.
        settingsStore.$settings
            .map(\.uiLanguage)
            .removeDuplicates()
            .sink { L10n.override = $0 }
            .store(in: &cancellables)

        capture.onToast = { [weak self] toast in self?.show(toast) }
        sync.onToast = { [weak self] toast in self?.show(toast) }
    }

    /// Chamado uma vez pelo AppDelegate depois que a UI subiu.
    func bootstrap() async {
        await noteStore.load()
        await semanticIndex.load(notes: noteStore.notes)
        await notifications.bootstrap()
        await notifications.rescheduleAll(for: noteStore.notes)

        // Se o macOS recusou notificações a este app, os lembretes ainda
        // precisam chegar: a entrega alternativa alerta dentro do próprio app.
        if notifications.systemDeliveryUnavailable {
            fallbackDelivery.onAction = { [weak self] id, action in
                self?.notifications.onAction?(id, action)
            }
            fallbackDelivery.primeAsSeen()
            fallbackDelivery.start()
        }
        digest.start()
        installHotkeys()
        if settingsStore.settings.checkForUpdates {
            await updateChecker.checkInBackground()
            presentUpdateIfNeeded()
            startUpdateTimer()
        }
        await audioArchive.pruneExpired()
        Log.info("bootstrap concluído — \(noteStore.notes.count) notas")
    }

    func installHotkeys() {
        let s = settingsStore.settings
        hotkeys.unregisterAll()
        guard s.hotkeyEnabled else { return }
        hotkeys.registerCapture(
            keyCode: s.hotkeyKeyCode,
            modifiers: s.hotkeyModifiers,
            mode: s.hotkeyMode,
            onStart: { [weak self] in Task { @MainActor in await self?.capture.beginVoiceCapture() } },
            onStop: { [weak self] in Task { @MainActor in await self?.capture.finishVoiceCapture() } },
            onCancel: { [weak self] in Task { @MainActor in self?.capture.cancel() } }
        )
        if s.textCaptureEnabled {
            hotkeys.registerTextCapture(
                keyCode: s.textCaptureKeyCode,
                modifiers: s.textCaptureModifiers,
                action: { [weak self] in Task { @MainActor in await self?.capture.captureSelectedText() } }
            )
        }
    }

    /// Avisa sobre versão nova sem atropelar a primeira execução: quem acabou
    /// de instalar não deve receber um "atualize" antes de configurar o app.
    func presentUpdateIfNeeded() {
        guard settingsStore.settings.hasCompletedOnboarding else { return }
        guard !OnboardingWindowController.shared.isVisible else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            UpdatePromptController.shared.presentIfNeeded(
                checker: self.updateChecker, settings: self.settingsStore
            )
        }
    }

    /// Reverifica enquanto o app fica aberto — muita gente deixa rodando por
    /// semanas, e sem isso só saberia da atualização ao reiniciar.
    private func startUpdateTimer() {
        updateTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.settingsStore.settings.checkForUpdates else { return }
                await self.updateChecker.checkInBackground()
                self.presentUpdateIfNeeded()
            }
        }
        timer.tolerance = 15 * 60
        updateTimer = timer
    }

    func show(_ toast: Toast) {
        self.toast = toast
        toastDismissTask?.cancel()
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: toast.kind == .error ? 8_000_000_000 : 4_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { if self?.toast?.id == toast.id { self?.toast = nil } }
        }
    }

    func show(error: Error) {
        let appErr = error as? AppError
        show(Toast(kind: .error,
                   title: appErr?.errorDescription ?? error.localizedDescription,
                   message: appErr?.recoverySuggestion))
    }

    func openMainWindow(tab: MainTab? = nil) {
        if let tab { selectedTab = tab }
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(name: .superNotesOpenMainWindow, object: nil)
    }

    /// Apresenta a introdução no ciclo seguinte ao surgimento da janela.
    /// Apresentar durante o primeiro render faz a folha ser construída e
    /// descartada em silêncio — o conteúdo roda o onAppear e nada aparece.
    func presentOnboardingIfNeeded() {
        guard !settingsStore.settings.hasCompletedOnboarding else { return }
        guard !OnboardingWindowController.shared.isVisible else { return }
        // Fora do ciclo de atualização do SwiftUI: criar uma NSWindow durante
        // um `body`/`onAppear` colapsa o layout das janelas já existentes.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  !self.settingsStore.settings.hasCompletedOnboarding,
                  !OnboardingWindowController.shared.isVisible else { return }
            self.showOnboarding = true
            OnboardingWindowController.shared.show(env: self)
        }
    }

    /// Reabrir a introdução a partir dos Ajustes.
    func presentOnboarding() {
        showOnboarding = true
        OnboardingWindowController.shared.show(env: self)
    }

    func completeOnboarding() {
        settingsStore.settings.hasCompletedOnboarding = true
        settingsStore.saveNow()
        showOnboarding = false
        OnboardingWindowController.shared.close()
    }
}

extension Notification.Name {
    static let superNotesOpenMainWindow = Notification.Name("com.supernotes.openMainWindow")
    static let superNotesOpenSettings = Notification.Name("com.supernotes.openSettings")
    static let superNotesNoteChanged = Notification.Name("com.supernotes.noteChanged")
}
