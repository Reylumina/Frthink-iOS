import Foundation

/// 服务商在 HTTP 线路上的差异。
///
/// 供应方之间的区别只有四类：思考字段怎么写、是否发送 `stream_options`、
/// 是否要求会话头、端点路径怎么拼。全部收敛在这里，请求体组装与各客户端
/// 只读 `ProviderSetting.requestStyle`，不再各自判断类型、域名或模型名。

// MARK: - 端点

/// 客户端会请求的协议端点。
enum LLMEndpoint: CaseIterable {
    case chatCompletions
    case responses
    case messages
    case models
}

/// 端点路径风格。
enum ProviderEndpointStyle: Equatable {
    /// OpenAI / Anthropic 与大多数兼容网关：端点直接拼在服务地址之后。
    case standard
    /// OpenCode Go：官方按协议族分叉，Chat/Responses 在 `openai` 段，Messages 在 `anthropic` 段。
    case openCodeGo
}

extension ProviderEndpointStyle {
    func path(for endpoint: LLMEndpoint) -> String {
        switch (self, endpoint) {
        case (.standard, .chatCompletions): return "/chat/completions"
        case (.standard, .responses): return "/responses"
        case (.standard, .messages): return "/v1/messages"
        case (.standard, .models): return "/models"

        case (.openCodeGo, .chatCompletions): return "/openai/v1/chat/completions"
        case (.openCodeGo, .responses): return "/openai/v1/responses"
        case (.openCodeGo, .messages): return "/anthropic/v1/messages"
        case (.openCodeGo, .models): return "/v1/models"
        }
    }
}

/// 端点 URL 的唯一拼接入口。
///
/// 负责三件事：去掉尾斜杠、剥掉用户误粘贴的完整端点后缀、按风格拼接路径。
/// URL 合法性与 scheme/host 校验也在这里完成，客户端不再各自重复。
enum ProviderEndpoint {
    static func url(
        baseURL: String,
        style: ProviderEndpointStyle,
        endpoint: LLMEndpoint
    ) throws -> URL {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty else { throw LLMError.badURL(baseURL) }

        let knownPaths = LLMEndpoint.allCases
            .map { style.path(for: $0) }
            .sorted { $0.count > $1.count }
        if let pasted = knownPaths.first(where: { base.hasSuffix($0) }) {
            base.removeLast(pasted.count)
            while base.hasSuffix("/") { base.removeLast() }
        }

        // OpenCode Go 的根地址不带版本段；用户附带 /v1 或协议族前缀时先剥掉。
        if style == .openCodeGo {
            for suffix in ["/openai/v1", "/anthropic/v1", "/v1"] where base.hasSuffix(suffix) {
                base.removeLast(suffix.count)
                break
            }
        }

        var path = style.path(for: endpoint)
        // 标准风格允许服务地址以 /v1 结尾；messages 自带 /v1，避免拼成 /v1/v1。
        if style == .standard, path.hasPrefix("/v1/"), base.hasSuffix("/v1") {
            path.removeFirst("/v1".count)
        }

        let target = base + path
        guard let url = URL(string: target),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty
        else {
            throw LLMError.badURL(target)
        }
        return url
    }
}

// MARK: - 会话

/// OpenCode Go 的路由会话标识。
///
/// 官方要求每个会话发送稳定 ID（`x-opencode-session`），用于路由与提示缓存。
/// 以服务商配置 id 为单位持久化，重建同名服务商会得到新会话。
enum ProviderSession {
    static func identifier(for providerID: String) -> String {
        let key = "opencode.session.\(providerID)"
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: key)
        return value
    }
}

// MARK: - 请求差异

/// 思考开启时，档位在请求体里的表达方式。
enum ReasoningOnStyle: Equatable {
    /// `reasoning_effort: low | high | max`
    case reasoningEffort
    /// `reasoning: { effort: ... }`（OpenRouter）
    case reasoningObject
    /// DeepSeek：`thinking.enabled` + `reasoning_effort`
    case deepSeek
}

/// Anthropic Messages 协议的鉴权头。
enum MessagesAuth: Equatable {
    /// `x-api-key`：Anthropic 原生及各 Claude 兼容网关。
    case xApiKey
    /// `Authorization: Bearer`：MiniMax、OpenDesign 的 Messages 端点。
    case bearer
}

/// 一个供应方的全部线路差异。
struct ProviderRequestStyle {
    var offStyle: ReasoningOffStyle
    var onStyle: ReasoningOnStyle
    var sendsStreamOptions: Bool
    /// 需要发送的会话头名称；OpenCode Go 为 `x-opencode-session`。
    var sessionHeader: String?
    var endpointStyle: ProviderEndpointStyle
    /// Messages 协议使用的鉴权头。
    var messagesAuth: MessagesAuth
}

extension ProviderSetting {
    /// 端点路径风格。OpenCode Go 的官方路径按协议族分叉，其余服务商共用标准拼接。
    var endpointStyle: ProviderEndpointStyle {
        resolvedPreset == .openCodeGo ? .openCodeGo : .standard
    }

    /// 请求线路差异。所有与「哪个服务商」有关的判断都集中在这里。
    var requestStyle: ProviderRequestStyle {
        var style = ProviderRequestStyle(
            offStyle: effectiveReasoningOffStyle,
            onStyle: kind == .openRouter ? .reasoningObject : .reasoningEffort,
            sendsStreamOptions: true,
            sessionHeader: nil,
            endpointStyle: endpointStyle,
            messagesAuth: (resolvedPreset == .miniMax || resolvedPreset == .openDesign)
                ? .bearer
                : .xApiKey
        )

        switch kind {
        case .deepseek:
            // DeepSeek 的关闭状态固定用 thinking.type 表达，不受通用关闭字段设置影响。
            style.offStyle = .thinkingDisabled
            style.onStyle = .deepSeek
            style.sendsStreamOptions = false
        case .openRouter:
            style.onStyle = .reasoningObject
        case .anthropic, .gemini, .openAICompatible:
            break
        }

        if resolvedPreset == .openCodeGo {
            style.sessionHeader = "x-opencode-session"
            style.sendsStreamOptions = false
        }
        return style
    }

    func endpointURL(_ endpoint: LLMEndpoint, baseURL override: String? = nil) throws -> URL {
        try ProviderEndpoint.url(
            baseURL: override ?? baseURLForDisplay,
            style: endpointStyle,
            endpoint: endpoint
        )
    }
}
