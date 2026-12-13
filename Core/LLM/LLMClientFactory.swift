import Foundation

/// 多协议 LLM 客户端路由工厂：
/// 从 `AppStore` 拆出服务商地址补全、Loopback 免 Key 鉴权校验与四端协议分发，降低全局状态类耦合。
enum LLMClientFactory {

    static func makeClient(
        for rawProvider: ProviderSetting?,
        apiKey: String,
        onUsage: (@Sendable (LLMUsageRecord) -> Void)? = nil
    ) throws -> any LLMClient {
        guard let provider = rawProvider else {
            throw LLMError.notConfigured
        }
        let baseURL = provider.wireBaseURL
        guard !baseURL.isEmpty else {
            throw LLMError.badURL(provider.baseURL)
        }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider.requiresAPIKey, trimmedKey.isEmpty {
            throw LLMError.missingAPIKey(provider.displayTitle)
        }

        switch provider.kind {
        case .anthropic:
            return AnthropicClient(
                baseURL: baseURL,
                apiKey: trimmedKey,
                provider: provider,
                onUsage: onUsage
            )
        case .gemini:
            return GeminiClient(
                baseURL: baseURL,
                apiKey: trimmedKey,
                provider: provider,
                onUsage: onUsage
            )
        case .openAICompatible:
            switch provider.effectiveWireProtocol {
            case .chatCompletions:
                return OpenAICompatibleClient(
                    baseURL: baseURL,
                    apiKey: trimmedKey,
                    provider: provider,
                    onUsage: onUsage
                )
            case .responses:
                return OpenAIResponsesClient(
                    baseURL: baseURL,
                    apiKey: trimmedKey,
                    provider: provider,
                    onUsage: onUsage
                )
            case .anthropicMessages:
                return AnthropicClient(
                    baseURL: baseURL,
                    apiKey: trimmedKey,
                    provider: provider,
                    onUsage: onUsage
                )
            }
        case .deepseek:
            if provider.effectiveWireProtocol == .anthropicMessages {
                return AnthropicClient(
                    baseURL: baseURL,
                    apiKey: trimmedKey,
                    provider: provider,
                    onUsage: onUsage
                )
            }
            return OpenAICompatibleClient(
                baseURL: baseURL,
                apiKey: trimmedKey,
                provider: provider,
                onUsage: onUsage
            )
        case .openRouter:
            return OpenAICompatibleClient(
                baseURL: baseURL,
                apiKey: trimmedKey,
                provider: provider,
                onUsage: onUsage
            )
        }
    }
}
