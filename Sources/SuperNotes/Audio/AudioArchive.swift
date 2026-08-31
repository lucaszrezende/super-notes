import Foundation
import Combine

/// Guarda (ou descarta) o WAV original de cada captura.
///
/// O áudio é o único dado do app que cresce sem limite, então o arquivamento é
/// governado por duas configurações do usuário: `keepAudio` (guardar ou não) e
/// `audioRetentionDays` (por quanto tempo). Toda I/O de disco sai da main actor.
@MainActor
final class AudioArchive: ObservableObject {

    /// Última varredura de expiração — usado pela tela de Privacidade.
    @Published private(set) var lastPruneRemoved: Int = 0

    private let settings: SettingsStore

    /// `yyyyMMdd-HHmmss` em locale/calendário fixos: o nome do arquivo é
    /// identificador, não texto para o usuário, e precisa ser estável.
    private static let nameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    init(settings: SettingsStore) {
        self.settings = settings
    }

    // MARK: - Arquivamento

    /// Move o WAV temporário para a pasta permanente. Devolve `nil` (e apaga o
    /// temporário) quando o usuário optou por não guardar áudio.
    func archive(tempURL: URL, duration: TimeInterval) async -> AudioAttachment? {
        guard settings.settings.keepAudio else {
            await AudioArchive.removeInBackground(tempURL)
            return nil
        }

        let filename = "\(AudioArchive.nameFormatter.string(from: Date()))-\(AudioArchive.shortID()).wav"
        let destination = Paths.audio.appendingPathComponent(filename)
        let createdAt = Date()

        let byteSize = await Task.detached(priority: .utility) { () -> Int64? in
            AudioArchive.moveFile(from: tempURL, to: destination)
        }.value

        guard let byteSize else {
            Log.error("não foi possível arquivar \(tempURL.lastPathComponent)", category: "audio")
            return nil
        }
        return AudioAttachment(
            filename: filename,
            duration: duration,
            createdAt: createdAt,
            byteSize: byteSize
        )
    }

    /// Caminho em disco de um anexo. Usa só o último componente do nome para que
    /// um `filename` corrompido não consiga escapar da pasta de áudio.
    func url(for attachment: AudioAttachment) -> URL {
        let safe = (attachment.filename as NSString).lastPathComponent
        return Paths.audio.appendingPathComponent(safe.isEmpty ? "invalido.wav" : safe)
    }

    func delete(_ attachment: AudioAttachment) {
        let target = url(for: attachment)
        Task.detached(priority: .utility) {
            AudioArchive.removeIfExists(target)
        }
    }

    // MARK: - Retenção

    /// Apaga áudios mais velhos que `audioRetentionDays`. Retenção <= 0 significa
    /// "guardar para sempre" e a varredura não faz nada.
    func pruneExpired() async {
        let days = settings.settings.audioRetentionDays
        guard settings.settings.keepAudio else {
            // Se o usuário desligou o arquivamento, o histórico também vai embora.
            let removed = await Task.detached(priority: .utility) { () -> Int in
                AudioArchive.removeFiles(olderThan: nil, in: Paths.audio)
            }.value
            lastPruneRemoved = removed
            if removed > 0 { Log.info("áudio desativado: \(removed) arquivo(s) removido(s)", category: "audio") }
            return
        }
        guard days > 0 else {
            lastPruneRemoved = 0
            return
        }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let removed = await Task.detached(priority: .utility) { () -> Int in
            AudioArchive.removeFiles(olderThan: cutoff, in: Paths.audio)
        }.value
        lastPruneRemoved = removed
        if removed > 0 {
            Log.info("retenção de áudio: \(removed) arquivo(s) com mais de \(days) dias removido(s)", category: "audio")
        }
    }

    /// Soma o tamanho de tudo que está na pasta de áudio.
    func totalBytes() -> Int64 {
        AudioArchive.directorySize(Paths.audio)
    }

    // MARK: - Helpers fora da main actor

    nonisolated private static func shortID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }

    /// Move o arquivo e devolve o tamanho final em bytes, ou `nil` em falha.
    nonisolated private static func moveFile(from source: URL, to destination: URL) -> Int64? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else {
            Log.error("áudio temporário sumiu antes do arquivamento: \(source.path)", category: "audio")
            return nil
        }
        Paths.ensure(destination.deletingLastPathComponent())
        do {
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: source, to: destination)
        } catch {
            // Volumes diferentes ou permissão momentânea: copia e limpa a origem.
            Log.warn("move falhou (\(error.localizedDescription)); tentando cópia", category: "audio")
            do {
                try fm.copyItem(at: source, to: destination)
                try? fm.removeItem(at: source)
            } catch {
                Log.error(error, context: "copiando áudio para o arquivo permanente", category: "audio")
                return nil
            }
        }
        let attrs = try? fm.attributesOfItem(atPath: destination.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    nonisolated private static func removeIfExists(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        do { try fm.removeItem(at: url) }
        catch { Log.error(error, context: "removendo áudio \(url.lastPathComponent)", category: "audio") }
    }

    nonisolated private static func removeInBackground(_ url: URL) async {
        await Task.detached(priority: .utility) { removeIfExists(url) }.value
    }

    /// Remove arquivos criados antes de `cutoff`. `cutoff == nil` remove tudo.
    nonisolated private static func removeFiles(olderThan cutoff: Date?, in directory: URL) -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var removed = 0
        for item in items {
            let values = try? item.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .isRegularFileKey])
            if values?.isRegularFile == false { continue }
            if let cutoff {
                // Sem data de criação legível, a de modificação é o melhor palpite;
                // sem nenhuma das duas, o arquivo é preservado (nunca apagar às cegas).
                guard let reference = values?.creationDate ?? values?.contentModificationDate else { continue }
                guard reference < cutoff else { continue }
            }
            do {
                try fm.removeItem(at: item)
                removed += 1
            } catch {
                Log.error(error, context: "expirando áudio \(item.lastPathComponent)", category: "audio")
            }
        }
        return removed
    }

    nonisolated private static func directorySize(_ directory: URL) -> Int64 {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for item in items {
            let values = try? item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == false { continue }
            total += Int64(values?.fileSize ?? 0)
        }
        return total
    }
}
