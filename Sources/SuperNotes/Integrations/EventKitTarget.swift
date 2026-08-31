import Foundation
import EventKit

/// Destino nativo da Apple: Calendário (EKEvent) ou Lembretes (EKReminder).
///
/// Um `EKEventStore` por instância — o store é caro de criar e mantém um cache
/// interno; compartilhá-lo entre alvos diferentes causa invalidação cruzada.
/// Toda mutação passa por uma fila serial própria para nunca bloquear a main
/// thread e para serializar o acesso ao store (EventKit não é seguro para
/// escrita concorrente no mesmo store).
final class EventKitTarget: ReminderTarget, @unchecked Sendable {

    // MARK: - Configuração

    let provider: ProviderID
    private let entityType: EKEntityType
    private let store = EKEventStore()
    private let settings: () -> Settings
    private let queue: DispatchQueue
    private var changeObserver: NSObjectProtocol?

    /// `mode` decide se criamos EKEvent (calendário) ou EKReminder (lembretes).
    init(mode: ProviderID, settings: @escaping () -> Settings) {
        // Só dois modos fazem sentido aqui; qualquer outro cai em calendário
        // para o app nunca ficar num estado impossível de representar.
        let resolved: ProviderID = (mode == .appleReminders) ? .appleReminders : .appleCalendar
        if mode != .appleCalendar && mode != .appleReminders {
            Log.warn("EventKitTarget criado com modo inválido \(mode.rawValue); usando apple.calendar", category: "eventkit")
        }
        self.provider = resolved
        self.entityType = (resolved == .appleReminders) ? .reminder : .event
        self.settings = settings
        self.queue = DispatchQueue(label: "com.supernotes.eventkit.\(resolved.rawValue)", qos: .userInitiated)

        // O usuário pode editar/apagar itens fora do app; o store precisa ser
        // resetado ou devolve objetos obsoletos em consultas seguintes.
        self.changeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: store, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.store.reset() }
        }
    }

    deinit {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
    }

    var displayName: String { provider.displayName }

    private var isReminders: Bool { entityType == .reminder }

    private var entityLabel: String { isReminders ? "Lembretes" : "Calendário" }

    // MARK: - Autorização

    func requestAuthorization() async throws {
        let granted: Bool
        do {
            granted = isReminders
                ? try await store.requestFullAccessToReminders()
                : try await store.requestFullAccessToEvents()
        } catch {
            Log.error(error, context: "requestFullAccess \(entityLabel)", category: "eventkit")
            throw AppError.calendarDenied(entityLabel)
        }
        guard granted else { throw AppError.calendarDenied(entityLabel) }
        // Depois de conceder acesso o store ainda enxerga o estado antigo.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { self.store.reset(); cont.resume() }
        }
    }

    func authorizationState() async -> TargetAuthState {
        Self.authState(for: entityType)
    }

    private static func authState(for entity: EKEntityType) -> TargetAuthState {
        switch EKEventStore.authorizationStatus(for: entity) {
        case .fullAccess: return .authorized
        // Acesso só de escrita ainda permite criar itens (o caminho principal do
        // app); a leitura degrada devolvendo lista vazia em `fetchUpcoming`.
        case .writeOnly: return .authorized
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    private var canRead: Bool {
        EKEventStore.authorizationStatus(for: entityType) == .fullAccess
    }

    // MARK: - Fila serial

    private func perform<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            queue.async {
                do { cont.resume(returning: try body()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    // MARK: - Resolução de calendário

    /// Calendário/lista configurado. Cai para o default quando o usuário apagou
    /// o calendário escolhido ou quando ele virou somente-leitura (assinaturas,
    /// feriados, agendas compartilhadas sem permissão de escrita).
    private func resolveCalendar() throws -> EKCalendar {
        let s = settings()
        let configured = isReminders ? s.appleRemindersListIdentifier : s.appleCalendarIdentifier

        if !configured.isEmpty,
           let cal = store.calendar(withIdentifier: configured),
           cal.allowsContentModifications {
            return cal
        }
        if !configured.isEmpty {
            Log.warn("calendário configurado \(configured) sumiu ou não aceita escrita; usando o padrão", category: "eventkit")
        }

        if let def = isReminders ? store.defaultCalendarForNewReminders() : store.defaultCalendarForNewEvents,
           def.allowsContentModifications {
            return def
        }
        // Último recurso: primeiro calendário gravável disponível.
        if let any = store.calendars(for: entityType).first(where: { $0.allowsContentModifications }) {
            return any
        }
        throw AppError.providerFailed(provider, "nenhum calendário gravável disponível em \(entityLabel)")
    }

    // MARK: - CRUD

    func create(_ note: Note) async throws -> ExternalRef {
        guard authorizationStateSync().isUsable else {
            throw AppError.calendarDenied(entityLabel)
        }
        return try await perform { [self] in
            let calendar = try resolveCalendar()
            if isReminders {
                let reminder = EKReminder(eventStore: store)
                reminder.calendar = calendar
                apply(note, to: reminder)
                try saveReminder(reminder)
                return makeRef(identifier: reminder.calendarItemIdentifier, note: note)
            } else {
                let event = EKEvent(eventStore: store)
                event.calendar = calendar
                apply(note, to: event)
                try saveEvent(event)
                // eventIdentifier só existe depois do save.
                guard let id = event.eventIdentifier, !id.isEmpty else {
                    throw AppError.providerFailed(provider, "o Calendário não devolveu um identificador para o evento")
                }
                return makeRef(identifier: id, note: note)
            }
        }
    }

    func update(_ note: Note, ref: ExternalRef) async throws -> ExternalRef {
        guard authorizationStateSync().isUsable else {
            throw AppError.calendarDenied(entityLabel)
        }
        return try await perform { [self] in
            if isReminders {
                if let reminder = store.calendarItem(withIdentifier: ref.identifier) as? EKReminder {
                    apply(note, to: reminder)
                    try saveReminder(reminder)
                    return makeRef(identifier: reminder.calendarItemIdentifier, note: note)
                }
            } else {
                if let event = store.event(withIdentifier: ref.identifier) {
                    apply(note, to: event)
                    try saveEvent(event)
                    let id = event.eventIdentifier ?? ref.identifier
                    return makeRef(identifier: id, note: note)
                }
            }

            // O item foi apagado no app da Apple: recria em vez de falhar, senão
            // a nota ficaria eternamente dessincronizada.
            Log.info("item \(ref.identifier) não existe mais em \(entityLabel); recriando", category: "eventkit")
            let calendar = try resolveCalendar()
            if isReminders {
                let reminder = EKReminder(eventStore: store)
                reminder.calendar = calendar
                apply(note, to: reminder)
                try saveReminder(reminder)
                return makeRef(identifier: reminder.calendarItemIdentifier, note: note)
            } else {
                let event = EKEvent(eventStore: store)
                event.calendar = calendar
                apply(note, to: event)
                try saveEvent(event)
                guard let id = event.eventIdentifier, !id.isEmpty else {
                    throw AppError.providerFailed(provider, "o Calendário não devolveu um identificador para o evento")
                }
                return makeRef(identifier: id, note: note)
            }
        }
    }

    func delete(ref: ExternalRef) async throws {
        guard authorizationStateSync().isUsable else {
            throw AppError.calendarDenied(entityLabel)
        }
        try await perform { [self] in
            do {
                if isReminders {
                    guard let reminder = store.calendarItem(withIdentifier: ref.identifier) as? EKReminder else { return }
                    try store.remove(reminder, commit: true)
                } else {
                    guard let event = store.event(withIdentifier: ref.identifier) else { return }
                    try store.remove(event, span: .futureEvents, commit: true)
                }
            } catch {
                throw AppError.providerFailed(provider, error.localizedDescription)
            }
        }
    }

    // MARK: - Leitura

    func fetchUpcoming(from: Date, to: Date) async throws -> [ExternalEvent] {
        guard canRead else {
            // Acesso negado ou somente-escrita: a agenda simplesmente não mostra
            // este provedor em vez de derrubar o resto da sincronização.
            return []
        }
        guard to > from else { return [] }

        if isReminders {
            return try await fetchReminders(from: from, to: to)
        }
        return try await perform { [self] in
            let calendars = store.calendars(for: .event)
            guard !calendars.isEmpty else { return [] }
            let predicate = store.predicateForEvents(withStart: from, end: to, calendars: calendars)
            return store.events(matching: predicate)
                .compactMap { self.externalEvent(from: $0) }
                .sorted { $0.start < $1.start }
        }
    }

    private func fetchReminders(from: Date, to: Date) async throws -> [ExternalEvent] {
        let calendars: [EKCalendar] = await withCheckedContinuation { cont in
            queue.async { cont.resume(returning: self.store.calendars(for: .reminder)) }
        }
        guard !calendars.isEmpty else { return [] }

        let predicate = store.predicateForIncompleteReminders(
            withDueDateStarting: from, ending: to, calendars: calendars
        )
        let reminders: [EKReminder] = await withCheckedContinuation { (cont: CheckedContinuation<[EKReminder], Never>) in
            let resumed = Locked(false)
            store.fetchReminders(matching: predicate) { result in
                // Defesa: o callback do EventKit já foi visto disparando duas
                // vezes em casos de reset do store durante a consulta.
                guard resumed.exchange(true) == false else { return }
                cont.resume(returning: result ?? [])
            }
        }
        return reminders
            .compactMap { externalEvent(from: $0) }
            .sorted { $0.start < $1.start }
    }

    // MARK: - Conversão para ExternalEvent

    private func externalEvent(from event: EKEvent) -> ExternalEvent? {
        guard let start = event.startDate else { return nil }
        let id = event.eventIdentifier ?? event.calendarItemIdentifier
        return ExternalEvent(
            id: id,
            provider: .appleCalendar,
            title: event.title ?? "(sem título)",
            start: start,
            end: event.endDate,
            isAllDay: event.isAllDay,
            location: event.location?.isEmpty == false ? event.location : nil,
            calendarName: event.calendar?.title,
            url: "ical://ekevent/\(id)"
        )
    }

    private func externalEvent(from reminder: EKReminder) -> ExternalEvent? {
        let calendar = Calendar.current
        guard let comps = reminder.dueDateComponents,
              let start = calendar.date(from: normalized(comps)) else { return nil }
        let id = reminder.calendarItemIdentifier
        // Lembrete só com dia (sem hora) é tratado como item de dia inteiro.
        let allDay = comps.hour == nil && comps.minute == nil
        return ExternalEvent(
            id: id,
            provider: .appleReminders,
            title: reminder.title ?? "(sem título)",
            start: start,
            end: nil,
            isAllDay: allDay,
            location: reminder.location?.isEmpty == false ? reminder.location : nil,
            calendarName: reminder.calendar?.title,
            url: "ical://ekevent/\(id)"
        )
    }

    /// `dueDateComponents` costuma vir sem calendário/fuso; sem isso
    /// `Calendar.date(from:)` pode devolver nil ou uma data errada.
    private func normalized(_ comps: DateComponents) -> DateComponents {
        var c = comps
        if c.calendar == nil { c.calendar = Calendar.current }
        if c.timeZone == nil { c.timeZone = TimeZone.current }
        return c
    }

    // MARK: - Mapeamento Note → EventKit

    private func apply(_ note: Note, to event: EKEvent) {
        let s = settings()
        event.title = displayTitle(for: note)
        event.notes = composedNotes(for: note)
        event.location = note.location?.isEmpty == false ? note.location : nil
        event.isAllDay = note.isAllDay

        let calendar = Calendar.current
        let start = note.dueDate ?? Date()
        if note.isAllDay {
            let dayStart = calendar.startOfDay(for: start)
            event.startDate = dayStart
            // EventKit trata o fim de um evento de dia inteiro como inclusivo.
            event.endDate = calendar.startOfDay(for: note.endDate ?? start)
        } else {
            event.startDate = start
            let fallbackMinutes = max(5, s.defaultEventDurationMinutes)
            let end = note.endDate ?? start.addingTimeInterval(TimeInterval(fallbackMinutes * 60))
            // O Calendário rejeita fim <= início.
            event.endDate = end > start ? end : start.addingTimeInterval(TimeInterval(fallbackMinutes * 60))
        }

        // Substituição total: recalcular a partir da nota é a única forma de
        // refletir remoção de alarmes feita na UI do app.
        for alarm in event.alarms ?? [] { event.removeAlarm(alarm) }
        for minutes in normalizedAlarmMinutes(note) {
            event.addAlarm(EKAlarm(relativeOffset: -TimeInterval(minutes * 60)))
        }

        for rule in event.recurrenceRules ?? [] { event.removeRecurrenceRule(rule) }
        if let spec = note.recurrence, let rule = Self.recurrenceRule(from: spec) {
            event.addRecurrenceRule(rule)
        }
    }

    private func apply(_ note: Note, to reminder: EKReminder) {
        reminder.title = displayTitle(for: note)
        reminder.notes = composedNotes(for: note)
        reminder.priority = note.priority.ekPriority
        reminder.location = note.location?.isEmpty == false ? note.location : nil

        let calendar = Calendar.current
        if let due = note.dueDate {
            let fields: Set<Calendar.Component> = note.isAllDay
                ? [.year, .month, .day]
                : [.year, .month, .day, .hour, .minute]
            let comps = calendar.dateComponents(fields, from: due)
            reminder.dueDateComponents = comps
            // Recorrência em EKReminder exige data de início definida.
            reminder.startDateComponents = note.recurrence != nil ? comps : nil
        } else {
            reminder.dueDateComponents = nil
            reminder.startDateComponents = nil
        }

        for alarm in reminder.alarms ?? [] { reminder.removeAlarm(alarm) }
        if let due = note.dueDate {
            // Lembretes ignoram offsets relativos com a confiabilidade dos
            // eventos; alarme absoluto calculado a partir da data é exato.
            for minutes in normalizedAlarmMinutes(note) {
                let fireDate = due.addingTimeInterval(-TimeInterval(minutes * 60))
                reminder.addAlarm(EKAlarm(absoluteDate: fireDate))
            }
        }

        for rule in reminder.recurrenceRules ?? [] { reminder.removeRecurrenceRule(rule) }
        if note.dueDate != nil, let spec = note.recurrence, let rule = Self.recurrenceRule(from: spec) {
            reminder.addRecurrenceRule(rule)
        }

        // `isCompleted = true` já preenche completionDate automaticamente.
        let shouldComplete = (note.status == .done)
        if reminder.isCompleted != shouldComplete { reminder.isCompleted = shouldComplete }
    }

    /// Ordena, remove duplicatas e descarta valores negativos (alarme depois da
    /// hora não é representável como "minutos antes").
    private func normalizedAlarmMinutes(_ note: Note) -> [Int] {
        Array(Set(note.alarmsMinutesBefore.filter { $0 >= 0 })).sorted()
    }

    private func displayTitle(for note: Note) -> String {
        let t = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let fromTranscript = note.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fromTranscript.isEmpty { return String(fromTranscript.prefix(80)) }
        return "Super Notes"
    }

    /// Corpo do item externo: detalhes + contexto útil + assinatura. A
    /// transcrição só entra quando acrescenta informação — repetir o título
    /// dentro das notas polui o Calendário sem ajudar ninguém.
    private func composedNotes(for note: Note) -> String {
        var parts: [String] = []

        let body = note.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { parts.append(body) }

        if !note.checklist.isEmpty {
            let lines = note.checklist.map { "\($0.done ? "☑" : "☐") \($0.text)" }
            parts.append(lines.joined(separator: "\n"))
        }

        if !note.people.isEmpty {
            parts.append("Pessoas: " + note.people.joined(separator: ", "))
        }
        if !note.tags.isEmpty {
            parts.append("Tags: " + note.tags.map { "#\($0)" }.joined(separator: " "))
        }

        let transcript = note.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if isTranscriptUseful(transcript, note: note, body: body) {
            parts.append("Transcrição:\n\(transcript)")
        }

        parts.append("— criado por Super Notes")
        return parts.joined(separator: "\n\n")
    }

    private func isTranscriptUseful(_ transcript: String, note: Note, body: String) -> Bool {
        guard !transcript.isEmpty else { return false }
        let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if transcript.compare(title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame { return false }
        if !body.isEmpty, body.range(of: transcript, options: [.caseInsensitive, .diacriticInsensitive]) != nil { return false }
        // Frases muito curtas já foram capturadas pelo título.
        return transcript.count > max(title.count, 24)
    }

    // MARK: - Recorrência

    /// Converte `RecurrenceSpec` em `EKRecurrenceRule`.
    ///
    /// EventKit lança exceção Objective-C (não capturável em Swift) quando se
    /// combinam componentes inválidos para a frequência — por isso cada campo é
    /// aplicado só onde a Apple documenta que ele vale.
    static func recurrenceRule(from spec: RecurrenceSpec) -> EKRecurrenceRule? {
        let interval = max(1, spec.interval)

        let weekdays: [EKRecurrenceDayOfWeek] = spec.weekdays
            .filter { (1...7).contains($0) }
            .compactMap { EKWeekday(rawValue: $0) }
            .map { EKRecurrenceDayOfWeek($0) }

        var frequency: EKRecurrenceFrequency = .weekly
        var daysOfTheWeek: [EKRecurrenceDayOfWeek]?
        var daysOfTheMonth: [NSNumber]?
        var monthsOfTheYear: [NSNumber]?

        switch spec.frequency {
        case .daily:
            frequency = .daily
        case .weekly:
            frequency = .weekly
            daysOfTheWeek = weekdays.isEmpty ? nil : weekdays
        case .monthly:
            frequency = .monthly
            // daysOfTheMonth e daysOfTheWeek são mutuamente exclusivos no mensal.
            if let d = spec.dayOfMonth, (1...31).contains(d) {
                daysOfTheMonth = [NSNumber(value: d)]
            } else if !weekdays.isEmpty {
                daysOfTheWeek = weekdays
            }
        case .yearly:
            frequency = .yearly
            if let m = spec.monthOfYear, (1...12).contains(m) {
                monthsOfTheYear = [NSNumber(value: m)]
            }
        }

        var end: EKRecurrenceEnd?
        if let count = spec.count, count > 0 {
            end = EKRecurrenceEnd(occurrenceCount: count)
        } else if let until = spec.untilDate, let date = parseISODay(until) {
            end = EKRecurrenceEnd(end: date)
        }

        return EKRecurrenceRule(
            recurrenceWith: frequency,
            interval: interval,
            daysOfTheWeek: daysOfTheWeek,
            daysOfTheMonth: daysOfTheMonth,
            monthsOfTheYear: monthsOfTheYear,
            weeksOfTheYear: nil,
            daysOfTheYear: nil,
            setPositions: nil,
            end: end
        )
    }

    /// "YYYY-MM-DD" → fim daquele dia no fuso local (a recorrência inclui o dia).
    private static func parseISODay(_ raw: String) -> Date? {
        let pieces = raw.split(separator: "-")
        guard pieces.count == 3,
              let y = Int(pieces[0]), let m = Int(pieces[1]), let d = Int(pieces[2]),
              (1...12).contains(m), (1...31).contains(d) else { return nil }
        var comps = DateComponents()
        comps.year = y; comps.month = m; comps.day = d
        comps.hour = 23; comps.minute = 59; comps.second = 59
        return Calendar.current.date(from: comps)
    }

    // MARK: - Helpers privados

    private func authorizationStateSync() -> TargetAuthState { Self.authState(for: entityType) }

    private func makeRef(identifier: String, note: Note) -> ExternalRef {
        ExternalRef(
            provider: provider,
            identifier: identifier,
            url: "ical://ekevent/\(identifier)",
            syncedAt: Date(),
            contentHash: note.syncHash
        )
    }

    private func saveEvent(_ event: EKEvent) throws {
        do {
            try store.save(event, span: .futureEvents, commit: true)
        } catch {
            Log.error(error, context: "salvando evento", category: "eventkit")
            throw AppError.providerFailed(provider, error.localizedDescription)
        }
    }

    private func saveReminder(_ reminder: EKReminder) throws {
        do {
            try store.save(reminder, commit: true)
        } catch {
            Log.error(error, context: "salvando lembrete", category: "eventkit")
            throw AppError.providerFailed(provider, error.localizedDescription)
        }
    }

    // MARK: - Listagens para a tela de Ajustes

    /// Calendários graváveis. Calendários assinados/feriados são filtrados
    /// porque criar neles falha silenciosamente do ponto de vista do usuário.
    static func availableCalendars() -> [(id: String, title: String, source: String)] {
        list(for: .event)
    }

    static func availableReminderLists() -> [(id: String, title: String, source: String)] {
        list(for: .reminder)
    }

    private static func list(for entity: EKEntityType) -> [(id: String, title: String, source: String)] {
        guard authState(for: entity).isUsable else { return [] }
        let store = EKEventStore()
        return store.calendars(for: entity)
            .filter { $0.allowsContentModifications }
            .map { (id: $0.calendarIdentifier, title: $0.title, source: $0.source?.title ?? "") }
            .sorted { lhs, rhs in
                lhs.source == rhs.source
                    ? lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                    : lhs.source.localizedCaseInsensitiveCompare(rhs.source) == .orderedAscending
            }
    }
}
