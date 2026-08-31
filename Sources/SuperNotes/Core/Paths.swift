import Foundation

/// Todos os caminhos em disco usados pelo app. Tudo fica sob
/// ~/Library/Application Support/SuperNotes — nada sai da máquina.
enum Paths {
    static let bundleID = "com.lucasrezende.supernotes"

    static var support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("SuperNotes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static var models: URL { ensure(support.appendingPathComponent("models", isDirectory: true)) }
    static var whisperModels: URL { ensure(models.appendingPathComponent("whisper", isDirectory: true)) }
    static var audio: URL { ensure(support.appendingPathComponent("audio", isDirectory: true)) }
    static var exports: URL { ensure(support.appendingPathComponent("exports", isDirectory: true)) }
    static var backups: URL { ensure(support.appendingPathComponent("backups", isDirectory: true)) }
    static var logs: URL { ensure(support.appendingPathComponent("logs", isDirectory: true)) }
    static var tmp: URL { ensure(support.appendingPathComponent("tmp", isDirectory: true)) }

    static var notesFile: URL { support.appendingPathComponent("notes.json") }
    static var settingsFile: URL { support.appendingPathComponent("settings.json") }
    static var indexFile: URL { support.appendingPathComponent("index.json") }

    @discardableResult
    static func ensure(_ url: URL) -> URL {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    /// Escrita atômica: grava em arquivo temporário e faz replace. Evita
    /// corromper os dados do usuário se o app morrer no meio da gravação.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        let tmpURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        try data.write(to: tmpURL, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmpURL)
        } else {
            try FileManager.default.moveItem(at: tmpURL, to: url)
        }
    }
}

enum AppInfo {
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }
    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }
    static var displayVersion: String { "\(version) (\(build))" }
    /// Código-fonte. Ajustado por `scripts/set_repo.sh`.
    static let repoURL = "https://github.com/lucaszrezende/super-notes"
    /// Página oficial de download. O site fica em domínio próprio; o GitHub
    /// Pages do repositório serve como espelho.
    static let siteURL = "https://whisperpro.com.br/supernotes"
    static let releasesAPI = "https://api.github.com/repos/lucaszrezende/super-notes/releases/latest"
    static var issuesURL: String { repoURL + "/issues/new/choose" }
    static var releasesURL: String { repoURL + "/releases" }
}
