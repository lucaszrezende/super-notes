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

        // Caminho automático (2 s após o launch): nunca modal.
        present(version: version, url: url, notes: checker.releaseNotes, fromUserAction: false)
    }

    /// Verificação explícita: sempre mostra algo, inclusive "você está em dia".
    func presentResult(checker: UpdateChecker) {
        guard !isPresenting else { return }
        if let version = checker.availableVersion, let url = checker.downloadURL {
            defaults.removeObject(forKey: Key.skippedVersion)
            defaults.removeObject(forKey: Key.postponedUntil)
            present(version: version, url: url, notes: checker.releaseNotes, fromUserAction: true)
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

    /// `fromUserAction` decide a apresentação. `runModal` é permitido SÓ em
    /// resposta direta a clique (regra do app): um modal disparado sozinho 2 s
    /// após o launch pode bloquear a main thread com o alerta atrás de outra
    /// janela — o app pareceria travado. No caminho automático o alerta vira
    /// folha (sheet) da janela visível; sem janela, fica para o próximo launch.
    private func present(version: String, url: URL, notes: String?, fromUserAction: Bool) {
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

        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            self.isPresenting = false
            switch response {
            case .alertFirstButtonReturn:
                self.download(url: url, version: version)
            case .alertSecondButtonReturn:
                // Volta a perguntar amanhã — nem esquece nem incomoda a cada abertura.
                self.defaults.set(Date().addingTimeInterval(24 * 60 * 60), forKey: Key.postponedUntil)
            default:
                self.defaults.set(version, forKey: Key.skippedVersion)
                Log.info("versão \(version) pulada pelo usuário", category: "update")
            }
        }

        if fromUserAction {
            isPresenting = true
            NSApp.activate(ignoringOtherApps: true)
            handle(alert.runModal())
        } else if let host = Self.sheetHost() {
            isPresenting = true
            alert.beginSheetModal(for: host) { response in
                // AppKit chama o completion na main thread.
                MainActor.assumeIsolated { handle(response) }
            }
        } else {
            // Nada foi marcado como visto: o aviso volta no próximo lançamento.
            Log.info("aviso de atualização adiado — nenhuma janela para ancorar", category: "update")
        }
    }

    /// Janela visível capaz de receber a folha do alerta — ignora painéis
    /// flutuantes (HUD de captura, lembretes) para a folha não nascer neles.
    private static func sheetHost() -> NSWindow? {
        if let main = NSApp.mainWindow, main.isVisible, !(main is NSPanel) { return main }
        return NSApp.windows.first { $0.isVisible && !($0 is NSPanel) && $0.canBecomeMain }
    }

    /// As notas da release vêm em Markdown do GitHub. Aqui só interessa o texto:
    /// a seção "Mudanças" vem primeiro (é o que o usuário quer ler), a marcação
    /// ruidosa sai e o campo rolável começa NO TOPO — sem o fix, o NSTextView
    /// aparecia rolado no meio do texto.
    private static func notesView(_ raw: String) -> NSView {
        var text = prioritizingMudancas(raw)
        text = strippedMarkdown(text)
        if text.count > 1400 { text = String(text.prefix(1400)) + "…" }

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 440, height: 160))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let textView = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.font = .systemFont(ofSize: 12)
        textView.textColor = .labelColor
        // Quebra de linha correta dentro do scroll (largura acompanha a view).
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text
        scroll.documentView = textView
        // Bug real de produção: o texto entrava rolado no meio. Força o topo.
        textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
        return scroll
    }

    /// Se as notas tiverem um heading "Mudanças", essa seção sobe para o topo —
    /// é a parte que interessa; agradecimentos e checksums ficam depois.
    private static func prioritizingMudancas(_ raw: String) -> String {
        let lines = raw.components(separatedBy: "\n")
        func isHeading(_ line: String) -> Bool {
            line.trimmingCharacters(in: .whitespaces).hasPrefix("#")
        }
        guard let start = lines.firstIndex(where: { line in
            let t = line.trimmingCharacters(in: .whitespaces).lowercased()
            return t.hasPrefix("#") && (t.contains("mudanças") || t.contains("mudancas"))
        }) else { return raw }

        var end = lines.count
        var i = start + 1
        while i < lines.count {
            if isHeading(lines[i]) { end = i; break }
            i += 1
        }
        let section = Array(lines[start..<end])
        let rest = Array(lines[..<start]) + Array(lines[end...])
        return (section + rest).joined(separator: "\n")
    }

    /// Remove a marcação Markdown mais ruidosa: headings, blockquotes ("> "),
    /// links [texto](url) → texto, ênfase e crases. Mantém o texto legível.
    private static func strippedMarkdown(_ raw: String) -> String {
        var out: [String] = []
        for line in raw.components(separatedBy: "\n") {
            var l = line
            // Blockquote: "> citação" (inclusive aninhado ">> ").
            while true {
                let t = l.drop(while: { $0 == " " })
                guard t.hasPrefix(">") else { break }
                var rest = t.dropFirst()
                if rest.hasPrefix(" ") { rest = rest.dropFirst() }
                l = String(rest)
            }
            // Heading: "## Título" → "Título".
            let trimmed = l.drop(while: { $0 == " " })
            if trimmed.hasPrefix("#") {
                l = String(trimmed.drop(while: { $0 == "#" }).drop(while: { $0 == " " }))
            }
            // Item de lista: "- x" / "* x" → "• x".
            if l.hasPrefix("- ") || l.hasPrefix("* ") {
                l = "• " + String(l.dropFirst(2))
            } else if l.hasPrefix("  - ") || l.hasPrefix("  * ") {
                l = "   • " + String(l.dropFirst(4))
            }
            out.append(l)
        }
        var text = out.joined(separator: "\n")
        // Links e imagens: [texto](url) e ![alt](url) viram só o texto.
        if let regex = try? NSRegularExpression(pattern: "!?\\[([^\\]]*)\\]\\([^)]*\\)") {
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1"
            )
        }
        text = text.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
        // Colapsa linhas em branco em excesso deixadas pela limpeza.
        while text.contains("\n\n\n") {
            text = text.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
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
        Log.warn("download da atualização falhou: \(message)", category: "update")
        let alert = NSAlert()
        alert.messageText = "Não foi possível baixar a atualização"
        alert.informativeText = "\(message)\n\nVocê pode baixar direto pelo navegador."
        alert.addButton(withTitle: "Abrir no navegador")
        alert.addButton(withTitle: "Cancelar")

        // Callback de rede, não clique: `runModal` é proibido aqui (regra do
        // app). A folha ancora na janela de progresso, que ainda está na tela;
        // ela só fecha depois da resposta.
        if let host = progressWindow ?? Self.sheetHost() {
            NSApp.activate(ignoringOtherApps: true)
            alert.beginSheetModal(for: host) { [weak self] response in
                MainActor.assumeIsolated {
                    if response == .alertFirstButtonReturn { NSWorkspace.shared.open(fallback) }
                    self?.closeProgressWindow()
                }
            }
        } else {
            // Degenerado (nenhuma janela na tela): abrir a página de download
            // que o próprio botão padrão abriria é melhor do que um modal
            // invisível bloqueando a main thread.
            closeProgressWindow()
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
