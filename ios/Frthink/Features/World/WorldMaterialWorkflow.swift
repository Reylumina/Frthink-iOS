import Foundation

/// 素材归纳：从正文已归纳偏移继续，产出事件卡和文风笔记。
/// 与 `WorldWorkflow`（世界刷新/人物卡）分开，避免两套职责互相牵连。
@MainActor
enum WorldMaterialWorkflow {

    struct EventOutcome {
        let added: Int
        let updated: Int
        let total: Int
        /// 多次解析失败被跳过的段数。
        var skippedChunks: Int = 0

        var summary: String {
            let skipNote = skippedChunks > 0
                ? "另有 \(skippedChunks) 段多次解析失败已跳过。"
                : ""
            if added == 0 && updated == 0 {
                return "本轮没有新的剧情事件。" + skipNote
            }
            var parts: [String] = []
            if added > 0 { parts.append("新增 \(added) 张事件卡") }
            if updated > 0 { parts.append("补充 \(updated) 张事件卡") }
            return "事件卡抽取完成：" + parts.joined(separator: "，") + "。现在共 \(total) 张。" + skipNote
        }
    }

    struct NotesOutcome {
        let updated: Bool
        /// 多次失败被跳过的段数。
        var skippedChunks: Int = 0

        var summary: String {
            let base = updated
                ? "文风笔记已追加。"
                : "本轮没有发现新规则；已有模板和人物卡未被删除或覆盖。"
            return skippedChunks > 0
                ? base + "另有 \(skippedChunks) 段多次失败已跳过。"
                : base
        }
    }

    // MARK: - 事件卡

    static func extractEvents(
        session: ProjectSession,
        store: AppStore,
        progress: @escaping @MainActor (Int, Int) -> Void = { _, _ in }
    ) async throws -> EventOutcome {
        let manuscript = session.manuscript
        guard !manuscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorldRunError(message: "当前正文为空，无法抽取事件卡。")
        }

        let key = "plot-events"
        let offset = Self.materialStart(manuscript, key: key, world: session.payload.world)
        let ns = manuscript as NSString
        guard offset < ns.length else {
            return EventOutcome(added: 0, updated: 0, total: session.payload.world.events.count)
        }
        let context = try WorldRequestContext.make(store: store)
        // 无法解析预算时仍允许抽取：P53 仅作为只读基线，缺省时降级为不附加既有事件上下文。
        let budget = try? PromptBudget.make(
            settings: store.settings,
            model: context.provider.resolvedModel
        )
        let tail = ns.substring(from: offset)
        let isLargeBook = manuscript.unicodeScalars.count >= 500_000
        // 段预算不再固定 3000：用户把输入预算设小的时候，整段连同基线会直接超窗。
        let chunkTokenBudget = budget.map {
            min(3_000, max(512, $0.effectiveInputBudget / 4))
        } ?? 3_000
        let chunks: [String]
        if isLargeBook {
            let prefix = await Task.detached(priority: .userInitiated) {
                Self.largeBookPrefix(tail, budget: budget)
            }.value
            chunks = prefix.isEmpty ? [] : [prefix]
        } else {
            let allChunks = await Task.detached(priority: .userInitiated) {
                // 剧情素材从已归纳偏移继续，无重叠，最多 256 段。
                WorldDigest.chunks(of: tail, tokenBudget: chunkTokenBudget, overlapTokens: 0)
                    .map(\.text)
            }.value
            chunks = Array(allChunks.prefix(256))
        }
        guard !chunks.isEmpty else {
            return EventOutcome(added: 0, updated: 0, total: session.payload.world.events.count)
        }
        var added = 0
        var updated = 0
        var consumed = 0
        var skippedChunks = 0
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            progress(index + 1, chunks.count)
            var events: [EventCard] = []
            do {
                events = try await Self.extractEventChunk(
                    session: session, context: context, budget: budget, chunk: chunk
                )
            } catch let error as WorldRunError {
                // 与人物链同一逃生策略：拆半重试一次，仍败跳过本段并推进 consumed，
                // 不再死锁在同一段；网络/鉴权类错误照常整批中断。
                guard Self.isRetriable(error) else { throw error }
                if chunk.unicodeScalars.count > 200 {
                    do {
                        for half in WorldWorkflow.splitHalfTexts(chunk) {
                            events += try await Self.extractEventChunk(
                                session: session, context: context, budget: budget, chunk: half.text
                            )
                        }
                    } catch let retryError as WorldRunError where Self.isRetriable(retryError) {
                        events = []
                        skippedChunks += 1
                    }
                } else {
                    skippedChunks += 1
                }
            }
            consumed += (chunk as NSString).length
            if !events.isEmpty {
                let result = WorldMerge.mergeEvents(
                    existing: session.payload.world.events,
                    incoming: events
                )
                session.payload.world.events = result.cards
                added += result.added
                updated += result.updated
            }
            // 每段完成即写进度；中途失败时下一轮从下一段继续。
            session.payload.world.materialSourceProgress[key] = Self.materialProgress(
                manuscript: manuscript,
                offset: offset,
                consumed: consumed,
                prompt: PromptLibrary.plotInitialInstruction
                    + PromptLibrary.plotIncrementalInstruction
            )
            session.scheduleSave()
        }

        return EventOutcome(
            added: added,
            updated: updated,
            total: session.payload.world.events.count,
            skippedChunks: skippedChunks
        )
    }

    private static func extractEventChunk(
        session: ProjectSession,
        context: WorldRequestContext,
        budget: PromptBudget?,
        chunk: String
    ) async throws -> [EventCard] {
        // 基线裁剪在后台算：每段对每张事件卡 render+estimate，放主线程随卡数线性卡顿。
        let existing = session.payload.world.events
        let baselineBudget = Self.eventBaselineBudget(budget: budget, digest: chunk)
        let baselineEvents = await Task.detached(priority: .userInitiated) {
            Self.promptEvents(existing, budget: baselineBudget)
        }.value
        let messages = PromptComposer.eventMessages(
            existingEvents: baselineEvents,
            digest: chunk,
            incremental: !existing.isEmpty
        )
        return try await context.completeAndParse(
            messages,
            failOnLength: true,
            requestErrorPrefix: "事件卡抽取请求失败",
            parseErrorPrefix: "事件卡解析失败",
            parse: WorldJSON.parseEvents
        )
    }

    /// 与人物链同口径：解析/截断类失败才拆段重试或跳过。见 `WorldWorkflow.isRetriableSegmentFailure`。
    private static func isRetriable(_ error: WorldRunError) -> Bool {
        error.rawResponse != nil
            || error.message.contains("解析失败")
            || error.message.contains("截断")
            || error.message.contains("触及上限")
            || error.message.contains("输出上限")
    }

    // MARK: - 文风笔记

    static func extractStyleNotes(
        session: ProjectSession,
        store: AppStore,
        progress: @escaping @MainActor (Int, Int) -> Void = { _, _ in }
    ) async throws -> NotesOutcome {
        let manuscript = session.manuscript
        guard !manuscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorldRunError(message: "当前正文为空，无法提炼文风笔记。")
        }

        let key = "imitation"
        let offset = Self.materialStart(manuscript, key: key, world: session.payload.world)
        let ns = manuscript as NSString
        guard offset < ns.length else {
            return NotesOutcome(updated: false)
        }
        let context = try WorldRequestContext.make(store: store)
        let budget = try? PromptBudget.make(
            settings: store.settings,
            model: context.provider.resolvedModel
        )
        let tail = ns.substring(from: offset)
        let isLargeBook = manuscript.unicodeScalars.count >= 500_000
        // 与事件链同一段预算口径，不再固定 3000。
        let chunkTokenBudget = budget.map {
            min(3_000, max(512, $0.effectiveInputBudget / 4))
        } ?? 3_000
        let chunks: [String]
        if isLargeBook {
            let prefix = await Task.detached(priority: .userInitiated) {
                Self.largeBookPrefix(tail, budget: budget)
            }.value
            chunks = prefix.isEmpty ? [] : [prefix]
        } else {
            let allChunks = await Task.detached(priority: .userInitiated) {
                // 素材归纳从已归纳偏移继续，无重叠，最多 256 段。
                WorldDigest.chunks(of: tail, tokenBudget: chunkTokenBudget, overlapTokens: 0)
                    .map(\.text)
            }.value
            chunks = Array(allChunks.prefix(256))
        }
        guard !chunks.isEmpty else {
            return NotesOutcome(updated: false)
        }
        // 合并基准使用本轮执行前的原始笔记，防止合成结果重复叠加中间阶段追加的内容。
        let before = session.payload.world.styleNotes
        let stylePrompt = PromptLibrary.segmentStyleNotesInstruction
            + PromptLibrary.styleNotesMergeInstruction
        var notes: [String] = []
        var consumed = 0
        var skippedChunks = 0
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            progress(index + 1, chunks.count)
            var noteTexts: [String] = []
            do {
                noteTexts = [try await Self.styleNoteForChunk(context: context, chunk: chunk)]
            } catch let error as WorldRunError {
                guard Self.isRetriable(error) else { throw error }
                if chunk.unicodeScalars.count > 200 {
                    do {
                        for half in WorldWorkflow.splitHalfTexts(chunk) {
                            noteTexts.append(
                                try await Self.styleNoteForChunk(context: context, chunk: half.text)
                            )
                        }
                    } catch let retryError as WorldRunError where Self.isRetriable(retryError) {
                        noteTexts = []
                        skippedChunks += 1
                    }
                } else {
                    skippedChunks += 1
                }
            }
            consumed += (chunk as NSString).length
            for note in noteTexts {
                if !note.isEmpty, !WorldMerge.isNoAdditions(note) {
                    notes.append(note)
                    // 先落原文笔记；合成失败时保留笔记。
                    session.payload.world.styleNotes = WorldMerge.appendStyleNotes(
                        existing: session.payload.world.styleNotes,
                        incoming: note
                    )
                }
            }
            // 笔记与进度同一批落盘：中途停止/失败后从下一段续跑，不再整批重烧已抽段。
            session.payload.world.materialSourceProgress[key] = Self.materialProgress(
                manuscript: manuscript,
                offset: offset,
                consumed: consumed,
                prompt: stylePrompt
            )
            session.scheduleSave()
        }

        let finalProgress = Self.materialProgress(
            manuscript: manuscript,
            offset: offset,
            consumed: consumed,
            prompt: stylePrompt
        )

        guard !notes.isEmpty else {
            session.payload.world.materialSourceProgress[key] = finalProgress
            session.scheduleSave()
            return NotesOutcome(updated: false, skippedChunks: skippedChunks)
        }
        let mergedNote = try await Self.mergeStyleNotes(
            notes, budget: budget, context: context
        )
        let incoming = mergedNote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !incoming.isEmpty, !WorldMerge.isNoAdditions(incoming) else {
            session.payload.world.materialSourceProgress[key] = finalProgress
            session.scheduleSave()
            // 逐段笔记已落盘即算有更新，不能再报「没有发现新规则」。
            return NotesOutcome(
                updated: session.payload.world.styleNotes != before,
                skippedChunks: skippedChunks
            )
        }

        let merged = WorldMerge.appendStyleNotes(existing: before, incoming: incoming)
        // P42/P43 首次建模板；已有模板走 P44/P45，只追加新增规则。
        let templateBefore = session.payload.world.styleTemplate
        let templateRaw = try await context.completeOrThrow(
            templateBefore.isEmpty
                ? PromptComposer.styleSynthesisMessages(notes: incoming)
                : PromptComposer.styleAppendMessages(
                    existingTemplate: templateBefore,
                    notes: incoming
                ),
            failOnLength: true,
            errorPrefix: "仿写模板请求失败"
        )
        let templateText = templateRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        var templateAfter = templateBefore
        if !templateText.isEmpty, !WorldMerge.isNoAdditions(templateText) {
            templateAfter = templateBefore.isEmpty
                ? templateText
                : WorldMerge.appendStyleNotes(
                    existing: templateBefore,
                    incoming: templateText
                )
        }

        let styleChanged = merged != before
        let templateChanged = templateAfter != templateBefore
        session.payload.world.styleNotes = merged
        if templateChanged {
            session.payload.world.styleTemplate = templateAfter
        }
        session.payload.world.materialSourceProgress[key] = finalProgress
        session.scheduleSave()
        return NotesOutcome(
            updated: styleChanged || templateChanged,
            skippedChunks: skippedChunks
        )
    }

    /// 单段文风笔记：截断即失败，不拿半截笔记当完整品落盘推进度。
    private static func styleNoteForChunk(
        context: WorldRequestContext,
        chunk: String
    ) async throws -> String {
        let raw = try await context.completeOrThrow(
            PromptComposer.segmentStyleNotesMessages(segment: chunk),
            failOnLength: true,
            errorPrefix: "文风笔记请求失败"
        )
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 合并笔记分批：总量放不进一次请求时先分组合并、再合并组结果，层层收敛到一条。
    private static func mergeStyleNotes(
        _ notes: [String],
        budget: PromptBudget?,
        context: WorldRequestContext
    ) async throws -> String {
        guard notes.count > 1 else { return notes.first ?? "" }
        let limit = max(4_096, (budget?.effectiveInputBudget ?? 24_000) - 8_192)
        var current = notes
        while current.count > 1 {
            var batches: [[String]] = [[]]
            var tokens = 0
            for note in current {
                let cost = TokenEstimator.estimate(note)
                if !batches[batches.count - 1].isEmpty, tokens + cost > limit {
                    batches.append([])
                    tokens = 0
                }
                batches[batches.count - 1].append(note)
                tokens += cost
            }
            if batches.count == 1 {
                return try await context.completeOrThrow(
                    PromptComposer.styleNotesMergeMessages(notes: current),
                    failOnLength: true,
                    errorPrefix: "文风笔记合并失败"
                )
            }
            var next: [String] = []
            for batch in batches {
                if batch.count == 1 {
                    next.append(batch[0])
                } else {
                    let merged = try await context.completeOrThrow(
                        PromptComposer.styleNotesMergeMessages(notes: batch),
                        failOnLength: true,
                        errorPrefix: "文风笔记合并失败"
                    )
                    let trimmed = merged.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, !WorldMerge.isNoAdditions(trimmed) {
                        next.append(trimmed)
                    }
                }
            }
            if next.isEmpty { return "" }
            // 每批都只有一个元素时收敛不了一条：最后一赌直接合并，失败就由调用方报错保留笔记。
            if next.count >= current.count {
                return try await context.completeOrThrow(
                    PromptComposer.styleNotesMergeMessages(notes: next),
                    failOnLength: true,
                    errorPrefix: "文风笔记合并失败"
                )
            }
            current = next
        }
        return current.first ?? ""
    }

    // MARK: - 公共

    /// 素材归纳基于上次处理偏移增量继续；前缀哈希失配则判定正文已修改并重置进度。
    ///
    /// 存档中的 `promptHash` 仅保留兼容性写入，暂不作为失效判定依据，避免跨端哈希口径差异引发非预期重跑。
    static func materialStart(
        _ manuscript: String,
        key: String,
        world: WorldBook
    ) -> Int {
        let ns = manuscript as NSString
        guard let progress = world.materialSourceProgress[key] else { return 0 }
        let offset = min(max(progress.processedUtf16, 0), ns.length)
        guard offset > 0, !progress.prefixHash.isEmpty else { return offset }
        let prefix = ns.substring(to: offset)
        return ContentHash.of(prefix) == progress.prefixHash ? offset : 0
    }

    /// P53「已有剧情梗概（只读）」能占多少输入 token。
    ///
    /// 计算既有事件可占用的上下文预算：扣除分段正文与指令开销，并预留 1024 token 安全余量。
    static func eventBaselineBudget(budget: PromptBudget?, digest: String) -> Int {
        guard let budget else { return 0 }
        let digestTokens = TokenEstimator.estimate(digest)
        let instructionTokens = TokenEstimator.estimate(
            PromptLibrary.plotIncrementalInstruction
                + PromptLibrary.eventContractIncremental
        )
        return max(0, budget.effectiveInputBudget - digestTokens - instructionTokens - 1_024)
    }

    /// 按预算裁剪进 P53 的已有事件。
    ///
    /// 按预算约束逆序选取最新的事件卡并按原序返回；若预算不足以容纳单张卡片则返回空数组。
    /// 纯计算、无状态，`nonisolated` 以便调用方放后台执行。
    nonisolated static func promptEvents(_ events: [EventCard], budget: Int) -> [EventCard] {
        guard budget > 0, !events.isEmpty else { return [] }
        var kept: [EventCard] = []
        var used = 0
        for event in events.reversed() {
            let cost = TokenEstimator.estimate(PromptComposer.renderEvents([event]))
            if used + cost > budget { break }
            kept.append(event)
            used += cost
        }
        return Array(kept.reversed())
    }

    private static func materialProgress(
        manuscript: String,
        offset: Int,
        consumed: Int,
        prompt: String
    ) -> MaterialSourceProgress {
        let ns = manuscript as NSString
        let end = min(offset + consumed, ns.length)
        let prefix = ns.substring(to: end)
        return MaterialSourceProgress(
            processedUtf16: end,
            prefixHash: ContentHash.of(prefix),
            promptHash: ContentHash.of(prompt)
        )
    }

    /// 大书模式（≥ 50 万码点）：单次取当前上下文可容纳的前缀。
    /// 二分反复估算整段文本，`nonisolated` 由调用方在后台执行，避免主线程卡顿。
    nonisolated private static func largeBookPrefix(_ text: String, budget: PromptBudget?) -> String {
        let tokenLimit = max(2_000, (budget?.effectiveInputBudget ?? 24_000) - 2_000)
        guard TokenEstimator.estimate(text) > tokenLimit else { return text }
        var low = 0
        var high = text.count
        var best = ""
        while low <= high {
            let mid = (low + high) / 2
            let end = text.index(text.startIndex, offsetBy: mid)
            let candidate = String(text[..<end])
            if TokenEstimator.estimate(candidate) <= tokenLimit {
                best = candidate
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best
    }

}
