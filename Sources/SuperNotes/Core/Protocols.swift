import Foundation

// MARK: - Erros de domínio

enum AppError: LocalizedError, Sendable {
    case microphoneDenied
    case speechDenied
    case calendarDenied(String)
    case notificationsDenied
    case whisperBinaryMissing
    case whisperModelMissing(String)
    case transcriptionFailed(String)
    case emptyTranscript
    case llmUnavailable(String)
    case llmFailed(String)
    case invalidLLMResponse(String)
    case providerNotConfigured(ProviderID)
    case providerFailed(ProviderID, String)
    case oauthFailed(String)
    case networkFailed(String)
    case downloadFailed(String)
    case recordingTooShort
    case cancelled

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Acesso ao microfone negado. Ative em Ajustes do Sistema → Privacidade e Segurança → Microfone."
        case .speechDenied:
            return "Reconhecimento de fala negado. Ative em Ajustes do Sistema → Privacidade e Segurança → Reconhecimento de Fala."
        case .calendarDenied(let what):
            return "Acesso a \(what) negado. Ative em Ajustes do Sistema → Privacidade e Segurança."
        case .notificationsDenied:
            return "Notificações desativadas para o Super Notes."
        case .whisperBinaryMissing:
            return "whisper-cli não encontrado. Instale com: brew install whisper-cpp — ou informe o caminho nos Ajustes."
        case .whisperModelMissing(let id):
            return "Modelo Whisper “\(id)” ainda não foi baixado."
        case .transcriptionFailed(let m): return "Falha na transcrição: \(m)"
        case .emptyTranscript: return "Nada foi entendido no áudio."
        case .llmUnavailable(let m): return "LLM local indisponível: \(m)"
        case .llmFailed(let m): return "A LLM falhou: \(m)"
        case .invalidLLMResponse(let m): return "Resposta inválida da LLM: \(m)"
        case .providerNotConfigured(let p): return "\(p.displayName) não está configurado."
        case .providerFailed(let p, let m): return "\(p.displayName): \(m)"
        case .oauthFailed(let m): return "Falha na autenticação: \(m)"
        case .networkFailed(let m): return "Falha de rede: \(m)"
        case .downloadFailed(let m): return "Falha no download: \(m)"
        case .recordingTooShort: return "Gravação muito curta."
        case .cancelled: return "Cancelado."
        }
    }

    /// Sugestão acionável mostrada abaixo da mensagem de erro na UI.
    var recoverySuggestion: String? {
        switch self {
        case .whisperBinaryMissing: return "brew install whisper-cpp"
        case .whisperModelMissing: return "Abra Ajustes → Transcrição e baixe o modelo."
        case .llmUnavailable: return "Abra Ajustes → Inteligência e verifique o Ollama."
        case .microphoneDenied, .speechDenied, .calendarDenied, .notificationsDenied:
            return "Depois de conceder a permissão, reinicie o Super Notes."
        default: return nil
        }
    }
}

// MARK: - Transcrição

protocol TranscriptionEngine: AnyObject, Sendable {
    var engineID: TranscriptionEngineID { get }
    var displayName: String { get }
    /// Verifica se o motor está pronto (binário presente, modelo baixado, permissão OK).
    func readiness() async -> EngineReadiness
    /// Transcreve um arquivo WAV 16 kHz mono.
    func transcribe(
        audioURL: URL,
        language: String,
        initialPrompt: String,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> TranscriptionResult
}

struct EngineReadiness: Sendable, Hashable {
    var isReady: Bool
    var summary: String
    var blockingIssue: String?
    static func ready(_ summary: String) -> EngineReadiness { .init(isReady: true, summary: summary) }
    static func notReady(_ summary: String, _ issue: String) -> EngineReadiness {
        .init(isReady: false, summary: summary, blockingIssue: issue)
    }
}

// MARK: - LLM

struct LLMMessage: Codable, Hashable, Sendable {
    enum Role: String, Codable, Sendable { case system, user, assistant }
    var role: Role
    var content: String
}

protocol LLMClient: AnyObject, Sendable {
    var backendID: LLMBackendID { get }
    var displayName: String { get }
    func readiness() async -> EngineReadiness
    /// Modelos disponíveis localmente no backend.
    func availableModels() async -> [String]
    /// Completação de chat. Quando `jsonSchema` é fornecido, o backend é
    /// instruído a devolver JSON válido conforme o schema.
    func complete(
        messages: [LLMMessage],
        model: String,
        jsonSchema: [String: Any]?,
        temperature: Double,
        maxTokens: Int,
        timeout: TimeInterval
    ) async throws -> String
}

// MARK: - Destinos (calendários / integrações)

protocol ReminderTarget: AnyObject, Sendable {
    var provider: ProviderID { get }
    var displayName: String { get }
    /// Solicita autorização ao usuário. Lança AppError se negada.
    func requestAuthorization() async throws
    func authorizationState() async -> TargetAuthState
    /// Cria o item no destino e devolve a referência externa.
    func create(_ note: Note) async throws -> ExternalRef
    /// Atualiza um item existente. Deve recriar se o item sumiu do destino.
    func update(_ note: Note, ref: ExternalRef) async throws -> ExternalRef
    func delete(ref: ExternalRef) async throws
    /// Eventos do destino num intervalo — usado pela Agenda e pelo resumo diário.
    func fetchUpcoming(from: Date, to: Date) async throws -> [ExternalEvent]
}

enum TargetAuthState: String, Sendable, Hashable {
    case authorized, denied, notDetermined, notConfigured, restricted

    var isUsable: Bool { self == .authorized }
    var displayName: String {
        switch self {
        case .authorized: return "Conectado"
        case .denied: return "Negado"
        case .notDetermined: return "Não solicitado"
        case .notConfigured: return "Não configurado"
        case .restricted: return "Restrito"
        }
    }
}

// MARK: - Progresso genérico (downloads, transcrição, sync)

struct ProgressState: Sendable, Hashable {
    var fraction: Double = 0     // 0...1, negativo = indeterminado
    var message: String = ""
    var isActive: Bool = false
    static let idle = ProgressState()
}
