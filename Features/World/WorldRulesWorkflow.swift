import Foundation

/// 长期写作规则：读取 P12 日志，按 P54/P55 增量整理。
@MainActor
enum WorldRulesWorkflow {

    struct RulesOutcome {
        let updated: Bool

        var summary: String {
            updated ? "长期规则已更新。" : "长期规则没有变化。"
        }
    }

    // MARK: - 长期规则

    static func updateLongTermRules(
        session: ProjectSession,
        store: AppStore,
        sourceMessages: [ChatMessage]? = nil
    ) async throws -> RulesOutcome {
        let selected: [ChatMessage]
        if let sourceMessages {
            selected = sourceMessages
        } else {
            selected = Self.pendingUserMessages(
                session.payload.messages,
                summarized: session.payload.world.summarizedMessageIDs
            )
        }
        let recentMessages = selected
            .map { $0.content.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !recentMessages.isEmpty else {
            // 过滤已生成摘要的会话轮次，避免重复处理。
            throw WorldRunError(
                message: session.payload.messages.contains { $0.role == .user }
                    ? "没有新的用户消息可整理；已经整理过的对话不会重复发送。"
                    : "还没有可整理的用户消息。先在码字机里提出写作要求，再来更新长期规则。"
            )
        }

        let context: WorldRequestContext
        do {
            context = try WorldRequestContext.makeForNarrativeSync(store: store)
        } catch let error as LLMError {
            switch error {
            case .notConfigured, .missingAPIKey:
                throw WorldRunError(message: "摘要未发送：尚未配置云 API。")
            default:
                throw WorldRunError(message: "摘要未发送：\(error.localizedDescription)")
            }
        }
        // 已统一使用「世界更新模型」；仅在未单独配置世界更新模型且遗留填有摘要模型时做向后兼容覆写。
        var provider = context.provider
        let legacySummaryModel = store.settings.summaryModel
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if store.settings.narrativeSyncProviderID.isEmpty, !legacySummaryModel.isEmpty {
            provider.model = legacySummaryModel
        }
        let workspace = session.ensureNarrativeState(
            settingsCorpusLibraries: store.settings.corpusLibraries
        )
        let activeDirectives = workspace.currentState().directiveLedger.activeDirectives
        let existingRulesLog = activeDirectives
            .map { $0.verbatimText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let messages = PromptComposer.longTermRulesMessages(
            existingLog: existingRulesLog.isEmpty ? session.payload.world.longTermRules : existingRulesLog,
            recentUserMessages: recentMessages
        )
        let budget: PromptBudget
        do {
            budget = try PromptBudget.make(
                settings: store.settings,
                model: provider.resolvedModel
            )
        } catch {
            throw WorldRunError(message: error.localizedDescription)
        }
        let firstTokens = TokenEstimator.estimate(recentMessages[0])
        if firstTokens > budget.effectiveInputBudget {
            throw WorldRunError(
                message: "首条待整理消息超过摘要预算：单条 \(firstTokens) token，上限 \(budget.effectiveInputBudget) token；没有发送请求。"
            )
        }
        let estimated = TokenEstimator.estimate(messages: messages)
        if estimated > budget.effectiveInputBudget {
            throw WorldRunError(
                message: "摘要请求超过预算：估算 \(estimated) token，上限 \(budget.effectiveInputBudget) token；没有发送请求。"
            )
        }
        let raw: String
        do {
            raw = try await context.complete(
                messages,
                provider: provider,
                failOnLength: true,
                thinking: false
            )
        } catch let error as LLMError {
            if error.isLLMCancellation { throw CancellationError() }
            if case .truncated = error {
                throw WorldRunError(message: "摘要达到模型输出上限，未替换现有摘要。")
            }
            throw WorldRunError(message: "摘要未更新：\(error.localizedDescription)")
        } catch {
            if error.isLLMCancellation { throw CancellationError() }
            throw WorldRunError(message: "摘要未更新：\(error.localizedDescription)")
        }
        // 校验取消状态：任务被中断时放弃写入并终止流程。
        try Task.checkCancellation()

        let rawTrimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty else {
            throw WorldRunError(
                message: "长期规则更新返回了空响应。",
                rawResponse: raw
            )
        }
        if Self.isNoAdditions(rawTrimmed) {
            return RulesOutcome(updated: false)
        }
        let text = rawTrimmed == "暂无长期规则。" ? "" : rawTrimmed
        guard text != existingRulesLog else {
            return RulesOutcome(updated: false)
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        // 先写副本：取消时连副本都不回写，摘要、历史版本和更新时间都不动。
        var world = session.payload.world
        switch Self.applyRulesResult(
            text,
            selected: selected,
            now: now,
            cancelled: Task.isCancelled,
            world: &world
        ) {
        case .cancelled:
            // 检查之后才到的取消：同样按「已停止」上报，不落盘。
            throw CancellationError()
        case .unchanged:
            return RulesOutcome(updated: false)
        case .updated:
            session.payload.world = world
            let existingSet = Set(
                session.ensureNarrativeState(settingsCorpusLibraries: store.settings.corpusLibraries)
                    .currentState()
                    .directiveLedger
                    .activeDirectives
                    .map { $0.verbatimText.trimmingCharacters(in: .whitespacesAndNewlines) }
            )
            let newLines = text
                .components(separatedBy: .newlines)
                .map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: #"^[-*•·\d\.\)\s]+"#, with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                .filter { $0.count >= 4 && !existingSet.contains($0) }
            if !newLines.isEmpty {
                let directiveDeltas = newLines.map { line in
                    AuthorDirectiveDelta(
                        action: .add,
                        directive: AuthorDirective(
                            scope: .global,
                            verbatimText: line,
                            priority: .hard,
                            sourceTurnID: "long_term_rules_sync"
                        )
                    )
                }
                _ = try? session.commitNarrativeDelta(
                    PlotNodeDelta(directiveDeltas: directiveDeltas),
                    summary: "整理长期规则",
                    settingsCorpusLibraries: store.settings.corpusLibraries
                )
            }
            session.scheduleSave()
            return RulesOutcome(updated: true)
        }
    }

    /// 模型明确回复「无新增」时原样不动，避免把「无需更新」误写进规则账本。
    static func isNoAdditions(_ raw: String) -> Bool {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。！!.,， "))
        return stripped == "无新增" || stripped == "无需更新" || stripped == "无变化"
    }

    // MARK: - 写回

    /// 一次规则更新的写回结果。
    enum RulesCommit: Equatable {
        case updated
        case unchanged
        /// 用户在等请求期间点了停止：结果丢弃，摘要与历史版本都不动。
        case cancelled
    }

    /// 把模型输出写回世界书。
    ///
    /// 当 `cancelled` 为 true 时放弃修改并返回 `.cancelled`，防止已取消任务写入历史快照。
    static func applyRulesResult(
        _ text: String,
        selected: [ChatMessage],
        now: Int64,
        cancelled: Bool,
        world: inout WorldBook
    ) -> RulesCommit {
        guard !cancelled else { return .cancelled }
        let keys = selected.map {
            SummaryKey.messageKey(id: $0.id, content: $0.content)
        }
        return world.applySummaryUpdate(content: text, newKeys: keys, now: now)
            ? .updated
            : .unchanged
    }

    // MARK: - 输入

    /// 提取尚未生成摘要的用户消息列表，与自动摘要逻辑保持一致，避免重复生成历史版本。
    static func pendingUserMessages(
        _ messages: [ChatMessage],
        summarized: [String],
        limit: Int = 12
    ) -> [ChatMessage] {
        let done = Set(summarized)
        return Array(
            messages
                .filter { $0.role == .user && !done.contains($0.id) }
                .suffix(limit)
        )
    }

}
