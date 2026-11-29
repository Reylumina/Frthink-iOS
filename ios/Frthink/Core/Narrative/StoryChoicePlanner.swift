import Foundation

/// 下一步剧情走向分支推演的解析失败错误。
enum StoryChoiceParseError: Error, LocalizedError, Equatable {
    case noJSON
    case invalidStructure(String)

    var errorDescription: String? {
        switch self {
        case .noJSON:
            return "推演响应中未找到有效 JSON 对象"
        case .invalidStructure(let detail):
            return "分支推演 JSON 结构无效：\(detail)"
        }
    }
}

/// 单条可供作者点选定调的后续剧情分支选项。
struct StoryChoice: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    var direction: String
    var tensionHook: String
    var involvedEntityIDs: [String]

    init(
        id: String = UUID().uuidString,
        title: String,
        direction: String,
        tensionHook: String,
        involvedEntityIDs: [String] = []
    ) {
        self.id = id
        self.title = title
        self.direction = direction
        self.tensionHook = tensionHook
        self.involvedEntityIDs = involvedEntityIDs
    }
}

/// 正交剧情推进维度，配合外部随机抽签分配给各候选槽位，避免选项趋同。
enum StoryDirectionAxis: String, CaseIterable, Codable, Hashable {
    case proactiveAction
    case epistemicShift
    case externalCatalyst
    case slowBurnSetup
    case stakesEscalation
    case scenePivot

    var label: String {
        switch self {
        case .proactiveAction: return "主动推进"
        case .epistemicShift: return "信息差"
        case .externalCatalyst: return "外部介入"
        case .slowBurnSetup: return "蓄势缓冲"
        case .stakesEscalation: return "压力与取舍"
        case .scenePivot: return "场景切换"
        }
    }

    var directive: String {
        switch self {
        case .proactiveAction:
            return "由在场角色主动采取具体行动或决定，改变当前位置、物品归属或人际关系。"
        case .epistemicShift:
            return "利用既有盲区、隐藏动机或线索制造延迟揭示、起疑或误判，不直接挑明底牌。"
        case .externalCatalyst:
            return "引入环境变化、第三方到场、突发消息或未决事件，打破当前僵局。"
        case .slowBurnSetup:
            return "暂不给出结论，通过具体动作、环境细节或心理变化铺垫情绪与悬念。"
        case .stakesEscalation:
            return "在人物底线内引入现实阻碍、时间限制或两难选择，促使角色表态或行动。"
        case .scenePivot:
            return "收束当前停滞状态，自然过渡到下一时间、地点或叙事焦点。"
        }
    }
}

/// 剧情走向推演上下文，聚焦故事设定、视角盲区与近期作者意图。
struct StoryChoicePlanningContext {
    var globalPreset: String
    var skills: [Skill]
    var universes: [UniverseEntry]
    var povCharacterID: String?
    var recentUserIntents: [String]
    /// 本轮需避开的已展示走向标题，防止重复输出相近方案。
    var excludedTitles: [String]
    /// 预先抽定的推进维度；为空时由规划器自动抽取。
    var preferredAxes: [StoryDirectionAxis]

    init(
        globalPreset: String = "",
        skills: [Skill] = [],
        universes: [UniverseEntry] = [],
        povCharacterID: String? = nil,
        recentUserIntents: [String] = [],
        excludedTitles: [String] = [],
        preferredAxes: [StoryDirectionAxis] = []
    ) {
        self.globalPreset = globalPreset
        self.skills = skills
        self.universes = universes
        self.povCharacterID = povCharacterID
        self.recentUserIntents = recentUserIntents
        self.excludedTitles = excludedTitles
        self.preferredAxes = preferredAxes
    }
}

/// 分支剧情推演规划器：
/// 按正交推进维度结合外部随机抽签，在遵守全局基调、人物底线与视角盲区的前提下生成 2 至 3 条可执行节拍。
enum StoryChoicePlanner {

    static let recommendedTemperature: Double = 0.75

    /// 使用外部随机数生成器抽取互不重复的推进维度，优先轮换尚未展示的维度。
    static func sampleAxes(
        count: Int,
        excluding used: Set<StoryDirectionAxis> = []
    ) -> [StoryDirectionAxis] {
        var rng = SystemRandomNumberGenerator()
        return sampleAxes(count: count, excluding: used, using: &rng)
    }

    static func sampleAxes<G: RandomNumberGenerator>(
        count: Int,
        excluding used: Set<StoryDirectionAxis> = [],
        using generator: inout G
    ) -> [StoryDirectionAxis] {
        let target = min(max(count, 1), StoryDirectionAxis.allCases.count)
        var fresh = StoryDirectionAxis.allCases.filter { !used.contains($0) }
        var recycled = StoryDirectionAxis.allCases.filter { used.contains($0) }
        fresh.shuffle(using: &generator)
        recycled.shuffle(using: &generator)
        return Array((fresh + recycled).prefix(target))
    }

    static func buildPlanningMessages(
        state: MaterializedNarrativeState,
        manuscriptTail: String,
        desiredCount: Int = 3,
        context: StoryChoicePlanningContext = StoryChoicePlanningContext()
    ) -> [LLMMessage] {
        let count = min(max(desiredCount, 2), 3)
        let tail = manuscriptTail.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedAxes: [StoryDirectionAxis] = {
            var unique: [StoryDirectionAxis] = []
            for axis in context.preferredAxes where !unique.contains(axis) {
                unique.append(axis)
                if unique.count >= count { break }
            }
            if unique.count < count {
                unique.append(contentsOf: sampleAxes(count: count - unique.count, excluding: Set(unique)))
            }
            return Array(unique.prefix(count))
        }()

        let slotInstructions = selectedAxes.enumerated().map { idx, axis in
            "- 选项 \(idx + 1)（\(axis.label)）：\(axis.directive)"
        }.joined(separator: "\n")

        let systemPrompt = """
        紧接「当前正文末尾」的处境，严格遵守全局基调、写作规则、在场角色底线与视角盲区，按下方指定的 \(count) 个推进维度，各构思 1 个结构迥异、可直接用于续写的场景节拍。
        只返回一个严格 JSON 对象（不输出额外说明）：
        {"choices":[{"title":"","direction":"","tone_note":"","involved_entity_ids":[""]}]}
        本批指定的 \(count) 个槽位分工（一一对应，不得将同一思路改写为多个选项）：
        \(slotInstructions)
        硬性约束：
        1. 忠于全局基调、长期写作规则与在场人物底线；日常或舒缓语境下保持生活质感，同时推动局面产生实际变化。
        2. 严禁让处于未知盲区的视角角色凭空知晓未公开的秘密，也不得作出违背既有客观事实的动作。
        3. `direction` 用 40 至 95 字写明具体可执行的场景推进（起始动作、局势变化与收尾落点），侧重事件与行动，不代写大段台词，也不以连续问答填充篇幅。
        4. `title` 用 4 至 10 字概括动作或转折焦点；`tone_note` 用 10 至 24 字说明本幕节奏与描写重心（例如「蓄势铺垫，以动作和环境细节为主，减少对白」「借旧线索引发立场分歧」「自然转场，切入新地点」）。
        5. 若提供了「本批避开的已展示方向」，必须给出不同的切入动作或场景变化。
        """

        var userSections: [String] = []

        var creativeBaselineLines: [String] = []
        let cleanPreset = context.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanPreset.isEmpty {
            creativeBaselineLines.append(cleanPreset)
        }
        for skill in context.skills where skill.enabled {
            if let block = skill.promptBlock {
                creativeBaselineLines.append(block)
            }
        }
        for universe in context.universes where universe.enabled {
            let cleanTitle = universe.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanBody = universe.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty || !cleanBody.isEmpty else { continue }
            creativeBaselineLines.append(
                PromptLibrary.render(PromptLibrary.universeBlockTemplate, [
                    "宇宙名": cleanTitle.isEmpty ? "共享世界书" : cleanTitle,
                    "内容": cleanBody,
                ])
            )
        }
        let alwaysOnLore = state.entityPages.values
            .filter { $0.enabled && $0.kind == .lore && $0.activationMode == .always }
            .sorted { $0.name < $1.name }
        if !alwaysOnLore.isEmpty {
            let loreText = alwaysOnLore.prefix(12).map { page in
                let detail = !page.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    : page.identity.trimmingCharacters(in: .whitespacesAndNewlines)
                return detail.isEmpty ? "- \(page.name)" : "- \(page.name)：\(detail)"
            }.joined(separator: "\n")
            creativeBaselineLines.append("【常驻世界观】\n\(loreText)")
        }
        if !creativeBaselineLines.isEmpty {
            userSections.append("【作者创作基准（必须优先遵守）】\n" + creativeBaselineLines.joined(separator: "\n\n"))
        }

        let authorityBlock = state.directiveLedger.renderedAuthorityBlock()
        if !authorityBlock.isEmpty {
            userSections.append(authorityBlock)
        }

        let cleanExcluded = context.excludedTitles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanExcluded.isEmpty {
            userSections.append(
                "【本批避开的已展示方向（避免重复相近思路）】\n"
                    + cleanExcluded.suffix(9).map { "- \($0)" }.joined(separator: "\n")
            )
        }

        let recentIntents = context.recentUserIntents
            .suffix(2)
            .compactMap { raw -> String? in
                let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: " ")
                guard !clean.isEmpty else { return nil }
                let clipped = clean.count > 100 ? String(clean.prefix(100)) + "…" : clean
                return "- \(clipped)"
            }
        if !recentIntents.isEmpty {
            userSections.append("【近期作者意图】\n" + recentIntents.joined(separator: "\n"))
        }

        let resolvedPOVID = context.povCharacterID.flatMap {
            state.entityPages[$0]?.enabled == true ? $0 : nil
        }
        let povBlindSpots: [EpistemicBelief] = resolvedPOVID.map {
            state.beliefs(for: $0).filter { !$0.knowsSecret }
        } ?? []

        if let povID = resolvedPOVID,
           let povPage = state.entityPages[povID],
           !povBlindSpots.isEmpty {
            let blindLines = povBlindSpots.map { belief in
                "- 盲区[\(belief.topic)]：\(belief.believedTruth)"
            }
            userSections.append(
                "【当前视角（POV：\(povPage.name)）信息盲区（禁止选项提前泄密）】\n"
                    + blindLines.joined(separator: "\n")
            )
        }

        let sceneCandidates = state.entityPages.values
            .filter { $0.enabled && !($0.kind == .lore && $0.activationMode == .always) }
            .sorted { lhs, rhs in
                let lhsMentioned = matchesSceneTail(lhs, in: tail)
                let rhsMentioned = matchesSceneTail(rhs, in: tail)
                if lhsMentioned != rhsMentioned { return lhsMentioned && !rhsMentioned }
                let lhsPOV = (lhs.id == resolvedPOVID)
                let rhsPOV = (rhs.id == resolvedPOVID)
                if lhsPOV != rhsPOV { return lhsPOV && !rhsPOV }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }
            .prefix(10)

        if !sceneCandidates.isEmpty {
            let entityLines = sceneCandidates.map { page in
                formatEntityPersonaLine(
                    page: page,
                    state: state,
                    povCharacterID: resolvedPOVID,
                    povBlindSpots: povBlindSpots
                )
            }
            userSections.append("【在场及关联角色/设定人设】\n" + entityLines.joined(separator: "\n"))
        }

        let ongoingEvents = state.sortedEpisodicEvents()
            .filter { $0.status == .ongoing }
            .prefix(5)
        if !ongoingEvents.isEmpty {
            userSections.append(
                "【进行中关键事件】\n" + ongoingEvents.map { "- \($0.formattedSummaryLine)" }.joined(separator: "\n")
            )
        }

        let readyOrPendingThreads = state.threads.values
            .filter { $0.state == .ready || $0.state == .pending }
            .sorted { lhs, rhs in
                if lhs.state != rhs.state { return lhs.state == .ready }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }
            .prefix(6)
        if !readyOrPendingThreads.isEmpty {
            let lines = readyOrPendingThreads.map { thread in
                let cue = thread.activationCue.isEmpty ? "" : "（触发条件：\(thread.activationCue)）"
                return "- [\(thread.state.rawValue)/\(thread.id)] \(thread.goal)\(cue)"
            }
            userSections.append("【可用未决线索（仅在顺理成章时酌情照应）】\n" + lines.joined(separator: "\n"))
        }

        let recentScenes = state.pyramid.recentSceneCards.suffix(4)
        if !recentScenes.isEmpty {
            userSections.append("【最近场景卡】\n" + recentScenes.map { "- \($0)" }.joined(separator: "\n"))
        }

        userSections.append("【当前正文末尾】\n" + (tail.isEmpty ? "（暂无正文）" : tail))

        return [
            .system(systemPrompt),
            .user(userSections.joined(separator: "\n\n")),
        ]
    }

    static func parseChoices(from raw: String, limit: Int = 3) throws -> [StoryChoice] {
        guard let jsonString = NarrativeJSONScanner.extractFirstJSONObject(from: raw) else {
            throw StoryChoiceParseError.noJSON
        }
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw StoryChoiceParseError.invalidStructure("无法解析为 JSON 字典")
        }
        guard let rawChoices = (object["choices"] ?? object["branches"] ?? object["options"]) as? [[String: Any]] else {
            throw StoryChoiceParseError.invalidStructure("缺少 choices 数组")
        }

        let maxCount = max(1, limit)
        var parsed: [StoryChoice] = []
        var seenTitles = Set<String>()

        for item in rawChoices {
            let title = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["title", "name", "label"])
            let direction = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["direction", "plot", "summary", "action"])
            let toneNote = NarrativeJSONScanner.firstNonEmptyString(
                item,
                keys: ["tone_note", "toneNote", "note", "tension_hook", "tensionHook", "hook", "risk"]
            )
            guard !title.isEmpty, !direction.isEmpty else { continue }
            guard seenTitles.insert(title).inserted else { continue }

            let entityIDs = ((item["involved_entity_ids"] ?? item["involvedEntityIDs"]) as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            parsed.append(
                StoryChoice(
                    id: "choice_\(parsed.count + 1)_\(SummaryKey.sha256Hex(title).prefix(8))",
                    title: title,
                    direction: direction,
                    tensionHook: toneNote,
                    involvedEntityIDs: entityIDs
                )
            )
            if parsed.count >= maxCount {
                break
            }
        }

        guard !parsed.isEmpty else {
            throw StoryChoiceParseError.invalidStructure("choices 列表为空或缺少必要字段")
        }
        return parsed
    }

    private static func matchesSceneTail(_ page: EntityPage, in tail: String) -> Bool {
        guard !tail.isEmpty else { return false }
        let cleanName = page.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanName.isEmpty, tail.localizedCaseInsensitiveContains(cleanName) {
            return true
        }
        if page.aliases.contains(where: { !$0.isEmpty && tail.localizedCaseInsensitiveContains($0) }) {
            return true
        }
        return page.triggerKeywords.contains { !$0.isEmpty && tail.localizedCaseInsensitiveContains($0) }
    }

    private static func formatEntityPersonaLine(
        page: EntityPage,
        state: MaterializedNarrativeState,
        povCharacterID: String?,
        povBlindSpots: [EpistemicBelief]
    ) -> String {
        var parts: [String] = []
        let cleanIdentity = page.identity.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanIdentity.isEmpty {
            parts.append("\(page.kind.identityLabel)：\(cleanIdentity)")
        }
        let cleanSummary = page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSummary.isEmpty {
            parts.append("\(page.kind.summaryLabel)：\(NarrativeEntityResolver.trimToSentenceBoundary(cleanSummary, maxLength: 140))")
        }
        if page.kind == .character {
            let cleanVoice = page.voiceProfile.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanVoice.isEmpty {
                parts.append("说话风格：\(cleanVoice)")
            }
        }
        if !page.hardBoundaries.isEmpty {
            parts.append("\(page.kind.boundariesLabel)：\(page.hardBoundaries.joined(separator: "；"))")
        }
        let filteredFacts = state.facts(for: page.id)
            .filter { fact in
                povBlindSpots.isEmpty
                    || !NarrativeContextOrchestrator.isFactMaskedByPOVBlindSpot(
                        fact,
                        page: page,
                        povBlindSpots: povBlindSpots
                    )
            }
            .prefix(4)
            .map { "\(NarrativeContextOrchestrator.localizedFactAttribute($0.attribute))=\($0.value)" }
        if !filteredFacts.isEmpty {
            parts.append("近况：" + filteredFacts.joined(separator: "；"))
        }
        if page.kind == .character, let povCharacterID, page.id != povCharacterID {
            let publicBeliefs = state.beliefs(for: page.id)
                .filter { !$0.knowsSecret }
                .prefix(2)
                .map { "认知[\($0.topic)]：\($0.believedTruth)" }
            if !publicBeliefs.isEmpty {
                parts.append(contentsOf: publicBeliefs)
            }
        }
        return parts.isEmpty
            ? "- [\(page.id)] \(page.name)"
            : "- [\(page.id)] \(page.name)：" + parts.joined(separator: "｜")
    }
}
