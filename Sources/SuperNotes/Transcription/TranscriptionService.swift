import Foundation
import Combine

/// Fachada de transcrição usada pelo resto do app.
///
/// Escolhe o motor conforme os Ajustes, resolve o binário do whisper-cli e o
/// caminho do modelo, publica progresso e — o mais importante — cai
/// automaticamente para o reconhecimento da Apple quando o Whisper não está
/// pronto, sempre registrando o motivo no log.
@MainActor
final class TranscriptionService: ObservableObject {

    @Published private(set) var progress: ProgressState = .idle

    private let settings: SettingsStore
    private let models: WhisperModelManager

    /// Reaproveitado entre capturas: criar um SFSpeechRecognizer novo a cada vez
    /// desperdiça a inicialização do serviço de fala.
    private let appleEngine = AppleSpeechEngine()

    /// Cache do motor Whisper, invalidado quando a configuração muda.
    private var cachedWhisper: WhisperCppEngine?
    private var cachedWhisperSignature: String?

    /// Último motivo pelo qual o Whisper foi descartado — exposto para a UI
    /// conseguir explicar por que a transcrição usou o motor da Apple.
    private(set) var lastFallbackReason: String?

    init(settings: SettingsStore, models: WhisperModelManager) {
        self.settings = settings
        self.models = models
    }

    // MARK: - Descoberta do binário

    /// Ordem do contrato: caminho configurado → whisper-cli → whisper-cpp → main.
    func resolvedWhisperBinary() -> String? {
        let configured = settings.settings.whisperBinaryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty {
            if FileManager.default.isExecutableFile(atPath: configured) { return configured }
            Log.warn("whisperBinaryPath configurado não é executável: \(configured)", category: "transcription")
        }
        for name in ["whisper-cli", "whisper-cpp", "main"] {
            if let found = Shell.which(name) { return found }
        }
        return nil
    }

    /// Caminho do modelo escolhido nos Ajustes, se já estiver em disco.
    func resolvedModelPath() -> String? {
        models.existingURL(for: settings.settings.whisperModelID)?.path
    }

    // MARK: - Seleção de motor

    func activeEngine() -> TranscriptionEngine {
        let config = settings.settings
        guard config.transcriptionEngine == .whisperCpp else {
            lastFallbackReason = nil
            return appleEngine
        }
        guard let binary = resolvedWhisperBinary() else {
            fallBack(reason: AppError.whisperBinaryMissing.errorDescription ?? "whisper-cli ausente.")
            return appleEngine
        }
        guard let modelPath = resolvedModelPath() else {
            fallBack(reason: AppError.whisperModelMissing(config.whisperModelID).errorDescription
                     ?? "Modelo Whisper ausente.")
            return appleEngine
        }
        lastFallbackReason = nil
        return whisperEngine(binary: binary, modelPath: modelPath, config: config)
    }

    private func whisperEngine(binary: String, modelPath: String, config: Settings) -> WhisperCppEngine {
        let signature = [
            binary, modelPath, String(config.whisperThreads),
            String(config.whisperUseGPU), String(config.whisperBeamSize), config.whisperModelID
        ].joined(separator: "|")

        if let cached = cachedWhisper, cachedWhisperSignature == signature { return cached }

        let engine = WhisperCppEngine(
            binaryPath: binary,
            modelPath: modelPath,
            threads: config.whisperThreads,
            useGPU: config.whisperUseGPU,
            beamSize: config.whisperBeamSize,
            modelID: config.whisperModelID
        )
        cachedWhisper = engine
        cachedWhisperSignature = signature
        return engine
    }

    private func fallBack(reason: String) {
        if lastFallbackReason != reason {
            Log.warn("Whisper indisponível (\(reason)) — usando o reconhecimento da Apple.", category: "transcription")
        }
        lastFallbackReason = reason
        cachedWhisper = nil
        cachedWhisperSignature = nil
    }

    // MARK: - Prontidão

    func readiness() async -> EngineReadiness {
        let engine = activeEngine()
        let base = await engine.readiness()
        guard let reason = lastFallbackReason else { return base }
        // Whisper era o motor pedido: deixa claro que estamos no plano B.
        if base.isReady {
            return .ready("\(base.summary) · plano B (Whisper indisponível: \(reason))")
        }
        return .notReady(base.summary, "\(reason) \(base.blockingIssue ?? "")".trimmingCharacters(in: .whitespaces))
    }

    // MARK: - Transcrição

    func transcribe(audioURL: URL) async throws -> TranscriptionResult {
        let config = settings.settings
        let language = config.spokenLanguage
        let prompt = config.whisperInitialPrompt

        progress = ProgressState(fraction: 0, message: "Transcrevendo…", isActive: true)
        defer { progress = .idle }

        let engine = activeEngine()
        let reporter = makeProgressReporter()

        do {
            return try await engine.transcribe(
                audioURL: audioURL,
                language: language,
                initialPrompt: prompt,
                progress: reporter
            )
        } catch let error as AppError {
            // Falha estrutural do Whisper (binário/modelo sumiu no meio do
            // caminho): tenta o motor da Apple antes de desistir.
            guard engine !== appleEngine, Self.isWhisperSetupFailure(error) else { throw error }
            Log.warn("Whisper falhou (\(error.errorDescription ?? "erro")) — repetindo com o motor da Apple.",
                     category: "transcription")
            lastFallbackReason = error.errorDescription
            progress = ProgressState(fraction: -1, message: "Tentando o motor da Apple…", isActive: true)
            return try await appleEngine.transcribe(
                audioURL: audioURL,
                language: language,
                initialPrompt: prompt,
                progress: reporter
            )
        }
    }

    /// Só vale a pena repetir com outro motor quando o problema é de instalação,
    /// nunca quando o áudio simplesmente não tinha fala.
    private static func isWhisperSetupFailure(_ error: AppError) -> Bool {
        switch error {
        case .whisperBinaryMissing, .whisperModelMissing:
            return true
        case .transcriptionFailed:
            return true
        default:
            return false
        }
    }

    private func makeProgressReporter() -> @Sendable (Double, String) -> Void {
        { [weak self] fraction, message in
            Task { @MainActor in
                guard let self else { return }
                self.progress = ProgressState(fraction: fraction, message: message, isActive: fraction < 1.0)
            }
        }
    }
}
