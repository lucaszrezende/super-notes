import Foundation
import UserNotifications

/// Agenda os lembretes locais do app.
///
/// Um identificador por alarme (`<noteID>-<offset>`) permite cancelar tudo de uma
/// nota só com o prefixo, sem precisar guardar estado paralelo em disco.
@MainActor
final class NotificationScheduler: ObservableObject {

    static let categoryID = "SUPERNOTES_REMINDER"

    /// Identificadores das ações — o `AppDelegate` casa com estes valores.
    enum Action {
        static let done = "DONE"
        static let snooze10 = "SNOOZE_10"
        static let snooze60 = "SNOOZE_60"
        static let snoozeTomorrow = "SNOOZE_TOMORROW"
        static let open = "OPEN"
    }

    @Published private(set) var authState: TargetAuthState = .notDetermined

    /// true quando o macOS recusa notificações a este app. Acontece com build
    /// assinada ad-hoc: `UNUserNotificationCenter` exige Team Identifier e
    /// devolve `UNErrorDomain Code=1`. Não há como contornar em código — só com
    /// um Developer ID. A UI usa isto para explicar em vez de falhar calada.
    @Published private(set) var systemDeliveryUnavailable = false
    @Published private(set) var unavailableReason: String?

    var onAction: ((UUID, String) -> Void)? {
        didSet { delegate.onAction = onAction }
    }

    private let settings: SettingsStore
    /// O delegate do UNUserNotificationCenter é `weak` — precisamos segurá-lo.
    private let delegate = NotificationDelegate()

    /// `UNUserNotificationCenter.current()` aborta o processo quando não há
    /// bundle (ex.: rodando o binário solto no terminal para `--self-test`).
    /// Guardar o opcional mantém o app utilizável nesse cenário degradado.
    private let center: UNUserNotificationCenter?

    init(settings: SettingsStore) {
        self.settings = settings
        if Bundle.main.bundleIdentifier != nil {
            self.center = UNUserNotificationCenter.current()
        } else {
            self.center = nil
            Log.warn("sem bundle identifier — notificações desativadas nesta execução", category: "notify")
        }
    }

    // MARK: - Bootstrap

    func bootstrap() async {
        guard let center else {
            authState = .notConfigured
            return
        }
        center.delegate = delegate
        delegate.onAction = onAction
        center.setNotificationCategories([Self.makeCategory()])

        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            if !granted { Log.warn("usuário negou notificações", category: "notify") }
        } catch {
            let ns = error as NSError
            if ns.domain == "UNErrorDomain" && ns.code == 1 {
                // Não é erro do usuário nem bug: é o macOS recusando o app.
                systemDeliveryUnavailable = true
                unavailableReason = "O macOS só entrega notificações para apps assinados "
                    + "com um certificado de desenvolvedor. Esta build é assinada ad-hoc."
                Log.warn("notificações do sistema indisponíveis (build ad-hoc) — "
                         + "usando entrega dentro do app", category: "notify")
            } else {
                Log.error(error, context: "pedindo permissão de notificações", category: "notify")
            }
        }
        await refreshAuthState()
    }

    private static func makeCategory() -> UNNotificationCategory {
        let done = UNNotificationAction(identifier: Action.done, title: "Concluir", options: [])
        let snooze10 = UNNotificationAction(identifier: Action.snooze10, title: "Adiar 10 min", options: [])
        let snooze60 = UNNotificationAction(identifier: Action.snooze60, title: "Adiar 1 hora", options: [])
        let tomorrow = UNNotificationAction(identifier: Action.snoozeTomorrow, title: "Amanhã", options: [])
        let open = UNNotificationAction(identifier: Action.open, title: "Abrir", options: [.foreground])
        return UNNotificationCategory(
            identifier: categoryID,
            actions: [done, snooze10, snooze60, tomorrow, open],
            intentIdentifiers: [],
            options: []
        )
    }

    private func refreshAuthState() async {
        guard let center else {
            authState = .notConfigured
            return
        }
        let current = await center.notificationSettings()
        switch current.authorizationStatus {
        case .authorized, .provisional, .ephemeral: authState = .authorized
        case .denied: authState = .denied
        case .notDetermined: authState = .notDetermined
        @unknown default: authState = .notDetermined
        }
    }

    // MARK: - Agendamento

    func schedule(for note: Note) async {
        guard let center else { return }
        await cancelPending(for: note.id)

        let s = settings.settings
        guard s.notificationsEnabled else { return }
        guard note.status == .open || note.status == .snoozed else { return }

        // Nota adiada dispara na hora do soneca; caso contrário, na data marcada.
        let anchor: Date?
        if let snoozed = note.snoozedUntil, snoozed > Date() {
            anchor = snoozed
        } else {
            anchor = note.dueDate
        }
        guard let dueDate = anchor else { return }

        // Sempre há um alarme na hora exata, além dos offsets configurados.
        var offsets = Set(note.alarmsMinutesBefore.filter { $0 >= 0 })
        offsets.insert(0)

        let now = Date()
        var scheduled = 0
        for offset in offsets.sorted(by: >) {
            let raw = dueDate.addingTimeInterval(TimeInterval(-offset * 60))
            // Alarme no passado não tem valor: o item já venceu.
            guard raw > now else { continue }
            let fireDate = adjustForQuietHours(raw)
            guard fireDate > now else { continue }

            let content = makeContent(for: note, offsetMinutes: offset, dueDate: dueDate)
            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            let request = UNNotificationRequest(
                identifier: Self.identifier(noteID: note.id, offset: offset),
                content: content,
                trigger: trigger
            )
            do {
                try await center.add(request)
                scheduled += 1
            } catch {
                Log.error(error, context: "agendando lembrete \(note.id)", category: "notify")
            }
        }
        if scheduled > 0 {
            Log.debug("agendados \(scheduled) alarmes para \(note.id)", category: "notify")
        }
    }

    func cancel(for id: UUID) {
        Task { @MainActor [weak self] in await self?.cancelPending(for: id) }
    }

    /// Versão aguardável usada por `schedule`: se a remoção rodasse depois do
    /// `add`, ela apagaria justamente os alarmes recém-criados (mesmo prefixo).
    private func cancelPending(for id: UUID) async {
        guard let center else { return }
        let prefix = "\(id.uuidString)-"
        // A API só remove por identificador exato — precisamos listar antes.
        let pending = await center.pendingNotificationRequests()
            .map(\.identifier).filter { $0.hasPrefix(prefix) }
        if !pending.isEmpty { center.removePendingNotificationRequests(withIdentifiers: pending) }

        let delivered = await center.deliveredNotifications()
            .map(\.request.identifier).filter { $0.hasPrefix(prefix) }
        if !delivered.isEmpty { center.removeDeliveredNotifications(withIdentifiers: delivered) }
    }

    func rescheduleAll(for notes: [Note]) async {
        guard let center else { return }
        // Reconstrução total: mais simples e mais barato que reconciliar item a item.
        center.removeAllPendingNotificationRequests()
        for note in notes where note.status == .open || note.status == .snoozed {
            await schedule(for: note)
        }
        let count = await pendingCount()
        Log.info("lembretes reagendados: \(count) pendentes", category: "notify")
    }

    func notifyNow(title: String, body: String, noteID: UUID?) {
        guard let center, settings.settings.notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = settings.isWithinQuietHours() ? nil : .default
        if let noteID {
            content.userInfo = ["noteID": noteID.uuidString]
            content.categoryIdentifier = Self.categoryID
            content.threadIdentifier = noteID.uuidString
        }
        let identifier = noteID.map { "\($0.uuidString)-now-\(Int(Date().timeIntervalSince1970))" }
            ?? "supernotes-\(UUID().uuidString)"
        // Sem trigger = entrega imediata.
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(request) { error in
            if let error { Log.error(error, context: "notificação imediata", category: "notify") }
        }
    }

    func pendingCount() async -> Int {
        guard let center else { return 0 }
        return await center.pendingNotificationRequests().count
    }

    // MARK: - Helpers

    static func identifier(noteID: UUID, offset: Int) -> String {
        "\(noteID.uuidString)-\(offset)"
    }

    private func makeContent(for note: Note, offsetMinutes: Int, dueDate: Date) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = note.title.isEmpty ? L10n.t("notification.reminder") : note.title
        content.subtitle = offsetMinutes == 0
            ? Fmt.time.string(from: dueDate)
            : "Em \(Self.humanOffset(offsetMinutes)) · \(Fmt.time.string(from: dueDate))"

        var bodyParts: [String] = []
        if !note.body.isEmpty { bodyParts.append(note.body) }
        if let location = note.location, !location.isEmpty { bodyParts.append("📍 \(location)") }
        if !note.people.isEmpty { bodyParts.append("👥 \(note.people.joined(separator: ", "))") }
        content.body = String(bodyParts.joined(separator: "\n").prefix(400))

        content.categoryIdentifier = Self.categoryID
        content.threadIdentifier = note.id.uuidString
        content.userInfo = ["noteID": note.id.uuidString, "offset": offsetMinutes]
        // Dentro do silêncio o alarme já foi empurrado, mas mantemos sem som se
        // a hora final ainda cair no período (fim de janela exatamente na borda).
        content.sound = settings.isWithinQuietHours(dueDate) ? nil : .default
        return content
    }

    private static func humanOffset(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) min" }
        if minutes % 60 == 0 { return "\(minutes / 60) h" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }

    /// Empurra um disparo que cairia no período silencioso para o fim dele.
    /// Vale tanto para janelas dentro do dia (1h–7h) quanto atravessando a
    /// meia-noite (22h–7h).
    private func adjustForQuietHours(_ date: Date) -> Date {
        guard settings.settings.quietHoursEnabled, settings.isWithinQuietHours(date) else { return date }
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: date)
        comps.hour = min(max(settings.settings.quietHoursEndHour, 0), 23)
        comps.minute = 0
        comps.second = 0
        guard var end = cal.date(from: comps) else { return date }
        if end <= date {
            guard let next = cal.date(byAdding: .day, value: 1, to: end) else { return date }
            end = next
        }
        return end
    }
}

/// Delegate do centro de notificações. Fica fora da classe principal porque o
/// `UNUserNotificationCenter` chama estes métodos em thread própria; aqui só
/// traduzimos a resposta e saltamos para a main actor.
private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {

    var onAction: ((UUID, String) -> Void)?

    /// Mostra o banner mesmo com o app em primeiro plano — o usuário costuma
    /// estar em outro app, mas quando não está o lembrete não pode sumir.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let raw = response.actionIdentifier
        // Clicar no corpo da notificação equivale a "Abrir".
        let actionID: String
        switch raw {
        case UNNotificationDefaultActionIdentifier: actionID = NotificationScheduler.Action.open
        case UNNotificationDismissActionIdentifier: actionID = ""
        default: actionID = raw
        }

        if !actionID.isEmpty,
           let idString = info["noteID"] as? String,
           let noteID = UUID(uuidString: idString) {
            let handler = onAction
            Task { @MainActor in handler?(noteID, actionID) }
        }
        completionHandler()
    }
}
