import Foundation

public struct ModelOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String? = nil) {
        self.id = id
        self.displayName = displayName ?? id
    }
}

/// Discovers available models for ChatGPT subscriptions and OpenAI-compatible / Ollama endpoints.
public enum ModelCatalogService {
    public static func fetchAvailableModels(config: AIConfig) async -> [ModelOption] {
        switch config.authMode {
        case .chatGPT:
            return (try? await ChatGPTService.shared.models()) ?? []
        case .apiKey:
            let fetched = await fetchRemoteModels(baseURL: config.baseURL, apiKey: config.apiKey)
            if !fetched.isEmpty { return fetched }
            if config.baseURL.contains("deepseek") {
                return [ModelOption(id: "deepseek-chat"), ModelOption(id: "deepseek-reasoner")]
            }
            return [ModelOption(id: config.model)]
        }
    }

    private static func fetchRemoteModels(baseURL: String, apiKey: String) async -> [ModelOption] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))

        if let url = URL(string: "\(base)/models") {
            var request = URLRequest(url: url)
            request.timeoutInterval = 12
            if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            if let (data, resp) = try? await URLSession.shared.data(for: request),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                struct ModelsResp: Decodable {
                    struct Item: Decodable {
                        let id: String
                        let name: String?
                    }
                    let data: [Item]
                }
                if let decoded = try? JSONDecoder().decode(ModelsResp.self, from: data),
                   !decoded.data.isEmpty {
                    return decoded.data.prefix(60).map { ModelOption(id: $0.id, displayName: $0.name ?? $0.id) }
                }
            }
        }

        if base.contains("localhost:11434") || base.contains("127.0.0.1:11434"),
           let url = URL(string: "http://localhost:11434/api/tags"),
           let (data, resp) = try? await URLSession.shared.data(from: url),
           let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
            struct OllamaTags: Decodable {
                struct Tag: Decodable { let name: String }
                let models: [Tag]
            }
            if let decoded = try? JSONDecoder().decode(OllamaTags.self, from: data) {
                return decoded.models.map { ModelOption(id: $0.name) }
            }
        }

        return []
    }
}
