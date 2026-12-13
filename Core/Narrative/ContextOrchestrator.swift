import Foundation

/// 尾部场次正文截取档位，兼顾局部衔接连贯性与上下文窗口预算。
enum ManuscriptTailTier: Int, Codable, Hashable, CaseIterable {
    case short = 2_000
    case standard = 6_000
    case long = 12_000

    static func from(codePoints: Int) -> ManuscriptTailTier {
        if codePoints <= 3_000 { return .short }
        if codePoints <= 8_500 { return .standard }
        return .long
    }
}

/// 缓存优先三段式上下文编排产物：分离冻结系统前缀、历史交互流与尾部动态工作区，
/// 并按渠道能力决定携带只读工具契约或启用本地预检索回填。
struct OrchestratedPrompt {
    var messages: [LLMMessage]
    var frozenSystemPrefix: String
    var tools: [LLMToolDefinition]
    var updatedReFoldBoundary: ReFoldBoundary
    var foldedTurnCount: Int = 0
    var onStageEntityIDs: Set<String>
    var usedFallbackBM25: Bool
    var estimatedInputTokens: Int
}

/// 三段式上下文编排器：
/// 将缓慢变化的指令、静态文风基石与常驻世界观固定在系统消息前缀以最大化 KV-Cache 命中，
/// 中段历史交由 ReFold 维持 append-only 可逆边界，仅在尾部动态区注入卷纲、参考资料、在场状态与尾段正文，紧贴用户指令。
enum ContextOrchestrator {

    static func buildFrozenSystemPrefix(
        globalPreset: String,
        aiFlavorRules: String,
        skills: [Skill],
        universes: [UniverseEntry],
        preservedStyle: StyleDistillation,
        alwaysOnLorePages: [EntityPage] = []
    ) -> String {
        var sections: [String] = []

        let preset = globalPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preset.isEmpty {
            sections.append(preset)
        }

        for skill in skills where skill.enabled {
            if let block = skill.promptBlock {
                sections.append(block)
            }
        }

        let flavor = aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines)
        if !flavor.isEmpty {
            sections.append(
                PromptLibrary.render(PromptLibrary.stylePreferenceTemplate, [
                    "aiFlavorRules": flavor,
                ])
            )
        }

        for universe in universes where universe.enabled {
            let cleanTitle = universe.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanBody = universe.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty || !cleanBody.isEmpty else { continue }
            sections.append(
                PromptLibrary.render(PromptLibrary.universeBlockTemplate, [
                    "宇宙名": cleanTitle.isEmpty ? "共享世界书" : cleanTitle,
                    "内容": cleanBody,
                ])
            )
        }

        let template = preservedStyle.styleTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        if !template.isEmpty {
            sections.append(
                PromptLibrary.render(PromptLibrary.imitationTemplateBlockTemplate, [
                    "仿写模板正文": template,
                ])
            )
        }

        let activeAlwaysLore = alwaysOnLorePages
            .filter { $0.enabled && $0.kind == .lore && $0.activationMode == .always }
            .sorted { lhs, rhs in
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                return lhs.id < rhs.id
            }
        if !activeAlwaysLore.isEmpty {
            var loreLines = ["【常驻世界观】"]
            for page in activeAlwaysLore.prefix(24) {
                var loreParts: [String] = []
                let cleanIdentity = page.identity.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanIdentity.isEmpty { loreParts.append("类别：\(cleanIdentity)") }
                let cleanSummary = page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanSummary.isEmpty { loreParts.append(cleanSummary) }
                if !page.hardBoundaries.isEmpty {
                    loreParts.append("规则：\(page.hardBoundaries.joined(separator: "；"))")
                }
                if loreParts.isEmpty {
                    loreLines.append("- \(page.name)")
                } else {
                    loreLines.append("- \(page.name)：" + loreParts.joined(separator: "｜"))
                }
            }
            sections.append(loreLines.joined(separator: "\n"))
        }

        return sections.joined(separator: "\n\n")
    }

    static func effectiveTailText(
        manuscript: String,
        continuationAnchor: Int?,
        sceneBoundaryOffset: Int? = nil,
        tailTier: ManuscriptTailTier,
        tailCodePointLimitOverride: Int? = nil
    ) -> (causalPrefix: String, causalCutoff: Int?, tailText: String) {
        let nsManuscript = manuscript as NSString
        let causalPrefix: String
        let causalCutoff: Int?
        if let anchor = continuationAnchor, anchor >= 0, anchor <= nsManuscript.length {
            if anchor == 0 {
                causalPrefix = ""
                causalCutoff = 0
            } else {
                let safeAnchor = anchor < nsManuscript.length
                    ? nsManuscript.rangeOfComposedCharacterSequence(at: anchor).location
                    : anchor
                causalPrefix = nsManuscript.substring(to: safeAnchor)
                causalCutoff = safeAnchor
            }
        } else {
            causalPrefix = manuscript
            causalCutoff = nil
        }
        let nsPrefix = causalPrefix as NSString
        let activeSceneText: String
        if let boundary = sceneBoundaryOffset, boundary > 0 {
            if boundary >= nsPrefix.length {
                activeSceneText = ""
            } else {
                let safeStart = nsPrefix.rangeOfComposedCharacterSequence(at: boundary).location
                activeSceneText = nsPrefix.substring(from: safeStart)
            }
        } else {
            activeSceneText = causalPrefix
        }
        let limit = max(1, tailCodePointLimitOverride ?? tailTier.rawValue)
        let tailText = activeSceneText.isEmpty ? "" : PromptComposer.codePointTail(activeSceneText, limit: limit)
        return (causalPrefix, causalCutoff, tailText)
    }

    static func compose(
        workspace: NarrativeState,
        manuscript: String,
        history: [LLMMessage],
        userInstruction: String?,
        settings: AppSettings,
        enabledUniverseEntryIDs: [String],
        continuationAnchor: Int? = nil,
        sceneBoundaryOffset: Int? = nil,
        tailTier: ManuscriptTailTier = .standard,
        tailCodePointLimitOverride: Int? = nil,
        inputBudget: Int,
        enableTools: Bool,
        povCharacterID: String? = nil,
        bm25Index: ManuscriptIndex.IncrementalBM25Index? = nil
    ) -> OrchestratedPrompt {
        let state = workspace.currentState()

        let enabledUniverses = settings.enabledUniverseEntries(for: enabledUniverseEntryIDs)
        let bookIndex = enableTools ? state.bookIndexLines(maxLines: 80) : []
        let alwaysOnLorePages = state.entityPages.values.filter {
            $0.enabled && $0.kind == .lore && $0.activationMode == .always
        }

        var effectiveStyle = workspace.preservedStyle
        if !settings.corpusEnabled {
            effectiveStyle.centroidExemplar = nil
            effectiveStyle.exemplars = []
        }
        let frozenSystemPrefix = buildFrozenSystemPrefix(
            globalPreset: settings.globalPreset,
            aiFlavorRules: settings.aiFlavorRules,
            skills: settings.skills,
            universes: enabledUniverses,
            preservedStyle: effectiveStyle,
            alwaysOnLorePages: alwaysOnLorePages
        )

        // 按继续写作锚点执行严格因果截断，并按换场边界过滤前场正文原文。
        let tailSlice = effectiveTailText(
            manuscript: manuscript,
            continuationAnchor: continuationAnchor,
            sceneBoundaryOffset: sceneBoundaryOffset,
            tailTier: tailTier,
            tailCodePointLimitOverride: tailCodePointLimitOverride
        )
        let causalPrefix = tailSlice.causalPrefix
        let causalCutoff = tailSlice.causalCutoff
        let tailText = tailSlice.tailText

        let cleanInstruction = userInstruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let scanText = [cleanInstruction, tailText].filter { !$0.isEmpty }.joined(separator: "\n")

        let resolvedPOVID = povCharacterID.flatMap {
            state.entityPages[$0]?.enabled == true ? $0 : nil
        }
        let effectiveState = povFilteredSnapshot(state, povCharacterID: resolvedPOVID)
        let causalAncestors = workspace.storyGraph.causalAncestorSummaries(
            of: workspace.storyGraph.headNodeID,
            limit: 6
        )
        let plannedBeat = workspace.storyGraph.plannedBeatSummary()
        let queryCone = buildQueryConeBlock(
            state: effectiveState,
            scanText: scanText,
            povCharacterID: resolvedPOVID,
            causalAncestors: causalAncestors,
            plannedBeat: plannedBeat,
            includeInternalID: enableTools,
            includePlannedBeat: false
        )

        let systemTokens = frozenSystemPrefix.isEmpty ? 0 : TokenEstimator.estimate(frozenSystemPrefix)
        let effectiveWindow = settings.contextWindowTokens > 0
            ? settings.contextWindowTokens
            : TokenEstimator.contextWindow(for: settings.activeProvider?.resolvedModel ?? "")
        // 预留尾部动态工作区（Query-Cone、卷纲、预检与指令）的 token 开销，防止 ReFold 漏算导致超预算死锁。
        let estimatedDynamicOverhead = TokenEstimator.estimate(queryCone.block)
            + TokenEstimator.estimate(cleanInstruction)
            + (enableTools ? 900 : 1_600)
        let historyBudget = max(
            1_024,
            inputBudget - systemTokens - TokenEstimator.estimate(tailText) - estimatedDynamicOverhead
        )
        let reFoldPlan = ReFoldManager.apply(
            history: history,
            boundary: workspace.reFoldBoundary,
            modelContextWindow: effectiveWindow,
            effectiveInputBudget: historyBudget,
            allowRestoreTool: enableTools
        )

        // 构建尾部动态工作区（按高注意力分布与续写邻接原则）：
        // 参考资料前置（卷纲 -> 工具目录[仅开启工具] -> 早期细节预检 -> 仿写样本 -> Query-Cone）-> 当前场次正文 -> 硬规则与本幕目标（紧贴用户指令）。
        var tailSections: [String] = []

        let cleanVolumes = state.pyramid.volumeOneLiners
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanVolumes.isEmpty {
            let cappedVolumes = Array(cleanVolumes.prefix(12))
            tailSections.append("【全书卷纲脉络】\n" + cappedVolumes.map { "- \($0)" }.joined(separator: "\n"))
        }

        if enableTools, !bookIndex.isEmpty {
            let cappedIndex = Array(bookIndex.prefix(80))
            tailSections.append("【全书实体与伏笔索引目录（细节可按需调用 read_entity_page / grep_manuscript 查阅）】\n" + cappedIndex.joined(separator: "\n"))
        }

        let prefetch = buildLexicalPrefetchSection(
            workspace: workspace,
            state: effectiveState,
            onStageEntityIDs: queryCone.onStageEntityIDs,
            povCharacterID: resolvedPOVID,
            causalPrefix: causalPrefix,
            tailText: tailText,
            scanText: scanText,
            cleanInstruction: cleanInstruction,
            causalCutoff: causalCutoff,
            sceneBoundaryOffset: sceneBoundaryOffset,
            inputBudget: inputBudget,
            enableTools: enableTools,
            bm25Index: bm25Index
        )
        if let section = prefetch.section {
            tailSections.append(section)
        }
        let usedFallbackBM25 = prefetch.usedFallbackBM25

        if !queryCone.block.isEmpty {
            tailSections.append(queryCone.block)
        }

        if !tailText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            tailSections.append("【当前场次正文】\n" + tailText)
        }

        // P14 与 P15 对齐：指定续写锚点激活时显式注入锚点尾段，供模型精准定位续写起点。
        if continuationAnchor != nil, !causalPrefix.isEmpty {
            let anchorTail = PromptComposer.codePointTail(causalPrefix, limit: 200)
            tailSections.append(
                PromptLibrary.render(PromptLibrary.continuationAnchorTemplate, [
                    "锚点文本": anchorTail,
                ])
            )
        }

        // 文风范例放在正文之后；正文不足时用全书质心补位。
        if settings.corpusEnabled {
            let centroidID = effectiveStyle.centroidExemplar?.id
            let sceneCandidateEntries = effectiveStyle.exemplars
                .filter { entry in
                    if let centroidID, entry.id == centroidID { return false }
                    return true
                }
                .map { entry in
                    PromptAssembly.Corpus(
                        libraryID: "preserved-exemplars",
                        libraryName: "场景示范",
                        entryID: entry.id,
                        entryName: entry.title,
                        category: "仿写样本",
                        text: entry.text
                    )
                }
            let sceneStyleRef = StyleDistiller.styleReferenceBlock(
                from: sceneCandidateEntries,
                maxSamples: 1,
                tokenBudget: max(256, inputBudget / 6),
                instructionText: cleanInstruction.isEmpty ? nil : cleanInstruction,
                queryText: PromptComposer.codePointTail(tailText, limit: 800),
                baselineDialogueRatio: effectiveStyle.baselineDialogueRatio
            )
            if let renderedStyle = sceneStyleRef.block?.rendered, !renderedStyle.isEmpty {
                tailSections.append(renderedStyle)
            } else if tailText.count < 1_000,
                      let centroid = effectiveStyle.centroidExemplar,
                      !centroid.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let centroidCorpus = PromptAssembly.Corpus(
                    libraryID: "preserved-centroid",
                    libraryName: "全书质心",
                    entryID: centroid.id,
                    entryName: centroid.title,
                    category: "仿写样本",
                    text: centroid.text
                )
                let centroidRef = StyleDistiller.styleReferenceBlock(
                    from: [centroidCorpus],
                    maxSamples: 1,
                    tokenBudget: max(256, inputBudget / 6),
                    instructionText: nil,
                    queryText: nil
                )
                if let renderedCentroid = centroidRef.block?.rendered, !renderedCentroid.isEmpty {
                    tailSections.append(renderedCentroid)
                }
            }
        }

        let currentBranchID = workspace.storyGraph.nodes[workspace.storyGraph.headNodeID]?.branchLabel
        let authorityRules = state.directiveLedger.renderedAuthorityBlock(
            branchID: currentBranchID,
            entityIDs: queryCone.onStageEntityIDs
        )
        if !authorityRules.isEmpty {
            tailSections.append(authorityRules)
        }

        let priorityNotice = buildPriorityNotice(
            globalPreset: settings.globalPreset,
            aiFlavorRules: settings.aiFlavorRules
        )
        if !priorityNotice.isEmpty {
            tailSections.append(priorityNotice)
        }

        if let pacingCorrection = buildDialoguePacingCorrection(
            tailText: tailText,
            userInstruction: cleanInstruction,
            baselineDialogueRatio: effectiveStyle.baselineDialogueRatio
        ) {
            tailSections.append(pacingCorrection)
        }

        if let cleanBeat = plannedBeat?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cleanBeat.isEmpty {
            tailSections.append("【本幕待写目标】\n- \(cleanBeat)")
        }

        var assembled: [LLMMessage] = []
        if !frozenSystemPrefix.isEmpty {
            assembled.append(.system(frozenSystemPrefix))
        }
        assembled.append(contentsOf: reFoldPlan.messages)

        let tailWorkspace = tailSections.joined(separator: "\n\n")
        if !tailWorkspace.isEmpty {
            assembled.append(.user(tailWorkspace))
        }
        if !cleanInstruction.isEmpty {
            assembled.append(.user(cleanInstruction))
        }

        let finalMessages = enableTools ? assembled : mergeConsecutiveNonSystemRoles(assembled)
        let activeTools = enableTools ? NarrativeReadTools.definitions : []

        return OrchestratedPrompt(
            messages: finalMessages,
            frozenSystemPrefix: frozenSystemPrefix,
            tools: activeTools,
            updatedReFoldBoundary: reFoldPlan.updatedBoundary,
            foldedTurnCount: reFoldPlan.foldedTurnCount,
            onStageEntityIDs: queryCone.onStageEntityIDs,
            usedFallbackBM25: usedFallbackBM25,
            estimatedInputTokens: TokenEstimator.estimate(messages: finalMessages)
        )
    }

    private static func buildPriorityNotice(
        globalPreset: String,
        aiFlavorRules: String
    ) -> String {
        let hasGlobalGuide = !globalPreset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasGlobalGuide else { return "" }
        return "【规则优先级】\n- 全局预设、启用技能与去 AI 味规则优先于单书仿写规范与文风范例。"
    }

    /// 仅在尾段正文对白明显偏密且本轮未要求写对话时，在尾部追加 1 句节奏调整，
    /// 正常密度下返回 nil，不触碰 Tier 0 缓存前缀。
    static func buildDialoguePacingCorrection(
        tailText: String,
        userInstruction: String,
        baselineDialogueRatio: Double?
    ) -> String? {
        let explicitDialogueRequest = ["对话", "对白", "交谈", "争吵", "质问", "谈话", "辩论", "套话", "审问"]
            .contains { userInstruction.contains($0) }
        guard !explicitDialogueRequest else { return nil }

        let recentTail = PromptComposer.codePointTail(tailText, limit: 1_500)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard recentTail.count >= 180 else { return nil }

        let tailRatio = StyleDistiller.dialogueRatio(of: recentTail)
        let consecutiveDialogue = StyleDistiller.trailingConsecutiveDialogueParagraphs(in: recentTail)
        let ratioThreshold = baselineDialogueRatio.map { min(0.45, max(0.32, $0 + 0.12)) } ?? 0.38

        guard tailRatio > ratioThreshold || consecutiveDialogue >= 4 else { return nil }
        return "【本轮节奏调整】\n- 上文对白比例偏高，本段请转为动作、环境细节与叙述推进，减少直接引语，避免连续问答。"
    }

    /// 构建语境感知选区改写提示词：注入前后文衔接片段、在场实体约束、活跃规则与仿写基准（StoryLens）。
    static func buildRewritePrompt(
        workspace: NarrativeState?,
        manuscript: String,
        range: NSRange,
        selection: String,
        instruction: String,
        settings: AppSettings
    ) -> [LLMMessage] {
        var systemParts = [
            "只改写【待改写片段】，严格保留未要求改动的人物事实、视角、时态与上下文衔接。只输出改写后的片段本身，不重复上下文、不解释、不加引号、不使用 Markdown、不复述要求。"
        ]
        if let styleTemplate = workspace?.preservedStyle.styleTemplate.trimmingCharacters(in: .whitespacesAndNewlines),
           !styleTemplate.isEmpty {
            systemParts.append("【仿写模板】\n\(styleTemplate)")
        }
        let flavor = settings.aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines)
        if !flavor.isEmpty {
            systemParts.append("【文风与去 AI 规范】\n\(flavor)")
        }

        let nsManuscript = manuscript as NSString
        let rawStart = max(0, min(range.location, nsManuscript.length))
        let safeStart = rawStart < nsManuscript.length
            ? nsManuscript.rangeOfComposedCharacterSequence(at: rawStart).location
            : rawStart
        let rawEnd = safeStart + min(nsManuscript.length - safeStart, max(0, range.length))
        let safeEnd = rawEnd < nsManuscript.length
            ? nsManuscript.rangeOfComposedCharacterSequence(at: rawEnd).location
            : rawEnd
        let beforeContext = PromptComposer.codePointTail(nsManuscript.substring(to: safeStart), limit: 500)
        let afterContext = String(nsManuscript.substring(from: safeEnd).prefix(300))
        let cleanInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)

        var userSections: [String] = []
        if let workspace {
            let rawState = workspace.currentState()
            let resolvedPOVID = workspace.activePOVCharacterID.flatMap {
                rawState.entityPages[$0]?.enabled == true ? $0 : nil
            }
            let state = povFilteredSnapshot(rawState, povCharacterID: resolvedPOVID)
            let scanText = [beforeContext, selection, cleanInstruction]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            let cone = buildQueryConeBlock(
                state: state,
                scanText: scanText,
                povCharacterID: resolvedPOVID
            )
            let currentBranchID = workspace.storyGraph.nodes[workspace.storyGraph.headNodeID]?.branchLabel
            let authorityRules = state.directiveLedger.renderedAuthorityBlock(
                branchID: currentBranchID,
                entityIDs: cone.onStageEntityIDs
            )
            if !authorityRules.isEmpty {
                userSections.append(authorityRules)
            }
            if !cone.block.isEmpty {
                userSections.append(cone.block)
            }
        }

        if !beforeContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            userSections.append("【上文衔接（仅供衔接，勿重复输出）】\n\(beforeContext)")
        }
        userSections.append("【待改写片段】\n\(selection)")
        if !afterContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            userSections.append("【下文衔接（仅供衔接，勿重复输出）】\n\(afterContext)")
        }
        let finalRequirement = cleanInstruction.isEmpty
            ? "保留原意和人物视角，让文字更自然、更有画面感。"
            : cleanInstruction
        userSections.append("【改写要求】\n\(finalRequirement)")

        return [
            .system(systemParts.joined(separator: "\n\n")),
            .user(userSections.joined(separator: "\n\n")),
        ]
    }

    /// 无工具路径下合并连续同角色非 system 消息，满足严格角色交替的兼容网关要求。
    private static func mergeConsecutiveNonSystemRoles(_ messages: [LLMMessage]) -> [LLMMessage] {
        var result: [LLMMessage] = []
        for msg in messages {
            if msg.role != "system",
               var last = result.last,
               last.role == msg.role,
               msg.toolCalls == nil,
               last.toolCalls == nil {
                last.content = last.content.isEmpty
                    ? msg.content
                    : (msg.content.isEmpty ? last.content : last.content + "\n\n" + msg.content)
                result[result.count - 1] = last
            } else {
                result.append(msg)
            }
        }
        return result
    }

    private static func buildLexicalPrefetchSection(
        workspace: NarrativeState,
        state: NarrativeSnapshot,
        onStageEntityIDs: Set<String>,
        povCharacterID: String?,
        causalPrefix: String,
        tailText: String,
        scanText: String,
        cleanInstruction: String,
        causalCutoff: Int?,
        sceneBoundaryOffset: Int?,
        inputBudget: Int,
        enableTools: Bool,
        bm25Index: ManuscriptIndex.IncrementalBM25Index?
    ) -> (section: String?, usedFallbackBM25: Bool) {
        let onStageNames = onStageEntityIDs.compactMap { state.entityPages[$0]?.name }
        let maxExcerpts = enableTools ? 1 : 2
        let maxAnchors = enableTools ? 3 : 4
        let recallBudget = enableTools
            ? min(220, max(120, inputBudget / 16))
            : min(480, max(180, inputBudget / 10))
        // 换场边界激活时仅允许检索本场起点的正文，避免前场高刺激原文回流（前情交由档案与摘要承接）。
        let minOffset: Int
        if let boundary = sceneBoundaryOffset, boundary > 0 {
            minOffset = causalCutoff.map { min(boundary, $0) } ?? boundary
        } else {
            minOffset = 0
        }

        let domainTerms = state.domainTerms()
        let povBlindSpots: [EpistemicBelief] = povCharacterID.map {
            state.beliefs(for: $0).filter { !$0.knowsSecret }
        } ?? []

        let rawExcerpts: [ManuscriptIndex.Excerpt]
        if let bm25Index, bm25Index.cachedPageCount > 0 {
            rawExcerpts = bm25Index.recall(
                queryTerms: onStageNames,
                instructionText: cleanInstruction,
                domainTerms: domainTerms,
                causalLimit: causalCutoff,
                minUTF16Offset: minOffset,
                excludeTrailingUTF16: (tailText as NSString).length,
                maxResults: maxExcerpts,
                maxTokens: recallBudget
            )
        } else if minOffset > 0 {
            let prefixNS = causalPrefix as NSString
            if minOffset >= prefixNS.length {
                rawExcerpts = []
            } else {
                let safeMinOffset = prefixNS.rangeOfComposedCharacterSequence(at: minOffset).location
                rawExcerpts = ManuscriptIndex.recallHistoricalExcerpts(
                    fullManuscript: prefixNS.substring(from: safeMinOffset),
                    activeWindowText: tailText,
                    queryTerms: onStageNames,
                    instructionText: cleanInstruction,
                    domainTerms: domainTerms,
                    causalLimit: nil,
                    maxResults: maxExcerpts,
                    maxTokens: recallBudget
                )
            }
        } else {
            rawExcerpts = ManuscriptIndex.recallHistoricalExcerpts(
                fullManuscript: causalPrefix,
                activeWindowText: tailText,
                queryTerms: onStageNames,
                instructionText: cleanInstruction,
                domainTerms: domainTerms,
                causalLimit: causalCutoff,
                maxResults: maxExcerpts,
                maxTokens: recallBudget
            )
        }
        let excerpts: [ManuscriptIndex.Excerpt] = povBlindSpots.isEmpty
            ? rawExcerpts
            : rawExcerpts.filter { !isTextMaskedByPOVBlindSpot($0.text, povBlindSpots: povBlindSpots) }

        let anchorQuery = cleanInstruction.isEmpty ? scanText : cleanInstruction
        let rawHits = workspace.anchorIndex
            .anchors(beforeUTF16: causalCutoff)
            .filter { anchor in
                if minOffset > 0, anchor.span.utf16Start < minOffset {
                    return false
                }
                guard tailText.isEmpty || !tailText.contains(anchor.span.quote) else {
                    return false
                }
                if !povBlindSpots.isEmpty,
                   isTextMaskedByPOVBlindSpot(anchor.surfaceText + " " + anchor.span.quote, povBlindSpots: povBlindSpots) {
                    return false
                }
                return anchorQuery.localizedCaseInsensitiveContains(anchor.surfaceText)
                    || onStageNames.contains { name in
                        !name.isEmpty && (
                            anchor.surfaceText.localizedCaseInsensitiveContains(name)
                                || anchor.span.quote.localizedCaseInsensitiveContains(name)
                        )
                    }
            }
            .sorted { lhs, rhs in
                let leftScore = anchorPriorityScore(lhs, instruction: cleanInstruction)
                let rightScore = anchorPriorityScore(rhs, instruction: cleanInstruction)
                if leftScore != rightScore { return leftScore > rightScore }
                return lhs.span.utf16Start > rhs.span.utf16Start
            }

        var seenAnchorKeys = Set<String>()
        var anchorHits: [MechanicalAnchor] = []
        for hit in rawHits {
            let dedupKey = "\(hit.kind.rawValue)\u{1F}\(hit.surfaceText)\u{1F}\(hit.span.paragraphHash)"
            guard seenAnchorKeys.insert(dedupKey).inserted else { continue }
            anchorHits.append(hit)
            if anchorHits.count >= maxAnchors { break }
        }
        // 按正文时间顺序重排锚点，防止高分早段内容与后段发生时序倒错。
        anchorHits.sort {
            if $0.span.utf16Start != $1.span.utf16Start {
                return $0.span.utf16Start < $1.span.utf16Start
            }
            return $0.id < $1.id
        }

        var lines: [String] = []
        if !excerpts.isEmpty {
            let header = enableTools
                ? "【高关联早期细节预检（需更多原文可调用 grep_manuscript / read_entity_page）】"
                : "【自动预检早期正文片段】"
            lines.append(header)
            for item in excerpts {
                lines.append(item.text)
            }
        }
        if !anchorHits.isEmpty {
            lines.append(enableTools ? "【高关联细节锚点】" : "【关联细节锚点】")
            for hit in anchorHits {
                lines.append("- [\(hit.kind.rawValue)] \(hit.surfaceText)：\(hit.span.quote)")
            }
        }
        if !enableTools {
            let structuredLines = buildStructuredBM25FPrefetchLines(
                state: state,
                onStageEntityIDs: onStageEntityIDs,
                povCharacterID: povCharacterID,
                cleanInstruction: cleanInstruction,
                tailText: tailText,
                domainTerms: domainTerms
            )
            if !structuredLines.isEmpty {
                lines.append(contentsOf: structuredLines)
            }
        }
        guard !lines.isEmpty else { return (nil, false) }
        // 明确状态时序优先级：早期细节回忆不得覆盖当前在场事实与关键事件（抗状态漂移）。
        let precedenceRule = "以下早期片段与锚点仅作细节回忆；若与当前在场事实、关键事件或正文状态冲突，一律以当前最新状态为准。"
        return (([precedenceRule] + lines).joined(separator: "\n"), !enableTools)
    }

    private static func anchorPriorityScore(
        _ anchor: MechanicalAnchor,
        instruction: String
    ) -> Int {
        var score = 0
        if !instruction.isEmpty, instruction.localizedCaseInsensitiveContains(anchor.surfaceText) {
            score += 4
        }
        switch anchor.kind {
        case .artifactOrCount:
            score += 3
        case .timeMarker, .location:
            score += 2
        case .entityMention:
            score += 1
        }
        return score
    }

    /// 视角盲区过滤：当前存在 POV 视角且该角色在特定主题上不知情时，
    /// 同步裁剪关联该秘密主题的历史事件与待推进伏笔，避免全知事件/伏笔旁路泄密。
    private static func povFilteredSnapshot(
        _ state: NarrativeSnapshot,
        povCharacterID: String?
    ) -> NarrativeSnapshot {
        guard let povCharacterID else { return state }
        let povBlindSpots = state.beliefs(for: povCharacterID).filter { !$0.knowsSecret }
        guard !povBlindSpots.isEmpty else { return state }

        var filtered = state
        filtered.episodicEvents = state.episodicEvents.filter { _, event in
            let combined = [
                event.title, event.arcTitle, event.scene,
                event.cause, event.development, event.outcome,
            ].joined(separator: " ")
            return !isTextMaskedByPOVBlindSpot(combined, povBlindSpots: povBlindSpots)
        }
        filtered.threads = state.threads.filter { _, thread in
            let combined = ([thread.goal, thread.activationCue] + thread.evidenceAnchors.map(\.quote))
                .joined(separator: " ")
            return !isTextMaskedByPOVBlindSpot(combined, povBlindSpots: povBlindSpots)
        }
        return filtered
    }

    private static func isTextMaskedByPOVBlindSpot(
        _ text: String,
        povBlindSpots: [EpistemicBelief]
    ) -> Bool {
        guard !text.isEmpty, !povBlindSpots.isEmpty else { return false }
        return povBlindSpots.contains { belief in
            let topic = belief.topic.trimmingCharacters(in: .whitespacesAndNewlines)
            guard topic.count >= 2 else { return false }
            return text.localizedCaseInsensitiveContains(topic)
        }
    }
}
