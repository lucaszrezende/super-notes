import Foundation
import Speech
import AVFoundation

/// Motor de transcrição da Apple (`SFSpeechRecognizer`) sobre um arquivo de
/// áudio já gravado. Serve como plano B quando o whisper.cpp não está pronto:
/// não exige download de modelo nem binário externo.
///
/// Privacidade: `requiresOnDeviceRecognition = true` sempre. Se o idioma não
/// tiver reconhecimento offline instalado, o motor FALHA com instrução clara em
/// vez de mandar o áudio do usuário para os servidores da Apple.
final class AppleSpeechEngine: TranscriptionEngine, @unchecked Sendable {

    /// Teto de segurança: o reconhecedor pode ficar mudo se o serviço travar.
    private static let recognitionTimeout: TimeInterval = 900

    init() {}

    var engineID: TranscriptionEngineID { .appleSpeech }
    var displayName: String { "Reconhecimento da Apple (offline)" }

    // MARK: - Readiness

    func readiness() async -> EngineReadiness {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .denied, .restricted:
            return .notReady(
                "Reconhecimento da Apple",
                AppError.speechDenied.errorDescription ?? "Reconhecimento de fala negado."
            )
        default:
            break
        }

        guard let recognizer = Self.makeRecognizer(for: "auto") else {
            return .notReady(
                "Reconhecimento da Apple",
                "Nenhum idioma de ditado disponível neste Mac."
            )
        }
        guard recognizer.supportsOnDeviceRecognition else {
            return .notReady(
                "Reconhecimento da Apple",
                Self.onDeviceUnavailableMessage(locale: recognizer.locale)
            )
        }
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            return .ready("Reconhecimento da Apple · \(recognizer.locale.identifier) · pede permissão no 1º uso")
        }
        return .ready("Reconhecimento da Apple · \(recognizer.locale.identifier) · offline")
    }

    // MARK: - Transcrição

    func transcribe(
        audioURL: URL,
        language: String,
        initialPrompt: String,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> TranscriptionResult {

        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw AppError.transcriptionFailed("Arquivo de áudio não encontrado: \(audioURL.lastPathComponent)")
        }

        let status = await Self.ensureAuthorization()
        guard status == .authorized else { throw AppError.speechDenied }

        guard let recognizer = Self.makeRecognizer(for: language) else {
            throw AppError.transcriptionFailed("Nenhum idioma de ditado disponível neste Mac.")
        }
        guard recognizer.isAvailable else {
            throw AppError.transcriptionFailed("O reconhecimento de fala está indisponível no momento.")
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw AppError.transcriptionFailed(Self.onDeviceUnavailableMessage(locale: recognizer.locale))
        }

        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.requiresOnDeviceRecognition = true      // nada de áudio saindo do Mac
        request.shouldReportPartialResults = true       // alimenta a barra de progresso
        request.taskHint = .dictation
        request.addsPunctuation = true
        // O prompt inicial do Whisper vira dica de vocabulário aqui.
        let hints = Self.contextualStrings(from: initialPrompt)
        if !hints.isEmpty { request.contextualStrings = hints }

        let duration = Self.audioDuration(audioURL)
        let started = Date()
        progress(duration > 0 ? 0 : -1, "Transcrevendo…")

        let transcription = try await Self.runRecognition(
            recognizer: recognizer,
            request: request,
            duration: duration,
            progress: progress
        )

        let text = transcription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AppError.emptyTranscript }

        let segments: [TranscriptSegment] = transcription.segments.compactMap { seg in
            let piece = seg.substring.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { return nil }
            return TranscriptSegment(
                start: seg.timestamp,
                end: seg.timestamp + seg.duration,
                text: piece
            )
        }

        // Em reconhecimento no dispositivo a confiança costuma vir zerada;
        // nesse caso usamos um valor conservador em vez de fingir 0.
        let scored = transcription.segments.map(\.confidence).filter { $0 > 0 }
        let confidence: Double = scored.isEmpty
            ? 0.85
            : min(1.0, max(0.05, Double(scored.reduce(0, +)) / Double(scored.count)))

        progress(1.0, "Transcrição concluída")

        return TranscriptionResult(
            text: text,
            language: recognizer.locale.language.languageCode?.identifier,
            segments: segments,
            audioDuration: duration > 0 ? duration : (segments.last?.end ?? 0),
            engineID: TranscriptionEngineID.appleSpeech.rawValue,
            modelID: "apple.ondevice.\(recognizer.locale.identifier)",
            elapsed: Date().timeIntervalSince(started),
            confidence: confidence
        )
    }

    // MARK: - Execução do reconhecimento

    private static func runRecognition(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechURLRecognitionRequest,
        duration: TimeInterval,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> SFTranscription {

        let box = RecognitionTaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<SFTranscription, Error>) in
                let finished = Locked(false)

                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let result, !result.isFinal {
                        let reached = result.bestTranscription.segments.last.map { $0.timestamp + $0.duration } ?? 0
                        let fraction = duration > 0 ? min(0.99, max(0.0, reached / duration)) : -1
                        progress(fraction, result.bestTranscription.formattedString)
                        return
                    }
                    guard finished.exchange(true) == false else { return }
                    box.clear()
                    if let result {
                        cont.resume(returning: result.bestTranscription)
                    } else if let error {
                        cont.resume(throwing: Self.mapError(error))
                    } else {
                        cont.resume(throwing: AppError.emptyTranscript)
                    }
                }
                box.set(task)

                // Watchdog: sem isto um serviço travado deixaria a captura pendurada.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + recognitionTimeout) {
                    guard finished.exchange(true) == false else { return }
                    box.cancel()
                    cont.resume(throwing: AppError.transcriptionFailed(
                        "O reconhecimento da Apple excedeu \(Int(recognitionTimeout))s."
                    ))
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    private static func mapError(_ error: Error) -> AppError {
        let ns = error as NSError
        // 203 = "no speech detected" / "Retry" — na prática é áudio sem fala.
        if ns.domain == "kAFAssistantErrorDomain" && (ns.code == 203 || ns.code == 1110) {
            return .emptyTranscript
        }
        if ns.code == NSUserCancelledError { return .cancelled }
        return .transcriptionFailed(error.localizedDescription)
    }

    // MARK: - Autorização

    private static func ensureAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        return await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            let resumed = Locked(false)
            SFSpeechRecognizer.requestAuthorization { status in
                guard resumed.exchange(true) == false else { return }
                cont.resume(returning: status)
            }
        }
    }

    // MARK: - Locale

    /// Idioma pedido primeiro; pt-BR e en-US como rede de segurança, exatamente
    /// como manda o contrato.
    static func candidateLocales(for language: String) -> [Locale] {
        let lowered = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var identifiers: [String] = []

        func append(_ ids: [String]) {
            for id in ids where !identifiers.contains(id) { identifiers.append(id) }
        }

        if lowered.hasPrefix("pt") {
            append(["pt-BR", "pt-PT"])
        } else if lowered.hasPrefix("en") {
            append(["en-US", "en-GB", "en-AU"])
        } else if !lowered.isEmpty && lowered != "auto" {
            // Ex.: "es" → tenta "es" cru e a variante do sistema.
            append([language, lowered])
        } else {
            // "auto": segue a preferência do sistema antes dos padrões.
            append([Locale.current.identifier.replacingOccurrences(of: "_", with: "-")])
        }
        append(["pt-BR", "en-US"])
        return identifiers.map { Locale(identifier: $0) }
    }

    /// Prefere o primeiro reconhecedor que suporte modo offline; se nenhum
    /// suportar, devolve o primeiro disponível só para produzir um erro claro.
    static func makeRecognizer(for language: String) -> SFSpeechRecognizer? {
        var firstAvailable: SFSpeechRecognizer?
        for locale in candidateLocales(for: language) {
            guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else { continue }
            if recognizer.supportsOnDeviceRecognition { return recognizer }
            if firstAvailable == nil { firstAvailable = recognizer }
        }
        return firstAvailable
    }

    private static func onDeviceUnavailableMessage(locale: Locale) -> String {
        "O ditado offline para \(locale.identifier) não está instalado. Abra Ajustes do Sistema → Teclado → Ditado, "
        + "ative o ditado e baixe o idioma. O Super Notes não envia áudio para servidores."
    }

    // MARK: - Utilidades

    /// Quebra o prompt inicial em termos curtos para virar `contextualStrings`.
    private static func contextualStrings(from prompt: String) -> [String] {
        let pieces = prompt
            .components(separatedBy: CharacterSet(charactersIn: ",;\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 60 }
        return Array(pieces.prefix(50))
    }

    private static func audioDuration(_ url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        let rate = file.fileFormat.sampleRate
        guard rate > 0 else { return 0 }
        return Double(file.length) / rate
    }
}

/// Caixa thread-safe para a `SFSpeechRecognitionTask` (que não é `Sendable`),
/// permitindo cancelar do watchdog e do cancelamento da Task do Swift.
private final class RecognitionTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: SFSpeechRecognitionTask?

    func set(_ newTask: SFSpeechRecognitionTask?) {
        lock.lock(); task = newTask; lock.unlock()
    }

    func clear() {
        lock.lock(); task = nil; lock.unlock()
    }

    func cancel() {
        lock.lock()
        let current = task
        task = nil
        lock.unlock()
        current?.cancel()
    }
}
