import Foundation
import Security

public protocol SecretStore: Sendable {
    func secret(for id: String) throws -> String?
    func setSecret(_ value: String?, for id: String) throws
}

/// In-memory store for tests and previews.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init(initial: [String: String] = [:]) {
        self.storage = initial
    }

    public func secret(for id: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return storage[id]
    }

    public func setSecret(_ value: String?, for id: String) throws {
        lock.lock(); defer { lock.unlock() }
        if let value, !value.isEmpty {
            storage[id] = value
        } else {
            storage.removeValue(forKey: id)
        }
    }
}

/// Stores model API keys in the macOS Keychain. Keys never touch workspace files or logs.
public final class KeychainSecretStore: SecretStore, @unchecked Sendable {
    private let service: String

    public init(service: String = "dev.sandwork.SandWork") {
        self.service = service
    }

    public func secret(for id: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw SandWorkError.io("读取钥匙串失败（\(status)）")
        }
        guard let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setSecret(_ value: String?, for id: String) throws {
        if value == nil || value?.isEmpty == true {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: id
            ]
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                throw SandWorkError.io("删除钥匙串条目失败（\(status)）")
            }
            return
        }
        let data = Data((value ?? "").utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw SandWorkError.io("写入钥匙串失败（\(addStatus)）")
            }
        } else if updateStatus != errSecSuccess {
            throw SandWorkError.io("更新钥匙串失败（\(updateStatus)）")
        }
    }
}

public enum AIClientFactory {
    public static func makeProvider(config: AIProviderConfig, secretStore: SecretStore) throws -> AIProvider {
        let apiKey = (try? secretStore.secret(for: config.secretID)) ?? nil
        let trimmedBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedBase), let scheme = url.scheme, ["http", "https"].contains(scheme) else {
            throw SandWorkError.providerConfiguration("无效的接口地址：\(config.baseURL)")
        }
        guard !config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SandWorkError.providerConfiguration("请填写模型名称")
        }
        switch config.kind {
        case .openAICompatible:
            // Local endpoints (Ollama, LM Studio) do not require a key.
            return OpenAICompatibleProvider(baseURL: url, model: config.model, apiKey: apiKey)
        case .anthropic:
            guard let apiKey, !apiKey.isEmpty else {
                throw SandWorkError.providerConfiguration("Anthropic 需要填写 API Key")
            }
            return AnthropicProvider(baseURL: url, model: config.model, apiKey: apiKey)
        }
    }
}