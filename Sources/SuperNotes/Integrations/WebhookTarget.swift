import Foundation
import CryptoKit

/// Destino genérico: publica cada nota num endpoint HTTP do usuário (Zapier, n8n,
/// Make, servidor próprio). Assinado com HMAC-SHA256 para que o receptor consiga
/// provar que o POST veio deste app e não de terceiros.
final class WebhookTarget: ReminderTarget, @unchecked Sendable {

    /// Chave do segredo compartilhado no Keychain. O usuário cola o mesmo valor
    /// no servidor dele; sem segredo o header de assinatura é omitido.
    static let secretKeychainKey = "webhook.secret"

    static let signatureHeader = "X-SuperNotes-Signature"
    static let eventHeader = "X-SuperNotes-Event"
    static let timestampHeader = "X-SuperNotes-Timestamp"

    let provider: ProviderID = .webhook
    let displayName = "Webhook"

    private let urlProvider: () -> String
    private let includeTranscriptProvider: () -> Bool
    private let session: URLSession

    /// Timeout curto o bastante para não travar uma captura e longo o bastante
    /// para automações lentas (n8n/Zapier costumam responder em <5s).
    private static let requestTimeout: TimeInterval = 15
    /// 1 tentativa + 2 retries, com backoff exponencial de 1s e 2s.
    private static let maxRetries = 2

    init(url: @escaping () -> String, includeTranscript: @escaping () -> Bool) {
        self.urlProvider = url
        self.includeTranscriptProvider = includeTranscript

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = WebhookTarget.requestTimeout
        config.timeoutIntervalForResource = WebhookTarget.requestTimeout * 3
        config.waitsForConnectivity = false
        config.httpAdditionalHeaders = ["User-Agent": "SuperNotes/\(AppInfo.version)"]
        self.session = URLSession(configuration: config)
    }

    // MARK: - Autorização

    private var endpoint: URL? {
        let raw = urlProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else { return nil }
        return url
    }

    func requestAuthorization() async throws {
        // Webhook não tem fluxo de consentimento: ou a URL é válida, ou não é.
        guard endpoint != nil else { throw AppError.providerNotConfigured(.webhook) }
    }

    func authorizationState() async -> TargetAuthState {
        endpoint == nil ? .notConfigured : .authorized
    }

    // MARK: - ReminderTarget

    func create(_ note: Note) async throws -> ExternalRef {
        let identifier = try await post(note: note, event: "created")
            ?? note.id.uuidString
        return ExternalRef(
            provider: .webhook,
            identifier: identifier,
            url: endpoint?.absoluteString,
            syncedAt: Date(),
            contentHash: note.syncHash
        )
    }

    func update(_ note: Note, ref: ExternalRef) async throws -> ExternalRef {
        let identifier = try await post(note: note, event: "updated", externalID: ref.identifier)
            ?? ref.identifier
        var updated = ref
        updated.identifier = identifier
        updated.url = endpoint?.absoluteString
        updated.syncedAt = Date()
        updated.contentHash = note.syncHash
        return updated
    }

    func delete(ref: ExternalRef) async throws {
        // Na exclusão não temos mais a nota; mandamos só a identidade.
        let payload: [String: Any] = [
            "event": "deleted",
            "sentAt": Fmt.iso.string(from: Date()),
            "source": "SuperNotes",
            "version": AppInfo.version,
            "note": ["id": ref.identifier]
        ]
        _ = try await send(payload: payload, event: "deleted")
    }

    /// O webhook é um destino de saída: não há o que ler de volta.
    func fetchUpcoming(from: Date, to: Date) async throws -> [ExternalEvent] { [] }

    // MARK: - Envio

    /// Devolve o `id` que o servidor eventualmente respondeu (para virar `ExternalRef.identifier`).
    private func post(note: Note, event: String, externalID: String? = nil) async throws -> String? {
        var noteJSON = try serializedNote(note)
        if let externalID { noteJSON["externalId"] = externalID }
        let payload: [String: Any] = [
            "event": event,
            "sentAt": Fmt.iso.string(from: Date()),
            "source": "SuperNotes",
            "version": AppInfo.version,
            "note": noteJSON
        ]
        return try await send(payload: payload, event: event)
    }

    /// Nota em dicionário JSON, sem os campos pesados/sensíveis.
    private func serializedNote(_ note: Note) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data: Data
        do {
            data = try encoder.encode(note)
        } catch {
            throw AppError.providerFailed(.webhook, "não foi possível serializar a nota: \(error.localizedDescription)")
        }
        guard var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AppError.providerFailed(.webhook, "não foi possível serializar a nota.")
        }
        // O embedding é ruído para qualquer consumidor externo e infla o corpo.
        dict.removeValue(forKey: "embedding")
        // A transcrição literal é o dado mais sensível: só sai com opt-in.
        if !includeTranscriptProvider() {
            dict.removeValue(forKey: "rawTranscript")
        }
        return dict
    }

    private func send(payload: [String: Any], event: String) async throws -> String? {
        guard let url = endpoint else { throw AppError.providerNotConfigured(.webhook) }

        // `sortedKeys` garante bytes determinísticos — a assinatura precisa cobrir
        // exatamente o que vai no corpo.
        let body: Data
        do {
            body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        } catch {
            throw AppError.providerFailed(.webhook, "corpo JSON inválido: \(error.localizedDescription)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = WebhookTarget.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(event, forHTTPHeaderField: WebhookTarget.eventHeader)
        request.setValue(String(Int(Date().timeIntervalSince1970)), forHTTPHeaderField: WebhookTarget.timestampHeader)
        if let signature = Self.signature(for: body) {
            request.setValue(signature, forHTTPHeaderField: WebhookTarget.signatureHeader)
        }
        request.httpBody = body

        var lastMessage = "falha desconhecida"
        for attempt in 0...WebhookTarget.maxRetries {
            if Task.isCancelled { throw AppError.cancelled }
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw AppError.networkFailed("resposta HTTP inválida")
                }
                if (200...299).contains(http.statusCode) {
                    return Self.identifier(fromResponse: data)
                }
                let snippet = String(data: data.prefix(300), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                lastMessage = "HTTP \(http.statusCode)\(snippet.isEmpty ? "" : " — \(snippet)")"
                // 4xx (exceto 408/429) é erro de configuração: repetir não ajuda.
                let retryable = http.statusCode >= 500 || http.statusCode == 408 || http.statusCode == 429
                if !retryable { throw AppError.providerFailed(.webhook, lastMessage) }
            } catch let error as AppError {
                throw error
            } catch let error as URLError where error.code == .cancelled {
                throw AppError.cancelled
            } catch {
                lastMessage = error.localizedDescription
            }

            if attempt < WebhookTarget.maxRetries {
                let delay = UInt64(pow(2.0, Double(attempt)) * 1_000_000_000)
                Log.warn("webhook falhou (tentativa \(attempt + 1)): \(lastMessage)", category: "sync")
                try? await Task.sleep(nanoseconds: delay)
            }
        }
        throw AppError.providerFailed(.webhook, lastMessage)
    }

    // MARK: - Assinatura

    /// HMAC-SHA256 hex do corpo, usando o segredo guardado no Keychain.
    /// Sem segredo configurado, o header simplesmente não é enviado.
    static func signature(for body: Data) -> String? {
        guard let secret = Keychain.get(secretKeychainKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !secret.isEmpty else { return nil }
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: body, using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// Aceita `{"id": "..."}` ou `{"id": 123}` na resposta para virar identificador externo.
    private static func identifier(fromResponse data: Data) -> String? {
        guard !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else { return nil }
        for key in ["id", "eventId", "externalId"] {
            if let s = dict[key] as? String, !s.isEmpty { return s }
            if let n = dict[key] as? NSNumber { return n.stringValue }
        }
        return nil
    }
}
