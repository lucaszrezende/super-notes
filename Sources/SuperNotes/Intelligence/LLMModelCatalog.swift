import Foundation

/// Tamanhos vêm em GiB porque é assim que a UI formata (`ByteCountFormatter`
/// com `.file`) e é a mesma ordem de grandeza que o Ollama reporta.
private func gib(_ value: Double) -> Int64 {
    Int64((value * 1_073_741_824).rounded())
}

/// Catálogo curado de modelos locais que cabem num Mac de uso diário e sabem
/// devolver JSON estruturado em português. A ordem é a de recomendação: o
/// primeiro item é o que o onboarding oferece por padrão.
enum LLMModelCatalog {

    static let all: [LLMModelInfo] = [
        LLMModelInfo(
            id: "qwen3:4b",
            displayName: "Qwen3 4B",
            approxBytes: gib(2.6),
            contextTokens: 32_768,
            notes: "Melhor equilíbrio para português. Extração de dados estruturados muito confiável.",
            multilingualQuality: 5,
            speed: 4,
            recommended: true
        ),
        LLMModelInfo(
            id: "llama3.2:3b",
            displayName: "Llama 3.2 3B",
            approxBytes: gib(2.0),
            contextTokens: 131_072,
            notes: "O mais rápido dos bons. Ótimo se seu Mac tem 8 GB de RAM.",
            multilingualQuality: 4,
            speed: 5
        ),
        LLMModelInfo(
            id: "gemma3:4b",
            displayName: "Gemma 3 4B",
            approxBytes: gib(3.3),
            contextTokens: 131_072,
            notes: "Excelente em português; um pouco mais pesado.",
            multilingualQuality: 5,
            speed: 4
        ),
        LLMModelInfo(
            id: "qwen3:1.7b",
            displayName: "Qwen3 1.7B",
            approxBytes: gib(1.4),
            contextTokens: 32_768,
            notes: "Ultraleve. Bom para Macs mais antigos; erra mais em frases longas.",
            multilingualQuality: 4,
            speed: 5
        ),
        LLMModelInfo(
            id: "phi4-mini",
            displayName: "Phi-4 Mini 3.8B",
            approxBytes: gib(2.5),
            contextTokens: 131_072,
            notes: "Forte em raciocínio, mais fraco em português coloquial.",
            multilingualQuality: 3,
            speed: 4
        )
    ]

    /// Primeira escolha quando o usuário ainda não configurou nada.
    static var recommended: LLMModelInfo? {
        all.first(where: { $0.recommended }) ?? all.first
    }

    static func info(for id: String) -> LLMModelInfo? {
        let needle = normalize(id)
        return all.first { normalize($0.id) == needle }
    }

    /// Casa a tag configurada com o que o Ollama reporta em `/api/tags`.
    /// O Ollama completa tags sem sufixo com `:latest`, então "qwen3" e
    /// "qwen3:latest" precisam ser tratados como o mesmo modelo.
    static func tagsMatch(_ configured: String, _ installed: String) -> Bool {
        normalize(configured) == normalize(installed)
    }

    private static func normalize(_ tag: String) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        return trimmed.contains(":") ? trimmed : trimmed + ":latest"
    }
}
