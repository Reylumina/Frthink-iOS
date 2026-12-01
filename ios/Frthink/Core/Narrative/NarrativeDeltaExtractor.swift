import Foundation

/// 单步叙事增量解析失败错误。
enum NarrativeDeltaParseError: Error, LocalizedError, Equatable {
    case noJSON
    case invalidStructure(String)

    var errorDescription: String? {
        switch self {
        case .noJSON:
            return "模型响应中未找到有效 JSON 对象"
        case .invalidStructure(let detail):
            return "增量 JSON 结构无效：\(detail)"
        }
    }
}

/// 后台增量抽取判定的前一段叙事层级。
enum SceneNarrativeLayer: String, Codable, Hashable {
    /// 同场客观正文的连续推进。
    case canonOngoing = "canon_ongoing"
    /// 前一场客观戏份已明确收尾并切换至新场景。
    case canonClosed = "canon_closed"
    /// 非现实/主观心理或回忆插曲，不代表当前物理世界已发生的客观改变。
    case subjectiveInsert = "subjective_insert"
}

/// 场景切换与前情衔接信号：在现有单步抽取中顺带判定是否发生换场，并强制保留显式时间锚点。
struct SceneTransitionSignal: Codable, Hashable {
    var shifted: Bool
    var previousLayer: SceneNarrativeLayer
    var timeAnchor: String
    var neutralBridge: String

    var shouldAutoPrune: Bool {
        shifted || previousLayer != .canonOngoing
    }

    var formattedBridge: String {
        let cleanTime = timeAnchor.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBridge = neutralBridge.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTime.isEmpty && !cleanBridge.isEmpty {
            return "[\(cleanTime)] \(cleanBridge)"
        }
        return cleanBridge.isEmpty ? cleanTime : cleanBridge
    }
}

/// 单步叙事增量抽取结果：除增量载荷外，记录被丢弃的臆断计划条数、无原文引用降权条数与换场信号。
struct NarrativeDeltaExtractionResult: Codable, Hashable {
    var delta: PlotNodeDelta
    var droppedSpeculativeCount: Int
    var ungroundedFactCount: Int
    var sceneTransition: SceneTransitionSignal?

    init(
        delta: PlotNodeDelta = PlotNodeDelta(),
        droppedSpeculativeCount: Int = 0,
        ungroundedFactCount: Int = 0,
        sceneTransition: SceneTransitionSignal? = nil
    ) {
        self.delta = delta
        self.droppedSpeculativeCount = droppedSpeculativeCount
        self.ungroundedFactCount = ungroundedFactCount
        self.sceneTransition = sceneTransition
    }
}

/// 单步结构化事实与伏笔增量抽取器：
/// 提示词约束后台小模型只抽取「已写定正文中确凿发生的变更」，禁止生成未来计划或 TODO，
/// 解析阶段并依据原文 quote 是否命中决定权威等级（命中正文升为 `.canonProseQuote`，无凭据降为 `.inferredByAI`）。
enum NarrativeDeltaExtractor {

    private static let speculativeTopKeys: Set<String> = [
        "todo", "todos", "next_step", "next_steps", "plan", "plans", "future_plans", "suggestions",
    ]

    static let speculativeThreadActions: Set<String> = [
        "todo", "plan", "planned", "next_step", "suggestion",
    ]

    static func buildExtractionPayload(
        excerpt: String,
        leadingContext: String = "",
        knownEntities: [EntityPage],
        existingFactsByEntity: [String: [WorldFactEvent]] = [:],
        existingBeliefsByCharacter: [String: [EpistemicBelief]] = [:],
        activeThreads: [ProspectiveThread],
        activeEvents: [EpisodicEvent] = []
    ) -> (messages: [LLMMessage], mapping: NarrativeEntityResolver.ExtractionIDMapping) {
        let scanContext = leadingContext.isEmpty ? excerpt : (leadingContext + "\n" + excerpt)
        let prioritizedEntities = prioritizeKnownEntities(knownEntities, in: scanContext, limit: 20)
        let entityNamesByID = Dictionary(uniqueKeysWithValues: knownEntities.map { ($0.id, $0.name) })
        let prioritizedEvents = prioritizeActiveEvents(
            activeEvents,
            in: scanContext,
            entityNamesByID: entityNamesByID,
            limit: 12
        )
        let sortedThreads = activeThreads.sorted { $0.id < $1.id }
        let relevantFacts = NarrativeEntityExtractor.collectRelevantFacts(
            for: prioritizedEntities,
            existingFactsByEntity: existingFactsByEntity,
            perEntityLimit: 6
        )
        let relevantBeliefs = collectRelevantBeliefs(
            for: prioritizedEntities,
            existingBeliefsByCharacter: existingBeliefsByCharacter,
            perCharacterLimit: 4
        )
        let mapping = NarrativeEntityResolver.ExtractionIDMapping.build(
            entities: prioritizedEntities,
            events: prioritizedEvents,
            threads: sortedThreads,
            facts: relevantFacts,
            beliefs: relevantBeliefs
        )

        let systemPrompt = """
        从新增小说正文中抽取已明确发生的状态变更，返回一个严格 JSON 对象。
        给定一段刚刚采纳落盘的小说正文，以及带短编号（如 E1、F1、B1、EV1、T1）的已知实体与活跃近况、角色认知、进行中事件、未决伏笔列表，仅抽取「本段新增正文」中「已明确发生」的状态变化：
        {"new_entities":[{"name":"","kind":"character|location|artifact|lore","identity":"","aliases":[""],"trigger_keywords":[""],"quote":""}],"facts":[{"entity_id":"","attribute":"","value":"","quote":"","retracted":false}],"negated_fact_ids":[""],"beliefs":[{"belief_id":"","character_id":"","topic":"","believed_truth":"","knows_secret":false,"quote":""}],"negated_belief_ids":[""],"threads":[{"thread_id":"","action":"plant|ready|enacted|satisfied|invalidated|update","goal":"","activation_cue":"","recurrence":"once|recurring","related_entity_ids":[""],"quote":""}],"events":[{"id":"","title":"","arc":"","scene":"","participants":[""],"cause":"","development":"","outcome":"","status":"ongoing|resolved","quote":""}],"scene_card":"","scene_transition":{"shifted":false,"previous_layer":"canon_ongoing|canon_closed|subjective_insert","time_anchor":"","neutral_bridge":""}}
        硬性约束：
        1. 严禁输出 todo、next_steps、未来剧情计划或创作建议，只记录已经发生的持久化状态事实、角色已知/未知信息变化、关键事件与伏笔状态迁移。
        2. 引用已知实体时，`facts.entity_id`、`beliefs.character_id`、`events.participants` 与 `threads.related_entity_ids` 必须优先填写已知实体短编号（如 `"E1"`）；若引用本次 `new_entities` 中刚新建的实体，请填写 `"NEW:实体名"`（如 `"NEW:沈清秋"`）；更新已有角色认知必须填写认知短编号（如 `"B1"`）；延续已有进行中事件请填写事件短编号（如 `"EV1"`），推进已有伏笔请填写伏笔短编号（如 `"T1"`）。
        3. new_entities 仅收录本段新出场、不在已知实体列表内且正文有明确专名的实体，严格区分四类：`character`（人物）、`location`（物理地点）、`artifact`（可持有物件）、`lore`（世界观体系、势力、规则或历史概念；`trigger_keywords` 填正文中能带出该词条的关键词，不要把戏外作者写作规范归入 `lore`）。
        4. 禁止把无归属泛称或临时职务称谓（如「师父」「掌柜」「小二」「侍卫」「黑衣人」「少年」「老者」「大人」「路人」）单独建为实体，也不要把这类泛称写入任何实体的 aliases，避免混淆归属。
        5. 每条 new_entities、facts 和 events 尽量附上正文逐字短引用 quote；无法从原文找到依据时留空，禁止编造。
        6. beliefs 仅在正文明确写出关键秘密、隐瞒、误判或知情状态转变且能附上原文逐字短引用 quote 时才记录，禁止臆测常规认知状态。若本段改变了下方已有认知（如 `B1` 从不知情转为已知真相，或误判内容有变），必须把 `"B1"` 填入 `belief_id` 原位覆盖更新，不得改换主题重复新建。
        7. facts 的 `attribute` 严格选用规范英文键：`character` 用 `location`、`possession`（或 `possession:<物件>`）、`condition`、`goal`、`status`、`relation:<对象名>`；`location` 用 `layout`、`atmosphere`、`access`、`status`；`artifact` 用 `owner`、`location`、`capability`、`cost`、`status`；`lore` 用 `rule`、`faction`、`history`、`exception`、`status`。严禁把推门、倒茶、质问等瞬时动作（action）、修辞比喻或单句试探话术写入 facts。
        8. events 仅在正文发生、推进或完结实质性剧情事件时填写；同一场景的连续推进必须复用「进行中关键事件」的短编号（只补充新增的 development / outcome，不要重开碎片事件）；完结时将 status 设为 resolved。
        9. threads 推进或收束时优先复用已知伏笔短编号；若一次性伏笔（once）在本段正文已经彻底兑现或解答，直接输出 action 为 satisfied。
        10. 若本段没有任何需要记录的状态变化，对应数组留空即可。
        11. scene_transition 仅在明确发生场次边界切换（时间跳跃、地点转移、叙事视角切分或上一冲突完结）时置 shifted 为 true，同一场戏连续对话动作保持 false；time_anchor 必须保留明确时间点与停留时长线索；neutral_bridge 用 1 句客观中性事实概括前情结果（剥离感官与情绪渲染）；若本段属于主观心理或回忆插曲而未实际改变物理世界，将 previous_layer 设为 subjective_insert 且不得向 facts 写入客观变更。
        12. 若本段正文明确推翻、完成或使下方某条已知实体「当前近况」（如 `F1`）过时失效，请将对应短编号填入 `negated_fact_ids`（如 `["F1"]`）；若某条角色「当前认知」（如 `B1`）因真相全面公开成为常识或已被彻底推翻而不再构成信息差，请将其短编号填入 `negated_belief_ids`（如 `["B1"]`）。
        """

        var lines: [String] = []
        if !prioritizedEntities.isEmpty {
            lines.append("【已知实体与当前近况（优先填写短编号 E1/F1/B1…）】")
            for entity in prioritizedEntities {
                let shortID = mapping.entityRealToShort[entity.id] ?? entity.id
                let aliasText = entity.aliases.isEmpty
                    ? ""
                    : "（别名：" + entity.aliases.joined(separator: "、") + "）"
                let anchorSource = !entity.identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? entity.identity
                    : entity.summary
                let cleanAnchor = anchorSource
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: "；")
                let clippedAnchor = cleanAnchor.count > 40
                    ? String(cleanAnchor.prefix(40)) + "…"
                    : cleanAnchor
                let anchorSuffix = clippedAnchor.isEmpty ? "" : "：\(clippedAnchor)"
                lines.append("- \(shortID) | \(entity.name)\(aliasText) [\(entity.kind.rawValue)]\(anchorSuffix)")

                let entityFacts = (existingFactsByEntity[entity.id] ?? [])
                    .filter { !$0.isRetracted }
                    .sorted { lhs, rhs in
                        if lhs.attribute != rhs.attribute { return lhs.attribute < rhs.attribute }
                        return lhs.id < rhs.id
                    }
                    .prefix(6)
                if !entityFacts.isEmpty {
                    let factTokens = entityFacts.map { fact in
                        let fShort = mapping.factRealToShort[fact.id] ?? fact.id
                        return "\(fShort)[\(fact.attribute)]=\(fact.value)"
                    }
                    lines.append("  当前近况：" + factTokens.joined(separator: "；"))
                }

                if entity.kind == .character {
                    let entityBeliefs = sortedActiveBeliefs(
                        existingBeliefsByCharacter[entity.id] ?? [],
                        limit: 4
                    )
                    if !entityBeliefs.isEmpty {
                        let beliefTokens = entityBeliefs.map { belief in
                            let bShort = mapping.beliefRealToShort[belief.id] ?? belief.id
                            let tag = belief.knowsSecret ? "已知情" : "盲区/误认"
                            return "\(bShort)[\(belief.topic)]=\(belief.believedTruth)（\(tag)）"
                        }
                        lines.append("  当前认知：" + beliefTokens.joined(separator: "；"))
                    }
                }
            }
        }
        if !sortedThreads.isEmpty {
            lines.append("【当前未决伏笔（优先填写短编号 T1/T2…）】")
            for thread in sortedThreads {
                let shortID = mapping.threadRealToShort[thread.id] ?? thread.id
                var detailParts: [String] = []
                let cue = thread.activationCue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cue.isEmpty {
                    detailParts.append("触发线索：\(cue)")
                }
                if let quoteRaw = thread.evidenceAnchors.last?.quote.trimmingCharacters(in: .whitespacesAndNewlines),
                   !quoteRaw.isEmpty {
                    let clipped = quoteRaw.count > 40 ? String(quoteRaw.prefix(40)) + "…" : quoteRaw
                    detailParts.append("埋设依据：\(clipped)")
                }
                let suffix = detailParts.isEmpty ? "" : "（" + detailParts.joined(separator: "；") + "）"
                lines.append("- \(shortID) [\(thread.state.rawValue)/\(thread.recurrence.rawValue)]: \(thread.goal)\(suffix)")
            }
        }
        if !prioritizedEvents.isEmpty {
            lines.append("【进行中关键事件（延续或完结时优先填写短编号 EV1/EV2…）】")
            for event in prioritizedEvents {
                let shortID = mapping.eventRealToShort[event.id] ?? event.id
                let arcPart = event.arcTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? ""
                    : " [\(event.arcTitle)]"
                let scenePart = event.scene.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? ""
                    : "（\(event.scene)）"
                let progressRaw = !event.development.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? event.development
                    : event.cause
                let cleanProgress = progressRaw
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: "；")
                let clippedProgress = cleanProgress.count > 40
                    ? String(cleanProgress.prefix(40)) + "…"
                    : cleanProgress
                let progressSuffix = clippedProgress.isEmpty ? "" : "｜已有进展：\(clippedProgress)"
                lines.append("- \(shortID)\(arcPart)\(scenePart): \(event.title)\(progressSuffix)")
            }
        }
        let cleanLeading = leadingContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanLeading.isEmpty {
            lines.append("【前情参考（只读，仅用于确认人称指代与承接上文，禁止重复抽取其中的旧事实或旧事件）】")
            lines.append(cleanLeading)
            lines.append("【本段新增正文（仅从此处抽取变更）】")
            lines.append(excerpt)
        } else {
            lines.append("【本段新增正文】")
            lines.append(excerpt)
        }

        return (
            messages: [
                .system(systemPrompt),
                .user(lines.joined(separator: "\n")),
            ],
            mapping: mapping
        )
    }

    /// 阶段 2（剧情事件、角色认知与伏笔）：基于已定型的实体列表抽取剧情推进、信息差与伏笔状态变更。
    static func buildPlotExtractionPayload(
        excerpt: String,
        leadingContext: String = "",
        knownEntities: [EntityPage],
        existingBeliefsByCharacter: [String: [EpistemicBelief]] = [:],
        activeThreads: [ProspectiveThread],
        activeEvents: [EpisodicEvent] = []
    ) -> (messages: [LLMMessage], mapping: NarrativeEntityResolver.ExtractionIDMapping) {
        let scanContext = leadingContext.isEmpty ? excerpt : (leadingContext + "\n" + excerpt)
        let prioritizedEntities = prioritizeKnownEntities(knownEntities, in: scanContext, limit: 20)
        let sortedThreads = activeThreads.sorted { $0.id < $1.id }
        let entityNamesByID = Dictionary(uniqueKeysWithValues: knownEntities.map { ($0.id, $0.name) })
        let boundedEvents = prioritizeActiveEvents(
            activeEvents,
            in: scanContext,
            entityNamesByID: entityNamesByID,
            limit: 12
        )
        let relevantBeliefs = collectRelevantBeliefs(
            for: prioritizedEntities,
            existingBeliefsByCharacter: existingBeliefsByCharacter,
            perCharacterLimit: 4
        )
        let mapping = NarrativeEntityResolver.ExtractionIDMapping.build(
            entities: prioritizedEntities,
            events: boundedEvents,
            threads: sortedThreads,
            beliefs: relevantBeliefs
        )

        let systemPrompt = """
        从新增小说正文中抽取已发生的剧情事件、角色认知变化与伏笔状态变更，返回一个严格 JSON 对象。
        给定已定型的实体列表（短编号 E1/E2…）、角色当前认知（B1/B2…）、进行中关键事件（EV1/EV2…）、未决伏笔（T1/T2…）与一段刚刚落盘的小说正文，仅抽取「本段新增正文」中明确发生的变更：
        {"events":[{"id":"","title":"","arc":"","scene":"","participants":[""],"cause":"","development":"","outcome":"","status":"ongoing|resolved","quote":""}],"beliefs":[{"belief_id":"","character_id":"","topic":"","believed_truth":"","knows_secret":false,"quote":""}],"negated_belief_ids":[""],"threads":[{"thread_id":"","action":"plant|ready|enacted|satisfied|invalidated|update","goal":"","activation_cue":"","recurrence":"once|recurring","related_entity_ids":[""],"quote":""}],"scene_card":""}
        硬性约束：
        1. 严禁输出 todo、next_steps、未来创作建议，也不需要重建实体档案或零散属性。
        2. 涉及已知实体、认知、事件、伏笔时，必须填写对应短编号（如 `"E1"`、`"B1"`、`"EV1"`、`"T1"`）。
        3. events：以有剧情意义的场景事件为单位，把 `cause`、`development`、`outcome` 写成连贯叙述段落，避免逐句罗列流水账；延续进行中事件时复用 `"EV1"` 等短编号，只补充本段新增的发展或结局；仅在事件因果确实收束完结时将 `status` 设为 `"resolved"`。
        4. beliefs：严格区分客观事实与角色认知，仅在正文明确写出角色亲眼目睹、听闻、阅读、欺瞒、误判、知情转变或明确不知情且能附上原文短引用 `quote` 时记录；不要把“原文未提及某人”臆断为“不知情”。若本段更新了下方已有认知（如 `B1` 从不知情转为已知真相），必须填写 `belief_id: "B1"` 原位覆盖，不得改换主题重复新建；若某条旧认知已公开成为常识或失效，将 `"B1"` 填入 `negated_belief_ids`。
        5. threads：区分计划与已兑现动作；仅当一次性伏笔（once）在本段正文真正彻底兑现时设为 `"satisfied"`，有新推进则用 `"ready"` / `"enacted"` / `"update"`。
        6. 每条事件与认知尽量附上正文逐字短引用 `quote`；若某类无变更则返回空数组 `[]`。
        """

        var lines: [String] = []
        if !prioritizedEntities.isEmpty {
            lines.append("【已定型实体与当前认知（填写短编号 E1/B1…）】")
            for entity in prioritizedEntities {
                let shortID = mapping.entityRealToShort[entity.id] ?? entity.id
                let aliasText = entity.aliases.isEmpty
                    ? ""
                    : "（别名：" + entity.aliases.joined(separator: "、") + "）"
                let anchorSource = !entity.identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? entity.identity
                    : entity.summary
                let cleanAnchor = anchorSource
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: "；")
                let clippedAnchor = cleanAnchor.count > 36
                    ? String(cleanAnchor.prefix(36)) + "…"
                    : cleanAnchor
                let anchorSuffix = clippedAnchor.isEmpty ? "" : "：\(clippedAnchor)"
                lines.append("- \(shortID) | \(entity.name)\(aliasText) [\(entity.kind.rawValue)]\(anchorSuffix)")

                if entity.kind == .character {
                    let entityBeliefs = sortedActiveBeliefs(
                        existingBeliefsByCharacter[entity.id] ?? [],
                        limit: 4
                    )
                    if !entityBeliefs.isEmpty {
                        let beliefTokens = entityBeliefs.map { belief in
                            let bShort = mapping.beliefRealToShort[belief.id] ?? belief.id
                            let tag = belief.knowsSecret ? "已知情" : "盲区/误认"
                            return "\(bShort)[\(belief.topic)]=\(belief.believedTruth)（\(tag)）"
                        }
                        lines.append("  当前认知：" + beliefTokens.joined(separator: "；"))
                    }
                }
            }
        }
        if !boundedEvents.isEmpty {
            lines.append("【进行中关键事件（延续或收束时填写短编号 EV1/EV2…）】")
            for event in boundedEvents {
                let shortID = mapping.eventRealToShort[event.id] ?? event.id
                var header = "- \(shortID)"
                let cleanArc = event.arcTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanArc.isEmpty { header += " [\(cleanArc)]" }
                let cleanScene = event.scene.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanScene.isEmpty { header += "（\(cleanScene)）" }
                header += ": \(event.title)"
                var details: [String] = []
                let participants = event.participantEntityIDs.compactMap { entityNamesByID[$0] }
                if !participants.isEmpty {
                    details.append("参与：" + participants.joined(separator: "、"))
                }
                let cleanCause = event.cause.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanCause.isEmpty {
                    let clipped = cleanCause.count > 48 ? String(cleanCause.prefix(48)) + "…" : cleanCause
                    details.append("起因：\(clipped)")
                }
                let cleanDev = event.development.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanDev.isEmpty {
                    let clipped = cleanDev.count > 64 ? String(cleanDev.prefix(64)) + "…" : cleanDev
                    details.append("经过：\(clipped)")
                }
                lines.append(details.isEmpty ? header : header + "｜" + details.joined(separator: "｜"))
            }
        }
        if !sortedThreads.isEmpty {
            lines.append("【当前未决伏笔（填写短编号 T1/T2…）】")
            for thread in sortedThreads {
                let shortID = mapping.threadRealToShort[thread.id] ?? thread.id
                var detailParts: [String] = []
                let cue = thread.activationCue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cue.isEmpty {
                    detailParts.append("触发线索：\(cue)")
                }
                if let quoteRaw = thread.evidenceAnchors.last?.quote.trimmingCharacters(in: .whitespacesAndNewlines),
                   !quoteRaw.isEmpty {
                    let clipped = quoteRaw.count > 40 ? String(quoteRaw.prefix(40)) + "…" : quoteRaw
                    detailParts.append("埋设依据：\(clipped)")
                }
                let suffix = detailParts.isEmpty ? "" : "（" + detailParts.joined(separator: "；") + "）"
                lines.append("- \(shortID) [\(thread.state.rawValue)/\(thread.recurrence.rawValue)]: \(thread.goal)\(suffix)")
            }
        }

        let cleanLeading = leadingContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanLeading.isEmpty {
            lines.append("【前情参考（只读，仅用于确认人称指代与承接上文，禁止重复抽取旧事件）】")
            lines.append(cleanLeading)
            lines.append("【本段新增正文（仅从此处抽取剧情与认知变化）】")
            lines.append(excerpt)
        } else {
            lines.append("【本段新增正文】")
            lines.append(excerpt)
        }

        return (
            messages: [
                .system(systemPrompt),
                .user(lines.joined(separator: "\n")),
            ],
            mapping: mapping
        )
    }

    static func parsePlotDelta(
        from raw: String,
        excerpt: String,
        nodeID: String,
        pageIndex: Int = 0,
        baseUTF16Offset: Int = 0,
        knownEntities: [EntityPage] = [],
        existingBeliefsByCharacter: [String: [EpistemicBelief]] = [:],
        activeEvents: [EpisodicEvent] = [],
        idMapping: NarrativeEntityResolver.ExtractionIDMapping? = nil,
        now: Date = Date()
    ) throws -> NarrativeDeltaExtractionResult {
        guard let jsonString = NarrativeJSONScanner.extractFirstJSONObject(from: raw) else {
            throw NarrativeDeltaParseError.noJSON
        }
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw NarrativeDeltaParseError.invalidStructure("无法解析为剧情 JSON 字典")
        }

        var droppedSpeculativeCount = 0
        for key in speculativeTopKeys {
            if let list = object[key] as? [Any] {
                droppedSpeculativeCount += list.count
            } else if object[key] != nil {
                droppedSpeculativeCount += 1
            }
        }

        let allowedPlotKeys: Set<String> = [
            "events", "episodic_events", "episodicEvents",
            "beliefs", "epistemic_beliefs",
            "negated_belief_ids", "negatedBeliefIDs", "retracted_belief_ids",
            "threads", "thread_events",
            "scene_card", "sceneCard",
        ]
        if !object.keys.contains(where: { allowedPlotKeys.contains($0) }) && droppedSpeculativeCount == 0 {
            throw NarrativeDeltaParseError.invalidStructure("缺少 events / beliefs / threads / scene_card 字段")
        }

        let entityLookup = NarrativeEntityResolver.EntityLookupIndex(pages: knownEntities)
        let shouldResolveEntities = !knownEntities.isEmpty || !(idMapping?.isEmpty ?? true)

        var epistemicBeliefs = parseBeliefsArray(
            from: object,
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            entityLookup: entityLookup,
            existingBeliefsByCharacter: existingBeliefsByCharacter,
            idMapping: idMapping,
            newEntityRefs: [:],
            shouldResolveEntities: shouldResolveEntities,
            now: now,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )
        epistemicBeliefs.append(
            contentsOf: parseNegatedBeliefs(
                from: object,
                nodeID: nodeID,
                existingBeliefsByCharacter: existingBeliefsByCharacter,
                idMapping: idMapping,
                now: now
            )
        )
        let threadEvents = parseThreadsArray(
            from: object,
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            entityLookup: entityLookup,
            idMapping: idMapping,
            newEntityRefs: [:],
            shouldResolveEntities: shouldResolveEntities,
            now: now,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )
        let episodicEvents = parseEpisodicEvents(
            from: object,
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            entityLookup: entityLookup,
            idMapping: idMapping,
            newEntityRefs: [:],
            activeEvents: activeEvents,
            now: now,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )

        let sceneCard = NarrativeJSONScanner.firstNonEmptyString(object, keys: ["scene_card", "sceneCard"])
        let patch: NarrativePyramidPatch? = sceneCard.isEmpty
            ? nil
            : NarrativePyramidPatch(addedRecentSceneCards: [sceneCard])

        let delta = PlotNodeDelta(
            epistemicBeliefs: epistemicBeliefs,
            threadEvents: threadEvents,
            episodicEvents: episodicEvents,
            pyramidPatch: patch
        )
        return NarrativeDeltaExtractionResult(
            delta: delta,
            droppedSpeculativeCount: droppedSpeculativeCount,
            ungroundedFactCount: 0,
            sceneTransition: nil
        )
    }

    static func parseDelta(
        from raw: String,
        excerpt: String,
        nodeID: String,
        pageIndex: Int = 0,
        baseUTF16Offset: Int = 0,
        knownEntities: [EntityPage] = [],
        existingFactsByEntity: [String: [WorldFactEvent]] = [:],
        existingBeliefsByCharacter: [String: [EpistemicBelief]] = [:],
        activeEvents: [EpisodicEvent] = [],
        idMapping: NarrativeEntityResolver.ExtractionIDMapping? = nil,
        now: Date = Date()
    ) throws -> NarrativeDeltaExtractionResult {
        guard let jsonString = NarrativeJSONScanner.extractFirstJSONObject(from: raw) else {
            throw NarrativeDeltaParseError.noJSON
        }
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw NarrativeDeltaParseError.invalidStructure("无法解析为 JSON 字典")
        }

        var droppedSpeculativeCount = 0
        for key in speculativeTopKeys {
            if let list = object[key] as? [Any] {
                droppedSpeculativeCount += list.count
            } else if object[key] != nil {
                droppedSpeculativeCount += 1
            }
        }

        let allowedTopKeys: Set<String> = [
            "new_entities", "newEntities",
            "facts", "fact_events",
            "negated_fact_ids", "negatedFactIDs", "retracted_fact_ids",
            "beliefs", "epistemic_beliefs",
            "negated_belief_ids", "negatedBeliefIDs", "retracted_belief_ids",
            "threads", "thread_events",
            "events", "episodic_events", "episodicEvents",
            "scene_card", "sceneCard",
            "scene_transition", "sceneTransition",
        ]
        if !object.keys.contains(where: { allowedTopKeys.contains($0) }) && droppedSpeculativeCount == 0 {
            throw NarrativeDeltaParseError.invalidStructure("缺少 facts / beliefs / threads / scene_card 字段")
        }

        let entityExtraction = parseNewEntities(
            from: object,
            excerpt: excerpt,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            knownEntities: knownEntities,
            idMapping: idMapping,
            now: now
        )
        let newEntityPages = entityExtraction.upserts
        let newEntityRefs = entityExtraction.newEntityRefs
        droppedSpeculativeCount += entityExtraction.droppedCount

        var mergedEntityCatalog = Dictionary(uniqueKeysWithValues: knownEntities.map { ($0.id, $0) })
        for upsert in newEntityPages {
            mergedEntityCatalog[upsert.id] = upsert
        }
        let allEntities = Array(mergedEntityCatalog.values)
        let entityLookup = NarrativeEntityResolver.EntityLookupIndex(pages: allEntities)
        let shouldResolveEntities = !knownEntities.isEmpty
            || !newEntityPages.isEmpty
            || !(idMapping?.isEmpty ?? true)

        var ungroundedCount = 0
        var factEvents = parseFactsArray(
            from: object,
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            entityLookup: entityLookup,
            idMapping: idMapping,
            newEntityRefs: newEntityRefs,
            shouldResolveEntities: shouldResolveEntities,
            now: now,
            ungroundedCount: &ungroundedCount
        )
        let negatedFacts = NarrativeEntityExtractor.parseNegatedFacts(
            from: object,
            nodeID: nodeID,
            existingFactsByEntity: existingFactsByEntity,
            idMapping: idMapping,
            now: now
        )
        factEvents.append(contentsOf: negatedFacts)
        var epistemicBeliefs = parseBeliefsArray(
            from: object,
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            entityLookup: entityLookup,
            existingBeliefsByCharacter: existingBeliefsByCharacter,
            idMapping: idMapping,
            newEntityRefs: newEntityRefs,
            shouldResolveEntities: shouldResolveEntities,
            now: now,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )
        epistemicBeliefs.append(
            contentsOf: parseNegatedBeliefs(
                from: object,
                nodeID: nodeID,
                existingBeliefsByCharacter: existingBeliefsByCharacter,
                idMapping: idMapping,
                now: now
            )
        )
        let threadEvents = parseThreadsArray(
            from: object,
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            entityLookup: entityLookup,
            idMapping: idMapping,
            newEntityRefs: newEntityRefs,
            shouldResolveEntities: shouldResolveEntities,
            now: now,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )
        let episodicEvents = parseEpisodicEvents(
            from: object,
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            entityLookup: entityLookup,
            idMapping: idMapping,
            newEntityRefs: newEntityRefs,
            activeEvents: activeEvents,
            now: now,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )

        let sceneCard = NarrativeJSONScanner.firstNonEmptyString(object, keys: ["scene_card", "sceneCard"])
        let patch: NarrativePyramidPatch? = sceneCard.isEmpty
            ? nil
            : NarrativePyramidPatch(addedRecentSceneCards: [sceneCard])
        let transition = parseSceneTransition(from: object)
        let effectiveFacts = transition?.previousLayer == .subjectiveInsert ? [] : factEvents

        let delta = PlotNodeDelta(
            entityPageUpserts: newEntityPages,
            factEvents: effectiveFacts,
            epistemicBeliefs: epistemicBeliefs,
            threadEvents: threadEvents,
            episodicEvents: episodicEvents,
            pyramidPatch: patch
        )
        return NarrativeDeltaExtractionResult(
            delta: delta,
            droppedSpeculativeCount: droppedSpeculativeCount,
            ungroundedFactCount: ungroundedCount,
            sceneTransition: transition
        )
    }

}
