import Foundation

// MARK: - Suporte HTTP compartilhado pelos clientes de LLM local
//
// Ollama e llama.cpp server falam HTTP local com os mesmos modos de falha
// (servidor desligado, porta errada, timeout). Concentrar aqui evita divergência
// nas mensagens de erro mostradas ao usuário.

enum LLMNet {

    /// Sessão sem cache e sem espera por conectividade: contra localhost, um
    /// servidor desligado deve falhar na hora em vez de ficar pendurado.
    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        config.httpShouldUsePipelining = false
        return URLSession(configuration: config)
    }

    /// Monta a URL final acrescentando componente a componente — `appendingPathComponent`
    /// com "a/b" pode escapar a barra dependendo da forma da URL base.
    static func endpoint(_ base: URL, _ components: [String]) -> URL {
        components.reduce(base) { $0.appendingPathComponent($1) }
    }

    static func jsonRequest(url: URL, method: String, body: [String: Any]?, timeout: TimeInterval) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = max(1, timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            guard JSONSerialization.isValidJSONObject(body) else {
                throw AppError.llmFailed("corpo da requisição não é JSON válido (schema malformado).")
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// Converte o corpo de erro do backend numa frase curta, sem despejar HTML
    /// gigante na interface.
    static func errorSnippet(_ data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = object["error"] as? String { return message }
            if let nested = object["error"] as? [String: Any], let message = nested["message"] as? String {
                return message
            }
        }
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "sem detalhes" : String(text.prefix(240))
    }

    /// Erro de transporte → AppError com uma dica acionável específica do backend.
    static func mapTransportError(_ error: Error, unreachableHint: String) -> AppError {
        if error is CancellationError { return .cancelled }
        if let appError = error as? AppError { return appError }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else {
            return .llmFailed(error.localizedDescription)
        }
        switch nsError.code {
        case NSURLErrorCancelled:
            return .cancelled
        case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
             NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet,
             NSURLErrorNetworkConnectionLost, NSURLErrorSecureConnectionFailed:
            return .llmUnavailable(unreachableHint)
        case NSURLErrorTimedOut:
            return .llmFailed("o modelo demorou demais para responder. Aumente o timeout nos Ajustes ou use um modelo menor.")
        default:
            return .networkFailed(nsError.localizedDescription)
        }
    }

    /// Executa a requisição e valida o status HTTP, devolvendo o corpo bruto.
    static func perform(
        _ session: URLSession,
        _ request: URLRequest,
        unreachableHint: String,
        backendName: String
    ) async throws -> Data {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw AppError.llmFailed("\(backendName) devolveu uma resposta não-HTTP.")
            }
            guard (200..<300).contains(http.statusCode) else {
                throw AppError.llmFailed("\(backendName) respondeu HTTP \(http.statusCode): \(errorSnippet(data))")
            }
            return data
        } catch {
            throw mapTransportError(error, unreachableHint: unreachableHint)
        }
    }
}

// MARK: - Ollama

/// Cliente da API nativa do Ollama.
///
/// Usa `stream:false` de propósito: a extração de intenção só serve depois do
/// JSON completo, e streaming em respostas curtas só adiciona complexidade.
final class OllamaClient: LLMClient, @unchecked Sendable {

    /// Mensagem única usada em todo lugar que o Ollama não responde, para o
    /// usuário sempre receber a mesma instrução acionável.
    static let notRunningHint = "Ollama não está rodando. Abra o app Ollama ou rode `ollama serve`."

    let backendID: LLMBackendID = .ollama
    let displayName: String = "Ollama"

    private let baseURL: URL
    private let disableThinking: Bool
    private let session: URLSession

    /// Timeout curto na checagem de disponibilidade: a UI de Ajustes chama isso
    /// com frequência e não pode travar esperando um host morto.
    private let readinessTimeout: TimeInterval = 3

    init(baseURL: URL, disableThinking: Bool) {
        self.baseURL = baseURL
        self.disableThinking = disableThinking
        self.session = LLMNet.makeSession()
    }

    // MARK: Prontidão

    func readiness() async -> EngineReadiness {
        do {
            let request = try LLMNet.jsonRequest(
                url: LLMNet.endpoint(baseURL, ["api", "tags"]),
                method: "GET", body: nil, timeout: readinessTimeout
            )
            let data = try await LLMNet.perform(
                session, request,
                unreachableHint: Self.notRunningHint,
                backendName: "Ollama"
            )
            let names = Self.parseTags(data)
            if names.isEmpty {
                return .notReady(
                    "Ollama respondendo em \(baseURL.absoluteString), mas sem nenhum modelo instalado.",
                    "Baixe um modelo em Ajustes → Inteligência (ou rode `ollama pull qwen3:4b`)."
                )
            }
            let plural = names.count == 1 ? "modelo" : "modelos"
            return .ready("Ollama respondendo em \(baseURL.absoluteString) · \(names.count) \(plural).")
        } catch {
            let appError = LLMNet.mapTransportError(error, unreachableHint: Self.notRunningHint)
            if case .llmUnavailable(let hint) = appError {
                return .notReady("Ollama não está acessível em \(baseURL.absoluteString).", hint)
            }
            return .notReady(
                "Ollama não respondeu corretamente.",
                appError.errorDescription ?? Self.notRunningHint
            )
        }
    }

    func availableModels() async -> [String] {
        do {
            let request = try LLMNet.jsonRequest(
                url: LLMNet.endpoint(baseURL, ["api", "tags"]),
                method: "GET", body: nil, timeout: readinessTimeout + 5
            )
            let data = try await LLMNet.perform(
                session, request,
                unreachableHint: Self.notRunningHint,
                backendName: "Ollama"
            )
            return Self.parseTags(data)
        } catch {
            // Lista vazia é um estado legítimo da UI; o erro fica só no log.
            Log.error(error, context: "listando modelos do Ollama", category: "llm")
            return []
        }
    }

    private static func parseTags(_ data: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else { return [] }
        return models.compactMap { $0["name"] as? String }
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
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw AppError.llmUnavailable("Nenhum modelo do Ollama selecionado nos Ajustes.")
        }
        guard !messages.isEmpty else {
            throw AppError.llmFailed("nenhuma mensagem para enviar ao modelo.")
        }

        var options: [String: Any] = ["temperature": max(0, temperature)]
        if maxTokens > 0 { options["num_predict"] = maxTokens }

        var body: [String: Any] = [
            "model": trimmedModel,
            "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] },
            "stream": false,
            "options": options
        ]
        // `format` só entra quando há schema: mandar sempre força JSON até em
        // chamadas de texto livre (resumo de reunião, digest).
        if let jsonSchema, !jsonSchema.isEmpty { body["format"] = jsonSchema }
        // `think:false` corta o bloco de raciocínio dos modelos híbridos (qwen3),
        // derrubando bastante a latência.
        if disableThinking { body["think"] = false }

        let request = try LLMNet.jsonRequest(
            url: LLMNet.endpoint(baseURL, ["api", "chat"]),
            method: "POST", body: body, timeout: timeout
        )
        let data = try await LLMNet.perform(
            session, request,
            unreachableHint: Self.notRunningHint,
            backendName: "Ollama"
        )

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError.invalidLLMResponse("o Ollama devolveu algo que não é JSON.")
        }
        if let apiError = root["error"] as? String, !apiError.isEmpty {
            // Modelo ausente é o erro mais comum aqui — vira dica acionável.
            if apiError.localizedCaseInsensitiveContains("not found") {
                throw AppError.llmUnavailable("O modelo “\(trimmedModel)” não está instalado no Ollama. Baixe-o em Ajustes → Inteligência.")
            }
            throw AppError.llmFailed(apiError)
        }
        guard let message = root["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw AppError.invalidLLMResponse("resposta do Ollama sem `message.content`.")
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AppError.invalidLLMResponse("o modelo devolveu uma resposta vazia.")
        }
        return trimmed
    }

    // MARK: Download de modelo (fora do protocolo)

    /// Baixa um modelo consumindo o NDJSON de `POST /api/pull` linha a linha.
    /// `onProgress` recebe (fração 0...1, mensagem); fração negativa = etapa
    /// sem total conhecido (ex.: "puxando manifesto").
    func pull(_ model: String, onProgress: @escaping (Double, String) -> Void) async throws {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw AppError.downloadFailed("nenhum modelo informado.")
        }

        let body: [String: Any] = ["model": trimmedModel, "stream": true]
        // Timeout por-chunk, não total: o download inteiro pode levar minutos,
        // mas ficar 120s sem receber um byte significa que travou.
        let request = try LLMNet.jsonRequest(
            url: LLMNet.endpoint(baseURL, ["api", "pull"]),
            method: "POST", body: body, timeout: 120
        )

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            throw LLMNet.mapTransportError(error, unreachableHint: Self.notRunningHint)
        }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw AppError.downloadFailed("Ollama respondeu HTTP \(http.statusCode) ao baixar “\(trimmedModel)”.")
        }

        var sawSuccess = false
        do {
            for try await line in bytes.lines {
                try Task.checkCancellation()
                let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedLine.isEmpty,
                      let lineData = trimmedLine.data(using: .utf8),
                      let event = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
                else { continue }

                if let apiError = event["error"] as? String, !apiError.isEmpty {
                    throw AppError.downloadFailed(apiError)
                }

                let status = (event["status"] as? String) ?? ""
                let completed = Self.number(event["completed"])
                let total = Self.number(event["total"])
                if total > 0 {
                    let fraction = min(1, max(0, completed / total))
                    onProgress(fraction, "\(Self.localizedStatus(status)) — \(Self.bytes(completed)) de \(Self.bytes(total))")
                } else {
                    onProgress(-1, Self.localizedStatus(status))
                }
                if status.localizedCaseInsensitiveCompare("success") == .orderedSame { sawSuccess = true }
            }
        } catch let error as AppError {
            throw error
        } catch is CancellationError {
            throw AppError.cancelled
        } catch {
            throw LLMNet.mapTransportError(error, unreachableHint: Self.notRunningHint)
        }

        // O Ollama fecha o stream com {"status":"success"}. Sem ele, o download
        // foi interrompido no meio e o modelo pode estar incompleto.
        guard sawSuccess else {
            throw AppError.downloadFailed("o download de “\(trimmedModel)” terminou antes da hora. Tente de novo.")
        }
        onProgress(1, "Modelo “\(trimmedModel)” instalado.")
    }

    /// O Ollama manda tamanhos como Int ou Double dependendo da etapa.
    private static func number(_ value: Any?) -> Double {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return 0
    }

    private static func bytes(_ value: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, value)), countStyle: .file)
    }

    /// Traduz os status conhecidos do Ollama; desconhecidos passam direto.
    private static func localizedStatus(_ status: String) -> String {
        let lower = status.lowercased()
        if lower.hasPrefix("pulling manifest") { return "Buscando manifesto…" }
        if lower.hasPrefix("pulling") { return "Baixando…" }
        if lower.hasPrefix("downloading") { return "Baixando…" }
        if lower.hasPrefix("verifying") { return "Verificando integridade…" }
        if lower.hasPrefix("writing manifest") { return "Gravando manifesto…" }
        if lower.hasPrefix("removing") { return "Limpando arquivos antigos…" }
        if lower.hasPrefix("success") { return "Concluído." }
        return status.isEmpty ? "Baixando…" : status
    }
}
