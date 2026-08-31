import Foundation

/// Cliente para a API OpenAI-compatible do `llama-server` (llama.cpp).
///
/// Existe como alternativa ao Ollama para quem já roda o binário do llama.cpp
/// direto com um .gguf próprio. O mesmo código serve para qualquer servidor
/// local que fale o dialeto OpenAI (LM Studio, vLLM local etc.).
final class LlamaServerClient: LLMClient, @unchecked Sendable {

    /// Dica única para quando o servidor não responde.
    static let notRunningHint = "llama.cpp server não está respondendo. Inicie com `llama-server -m modelo.gguf --port 8080` e confira a URL nos Ajustes."

    let backendID: LLMBackendID = .llamaServer
    let displayName: String = "llama.cpp server"

    private let baseURL: URL
    private let session: URLSession

    /// Checagem de disponibilidade precisa ser barata: a tela de Ajustes chama
    /// a cada mudança de campo.
    private let readinessTimeout: TimeInterval = 3

    init(baseURL: URL) {
        self.baseURL = baseURL
        self.session = LLMNet.makeSession()
    }

    // MARK: Prontidão

    func readiness() async -> EngineReadiness {
        do {
            let data = try await fetchModelsData(timeout: readinessTimeout)
            let ids = Self.parseModels(data)
            if ids.isEmpty {
                return .notReady(
                    "Servidor respondendo em \(baseURL.absoluteString), mas sem modelo carregado.",
                    "Suba o llama-server apontando para um arquivo .gguf (`-m modelo.gguf`)."
                )
            }
            return .ready("llama.cpp respondendo em \(baseURL.absoluteString) · \(ids.joined(separator: ", ")).")
        } catch {
            let appError = LLMNet.mapTransportError(error, unreachableHint: Self.notRunningHint)
            if case .llmUnavailable(let hint) = appError {
                return .notReady("Servidor llama.cpp inacessível em \(baseURL.absoluteString).", hint)
            }
            return .notReady(
                "O servidor llama.cpp não respondeu corretamente.",
                appError.errorDescription ?? Self.notRunningHint
            )
        }
    }

    func availableModels() async -> [String] {
        do {
            return Self.parseModels(try await fetchModelsData(timeout: readinessTimeout + 5))
        } catch {
            // Igual ao Ollama: lista vazia é estado válido para a UI.
            Log.error(error, context: "listando modelos do llama.cpp server", category: "llm")
            return []
        }
    }

    private func fetchModelsData(timeout: TimeInterval) async throws -> Data {
        let request = try LLMNet.jsonRequest(
            url: LLMNet.endpoint(baseURL, ["v1", "models"]),
            method: "GET", body: nil, timeout: timeout
        )
        return try await LLMNet.perform(
            session, request,
            unreachableHint: Self.notRunningHint,
            backendName: "llama.cpp server"
        )
    }

    private static func parseModels(_ data: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["data"] as? [[String: Any]] else { return [] }
        return items.compactMap { $0["id"] as? String }
            .filter { !$0.isEmpty }
            .sorted()
    }

    // MARK: Completação

    func complete(
        messages: [LLMMessage],
        model: String,
        jsonSchema: [String: Any]?,
        temperature: Double,
        maxTokens: Int,
        timeout: TimeInterval
    ) async throws -> String {
        guard !messages.isEmpty else {
            throw AppError.llmFailed("nenhuma mensagem para enviar ao modelo.")
        }
        // O llama-server ignora o campo `model` quando só há um .gguf carregado,
        // mas o dialeto OpenAI exige a chave presente.
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = trimmedModel.isEmpty ? "local-model" : trimmedModel

        var body: [String: Any] = [
            "model": effectiveModel,
            "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] },
            "stream": false,
            "temperature": max(0, temperature)
        ]
        if maxTokens > 0 { body["max_tokens"] = maxTokens }
        if let jsonSchema, !jsonSchema.isEmpty {
            body["response_format"] = [
                "type": "json_schema",
                "json_schema": [
                    "name": "result",
                    "strict": true,
                    "schema": jsonSchema
                ]
            ]
        }

        let request = try LLMNet.jsonRequest(
            url: LLMNet.endpoint(baseURL, ["v1", "chat", "completions"]),
            method: "POST", body: body, timeout: timeout
        )
        let data = try await LLMNet.perform(
            session, request,
            unreachableHint: Self.notRunningHint,
            backendName: "llama.cpp server"
        )

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError.invalidLLMResponse("o servidor llama.cpp devolveu algo que não é JSON.")
        }
        if let nested = root["error"] as? [String: Any],
           let message = nested["message"] as? String, !message.isEmpty {
            throw AppError.llmFailed(message)
        }
        if let message = root["error"] as? String, !message.isEmpty {
            throw AppError.llmFailed(message)
        }
        guard let choices = root["choices"] as? [[String: Any]], let first = choices.first else {
            throw AppError.invalidLLMResponse("resposta sem `choices`.")
        }
        // Alguns servidores devolvem `text` em vez de `message.content` quando a
        // requisição cai no caminho de completion legado.
        let content = ((first["message"] as? [String: Any])?["content"] as? String)
            ?? (first["text"] as? String)
        guard let content else {
            throw AppError.invalidLLMResponse("resposta sem `choices[0].message.content`.")
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AppError.invalidLLMResponse("o modelo devolveu uma resposta vazia.")
        }
        return trimmed
    }
}
