import AppKit
import Foundation

/// Avisa o usuário quando existe versão nova e conduz o download.
///
/// Sem Sparkle nem framework de auto-update: manter o app com zero dependências
/// é decisão de projeto. Em troca, o fluxo é honesto e curto — o app baixa o
/// .dmg e o abre; o usuário arrasta para Aplicativos. Nada é instalado sem que
/// ele veja.
@MainActor
final class UpdatePromptController {
    static let shared = UpdatePromptController()

    private let defaults = UserDefaults.standard
    private var isPresenting = false
    private var downloadTask: URLSessionDownloadTask?
    private var progressWindow: NSWindow?
    private var progressIndicator: NSProgressIndicator?

    private enum Key {
        static let skippedVersion = "supernotes.update.skippedVersion"
        static let postponedUntil = "supernotes.update.postponedUntil"
    }

    /// Mostra o aviso se houver versão nova, o usuário não a tiver pulado e o
    /// adiamento já tiver vencido. Idempotente e silenciosa quando não há nada.
    func presentIfNeeded(checker: UpdateChecker, settings: SettingsStore) {
        guard settings.settings.checkForUpdates, !isPresenting else { return }
        guard let version = checker.availableVersion, let url = checker.downloadURL else { return }

        if defaults.string(forKey: Key.skippedVersion) == version { return }
        if let until = defaults.object(forKey: Key.postponedUntil) as? Date, Date() < until { return }

        present(version: version, url: url, notes: checker.releaseNotes)
    }

    /// Verificação explícita: sempre mostra algo, inclusive "você está em dia".
    func presentResult(checker: UpdateChecker) {
        guard !isPresenting else { return }
        if let version = checker.availableVersion, let url = checker.downloadURL {
            defaults.removeObject(forKey: Key.skippedVersion)
            defaults.removeObject(forKey: Key.postponedUntil)
            present(version: version, url: url, notes: checker.releaseNotes)
        } else {
            let alert = NSAlert()
            alert.messageText = "Você está com a versão mais recente"
            alert.informativeText = "Super Notes \(AppInfo.version)."
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    // MARK: - Aviso

    private func present(version: String, url: URL, notes: String?) {
        isPresenting = true
        defer { isPresenting = false }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Super Notes \(version) disponível"
        alert.informativeText = "Você está usando a \(AppInfo.version). "
            + "O download tem cerca de 7 MB e leva alguns segundos."
        alert.icon = NSApp.applicationIconImage

        if let notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            alert.accessoryView = Self.notesView(notes)
        }

        alert.addButton(withTitle: "Baixar agora")
        alert.addButton(withTitle: "Depois")
        alert.addButton(withTitle: "Pular esta versão")

        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            download(url: url, version: version)
        case .alertSecondButtonReturn:
            // Volta a perguntar amanhã — nem esquece nem incomoda a cada abertura.
            defaults.set(Date().addingTimeInterval(24 * 60 * 60), forKey: Key.postponedUntil)
        default:
            defaults.set(version, forKey: Key.skippedVersion)
            Log.info("versão \(version) pulada pelo usuário", category: "update")
        }
    }

    /// As notas da release vêm em Markdown do GitHub. Aqui só interessa o texto,
    /// então tiramos a marcação mais ruidosa e mostramos num campo rolável.
    private static func notesView(_ raw: String) -> NSView {
        var text = raw
        for prefix in ["### ", "## ", "# "] {
            text = text.replacingOccurrences(of: "\n" + prefix, with: "\n")
        }
        text = text.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "\n- ", with: "\n• ")
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > 1200 { text = String(text.prefix(1200)) + "…" }

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 140))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.autohidesScrollers = true

        let textView = NSTextView(frame: scroll.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.font = .systemFont(ofSize: 11)
        textView.string = text
        scroll.documentView = textView
        return scroll
    }

    // MARK: - Download

    private func download(url: URL, version: String) {
        showProgressWindow(version: version)

        let delegate = DownloadDelegate(
            onProgress: { [weak self] fraction in
                Task { @MainActor in self?.progressIndicator?.doubleValue = fraction * 100 }
            },
            onFinish: { [weak self] tempURL in
                Task { @MainActor in self?.finishDownload(tempURL: tempURL, suggestedName: url.lastPathComponent) }
            },
            onError: { [weak self] message in
                Task { @MainActor in self?.failDownload(message: message, fallback: url) }
            }
        )
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: url)
        downloadTask = task
        task.resume()
    }

    private func finishDownload(tempURL: URL, suggestedName: String) {
        closeProgressWindow()
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        var destination = downloads.appendingPathComponent(suggestedName)

        // Não sobrescreve um download anterior do usuário.
        var counter = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            let base = (suggestedName as NSString).deletingPathExtension
            let ext = (suggestedName as NSString).pathExtension
            destination = downloads.appendingPathComponent("\(base) (\(counter)).\(ext)")
            counter += 1
        }

        do {
            try FileManager.default.moveItem(at: tempURL, to: destination)
            Log.info("atualização baixada em \(destination.path)", category: "update")
            NSWorkspace.shared.activateFileViewerSelecting([destination])
            // Abrir o .dmg monta o volume e deixa o "arraste para Aplicativos"
            // a um passo do usuário.
            NSWorkspace.shared.open(destination)
        } catch {
            Log.error(error, context: "movendo o download", category: "update")
            NSWorkspace.shared.open(downloads)
        }
    }

    private func failDownload(message: String, fallback: URL) {
        closeProgressWindow()
        Log.warn("download da atualização falhou: \(message)", category: "update")
        let alert = NSAlert()
        alert.messageText = "Não foi possível baixar a atualização"
        alert.informativeText = "\(message)\n\nVocê pode baixar direto pelo navegador."
        alert.addButton(withTitle: "Abrir no navegador")
        alert.addButton(withTitle: "Cancelar")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(fallback)
        }
    }

    // MARK: - Janela de progresso

    private func showProgressWindow(version: String) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 110),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.title = "Baixando Super Notes \(version)"
        window.isReleasedWhenClosed = false
        window.center()

        let content = NSView(frame: window.contentLayoutRect)
        let label = NSTextField(labelWithString: "Baixando a atualização…")
        label.frame = NSRect(x: 20, y: 62, width: 340, height: 18)
        label.font = .systemFont(ofSize: 12)

        let bar = NSProgressIndicator(frame: NSRect(x: 20, y: 36, width: 340, height: 16))
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 100
        bar.doubleValue = 0
        bar.style = .bar

        content.addSubview(label)
        content.addSubview(bar)
        window.contentView = content

        progressIndicator = bar
        progressWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    private func closeProgressWindow() {
        progressWindow?.close()
        progressWindow = nil
        progressIndicator = nil
        downloadTask = nil
    }
}

/// Delegate do download. Fora do @MainActor porque o URLSession chama de
/// threads próprias; cada callback volta para a main via Task.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private let onFinish: @Sendable (URL) -> Void
    private let onError: @Sendable (String) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void,
         onFinish: @escaping @Sendable (URL) -> Void,
         onError: @escaping @Sendable (String) -> Void) {
        self.onProgress = onProgress
        self.onFinish = onFinish
        self.onError = onError
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let response = downloadTask.response as? HTTPURLResponse, response.statusCode >= 400 {
            onError("o servidor respondeu \(response.statusCode)")
            return
        }
        // O arquivo temporário some quando este método retorna: copiar antes.
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("supernotes-update-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: staged)
            onFinish(staged)
        } catch {
            onError(error.localizedDescription)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { onError(error.localizedDescription) }
    }
}
