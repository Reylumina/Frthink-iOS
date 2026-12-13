import Foundation

/// 服务商在 HTTP 线路上的差异。
///
/// 供应方之间的区别收敛在这里：思考字段怎么写（严格对齐各家官方文档支持档位）、
/// 是否发送 `stream_options`、是否要求会话头、是否附带会话亲和头、是否接受 `min_p`。
/// 请求体组装与各客户端只读 `ProviderSetting.requestStyle`。

/// 思考开启时，各服务商在 Chat Completions 请求体中的线缆表达方式。
enum ReasoningOnStyle: Equatable {
    /// OpenAI / OpenCode Go / 自定义：`reasoning_effort: low | medium | high | xhigh | max`
    case reasoningEffort
    /// xAI Grok：`reasoning_effort: low | medium | high | xhigh`（最高为 `xhigh`，不接受 `max`）
    case grok
    /// OpenRouter：`reasoning: { effort: low | medium | high | xhigh | max }`
    case reasoningObject
    /// DeepSeek：`thinking: { type: "enabled" }` + `reasoning_effort: low | high | max`
    case deepSeek
    /// 智谱 GLM-5.3+：`thinking: { type: "enabled" }` + `reasoning_effort: low | high | max`（不支持 `disabled`）
    case glm
    /// Moonshot Kimi K3+：顶层 `reasoning_effort: low | high | max`
    case kimi
    /// 通义千问 Qwen：`enable_thinking: true`
    case enableThinkingTrue
}

/// Anthropic Messages 协议的鉴权头。
enum MessagesAuth: Equatable {
    /// `x-api-key`：Anthropic 原生及各 Claude 兼容网关。
    case xApiKey
    /// `Authorization: Bearer`：MiniMax、OpenDesign 的 Messages 端点。
    case bearer
}

/// 单供应方协议线路差异配置。
struct ProviderRequestStyle {
    var isDeepSeek: Bool
    var offStyle: ReasoningOffStyle
    var onStyle: ReasoningOnStyle
    var sendsStreamOptions: Bool
    /// 需要发送的会话头名称；OpenCode Go 为 `x-opencode-session`。
    var sessionHeader: String?
    /// 是否附带 `X-Session-Affinity`，帮助支持会话亲和的网关命中前缀缓存。
    var sendsSessionAffinity: Bool
    /// 是否允许 `min_p`（仅 OpenRouter 一族）。
    var allowsMinP: Bool
    /// Messages 协议使用的鉴权头。
    var messagesAuth: MessagesAuth

    /// 将统一思考档位映射为该服务商官方支持的精确 `effort` 线缆值。
    func wireEffort(for level: ThinkingLevel) -> String {
        switch onStyle {
        case .deepSeek, .glm, .kimi:
            // DeepSeek / GLM-5.3+ / Kimi K3+ 官方支持 low / high / max 三档。
            switch level {
            case .off, .low: return "low"
            case .medium, .high, .xhigh: return "high"
            case .max: return "max"
            }
        case .grok:
            // xAI Grok 4.7 最高为 xhigh，不接受 max。
            switch level {
            case .off: return "none"
            case .low: return "low"
            case .medium: return "medium"
            case .high: return "high"
            case .xhigh, .max: return "xhigh"
            }
        case .reasoningEffort, .reasoningObject, .enableThinkingTrue:
            return level == .off ? "none" : level.rawValue
        }
    }
}

/// OpenCode Go 的路由会话标识。
enum ProviderSession {
    static func identifier(for providerID: String) -> String {
        let key = "opencode.session.\(providerID)"
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: key)
        return value
    }
}

extension ProviderSetting {
    /// 请求线路差异。所有与「哪个服务商」有关的判断都集中在这里。
    var requestStyle: ProviderRequestStyle {
        let deepSeek = kind == .deepseek
        let preset = resolvedPreset
        let bearerMessages = preset == .miniMax || preset == .openDesign

        let onStyle: ReasoningOnStyle
        if deepSeek {
            onStyle = .deepSeek
        } else if kind == .openRouter {
            onStyle = .reasoningObject
        } else if preset == .qwen {
            onStyle = .enableThinkingTrue
        } else if preset == .zai {
            onStyle = .glm
        } else if preset == .kimi {
            onStyle = .kimi
        } else if preset == .grok {
            onStyle = .grok
        } else {
            onStyle = .reasoningEffort
        }

        var style = ProviderRequestStyle(
            isDeepSeek: deepSeek,
            offStyle: deepSeek ? .thinkingDisabled : effectiveReasoningOffStyle,
            onStyle: onStyle,
            sendsStreamOptions: !deepSeek,
            sessionHeader: nil,
            sendsSessionAffinity: !deepSeek,
            allowsMinP: kind == .openRouter,
            messagesAuth: bearerMessages ? .bearer : .xApiKey
        )

        if preset == .openCodeGo {
            style.sessionHeader = "x-opencode-session"
            style.sendsStreamOptions = false
            style.sendsSessionAffinity = false
        }
        return style
    }
}
