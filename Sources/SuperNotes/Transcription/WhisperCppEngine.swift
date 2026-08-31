import Foundation
import AVFoundation

/// Motor de transcrição baseado no binário `whisper-cli` do whisper.cpp.
///
/// Roda como subprocesso porque é o único jeito de usar o whisper.cpp sem
/// vendorizar C++ no SwiftPM (o contrato proíbe dependências externas). O áudio
/// nunca sai da máquina — o binário é local e o modelo também.
final class WhisperCppEngine: TranscriptionEngine, @unchecked Sendable {

    let binaryPath: String
    let modelPath: String
    let threads: Int
    let useGPU: Bool
    let beamSize: Int
    let modelID: String

    /// Teto duro para um processo de transcrição. Reuniões longas com modelo
    /// grande podem levar minutos; acima disso é sinal de travamento.
    private static let processTimeout: TimeInterval = 900

    init(binaryPath: String, modelPath: String, threads: Int, useGPU: Bool, beamSize: Int, modelID: String) {
        self.binaryPath = binaryPath
        self.modelPath = modelPath
        // Menos de 1 thread trava o whisper.cpp; mais que o número de cores não ajuda.
        self.threads = max(1, min(threads, ProcessInfo.processInfo.processorCount * 2))
        self.useGPU = useGPU
        self.beamSize = max(1, min(beamSize, 8))
        self.modelID = modelID
    }

    var engineID: TranscriptionEngineID { .whisperCpp }
    var displayName: String { "Whisper (whisper.cpp) · \(modelID)" }

    // MARK: - Readiness

    func readiness() async -> EngineReadiness {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: binaryPath) else {
            return .notReady(
                "Whisper local",
                AppError.whisperBinaryMissing.errorDescription ?? "whisper-cli não encontrado."
            )
        }
        guard fm.fileExists(atPath: modelPath) else {
            return .notReady(
                "Whisper local",
                AppError.whisperModelMissing(modelID).errorDescription ?? "Modelo ausente."
            )
        }
        let gpu = useGPU ? "GPU" : "CPU"
        return .ready("Whisper \(modelID) · \(threads) threads · \(gpu) · beam \(beamSize)")
    }

    // MARK: - Transcrição

    func transcribe(
        audioURL: URL,
        language: String,
        initialPrompt: String,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> TranscriptionResult {

        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: binaryPath) else { throw AppError.whisperBinaryMissing }
        guard fm.fileExists(atPath: modelPath) else { throw AppError.whisperModelMissing(modelID) }
        guard fm.fileExists(atPath: audioURL.path) else {
            throw AppError.transcriptionFailed("Arquivo de áudio não encontrado: \(audioURL.lastPathComponent)")
        }

        // `-of` recebe o caminho SEM extensão; o whisper acrescenta ".json".
        let base = Paths.tmp.appendingPathComponent("whisper-\(UUID().uuidString)")
        let jsonURL = URL(fileURLWithPath: base.path + ".json")
        // O JSON é artefato temporário: some sempre, inclusive em erro/cancelamento.
        defer { try? fm.removeItem(at: jsonURL) }

        var args: [String] = [
            "-m", modelPath,
            "-f", audioURL.path,
            "-oj",
            "-of", base.path,
            "-l", Self.normalizedLanguage(language),
            "-t", String(threads),
            "-bs", String(beamSize),
            "-np"
        ]
        let prompt = initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prompt.isEmpty { args.append(contentsOf: ["--prompt", prompt]) }
        if !useGPU { args.append("-ng") }
        // `-pp` é o que faz o binário emitir as linhas de progresso em stderr.
        args.append("-pp")

        let started = Date()
        // Guarda o último percentual publicado para não inundar a UI com repetições.
        let lastPercent = Locked(-1)
        progress(0, "Transcrevendo…")

        let result: Shell.Result
        do {
            result = try await Shell.run(
                binaryPath,
                args,
                timeout: Self.processTimeout,
                onOutputLine: { line in
                    guard let pct = Self.parseProgressPercent(line) else { return }
                    guard lastPercent.exchange(pct) != pct else { return }
                    progress(Double(pct) / 100.0, "Transcrevendo… \(pct)%")
                }
            )
        } catch let error as Shell.ShellError {
            throw AppError.transcriptionFailed(error.errorDescription ?? "\(error)")
        } catch is CancellationError {
            throw AppError.cancelled
        } catch {
            throw AppError.transcriptionFailed(error.localizedDescription)
        }

        guard result.isSuccess else {
            let tail = result.stderr.split(separator: "\n").suffix(6).joined(separator: " · ")
            throw AppError.transcriptionFailed(
                tail.isEmpty ? "whisper-cli terminou com código \(result.exitCode)." : tail
            )
        }

        guard let data = try? Data(contentsOf: jsonURL) else {
            throw AppError.transcriptionFailed("whisper-cli não gerou o JSON de saída.")
        }

        let parsed = try Self.parse(data)
        let cleanedSegments: [TranscriptSegment] = parsed.segments.compactMap { seg in
            let text = WhisperTextCleaner.clean(seg.text)
            guard !text.isEmpty else { return nil }
            return TranscriptSegment(start: seg.start, end: seg.end, text: text)
        }

        let joined = parsed.segments.map(\.text).joined(separator: " ")
        let fullText = WhisperTextCleaner.clean(joined)
        guard !fullText.isEmpty else { throw AppError.emptyTranscript }

        // Prefere a duração real do arquivo; cai para o fim do último segmento.
        var duration = Self.audioDuration(audioURL)
        if duration <= 0 { duration = parsed.segments.last?.end ?? 0 }

        progress(1.0, "Transcrição concluída")

        return TranscriptionResult(
            text: fullText,
            language: parsed.language,
            segments: cleanedSegments,
            audioDuration: duration,
            engineID: TranscriptionEngineID.whisperCpp.rawValue,
            modelID: modelID,
            elapsed: Date().timeIntervalSince(started),
            confidence: Self.estimateConfidence(
                noSpeechProbs: parsed.noSpeechProbs,
                text: fullText,
                duration: duration
            )
        )
    }

    // MARK: - Idioma

    /// "auto"/vazio → "auto"; "pt-BR" → "pt" (o whisper.cpp só aceita o código base).
    static func normalizedLanguage(_ raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowered.isEmpty || lowered == "auto" { return "auto" }
        let base = String(lowered.prefix { $0.isLetter })
        return base.isEmpty ? "auto" : base
    }

    // MARK: - Progresso

    private static let progressRegex: NSRegularExpression? = {
        do {
            return try NSRegularExpression(pattern: #"progress\s*=\s*(\d+)%"#, options: [.caseInsensitive])
        } catch {
            Log.error(error, context: "compilando regex de progresso do whisper", category: "whisper")
            return nil
        }
    }()

    /// Extrai `progress = 45%` das linhas de stderr do whisper-cli.
    /// O binário às vezes reporta acima de 100% em áudios curtos, então limita.
    static func parseProgressPercent(_ line: String) -> Int? {
        guard let regex = progressRegex else { return nil }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, options: [], range: range),
              match.numberOfRanges >= 2,
              let captured = Range(match.range(at: 1), in: line),
              let value = Int(line[captured])
        else { return nil }
        return max(0, min(100, value))
    }

    // MARK: - JSON do whisper.cpp

    struct ParsedOutput {
        var language: String?
        var segments: [TranscriptSegment]
        var noSpeechProbs: [Double]
    }

    static func parse(_ data: Data) throws -> ParsedOutput {
        let root: [String: Any]
        do {
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AppError.transcriptionFailed("JSON do whisper em formato inesperado.")
            }
            root = obj
        } catch let error as AppError {
            throw error
        } catch {
            throw AppError.transcriptionFailed("JSON do whisper ilegível: \(error.localizedDescription)")
        }

        var language: String?
        if let result = root["result"] as? [String: Any], let lang = result["language"] as? String {
            let trimmed = lang.trimmingCharacters(in: .whitespacesAndNewlines)
            // "auto" nunca é uma língua detectada de verdade.
            if !trimmed.isEmpty && trimmed.lowercased() != "auto" { language = trimmed.lowercased() }
        }

        var segments: [TranscriptSegment] = []
        var noSpeechProbs: [Double] = []

        for raw in (root["transcription"] as? [[String: Any]] ?? []) {
            let text = (raw["text"] as? String) ?? ""
            var start: TimeInterval = 0
            var end: TimeInterval = 0

            if let offsets = raw["offsets"] as? [String: Any] {
                start = (number(offsets["from"]) ?? 0) / 1000.0
                end = (number(offsets["to"]) ?? 0) / 1000.0
            } else if let stamps = raw["timestamps"] as? [String: Any] {
                start = seconds(fromTimestamp: stamps["from"] as? String) ?? 0
                end = seconds(fromTimestamp: stamps["to"] as? String) ?? 0
            }
            if end < start { end = start }

            // Presente apenas com `-ojf`; usado para estimar confiança quando existe.
            if let p = number(raw["no_speech_prob"]) { noSpeechProbs.append(p) }

            segments.append(TranscriptSegment(start: start, end: end, text: text))
        }

        return ParsedOutput(language: language, segments: segments, noSpeechProbs: noSpeechProbs)
    }

    private static func number(_ any: Any?) -> Double? {
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    /// "00:00:02,500" → 2.5
    private static func seconds(fromTimestamp raw: String?) -> TimeInterval? {
        guard let raw else { return nil }
        let parts = raw.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard parts.count == 3,
              let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2])
        else { return nil }
        return h * 3600 + m * 60 + s
    }

    // MARK: - Confiança

    /// Sem `-ojf` o whisper não expõe probabilidades, então o padrão honesto é
    /// 0.9. Quando há `no_speech_prob`, a média inverte para virar confiança;
    /// texto minúsculo para áudio longo derruba a nota (provável ruído).
    static func estimateConfidence(noSpeechProbs: [Double], text: String, duration: TimeInterval) -> Double {
        var value: Double
        if noSpeechProbs.isEmpty {
            value = 0.9
        } else {
            let avg = noSpeechProbs.reduce(0, +) / Double(noSpeechProbs.count)
            value = 1.0 - avg
        }
        let charCount = text.count
        if duration >= 3.0 && charCount < 8 {
            value *= 0.5
        } else if duration >= 1.5 && charCount < 4 {
            value *= 0.7
        }
        return min(1.0, max(0.05, value))
    }

    // MARK: - Áudio

    private static func audioDuration(_ url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        let rate = file.fileFormat.sampleRate
        guard rate > 0 else { return 0 }
        return Double(file.length) / rate
    }
}

// MARK: - Limpeza de artefatos do Whisper

/// O Whisper emite marcadores de ruído (`[BLANK_AUDIO]`, `(música)`, `♪`) que
/// não são fala e envenenariam a extração de intenção pela LLM. Tudo isso sai
/// aqui, antes do texto virar nota.
enum WhisperTextCleaner {

    /// Vocabulário de ruído já normalizado (minúsculo, sem acento).
    private static let noiseWords: Set<String> = [
        "blank", "audio", "blankaudio", "silence", "silencio", "silêncio",
        "music", "musica", "musical", "song", "cancao", "melodia",
        "applause", "aplausos", "palmas", "clapping",
        "laughter", "laughs", "risos", "riso", "rindo",
        "inaudible", "inaudivel", "unintelligible", "incompreensivel",
        "noise", "ruido", "barulho", "static", "estatica",
        "sound", "sounds", "som", "sons", "sfx",
        "cough", "coughing", "tosse", "tossindo",
        "sigh", "sighs", "suspiro", "suspira",
        "breathing", "breath", "respiracao", "respirando",
        "typing", "clicking", "digitando",
        "singing", "sings", "cantando", "canta", "canto",
        "speaking", "foreign", "language", "estrangeiro", "estrangeira",
        "subtitles", "subtitle", "legenda", "legendas", "legendado",
        "pause", "pausa", "beep", "bip", "vazio", "empty", "nospeech",
        "background", "fundo", "amara", "org", "www",
        // Conectivos: sozinhos não significam nada, mas aparecem dentro de
        // marcadores compostos como "(música de fundo)" ou "[end of audio]".
        "de", "do", "da", "dos", "das", "em", "no", "na", "e", "o", "a",
        "of", "the", "and", "in", "end", "start", "fim", "inicio"
    ]

    private static let bracketRegex = try? NSRegularExpression(pattern: #"\[[^\[\]]*\]"#)
    private static let parenRegex = try? NSRegularExpression(pattern: #"\([^()]*\)"#)
    private static let asteriskRegex = try? NSRegularExpression(pattern: #"\*[^*\n]{1,40}\*"#)
    private static let whitespaceRegex = try? NSRegularExpression(pattern: #"[ \t]{2,}"#)
    private static let spaceBeforePunct = try? NSRegularExpression(pattern: #"\s+([,.;:!?])"#)

    static func clean(_ raw: String) -> String {
        var text = raw

        // Notas musicais sinalizam trilha sonora, nunca fala.
        text = text.replacingOccurrences(of: "♪", with: " ")
        text = text.replacingOccurrences(of: "♫", with: " ")

        text = removeNoiseGroups(in: text, using: bracketRegex)
        text = removeNoiseGroups(in: text, using: parenRegex)
        text = removeNoiseGroups(in: text, using: asteriskRegex)

        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        text = text.replacingOccurrences(of: "\n", with: " ")
        text = replaceAll(in: text, using: whitespaceRegex, with: " ")
        text = replaceAll(in: text, using: spaceBeforePunct, with: "$1")

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Remove um grupo delimitado apenas quando o conteúdo é claramente ruído —
    /// assim `(Ana)` ou `[projeto X]` ditos pelo usuário sobrevivem.
    private static func removeNoiseGroups(in text: String, using regex: NSRegularExpression?) -> String {
        guard let regex else { return text }
        var output = text
        let ns = NSRange(output.startIndex..<output.endIndex, in: output)
        let matches = regex.matches(in: output, options: [], range: ns)
        for match in matches.reversed() {
            guard let range = Range(match.range, in: output) else { continue }
            let group = String(output[range])
            let inner = String(group.dropFirst().dropLast())
            if isNoise(inner) {
                output.replaceSubrange(range, with: " ")
            }
        }
        return output
    }

    private static func isNoise(_ inner: String) -> Bool {
        let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        // Marcadores técnicos do whisper vêm em caixa alta com underscore.
        let hasLetters = trimmed.contains { $0.isLetter }
        if hasLetters, trimmed.count <= 28,
           trimmed == trimmed.uppercased(),
           trimmed.rangeOfCharacter(from: CharacterSet.lowercaseLetters) == nil {
            return true
        }
        guard trimmed.count <= 40 else { return false }
        let normalized = trimmed
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pt_BR"))
        let tokens = normalized
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !$0.allSatisfy(\.isNumber) }
        guard !tokens.isEmpty else { return true }
        return tokens.allSatisfy { noiseWords.contains($0) }
    }

    private static func replaceAll(in text: String, using regex: NSRegularExpression?, with template: String) -> String {
        guard let regex else { return text }
        let ns = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: ns, withTemplate: template)
    }
}
