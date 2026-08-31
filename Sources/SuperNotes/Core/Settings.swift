import Foundation
import Combine

enum TranscriptionEngineID: String, Codable, CaseIterable, Sendable {
    case whisperCpp = "whisper.cpp"
    case appleSpeech = "apple.speech"

    var displayName: String {
        switch self {
        case .whisperCpp: return "Whisper (local, whisper.cpp)"
        case .appleSpeech: return "Reconhecimento da Apple (sem download)"
        }
    }
}

enum LLMBackendID: String, Codable, CaseIterable, Sendable {
    case ollama = "ollama"
    case llamaServer = "llama.server"
    case none = "none"

    var displayName: String {
        switch self {
        case .ollama: return "Ollama"
        case .llamaServer: return "llama.cpp server (OpenAI-compatible)"
        case .none: return "Sem LLM (só parser determinístico)"
        }
    }
}

enum HotkeyMode: String, Codable, CaseIterable, Sendable {
    case pushToTalk   // segura o atalho para falar, solta para transcrever
    case toggle       // aperta para começar, aperta de novo para parar
    case modifierHold // segura um modificador puro (ex.: ⌥ direito) — exige Acessibilidade

    var displayName: String {
        switch self {
        case .pushToTalk: return "Segurar para falar"
        case .toggle: return "Alternar (liga/desliga)"
        case .modifierHold: return "Segurar modificador"
        }
    }
}

enum UILanguage: String, Codable, CaseIterable, Sendable {
    case auto, pt, en
    var displayName: String {
        switch self {
        case .auto: return "Automático"
        case .pt: return "Português"
        case .en: return "English"
        }
    }
}

/// Configuração persistida em ~/Library/Application Support/SuperNotes/settings.json.
/// Struct Codable pura — a persistência e a observação ficam no `SettingsStore`.
struct Settings: Codable, Hashable, Sendable {

    // MARK: Transcrição
    var transcriptionEngine: TranscriptionEngineID = .whisperCpp
    /// id do WhisperModelInfo, ex.: "large-v3-turbo"
    var whisperModelID: String = "large-v3-turbo"
    /// Caminho do binário whisper-cli. Vazio = descoberta automática.
    var whisperBinaryPath: String = ""
    var whisperThreads: Int = 8
    var whisperUseGPU: Bool = true
    /// "auto" ou código ISO ("pt", "en")
    var spokenLanguage: String = "auto"
    /// Prompt inicial que melhora nomes próprios e jargão do usuário
    var whisperInitialPrompt: String = ""
    var whisperBeamSize: Int = 5

    // MARK: LLM
    var llmBackend: LLMBackendID = .ollama
    var ollamaBaseURL: String = "http://127.0.0.1:11434"
    var ollamaModel: String = "qwen3:4b"
    var llamaServerBaseURL: String = "http://127.0.0.1:8080"
    var llamaServerModel: String = "local-model"
    var llmTemperature: Double = 0.1
    var llmTimeoutSeconds: Double = 60
    /// Desliga o "thinking" em modelos que suportam (qwen3), para latência menor
    var llmDisableThinking: Bool = true

    // MARK: Atalho global
    var hotkeyMode: HotkeyMode = .pushToTalk
    /// Virtual keycode (kVK_*). 49 = Space
    var hotkeyKeyCode: UInt32 = 49
    /// Máscara Carbon: cmdKey/optionKey/controlKey/shiftKey combinados
    var hotkeyModifiers: UInt32 = 2048 // optionKey
    var hotkeyEnabled: Bool = true
    /// Atalho separado para capturar o texto selecionado / clipboard
    var textCaptureKeyCode: UInt32 = 49
    var textCaptureModifiers: UInt32 = 2560 // optionKey + shiftKey
    var textCaptureEnabled: Bool = true
    var minimumRecordingSeconds: Double = 0.4

    // MARK: Destinos de sincronização
    var enabledProviders: Set<ProviderID> = [.appleCalendar]
    var appleCalendarIdentifier: String = ""
    var appleRemindersListIdentifier: String = ""
    var googleClientID: String = ""
    var googleCalendarID: String = "primary"
    var icsExportDirectory: String = ""
    var webhookURL: String = ""
    var webhookIncludeTranscript: Bool = false

    // MARK: Comportamento de lembrete
    var defaultAlarmsMinutesBefore: [Int] = [0, 10]
    var defaultEventDurationMinutes: Int = 60
    /// Hora padrão quando o usuário diz só um dia ("sexta") sem horário
    var defaultTimeOfDayHour: Int = 9
    var defaultTimeOfDayMinute: Int = 0
    /// Mostra uma folha de revisão antes de salvar
    var confirmBeforeSaving: Bool = true
    /// Se faltar data em um lembrete, pergunta por voz
    var askFollowUpWhenMissing: Bool = true

    // MARK: Notificações
    var notificationsEnabled: Bool = true
    var quietHoursEnabled: Bool = false
    var quietHoursStartHour: Int = 22
    var quietHoursEndHour: Int = 7
    var digestEnabled: Bool = true
    var digestHour: Int = 8
    var digestMinute: Int = 0

    // MARK: Privacidade / armazenamento
    var keepAudio: Bool = true
    var audioRetentionDays: Int = 30
    var autoBackupEnabled: Bool = true
    var backupRetentionCount: Int = 10

    // MARK: Interface
    var uiLanguage: UILanguage = .auto
    var launchAtLogin: Bool = false
    var hideDockIcon: Bool = false
    var showMenuBarIcon: Bool = true
    var checkForUpdates: Bool = true
    var hasCompletedOnboarding: Bool = false
    /// Modo reunião: tamanho do bloco de áudio transcrito incrementalmente
    var meetingChunkSeconds: Double = 30

    static let `default` = Settings()

    // Decodificação tolerante: campos novos em versões futuras não quebram o
    // arquivo do usuário, e campos ausentes voltam ao default.
    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func d<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) .flatMap { $0 } ?? fallback
        }
        let def = Settings()
        transcriptionEngine = d(.transcriptionEngine, def.transcriptionEngine)
        whisperModelID = d(.whisperModelID, def.whisperModelID)
        whisperBinaryPath = d(.whisperBinaryPath, def.whisperBinaryPath)
        whisperThreads = d(.whisperThreads, def.whisperThreads)
        whisperUseGPU = d(.whisperUseGPU, def.whisperUseGPU)
        spokenLanguage = d(.spokenLanguage, def.spokenLanguage)
        whisperInitialPrompt = d(.whisperInitialPrompt, def.whisperInitialPrompt)
        whisperBeamSize = d(.whisperBeamSize, def.whisperBeamSize)
        llmBackend = d(.llmBackend, def.llmBackend)
        ollamaBaseURL = d(.ollamaBaseURL, def.ollamaBaseURL)
        ollamaModel = d(.ollamaModel, def.ollamaModel)
        llamaServerBaseURL = d(.llamaServerBaseURL, def.llamaServerBaseURL)
        llamaServerModel = d(.llamaServerModel, def.llamaServerModel)
        llmTemperature = d(.llmTemperature, def.llmTemperature)
        llmTimeoutSeconds = d(.llmTimeoutSeconds, def.llmTimeoutSeconds)
        llmDisableThinking = d(.llmDisableThinking, def.llmDisableThinking)
        hotkeyMode = d(.hotkeyMode, def.hotkeyMode)
        hotkeyKeyCode = d(.hotkeyKeyCode, def.hotkeyKeyCode)
        hotkeyModifiers = d(.hotkeyModifiers, def.hotkeyModifiers)
        hotkeyEnabled = d(.hotkeyEnabled, def.hotkeyEnabled)
        textCaptureKeyCode = d(.textCaptureKeyCode, def.textCaptureKeyCode)
        textCaptureModifiers = d(.textCaptureModifiers, def.textCaptureModifiers)
        textCaptureEnabled = d(.textCaptureEnabled, def.textCaptureEnabled)
        minimumRecordingSeconds = d(.minimumRecordingSeconds, def.minimumRecordingSeconds)
        enabledProviders = d(.enabledProviders, def.enabledProviders)
        appleCalendarIdentifier = d(.appleCalendarIdentifier, def.appleCalendarIdentifier)
        appleRemindersListIdentifier = d(.appleRemindersListIdentifier, def.appleRemindersListIdentifier)
        googleClientID = d(.googleClientID, def.googleClientID)
        googleCalendarID = d(.googleCalendarID, def.googleCalendarID)
        icsExportDirectory = d(.icsExportDirectory, def.icsExportDirectory)
        webhookURL = d(.webhookURL, def.webhookURL)
        webhookIncludeTranscript = d(.webhookIncludeTranscript, def.webhookIncludeTranscript)
        defaultAlarmsMinutesBefore = d(.defaultAlarmsMinutesBefore, def.defaultAlarmsMinutesBefore)
        defaultEventDurationMinutes = d(.defaultEventDurationMinutes, def.defaultEventDurationMinutes)
        defaultTimeOfDayHour = d(.defaultTimeOfDayHour, def.defaultTimeOfDayHour)
        defaultTimeOfDayMinute = d(.defaultTimeOfDayMinute, def.defaultTimeOfDayMinute)
        confirmBeforeSaving = d(.confirmBeforeSaving, def.confirmBeforeSaving)
        askFollowUpWhenMissing = d(.askFollowUpWhenMissing, def.askFollowUpWhenMissing)
        notificationsEnabled = d(.notificationsEnabled, def.notificationsEnabled)
        quietHoursEnabled = d(.quietHoursEnabled, def.quietHoursEnabled)
        quietHoursStartHour = d(.quietHoursStartHour, def.quietHoursStartHour)
        quietHoursEndHour = d(.quietHoursEndHour, def.quietHoursEndHour)
        digestEnabled = d(.digestEnabled, def.digestEnabled)
        digestHour = d(.digestHour, def.digestHour)
        digestMinute = d(.digestMinute, def.digestMinute)
        keepAudio = d(.keepAudio, def.keepAudio)
        audioRetentionDays = d(.audioRetentionDays, def.audioRetentionDays)
        autoBackupEnabled = d(.autoBackupEnabled, def.autoBackupEnabled)
        backupRetentionCount = d(.backupRetentionCount, def.backupRetentionCount)
        uiLanguage = d(.uiLanguage, def.uiLanguage)
        launchAtLogin = d(.launchAtLogin, def.launchAtLogin)
        hideDockIcon = d(.hideDockIcon, def.hideDockIcon)
        showMenuBarIcon = d(.showMenuBarIcon, def.showMenuBarIcon)
        checkForUpdates = d(.checkForUpdates, def.checkForUpdates)
        hasCompletedOnboarding = d(.hasCompletedOnboarding, def.hasCompletedOnboarding)
        meetingChunkSeconds = d(.meetingChunkSeconds, def.meetingChunkSeconds)
    }
}

/// Fonte de verdade observável das configurações. Grava com debounce para não
/// escrever em disco a cada tecla digitada num campo de texto.
@MainActor
final class SettingsStore: ObservableObject {
    @Published var settings: Settings {
        didSet { scheduleSave() }
    }

    private var saveWorkItem: DispatchWorkItem?

    init() {
        if let data = try? Data(contentsOf: Paths.settingsFile),
           let decoded = try? JSONDecoder().decode(Settings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = Settings()
        }
    }

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let snapshot = settings
        let item = DispatchWorkItem {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try Paths.writeAtomically(try encoder.encode(snapshot), to: Paths.settingsFile)
            } catch {
                Log.error(error, context: "salvando settings", category: "settings")
            }
        }
        saveWorkItem = item
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    func saveNow() {
        saveWorkItem?.cancel()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(settings) {
            try? Paths.writeAtomically(data, to: Paths.settingsFile)
        }
    }

    func isProviderEnabled(_ p: ProviderID) -> Bool { settings.enabledProviders.contains(p) }

    func setProvider(_ p: ProviderID, enabled: Bool) {
        if enabled { settings.enabledProviders.insert(p) } else { settings.enabledProviders.remove(p) }
    }

    /// True se agora estamos dentro do período silencioso configurado.
    func isWithinQuietHours(_ date: Date = Date()) -> Bool {
        guard settings.quietHoursEnabled else { return false }
        let hour = Calendar.current.component(.hour, from: date)
        let start = settings.quietHoursStartHour, end = settings.quietHoursEndHour
        return start <= end ? (hour >= start && hour < end) : (hour >= start || hour < end)
    }
}
