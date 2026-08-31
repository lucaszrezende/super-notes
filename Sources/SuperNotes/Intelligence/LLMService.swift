import Foundation
import Combine

/// Fachada de LLM local para o resto do app.
///
/// O resto do código nunca conhece o backend: pede `complete(system:user:jsonSchema:)`
/// e recebe texto. Quando não há LLM configurada, quem chama recebe
/// `AppError.llmUnavailable` e cai no caminho determinístico (DateParser +
/// heurísticas) — esse é o modo degradado suportado, não um erro fatal.
@MainActor
final class LLMService: ObservableObject {

    @Published private(set) var readinessState: EngineReadiness = EngineReadiness(
        isReady: false,
        summary: "Ainda não verificado.",
        blockingIssue: nil
    )
    @Published private(set) var installedModels: [String] = []
    @Published private(set) var isPulling: Bool = false
    @Published private(set) var pullProgress: ProgressState = .idle

    /// Teto de tokens gerados. Extração de intenção e resumo de reunião cabem
    /// folgadamente aqui; o limite existe para um modelo em loop não travar a
    /// captura até o timeout.
    private static let maxTokens = 1536

    private let settings: SettingsStore
    private var cachedClient: LLMClient?
    private var cachedClientKey: String = ""
    private var pullTask: Task<Void, Error>?

    init(settings: SettingsStore) {
        self.settings = settings
    }

    static var catalog: [LLMModelInfo] { LLMModelCatalog.all }

    // MARK: Backend ativo

    /// Modelo configurado para o backend atual. Vazio quando não há LLM.
    var activeModel: String {
        let s = settings.settings
        switch s.llmBackend {
        case .ollama: return s.ollamaModel.trimmingCharacters(in: .whitespacesAndNewlines)
        case .llamaServer: return s.llamaServerModel.trimmingCharacters(in: .whitespacesAndNewlines)
        case .none: return ""
        }
    }

    var isEnabled: Bool { settings.settings.llmBackend != .none }

    /// Devolve o cliente do backend configurado, ou `nil` quando o usuário
    /// escolheu rodar sem LLM. O cliente é reaproveitado enquanto a URL, o
    /// backend e a opção de thinking não mudarem — trocar de URL nos Ajustes
    /// invalida o cache automaticamente.
    func client() -> LLMClient? {
        let s = settings.settings
        switch s.llmBackend {
        case .none:
            cachedClient = nil
            cachedClientKey = ""
            return nil

        case .ollama:
            let key = "ollama|\(s.ollamaBaseURL)|\(s.llmDisableThinking)"
            if key == cachedClientKey, let cached = cachedClient { return cached }
            guard let url = Self.normalizedBaseURL(s.ollamaBaseURL, defaultURL: "http://127.0.0.1:11434") else {
                Log.error("URL do Ollama inválida: “\(s.ollamaBaseURL)”", category: "llm")
                return nil
            }
            let created = OllamaClient(baseURL: url, disableThinking: s.llmDisableThinking)
            cachedClient = created
            cachedClientKey = key
            return created

        case .llamaServer:
            let key = "llama|\(s.llamaServerBaseURL)"
            if key == cachedClientKey, let cached = cachedClient { return cached }
            guard let url = Self.normalizedBaseURL(s.llamaServerBaseURL, defaultURL: "http://127.0.0.1:8080") else {
                Log.error("URL do llama.cpp server inválida: “\(s.llamaServerBaseURL)”", category: "llm")
                return nil
            }
            let created = LlamaServerClient(baseURL: url)
            cachedClient = created
            cachedClientKey = key
            return created
        }
    }

    /// Aceita "127.0.0.1:11434" sem esquema e tolera barra sobrando no fim.
    private static func normalizedBaseURL(_ raw: String, defaultURL: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = defaultURL }
        while text.hasSuffix("/") { text.removeLast() }
        if !text.contains("://") { text = "http://" + text }
        guard let url = URL(string: text), url.host != nil else { return nil }
        return url
    }

    // MARK: Prontidão

    func refreshReadiness() async {
        guard let client = client() else {
            // Sem LLM não é falha: é o modo determinístico, que funciona.
            installedModels = []
            readinessState = EngineReadiness(
                isReady: false,
                summary: settings.settings.llmBackend == .none
                    ? "Sem LLM — as notas usam apenas o parser determinístico."
                    : "URL do backend inválida nos Ajustes.",
                blockingIssue: settings.settings.llmBackend == .none
                    ? nil
                    : "Corrija o endereço em Ajustes → Inteligência."
            )
            return
        }

        let readiness = await client.readiness()
        let models = readiness.isReady ? await client.availableModels() : []
        installedModels = models

        guard readiness.isReady else {
            readinessState = readiness
            return
        }

        let model = activeModel
        guard !model.isEmpty else {
            readinessState = .notReady(
                readiness.summary,
                "Nenhum modelo selecionado. Escolha um em Ajustes → Inteligência."
            )
            return
        }
        // O llama-server carrega um .gguf único e nem sempre reporta o mesmo
        // nome que o usuário digitou, então só checamos instalação no Ollama.
        if client.backendID == .ollama,
           !models.isEmpty,
           !models.contains(where: { LLMModelCatalog.tagsMatch(model, $0) }) {
            readinessState = .notReady(
                "\(readiness.summary) O modelo “\(model)” não está instalado.",
                "Abra Ajustes → Inteligência e toque em “Baixar modelo”."
            )
            return
        }
        readinessState = .ready("\(readiness.summary) Modelo ativo: \(model).")
    }

    // MARK: Completação

    /// `temperatureOverride` existe para o retry do IntentExtractor (segunda
    /// tentativa com temperatura 0). O default preserva a assinatura do contrato.
    func complete(
        system: String,
        user: String,
        jsonSchema: [String: Any]?,
        temperatureOverride: Double? = nil
    ) async throws -> String {
        guard let client = client() else {
            throw AppError.llmUnavailable(
                settings.settings.llmBackend == .none
                    ? "nenhum backend selecionado em Ajustes → Inteligência."
                    : "o endereço do backend está inválido nos Ajustes."
            )
        }
        let model = activeModel
        guard !model.isEmpty || client.backendID == .llamaServer else {
            throw AppError.llmUnavailable("nenhum modelo selecionado em Ajustes → Inteligência.")
        }

        var messages: [LLMMessage] = []
        let trimmedSystem = system.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSystem.isEmpty { messages.append(LLMMessage(role: .system, content: trimmedSystem)) }
        messages.append(LLMMessage(role: .user, content: user))

        let s = settings.settings
        let temperature = temperatureOverride ?? s.llmTemperature
        let timeout = s.llmTimeoutSeconds > 0 ? s.llmTimeoutSeconds : 60

        let started = Date()
        do {
            let result = try await client.complete(
                messages: messages,
                model: model,
                jsonSchema: jsonSchema,
                temperature: temperature,
                maxTokens: Self.maxTokens,
                timeout: timeout
            )
            Log.debug("LLM \(client.backendID.rawValue)/\(model) respondeu em \(String(format: "%.1f", Date().timeIntervalSince(started)))s", category: "llm")
            return result
        } catch {
            Log.error(error, context: "completação LLM (\(client.backendID.rawValue)/\(model))", category: "llm")
            throw error as? AppError ?? AppError.llmFailed(error.localizedDescription)
        }
    }

    // MARK: Download de modelo

    /// Baixa um modelo pelo Ollama, publicando progresso em `pullProgress`.
    /// Só o Ollama expõe download por API; com llama.cpp o usuário aponta o
    /// .gguf manualmente.
    func pullModel(_ id: String) async throws {
        let modelID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else {
            throw AppError.downloadFailed("nenhum modelo informado.")
        }
        guard settings.settings.llmBackend == .ollama, let ollama = client() as? OllamaClient else {
            throw AppError.llmUnavailable("o download automático de modelos só existe no backend Ollama.")
        }
        guard !isPulling else {
            throw AppError.downloadFailed("já existe um download em andamento.")
        }

        isPulling = true
        pullProgress = ProgressState(fraction: -1, message: "Preparando download de “\(modelID)”…", isActive: true)

        let task = Task { [weak self] in
            try await ollama.pull(modelID) { fraction, message in
                // O callback vem da thread do URLSession; a UI só lê na main.
                Task { @MainActor [weak self] in
                    guard let self, self.isPulling else { return }
                    self.pullProgress = ProgressState(fraction: fraction, message: message, isActive: true)
                }
            }
        }
        pullTask = task

        do {
            try await task.value
            isPulling = false
            pullTask = nil
            pullProgress = ProgressState(fraction: 1, message: "“\(modelID)” instalado.", isActive: false)
            Log.info("modelo \(modelID) baixado no Ollama", category: "llm")
            await refreshReadiness()
        } catch {
            isPulling = false
            pullTask = nil
            let appError = (error as? AppError) ?? (error is CancellationError ? AppError.cancelled : AppError.downloadFailed(error.localizedDescription))
            if case .cancelled = appError {
                pullProgress = ProgressState(fraction: 0, message: "Download cancelado.", isActive: false)
            } else {
                pullProgress = ProgressState(
                    fraction: 0,
                    message: appError.errorDescription ?? "Falha ao baixar “\(modelID)”.",
                    isActive: false
                )
                Log.error(appError, context: "baixando modelo \(modelID)", category: "llm")
            }
            throw appError
        }
    }

    func cancelPull() {
        guard let task = pullTask else { return }
        task.cancel()
        // O estado final é ajustado por `pullModel` ao capturar o cancelamento;
        // aqui só damos retorno imediato ao usuário.
        pullProgress = ProgressState(fraction: pullProgress.fraction, message: "Cancelando…", isActive: true)
    }
}
