import Foundation
import Combine

/// Catálogo e download dos modelos ggml do whisper.cpp.
///
/// O download grava em arquivo temporário e só faz o `move` para a pasta final
/// depois de validar tamanho e cabeçalho — nunca sobra um `.bin` parcial se
/// parecendo com modelo completo (isso quebraria o whisper.cpp de forma opaca).
@MainActor
final class WhisperModelManager: ObservableObject {

    @Published private(set) var downloads: [String: ProgressState] = [:]

    /// Diretórios de terceiros onde já pode haver modelos instalados.
    /// Nunca escrevemos nem apagamos nada aqui — só lemos.
    static let externalDirectories: [URL] = [
        URL(fileURLWithPath: "/opt/homebrew/share/whisper-cpp", isDirectory: true),
        URL(fileURLWithPath: "/usr/local/share/whisper-cpp", isDirectory: true),
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".cache/whisper", isDirectory: true)
    ]

    private static let hfBase = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/"

    /// Constrói a URL do Hugging Face sem force-unwrap; se o nome do arquivo
    /// fosse impossível de codificar, cai numa URL inválida que o download
    /// rejeita com erro tratado.
    private static func hfURL(_ filename: String) -> URL {
        URL(string: hfBase + filename) ?? URL(fileURLWithPath: "/dev/null")
    }

    static let catalog: [WhisperModelInfo] = [
        WhisperModelInfo(
            id: "large-v3-turbo",
            displayName: "Whisper large-v3 turbo",
            filename: "ggml-large-v3-turbo.bin",
            approxBytes: 1_624_555_275,
            url: hfURL("ggml-large-v3-turbo.bin"),
            sha256: nil,
            notes: "Recomendado. Cerca de 8× mais rápido que o large-v3 com precisão quase idêntica em português. É a melhor troca entre qualidade e tempo de espera para ditados curtos.",
            recommended: true
        ),
        WhisperModelInfo(
            id: "large-v3",
            displayName: "Whisper large-v3",
            filename: "ggml-large-v3.bin",
            approxBytes: 3_095_033_483,
            url: hfURL("ggml-large-v3.bin"),
            sha256: nil,
            notes: "Máxima precisão possível, especialmente com sotaques, nomes próprios e áudio ruidoso. Em compensação é o mais lento e ocupa cerca de 3,1 GB em disco.",
            recommended: false
        ),
        WhisperModelInfo(
            id: "large-v3-turbo-q5_0",
            displayName: "Whisper large-v3 turbo (quantizado q5_0)",
            filename: "ggml-large-v3-turbo-q5_0.bin",
            approxBytes: 574_041_195,
            url: hfURL("ggml-large-v3-turbo-q5_0.bin"),
            sha256: nil,
            notes: "Versão comprimida do turbo: só 574 MB e usa bem menos memória, com perda pequena de precisão. Ótima escolha para Macs com 8 GB de RAM ou pouco espaço livre.",
            recommended: false
        ),
        WhisperModelInfo(
            id: "large-v3-q5_0",
            displayName: "Whisper large-v3 (quantizado q5_0)",
            filename: "ggml-large-v3-q5_0.bin",
            approxBytes: 1_080_732_091,
            url: hfURL("ggml-large-v3-q5_0.bin"),
            sha256: nil,
            notes: "Quase a qualidade do large-v3 em um terço do espaço (1,08 GB). Continua mais lento que o turbo, mas cabe em máquinas com memória apertada.",
            recommended: false
        ),
        WhisperModelInfo(
            id: "medium",
            displayName: "Whisper medium",
            filename: "ggml-medium.bin",
            approxBytes: 1_533_763_059,
            url: hfURL("ggml-medium.bin"),
            sha256: nil,
            notes: "Geração anterior. Bom em português, porém o turbo é mais rápido e mais preciso pelo mesmo tamanho — só use se já tiver este modelo baixado.",
            recommended: false
        ),
        WhisperModelInfo(
            id: "small",
            displayName: "Whisper small",
            filename: "ggml-small.bin",
            approxBytes: 487_601_967,
            url: hfURL("ggml-small.bin"),
            sha256: nil,
            notes: "Leve e rápido (488 MB). Acerta frases simples, mas erra nomes próprios e termos técnicos com mais frequência.",
            recommended: false
        ),
        WhisperModelInfo(
            id: "base",
            displayName: "Whisper base",
            filename: "ggml-base.bin",
            approxBytes: 147_951_465,
            url: hfURL("ggml-base.bin"),
            sha256: nil,
            notes: "O menor utilizável (148 MB) e o mais rápido. Serve para testar o app ou para Macs antigos; a qualidade em português é claramente inferior.",
            recommended: false
        )
    ]

    /// Downloads em andamento, por id de modelo.
    private var active: [String: ActiveDownload] = [:]

    init() {}

    // MARK: - Consulta

    func info(for id: String) -> WhisperModelInfo? {
        if let known = Self.catalog.first(where: { $0.id == id }) { return known }
        // Modelos instalados por fora (Homebrew, uso manual) também têm ficha.
        return discovered().first { $0.id == id }
    }

    /// Caminho canônico dentro da pasta gerenciada pelo app.
    func localURL(for id: String) -> URL {
        let filename = Self.catalog.first(where: { $0.id == id })?.filename
            ?? discovered().first(where: { $0.id == id })?.filename
            ?? "ggml-\(id).bin"
        return Paths.whisperModels.appendingPathComponent(filename)
    }

    /// Caminho realmente utilizável: pasta do app primeiro, depois os
    /// diretórios de terceiros. `nil` quando o modelo não existe em lugar nenhum.
    func existingURL(for id: String) -> URL? {
        let managed = localURL(for: id)
        if Self.isUsableModelFile(managed) { return managed }

        guard let filename = info(for: id)?.filename else { return nil }
        for dir in Self.externalDirectories {
            let candidate = dir.appendingPathComponent(filename)
            if Self.isUsableModelFile(candidate) { return candidate }
        }
        return nil
    }

    func isDownloaded(_ id: String) -> Bool { existingURL(for: id) != nil }

    func installedModels() -> [WhisperModelInfo] {
        var result: [WhisperModelInfo] = []
        var seenFilenames = Set<String>()
        for model in Self.catalog where isDownloaded(model.id) {
            result.append(model)
            seenFilenames.insert(model.filename)
        }
        for model in discovered() where !seenFilenames.contains(model.filename) {
            result.append(model)
            seenFilenames.insert(model.filename)
        }
        return result
    }

    /// Soma apenas o que está sob nosso controle — é isso que o botão "limpar"
    /// da tela de Privacidade consegue de fato apagar.
    func totalBytesOnDisk() -> Int64 {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: Paths.whisperModels,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        return items.reduce(Int64(0)) { total, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            return total + size
        }
    }

    // MARK: - Download

    @discardableResult
    func download(_ id: String) async throws -> URL {
        guard let model = Self.catalog.first(where: { $0.id == id }) else {
            throw AppError.downloadFailed("Modelo desconhecido: \(id)")
        }
        if let existing = existingURL(for: id) {
            downloads[id] = ProgressState(fraction: 1, message: "Já instalado", isActive: false)
            return existing
        }
        guard active[id] == nil else {
            throw AppError.downloadFailed("Já existe um download em andamento para \(model.displayName).")
        }

        let destination = Paths.whisperModels.appendingPathComponent(model.filename)
        let staging = Paths.tmp.appendingPathComponent("\(model.filename).part-\(UUID().uuidString)")
        downloads[id] = ProgressState(fraction: 0, message: "Conectando…", isActive: true)

        do {
            try await fetch(model: model, staging: staging, id: id)
            try Self.validate(staging: staging, model: model)
            try Self.install(from: staging, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            let appError = Self.mapError(error)
            if case .cancelled = appError {
                downloads[id] = ProgressState(fraction: 0, message: "Cancelado", isActive: false)
            } else {
                Log.error(appError, context: "baixando modelo \(id)", category: "whisper")
                downloads[id] = ProgressState(
                    fraction: 0,
                    message: appError.errorDescription ?? "Falha no download",
                    isActive: false
                )
            }
            throw appError
        }

        downloads[id] = ProgressState(fraction: 1, message: "Concluído", isActive: false)
        Log.info("modelo whisper \(id) instalado em \(destination.path)", category: "whisper")
        return destination
    }

    func cancelDownload(_ id: String) {
        guard let entry = active[id] else { return }
        active[id] = nil
        entry.task.cancel()
        entry.session.invalidateAndCancel()
        downloads[id] = ProgressState(fraction: 0, message: "Cancelado", isActive: false)
    }

    func delete(_ id: String) {
        guard let model = info(for: id) else { return }
        let managed = Paths.whisperModels.appendingPathComponent(model.filename)
        guard FileManager.default.fileExists(atPath: managed.path) else {
            // Modelos do Homebrew/`~/.cache` não são nossos para apagar.
            Log.warn("modelo \(id) não está na pasta do app; nada foi apagado", category: "whisper")
            return
        }
        do {
            try FileManager.default.removeItem(at: managed)
            downloads[id] = nil
            Log.info("modelo whisper \(id) apagado", category: "whisper")
        } catch {
            Log.error(error, context: "apagando modelo \(id)", category: "whisper")
        }
    }

    // MARK: - Interno

    private struct ActiveDownload {
        let session: URLSession
        let task: URLSessionDownloadTask
    }

    private func fetch(model: WhisperModelInfo, staging: URL, id: String) async throws {
        guard model.url.scheme == "https" else {
            throw AppError.downloadFailed("URL inválida para \(model.displayName).")
        }

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 6 * 3600   // modelos de 3 GB em rede lenta
        config.waitsForConnectivity = true
        config.requestCachePolicy = .reloadIgnoringLocalCacheData

        let expected = model.approxBytes
        defer { clearActive(id) }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let delegate = ModelDownloadDelegate(
                staging: staging,
                onProgress: { [weak self] written, total in
                    let known = total > 0 ? total : expected
                    Task { @MainActor in self?.publishProgress(id: id, written: written, total: known) }
                },
                onFinish: { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            )
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            let task = session.downloadTask(with: model.url)
            self.active[id] = ActiveDownload(session: session, task: task)
            task.resume()
        }
    }

    private func clearActive(_ id: String) {
        guard let entry = active[id] else { return }
        active[id] = nil
        entry.session.finishTasksAndInvalidate()
    }

    private func publishProgress(id: String, written: Int64, total: Int64) {
        let fraction = total > 0 ? min(1.0, Double(written) / Double(total)) : -1
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let message = total > 0
            ? "\(formatter.string(fromByteCount: written)) de \(formatter.string(fromByteCount: total))"
            : formatter.string(fromByteCount: written)
        downloads[id] = ProgressState(fraction: fraction, message: message, isActive: true)
    }

    private func discovered() -> [WhisperModelInfo] {
        let fm = FileManager.default
        var result: [WhisperModelInfo] = []
        var seen = Set<String>()
        for dir in [Paths.whisperModels] + Self.externalDirectories {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items where url.pathExtension.lowercased() == "bin" {
                let filename = url.lastPathComponent
                if seen.contains(filename) { continue }
                guard Self.isUsableModelFile(url) else { continue }
                seen.insert(filename)
                if let known = Self.catalog.first(where: { $0.filename == filename }) {
                    result.append(known)
                    continue
                }
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                var derived = filename
                if derived.hasPrefix("ggml-") { derived.removeFirst("ggml-".count) }
                if derived.hasSuffix(".bin") { derived.removeLast(4) }
                result.append(WhisperModelInfo(
                    id: derived,
                    displayName: "Whisper \(derived)",
                    filename: filename,
                    approxBytes: size,
                    url: url,
                    sha256: nil,
                    notes: "Encontrado em \(dir.path). Instalado fora do Super Notes — o app usa, mas não gerencia nem apaga.",
                    recommended: false
                ))
            }
        }
        return result
    }

    // MARK: - Validação e instalação

    /// Tamanho mínimo absoluto: qualquer ggml do whisper passa de 30 MB.
    private static let absoluteMinimumBytes: Int64 = 30 * 1024 * 1024

    /// Um arquivo só conta como modelo se tiver tamanho plausível e a assinatura
    /// ggml ("lmgg" em little-endian) no começo.
    static func isUsableModelFile(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return false }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard size >= absoluteMinimumBytes else { return false }
        return hasGGMLMagic(url)
    }

    private static func hasGGMLMagic(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
        return head == Data([0x6C, 0x6D, 0x67, 0x67])   // "lmgg"
    }

    private static func validate(staging: URL, model: WhisperModelInfo) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: staging.path) else {
            throw AppError.downloadFailed("O arquivo baixado desapareceu antes da instalação.")
        }
        let size = (try? staging.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        // 85% do tamanho esperado cobre variações de revisão do modelo no
        // Hugging Face sem deixar passar um download interrompido.
        let floor = max(absoluteMinimumBytes, Int64(Double(model.approxBytes) * 0.85))
        guard size >= floor else {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            throw AppError.downloadFailed(
                "Download incompleto: \(formatter.string(fromByteCount: size)) de "
                + "\(formatter.string(fromByteCount: model.approxBytes)) esperados."
            )
        }
        guard hasGGMLMagic(staging) else {
            throw AppError.downloadFailed("O arquivo baixado não é um modelo ggml válido.")
        }
    }

    /// Move para o destino final só depois de validado — este é o único momento
    /// em que um arquivo com nome definitivo aparece na pasta de modelos.
    private static func install(from staging: URL, to destination: URL) throws {
        let fm = FileManager.default
        Paths.ensure(destination.deletingLastPathComponent())
        do {
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: destination)
            }
        } catch {
            throw AppError.downloadFailed("Não foi possível instalar o modelo: \(error.localizedDescription)")
        }
    }

    private static func mapError(_ error: Error) -> AppError {
        if let appError = error as? AppError { return appError }
        if error is CancellationError { return .cancelled }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return .cancelled }
        if ns.domain == NSURLErrorDomain { return .networkFailed(ns.localizedDescription) }
        return .downloadFailed(ns.localizedDescription)
    }
}

/// Delegate de download. Precisa existir separado do manager porque os callbacks
/// chegam em thread de background e o manager é `@MainActor`.
private final class ModelDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {

    private let staging: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let onFinish: @Sendable (Error?) -> Void
    private let finished = Locked(false)

    init(
        staging: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void,
        onFinish: @escaping @Sendable (Error?) -> Void
    ) {
        self.staging = staging
        self.onProgress = onProgress
        self.onFinish = onFinish
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // `location` só é válido dentro desta chamada, então o move é síncrono.
        do {
            if let http = downloadTask.response as? HTTPURLResponse,
               !(200...299).contains(http.statusCode) {
                throw AppError.downloadFailed("O servidor respondeu HTTP \(http.statusCode).")
            }
            let fm = FileManager.default
            try? fm.removeItem(at: staging)
            Paths.ensure(staging.deletingLastPathComponent())
            try fm.moveItem(at: location, to: staging)
            complete(nil)
        } catch {
            complete(error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        complete(error)
    }

    private func complete(_ error: Error?) {
        guard finished.exchange(true) == false else { return }
        onFinish(error)
    }
}
