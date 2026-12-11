import Foundation

/// 服务商在 HTTP 线路上的差异。
///
/// 供应方之间的区别只有这几类：思考字段怎么写、是否发送 `stream_options`、
/// 是否要求会话头、是否附带会话亲和头、是否接受 `min_p`。
/// 全部收敛在这里，请求体组装与各客户端只读 `ProviderSetting.requestStyle`。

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
        var style = ProviderRequestStyle(
            isDeepSeek: deepSeek,
            // DeepSeek 的关闭状态固定用 thinking.type 表达，不受通用关闭字段设置影响。
            offStyle: deepSeek ? .thinkingDisabled : effectiveReasoningOffStyle,
            onStyle: deepSeek
                ? .deepSeek
                : (kind == .openRouter ? .reasoningObject : .reasoningEffort),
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
