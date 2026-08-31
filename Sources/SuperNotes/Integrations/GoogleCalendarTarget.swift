import Foundation
import Network
import CryptoKit
import Security
import AppKit

/// Destino Google Calendar.
///
/// Autenticação: OAuth 2.0 com PKCE e redirecionamento para loopback
/// (`http://127.0.0.1:<porta>`), que é o fluxo recomendado pelo Google para apps
/// desktop — não exige client secret, então nada sensível fica no binário.
/// O `refresh_token` mora no Keychain; o `access_token` fica só em memória.
final class GoogleCalendarTarget: ReminderTarget, @unchecked Sendable {

    // MARK: - Constantes

    private enum K {
        static let refreshTokenKey = "google.refresh_token"
        static let emailDefaultsKey = "supernotes.google.email"
        static let authEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
        static let tokenEndpoint = "https://oauth2.googleapis.com/token"
        static let revokeEndpoint = "https://oauth2.googleapis.com/revoke"
        static let userInfoEndpoint = "https://www.googleapis.com/oauth2/v3/userinfo"
        static let calendarBase = "https://www.googleapis.com/calendar/v3"
        static let scopes = "https://www.googleapis.com/auth/calendar https://www.googleapis.com/auth/userinfo.email"
        static let callbackTimeout: TimeInterval = 180   // 3 minutos
        static let refreshMargin: TimeInterval = 60      // renova faltando 1 min
        static let maxOverrides = 5
        static let maxRetries = 3
    }

    /// Sentinela interna: o item sumiu do lado do Google (404/410).
    private struct RemoteMissing: Error {}

    /// Estado do token de acesso + tarefa de renovação em voo (coalescing).
    private struct TokenState {
        var accessToken: String?
        var expiresAt: Date?
        var refreshTask: Task<String, Error>?
    }

    // MARK: - Dependências

    private let clientIDProvider: () -> String
    private let calendarIDProvider: () -> String
    private let session: URLSession
    private let tokens = Locked(TokenState())
    private let authorizing = Locked(false)

    init(clientID: @escaping () -> String, calendarID: @escaping () -> String) {
        self.clientIDProvider = clientID
        self.calendarIDProvider = calendarID
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    // MARK: - ReminderTarget

    var provider: ProviderID { .googleCalendar }
    var displayName: String { "Google Calendar" }

    /// E-mail da conta conectada, cacheado para a tela de Ajustes não precisar
    /// bater na rede a cada render.
    var connectedEmail: String? {
        UserDefaults.standard.string(forKey: K.emailDefaultsKey)
    }

    func authorizationState() async -> TargetAuthState {
        guard !clientID().isEmpty else { return .notConfigured }
        return Keychain.get(K.refreshTokenKey) == nil ? .notDetermined : .authorized
    }

    func requestAuthorization() async throws {
        let client = clientID()
        guard !client.isEmpty else { throw AppError.providerNotConfigured(.googleCalendar) }

        // Um fluxo por vez: dois navegadores abertos gerariam dois `state` e
        // um deles sempre falharia a verificação CSRF.
        guard authorizing.exchange(true) == false else {
            throw AppError.oauthFailed("Já existe uma conexão do Google em andamento.")
        }
        defer { authorizing.set(false) }

        let verifier = Self.randomBase64URL(byteCount: 48)   // 48 bytes → 64 chars base64url
        let challenge = Self.s256Challenge(for: verifier)
        let expectedState = Self.randomBase64URL(byteCount: 24)

        let server = LoopbackServer()
        defer { server.stop() }
        let port = try await server.start()
        let redirectURI = "http://127.0.0.1:\(port)"

        guard var comps = URLComponents(string: K.authEndpoint) else {
            throw AppError.oauthFailed("URL de autorização inválida.")
        }
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: client),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: K.scopes),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: expectedState),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent")
        ]
        guard let authURL = comps.url else {
            throw AppError.oauthFailed("Não foi possível montar a URL de autorização.")
        }

        let opened = await MainActor.run { NSWorkspace.shared.open(authURL) }
        guard opened else {
            throw AppError.oauthFailed("Não foi possível abrir o navegador para autorizar.")
        }
        Log.info("OAuth Google iniciado na porta \(port)", category: "google")

        let callback = try await server.waitForCallback(timeout: K.callbackTimeout)

        if let err = callback.error {
            throw AppError.oauthFailed(Self.humanOAuthError(err))
        }
        // Verificação de CSRF: o state que voltou tem que ser exatamente o que enviamos.
        guard let returnedState = callback.state, returnedState == expectedState else {
            throw AppError.oauthFailed("Verificação de segurança falhou (state inválido). Tente conectar de novo.")
        }
        guard let code = callback.code, !code.isEmpty else {
            throw AppError.oauthFailed("O Google não devolveu o código de autorização.")
        }

        try await exchangeCode(code, verifier: verifier, redirectURI: redirectURI, clientID: client)
        await refreshConnectedEmail()
        Log.info("Conta Google conectada: \(connectedEmail ?? "(e-mail desconhecido)")", category: "google")
    }

    func create(_ note: Note) async throws -> ExternalRef {
        guard let body = try eventBody(for: note) else {
            throw AppError.providerFailed(.googleCalendar,
                "A nota “\(note.title)” não tem data — o Google Calendar exige início e fim.")
        }
        guard let url = calendarURL(path: "events") else {
            throw AppError.providerFailed(.googleCalendar, "ID de agenda inválido.")
        }
        let data = try await send(method: "POST", url: url, body: body)
        return try ref(from: data, note: note)
    }

    func update(_ note: Note, ref existing: ExternalRef) async throws -> ExternalRef {
        guard let body = try eventBody(for: note) else {
            throw AppError.providerFailed(.googleCalendar,
                "A nota “\(note.title)” não tem data — o Google Calendar exige início e fim.")
        }
        guard let url = calendarURL(path: "events/\(existing.identifier)") else {
            throw AppError.providerFailed(.googleCalendar, "ID de agenda inválido.")
        }
        do {
            let data = try await send(method: "PATCH", url: url, body: body)
            return try ref(from: data, note: note)
        } catch is RemoteMissing {
            // Usuário apagou o evento direto no Google: recria em vez de falhar.
            Log.warn("Evento \(existing.identifier) sumiu do Google; recriando.", category: "google")
            return try await create(note)
        }
    }

    func delete(ref existing: ExternalRef) async throws {
        guard let url = calendarURL(path: "events/\(existing.identifier)") else {
            throw AppError.providerFailed(.googleCalendar, "ID de agenda inválido.")
        }
        do {
            _ = try await send(method: "DELETE", url: url, body: nil)
        } catch is RemoteMissing {
            // Já não existe: o resultado desejado foi alcançado.
            Log.info("Evento \(existing.identifier) já não existia no Google.", category: "google")
        }
    }

    func fetchUpcoming(from: Date, to: Date) async throws -> [ExternalEvent] {
        var results: [ExternalEvent] = []
        var pageToken: String?
        var pages = 0

        repeat {
            var items: [URLQueryItem] = [
                URLQueryItem(name: "timeMin", value: Self.rfc3339.string(from: from)),
                URLQueryItem(name: "timeMax", value: Self.rfc3339.string(from: to)),
                URLQueryItem(name: "singleEvents", value: "true"),
                URLQueryItem(name: "orderBy", value: "startTime"),
                URLQueryItem(name: "maxResults", value: "250")
            ]
            if let pageToken { items.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            guard let url = calendarURL(path: "events", query: items) else {
                throw AppError.providerFailed(.googleCalendar, "ID de agenda inválido.")
            }
            let data = try await send(method: "GET", url: url, body: nil)
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw AppError.providerFailed(.googleCalendar, "Resposta inesperada ao listar eventos.")
            }
            let calendarName = json["summary"] as? String
            for raw in (json["items"] as? [[String: Any]] ?? []) {
                if let event = Self.externalEvent(from: raw, calendarName: calendarName) {
                    results.append(event)
                }
            }
            pageToken = json["nextPageToken"] as? String
            pages += 1
        } while pageToken != nil && pages < 5   // trava de segurança contra paginação infinita

        return results.sorted { $0.start < $1.start }
    }

    // MARK: - API pública extra

    func signOut() {
        let token = Keychain.get(K.refreshTokenKey)
        Keychain.delete(K.refreshTokenKey)
        UserDefaults.standard.removeObject(forKey: K.emailDefaultsKey)
        tokens.withLock { state in
            state.refreshTask?.cancel()
            state = TokenState()
        }
        // Revogação é best-effort e assíncrona: o usuário já está desconectado
        // localmente mesmo que a rede esteja fora.
        guard let token else { return }
        let session = self.session
        Task.detached {
            guard var comps = URLComponents(string: K.revokeEndpoint) else { return }
            comps.queryItems = [URLQueryItem(name: "token", value: token)]
            guard let url = comps.url else { return }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            do {
                let (_, response) = try await session.data(for: req)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                Log.info("Revogação do token Google respondeu \(code).", category: "google")
            } catch {
                Log.warn("Falha ao revogar o token Google: \(error.localizedDescription)", category: "google")
            }
        }
    }

    func listCalendars() async throws -> [(id: String, summary: String, primary: Bool)] {
        guard let url = URL(string: "\(K.calendarBase)/users/me/calendarList?maxResults=250&minAccessRole=writer") else {
            throw AppError.providerFailed(.googleCalendar, "URL de listagem inválida.")
        }
        let data = try await send(method: "GET", url: url, body: nil)
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = json["items"] as? [[String: Any]] else {
            throw AppError.providerFailed(.googleCalendar, "Resposta inesperada ao listar agendas.")
        }
        return items.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            let summary = (item["summaryOverride"] as? String)
                ?? (item["summary"] as? String)
                ?? id
            return (id: id, summary: summary, primary: (item["primary"] as? Bool) ?? false)
        }
        // Agenda principal primeiro; o resto em ordem alfabética.
        .sorted { a, b in
            if a.primary != b.primary { return a.primary }
            return a.summary.localizedCaseInsensitiveCompare(b.summary) == .orderedAscending
        }
    }

    /// Rebusca o e-mail da conta e atualiza o cache. Silencioso em caso de falha:
    /// o e-mail é cosmético e não deve derrubar a conexão.
    func refreshConnectedEmail() async {
        guard let url = URL(string: K.userInfoEndpoint) else { return }
        do {
            let data = try await send(method: "GET", url: url, body: nil)
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            if let email = json["email"] as? String, !email.isEmpty {
                UserDefaults.standard.set(email, forKey: K.emailDefaultsKey)
            }
        } catch {
            Log.warn("Não foi possível obter o e-mail da conta Google: \(error.localizedDescription)",
                     category: "google")
        }
    }

    // MARK: - Tokens

    private func clientID() -> String {
        clientIDProvider().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func calendarID() -> String {
        let raw = calendarIDProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "primary" : raw
    }

    /// Token válido, renovando quando faltar menos de `refreshMargin` para expirar.
    private func accessToken() async throws -> String {
        if let cached = tokens.withLock({ state -> String? in
            guard let token = state.accessToken, let exp = state.expiresAt,
                  exp.timeIntervalSinceNow > K.refreshMargin else { return nil }
            return token
        }) {
            return cached
        }
        return try await refreshAccessToken()
    }

    /// Renovação com coalescing: várias chamadas concorrentes compartilham
    /// uma única requisição ao endpoint de token.
    private func refreshAccessToken() async throws -> String {
        let task: Task<String, Error> = tokens.withLock { state in
            if let inFlight = state.refreshTask { return inFlight }
            let created = Task<String, Error> { [weak self] in
                guard let self else { throw AppError.cancelled }
                defer { self.tokens.withLock { $0.refreshTask = nil } }
                return try await self.performTokenRefresh()
            }
            state.refreshTask = created
            return created
        }
        return try await task.value
    }

    private func performTokenRefresh() async throws -> String {
        let client = clientID()
        guard !client.isEmpty else { throw AppError.providerNotConfigured(.googleCalendar) }
        guard let refresh = Keychain.get(K.refreshTokenKey) else {
            throw AppError.oauthFailed("Conta Google não conectada. Abra Ajustes → Integrações e conecte.")
        }
        let form = [
            "client_id": client,
            "refresh_token": refresh,
            "grant_type": "refresh_token"
        ]
        let json = try await postForm(K.tokenEndpoint, fields: form)

        guard let access = json["access_token"] as? String, !access.isEmpty else {
            if let err = json["error"] as? String, err == "invalid_grant" {
                // Refresh token revogado/expirado: limpa para a UI pedir reconexão.
                Keychain.delete(K.refreshTokenKey)
                UserDefaults.standard.removeObject(forKey: K.emailDefaultsKey)
                throw AppError.oauthFailed("A autorização do Google expirou. Conecte a conta novamente.")
            }
            throw AppError.oauthFailed("O Google não devolveu um token de acesso.")
        }
        let lifetime = (json["expires_in"] as? Double) ?? 3600
        tokens.withLock { state in
            state.accessToken = access
            state.expiresAt = Date().addingTimeInterval(lifetime)
        }
        // O Google pode rotacionar o refresh token; se vier um novo, guarde-o.
        if let newRefresh = json["refresh_token"] as? String, !newRefresh.isEmpty, newRefresh != refresh {
            try? Keychain.set(newRefresh, for: K.refreshTokenKey)
        }
        return access
    }

    private func exchangeCode(_ code: String, verifier: String, redirectURI: String, clientID: String) async throws {
        let form = [
            "client_id": clientID,
            "code": code,
            "code_verifier": verifier,
            "grant_type": "authorization_code",
            "redirect_uri": redirectURI
        ]
        let json = try await postForm(K.tokenEndpoint, fields: form)

        guard let access = json["access_token"] as? String, !access.isEmpty else {
            let detail = (json["error_description"] as? String) ?? (json["error"] as? String) ?? "resposta sem token"
            throw AppError.oauthFailed("Troca do código falhou: \(detail)")
        }
        guard let refresh = json["refresh_token"] as? String, !refresh.isEmpty else {
            // Sem refresh token não há uso offline; acontece quando o usuário já
            // autorizou antes e o `prompt=consent` foi ignorado por algum motivo.
            throw AppError.oauthFailed("O Google não devolveu um token de renovação. Remova o acesso do Super Notes em myaccount.google.com/permissions e conecte de novo.")
        }
        try Keychain.set(refresh, for: K.refreshTokenKey)
        let lifetime = (json["expires_in"] as? Double) ?? 3600
        tokens.withLock { state in
            state.accessToken = access
            state.expiresAt = Date().addingTimeInterval(lifetime)
        }
    }

    private func postForm(_ endpoint: String, fields: [String: String]) async throws -> [String: Any] {
        guard let url = URL(string: endpoint) else {
            throw AppError.oauthFailed("Endpoint inválido: \(endpoint)")
        }
        var comps = URLComponents()
        comps.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        let bodyString = comps.percentEncodedQuery ?? ""

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(bodyString.utf8)

        let data: Data
        do {
            let (d, _) = try await session.data(for: req)
            data = d
        } catch {
            throw AppError.networkFailed(error.localizedDescription)
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AppError.oauthFailed("Resposta inesperada do servidor de tokens do Google.")
        }
        return json
    }

    // MARK: - HTTP autenticado

    private func calendarURL(path: String, query: [URLQueryItem] = []) -> URL? {
        let encodedCal = calendarID()
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? calendarID()
        guard var comps = URLComponents(string: "\(K.calendarBase)/calendars/\(encodedCal)/\(path)") else {
            return nil
        }
        if !query.isEmpty { comps.queryItems = query }
        return comps.url
    }

    /// Envia a requisição tratando: 401 (renova e repete UMA vez),
    /// 403/429/5xx (backoff exponencial, 3 tentativas) e 404/410 (`RemoteMissing`).
    private func send(method: String, url: URL, body: [String: Any]?) async throws -> Data {
        var retriedAuth = false
        var attempt = 0

        while true {
            let token = try await accessToken()
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if let body {
                req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                do {
                    req.httpBody = try JSONSerialization.data(withJSONObject: body)
                } catch {
                    throw AppError.providerFailed(.googleCalendar, "Corpo do evento inválido: \(error.localizedDescription)")
                }
            }

            let data: Data
            let http: HTTPURLResponse
            do {
                let (d, response) = try await session.data(for: req)
                guard let h = response as? HTTPURLResponse else {
                    throw AppError.networkFailed("Resposta HTTP inválida do Google.")
                }
                data = d
                http = h
            } catch let error as AppError {
                throw error
            } catch {
                if (error as? URLError)?.code == .cancelled { throw AppError.cancelled }
                throw AppError.networkFailed(error.localizedDescription)
            }

            switch http.statusCode {
            case 200..<300:
                return data

            case 401:
                guard !retriedAuth else {
                    throw AppError.oauthFailed("O Google recusou o token. Reconecte a conta nos Ajustes.")
                }
                retriedAuth = true
                invalidateAccessToken()
                continue

            case 403, 429, 500, 502, 503, 504:
                attempt += 1
                guard attempt < K.maxRetries else {
                    throw AppError.providerFailed(.googleCalendar, Self.apiMessage(from: data, status: http.statusCode))
                }
                // Backoff exponencial: 1s, 2s. Respeita Retry-After quando o Google manda.
                let suggested = http.value(forHTTPHeaderField: "Retry-After").flatMap { Double($0) }
                let delay = min(suggested ?? pow(2.0, Double(attempt - 1)), 30)
                Log.warn("Google respondeu \(http.statusCode); nova tentativa em \(Int(delay))s.", category: "google")
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                if Task.isCancelled { throw AppError.cancelled }
                continue

            case 404, 410:
                throw RemoteMissing()

            default:
                throw AppError.providerFailed(.googleCalendar, Self.apiMessage(from: data, status: http.statusCode))
            }
        }
    }

    private func invalidateAccessToken() {
        tokens.withLock { state in
            state.accessToken = nil
            state.expiresAt = nil
        }
    }

    private static func apiMessage(from data: Data, status: Int) -> String {
        if let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let error = json["error"] as? [String: Any],
           let message = error["message"] as? String, !message.isEmpty {
            return "HTTP \(status) — \(message)"
        }
        if let text = String(data: data, encoding: .utf8), !text.isEmpty {
            return "HTTP \(status) — \(text.prefix(200))"
        }
        return "HTTP \(status)"
    }

    // MARK: - Mapeamento Note → evento do Google

    /// Devolve `nil` quando a nota não tem data (evento do Google exige start/end).
    private func eventBody(for note: Note) throws -> [String: Any]? {
        guard let start = note.dueDate else { return nil }
        var body: [String: Any] = [:]

        let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        body["summary"] = title.isEmpty ? "Super Notes" : title

        if let description = Self.description(for: note) { body["description"] = description }
        if let location = note.location?.trimmingCharacters(in: .whitespacesAndNewlines), !location.isEmpty {
            body["location"] = location
        }

        let timeZone = TimeZone.current.identifier
        if note.isAllDay {
            let calendar = Calendar.current
            let startDay = calendar.startOfDay(for: start)
            let lastDay = calendar.startOfDay(for: note.endDate ?? start)
            let inclusiveEnd = max(startDay, lastDay)
            // No Google, `end.date` de evento de dia inteiro é EXCLUSIVO.
            let endExclusive = calendar.date(byAdding: .day, value: 1, to: inclusiveEnd)
                ?? inclusiveEnd.addingTimeInterval(86_400)
            body["start"] = ["date": Self.dayFormatter.string(from: startDay)]
            body["end"] = ["date": Self.dayFormatter.string(from: endExclusive)]
        } else {
            var end = note.effectiveEnd ?? start.addingTimeInterval(1_800)
            if end <= start { end = start.addingTimeInterval(1_800) }
            body["start"] = ["dateTime": Self.rfc3339.string(from: start), "timeZone": timeZone]
            body["end"] = ["dateTime": Self.rfc3339.string(from: end), "timeZone": timeZone]
        }

        // Alarmes: o Google aceita no máximo 5 overrides e minutos entre 0 e 40320.
        let minutes = Array(Set(note.alarmsMinutesBefore.map { max(0, min($0, 40_320)) }))
            .sorted()
            .prefix(K.maxOverrides)
        if minutes.isEmpty {
            body["reminders"] = ["useDefault": true]
        } else {
            body["reminders"] = [
                "useDefault": false,
                "overrides": minutes.map { ["method": "popup", "minutes": $0] as [String: Any] }
            ]
        }

        // RRULE já vem pronto e no formato RFC 5545 que o Google espera.
        if let recurrence = note.recurrence {
            body["recurrence"] = [recurrence.rrule]
        }

        // Reconciliação: permite reencontrar o evento mesmo que a ExternalRef se perca.
        body["extendedProperties"] = [
            "private": [
                "superNotesID": note.id.uuidString,
                "superNotesHash": note.syncHash
            ]
        ]

        if note.status == .cancelled { body["status"] = "cancelled" }
        body["transparency"] = (note.kind == .event || note.kind == .meeting) ? "opaque" : "transparent"

        return body
    }

    /// Descrição textual. Pessoas entram como texto porque `note.people` guarda
    /// nomes, não e-mails — `attendees` do Google exigiria endereços válidos.
    private static func description(for note: Note) -> String? {
        var parts: [String] = []
        let body = note.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { parts.append(body) }
        if !note.checklist.isEmpty {
            parts.append(note.checklist.map { "\($0.done ? "☑︎" : "☐") \($0.text)" }.joined(separator: "\n"))
        }
        if !note.people.isEmpty { parts.append("Pessoas: " + note.people.joined(separator: ", ")) }
        if !note.tags.isEmpty { parts.append("Tags: " + note.tags.map { "#\($0)" }.joined(separator: " ")) }
        if note.priority != .normal && note.priority != .none {
            parts.append("Prioridade: \(Self.priorityLabel(note.priority))")
        }
        parts.append("— criado pelo Super Notes")
        let joined = parts.joined(separator: "\n\n")
        return joined.isEmpty ? nil : joined
    }

    private static func priorityLabel(_ priority: Priority) -> String {
        switch priority {
        case .none: return "nenhuma"
        case .low: return "baixa"
        case .normal: return "normal"
        case .high: return "alta"
        case .urgent: return "urgente"
        }
    }

    private func ref(from data: Data, note: Note) throws -> ExternalRef {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = json["id"] as? String, !id.isEmpty else {
            throw AppError.providerFailed(.googleCalendar, "O Google não devolveu o ID do evento.")
        }
        return ExternalRef(
            provider: .googleCalendar,
            identifier: id,
            url: json["htmlLink"] as? String,
            syncedAt: Date(),
            contentHash: note.syncHash
        )
    }

    private static func externalEvent(from raw: [String: Any], calendarName: String?) -> ExternalEvent? {
        guard let id = raw["id"] as? String else { return nil }
        if (raw["status"] as? String) == "cancelled" { return nil }

        let startNode = raw["start"] as? [String: Any] ?? [:]
        let endNode = raw["end"] as? [String: Any] ?? [:]

        let isAllDay = startNode["date"] is String
        guard let start = parseGoogleDate(startNode) else { return nil }
        var end = parseGoogleDate(endNode)
        if isAllDay, let e = end {
            // `end.date` é exclusivo: volta 1 segundo para representar o fim real.
            end = e.addingTimeInterval(-1)
        }

        return ExternalEvent(
            id: id,
            provider: .googleCalendar,
            title: (raw["summary"] as? String) ?? "(sem título)",
            start: start,
            end: end,
            isAllDay: isAllDay,
            location: raw["location"] as? String,
            calendarName: calendarName,
            url: raw["htmlLink"] as? String
        )
    }

    private static func parseGoogleDate(_ node: [String: Any]) -> Date? {
        if let dateTime = node["dateTime"] as? String {
            if let d = rfc3339Fractional.date(from: dateTime) { return d }
            return rfc3339.date(from: dateTime)
        }
        if let day = node["date"] as? String {
            // Dia inteiro: interpreta no fuso do evento quando informado, senão no local.
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            formatter.timeZone = (node["timeZone"] as? String).flatMap(TimeZone.init(identifier:)) ?? TimeZone.current
            return formatter.date(from: day)
        }
        return nil
    }

    // MARK: - Formatadores e utilidades

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone.current
        return f
    }()

    private static let rfc3339: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let rfc3339Fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Bytes aleatórios em base64url sem padding. 48 bytes → 64 caracteres,
    /// exatamente o tamanho de code_verifier exigido.
    private static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            // Degradação real: SystemRandomNumberGenerator também é criptográfico no Darwin.
            Log.warn("SecRandomCopyBytes falhou (\(status)); usando SystemRandomNumberGenerator.", category: "google")
            var generator = SystemRandomNumberGenerator()
            bytes = (0..<byteCount).map { _ in UInt8.random(in: 0...255, using: &generator) }
        }
        return base64URL(Data(bytes))
    }

    private static func s256Challenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func humanOAuthError(_ code: String) -> String {
        switch code {
        case "access_denied": return "Você recusou o acesso na tela do Google."
        case "invalid_client": return "Client ID inválido. Confira o valor colado nos Ajustes."
        case "invalid_scope": return "Escopos inválidos. Ative a Google Calendar API no projeto."
        case "admin_policy_enforced": return "A política da sua organização bloqueou o acesso."
        default: return "O Google recusou a autorização (\(code))."
        }
    }
}

// MARK: - Servidor loopback para o redirect do OAuth

/// Servidor HTTP mínimo em `127.0.0.1`, vivo apenas durante o fluxo OAuth.
/// Aceita UMA requisição GET com `?code=&state=`, responde uma página de sucesso
/// e encerra. Usa Network.framework para não depender de nada externo.
private final class LoopbackServer: @unchecked Sendable {

    struct Callback {
        var code: String?
        var state: String?
        var error: String?
    }

    private let queue = DispatchQueue(label: "com.supernotes.oauth.loopback")
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var continuation: CheckedContinuation<Callback, Error>?
    private var pending: Result<Callback, Error>?
    private var isDone = false
    private var timeoutItem: DispatchWorkItem?
    /// Só derruba a espera por falha do listener DEPOIS que ele já subiu — antes
    /// disso a falha é tratada pelo fallback de bind em `start()`.
    private let isServing = Locked(false)

    // MARK: Ciclo de vida

    /// Sobe o listener numa porta livre do loopback e devolve a porta escolhida.
    func start() async throws -> UInt16 {
        do {
            // Caminho preferido: amarrado a 127.0.0.1, invisível para a rede.
            let port = try await startListener(loopbackOnly: true)
            isServing.set(true)
            return port
        } catch {
            Log.warn("Bind restrito ao loopback falhou (\(error.localizedDescription)); usando bind padrão.",
                     category: "google")
            cancelListener()
            let port = try await startListener(loopbackOnly: false)
            isServing.set(true)
            return port
        }
    }

    private func cancelListener() {
        queue.sync {
            self.listener?.stateUpdateHandler = nil
            self.listener?.newConnectionHandler = nil
            self.listener?.cancel()
            self.listener = nil
        }
    }

    private func startListener(loopbackOnly: Bool) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let resumed = Locked(false)
            @Sendable func finish(_ result: Result<UInt16, Error>) {
                guard resumed.exchange(true) == false else { return }
                cont.resume(with: result)
            }

            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            if loopbackOnly {
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"),
                                                                   port: NWEndpoint.Port.any)
            }
            if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
                ip.version = .v4
            }

            let created: NWListener
            do {
                created = try loopbackOnly ? NWListener(using: params) : NWListener(using: params, on: .any)
            } catch {
                finish(.failure(AppError.oauthFailed("Não foi possível abrir o servidor local: \(error.localizedDescription)")))
                return
            }
            self.queue.sync { self.listener = created }

            created.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard let port = created.port?.rawValue, port != 0 else {
                        finish(.failure(AppError.oauthFailed("O servidor local não recebeu uma porta válida.")))
                        return
                    }
                    finish(.success(port))
                case .failed(let error):
                    let failure = AppError.oauthFailed("Servidor local falhou: \(error.localizedDescription)")
                    finish(.failure(failure))
                    if self.isServing.get() { self.complete(.failure(failure)) }
                case .cancelled:
                    finish(.failure(AppError.cancelled))
                default:
                    break
                }
            }
            created.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            created.start(queue: self.queue)
        }
    }

    /// Espera o navegador bater de volta. Cancela limpo no timeout.
    func waitForCallback(timeout: TimeInterval) async throws -> Callback {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Callback, Error>) in
                queue.async {
                    if let pending = self.pending {
                        self.pending = nil
                        cont.resume(with: pending)
                        return
                    }
                    if self.isDone {
                        cont.resume(throwing: AppError.cancelled)
                        return
                    }
                    self.continuation = cont

                    let item = DispatchWorkItem { [weak self] in
                        self?.complete(.failure(AppError.oauthFailed(
                            "Tempo esgotado: o Google não respondeu em \(Int(timeout / 60)) minutos.")))
                    }
                    self.timeoutItem = item
                    self.queue.asyncAfter(deadline: .now() + timeout, execute: item)
                }
            }
        } onCancel: {
            complete(.failure(AppError.cancelled))
        }
    }

    func stop() {
        queue.async {
            self.timeoutItem?.cancel()
            self.timeoutItem = nil
            self.listener?.stateUpdateHandler = nil
            self.listener?.newConnectionHandler = nil
            self.listener?.cancel()
            self.listener = nil
            for connection in self.connections { connection.cancel() }
            self.connections.removeAll()
        }
    }

    // MARK: Entrega do resultado (uma única vez)

    private func complete(_ result: Result<Callback, Error>) {
        queue.async {
            guard !self.isDone else { return }
            self.isDone = true
            self.timeoutItem?.cancel()
            self.timeoutItem = nil
            if let cont = self.continuation {
                self.continuation = nil
                cont.resume(with: result)
            } else {
                self.pending = result
            }
            // Não aceita mais nada depois de resolvido.
            self.listener?.newConnectionHandler = nil
        }
    }

    // MARK: Conexões

    private func accept(_ connection: NWConnection) {
        queue.async { self.connections.append(connection) }
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                self.queue.async { self.connections.removeAll { $0 === connection } }
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil { connection.cancel(); return }

            var accumulated = buffer
            if let data { accumulated.append(data) }

            // Trava contra requisição gigante: só nos interessa a linha de request.
            if accumulated.count > 64 * 1024 {
                self.respond(connection, status: "413 Payload Too Large",
                             html: Self.simplePage(title: "Requisição inválida",
                                                   message: "A requisição era grande demais."),
                             then: nil)
                return
            }

            let text = String(data: accumulated, encoding: .utf8)
                ?? String(data: accumulated, encoding: .isoLatin1)
                ?? ""
            if let range = text.range(of: "\r\n\r\n") ?? text.range(of: "\n\n") {
                self.handle(head: String(text[text.startIndex..<range.lowerBound]), connection: connection)
            } else if isComplete {
                connection.cancel()
            } else {
                self.receive(connection, buffer: accumulated)
            }
        }
    }

    private func handle(head: String, connection: NWConnection) {
        let firstLine = head.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let target = parts.count >= 2 ? parts[1] : "/"

        guard parts.first == "GET",
              let comps = URLComponents(string: "http://127.0.0.1\(target)") else {
            respond(connection, status: "400 Bad Request",
                    html: Self.simplePage(title: "Requisição inválida",
                                          message: "Esta página só responde ao retorno do Google."),
                    then: nil)
            return
        }

        let items = comps.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value
        }

        let code = value("code")
        let state = value("state")
        let error = value("error")

        guard code != nil || error != nil else {
            // Ruído do navegador (favicon.ico, por exemplo): responde e segue esperando.
            respond(connection, status: "404 Not Found",
                    html: Self.simplePage(title: "Nada aqui",
                                          message: "Aguardando o retorno da autorização do Google…"),
                    then: nil)
            return
        }

        let callback = Callback(code: code, state: state, error: error)
        if let error {
            respond(connection, status: "200 OK",
                    html: Self.errorPage(reason: error),
                    then: .success(callback))
        } else {
            respond(connection, status: "200 OK",
                    html: Self.successPage(),
                    then: .success(callback))
        }
    }

    private func respond(_ connection: NWConnection, status: String, html: String, then result: Result<Callback, Error>?) {
        let body = Data(html.utf8)
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: text/html; charset=utf-8\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n\r\n"

        var payload = Data(header.utf8)
        payload.append(body)

        connection.send(content: payload, completion: .contentProcessed { [weak self] sendError in
            if let sendError {
                Log.warn("Falha ao responder o callback OAuth: \(sendError.localizedDescription)", category: "google")
            }
            connection.cancel()
            if let result { self?.complete(result) }
        })
    }

    // MARK: Páginas HTML

    private static func page(accent: String, icon: String, title: String, message: String, hint: String) -> String {
        """
        <!doctype html>
        <html lang="pt-BR">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Super Notes</title>
        <style>
          :root { color-scheme: light dark; }
          * { box-sizing: border-box; }
          body {
            margin: 0; min-height: 100vh; display: flex; align-items: center; justify-content: center;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", Arial, sans-serif;
            background: #f5f5f7; color: #1d1d1f; padding: 32px;
          }
          .card {
            background: #ffffff; border-radius: 20px; padding: 44px 40px; max-width: 460px; width: 100%;
            text-align: center; box-shadow: 0 18px 48px rgba(0,0,0,.12); border: 1px solid rgba(0,0,0,.06);
          }
          .badge {
            width: 68px; height: 68px; border-radius: 34px; margin: 0 auto 22px;
            display: flex; align-items: center; justify-content: center;
            font-size: 34px; background: \(accent)1f; color: \(accent);
          }
          h1 { font-size: 22px; line-height: 1.3; margin: 0 0 10px; letter-spacing: -.01em; }
          p { font-size: 15px; line-height: 1.55; margin: 0; color: #55555c; }
          .hint { margin-top: 26px; font-size: 13px; color: #86868b; }
          .brand { margin-top: 30px; font-size: 12px; letter-spacing: .09em; text-transform: uppercase; color: #a1a1a6; }
          @media (prefers-color-scheme: dark) {
            body { background: #131316; color: #f5f5f7; }
            .card { background: #1e1e22; border-color: rgba(255,255,255,.08); box-shadow: 0 18px 48px rgba(0,0,0,.5); }
            p { color: #b6b6bd; }
            .hint, .brand { color: #86868b; }
          }
        </style>
        </head>
        <body>
          <main class="card">
            <div class="badge">\(icon)</div>
            <h1>\(title)</h1>
            <p>\(message)</p>
            <p class="hint">\(hint)</p>
            <div class="brand">Super Notes</div>
          </main>
        </body>
        </html>
        """
    }

    private static func successPage() -> String {
        page(accent: "#1a7f37", icon: "✓",
             title: "Conta conectada — pode fechar esta aba",
             message: "O Super Notes já está autorizado a criar e atualizar eventos no seu Google Calendar.",
             hint: "Volte para o app: a agenda selecionada aparece em Ajustes → Integrações.")
    }

    private static func errorPage(reason: String) -> String {
        page(accent: "#c0392b", icon: "!",
             title: "A autorização não foi concluída",
             message: "O Google respondeu: \(reason.replacingOccurrences(of: "<", with: "&lt;")).",
             hint: "Feche esta aba e tente conectar novamente pelos Ajustes do Super Notes.")
    }

    private static func simplePage(title: String, message: String) -> String {
        page(accent: "#3b6fd4", icon: "•", title: title, message: message,
             hint: "Você pode fechar esta aba.")
    }
}

// MARK: - Como obter o Client ID do Google (referenciado pela tela de Ajustes)
//
//  1. Acesse https://console.cloud.google.com/ e faça login com a conta Google
//     cuja agenda você quer usar no Super Notes.
//  2. No seletor de projeto (topo da página), clique em "Novo projeto", dê o
//     nome "Super Notes" e confirme. Aguarde a criação e selecione o projeto.
//  3. Vá em "APIs e serviços" → "Biblioteca", procure por "Google Calendar API"
//     e clique em "Ativar". Sem isso, toda chamada volta com erro 403.
//  4. Vá em "APIs e serviços" → "Tela de permissão OAuth". Escolha o tipo
//     "Externo" (a menos que você use Google Workspace) e clique em "Criar".
//  5. Preencha nome do app ("Super Notes"), seu e-mail de suporte e o e-mail do
//     desenvolvedor. Pode deixar logotipo e domínios em branco. Salve e continue.
//  6. Na etapa "Escopos", não é preciso adicionar nada manualmente — o app pede
//     os escopos de Calendário e e-mail no momento da conexão. Salve e continue.
//  7. Na etapa "Usuários de teste", clique em "Adicionar usuários" e inclua o
//     SEU PRÓPRIO e-mail Google. Sem isso o Google bloqueia o login com
//     "acesso negado" enquanto o app estiver em modo de teste.
//  8. Vá em "APIs e serviços" → "Credenciais" → "Criar credenciais" →
//     "ID do cliente OAuth". Em "Tipo de aplicativo", escolha "App para
//     computador" ("Desktop app"). Dê o nome "Super Notes (Mac)" e crie.
//  9. Copie o "ID do cliente" (termina em .apps.googleusercontent.com). O
//     "Chave secreta do cliente" NÃO é usado aqui: o fluxo é PKCE puro.
// 10. No Super Notes, abra Ajustes → Integrações, cole o Client ID no campo
//     correspondente e clique em "Conectar". O navegador abrirá a tela do Google.
// 11. Se aparecer "O Google não verificou este app", clique em "Avançado" →
//     "Acessar Super Notes (não seguro)": é o seu próprio projeto, e nenhum dado
//     sai da sua máquina além das chamadas diretas à API do Google.
// 12. Depois de autorizar, a aba mostra "Conta conectada — pode fechar esta aba".
//     Volte ao app e escolha em qual agenda os eventos devem ser criados.
