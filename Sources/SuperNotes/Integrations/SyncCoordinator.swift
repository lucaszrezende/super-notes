import Foundation
import Combine

/// Orquestra a publicação das notas nos destinos externos.
///
/// Princípio central: um destino quebrado (Google fora do ar, calendário sem
/// permissão, webhook 500) NUNCA pode impedir os outros nem perder a nota.
/// Por isso cada provedor roda numa task própria, o erro é isolado, vira toast +
/// log, e a nota fica sem `ExternalRef` daquele provedor — o que faz o
/// `syncAllPending` tentar de novo mais tarde.
@MainActor
final class SyncCoordinator: ObservableObject {

    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var lastSync: Date?
    @Published private(set) var targetStates: [ProviderID: TargetAuthState] = [:]

    var onToast: ((Toast) -> Void)?

    private let settings: SettingsStore
    private let store: NoteStore

    /// Destinos são criados sob demanda e reaproveitados: EventKit e Google
    /// guardam estado caro (EKEventStore, tokens OAuth).
    private var targets: [ProviderID: ReminderTarget] = [:]

    /// Cópia thread-safe dos ajustes. Os destinos rodam fora da main thread e
    /// recebem closures `() -> Settings`; ler o `SettingsStore` (@MainActor)
    /// direto de lá seria corrida de dados.
    private let settingsSnapshot: Locked<Settings>

    private var cancellables = Set<AnyCancellable>()
    /// Contador de operações em voo para o `isSyncing` não piscar com pushes paralelos.
    private var activeOperations = 0

    init(settings: SettingsStore, store: NoteStore) {
        self.settings = settings
        self.store = store
        self.settingsSnapshot = Locked(settings.settings)

        settings.$settings
            .sink { [weak self] newValue in
                self?.settingsSnapshot.set(newValue)
            }
            .store(in: &cancellables)

        // Mudanças de configuração de um provedor invalidam a instância cacheada
        // (ex.: trocar o Client ID do Google exige refazer o OAuth).
        settings.$settings
            .map { Self.configurationKey(for: $0) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.invalidateTargets() }
            .store(in: &cancellables)
    }

    /// Assinatura das configurações que afetam a construção dos destinos.
    private static func configurationKey(for s: Settings) -> String {
        [
            s.googleClientID, s.googleCalendarID, s.icsExportDirectory,
            s.webhookURL, String(s.webhookIncludeTranscript),
            s.appleCalendarIdentifier, s.appleRemindersListIdentifier
        ].joined(separator: "|")
    }

    private func invalidateTargets() {
        targets.removeAll()
        Log.debug("destinos de sync invalidados por mudança de configuração", category: "sync")
    }

    // MARK: - Destinos

    func target(for provider: ProviderID) -> ReminderTarget? {
        if let existing = targets[provider] { return existing }

        let snapshot = settingsSnapshot
        let created: ReminderTarget
        switch provider {
        case .appleCalendar:
            created = EventKitTarget(mode: .appleCalendar, settings: { snapshot.get() })
        case .appleReminders:
            created = EventKitTarget(mode: .appleReminders, settings: { snapshot.get() })
        case .googleCalendar:
            created = GoogleCalendarTarget(
                clientID: { snapshot.get().googleClientID },
                calendarID: {
                    let id = snapshot.get().googleCalendarID.trimmingCharacters(in: .whitespaces)
                    return id.isEmpty ? "primary" : id
                }
            )
        case .ics:
            created = ICSTarget(directory: {
                let raw = snapshot.get().icsExportDirectory.trimmingCharacters(in: .whitespaces)
                // Sem pasta escolhida, cai na pasta de exportações do app.
                return raw.isEmpty ? Paths.exports : URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
            })
        case .webhook:
            created = WebhookTarget(
                url: { snapshot.get().webhookURL },
                includeTranscript: { snapshot.get().webhookIncludeTranscript }
            )
        }
        targets[provider] = created
        return created
    }

    // MARK: - Estados de autorização

    func refreshStates() async {
        let enabled = settings.settings.enabledProviders
        var pairs: [(ProviderID, ReminderTarget)] = []
        for provider in ProviderID.allCases where enabled.contains(provider) {
            if let t = target(for: provider) { pairs.append((provider, t)) }
        }

        let results = await withTaskGroup(of: (ProviderID, TargetAuthState).self) { group -> [(ProviderID, TargetAuthState)] in
            for (provider, t) in pairs {
                group.addTask { (provider, await t.authorizationState()) }
            }
            var acc: [(ProviderID, TargetAuthState)] = []
            for await item in group { acc.append(item) }
            return acc
        }

        var states: [ProviderID: TargetAuthState] = [:]
        // Provedores desligados aparecem explicitamente como não configurados.
        for provider in ProviderID.allCases { states[provider] = .notConfigured }
        for (provider, state) in results { states[provider] = state }
        targetStates = states
    }

    func requestAuthorization(for provider: ProviderID) async -> Bool {
        guard let t = target(for: provider) else { return false }
        do {
            try await t.requestAuthorization()
            let state = await t.authorizationState()
            targetStates[provider] = state
            if !state.isUsable {
                onToast?(.warning(provider.displayName, state.displayName))
            }
            return state.isUsable
        } catch {
            let state = await t.authorizationState()
            targetStates[provider] = state
            report(error, provider: provider, action: "autorizar")
            return false
        }
    }

    // MARK: - Publicação

    /// Provedores que devem receber esta nota agora.
    ///
    /// Regras: agendas só aceitam item com data; Lembretes aceita tarefa/lista
    /// mesmo sem data; webhook é um coletor genérico e recebe tudo.
    private func applicableProviders(for note: Note) -> [ProviderID] {
        guard note.status != .cancelled && note.status != .archived else { return [] }
        let enabled = settings.settings.enabledProviders
        return ProviderID.allCases.filter { provider in
            guard enabled.contains(provider) else { return false }
            switch provider {
            case .appleCalendar, .googleCalendar, .ics:
                return note.dueDate != nil
            case .appleReminders:
                if note.dueDate != nil { return true }
                return note.kind == .task || note.kind == .reminder || note.kind == .list
            case .webhook:
                return true
            }
        }
    }

    @discardableResult
    func push(_ note: Note) async -> [ProviderID] {
        await dispatch(note, providers: applicableProviders(for: note), forceUpdate: false)
    }

    func updateEverywhere(_ note: Note) async {
        // Provedores que já têm ref precisam de update mesmo que a nota tenha
        // deixado de ser "aplicável" (ex.: usuário removeu a data) — assim o
        // item externo não fica órfão desatualizado.
        var providers = applicableProviders(for: note)
        for ref in note.externalRefs where !providers.contains(ref.provider) {
            providers.append(ref.provider)
        }
        _ = await dispatch(note, providers: providers, forceUpdate: true)
    }

    func deleteEverywhere(_ note: Note) async {
        let refs = note.externalRefs
        guard !refs.isEmpty else { return }
        beginOperation()
        defer { endOperation() }

        var pairs: [(ExternalRef, ReminderTarget)] = []
        for ref in refs {
            if let t = target(for: ref.provider) { pairs.append((ref, t)) }
        }

        let failures = await withTaskGroup(of: (ProviderID, String?).self) { group -> [(ProviderID, String)] in
            for (ref, t) in pairs {
                group.addTask {
                    do {
                        try await t.delete(ref: ref)
                        return (ref.provider, nil)
                    } catch {
                        return (ref.provider, syncErrorMessage(error))
                    }
                }
            }
            var acc: [(ProviderID, String)] = []
            for await (provider, message) in group {
                if let message { acc.append((provider, message)) }
            }
            return acc
        }

        for (provider, message) in failures {
            Log.error("falha ao apagar em \(provider.rawValue): \(message)", category: "sync")
            onToast?(.warning("Não foi possível remover de \(provider.displayName)", message))
        }

        // A nota local perde as refs de quem apagou com sucesso.
        if var current = store.note(id: note.id) {
            let failed = Set(failures.map { $0.0 })
            current.externalRefs = current.externalRefs.filter { failed.contains($0.provider) }
            store.update(current)
        }
        lastSync = Date()
    }

    /// Núcleo compartilhado por push/update: cria ou atualiza em paralelo e grava
    /// as referências de volta na nota.
    @discardableResult
    private func dispatch(_ note: Note, providers: [ProviderID], forceUpdate: Bool) async -> [ProviderID] {
        guard !providers.isEmpty else { return [] }
        beginOperation()
        defer { endOperation() }

        var jobs: [(ProviderID, ReminderTarget, ExternalRef?)] = []
        for provider in providers {
            guard let t = target(for: provider) else { continue }
            jobs.append((provider, t, note.ref(for: provider)))
        }
        guard !jobs.isEmpty else { return [] }

        let outcomes = await withTaskGroup(of: PushOutcome.self) { group -> [PushOutcome] in
            for (provider, t, existing) in jobs {
                group.addTask {
                    do {
                        let ref: ExternalRef
                        if let existing, forceUpdate || existing.contentHash != note.syncHash {
                            ref = try await t.update(note, ref: existing)
                        } else if let existing {
                            ref = existing   // já sincronizado e sem mudanças
                        } else {
                            ref = try await t.create(note)
                        }
                        return PushOutcome(provider: provider, ref: ref, errorMessage: nil)
                    } catch {
                        return PushOutcome(provider: provider, ref: nil, errorMessage: syncErrorMessage(error))
                    }
                }
            }
            var acc: [PushOutcome] = []
            for await item in group { acc.append(item) }
            return acc
        }

        // Relê do store para não sobrescrever edições feitas enquanto a rede rodava.
        var current = store.note(id: note.id) ?? note
        var accepted: [ProviderID] = []
        var changed = false
        for outcome in outcomes {
            if let ref = outcome.ref {
                var stamped = ref
                stamped.syncedAt = Date()
                // O hash é a "marca d'água" do que foi enviado — o retry usa isso.
                if stamped.contentHash == nil { stamped.contentHash = note.syncHash }
                current.setRef(stamped)
                accepted.append(outcome.provider)
                changed = true
            } else if let message = outcome.errorMessage {
                Log.error("falha ao sincronizar com \(outcome.provider.rawValue): \(message)", category: "sync")
                onToast?(.warning("\(outcome.provider.displayName) não recebeu a nota", message))
            }
        }
        if changed { store.update(current) }
        lastSync = Date()
        return accepted.sorted { $0.rawValue < $1.rawValue }
    }

    // MARK: - Leitura

    func upcoming(from: Date, to: Date) async -> [ExternalEvent] {
        let enabled = settings.settings.enabledProviders
        var pairs: [(ProviderID, ReminderTarget)] = []
        for provider in ProviderID.allCases where enabled.contains(provider) {
            guard let t = target(for: provider) else { continue }
            // Só consulta quem está de fato autorizado — evita prompts e erros ruidosos.
            let state: TargetAuthState
            if let cached = targetStates[provider] {
                state = cached
            } else {
                state = await t.authorizationState()
            }
            targetStates[provider] = state
            if state.isUsable { pairs.append((provider, t)) }
        }
        guard !pairs.isEmpty else { return [] }

        let collected = await withTaskGroup(of: [ExternalEvent].self) { group -> [ExternalEvent] in
            for (provider, t) in pairs {
                group.addTask {
                    do {
                        return try await t.fetchUpcoming(from: from, to: to)
                    } catch {
                        Log.error("falha ao ler eventos de \(provider.rawValue): \(syncErrorMessage(error))",
                                  category: "sync")
                        return []
                    }
                }
            }
            var acc: [ExternalEvent] = []
            for await items in group { acc.append(contentsOf: items) }
            return acc
        }

        return Self.deduplicate(collected)
    }

    /// O mesmo compromisso costuma aparecer no Apple Calendar e no Google (conta
    /// espelhada). Deduplica por título + minuto de início, mantendo a fonte de
    /// maior prioridade.
    static func deduplicate(_ events: [ExternalEvent]) -> [ExternalEvent] {
        func priority(_ p: ProviderID) -> Int {
            switch p {
            case .appleCalendar: return 0
            case .googleCalendar: return 1
            case .appleReminders: return 2
            case .ics: return 3
            case .webhook: return 4
            }
        }
        let ordered = events.sorted { a, b in
            if a.start != b.start { return a.start < b.start }
            return priority(a.provider) < priority(b.provider)
        }
        var seen = Set<String>()
        var result: [ExternalEvent] = []
        for event in ordered {
            let title = event.title
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pt_BR"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let minute = Int(event.start.timeIntervalSince1970 / 60)
            let key = "\(title)|\(minute)"
            if seen.insert(key).inserted { result.append(event) }
        }
        return result
    }

    // MARK: - Retry

    /// Varre as notas abertas e reenvia o que ficou para trás: sem ref num
    /// provedor habilitado, ou com `contentHash` diferente do conteúdo atual.
    func syncAllPending() async {
        beginOperation()
        defer { endOperation() }

        let candidates = store.notes.filter { $0.status == .open }
        var resent = 0
        var failed = 0

        for note in candidates {
            let providers = applicableProviders(for: note).filter { provider in
                guard let ref = note.ref(for: provider) else { return true }   // nunca enviado
                return ref.contentHash != note.syncHash                        // mudou desde o envio
            }
            guard !providers.isEmpty else { continue }
            let accepted = await dispatch(note, providers: providers, forceUpdate: false)
            resent += accepted.count
            failed += providers.count - accepted.count
            if Task.isCancelled { break }
        }

        lastSync = Date()
        if resent > 0 || failed > 0 {
            Log.info("sync pendente: \(resent) enviados, \(failed) falharam", category: "sync")
        }
        if failed > 0 {
            onToast?(.warning("Sincronização parcial", "\(failed) item(ns) não puderam ser enviados agora."))
        } else if resent > 0 {
            onToast?(.success("Sincronizado", "\(resent) item(ns) atualizados nos calendários."))
        }
    }

    // MARK: - Helpers

    private func beginOperation() {
        activeOperations += 1
        isSyncing = true
    }

    private func endOperation() {
        activeOperations = max(0, activeOperations - 1)
        isSyncing = activeOperations > 0
    }

    private func report(_ error: Error, provider: ProviderID, action: String) {
        let message = syncErrorMessage(error)
        Log.error("falha ao \(action) \(provider.rawValue): \(message)", category: "sync")
        onToast?(.error(provider.displayName, message))
    }

}

/// Resultado isolado de um provedor — `Sendable` para atravessar o TaskGroup.
private struct PushOutcome: Sendable {
    let provider: ProviderID
    let ref: ExternalRef?
    let errorMessage: String?
}

/// Mensagem legível de qualquer erro de provedor. Fora da classe de propósito:
/// é chamada de dentro das tasks paralelas, que não rodam na main actor.
private func syncErrorMessage(_ error: Error) -> String {
    if let appError = error as? AppError { return appError.errorDescription ?? "\(appError)" }
    return error.localizedDescription
}
