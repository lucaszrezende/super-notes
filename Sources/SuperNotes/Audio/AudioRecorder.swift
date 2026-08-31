import Foundation
import AVFoundation
import Combine

/// Taxa exigida pelo whisper.cpp. Constante de arquivo (e não estática da
/// classe) porque o núcleo de captura roda fora da main actor.
private let kTargetSampleRate: Double = 16_000

/// Captura de microfone do Super Notes.
///
/// O whisper.cpp só aceita WAV 16 kHz mono PCM16, então gravamos já no formato
/// final: o `AVAudioEngine` entrega o formato nativo do dispositivo e um
/// `AVAudioConverter` reamostra/downmixa em tempo real. Assim não há passo de
/// conversão depois da gravação (que atrasaria a transcrição em segundos).
@MainActor
final class AudioRecorder: ObservableObject {

    @Published private(set) var isRecording: Bool = false
    /// RMS suavizado 0...1 — ataque rápido, decaimento lento (HUD estável).
    @Published private(set) var level: Float = 0
    @Published private(set) var elapsed: TimeInterval = 0
    /// Buffer circular das últimas amostras de nível, para as barras do overlay.
    @Published private(set) var waveform: [Float]

    /// Quantidade de barras do HUD.
    static let waveformSamples = 64
    /// Taxa exigida pelo whisper.cpp.
    static var targetSampleRate: Double { kTargetSampleRate }

    private let core = RecorderCore()
    private var currentURL: URL?
    private var startedAt: Date?
    private var tickTask: Task<Void, Never>?
    private var chunkHandler: ((URL, Int) -> Void)?
    /// Blocos já entregues nesta sessão — guardados só para limpar em `cancel()`.
    private var deliveredChunks: [URL] = []

    init() {
        waveform = Array(repeating: 0, count: AudioRecorder.waveformSamples)
        core.onChunk = { [weak self] url, index in
            // O núcleo roda fora da main actor; a entrega precisa voltar para cá.
            Task { @MainActor in self?.deliverChunk(url, index) }
        }
        core.onError = { message in
            Log.error("captura de áudio: \(message)", category: "audio")
        }
    }

    // MARK: - Permissão

    func permissionState() -> TargetAuthState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    func requestPermission() async -> Bool {
        switch permissionState() {
        case .authorized: return true
        case .denied, .restricted: return false
        default:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted { Log.warn("permissão de microfone negada pelo usuário", category: "audio") }
            return granted
        }
    }

    // MARK: - Ciclo de gravação

    @discardableResult
    func start() async throws -> URL {
        try await beginRecording(chunkSeconds: 0, onChunk: nil)
    }

    /// Modo reunião: além do WAV completo, fecha e reabre um arquivo de bloco a
    /// cada `chunkSeconds` para que a transcrição aconteça durante a reunião.
    @discardableResult
    func startChunked(chunkSeconds: Double, onChunk: @escaping (URL, Int) -> Void) async throws -> URL {
        // Blocos muito curtos custam mais em overhead de processo do que rendem.
        let seconds = min(max(chunkSeconds, 5), 600)
        return try await beginRecording(chunkSeconds: seconds, onChunk: onChunk)
    }

    func stop(minimumSeconds: Double) async throws -> (url: URL, duration: TimeInterval) {
        guard isRecording, let url = currentURL else {
            throw AppError.cancelled
        }
        stopTicking()
        let frames = core.stop()
        let wall = startedAt.map { Date().timeIntervalSince($0) } ?? 0

        isRecording = false
        currentURL = nil
        startedAt = nil
        level = 0
        // `chunkHandler` NÃO é limpo aqui: o bloco final do modo reunião é
        // entregue pela fila de escrita logo depois deste retorno. Ele é
        // substituído no próximo `beginRecording` e zerado em `cancel()`.

        // A duração real vem das amostras gravadas, não do relógio de parede:
        // é ela que o whisper vai ver no arquivo.
        let duration = frames > 0 ? Double(frames) / kTargetSampleRate : 0
        elapsed = duration

        guard frames > 0 else {
            removeFile(url)
            discardPendingChunks()
            Log.error("gravação terminou sem amostras (relógio: \(String(format: "%.1f", wall))s)", category: "audio")
            throw AppError.transcriptionFailed(
                "nenhum áudio foi capturado. Verifique o dispositivo de entrada em Ajustes do Sistema → Som."
            )
        }
        guard duration >= max(0, minimumSeconds) else {
            removeFile(url)
            discardPendingChunks()
            throw AppError.recordingTooShort
        }

        // Os blocos entregues passam a ser responsabilidade de quem os recebeu.
        deliveredChunks.removeAll()
        Log.info("gravação concluída: \(String(format: "%.1f", duration))s → \(url.lastPathComponent)", category: "audio")
        return (url, duration)
    }

    func cancel() {
        stopTicking()
        if core.isActive { _ = core.stop() }
        if let url = currentURL { removeFile(url) }
        discardPendingChunks()
        currentURL = nil
        startedAt = nil
        chunkHandler = nil
        isRecording = false
        level = 0
        elapsed = 0
        waveform = Array(repeating: 0, count: AudioRecorder.waveformSamples)
    }

    // MARK: - Interno

    @discardableResult
    private func beginRecording(chunkSeconds: Double, onChunk: ((URL, Int) -> Void)?) async throws -> URL {
        // Nunca deixa duas sessões vivas: um segundo "start" cancela a anterior.
        if isRecording { cancel() }

        guard await requestPermission() else { throw AppError.microphoneDenied }

        let stamp = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let url = Paths.tmp.appendingPathComponent("rec-\(stamp).wav")

        do {
            try core.start(fileURL: url, chunkSeconds: chunkSeconds)
        } catch {
            Log.error(error, context: "iniciando captura de áudio", category: "audio")
            throw error
        }

        chunkHandler = onChunk
        deliveredChunks = []
        currentURL = url
        startedAt = Date()
        elapsed = 0
        level = 0
        waveform = Array(repeating: 0, count: AudioRecorder.waveformSamples)
        isRecording = true
        startTicking()
        return url
    }

    private func deliverChunk(_ url: URL, _ index: Int) {
        guard let handler = chunkHandler else {
            // Sem consumidor o bloco só ocuparia disco.
            removeFile(url)
            return
        }
        deliveredChunks.append(url)
        handler(url, index)
    }

    /// Amostra o núcleo a 20 Hz. A tap de áudio roda em thread de tempo real e
    /// não deve publicar direto em `@Published` a cada buffer.
    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled, let self else { return }
                self.tick()
            }
        }
    }

    private func stopTicking() {
        tickTask?.cancel()
        tickTask = nil
    }

    private func tick() {
        guard isRecording else { return }
        let value = core.currentLevel
        level = value
        if let startedAt { elapsed = Date().timeIntervalSince(startedAt) }
        var next = waveform
        next.append(value)
        if next.count > AudioRecorder.waveformSamples {
            next.removeFirst(next.count - AudioRecorder.waveformSamples)
        }
        waveform = next
    }

    private func discardPendingChunks() {
        for url in deliveredChunks { removeFile(url) }
        deliveredChunks.removeAll()
    }

    private func removeFile(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch { Log.error(error, context: "removendo \(url.lastPathComponent)", category: "audio") }
    }
}

// MARK: - Núcleo fora da main actor

/// Tudo que o `AVAudioEngine` toca precisa viver fora da main actor: a tap é
/// chamada por uma thread de áudio e não pode saltar para o ator principal.
/// Estado compartilhado é protegido por `NSLock` (leitura de nível) ou confinado
/// a uma fila serial (escrita em disco).
private final class RecorderCore: @unchecked Sendable {

    var onChunk: ((URL, Int) -> Void)?
    var onError: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private let writeQueue = DispatchQueue(label: "com.supernotes.audio.write", qos: .userInitiated)
    private let stateLock = NSLock()

    private let targetFormat: AVAudioFormat?

    // Protegidos por `stateLock`.
    private var converter: AVAudioConverter?
    private var running = false
    private var smoothed: Float = 0

    // Confinados a `writeQueue`.
    private var mainFile: AVAudioFile?
    private var chunkFile: AVAudioFile?
    private var chunkURL: URL?
    private var chunkIndex = 0
    private var chunkFrames: AVAudioFramePosition = 0
    private var chunkLimit: AVAudioFramePosition = 0
    private var totalFrames: AVAudioFramePosition = 0
    private var chunkDirectory = Paths.tmp
    private var chunkBaseName = "rec"

    private var configObserver: NSObjectProtocol?

    /// Descrição do WAV de saída — usada tanto para o arquivo quanto para o
    /// formato de destino do conversor, garantindo que sejam idênticos.
    private static let fileSettings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatLinearPCM),
        AVSampleRateKey: kTargetSampleRate,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ]

    init() {
        targetFormat = AVAudioFormat(settings: RecorderCore.fileSettings)
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    }

    var isActive: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return running
    }

    var currentLevel: Float {
        stateLock.lock(); defer { stateLock.unlock() }
        return smoothed
    }

    // MARK: Start / stop

    func start(fileURL: URL, chunkSeconds: Double) throws {
        guard let target = targetFormat else {
            throw AppError.transcriptionFailed("formato de áudio 16 kHz mono indisponível neste sistema")
        }
        if isActive { _ = stop() }

        let input = engine.inputNode
        let inputFormat = input.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AppError.transcriptionFailed("nenhum dispositivo de entrada de áudio disponível")
        }
        guard let conv = AVAudioConverter(from: inputFormat, to: target) else {
            throw AppError.transcriptionFailed("não foi possível converter o áudio para 16 kHz mono")
        }
        conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        var setupError: Error?
        writeQueue.sync {
            do {
                mainFile = try AVAudioFile(
                    forWriting: fileURL,
                    settings: RecorderCore.fileSettings,
                    commonFormat: .pcmFormatInt16,
                    interleaved: true
                )
                totalFrames = 0
                chunkIndex = 0
                chunkFrames = 0
                chunkFile = nil
                chunkURL = nil
                chunkDirectory = fileURL.deletingLastPathComponent()
                chunkBaseName = fileURL.deletingPathExtension().lastPathComponent
                chunkLimit = chunkSeconds > 0
                    ? AVAudioFramePosition(chunkSeconds * kTargetSampleRate)
                    : 0
                if chunkLimit > 0 { try openNextChunk() }
            } catch {
                setupError = error
                mainFile = nil
                chunkFile = nil
            }
        }
        if let setupError {
            throw AppError.transcriptionFailed("não foi possível criar o arquivo de áudio: \(setupError.localizedDescription)")
        }

        stateLock.lock()
        converter = conv
        smoothed = 0
        running = true
        stateLock.unlock()

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            stateLock.lock(); running = false; converter = nil; stateLock.unlock()
            writeQueue.sync { mainFile = nil; chunkFile = nil; chunkURL = nil }
            throw AppError.transcriptionFailed("não foi possível iniciar o motor de áudio: \(error.localizedDescription)")
        }
        installConfigurationObserver()
        Log.info(
            "gravando a \(Int(inputFormat.sampleRate)) Hz / \(inputFormat.channelCount) canal(is) → 16 kHz mono",
            category: "audio"
        )
    }

    /// Fecha os arquivos e devolve o total de amostras (16 kHz) escritas.
    @discardableResult
    func stop() -> AVAudioFramePosition {
        stateLock.lock()
        let wasRunning = running
        running = false
        converter = nil
        smoothed = 0
        stateLock.unlock()

        removeConfigurationObserver()
        if wasRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }

        var frames: AVAudioFramePosition = 0
        writeQueue.sync {
            if chunkLimit > 0 { finalizeChunk(deliver: true) }
            // Soltar a referência fecha o arquivo e grava o header do WAV.
            mainFile = nil
            chunkLimit = 0
            frames = totalFrames
        }
        return frames
    }

    // MARK: Processamento

    private func process(_ buffer: AVAudioPCMBuffer) {
        stateLock.lock()
        let conv = converter
        let active = running
        stateLock.unlock()

        guard active, let conv, let target = targetFormat, buffer.frameLength > 0 else { return }
        let inputRate = buffer.format.sampleRate
        guard inputRate > 0 else { return }

        let ratio = target.sampleRate / inputRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }

        var consumed = false
        var convError: NSError?
        let status = conv.convert(to: out, error: &convError) { _, outStatus in
            // O buffer da tap só é válido dentro desta chamada, então ele é
            // entregue uma única vez e depois sinalizamos "sem dados agora".
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        if status == .error {
            report("conversão falhou: \(convError?.localizedDescription ?? "erro desconhecido")")
            return
        }
        guard out.frameLength > 0 else { return }

        updateLevel(from: out)
        // Escrita em disco sai da thread de áudio.
        writeQueue.async { [weak self] in self?.write(out) }
    }

    private func updateLevel(from buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.int16ChannelData else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        let samples = channels[0]
        var sum: Double = 0
        var i = 0
        while i < count {
            let v = Double(samples[i]) / 32768.0
            sum += v * v
            i += 1
        }
        let rms = (sum / Double(count)).squareRoot()
        // Escala em dB: voz normal fica na faixa -40…-10 dBFS, e a régua linear
        // deixaria as barras quase paradas.
        let db = 20 * log10(max(rms, 1e-7))
        let normalized = Float(min(max((db + 55) / 55, 0), 1))

        stateLock.lock()
        // Ataque rápido para a barra reagir à fala; decaimento lento para não piscar.
        let alpha: Float = normalized > smoothed ? 0.55 : 0.10
        smoothed += alpha * (normalized - smoothed)
        stateLock.unlock()
    }

    // MARK: Escrita (sempre em `writeQueue`)

    private func write(_ buffer: AVAudioPCMBuffer) {
        // Um buffer pode chegar depois do stop (a tap e a fila são assíncronas);
        // sem arquivo aberto ele simplesmente é descartado.
        guard let mainFile else { return }
        do {
            try mainFile.write(from: buffer)
            totalFrames += AVAudioFramePosition(buffer.frameLength)
            if chunkLimit > 0 {
                try chunkFile?.write(from: buffer)
                chunkFrames += AVAudioFramePosition(buffer.frameLength)
                if chunkFrames >= chunkLimit {
                    finalizeChunk(deliver: true)
                    try openNextChunk()
                }
            }
        } catch {
            report("falha ao gravar áudio em disco: \(error.localizedDescription)")
        }
    }

    private func openNextChunk() throws {
        let url = chunkDirectory.appendingPathComponent("\(chunkBaseName)-chunk\(chunkIndex).wav")
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
        chunkFile = try AVAudioFile(
            forWriting: url,
            settings: RecorderCore.fileSettings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )
        chunkURL = url
        chunkFrames = 0
    }

    private func finalizeChunk(deliver: Bool) {
        let url = chunkURL
        let frames = chunkFrames
        let index = chunkIndex
        chunkFile = nil          // fecha o WAV do bloco
        chunkURL = nil
        chunkFrames = 0
        guard let url else { return }
        guard deliver, frames > 0 else {
            // Bloco vazio (fim de gravação logo após uma rotação) não vale nada.
            try? FileManager.default.removeItem(at: url)
            return
        }
        chunkIndex = index + 1
        onChunk?(url, index)
    }

    // MARK: Mudança de dispositivo de entrada

    private func installConfigurationObserver() {
        guard configObserver == nil else { return }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            // A notificação pode chegar em qualquer thread; serializamos na main
            // para não competir com start/stop.
            DispatchQueue.main.async { self?.handleConfigurationChange() }
        }
    }

    private func removeConfigurationObserver() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
    }

    /// O usuário trocou de microfone (ou plugou um fone): o tap antigo aponta
    /// para um formato que não existe mais, então recriamos tap e conversor.
    private func handleConfigurationChange() {
        guard isActive, let target = targetFormat else { return }
        let input = engine.inputNode
        input.removeTap(onBus: 0)

        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let conv = AVAudioConverter(from: format, to: target) else {
            report("dispositivo de entrada indisponível após a troca — a gravação continua em silêncio")
            return
        }
        conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        stateLock.lock(); converter = conv; stateLock.unlock()
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        if !engine.isRunning {
            engine.prepare()
            do { try engine.start() }
            catch { report("falha ao reiniciar o motor de áudio: \(error.localizedDescription)") }
        }
        Log.info(
            "entrada de áudio reconfigurada: \(Int(format.sampleRate)) Hz / \(format.channelCount) canal(is)",
            category: "audio"
        )
    }

    private func report(_ message: String) {
        Log.error(message, category: "audio")
        onError?(message)
    }
}
