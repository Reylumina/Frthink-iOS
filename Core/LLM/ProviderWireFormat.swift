import Foundation

/// 服务商能力档案、思考档位规范与线路差异。

/// 思考能力形态。
enum ThinkingSupport: Equatable {
    /// 离散档位（`levels` 仅包含开启后的有效档位，不含 `.off`）。
    case discrete(levels: [ThinkingLevel], canDisable: Bool)
    /// 仅二元开关（关闭 / 开启，内部用 `.off` / `.high` 表示）。
    case toggle
    /// 不支持思考调节（或由服务端固定管理，客户端不传控制字段）。
    case unsupported

    var selectableLevels: [ThinkingLevel] {
        switch self {
        case .discrete(let levels, let canDisable):
            return canDisable ? [.off] + levels : levels
        case .toggle:
            return [.off, .high]
        case .unsupported:
            return []
        }
    }

    var canDisable: Bool {
        switch self {
        case .discrete(_, let canDisable): return canDisable
        case .toggle, .unsupported: return true
        }
    }

    /// 将任意存储档位归一化到当前能力范围内的有效档位。
    func normalize(_ level: ThinkingLevel) -> ThinkingLevel {
        switch self {
        case .unsupported:
            return .off
        case .toggle:
            return level == .off ? .off : .high
        case .discrete(let levels, let canDisable):
            guard !levels.isEmpty else { return .off }
            if level == .off {
                return canDisable ? .off : levels[0]
            }
            if levels.contains(level) {
                return level
            }
            return levels.min { lhs, rhs in
                let dl = abs(lhs.rank - level.rank)
                let dr = abs(rhs.rank - level.rank)
                return dl != dr ? dl < dr : lhs.rank > rhs.rank
            } ?? levels[0]
        }
    }

    /// 供设置页展示的选项标签。
    func label(for level: ThinkingLevel) -> String {
        if case .toggle = self, level != .off {
            return "开启"
        }
        return level.displayName
    }
}

/// 各协议与服务商在请求体中的思考参数线缆格式。
enum ThinkingWireFormat: Equatable {
    case none
    case openAIChatEffort(emitNoneWhenOff: Bool)
    case openAIResponses
    case openRouterReasoning
    case deepSeekChat
    case glmChat
    case kimiChat
    case qwenChat
    case hunyuanChat
    case anthropicAdaptive
    case anthropicEffortOnly
    case anthropicEnabledToggle
    case geminiThinkingConfig
}

/// 协议级思考互斥约束。
struct ThinkingConstraints: Equatable {
    var forbidsThinkingWithForcedToolChoice: Bool = false
    var forbidsTemperatureWhenThinking: Bool = false
    var alwaysEmitMinimalWhenOff: Bool = false
}

/// 服务商、协议与模型的思考能力档案。
struct ThinkingCapability: Equatable {
    var support: ThinkingSupport
    var wireFormat: ThinkingWireFormat
    var constraints: ThinkingConstraints

    var selectableLevels: [ThinkingLevel] { support.selectableLevels }
    var isSupported: Bool { support != .unsupported }

    func normalize(_ level: ThinkingLevel) -> ThinkingLevel {
        support.normalize(level)
    }

    func label(for level: ThinkingLevel) -> String {
        support.label(for: level)
    }

    /// 设置页档位说明。
    var footnote: String? {
        switch support {
        case .discrete(let levels, false):
            let minLabel = levels.first?.displayName ?? "低"
            return "内置思考模型不可关闭，最低档位为\(minLabel)。"
        case .toggle:
            return "此模型仅支持思考开关，不区分档位。"
        case .unsupported:
            return "此端点由服务端固定控制或不支持思考调节。"
        case .discrete:
            return nil
        }
    }
}

/// 请求侧思考意图。
enum ThinkingIntent: Equatable {
    /// 遵循服务商当前配置（码字机续写、改写等主路径）。
    case inherit
    /// 明确关闭思考（后台抽取、同步、摘要等结构化任务）。
    case disabled
    /// 至少达到指定档位（高推理任务保底）。
    case atLeast(ThinkingLevel)
}

/// 思考配置裁决结果。
struct ResolvedThinking: Equatable {
    var level: ThinkingLevel
    var wireFormat: ThinkingWireFormat
    var constraints: ThinkingConstraints
    var omitThinking: Bool
    var forceThinkingDisabledLiteral: Bool

    var isEnabled: Bool { level != .off }

    var shouldSendTemperature: Bool {
        switch wireFormat {
        case .anthropicAdaptive, .anthropicEffortOnly, .anthropicEnabledToggle:
            return false
        default:
            break
        }
        if isEnabled && constraints.forbidsTemperatureWhenThinking { return false }
        return true
    }

    /// 输出给 Chat Completions / Responses / Anthropic 协议的精确 `effort` 字符串。
    var wireEffort: String {
        guard isEnabled else { return "none" }
        return level.rawValue
    }

    /// 输出给 Gemini `thinkingConfig.thinkingLevel` 的枚举字符串。
    var geminiWireLevel: String {
        switch level {
        case .off: return "MINIMAL"
        case .low: return "LOW"
        case .medium: return "MEDIUM"
        case .high: return "HIGH"
        case .xhigh, .max: return "XHIGH"
        }
    }
}

/// 思考配置裁决器。
enum ThinkingResolver {
    static func resolve(
        intent: ThinkingIntent,
        provider: ProviderSetting,
        forcesTool: Bool = false,
        omitThinking: Bool = false,
        forceThinkingDisabledLiteral: Bool = false
    ) -> ResolvedThinking {
        let capability = provider.thinkingCapability
        if forceThinkingDisabledLiteral || omitThinking {
            return ResolvedThinking(
                level: .off,
                wireFormat: capability.wireFormat,
                constraints: capability.constraints,
                omitThinking: omitThinking,
                forceThinkingDisabledLiteral: forceThinkingDisabledLiteral
            )
        }

        if forcesTool && capability.constraints.forbidsThinkingWithForcedToolChoice {
            return ResolvedThinking(
                level: .off,
                wireFormat: capability.wireFormat,
                constraints: capability.constraints,
                omitThinking: false,
                forceThinkingDisabledLiteral: false
            )
        }

        let desired: ThinkingLevel
        let baseLevel = capability.normalize(provider.thinkingLevel)
        switch intent {
        case .disabled:
            desired = .off
        case .inherit:
            desired = baseLevel
        case .atLeast(let floor):
            desired = baseLevel.rank >= floor.rank ? baseLevel : floor
        }

        let resolvedLevel = capability.normalize(desired)
        return ResolvedThinking(
            level: resolvedLevel,
            wireFormat: capability.wireFormat,
            constraints: capability.constraints,
            omitThinking: false,
            forceThinkingDisabledLiteral: false
        )
    }
}

/// `/models` 接口下发的模型思考能力元数据。
struct RemoteThinkingSpec: Codable, Equatable {
    var supportsReasoning: Bool
    var levels: [ThinkingLevel]?
    var canDisable: Bool?
}

/// 运行时模型能力缓存：持久化 `/models` 接口返回的思考能力（线程安全）。
final class ModelThinkingCache: @unchecked Sendable {
    static let shared = ModelThinkingCache()

    private static let storageKey = "trama.modelThinkingSpecs.v1"
    private let lock = NSLock()
    private var specMap: [String: RemoteThinkingSpec]

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([String: RemoteThinkingSpec].self, from: data) {
            self.specMap = saved
        } else {
            self.specMap = [:]
        }
    }

    func record(providerID: String, model: String, spec: RemoteThinkingSpec) {
        let key = Self.cacheKey(providerID: providerID, model: model)
        lock.lock()
        specMap[key] = spec
        let snapshot = specMap
        lock.unlock()
        if let encoded = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(encoded, forKey: Self.storageKey)
        }
    }

    func spec(providerID: String, model: String) -> RemoteThinkingSpec? {
        let key = Self.cacheKey(providerID: providerID, model: model)
        lock.lock()
        let value = specMap[key]
        lock.unlock()
        return value
    }

    private static func cacheKey(providerID: String, model: String) -> String {
        "\(providerID)|\(model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }
}

/// 从 `/models` 响应提取模型列表并同步匹配思考能力。
enum RemoteModelMetadataExtractor {
    private static let offTokens: Set<String> = ["none", "off", "disabled", "no_think", "minimal"]
    private static let reasoningParamTokens: Set<String> = [
        "reasoning", "include_reasoning", "thinking", "reasoning_effort",
    ]

    static func parseOpenAIStyleModels(from data: Data, providerID: String) throws -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            throw LLMError.decoding("模型列表结构不符合预期")
        }
        return extractList(list, idTransform: { $0["id"] as? String }, providerID: providerID)
    }

    static func parseGeminiModels(from data: Data, providerID: String) throws -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["models"] as? [[String: Any]] else {
            throw LLMError.decoding("模型列表结构不符合预期")
        }
        return extractList(
            list,
            idTransform: { item in
                guard let name = item["name"] as? String else { return nil }
                return name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
            },
            providerID: providerID
        )
    }

    private static func extractList(
        _ items: [[String: Any]],
        idTransform: ([String: Any]) -> String?,
        providerID: String
    ) -> [String] {
        var seen = Set<String>()
        var ids: [String] = []
        for item in items {
            guard let raw = idTransform(item)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { continue }
            if let spec = extractSpec(from: item) {
                ModelThinkingCache.shared.record(providerID: providerID, model: raw, spec: spec)
            }
            if seen.insert(raw).inserted {
                ids.append(raw)
            }
        }
        return ids.sorted()
    }

    static func extractSpec(from item: [String: Any]) -> RemoteThinkingSpec? {
        let capabilities = item["capabilities"] as? [String: Any]
        let thinkingObj = item["thinking"] as? [String: Any]
        let reasoningObj = item["reasoning"] as? [String: Any]

        var supportsReasoning: Bool?
        if let supportedParams = item["supported_parameters"] as? [String], !supportedParams.isEmpty {
            let lowered = Set(supportedParams.map { $0.lowercased() })
            supportsReasoning = !lowered.isDisjoint(with: reasoningParamTokens)
        }
        if supportsReasoning == nil {
            supportsReasoning = firstBool(
                in: [item, capabilities, thinkingObj, reasoningObj],
                keys: ["thinking", "reasoning", "supports_thinking", "supports_reasoning", "supported", "enabled"]
            )
        }

        let rawEfforts = firstStringArray(
            in: [item, capabilities, thinkingObj, reasoningObj],
            keys: ["thinking_levels", "reasoning_efforts", "supported_reasoning_efforts", "levels", "efforts"]
        )

        var parsedLevels: [ThinkingLevel]?
        var canDisable: Bool?
        if let rawEfforts, !rawEfforts.isEmpty {
            let normalized = rawEfforts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            if normalized.contains(where: { offTokens.contains($0) }) {
                canDisable = true
            }
            let levels = Set(normalized.compactMap { ThinkingLevel(rawValue: $0) }.filter { $0 != .off })
            if !levels.isEmpty {
                parsedLevels = levels.sorted { $0.rank < $1.rank }
                supportsReasoning = true
            }
        }

        guard let supports = supportsReasoning else { return nil }
        return RemoteThinkingSpec(supportsReasoning: supports, levels: parsedLevels, canDisable: canDisable)
    }

    private static func firstBool(in dicts: [[String: Any]?], keys: [String]) -> Bool? {
        dicts.lazy.compactMap { $0 }.compactMap { dict in
            keys.lazy.compactMap { dict[$0] as? Bool }.first
        }.first
    }

    private static func firstStringArray(in dicts: [[String: Any]?], keys: [String]) -> [String]? {
        dicts.lazy.compactMap { $0 }.compactMap { dict in
            keys.lazy.compactMap { dict[$0] as? [String] }.first
        }.first
    }
}

/// Anthropic Messages 协议的鉴权头。
enum MessagesAuth: Equatable {
    /// `x-api-key`：Anthropic 原生及各 Claude 兼容网关。
    case xApiKey
    /// `Authorization: Bearer`：MiniMax、OpenDesign 的 Messages 端点。
    case bearer
}

/// 供应方协议线路配置。
struct ProviderRequestStyle {
    var isDeepSeek: Bool
    var sendsStreamOptions: Bool
    /// 需要发送的会话头名称；OpenCode Go 为 `x-opencode-session`。
    var sessionHeader: String?
    /// 是否附带 `X-Session-Affinity`，帮助支持会话亲和的网关命中前缀缓存。
    var sendsSessionAffinity: Bool
    /// 是否允许 `min_p`（仅 OpenRouter 一族）。
    var allowsMinP: Bool
    /// Messages 协议使用的鉴权头。
    var messagesAuth: MessagesAuth
    var thinkingCapability: ThinkingCapability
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
    /// 思考能力档案（优先使用 `/models` 拉取到的模型能力，未返回时按服务商与协议基线）。
    var thinkingCapability: ThinkingCapability {
        var capability: ThinkingCapability
        switch kind {
        case .deepseek:
            capability = ThinkingCapability(
                support: .discrete(levels: [.low, .high, .max], canDisable: true),
                wireFormat: .deepSeekChat,
                constraints: ThinkingConstraints()
            )
        case .anthropic:
            capability = ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh, .max], canDisable: true),
                wireFormat: .anthropicAdaptive,
                constraints: ThinkingConstraints(
                    forbidsThinkingWithForcedToolChoice: true,
                    forbidsTemperatureWhenThinking: true
                )
            )
        case .gemini:
            capability = ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh], canDisable: true),
                wireFormat: .geminiThinkingConfig,
                constraints: ThinkingConstraints(
                    forbidsThinkingWithForcedToolChoice: true,
                    alwaysEmitMinimalWhenOff: true
                )
            )
        case .openRouter:
            capability = ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh, .max], canDisable: true),
                wireFormat: .openRouterReasoning,
                constraints: ThinkingConstraints()
            )
        case .openAICompatible:
            capability = Self.openAICompatibleCapability(
                preset: resolvedPreset ?? .custom,
                wireProtocol: effectiveWireProtocol
            )
        }

        if let spec = ModelThinkingCache.shared.spec(providerID: id, model: resolvedModel) {
            if !spec.supportsReasoning {
                capability.support = .unsupported
                capability.wireFormat = .none
            } else if let levels = spec.levels, !levels.isEmpty {
                let allowOff = spec.canDisable ?? capability.support.canDisable
                capability.support = .discrete(levels: levels, canDisable: allowOff)
            }
        }
        return capability
    }

    /// 请求线路配置。
    var requestStyle: ProviderRequestStyle {
        let deepSeek = kind == .deepseek
        let preset = resolvedPreset
        let bearerMessages = preset == .miniMax || preset == .openDesign

        var style = ProviderRequestStyle(
            isDeepSeek: deepSeek,
            sendsStreamOptions: !deepSeek,
            sessionHeader: nil,
            sendsSessionAffinity: !deepSeek,
            allowsMinP: kind == .openRouter,
            messagesAuth: bearerMessages ? .bearer : .xApiKey,
            thinkingCapability: thinkingCapability
        )

        if preset == .openCodeGo {
            style.sessionHeader = "x-opencode-session"
            style.sendsStreamOptions = false
            style.sendsSessionAffinity = false
        }
        return style
    }

    private static func openAICompatibleCapability(
        preset: OpenAICompatiblePreset,
        wireProtocol: OpenAIWireProtocol
    ) -> ThinkingCapability {
        switch wireProtocol {
        case .anthropicMessages:
            return anthropicModeCapability(for: preset)
        case .responses:
            let levels: [ThinkingLevel] = preset == .grok
                ? [.low, .medium, .high, .xhigh]
                : [.low, .medium, .high, .xhigh, .max]
            return ThinkingCapability(
                support: .discrete(levels: levels, canDisable: true),
                wireFormat: .openAIResponses,
                constraints: ThinkingConstraints(forbidsTemperatureWhenThinking: true)
            )
        case .chatCompletions:
            return chatModeCapability(for: preset)
        }
    }

    private static func anthropicModeCapability(for preset: OpenAICompatiblePreset) -> ThinkingCapability {
        let baseConstraints = ThinkingConstraints(
            forbidsThinkingWithForcedToolChoice: true,
            forbidsTemperatureWhenThinking: true
        )
        switch preset {
        case .miniMax:
            // MiniMax /anthropic/v1/messages 使用 output_config.effort，不可关闭。
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh, .max], canDisable: false),
                wireFormat: .anthropicEffortOnly,
                constraints: baseConstraints
            )
        case .kimi:
            // Kimi /anthropic 端点内置思考默认开启，注入冲突块或关闭开关会报 400。
            return ThinkingCapability(
                support: .unsupported,
                wireFormat: .none,
                constraints: baseConstraints
            )
        case .zai, .qwen, .ollamaCloud:
            // 智谱 / Qwen / Ollama 的 Anthropic 兼容层仅支持基础开关语义，不透传 output_config.effort。
            return ThinkingCapability(
                support: .toggle,
                wireFormat: .anthropicEnabledToggle,
                constraints: baseConstraints
            )
        case .openAI, .hunyuan, .grok, .openCodeGo, .commandCode, .openDesign, .custom:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh, .max], canDisable: true),
                wireFormat: .anthropicAdaptive,
                constraints: baseConstraints
            )
        }
    }

    private static func chatModeCapability(for preset: OpenAICompatiblePreset) -> ThinkingCapability {
        switch preset {
        case .openAI, .openCodeGo, .commandCode, .openDesign:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh, .max], canDisable: true),
                wireFormat: .openAIChatEffort(emitNoneWhenOff: true),
                constraints: ThinkingConstraints()
            )
        case .custom:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh, .max], canDisable: true),
                wireFormat: .openAIChatEffort(emitNoneWhenOff: false),
                constraints: ThinkingConstraints()
            )
        case .grok:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh], canDisable: true),
                wireFormat: .openAIChatEffort(emitNoneWhenOff: true),
                constraints: ThinkingConstraints()
            )
        case .miniMax:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh, .max], canDisable: false),
                wireFormat: .openAIChatEffort(emitNoneWhenOff: false),
                constraints: ThinkingConstraints()
            )
        case .zai:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .high, .max], canDisable: false),
                wireFormat: .glmChat,
                constraints: ThinkingConstraints()
            )
        case .kimi:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .high, .max], canDisable: false),
                wireFormat: .kimiChat,
                constraints: ThinkingConstraints()
            )
        case .qwen:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh], canDisable: true),
                wireFormat: .qwenChat,
                constraints: ThinkingConstraints()
            )
        case .hunyuan:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .max], canDisable: true),
                wireFormat: .hunyuanChat,
                constraints: ThinkingConstraints()
            )
        case .ollamaCloud:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .max], canDisable: true),
                wireFormat: .openAIChatEffort(emitNoneWhenOff: true),
                constraints: ThinkingConstraints()
            )
        }
    }
}
