// 世界刷新：把正文分段送模型，抽取/合并人物卡。

import Foundation

/// 世界流程里需要把原始响应交给 UI 展示时用的错误。
struct WorldRunError: LocalizedError {
    let message: String
    var rawResponse: String? = nil

    var errorDescription: String? { message }
}

/// 世界刷新流程。事件/文风/长期规则分别在 `WorldMaterialWorkflow`
/// 和 `WorldRulesWorkflow`，这里只处理正文 → 人物卡。
@MainActor
enum WorldWorkflow {

    // MARK: - 结果

    struct RefreshOutcome {
        let addedCharacters: Int
        let updatedCharacters: Int
        let processedChunks: Int
        /// 本次执行后尚未完成分析的分段数。
        let remainingChunks: Int
        /// 人物去重是可选步骤，失败时的提示挂在这里。
        var dedupeNote: String? = nil
        /// 大书模式只分析了上下文放得下的前缀，剩余部分留给下一次点击。
        var truncationNote: String? = nil
        /// 解析失败跳过、无效条目跳过等需要用户知晓的提示。
        var warningNote: String? = nil

        var summary: String {
            var parts: [String] = []
            if addedCharacters > 0 { parts.append("新增 \(addedCharacters) 张人物卡") }
            if updatedCharacters > 0 { parts.append("补充 \(updatedCharacters) 张人物卡") }
            let notes = [dedupeNote, warningNote]
                .compactMap { $0 }
                .joined(separator: " ")
            let noteSuffix = notes.isEmpty ? "" : " " + notes
            if let truncationNote {
                var text = parts.isEmpty
                    ? "世界刷新已保存"
                    : "世界刷新已保存：" + parts.joined(separator: "，")
                text += "。" + truncationNote + noteSuffix
                return text
            }
            if processedChunks == 0, remainingChunks == 0 {
                return "当前正文已完成世界刷新。" + noteSuffix
            }
            var text = parts.isEmpty
                ? "世界刷新完成：本轮没有新增。"
                : "世界刷新完成：" + parts.joined(separator: "，") + "。"
            if remainingChunks > 0 {
                text += " 还有 \(remainingChunks) 段未整理，再次点击刷新会继续。"
            }
            text += noteSuffix
            return text
        }
    }

    // MARK: - 世界刷新

    /// 把正文切成片段逐段整理。
    ///
    /// - 已有世界资料时是增量模式，只提取新事实。
    /// - 断点按段记录（`analysisSegments` 存起止码点与段文本哈希）：正文尾部追加时
    ///   已完成段逐段比对哈希仍一致、只补未完成段；中段改动从首个变段起重抽。
    /// - `forceFull` 为 true 时忽略断点，从正文开头重新整理（合并仍然只增不减）。
    /// 每段处理完毕即持久化断点进度。
    static func refreshWorld(
        session: ProjectSession,
        store: AppStore,
        forceFull: Bool,
        targetCharacter: String? = nil,
        progress: @escaping @MainActor (Int, Int) -> Void
    ) async throws -> RefreshOutcome {
        let manuscript = session.manuscript
        guard !manuscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorldRunError(message: "当前正文为空，无法刷新人物卡。")
        }

        let context = try WorldRequestContext.make(store: store)
        let incremental = !session.payload.world.characters.isEmpty

        let sourceHash = await Task.detached(priority: .userInitiated) {
            ContentHash.of(manuscript)
        }.value

        // 超长文本模式：正文 ≥ 50 万码点时截取最大上下文前缀进行分析并支持断点续跑。
        if WorldDigest.usesWholeTextPass(manuscript) {
            return try await refreshWholeText(
                session: session,
                store: store,
                context: context,
                manuscript: manuscript,
                sourceHash: sourceHash,
                incremental: incremental,
                forceFull: forceFull,
                targetCharacter: targetCharacter,
                progress: progress
            )
        }

        // 分段续抽：`analysisSegments` 逐段记录起止码点与段文本哈希（extractedFields 存哈希），
        // 尾部追加时已抽段哈希不变可直接续跑，不再因整篇哈希变化全量重抽。
        // 单段预算：min(4000, 有效输入预算 × 0.2) token，保底 256 token；
        // 有效预算走 promptBudgetTokens，「自动」档（inputBudgetTokens=0）不再塌陷成 256。
        let promptBudget = store.settings.promptBudgetTokens
        let baselineBudget = max(1_024, promptBudget / 4)
        let chunkBudget = min(
            WorldDigest.tokenChunkCap,
            max(256, promptBudget / 5)
        )
        // 正文分段计算由后台任务执行，避免阻塞主线程。
        let allSegments = await Task.detached(priority: .userInitiated) {
            WorldDigest.chunks(of: manuscript, tokenBudget: chunkBudget)
        }.value
        let chunkHashes = allSegments.map { ContentHash.of($0.text) }
        if forceFull {
            resetAnalysisCheckpoint(session: session, sourceHash: sourceHash)
        } else if !session.payload.world.analysisSegments.isEmpty {
            // 逐段比对：从首个文本变化的段起截断进度，其后段全部重抽；此前段保留。
            let stored = session.payload.world.analysisSegments.sorted { $0.index < $1.index }
            var kept: [CharacterAnalysisSegment] = []
            for segment in stored {
                guard allSegments.indices.contains(segment.index),
                      segment.startCodePoint == allSegments[segment.index].startCodePoint,
                      segment.endCodePoint == allSegments[segment.index].endCodePoint,
                      segment.extractedFields == chunkHashes[segment.index]
                else { break }
                kept.append(segment)
            }
            // 旧存档可能只有完成列表没有明细：整篇哈希一致时按当前分段为其补齐明细。
            let recordedIndexes = Set(stored.map(\.index))
            let unrecordedCompleted = session.payload.world.completedAnalysisSegments
                .filter { !recordedIndexes.contains($0) && allSegments.indices.contains($0) }
            if !unrecordedCompleted.isEmpty,
               session.payload.world.analysisSourceHash == sourceHash {
                for index in unrecordedCompleted.sorted()
                where !kept.contains(where: { $0.index == index }) {
                    kept.append(CharacterAnalysisSegment(
                        index: index,
                        startCodePoint: allSegments[index].startCodePoint,
                        endCodePoint: allSegments[index].endCodePoint,
                        extractedFields: chunkHashes[index]
                    ))
                }
                kept.sort { $0.index < $1.index }
            }
            session.payload.world.analysisSegments = kept
            session.payload.world.completedAnalysisSegments = kept.map(\.index)
            session.payload.world.analysisSourceHash = sourceHash
        } else if session.payload.world.analysisSourceHash == sourceHash {
            // 早期断点只有完成列表：整篇未变则保留完成段并补明细，供下次逐段比对。
            let completed = Set(
                session.payload.world.completedAnalysisSegments
                    .filter { allSegments.indices.contains($0) }
            )
            session.payload.world.analysisSegments = completed.sorted().map { index in
                CharacterAnalysisSegment(
                    index: index,
                    startCodePoint: allSegments[index].startCodePoint,
                    endCodePoint: allSegments[index].endCodePoint,
                    extractedFields: chunkHashes[index]
                )
            }
            session.payload.world.completedAnalysisSegments = completed.sorted()
        } else {
            // 无明细且整篇哈希变化：无法定位变化点，按旧逻辑重置。
            resetAnalysisCheckpoint(session: session, sourceHash: sourceHash)
        }
        session.payload.world.analysisSegmentCount = allSegments.count
        session.payload.world.analysisCharacterBaselineSHA256 = ContentHash.of(
            session.payload.world.characters
                .map(PromptLibrary.characterBaseline)
                .joined(separator: "\n")
        )
        let pendingIndexes = (0..<allSegments.count)
            .filter { !session.payload.world.completedAnalysisSegments.contains($0) }
        // 每轮最多处理 256 段（与 APK `L1/K0.smali:5774-5776` 对齐），剩余段留到下次点击继续。
        let batchIndexes = Array(pendingIndexes.prefix(256))
        let chunks = batchIndexes.map { allSegments[$0] }

        guard !chunks.isEmpty else {
            // 若所有分段已完成但尚未执行最终合并，在此触发结算落库。
            if isAnalysisComplete(
                completed: session.payload.world.completedAnalysisSegments,
                total: allSegments.count
            ), !session.payload.world.analysisMergedCards.isEmpty {
                let finalized = try await finalizeAnalysis(session: session, context: context)
                return RefreshOutcome(
                    addedCharacters: finalized.added,
                    updatedCharacters: finalized.updated,
                    processedChunks: 0,
                    remainingChunks: 0,
                    dedupeNote: finalized.note
                )
            }
            return RefreshOutcome(
                addedCharacters: 0,
                updatedCharacters: 0,
                processedChunks: 0,
                remainingChunks: 0
            )
        }

        var addedCharacters = 0
        var updatedCharacters = 0
        var dedupeNote: String?
        var skippedSegments: [Int] = []
        var skippedInvalidCharacters = 0
        let completedBefore = Set(
            session.payload.world.completedAnalysisSegments
                .filter { allSegments.indices.contains($0) }
        ).count

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            // 进度按全书段数报告，不再是本批 256 段内的局部计数。
            progress(completedBefore + index + 1, allSegments.count)
            let segmentIndex = batchIndexes[index]

            var payload = WorldJSON.WorldRefreshPayload()
            do {
                payload = try await Self.extractSegmentWithSplit(
                    session: session,
                    store: store,
                    context: context,
                    chunk: chunk,
                    segmentIndex: segmentIndex,
                    totalSegments: allSegments.count,
                    incremental: incremental,
                    targetCharacter: targetCharacter,
                    promptBudget: promptBudget,
                    baselineBudget: baselineBudget
                )
            } catch let error as WorldRunError {
                // 拆分重试后仍失败（或段太小无法再拆）：标记完成并跳过，绝不死锁在这一段；
                // 网络/鉴权类错误不是模型对本段的输出问题，照常整批中断、稍后从断点续跑。
                guard Self.isRetriableSegmentFailure(error) else { throw error }
                skippedSegments.append(segmentIndex + 1)
                payload = WorldJSON.WorldRefreshPayload()
            }
            skippedInvalidCharacters += payload.skippedInvalidCharacters

            let filtered = Self.filterTargetCharacter(payload.characters, target: targetCharacter)
            if !filtered.isEmpty {
                // P32 的触发时机是「分段抽取完成、准备写库前」。
                // 先按段累积候选；等全部段完成后再统一去重、并入卡片。
                session.payload.world.analysisMergedCards.append(
                    contentsOf: filtered
                )
            }

            // 当前分段处理完成（含已记录的跳过段）：同一批落盘断点明细，支持逐段比对续跑。
            if !session.payload.world.completedAnalysisSegments.contains(segmentIndex) {
                session.payload.world.completedAnalysisSegments.append(segmentIndex)
            }
            let record = CharacterAnalysisSegment(
                index: segmentIndex,
                startCodePoint: chunk.startCodePoint,
                endCodePoint: chunk.endCodePoint,
                extractedFields: chunkHashes[segmentIndex]
            )
            if let existing = session.payload.world.analysisSegments
                .firstIndex(where: { $0.index == segmentIndex }) {
                session.payload.world.analysisSegments[existing] = record
            } else {
                session.payload.world.analysisSegments.append(record)
            }
            // refreshedUpTo 是已覆盖到的最大码点位置，不是各段长度之和（段间重叠会重复计数）。
            session.payload.world.refreshedUpTo = session.payload.world.completedAnalysisSegments
                .compactMap { allSegments.indices.contains($0) ? allSegments[$0].endCodePoint : nil }
                .max() ?? 0
            session.payload.world.lastRefreshedAt = Date()
            session.scheduleSave()
        }

        // 所有分段全部完成后统一执行去重并持久化落库。
        if isAnalysisComplete(
            completed: session.payload.world.completedAnalysisSegments,
            total: allSegments.count
        ) {
            let finalized = try await finalizeAnalysis(session: session, context: context)
            addedCharacters = finalized.added
            updatedCharacters = finalized.updated
            dedupeNote = finalized.note
        }

        let validCompleted = Set(
            session.payload.world.completedAnalysisSegments
                .filter { $0 >= 0 && $0 < allSegments.count }
        )
        var warningParts: [String] = []
        if !skippedSegments.isEmpty {
            let list = skippedSegments.count <= 5
                ? skippedSegments.map(String.init).joined(separator: "、")
                : "\(skippedSegments.first ?? 0) 等 \(skippedSegments.count) 段"
            warningParts.append("第 \(list) 段多次解析失败已跳过，可用「强制全量」重抽")
        }
        if skippedInvalidCharacters > 0 {
            warningParts.append("有 \(skippedInvalidCharacters) 项人物条目没有有效姓名已跳过")
        }
        return RefreshOutcome(
            addedCharacters: addedCharacters,
            updatedCharacters: updatedCharacters,
            processedChunks: chunks.count,
            remainingChunks: max(0, allSegments.count - validCompleted.count),
            dedupeNote: dedupeNote,
            warningNote: warningParts.isEmpty ? nil : warningParts.joined(separator: "；")
        )
    }

    /// 解析/截断类失败是否值得拆段重试或跳过。
    ///
    /// 网络、鉴权、配置类错误不在此列：整批中断后从断点续跑即可，跳过只会批量误丢正文。
    private static func isRetriableSegmentFailure(_ error: WorldRunError) -> Bool {
        error.rawResponse != nil
            || error.message.contains("解析失败")
            || error.message.contains("截断")
            || error.message.contains("触及上限")
            || error.message.contains("输出上限")
    }

    /// 单段抽取：成败都给出人物载荷；失败先拆半重试一次，仍败原样抛出由调用方跳过。
    private static func extractSegmentWithSplit(
        session: ProjectSession,
        store: AppStore,
        context: WorldRequestContext,
        chunk: WorldDigest.Chunk,
        segmentIndex: Int,
        totalSegments: Int,
        incremental: Bool,
        targetCharacter: String?,
        promptBudget: Int,
        baselineBudget: Int
    ) async throws -> WorldJSON.WorldRefreshPayload {
        do {
            return try await extractSegmentPayload(
                session: session,
                store: store,
                context: context,
                text: chunk.text,
                segment: PromptLibrary.Segment(
                    index: segmentIndex + 1,
                    total: totalSegments,
                    start: chunk.startCodePoint + 1,
                    end: chunk.endCodePoint
                ),
                incremental: incremental,
                targetCharacter: targetCharacter,
                promptBudget: promptBudget,
                baselineBudget: baselineBudget
            )
        } catch let error as WorldRunError {
            guard isRetriableSegmentFailure(error),
                  chunk.text.unicodeScalars.count > 200
            else { throw error }
            var combined = WorldJSON.WorldRefreshPayload()
            for half in splitHalfTexts(chunk.text) {
                let payload = try await extractSegmentPayload(
                    session: session,
                    store: store,
                    context: context,
                    text: half.text,
                    segment: PromptLibrary.Segment(
                        index: segmentIndex + 1,
                        total: totalSegments,
                        start: chunk.startCodePoint + half.startOffset + 1,
                        end: chunk.startCodePoint + half.endOffset
                    ),
                    incremental: incremental,
                    targetCharacter: targetCharacter,
                    promptBudget: promptBudget,
                    baselineBudget: baselineBudget
                )
                combined.characters.append(contentsOf: payload.characters)
                combined.skippedInvalidCharacters += payload.skippedInvalidCharacters
                combined.hadNoAdditions = combined.hadNoAdditions || payload.hadNoAdditions
            }
            return combined
        }
    }

    private static func extractSegmentPayload(
        session: ProjectSession,
        store: AppStore,
        context: WorldRequestContext,
        text: String,
        segment: PromptLibrary.Segment?,
        incremental: Bool,
        targetCharacter: String?,
        promptBudget: Int,
        baselineBudget: Int
    ) async throws -> WorldJSON.WorldRefreshPayload {
        let messages = PromptComposer.worldRefreshMessages(
            existingCharacters: session.payload.world.characters,
            existingStyleTemplate: session.payload.world.styleTemplate,
            digest: text,
            incremental: incremental,
            segment: segment,
            targetCharacter: targetCharacter,
            worldBuildInstruction: store.settings.worldBuildInstruction.isEmpty
                ? nil
                : store.settings.worldBuildInstruction,
            baselineTokenBudget: baselineBudget
        )
        // 基线与模板再大也有封顶（baselineCharacterBlocks/style 裁剪），
        // 这里是最后一道门禁：超窗时给出可行动的错误，而不是把注定失败的请求发出去。
        let estimated = TokenEstimator.estimate(messages: messages)
        if estimated > promptBudget {
            // 不是模型输出问题：整批中断并给出可行动的错误，不能拆段跳过后静默标完成。
            throw WorldRunError(
                message: "世界刷新请求失败：第 \(segment?.index ?? 1) 段请求估算 \(estimated) token 超过输入预算 \(promptBudget)；请调大输入预算或精简仿写模板后重试，本段未发送。"
            )
        }
        let payload = try await context.completeAndParse(
            messages,
            failOnLength: true,
            requestErrorPrefix: "世界刷新请求失败",
            parseErrorPrefix: "世界刷新解析失败",
            parse: WorldJSON.parseWorldRefresh
        )
        // 契约只要求人物卡：只回文风/事件字段时整段不留痕，不能当无人物静默标完成。
        if payload.characters.isEmpty,
           payload.skippedInvalidCharacters == 0,
           !payload.hadNoAdditions,
           !payload.styleNotes.isEmpty || !payload.plotEvents.isEmpty {
            throw WorldRunError(message: "世界刷新解析失败：响应只有文风/事件字段，没有人物卡")
        }
        return payload
    }

    /// 在段中点附近的换行处对半拆；找不到换行就按码点中点拆。返回偏移为相对段首的码点数。
    /// 事件/文风链路失败拆分时复用同一实现（偏移对材料链无意义，仅取文本）。
    static func splitHalfTexts(
        _ text: String
    ) -> [(text: String, startOffset: Int, endOffset: Int)] {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count > 1 else {
            return [(text, 0, scalars.count)]
        }
        var midpoint = scalars.count / 2
        let windowStart = max(0, midpoint - scalars.count / 4)
        let windowEnd = min(scalars.count, midpoint + scalars.count / 4)
        if windowStart < windowEnd {
            var nearest: Int?
            for index in windowStart..<windowEnd where scalars[index] == "\n" {
                if nearest == nil || abs(index - midpoint) < abs(nearest! - midpoint) {
                    nearest = index
                }
            }
            if let nearest { midpoint = nearest + 1 }
        }
        guard midpoint > 0, midpoint < scalars.count else {
            return [(text, 0, scalars.count)]
        }
        let first = String(scalars[0..<midpoint].map { Character($0) })
        let second = String(scalars[midpoint...].map { Character($0) })
        return [(first, 0, midpoint), (second, midpoint, scalars.count)]
    }

    private static func isAnalysisComplete(completed: [Int], total: Int) -> Bool {
        guard total > 0 else { return false }
        let valid = Set(completed.filter { $0 >= 0 && $0 < total })
        return valid.count == total
    }

    /// 正文内容变更时重置分段分析断点状态与候选集。
    private static func resetAnalysisCheckpoint(
        session: ProjectSession,
        sourceHash: String
    ) {
        session.payload.world.analysisSourceHash = sourceHash
        session.payload.world.analysisSegmentCount = 0
        session.payload.world.completedAnalysisSegments = []
        session.payload.world.analysisSegments = []
        session.payload.world.analysisMergedDraft = nil
        session.payload.world.analysisMergedCards = []
        session.payload.world.analysisWorldRefreshComplete = false
        session.payload.world.refreshedUpTo = 0
        session.payload.world.analysisCharacterBaselineSHA256 = ""
        // 重置源码码点计数，避免历史数值影响进度展示。
        session.payload.world.analysisSourceCodePointCount = 0
    }

    /// 超长文本模式：单次分析上下文容量允许的最大前缀，完成后持久化并支持后续继续处理。
    private static func refreshWholeText(
        session: ProjectSession,
        store: AppStore,
        context: WorldRequestContext,
        manuscript: String,
        sourceHash: String,
        incremental: Bool,
        forceFull: Bool,
        targetCharacter: String?,
        progress: @escaping @MainActor (Int, Int) -> Void
    ) async throws -> RefreshOutcome {
        let totalCodePoints = manuscript.unicodeScalars.count
        if session.payload.world.analysisSourceHash != sourceHash {
            resetAnalysisCheckpoint(session: session, sourceHash: sourceHash)
        }
        if forceFull {
            session.payload.world.completedAnalysisSegments = []
            session.payload.world.analysisSegments = []
            session.payload.world.analysisMergedCards = []
            session.payload.world.analysisWorldRefreshComplete = false
            session.payload.world.refreshedUpTo = 0
        }
        session.payload.world.analysisSourceCodePointCount = totalCodePoints

        let consumed = min(
            max(session.payload.world.analysisSegments.map(\.endCodePoint).max() ?? 0, 0),
            totalCodePoints
        )
        guard consumed < totalCodePoints else {
            return RefreshOutcome(
                addedCharacters: 0,
                updatedCharacters: 0,
                processedChunks: 0,
                remainingChunks: 0
            )
        }

        let scalars = manuscript.unicodeScalars
        let start = scalars.index(scalars.startIndex, offsetBy: consumed)
        let remaining = String(scalars[start...])

        let instruction = PromptLibrary.wholeTextWorldRefreshInstruction
            + (incremental ? PromptLibrary.incrementalRefreshClause : "")
        // 基线改发完整人物卡并按预算裁剪，overhead 必须按实际发送内容估算，
        // 并计入同样进 P31 的仿写模板，否则前缀会系统性超窗。
        let promptBudget = store.settings.promptBudgetTokens
        let baselineBudget = max(1_024, promptBudget / 4)
        let baselineText = PromptComposer.baselineCharacterBlocks(
            session.payload.world.characters,
            tokenBudget: baselineBudget
        )
        let overhead = TokenEstimator.estimate(instruction)
            + TokenEstimator.estimate(baselineText)
            + TokenEstimator.estimate(session.payload.world.styleTemplate)
            + 4_096
        let prefixBudget = promptBudget - overhead
        guard prefixBudget >= 256 else {
            throw WorldRunError(message: "当前模型可用上下文不足，请调整输入或预算。")
        }
        let prefix = await Task.detached(priority: .userInitiated) {
            WorldDigest.prefixChunk(of: remaining, tokenBudget: prefixBudget)
        }.value
        guard !prefix.isEmpty else {
            throw WorldRunError(message: "当前模型可用上下文不足，请调整输入或预算。")
        }

        session.payload.world.analysisCharacterBaselineSHA256 = ContentHash.of(
            session.payload.world.characters
                .map(PromptLibrary.characterBaseline)
                .joined(separator: "\n")
        )
        progress(1, 1)
        let messages = PromptComposer.worldRefreshMessages(
            existingCharacters: session.payload.world.characters,
            existingStyleTemplate: session.payload.world.styleTemplate,
            digest: prefix,
            incremental: incremental,
            wholeText: true,
            targetCharacter: targetCharacter,
            worldBuildInstruction: store.settings.worldBuildInstruction.isEmpty
                ? nil
                : store.settings.worldBuildInstruction,
            baselineTokenBudget: baselineBudget
        )
        let payload = try await context.completeAndParse(
            messages,
            failOnLength: true,
            requestErrorPrefix: "世界刷新请求失败",
            parseErrorPrefix: "世界刷新解析失败",
            parse: WorldJSON.parseWorldRefresh
        )
        // 只回文风/事件而无人物卡时不推进进度：否则这段前缀被标为已消费、内容蒸发。
        if payload.characters.isEmpty,
           payload.skippedInvalidCharacters == 0,
           !payload.hadNoAdditions,
           !payload.styleNotes.isEmpty || !payload.plotEvents.isEmpty {
            throw WorldRunError(message: "世界刷新解析失败：大书模式响应只有文风/事件字段，没有人物卡；本段未推进进度。")
        }

        let filtered = Self.filterTargetCharacter(payload.characters, target: targetCharacter)
        if !filtered.isEmpty {
            session.payload.world.analysisMergedCards.append(contentsOf: filtered)
        }
        let committed = try await commitCandidates(session: session, context: context)

        let endCodePoint = min(consumed + prefix.unicodeScalars.count, totalCodePoints)
        let segment = CharacterAnalysisSegment(
            index: session.payload.world.analysisSegments.count,
            startCodePoint: consumed,
            endCodePoint: endCodePoint,
            extractedFields: ContentHash.of(prefix)
        )
        session.payload.world.analysisSegments.append(segment)
        session.payload.world.completedAnalysisSegments.append(segment.index)
        session.payload.world.analysisSegmentCount =
            session.payload.world.analysisSegments.count
        session.payload.world.refreshedUpTo = endCodePoint
        session.payload.world.lastRefreshedAt = Date()
        let complete = endCodePoint >= totalCodePoints
        session.payload.world.analysisWorldRefreshComplete = complete
        session.scheduleSave()

        return RefreshOutcome(
            addedCharacters: committed.added,
            updatedCharacters: committed.updated,
            processedChunks: 1,
            remainingChunks: 0,
            dedupeNote: committed.note,
            truncationNote: complete
                ? nil
                : "已分析正文前 \(endCodePoint) 字，其余未分析；再次点击刷新会继续。",
            warningNote: payload.skippedInvalidCharacters > 0
                ? "有 \(payload.skippedInvalidCharacters) 项人物条目没有有效姓名已跳过"
                : nil
        )
    }

    /// 把候选去重后并入人物卡。分段模式等全部段完成再调用，大书模式每前缀调用一次。
    ///
    /// 候选数据仅在落库成功后清空；请求失败或中断时保留候选集，以便重试恢复。
    private static func commitCandidates(
        session: ProjectSession,
        context: WorldRequestContext
    ) async throws -> (added: Int, updated: Int, note: String?) {
        let rawCandidates = session.payload.world.analysisMergedCards
        guard !rawCandidates.isEmpty else { return (0, 0, nil) }
        let candidates = WorldMerge.consolidateConnected(rawCandidates)
        let deduped = try await WorldDedupe.dedupe(
            candidates: candidates,
            existing: session.payload.world.characters,
            client: context.client,
            provider: context.provider
        )
        let merged = WorldMerge.mergeCharacters(
            existing: session.payload.world.characters,
            incoming: deduped.cards
        )
        session.payload.world.characters = merged.cards
        session.payload.world.analysisMergedCards = []
        return (merged.added, merged.updated, deduped.outcome.note)
    }

    /// 单条码字机气泡 → 一张人物卡（使用 `create_character_card` function calling）。
    static func ingestCharacterFromBubble(
        _ bubble: String,
        session: ProjectSession,
        store: AppStore
    ) async throws -> (cardName: String, isNew: Bool) {
        let trimmed = bubble.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorldRunError(message: "气泡内容为空，无法提取人物卡。")
        }
        let context = try WorldRequestContext.make(store: store)
        let request = LLMRequest(
            model: context.provider.resolvedModel,
            messages: PromptComposer.characterIngestMessages(bubble: trimmed),
            stream: false,
            temperature: context.provider.temperature,
            maxTokens: 8_192,
            attemptId: UUID().uuidString,
            failOnLength: true,
            tools: [PromptComposer.createCharacterCardTool],
            toolChoiceName: "create_character_card",
            parallelToolCalls: false,
            omitThinking: true
        )
        let calls: [LLMToolCall]
        do {
            calls = try await context.client.completeToolCall(request)
        } catch {
            if error.isLLMCancellation { throw CancellationError() }
            throw WorldRunError(message: "人物卡提取失败：\(error.localizedDescription)")
        }
        guard let target = calls.first(where: { $0.functionName == "create_character_card" }) ?? calls.first,
              let data = target.arguments.data(using: .utf8),
              let card = WorldJSON.parseCharacter(from: data) else {
            throw WorldRunError(message: "未能从气泡中识别出有效的人物卡内容。")
        }

        let merged = WorldMerge.mergeCharacters(
            existing: session.payload.world.characters,
            incoming: [card]
        )
        session.payload.world.characters = merged.cards
        session.scheduleSave()
        return (card.name, merged.added > 0)
    }

    private static func filterTargetCharacter(
        _ cards: [CharacterCard],
        target: String?
    ) -> [CharacterCard] {
        guard let target, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return cards
        }
        let targetKey = WorldMerge.normalize(target)
        return cards.filter { card in
            if WorldMerge.normalize(card.name) == targetKey { return true }
            return card.aliases.contains { WorldMerge.normalize($0) == targetKey }
        }
    }

    /// 全部段抽完后统一去重并写库；候选来自 checkpoint 的 `mergedCards`。
    private static func finalizeAnalysis(
        session: ProjectSession,
        context: WorldRequestContext
    ) async throws -> (added: Int, updated: Int, note: String?) {
        let result = try await commitCandidates(session: session, context: context)
        session.payload.world.analysisWorldRefreshComplete = true
        session.scheduleSave()
        return result
    }

}
