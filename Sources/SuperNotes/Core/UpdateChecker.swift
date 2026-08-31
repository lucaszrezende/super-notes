import Foundation
import Combine
import AppKit

/// Verificação opcional de nova versão via GitHub Releases. Só lê a rede e
/// aponta o usuário para a página de download — nunca baixa nem instala nada
/// sozinho. Qualquer falha é silenciosa: atualização não pode atrapalhar o uso.
@MainActor
final class UpdateChecker: ObservableObject {

    @Published private(set) var availableVersion: String?
    @Published private(set) var downloadURL: URL?
    @Published private(set) var releaseNotes: String?
    @Published private(set) var isChecking: Bool = false

    private let settings: SettingsStore
    private let defaults = UserDefaults.standard

    private enum Key {
        static let lastCheck = "supernotes.update.lastCheckAt"
        static let version = "supernotes.update.version"
        static let url = "supernotes.update.url"
        static let notes = "supernotes.update.notes"
    }

    /// 6 h: uma versão publicada de manhã chega ao usuário no mesmo dia, e
    /// 4 requisições diárias são irrisórias frente ao limite anônimo do GitHub
    /// (60 por hora por IP).
    private static let cacheInterval: TimeInterval = 6 * 60 * 60

    init(settings: SettingsStore) {
        self.settings = settings
        restoreCache()
    }

    // MARK: - API

    /// Chamada no bootstrap. Respeita o cache de 24 h para não bater na API do
    /// GitHub a cada abertura do app (o limite anônimo é baixo).
    func checkInBackground() async {
        guard settings.settings.checkForUpdates else { return }
        if let last = defaults.object(forKey: Key.lastCheck) as? Date,
           Date().timeIntervalSince(last) < Self.cacheInterval {
            restoreCache()
            return
        }
        _ = await checkNow()
    }

    /// Verificação explícita (botão em Ajustes → Sobre). Ignora o cache.
    /// Retorna `true` quando há versão mais nova que a instalada.
    @discardableResult
    func checkNow() async -> Bool {
        guard !isChecking else { return availableVersion != nil }
        isChecking = true
        defer { isChecking = false }

        guard let endpoint = URL(string: AppInfo.releasesAPI) else {
            Log.warn("URL de releases inválida", category: "update")
            return false
        }

        do {
            let release = try await Self.fetchLatest(endpoint)
            defaults.set(Date(), forKey: Key.lastCheck)

            guard Self.isNewer(release.version, than: AppInfo.version) else {
                clearCache()
                availableVersion = nil
                downloadURL = nil
                releaseNotes = nil
                Log.info("nenhuma atualização (instalado \(AppInfo.version))", category: "update")
                return false
            }

            availableVersion = release.version
            downloadURL = release.downloadURL
            releaseNotes = release.notes
            defaults.set(release.version, forKey: Key.version)
            defaults.set(release.downloadURL?.absoluteString, forKey: Key.url)
            defaults.set(release.notes, forKey: Key.notes)
            Log.info("atualização disponível: \(release.version)", category: "update")
            return true
        } catch {
            // Falha silenciosa por contrato: sem rede, sem repositório publicado
            // ou rate limit não são problemas do usuário.
            Log.warn("verificação de atualização falhou: \(error)", category: "update")
            return false
        }
    }

    func openDownloadPage() {
        let target = downloadURL ?? URL(string: AppInfo.repoURL + "/releases/latest")
        guard let target else { return }
        NSWorkspace.shared.open(target)
    }

    // MARK: - Cache

    private func restoreCache() {
        guard let cached = defaults.string(forKey: Key.version),
              Self.isNewer(cached, than: AppInfo.version) else {
            availableVersion = nil
            downloadURL = nil
            releaseNotes = nil
            return
        }
        availableVersion = cached
        downloadURL = defaults.string(forKey: Key.url).flatMap(URL.init(string:))
        releaseNotes = defaults.string(forKey: Key.notes)
    }

    private func clearCache() {
        defaults.removeObject(forKey: Key.version)
        defaults.removeObject(forKey: Key.url)
        defaults.removeObject(forKey: Key.notes)
    }

    // MARK: - Rede

    private struct Release: Sendable {
        var version: String
        var downloadURL: URL?
        var notes: String?
    }

    private static func fetchLatest(_ endpoint: URL) async throws -> Release {
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // A API do GitHub rejeita requisições sem User-Agent.
        request.setValue("SuperNotes/\(AppInfo.version)", forHTTPHeaderField: "User-Agent")

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AppError.networkFailed("GitHub respondeu \(http.statusCode)")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError.networkFailed("Resposta inesperada da API de releases.")
        }
        if (json["draft"] as? Bool) == true || (json["prerelease"] as? Bool) == true {
            throw AppError.networkFailed("Release mais recente é rascunho/pré-lançamento.")
        }
        guard let tag = json["tag_name"] as? String ?? json["name"] as? String else {
            throw AppError.networkFailed("Release sem tag.")
        }

        let version = normalize(tag)
        guard !version.isEmpty else { throw AppError.networkFailed("Tag ilegível: \(tag)") }

        // Prefere um asset instalável; cai para a página do release.
        var download: URL?
        if let assets = json["assets"] as? [[String: Any]] {
            let preferred = ["dmg", "pkg", "zip"]
            outer: for ext in preferred {
                for asset in assets {
                    guard let name = asset["name"] as? String,
                          name.lowercased().hasSuffix(".\(ext)"),
                          let link = asset["browser_download_url"] as? String,
                          let url = URL(string: link) else { continue }
                    download = url
                    break outer
                }
            }
        }
        if download == nil, let page = json["html_url"] as? String { download = URL(string: page) }

        let notes = (json["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Release(version: version, downloadURL: download, notes: (notes?.isEmpty == true) ? nil : notes)
    }

    // MARK: - Semver

    /// Remove prefixos comuns de tag ("v1.2.0", "release-1.2.0").
    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["release-", "release/", "version-", "v."] where s.lowercased().hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        if let first = s.first, first == "v" || first == "V" { s = String(s.dropFirst()) }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// Comparação semver de verdade: 1.10.0 > 1.9.0, e pré-lançamentos perdem
    /// para a versão final (1.2.0-beta.1 < 1.2.0).
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        compare(normalize(candidate), normalize(current)) > 0
    }

    /// -1, 0 ou 1.
    static func compare(_ a: String, _ b: String) -> Int {
        let (coreA, preA) = split(a)
        let (coreB, preB) = split(b)
        let numsA = numbers(coreA), numsB = numbers(coreB)
        for i in 0..<max(numsA.count, numsB.count) {
            let x = i < numsA.count ? numsA[i] : 0
            let y = i < numsB.count ? numsB[i] : 0
            if x != y { return x > y ? 1 : -1 }
        }
        switch (preA.isEmpty, preB.isEmpty) {
        case (true, true): return 0
        case (true, false): return 1     // final > pré-lançamento
        case (false, true): return -1
        case (false, false): return comparePrerelease(preA, preB)
        }
    }

    private static func split(_ version: String) -> (core: String, prerelease: String) {
        // Metadados de build ("+build.5") não participam da ordenação.
        let withoutBuild = version.split(separator: "+", maxSplits: 1).first.map(String.init) ?? version
        guard let dash = withoutBuild.firstIndex(of: "-") else { return (withoutBuild, "") }
        return (String(withoutBuild[withoutBuild.startIndex..<dash]),
                String(withoutBuild[withoutBuild.index(after: dash)...]))
    }

    private static func numbers(_ core: String) -> [Int] {
        core.split(separator: ".").map { part in
            let digits = part.prefix { $0.isNumber }
            return Int(digits) ?? 0
        }
    }

    private static func comparePrerelease(_ a: String, _ b: String) -> Int {
        let partsA = a.split(separator: ".").map(String.init)
        let partsB = b.split(separator: ".").map(String.init)
        for i in 0..<max(partsA.count, partsB.count) {
            guard i < partsA.count else { return -1 }  // menos identificadores = menor
            guard i < partsB.count else { return 1 }
            let x = partsA[i], y = partsB[i]
            switch (Int(x), Int(y)) {
            case let (nx?, ny?):
                if nx != ny { return nx > ny ? 1 : -1 }
            case (_?, nil): return -1                  // numérico < alfanumérico
            case (nil, _?): return 1
            case (nil, nil):
                if x != y { return x > y ? 1 : -1 }
            }
        }
        return 0
    }
}
