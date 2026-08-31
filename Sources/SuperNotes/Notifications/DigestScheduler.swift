import Foundation
import AppKit
import Combine

/// Resumo diário: uma notificação no horário escolhido com o que há para hoje.
///
/// Um `Timer` sozinho não basta num Mac: se a máquina dorme às 2h e acorda às
/// 9h, o disparo das 8h simplesmente não acontece. Por isso o agendamento é
/// recalculado após cada disparo, no acordar do sistema, e ao mudar os ajustes —
/// e um marcador em `UserDefaults` garante um único envio por dia.
@MainActor
final class DigestScheduler: ObservableObject {

    @Published private(set) var lastDigest: String?

    private let store: NoteStore
    private let settings: SettingsStore
    private let notifications: NotificationScheduler
    private let summarizer: Summarizer
    private let sync: SyncCoordinator

    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()
    private var isRunning = false
    private var isGenerating = false

    private static let lastSentKey = "com.supernotes.digest.lastSentDay"

    /// Chave do dia no formato yyyy-MM-dd, com fuso do usuário.
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    init(store: NoteStore,
         settings: SettingsStore,
         notifications: NotificationScheduler,
         summarizer: Summarizer,
         sync: SyncCoordinator) {
        self.store = store
        self.settings = settings
        self.notifications = notifications
        self.summarizer = summarizer
        self.sync = sync
    }

    deinit {
        // `deinit` é nonisolated: mexe só no que é seguro fora da main actor.
        timer?.invalidate()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    // MARK: - Ciclo de vida

    func start() {
        guard !isRunning else { return }
        isRunning = true

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Ao acordar: dispara o que ficou para trás e recoloca o timer, cujo
            // fireDate pode ter ficado obsoleto durante o sono.
            Task { @MainActor in
                guard let self else { return }
                await self.fireIfDue()
                self.scheduleNext()
            }
        }

        // Mudar horário ou desligar o resumo reprograma imediatamente.
        settings.$settings
            .map { "\($0.digestEnabled)-\($0.digestHour)-\($0.digestMinute)" }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleNext() }
            .store(in: &cancellables)

        scheduleNext()
        // Se o app abriu depois do horário e o resumo de hoje ainda não saiu, envia agora.
        Task { [weak self] in await self?.fireIfDue() }
    }

    func stop() {
        isRunning = false
        timer?.invalidate()
        timer = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        cancellables.removeAll()
    }

    // MARK: - Agendamento

    private func scheduleNext() {
        timer?.invalidate()
        timer = nil
        guard isRunning, settings.settings.digestEnabled else { return }
        guard let next = nextFireDate(after: Date()) else { return }

        let t = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.fireIfDue()
                self.scheduleNext()
            }
        }
        // `.common` mantém o disparo durante scroll/menu aberto.
        RunLoop.main.add(t, forMode: .common)
        timer = t
        Log.debug("próximo resumo diário em \(Fmt.full.string(from: next))", category: "digest")
    }

    private func nextFireDate(after now: Date) -> Date? {
        let cal = Calendar.current
        let s = settings.settings
        var comps = cal.dateComponents([.year, .month, .day], from: now)
        comps.hour = min(max(s.digestHour, 0), 23)
        comps.minute = min(max(s.digestMinute, 0), 59)
        comps.second = 0
        guard let today = cal.date(from: comps) else { return nil }
        if today > now { return today }
        return cal.date(byAdding: .day, value: 1, to: today)
    }

    /// True se já passou do horário de hoje e o resumo do dia ainda não foi enviado.
    private func isDue(_ now: Date = Date()) -> Bool {
        guard settings.settings.digestEnabled else { return false }
        let cal = Calendar.current
        let s = settings.settings
        var comps = cal.dateComponents([.year, .month, .day], from: now)
        comps.hour = min(max(s.digestHour, 0), 23)
        comps.minute = min(max(s.digestMinute, 0), 59)
        comps.second = 0
        guard let todayFire = cal.date(from: comps), now >= todayFire else { return false }
        return !hasSentToday(now)
    }

    private func hasSentToday(_ now: Date) -> Bool {
        let today = Self.dayFormatter.string(from: now)
        return UserDefaults.standard.string(forKey: Self.lastSentKey) == today
    }

    private func markSent(_ now: Date) {
        UserDefaults.standard.set(Self.dayFormatter.string(from: now), forKey: Self.lastSentKey)
    }

    private func fireIfDue() async {
        let now = Date()
        guard isDue(now) else { return }
        // Marca antes de gerar: uma geração lenta não pode virar dois envios
        // se o acordar do sistema coincidir com o timer.
        markSent(now)
        let text = await generateNow()
        guard !text.isEmpty else { return }
        notifications.notifyNow(
            title: L10n.t("digest.title"),
            body: Self.notificationBody(from: text),
            noteID: nil
        )
        Log.info("resumo diário enviado", category: "digest")
    }

    // MARK: - Conteúdo

    func generateNow() async -> String {
        // Evita duas montagens simultâneas (timer + botão da UI).
        guard !isGenerating else { return lastDigest ?? "" }
        isGenerating = true
        defer { isGenerating = false }

        let now = Date()
        let cal = Calendar.current
        let startOfDay = cal.startOfDay(for: now)
        let endOfDay = cal.date(byAdding: .day, value: 1, to: startOfDay) ?? now.addingTimeInterval(86_400)

        let notes = store.today(now: now)
        let events = await sync.upcoming(from: startOfDay, to: endOfDay)
        let text = await summarizer.dailyDigest(notes: notes, events: events, for: now)

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        lastDigest = trimmed
        return trimmed
    }

    /// Notificação não comporta o resumo inteiro: manda as primeiras linhas.
    private static func notificationBody(from text: String) -> String {
        let lines = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let head = lines.prefix(6).joined(separator: "\n")
        return head.count > 400 ? String(head.prefix(400)) + "…" : head
    }
}
