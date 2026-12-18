import Foundation

/// 将世界资料与正文按规格 §1 的顺序组装为 messages。
///
/// **装配顺序决定上下文语义**：§1 中声明的 14 行顺序为标准装配逻辑，调整顺序将改变模型行为。
/// 逐条对应关系见 `writingBlocks(_:)` 里的注释。
enum PromptComposer {

    // MARK: - §1 主写作请求的块顺序

    /// 规格 §1 的 14 行顺序表（第 13 行由调用方追加、第 14 行是历史消息，不在这里）。
    ///
    /// 返回顺序：1 项目补充指令 → 2 全局预设 → 3 技能 → 4 审查规则 → 5 宇宙世界书
    /// → 6 仿写模板 → 7 剧情梗概 → 8 语料 → 9 世界书词条 → 10 人物卡
    /// → 11 长期规则摘要 → 12 正文。
    static func writingBlocks(_ assembly: PromptAssembly) -> [PromptBlock] {
        var blocks: [PromptBlock] = []

        // 1 · assistant:project:<projectId> · 智能体指令 · 本书写作助手补充指令 · P02
        if !assembly.projectAssistantInstruction.isEmpty {
            blocks.append(PromptBlock(
                key: "assistant:project:" + assembly.projectID,
                category: .agentPrompt,
                title: "本书写作助手补充指令",
                body: PromptLibrary.render(PromptLibrary.projectAssistantTemplate, [
                    "本书写作助手补充指令正文": assembly.projectAssistantInstruction,
                ])
            ))
        }

        // 2 · preset:global · 全局预设 · 全局预设 · P03
        // P03 没有独立字面量：正文就是用户填写的预设原文，不加任何前后缀。
        if !assembly.globalPreset.isEmpty {
            blocks.append(PromptBlock(
                key: "preset:global",
                category: .preset,
                title: "全局预设",
                body: assembly.globalPreset
            ))
        }

        // 3 · skill:<skillId> · 技能 · 技能：<名称> · P04
        for skill in assembly.skills {
            blocks.append(PromptBlock(
                key: "skill:" + skill.id,
                category: .skill,
                title: "技能：" + skill.name,
                body: PromptLibrary.render(PromptLibrary.skillBlockTemplate, [
                    "技能名": skill.name,
                    "技能内容": skill.content,
                ]),
                hasOwnHeading: true
            ))
        }

        // 4 · preference:style · 技能 · 全局审查规则 · P05
        if !assembly.aiFlavorRules.isEmpty {
            blocks.append(PromptBlock(
                key: "preference:style",
                category: .skill,
                title: "全局审查规则",
                body: PromptLibrary.render(PromptLibrary.stylePreferenceTemplate, [
                    "aiFlavorRules": assembly.aiFlavorRules,
                ])
            ))
        }

        // 5 · universe:<universeId> · 世界资料 · <宇宙名> · P06
        for universe in assembly.universes {
            blocks.append(PromptBlock(
                key: "universe:" + universe.id,
                category: .worldbook,
                title: universe.name,
                body: PromptLibrary.render(PromptLibrary.universeBlockTemplate, [
                    "宇宙名": universe.name,
                    "内容": universe.content,
                ]),
                hasOwnHeading: true
            ))
        }

        // 6 · world:imitation-template · 世界资料 · 本书仿写模板 · P07
        if !assembly.imitationTemplate.isEmpty {
            blocks.append(PromptBlock(
                key: "world:imitation-template",
                category: .worldbook,
                title: "本书仿写模板",
                body: PromptLibrary.render(PromptLibrary.imitationTemplateBlockTemplate, [
                    "仿写模板正文": assembly.imitationTemplate,
                ])
            ))
        }

        // 7 · world:plot-outline · 世界资料 · 剧情梗概 · P08
        if !assembly.plotOutline.isEmpty {
            blocks.append(PromptBlock(
                key: "world:plot-outline",
                category: .worldbook,
                title: "剧情梗概",
                body: PromptLibrary.render(PromptLibrary.plotOutlineBlockTemplate, [
                    "剧情梗概正文": assembly.plotOutline,
                ])
            ))
        }

        // 8 · corpus:<libraryId>:<entryId> · 世界资料 · <语料库名> · <条目名> · P09
        // 「每个库最多 10 条」是取数规则，由调用方裁剪。
        for entry in assembly.corpus {
            blocks.append(PromptBlock(
                key: "corpus:" + entry.libraryID + ":" + entry.entryID,
                category: .worldbook,
                title: entry.libraryName + " · " + entry.entryName,
                body: PromptLibrary.render(PromptLibrary.corpusEntryBlockTemplate, [
                    "语料库名": entry.libraryName,
                    "条目名": entry.entryName,
                    "分类": entry.category,
                    "原句": entry.text,
                ]),
                hasOwnHeading: true
            ))
        }

        // 9 · worldbook:<entryId> · 世界资料 · <词条名> · P10
        // APK 不做空正文过滤（`U2.java:769-777`）：空内容也发 `# 标题` 块。
        for entry in assembly.worldbooks {
            blocks.append(PromptBlock(
                key: "worldbook:" + entry.id,
                category: .worldbook,
                title: entry.name,
                body: PromptLibrary.render(PromptLibrary.worldbookBlockTemplate, [
                    "词条名": entry.name,
                    "词条内容": entry.content,
                ]),
                hasOwnHeading: true
            ))
        }

        // 11 · summary:conversation:<hash前12> · 对话历史 · 长期规则摘要 · P12（locked）
        if !assembly.conversationSummary.isEmpty {
            blocks.append(PromptBlock(
                key: "summary:conversation:" + shortHash(assembly.conversationSummary),
                category: .chatHistory,
                title: "长期规则摘要",
                body: PromptLibrary.render(PromptLibrary.longTermRulesLogBlockTemplate, [
                    "长期规则日志正文": assembly.conversationSummary,
                ]),
                locked: true
            ))
        }

        // 12 · body:authoritative · 正文 · 本书正文（<范围>） · P13
        // 永远在人物卡与长期规则之后、历史消息之前；正文为空时整块不出现。
        if !assembly.body.isEmpty {
            blocks.append(PromptBlock(
                key: "body:authoritative",
                category: .authoritativeBody,
                title: "本书正文（" + assembly.bodyRange.label + "）",
                body: PromptLibrary.render(PromptLibrary.authoritativeBodyTemplate, [
                    "范围": assembly.bodyRange.label,
                    "正文": assembly.body,
                ])
            ))
        }

        return blocks
    }

    /// 把块拼成 system 侧文本。块之间用空行隔开。
    static func systemPrompt(from blocks: [PromptBlock]) -> String {
        blocks.map(\.rendered).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    // MARK: - 工具

    /// 获取末尾 `limit` 个码点（对应 P16 的 2000 字上下文注入）。
    static func codePointTail(_ text: String, limit: Int) -> String {
        let scalars = Array(text.unicodeScalars)
        let drop = max(0, scalars.count - limit)
        guard drop > 0 else { return text }
        var result = ""
        result.unicodeScalars.append(contentsOf: scalars[drop...])
        return result
    }

    /// 块键里的「哈希前 12 位」。
    ///
    /// Android 端具体哈希算法未明确声明（该值仅用于块唯一标识，不进入提示词文本），此处采用
    /// FNV-1a 64 位截取前 12 位十六进制字符，保证同段文本在同设备上的哈希稳定性。
    static func shortHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(String(hash, radix: 16).prefix(12))
    }

    // MARK: - 历史消息

    /// `ChatMessage` → `LLMMessage`：空内容丢弃，角色直映射，并按策略附带思维链。
    /// 写请求组装与上下文占用估算共用这一份规则。
    static func llmMessages(
        from messages: [ChatMessage],
        reasoningPolicy: ReasoningContextPolicy = .all
    ) -> [LLMMessage] {
        var assistantIndices: [Int] = []
        for (idx, msg) in messages.enumerated()
        where msg.role == .assistant && msg.contextMode == .normal {
            if !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                assistantIndices.append(idx)
            }
        }
        let keptReasoningIndices: Set<Int>
        switch reasoningPolicy {
        case .none:
            keptReasoningIndices = []
        case .recentTwo:
            // 按固定步长（4 轮）成批淘汰早期思维链，避免每轮就地修改 N-2 历史消息破坏 DeepSeek/Kimi/GLM KV 前缀缓存。
            let stride = 4
            let cutoff = (max(0, assistantIndices.count - 2) / stride) * stride
            keptReasoningIndices = Set(assistantIndices[cutoff...])
        case .all:
            keptReasoningIndices = Set(assistantIndices)
        }

        return messages.enumerated().compactMap { index, message -> LLMMessage? in
            let outgoingContent: String
            let outgoingReasoning: String?
            switch message.contextMode {
            case .excluded:
                return nil
            case .summaryOnly:
                let summary = message.prunedSummary.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !summary.isEmpty else { return nil }
                outgoingContent = "[前情摘要：\(summary)]"
                outgoingReasoning = nil
            case .normal:
                let content = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !content.isEmpty else { return nil }
                outgoingContent = content
                outgoingReasoning = keptReasoningIndices.contains(index) ? message.reasoning : nil
            }

            switch message.role {
            case .user:
                return LLMMessage.user(outgoingContent)
            case .assistant:
                return LLMMessage.assistant(outgoingContent, reasoningContent: outgoingReasoning)
            case .system:
                return LLMMessage.system(outgoingContent)
            }
        }
    }
}


