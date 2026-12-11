import Foundation

/// LLM 供应方。Android 端是一个 Kotlin enum，字符串常量在 DEX 里是
/// `DEEPSEEK` / `OPENROUTER` / `OPENAI_COMPATIBLE` / `CUSTOM_OPENAI_COMPATIBLE`。
///
/// 后两者行为一致，都是「OpenAI 兼容的任意端点」，这里合为一个 case。
enum ProviderKind: String, Codable, CaseIterable, Identifiable {
    case deepseek = "DEEPSEEK"
    case openRouter = "OPENROUTER"
    case anthropic = "ANTHROPIC"
    case gemini = "GEMINI"
    case openAICompatible = "OPENAI_COMPATIBLE"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .openRouter: return "OpenRouter"
        case .anthropic: return "Claude"
        case .gemini: return "Gemini"
        case .openAICompatible: return "自定义服务商"
        }
    }

    /// 设置页的服务商图标。OpenRouter 用分叉表示路由，OpenAI 兼容用机架。
    var symbolName: String {
        switch self {
        case .deepseek: return "sparkles"
        case .openRouter: return "arrow.triangle.branch"
        case .anthropic: return "sparkle"
        case .gemini: return "wand.and.stars.inverse"
        case .openAICompatible: return "server.rack"
        }
    }

    /// 官方品牌标的 asset 名；OpenAI 兼容默认回落到 OpenAI 图标。
    var logoAssetName: String? {
        logoAssetName(forBaseURL: nil)
    }

    /// 按协议与服务地址解析品牌图标（兼容标准 API 与各家 Token/Coding Plan 地址）。
    func logoAssetName(forBaseURL baseURL: String?) -> String? {
        switch self {
        case .deepseek: return "ProviderDeepSeek"
        case .openRouter: return "ProviderOpenRouter"
        case .anthropic: return "ProviderAnthropic"
        case .gemini: return "ProviderGemini"
        case .openAICompatible:
            return Self.matchedBrandAsset(for: baseURL) ?? "ProviderOpenAI"
        }
    }

    private static func matchedBrandAsset(for baseURL: String?) -> String? {
        guard let raw = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return nil
        }
        // 有合法 host 时只匹配 host，避免代理路径里出现 `/openai/`、`/claude/` 误判。
        let host = URL(string: raw)?.host?.lowercased() ?? ""
        let target = host.isEmpty ? raw : host

        let rules: [(keywords: [String], asset: String)] = [
            (["moonshot", "kimi"], "ProviderKimi"),
            (["z.ai", "bigmodel.cn", "zhipuai"], "ProviderZai"),
            (["hunyuan", "huanyuan", "lkeap.cloud.tencent", "tencentcloudapi"], "ProviderHuanyuan"),
            (["dashscope", "qwen"], "ProviderQwen"),
            (["minimaxi", "minimax"], "ProviderMiniMax"),
            (["opencode.ai", "opencode"], "ProviderOpenCode"),
            (["commandcode", "command-code"], "ProviderCommandCode"),
            (["opendesign", "open-design"], "ProviderOpenDesign"),
            (["ollama"], "ProviderOllama"),
            (["generativelanguage.googleapis", "aiplatform.googleapis", "gemini"], "ProviderGemini"),
            (["x.ai", "grok"], "ProviderGrok"),
            (["openai.com", "openai"], "ProviderOpenAI"),
        ]
        for rule in rules where rule.keywords.contains(where: { target.contains($0) }) {
            return rule.asset
        }
        return nil
    }

    /// 默认服务地址。
    var defaultBaseURL: String {
        switch self {
        case .deepseek: return "https://api.deepseek.com"
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .anthropic: return "https://api.anthropic.com"
        case .gemini: return "https://generativelanguage.googleapis.com"
        case .openAICompatible: return ""
        }
    }

    /// 新建供应方时的默认模型。
    var defaultModel: String {
        ModelCatalog.latest(for: self) ?? ""
    }
}

/// 「OpenAI 兼容」服务的显式预设，替代仅靠 URL 猜测厂商的做法。
enum OpenAICompatiblePreset: String, Codable, CaseIterable, Identifiable, Hashable {
    case custom
    case openAI
    case kimi
    case zai
    case qwen
    case miniMax
    case hunyuan
    case grok
    case ollamaCloud
    case openCodeGo
    case commandCode
    case openDesign

    var id: String { rawValue }

    var title: String {
        switch self {
        case .custom: return "自定义"
        case .openAI: return "OpenAI"
        case .kimi: return "Kimi"
        case .zai: return "智谱 Z.ai"
        case .qwen: return "通义千问"
        case .miniMax: return "MiniMax"
        case .hunyuan: return "腾讯混元"
        case .grok: return "Grok"
        case .ollamaCloud: return "Ollama Cloud"
        case .openCodeGo: return "OpenCode Go"
        case .commandCode: return "Command Code"
        case .openDesign: return "OpenDesign"
        }
    }

    /// 预设支持的各协议端点。键集合即支持的协议集合，地址即该协议的 API 根。
    var endpoints: [OpenAIWireProtocol: String] {
        switch self {
        case .custom:
            return [:]
        case .openAI:
            return [
                .chatCompletions: "https://api.openai.com/v1",
                .responses: "https://api.openai.com/v1",
            ]
        case .kimi:
            return [
                .chatCompletions: "https://api.moonshot.cn/v1",
                .anthropicMessages: "https://api.moonshot.cn/anthropic",
            ]
        case .zai:
            return [
                .chatCompletions: "https://open.bigmodel.cn/api/paas/v4",
                .anthropicMessages: "https://open.bigmodel.cn/api/anthropic",
            ]
        case .qwen:
            return [
                .chatCompletions: "https://dashscope.aliyuncs.com/compatible-mode/v1",
                .anthropicMessages: "https://dashscope.aliyuncs.com/apps/anthropic",
            ]
        case .miniMax:
            return [
                .chatCompletions: "https://api.minimaxi.com/v1",
                .anthropicMessages: "https://api.minimaxi.com/anthropic",
            ]
        case .hunyuan:
            return [.chatCompletions: "https://api.hunyuan.cloud.tencent.com/v1"]
        case .grok:
            return [
                .chatCompletions: "https://api.x.ai/v1",
                .responses: "https://api.x.ai/v1",
            ]
        case .ollamaCloud:
            return [
                .chatCompletions: "https://ollama.com/v1",
                .anthropicMessages: "https://ollama.com/v1",
            ]
        case .openCodeGo:
            return [
                .chatCompletions: "https://opencode.ai/inference/go/openai/v1",
                .responses: "https://opencode.ai/inference/go/openai/v1",
                .anthropicMessages: "https://opencode.ai/inference/go/anthropic/v1",
            ]
        case .commandCode:
            return [
                .chatCompletions: "https://api.commandcode.ai/provider/v1",
                .responses: "https://api.commandcode.ai/provider/v1",
                .anthropicMessages: "https://api.commandcode.ai/provider/v1",
            ]
        case .openDesign:
            return [
                .chatCompletions: "https://amr-link.open-design.ai/v1",
                .responses: "https://amr-link.open-design.ai/v1",
                .anthropicMessages: "https://amr-link.open-design.ai/v1",
            ]
        }
    }

    var defaultBaseURL: String {
        endpoints[.chatCompletions] ?? ""
    }

    var defaultModel: String {
        self == .openCodeGo ? "deepseek-v4.1-flash" : ""
    }

    /// 各预设对应的官方品牌图标资源名。
    var logoAssetName: String {
        switch self {
        case .custom, .openAI: return "ProviderOpenAI"
        case .kimi: return "ProviderKimi"
        case .zai: return "ProviderZai"
        case .qwen: return "ProviderQwen"
        case .miniMax: return "ProviderMiniMax"
        case .hunyuan: return "ProviderHuanyuan"
        case .grok: return "ProviderGrok"
        case .ollamaCloud: return "ProviderOllama"
        case .openCodeGo: return "ProviderOpenCode"
        case .commandCode: return "ProviderCommandCode"
        case .openDesign: return "ProviderOpenDesign"
        }
    }

    /// 根据当前服务地址反推匹配的预设，未命中预设域名则视为「自定义」。
    static func match(baseURL: String) -> OpenAICompatiblePreset {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return .custom }
        let host = URL(string: trimmed)?.host?.lowercased() ?? trimmed
        for preset in allCases where preset != .custom {
            guard let presetHost = URL(string: preset.defaultBaseURL)?.host?.lowercased(),
                  host == presetHost || host.hasSuffix("." + presetHost)
            else { continue }
            // OpenCode 同一主机下按量付费（Zen）与订阅（Go）路径不同，只有 /go 段归 Go。
            if preset == .openCodeGo, !trimmed.contains("/go") { continue }
            return preset
        }
        return .custom
    }

    var defaultReasoningOffStyle: ReasoningOffStyle {
        switch self {
        case .zai, .kimi:
            return .thinkingDisabled
        case .qwen:
            return .enableThinkingFalse
        case .openAI, .grok, .openCodeGo:
            return .reasoningEffortNone
        case .custom, .miniMax, .hunyuan, .ollamaCloud, .commandCode, .openDesign:
            return .none
        }
    }

    /// 预设支持的底层协议矩阵，由端点表推导。
    var supportedWireProtocols: [OpenAIWireProtocol] {
        if self == .custom { return OpenAIWireProtocol.allCases }
        return OpenAIWireProtocol.allCases.filter { endpoints[$0] != nil }
    }

    func baseURL(for protocolKind: OpenAIWireProtocol) -> String {
        endpoints[protocolKind] ?? defaultBaseURL
    }

    /// 模型列表固定走 Chat 根地址；部分服务的 Anthropic 前缀不提供 `/models`。
    var modelsBaseURL: String {
        defaultBaseURL
    }
}

/// 自定义服务商使用的底层接口协议：支持 Chat Completions、Responses API 与 Anthropic Messages。
enum OpenAIWireProtocol: String, Codable, CaseIterable, Identifiable, Hashable {
    case chatCompletions
    case responses
    case anthropicMessages

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chatCompletions: return "Chat Completions"
        case .responses: return "Responses API"
        case .anthropicMessages: return "Anthropic Messages"
        }
    }
}

/// 思考档位。关闭时不发任何推理参数。
enum ThinkingLevel: String, Codable, CaseIterable, Identifiable, Hashable {
    case off
    case low
    case high
    case max

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "关闭"
        case .low: return "低"
        case .high: return "高"
        case .max: return "最高"
        }
    }

    var rank: Int {
        switch self {
        case .off: return 0
        case .low: return 1
        case .high: return 2
        case .max: return 3
        }
    }
}

/// 历史思维链在多轮对话中的回灌策略（对齐 SillyTavern Reasoning Context 机制）。
enum ReasoningContextPolicy: String, Codable, CaseIterable, Identifiable, Hashable {
    /// 不回灌历史轮次思维链，仅保留当前轮思考（最省上下文、防止长历史文风跑偏）。
    case none
    /// 仅回灌最近 2 轮助手回复的思维链（兼顾连续推理与 KV Cache 稳定）。
    case recentTwo
    /// 全部回灌。
    case all

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return "不回灌历史"
        case .recentTwo: return "最近 2 轮"
        case .all: return "全部保留"
        }
    }
}

/// 「关闭思考」时向服务端声明禁用推理的字段策略。
///
/// 不提供给用户选择，按服务商与预设自动匹配（见 `effectiveReasoningOffStyle`）。
enum ReasoningOffStyle: String, Codable, CaseIterable, Identifiable, Hashable {
    /// 不发送推理字段；未知自定义端点的默认值。
    case none
    /// OpenAI / DeepSeek / OpenCode 网关：`reasoning_effort: "none"`。
    case reasoningEffortNone
    /// DeepSeek / 兼容网关：`thinking: {"type": "disabled"}`。
    case thinkingDisabled
    /// OpenAI 兼容 / OpenRouter 一族：`reasoning: {"enabled": false}`。
    case reasoningDisabled
    /// vLLM、Qwen 这类本地/自建服务：`enable_thinking: false`。
    case enableThinkingFalse

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return "不发送"
        case .reasoningEffortNone: return "reasoning_effort = none"
        case .thinkingDisabled: return "thinking.type = disabled"
        case .reasoningDisabled: return "reasoning.enabled = false"
        case .enableThinkingFalse: return "enable_thinking = false"
        }
    }
}

/// 单个供应方的配置。API Key 不进这个结构，单独存 Keychain。
struct ProviderSetting: Identifiable, Codable, Hashable {
    var id: String
    var kind: ProviderKind
    var baseURL: String
    var model: String
    var temperature: Double
    var maxTokens: Int
    var stream: Bool
    var enabled: Bool
    /// 兼容用布尔开关（仅迁移回退用）。
    var thinking: Bool?
    /// 思考档位；nil 时回落到 `thinking`。
    var thinkingLevel: ThinkingLevel?
    /// 绑定的自定义服务商端点，nil 时按地址反推。
    var preset: OpenAICompatiblePreset?
    /// 自定义服务商使用的接口协议；nil 等同 `.chatCompletions`。
    var wireProtocol: OpenAIWireProtocol?

    init(
        id: String = UUID().uuidString,
        kind: ProviderKind,
        baseURL: String? = nil,
        model: String? = nil,
        temperature: Double = 0.2,
        maxTokens: Int = 30000,
        stream: Bool = true,
        enabled: Bool = true,
        thinking: Bool? = nil,
        thinkingLevel: ThinkingLevel? = nil,
        preset: OpenAICompatiblePreset? = nil,
        wireProtocol: OpenAIWireProtocol? = nil
    ) {
        self.id = id
        self.kind = kind
        self.preset = preset
        let protocolKind = wireProtocol ?? .chatCompletions
        self.baseURL = baseURL ?? preset?.baseURL(for: protocolKind) ?? kind.defaultBaseURL
        let presetModel = preset?.defaultModel ?? ""
        self.model = model ?? (presetModel.isEmpty ? kind.defaultModel : presetModel)
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.stream = stream
        self.enabled = enabled
        self.thinking = thinking
        self.thinkingLevel = thinkingLevel
        self.wireProtocol = wireProtocol
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try c.decode(ProviderKind.self, forKey: .kind)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        let decodedPreset = try? c.decodeIfPresent(OpenAICompatiblePreset.self, forKey: .preset)
        let decodedProtocol = try? c.decodeIfPresent(OpenAIWireProtocol.self, forKey: .wireProtocol)
        self.preset = decodedPreset
        self.wireProtocol = decodedProtocol

        let storedBase = (try? c.decode(String.self, forKey: .baseURL)) ?? ""
        let protocolKind = decodedProtocol ?? .chatCompletions
        self.baseURL = storedBase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (decodedPreset?.baseURL(for: protocolKind) ?? kind.defaultBaseURL)
            : storedBase

        let storedModel = (try? c.decode(String.self, forKey: .model)) ?? ""
        if storedModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let presetModel = decodedPreset?.defaultModel ?? ""
            self.model = presetModel.isEmpty ? kind.defaultModel : presetModel
        } else {
            self.model = storedModel
        }

        self.temperature = (try? c.decode(Double.self, forKey: .temperature)) ?? 0.2
        self.maxTokens = (try? c.decode(Int.self, forKey: .maxTokens)) ?? 30000
        self.stream = (try? c.decode(Bool.self, forKey: .stream)) ?? true
        self.enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        self.thinking = try? c.decodeIfPresent(Bool.self, forKey: .thinking)
        self.thinkingLevel = try? c.decodeIfPresent(ThinkingLevel.self, forKey: .thinkingLevel)
    }

    /// 解析当前生效的自定义服务商端点；非该类型返回 nil。
    var resolvedPreset: OpenAICompatiblePreset? {
        guard kind == .openAICompatible else { return nil }
        return preset ?? OpenAICompatiblePreset.match(baseURL: baseURLForDisplay)
    }

    /// 当前生效的底层接口协议（按各服务商支持的协议矩阵校验）。
    var effectiveWireProtocol: OpenAIWireProtocol {
        guard let wireProtocol, supportedWireProtocols.contains(wireProtocol) else {
            return .chatCompletions
        }
        return wireProtocol
    }

    /// 列表与编辑页展示用名称：绑定具名端点时显示端点名称。
    var displayTitle: String {
        if kind == .openAICompatible, let resolved = resolvedPreset, resolved != .custom {
            return resolved.title
        }
        return kind.displayName
    }

    var effectiveThinkingLevel: ThinkingLevel {
        if let thinkingLevel { return thinkingLevel }
        return thinking == true ? .high : .off
    }

    private static let inferredOffStyleRules: [(keywords: [String], style: ReasoningOffStyle)] = [
        (["deepseek", "glm", "kimi", "moonshot"], .thinkingDisabled),
        (["qwen"], .enableThinkingFalse),
        (["gpt-", "grok"], .reasoningEffortNone),
    ]

    /// 关闭思考时发什么字段。
    ///
    /// 按服务商类型 → 具名预设 → 未知端点的模型名推断自动匹配。
    var effectiveReasoningOffStyle: ReasoningOffStyle {
        if kind == .deepseek { return .thinkingDisabled }
        if kind == .openRouter { return .reasoningEffortNone }
        if let preset = resolvedPreset, preset != .custom {
            return preset.defaultReasoningOffStyle
        }
        let lowerModel = resolvedModel.lowercased()
        if let matched = Self.inferredOffStyleRules.first(where: { rule in
            rule.keywords.contains(where: { lowerModel.contains($0) })
        }) {
            return matched.style
        }
        return .none
    }

    var baseURLForDisplay: String {
        baseURL.isEmpty ? kind.defaultBaseURL : baseURL
    }

    /// 真正要发出去的模型名。
    ///
    /// 模型字段留空时依次回退到预设缺省模型、服务商目录中的最新模型。
    var resolvedModel: String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let preset = resolvedPreset, !preset.defaultModel.isEmpty {
            return preset.defaultModel
        }
        return ModelCatalog.latest(for: kind) ?? ""
    }

    /// 模型列表统一走预设的 Chat 根地址；自建代理沿用当前地址。
    var modelsBaseURL: String {
        if let preset = resolvedPreset, preset != .custom, usesPresetDefaults(preset) {
            return preset.modelsBaseURL
        }
        return baseURLForDisplay
    }

    /// 实际发起请求的 API 根地址。
    ///
    /// 具名预设且地址未被用户改动时，按当前协议从预设端点表取地址，
    /// 避免界面字段与协议切换不同步；用户自填的代理地址原样使用。
    var wireBaseURL: String {
        switch kind {
        case .deepseek:
            return effectiveWireProtocol == .anthropicMessages
                ? "https://api.deepseek.com/anthropic"
                : "https://api.deepseek.com"
        case .openAICompatible:
            if let preset = resolvedPreset, preset != .custom, usesPresetDefaults(preset) {
                return preset.baseURL(for: effectiveWireProtocol)
            }
            return baseURLForDisplay
        case .openRouter, .anthropic, .gemini:
            return baseURLForDisplay
        }
    }

    private func usesPresetDefaults(_ preset: OpenAICompatiblePreset) -> Bool {
        let current = baseURLForDisplay
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !current.isEmpty else { return true }
        return preset.endpoints.values.contains {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .caseInsensitiveCompare(current) == .orderedSame
        }
    }

    /// 是否在用已弃用的历史别名。
    var usesDeprecatedModel: Bool {
        ModelCatalog.isDeprecated(resolvedModel)
    }

    /// OpenCode Go 网关不声明原生只读工具，走本地检索回填。
    var disablesNativeTools: Bool {
        resolvedPreset == .openCodeGo
    }

    /// 判断服务地址是否为本地回环地址（本地服务免填 API Key）。
    static func isLoopbackBaseURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let host = URL(string: trimmed)?.host?.lowercased() else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    /// 本地回环端点免填 API Key，其余远程端点要求非空 Key。
    var requiresAPIKey: Bool {
        !Self.isLoopbackBaseURL(baseURLForDisplay)
    }

    /// 当前服务商允许选择的底层协议。
    var supportedWireProtocols: [OpenAIWireProtocol] {
        switch kind {
        case .deepseek:
            return [.chatCompletions, .anthropicMessages]
        case .openAICompatible:
            return (resolvedPreset ?? .custom).supportedWireProtocols
        case .openRouter, .anthropic, .gemini:
            return [.chatCompletions]
        }
    }

    /// 切换底层协议时自动迁移已知默认地址，绝不覆写用户手写代理地址。
    mutating func applyWireProtocol(_ next: OpenAIWireProtocol) {
        let previous = effectiveWireProtocol
        wireProtocol = next
        guard previous != next else { return }

        let current = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if kind == .deepseek {
            let chatDefault = "https://api.deepseek.com"
            let anthropicDefault = "https://api.deepseek.com/anthropic"
            if current.isEmpty || current.caseInsensitiveCompare(chatDefault) == .orderedSame
                || current.caseInsensitiveCompare(anthropicDefault) == .orderedSame {
                baseURL = next == .anthropicMessages ? anthropicDefault : chatDefault
            }
            return
        }
        if kind == .openAICompatible, let preset = resolvedPreset, preset != .custom {
            let prevDefault = preset.baseURL(for: previous)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let nextDefault = preset.baseURL(for: next)
            if current.isEmpty || current.caseInsensitiveCompare(prevDefault) == .orderedSame {
                baseURL = nextDefault
            }
        }
    }

    /// 设置页展示用的平台名。用启发式，和请求分支无关
    /// （`L1/U2.java:1011-1021`）。
    var platformDisplayName: String {
        let url = baseURLForDisplay.lowercased()
        if url.contains("deepseek") { return "DeepSeek" }
        if url.isEmpty { return "未知 API" }
        return "OpenAI 兼容"
    }
}

/// 设置页「外观」里的主题选择。原版是跟随系统 / 浅色 / 深色三选一。
enum AppTheme: String, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// 设置页「外观」里的纸感主题（三套差异化色相：暖米 / 冷瓷 / 青竹，同步联动深色展墙）。
enum LightPaperTheme: String, Codable, CaseIterable, Identifiable {
    /// 燕麦暖纸（默认）：温润燕麦纸底 + 珊瑚朱砂。
    case oatPaper
    /// 晨雾瓷白：清冽冷瓷蓝白底 + 普鲁士蓝。
    case porcelain
    /// 松烟青纸（rawValue 沿用 `ochreGazette` 保持配置向后兼容）：淡竹青纸底 + 松石墨绿。
    case ochreGazette

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .oatPaper: return "燕麦暖纸"
        case .porcelain: return "晨雾瓷白"
        case .ochreGazette: return "松烟青纸"
        }
    }
}

/// 全局设置。落盘到 `Application Support/Trama/settings.json`。
struct AppSettings: Codable {
    var providers: [ProviderSetting]
    var activeProviderID: String
    /// 语料收集库开关（提示词里有「启用语料收集库用于写作」）。
    var corpusEnabled: Bool
    /// 译文分段的 `owner` 字段，用于把本机数据与导入数据隔开。
    var ownerID: String
    /// 关闭流式时走一次性请求。
    var streamByDefault: Bool
    /// 宇宙层：跨项目共享的设定。
    var universeEntries: [UniverseEntry]
    /// 当前书项目启用的宇宙条目集合（单项目配置保存在 ProjectPayload 中，
    /// 此处存储全局启用的默认集合）。
    var enabledUniverseEntryIDs: [String]

    // MARK: 提示词集成管理器

    /// 全局预设（P03）。正文原样注入，不加任何前后缀。
    var globalPreset: String
    /// 去 AI 味规则（P05）。渲染成「用户确认的写作偏好：\n<内容>」。
    var aiFlavorRules: String
    /// 出厂默认去 AI 味规则。
    static let defaultAIFlavorRules: String = """
    去AI味约束
    1. 对话：控制对白比例，非正面交锋以动作、神态与叙述推进为主；避免连续三轮以上无动作承托的一问一答，不借人物台词硬塞背景，能以画面和细节传达的信息不必说破。
    2. 语感：避免“我的意思是”“哦，得了吧”等翻译腔表达；减少被动句、冗长定语与连续“的/地”修饰，优先以连贯动词与自然汉语语序推进。
    3. 数字与量词：除必要设定与账目外，避免“两秒”“半寸”等机械精确刻度，亦勿反复堆砌“片刻、半晌、微微、两下、几步”等陈旧模糊词，以具体动作与环境变化交代时间与距离。
    4. 断句：避免“没停、没躲”“不退、不避”“快、准、狠”等刻意堆砌紧张感的破碎短句，使句长随场景节奏自然变化，保持行文连贯。
    5. 心理：避免“他感到一阵复杂的情绪”“空气仿佛凝固了”等抽离画面的总结式旁白，以具体举动、感官细节与即时反应呈现内心变化。
    """
    /// 是否在末尾注入「尾段风格锚定」（保留该字段以兼容既有配置解码）。
    var reinforceStyleAtTail: Bool
    /// 采纳正文后是否在后台静默运行 Sleep-Time 状态与伏笔同步子 Agent。
    var sleepTimeStateSync: Bool
    /// 后台检测到换场或叙事层切换时，自动收起前场正文与旧气泡（保留本地历史并可一键还原）。
    var autoSceneContextPruning: Bool
    /// 历史思维链回灌策略。
    var reasoningContextPolicy: ReasoningContextPolicy
    /// 是否按注意力/关键词动态激活人物卡与事件卡（含 3 轮 Sticky 黏性）。
    var dynamicContextActivation: Bool
    /// 是否在码字机续写中允许模型主动调用原生只读回查工具（实验性；默认关闭，由本地 BM25F 预检单轮直出）。
    var enableWriterReadOnlyTools: Bool
    /// 技能列表（P04）。启用的每条渲染成 `# <技能名>\n<内容>`。
    var skills: [Skill]
    /// 语料收集库。原版存 `universe-corpus-v1.enc`，库可以嵌套；这里平铺多库。
    var corpusLibraries: [CorpusLibrary]

    // MARK: 外观

    /// 主题。设置页用 `.preferredColorScheme` 立刻生效。
    var theme: AppTheme
    /// 浅色纸感杂志主题（同时联动暗黑策展深色态的暖墨与印章强调色）。
    var lightPaperTheme: LightPaperTheme
    /// 正文字号（pt）。写作台、阅读页渲染正文时读它；设置页负责写入和预览。
    var bodyFontSize: Double

    // MARK: 全局模型响应

    /// 默认采样温度。新建供应方、或点「应用到当前供应方」时用。
    var defaultTemperature: Double
    /// 默认最大输出 token。
    var defaultMaxTokens: Int

    // MARK: 长上下文预算

    /// 长上下文预算的出厂值；存档合并与备份摘要据此判断是否被改过。
    static let defaultInputBudgetTokens = 32_768
    static let defaultReservedOutputTokens = 30_000

    /// 上下文窗口大小（token）。默认按 `TokenEstimator.contextWindow(for:)` 的
    /// 估计值；用户改过就以这里的值为准。
    var contextWindowTokens: Int
    /// 输入预算。原版 `input_budget_tokens`，出厂 32768。
    var inputBudgetTokens: Int
    /// 给输出预留的 token。预算 = 窗口 − 预留 − 安全余量。
    var reservedOutputTokens: Int

    // MARK: 界面

    /// 把界面动画限制到 60 帧（省电、降发热）。
    var limitAnimationFrameRate: Bool
    /// 触感反馈。
    var hapticsEnabled: Bool

    // MARK: 用量

    /// 累计 token 消耗（估算）。
    var tokenUsageTotal: Int
    /// 「翻译模型」：翻译任务单独指定一个供应方；空串表示复用当前供应方。
    var translationProviderID: String
    /// 「世界更新模型」：为自动世界更新与档案提取单独指定供应方，留空则复用当前供应方。
    var narrativeSyncProviderID: String
    /// 「摘要模型」：空串表示复用当前供应方的模型。
    var summaryModel: String
    /// 「世界建立」：改写 P18「世界建立要求」的正文；空串表示用出厂值。
    var worldBuildInstruction: String
    /// 「剧情归纳预设」：改写 P19 素材归纳的正文；空串表示用出厂值。
    var plotOutlineInstruction: String
    /// 「仿写归纳预设」：改写 P19 素材归纳的正文；空串表示用出厂值。
    var imitationInstruction: String
    /// 自动对话摘要（APK `autoConversationSummary`）。
    var autoConversationSummary: Bool
    /// 摘要触发阈值（百分比）。
    var conversationSummaryThresholdPercent: Int
    /// 摘要时排除助手历史（APK `excludeAssistantChatHistory`）。
    var excludeAssistantChatHistory: Bool

    init(
        providers: [ProviderSetting]? = nil,
        activeProviderID: String = "",
        corpusEnabled: Bool = false,
        ownerID: String = "",
        streamByDefault: Bool = true,
        universeEntries: [UniverseEntry] = [],
        enabledUniverseEntryIDs: [String] = [],
        theme: AppTheme = .system,
        lightPaperTheme: LightPaperTheme = .oatPaper,
        bodyFontSize: Double = 17,
        defaultTemperature: Double = 0.2,
        defaultMaxTokens: Int = 30000,
        contextWindowTokens: Int = 0,
        inputBudgetTokens: Int = AppSettings.defaultInputBudgetTokens,
        reservedOutputTokens: Int = AppSettings.defaultReservedOutputTokens,
        limitAnimationFrameRate: Bool = false,
        hapticsEnabled: Bool = true,
        tokenUsageTotal: Int = 0,
        translationProviderID: String = "",
        narrativeSyncProviderID: String = "",
        summaryModel: String = "",
        worldBuildInstruction: String = "",
        plotOutlineInstruction: String = "",
        imitationInstruction: String = "",
        autoConversationSummary: Bool = false,
        conversationSummaryThresholdPercent: Int = 95,
        excludeAssistantChatHistory: Bool = false,
        globalPreset: String = "",
        aiFlavorRules: String = AppSettings.defaultAIFlavorRules,
        skills: [Skill]? = nil,
        corpusLibraries: [CorpusLibrary] = [],
        reinforceStyleAtTail: Bool = true,
        sleepTimeStateSync: Bool = true,
        autoSceneContextPruning: Bool = true,
        reasoningContextPolicy: ReasoningContextPolicy = .none,
        dynamicContextActivation: Bool = true,
        enableWriterReadOnlyTools: Bool = false
    ) {
        let defaults = providers ?? ProviderKind.allCases.map { ProviderSetting(kind: $0) }
        self.providers = defaults
        self.activeProviderID = activeProviderID.isEmpty
            ? (defaults.first?.id ?? "")
            : activeProviderID
        self.corpusEnabled = corpusEnabled
        self.ownerID = ownerID.isEmpty ? UUID().uuidString : ownerID
        self.streamByDefault = streamByDefault
        self.universeEntries = universeEntries
        self.enabledUniverseEntryIDs = enabledUniverseEntryIDs
        self.theme = theme
        self.lightPaperTheme = lightPaperTheme
        self.bodyFontSize = bodyFontSize
        self.defaultTemperature = defaultTemperature
        self.defaultMaxTokens = defaultMaxTokens
        self.contextWindowTokens = contextWindowTokens
        self.inputBudgetTokens = inputBudgetTokens
        self.reservedOutputTokens = reservedOutputTokens
        self.limitAnimationFrameRate = limitAnimationFrameRate
        self.hapticsEnabled = hapticsEnabled
        self.tokenUsageTotal = tokenUsageTotal
        self.translationProviderID = translationProviderID
        self.narrativeSyncProviderID = narrativeSyncProviderID
        self.summaryModel = summaryModel
        self.worldBuildInstruction = worldBuildInstruction
        self.plotOutlineInstruction = plotOutlineInstruction
        self.imitationInstruction = imitationInstruction
        self.autoConversationSummary = autoConversationSummary
        self.conversationSummaryThresholdPercent = conversationSummaryThresholdPercent
        self.excludeAssistantChatHistory = excludeAssistantChatHistory
        self.globalPreset = globalPreset
        self.aiFlavorRules = aiFlavorRules
        self.skills = skills ?? Skill.defaults
        self.corpusLibraries = corpusLibraries
        self.reinforceStyleAtTail = reinforceStyleAtTail
        self.sleepTimeStateSync = sleepTimeStateSync
        self.autoSceneContextPruning = autoSceneContextPruning
        self.reasoningContextPolicy = reasoningContextPolicy
        self.dynamicContextActivation = dynamicContextActivation
        self.enableWriterReadOnlyTools = enableWriterReadOnlyTools
    }

    /// 提示词能用的预算：上下文窗口 − 预留输出，再留一成安全空间。
    ///
    /// `TokenEstimator.trimTail(_:toTokens:)` 直接吃这个值；下限 1024 防止把
    /// 窗口/预留填反了以后算出负数。
    var promptBudgetTokens: Int {
        let model = activeProvider?.resolvedModel ?? ""
        let plan = try? PromptBudget.make(
            settings: self,
            model: model,
            contextWindowOverride: contextWindowTokens > 0 ? contextWindowTokens : nil
        )
        return plan?.effectiveInputBudget ?? max(1_024, inputBudgetTokens)
    }

    var activeProvider: ProviderSetting? {
        providers.first { $0.id == activeProviderID } ?? providers.first
    }

    /// 本书实际注入的宇宙条目：全局启用与本书勾选，两者缺一不可。
    func enabledUniverseEntries(for projectEntryIDs: [String]) -> [UniverseEntry] {
        let selected = Set(projectEntryIDs)
        return universeEntries.filter { $0.enabled && selected.contains($0.id) }
    }

    /// 兼容早期设置文件：缺失字段按默认值回填。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 存档里没有 providers（Android 备份）时解成空数组，交给
        // `Archive.mergeSettings` 保留本机列表；在这里造默认供应方
        // 会产生新 UUID，Keychain 里的 Key 再也对不上。
        providers = (try? c.decode([ProviderSetting].self, forKey: .providers)) ?? []
        activeProviderID = (try? c.decode(String.self, forKey: .activeProviderID)) ?? ""
        corpusEnabled = (try? c.decode(Bool.self, forKey: .corpusEnabled)) ?? false
        ownerID = (try? c.decode(String.self, forKey: .ownerID)) ?? UUID().uuidString
        streamByDefault = (try? c.decode(Bool.self, forKey: .streamByDefault)) ?? true
        universeEntries = (try? c.decode([UniverseEntry].self, forKey: .universeEntries)) ?? []
        enabledUniverseEntryIDs =
            (try? c.decode([String].self, forKey: .enabledUniverseEntryIDs)) ?? []
        theme = (try? c.decode(AppTheme.self, forKey: .theme)) ?? .system
        lightPaperTheme = (try? c.decode(LightPaperTheme.self, forKey: .lightPaperTheme)) ?? .oatPaper
        bodyFontSize = (try? c.decode(Double.self, forKey: .bodyFontSize)) ?? 17
        defaultTemperature = (try? c.decode(Double.self, forKey: .defaultTemperature)) ?? 0.2
        defaultMaxTokens = (try? c.decode(Int.self, forKey: .defaultMaxTokens)) ?? 30000
        contextWindowTokens =
            (try? c.decode(Int.self, forKey: .contextWindowTokens)) ?? 0
        inputBudgetTokens =
            (try? c.decode(Int.self, forKey: .inputBudgetTokens))
            ?? AppSettings.defaultInputBudgetTokens
        reservedOutputTokens =
            (try? c.decode(Int.self, forKey: .reservedOutputTokens))
            ?? AppSettings.defaultReservedOutputTokens
        limitAnimationFrameRate =
            (try? c.decode(Bool.self, forKey: .limitAnimationFrameRate)) ?? false
        hapticsEnabled = (try? c.decode(Bool.self, forKey: .hapticsEnabled)) ?? true
        tokenUsageTotal = (try? c.decode(Int.self, forKey: .tokenUsageTotal)) ?? 0
        translationProviderID =
            (try? c.decode(String.self, forKey: .translationProviderID)) ?? ""
        narrativeSyncProviderID =
            (try? c.decode(String.self, forKey: .narrativeSyncProviderID)) ?? ""
        summaryModel = (try? c.decode(String.self, forKey: .summaryModel)) ?? ""
        worldBuildInstruction =
            (try? c.decode(String.self, forKey: .worldBuildInstruction)) ?? ""
        plotOutlineInstruction =
            (try? c.decode(String.self, forKey: .plotOutlineInstruction)) ?? ""
        imitationInstruction =
            (try? c.decode(String.self, forKey: .imitationInstruction)) ?? ""
        autoConversationSummary =
            (try? c.decode(Bool.self, forKey: .autoConversationSummary)) ?? false
        conversationSummaryThresholdPercent =
            (try? c.decode(Int.self, forKey: .conversationSummaryThresholdPercent)) ?? 95
        excludeAssistantChatHistory =
            (try? c.decode(Bool.self, forKey: .excludeAssistantChatHistory)) ?? false
        globalPreset = (try? c.decode(String.self, forKey: .globalPreset)) ?? ""
        aiFlavorRules = (try? c.decode(String.self, forKey: .aiFlavorRules)) ?? AppSettings.defaultAIFlavorRules
        skills = (try? c.decode([Skill].self, forKey: .skills)) ?? Skill.defaults
        corpusLibraries =
            (try? c.decode([CorpusLibrary].self, forKey: .corpusLibraries)) ?? []
        reinforceStyleAtTail =
            (try? c.decode(Bool.self, forKey: .reinforceStyleAtTail)) ?? true
        sleepTimeStateSync =
            (try? c.decode(Bool.self, forKey: .sleepTimeStateSync)) ?? true
        autoSceneContextPruning =
            (try? c.decode(Bool.self, forKey: .autoSceneContextPruning)) ?? true
        reasoningContextPolicy =
            (try? c.decode(ReasoningContextPolicy.self, forKey: .reasoningContextPolicy))
            ?? .none
        dynamicContextActivation =
            (try? c.decode(Bool.self, forKey: .dynamicContextActivation)) ?? true
        enableWriterReadOnlyTools =
            (try? c.decode(Bool.self, forKey: .enableWriterReadOnlyTools)) ?? false
        if activeProviderID.isEmpty, let first = providers.first {
            activeProviderID = first.id
        }
    }
}
