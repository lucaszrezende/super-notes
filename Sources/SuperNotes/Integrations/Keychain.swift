import Foundation
import Security

/// Armazenamento de segredos (refresh token do Google, segredo do webhook) no
/// Keychain do usuário. Usamos `kSecClassGenericPassword` com serviço fixo
/// (`Paths.bundleID`) para que todos os itens do app fiquem agrupados e possam
/// ser removidos de uma vez pelo usuário no Acesso às Chaves.
///
/// Nada aqui abre UI: `kSecAttrAccessibleAfterFirstUnlock` evita prompts extras
/// e permite renovar tokens em background depois do primeiro desbloqueio.
enum Keychain {

    enum KeychainError: LocalizedError {
        case encodingFailed(String)
        case unhandled(operation: String, key: String, status: OSStatus)

        var errorDescription: String? {
            switch self {
            case .encodingFailed(let key):
                return "Não foi possível codificar o valor de “\(key)” para o Keychain."
            case .unhandled(let op, let key, let status):
                return "Keychain \(op) falhou para “\(key)”: \(Keychain.describe(status))"
            }
        }
    }

    /// Serviço único do app — mantém os itens agrupados e evita colisão com outros apps.
    private static var service: String { Paths.bundleID }

    // MARK: - API pública

    static func set(_ value: String, for key: String) throws {
        guard let data = value.data(using: .utf8) else {
            let err = KeychainError.encodingFailed(key)
            Log.error(err.errorDescription ?? "keychain encode", category: "keychain")
            throw err
        }

        let query = baseQuery(key)

        // Caminho feliz: o item já existe e só precisa do novo valor.
        let updateStatus = SecItemUpdate(query as CFDictionary,
                                         [kSecValueData as String: data] as CFDictionary)
        if updateStatus == errSecSuccess { return }

        if updateStatus != errSecItemNotFound {
            // Item existe mas está inconsistente (ex.: atributos antigos): recria do zero.
            Log.warn("Keychain update de “\(key)” retornou \(describe(updateStatus)); recriando item.",
                     category: "keychain")
            SecItemDelete(query as CFDictionary)
        }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            let err = KeychainError.unhandled(operation: "add", key: key, status: addStatus)
            Log.error(err.errorDescription ?? "keychain add", category: "keychain")
            throw err
        }
    }

    static func get(_ key: String) -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else {
            // Ausência é normal (usuário nunca conectou) — só loga problemas reais.
            if status != errSecItemNotFound {
                Log.error("Keychain get de “\(key)” falhou: \(describe(status))", category: "keychain")
            }
            return nil
        }
        guard let data = item as? Data else {
            Log.error("Keychain get de “\(key)” devolveu tipo inesperado.", category: "keychain")
            return nil
        }
        guard let value = String(data: data, encoding: .utf8) else {
            Log.error("Keychain get de “\(key)”: valor não é UTF-8.", category: "keychain")
            return nil
        }
        return value
    }

    static func delete(_ key: String) {
        let status = SecItemDelete(baseQuery(key) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            Log.error("Keychain delete de “\(key)” falhou: \(describe(status))", category: "keychain")
        }
    }

    // MARK: - Internos

    private static func baseQuery(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
    }

    /// Mensagem legível do OSStatus — `SecCopyErrorMessageString` existe no macOS
    /// e evita que o log fique só com um número solto.
    private static func describe(_ status: OSStatus) -> String {
        if let msg = SecCopyErrorMessageString(status, nil) as String? {
            return "\(msg) (\(status))"
        }
        return "OSStatus \(status)"
    }
}
