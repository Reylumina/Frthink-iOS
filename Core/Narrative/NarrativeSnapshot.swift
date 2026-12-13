import Foundation

/// 作者指令废止与可选替换操作。
struct DirectiveSupersede: Codable, Hashable {
    var targetID: String
    var replacement: AuthorDirective?

    init(targetID: String, replacement: AuthorDirective? = nil) {
        self.targetID = targetID
        self.replacement = replacement
    }
}

/// 前瞻伏笔状态迁移的单步事件。
struct ProspectiveThreadEvent: Identifiable, Codable, Hashable {
    enum Kind: String, Codable, Hashable {
        case plant
        case promoteReady
        case markEnacted
        case markSatisfied
        case invalidate
        case updateMetadata
    }

    var id: String
    var threadID: String
    var kind: Kind
    var goal: String?
    var activationCue: String?
    var recurrence: RecurrenceKind?
    var relatedEntityIDs: [String]?
    var intendedHorizonNodeOffset: Int?
    var evidenceAnchor: TextSpanAnchor?
    var authority: AuthorityRank
    var nodeID: String
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        threadID: String,
        kind: Kind,
        goal: String? = nil,
        activationCue: String? = nil,
        recurrence: RecurrenceKind? = nil,
        relatedEntityIDs: [String]? = nil,
        intendedHorizonNodeOffset: Int? = nil,
        evidenceAnchor: TextSpanAnchor? = nil,
        authority: AuthorityRank = .canonProseQuote,
        nodeID: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.threadID = threadID
        self.kind = kind
        self.goal = goal
        self.activationCue = activationCue
        self.recurrence = recurrence
        self.relatedEntityIDs = relatedEntityIDs
        self.intendedHorizonNodeOffset = intendedHorizonNodeOffset
        self.evidenceAnchor = evidenceAnchor
        self.authority = authority
        self.nodeID = nodeID
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        threadID = (try? c.decode(String.self, forKey: .threadID)) ?? ""
        kind = (try? c.decode(Kind.self, forKey: .kind)) ?? .updateMetadata
        goal = try? c.decodeIfPresent(String.self, forKey: .goal)
        activationCue = try? c.decodeIfPresent(String.self, forKey: .activationCue)
        recurrence = try? c.decodeIfPresent(RecurrenceKind.self, forKey: .recurrence)
        relatedEntityIDs = try? c.decodeIfPresent([String].self, forKey: .relatedEntityIDs)
        intendedHorizonNodeOffset = try? c.decodeIfPresent(Int.self, forKey: .intendedHorizonNodeOffset)
        evidenceAnchor = try? c.decodeIfPresent(TextSpanAnchor.self, forKey: .evidenceAnchor)
        authority = (try? c.decode(AuthorityRank.self, forKey: .authority)) ?? .canonProseQuote
        nodeID = (try? c.decode(String.self, forKey: .nodeID)) ?? "root"
        createdAt = (try? c.decode(Date.self, forKey: .createdAt)) ?? Date()
    }
}

/// 实体合并指令：将重复建档的 `sourceID` 原子并入 `targetID`，并随 `PlotNodeDelta` 进入事件溯源图谱以支持重放与撤销。
struct EntityMergeDirective: Codable, Hashable {
    var sourceID: String
    var targetID: String
    var canonicalName: String
    var extraAliases: [String]
    var mergedAt: Date

    init(
        sourceID: String,
        targetID: String,
        canonicalName: String = "",
        extraAliases: [String] = [],
        mergedAt: Date = Date()
    ) {
        self.sourceID = sourceID
        self.targetID = targetID
        self.canonicalName = canonicalName
        self.extraAliases = extraAliases
        self.mergedAt = mergedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sourceID = (try? c.decode(String.self, forKey: .sourceID)) ?? ""
        targetID = (try? c.decode(String.self, forKey: .targetID)) ?? ""
        canonicalName = (try? c.decode(String.self, forKey: .canonicalName)) ?? ""
        extraAliases = (try? c.decode([String].self, forKey: .extraAliases)) ?? []
        mergedAt = (try? c.decode(Date.self, forKey: .mergedAt)) ?? Date()
    }
}

/// 绑定在单个剧情节点上的增量变更载荷，交由确定性归约器统一结算覆写与冲突。
struct PlotNodeDelta: Codable, Hashable {
    var directiveAdds: [AuthorDirective]
    var directiveSupersedes: [DirectiveSupersede]
    var entityPageUpserts: [EntityPage]
    /// 整页替换实体档案（用于清理膨胀列表、忽略告警或作者手改），重放时覆盖同名字段而非追加并集。
    var entityPageReplacements: [EntityPage]
    /// 仅作者显式手动编辑实体页时置为 `true`；后台自动整理与抽取默认 `false`，严格保护 `isLocked` 档案。
    var allowLockedEntityOverwrite: Bool
    /// 重复实体合并指令：原子合并档案并迁移事实、认知、事件、伏笔与实体作用域规则。
    var entityMerges: [EntityMergeDirective]
    var factEvents: [WorldFactEvent]
    var epistemicBeliefs: [EpistemicBelief]
    var threadEvents: [ProspectiveThreadEvent]
    var episodicEvents: [EpisodicEvent]
    var removedEpisodicEventIDs: [String]
    var pyramidPatch: NarrativePyramidPatch?

    var isEmpty: Bool {
        directiveAdds.isEmpty
            && directiveSupersedes.isEmpty
            && entityPageUpserts.isEmpty
            && entityPageReplacements.isEmpty
            && entityMerges.isEmpty
            && factEvents.isEmpty
            && epistemicBeliefs.isEmpty
            && threadEvents.isEmpty
            && episodicEvents.isEmpty
            && removedEpisodicEventIDs.isEmpty
            && pyramidPatch == nil
    }

    init(
        directiveAdds: [AuthorDirective] = [],
        directiveSupersedes: [DirectiveSupersede] = [],
        entityPageUpserts: [EntityPage] = [],
        entityPageReplacements: [EntityPage] = [],
        allowLockedEntityOverwrite: Bool = false,
        entityMerges: [EntityMergeDirective] = [],
        factEvents: [WorldFactEvent] = [],
        epistemicBeliefs: [EpistemicBelief] = [],
        threadEvents: [ProspectiveThreadEvent] = [],
        episodicEvents: [EpisodicEvent] = [],
        removedEpisodicEventIDs: [String] = [],
        pyramidPatch: NarrativePyramidPatch? = nil
    ) {
        self.directiveAdds = directiveAdds
        self.directiveSupersedes = directiveSupersedes
        self.entityPageUpserts = entityPageUpserts
        self.entityPageReplacements = entityPageReplacements
        self.allowLockedEntityOverwrite = allowLockedEntityOverwrite
        self.entityMerges = entityMerges
        self.factEvents = factEvents
        self.epistemicBeliefs = epistemicBeliefs
        self.threadEvents = threadEvents
        self.episodicEvents = episodicEvents
        self.removedEpisodicEventIDs = removedEpisodicEventIDs
        self.pyramidPatch = pyramidPatch
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        directiveAdds = (try? c.decode([AuthorDirective].self, forKey: .directiveAdds)) ?? []
        directiveSupersedes = (try? c.decode([DirectiveSupersede].self, forKey: .directiveSupersedes)) ?? []
        entityPageUpserts = (try? c.decode([EntityPage].self, forKey: .entityPageUpserts)) ?? []
        entityPageReplacements = (try? c.decode([EntityPage].self, forKey: .entityPageReplacements)) ?? []
        allowLockedEntityOverwrite = (try? c.decode(Bool.self, forKey: .allowLockedEntityOverwrite)) ?? false
        entityMerges = (try? c.decode([EntityMergeDirective].self, forKey: .entityMerges)) ?? []
        factEvents = (try? c.decode([WorldFactEvent].self, forKey: .factEvents)) ?? []
        epistemicBeliefs = (try? c.decode([EpistemicBelief].self, forKey: .epistemicBeliefs)) ?? []
        threadEvents = (try? c.decode([ProspectiveThreadEvent].self, forKey: .threadEvents)) ?? []
        episodicEvents = (try? c.decode([EpisodicEvent].self, forKey: .episodicEvents)) ?? []
        removedEpisodicEventIDs = (try? c.decode([String].self, forKey: .removedEpisodicEventIDs)) ?? []
        pyramidPatch = try? c.decodeIfPresent(NarrativePyramidPatch.self, forKey: .pyramidPatch)
    }
}

/// 被确定性规则拦截的低权威覆写或重复伏笔触发告警，保留供作者确认。
struct StateConflictWarning: Identifiable, Codable, Hashable {
    var id: String
    var entityID: String
    var attribute: String
    var existingEventID: String
    var existingAuthority: AuthorityRank
    var existingValue: String
    var rejectedEventID: String
    var rejectedAuthority: AuthorityRank
    var rejectedValue: String
    var nodeID: String
    var message: String

    init(
        id: String = UUID().uuidString,
        entityID: String,
        attribute: String,
        existingEventID: String,
        existingAuthority: AuthorityRank,
        existingValue: String,
        rejectedEventID: String,
        rejectedAuthority: AuthorityRank,
        rejectedValue: String,
        nodeID: String,
        message: String
    ) {
        self.id = id
        self.entityID = entityID
        self.attribute = attribute
        self.existingEventID = existingEventID
        self.existingAuthority = existingAuthority
        self.existingValue = existingValue
        self.rejectedEventID = rejectedEventID
        self.rejectedAuthority = rejectedAuthority
        self.rejectedValue = rejectedValue
        self.nodeID = nodeID
        self.message = message
    }
}

/// 沿剧情图重放至指定节点后得到的确定性叙事状态快照。
struct NarrativeSnapshot: Codable, Hashable {
    var atNodeID: String
    var pathNodeIDs: [String]
    var directiveLedger: AuthorDirectiveLedger
    var entityPages: [String: EntityPage]
    var activeFacts: [String: WorldFactEvent]
    var factHistory: [WorldFactEvent]
    var epistemicBeliefs: [String: EpistemicBelief]
    var beliefHistory: [EpistemicBelief]
    var threads: [String: ProspectiveThread]
    var episodicEvents: [String: EpisodicEvent]
    var pyramid: NarrativePyramid
    var conflictWarnings: [StateConflictWarning]

    init(
        atNodeID: String,
        pathNodeIDs: [String] = [],
        directiveLedger: AuthorDirectiveLedger = AuthorDirectiveLedger(),
        entityPages: [String: EntityPage] = [:],
        activeFacts: [String: WorldFactEvent] = [:],
        factHistory: [WorldFactEvent] = [],
        epistemicBeliefs: [String: EpistemicBelief] = [:],
        beliefHistory: [EpistemicBelief] = [],
        threads: [String: ProspectiveThread] = [:],
        episodicEvents: [String: EpisodicEvent] = [:],
        pyramid: NarrativePyramid = NarrativePyramid(),
        conflictWarnings: [StateConflictWarning] = []
    ) {
        self.atNodeID = atNodeID
        self.pathNodeIDs = pathNodeIDs
        self.directiveLedger = directiveLedger
        self.entityPages = entityPages
        self.activeFacts = activeFacts
        self.factHistory = factHistory
        self.epistemicBeliefs = epistemicBeliefs
        self.beliefHistory = beliefHistory
        self.threads = threads
        self.episodicEvents = episodicEvents
        self.pyramid = pyramid
        self.conflictWarnings = conflictWarnings
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        atNodeID = (try? c.decode(String.self, forKey: .atNodeID)) ?? "root"
        pathNodeIDs = (try? c.decode([String].self, forKey: .pathNodeIDs)) ?? []
        directiveLedger = (try? c.decode(AuthorDirectiveLedger.self, forKey: .directiveLedger)) ?? AuthorDirectiveLedger()
        entityPages = (try? c.decode([String: EntityPage].self, forKey: .entityPages)) ?? [:]
        activeFacts = (try? c.decode([String: WorldFactEvent].self, forKey: .activeFacts)) ?? [:]
        factHistory = (try? c.decode([WorldFactEvent].self, forKey: .factHistory)) ?? []
        epistemicBeliefs = (try? c.decode([String: EpistemicBelief].self, forKey: .epistemicBeliefs)) ?? [:]
        beliefHistory = (try? c.decode([EpistemicBelief].self, forKey: .beliefHistory)) ?? []
        threads = (try? c.decode([String: ProspectiveThread].self, forKey: .threads)) ?? [:]
        episodicEvents = (try? c.decode([String: EpisodicEvent].self, forKey: .episodicEvents)) ?? [:]
        pyramid = (try? c.decode(NarrativePyramid.self, forKey: .pyramid)) ?? NarrativePyramid()
        conflictWarnings = (try? c.decode([StateConflictWarning].self, forKey: .conflictWarnings)) ?? []
    }

    func facts(for entityID: String) -> [WorldFactEvent] {
        activeFacts.values
            .filter { $0.entityID == entityID && !$0.isRetracted }
            .sorted { lhs, rhs in
                if lhs.attribute != rhs.attribute { return lhs.attribute < rhs.attribute }
                return lhs.id < rhs.id
            }
    }

    func beliefs(for characterID: String) -> [EpistemicBelief] {
        epistemicBeliefs.values
            .filter { $0.characterID == characterID && !$0.isRetracted }
            .sorted { lhs, rhs in
                if lhs.topic != rhs.topic { return lhs.topic < rhs.topic }
                return lhs.id < rhs.id
            }
    }

    func sortedEpisodicEvents() -> [EpisodicEvent] {
        episodicEvents.values.sorted { lhs, rhs in
            if lhs.status != rhs.status {
                return lhs.status == .ongoing
            }
            let lhsOffset = lhs.firstSeenUTF16Offset ?? lhs.quoteAnchor?.utf16Start
            let rhsOffset = rhs.firstSeenUTF16Offset ?? rhs.quoteAnchor?.utf16Start
            if let l = lhsOffset, let r = rhsOffset, l != r {
                return l > r
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.id < rhs.id
        }
    }

    func events(for entityID: String) -> [EpisodicEvent] {
        sortedEpisodicEvents().filter { $0.participantEntityIDs.contains(entityID) }
    }

    /// 收集所有启用实体的专名词典（姓名、别名、触发词），供 BM25F 索引缓存与查询共享。
    func domainTerms() -> Set<String> {
        var terms = Set<String>()
        for page in entityPages.values where page.enabled {
            let candidates = [page.name] + page.aliases + page.triggerKeywords
            for raw in candidates {
                let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.count >= 2 { terms.insert(clean) }
            }
        }
        return terms
    }

    /// 生成轻量顶层目录索引，供模型按需下沉查阅实体独立页：
    /// 单行简介限长防膨胀，近期活跃实体优先，并为未决伏笔预留独立名额避免被实体挤出目录。
    func bookIndexLines(maxLines: Int = 200) -> [String] {
        guard maxLines > 0 else { return [] }
        var lines: [String] = []

        let enabledEntities = entityPages.values
            .filter(\.enabled)
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                return lhs.id < rhs.id
            }

        let activeThreads = threads.values
            .filter { !$0.state.isTerminal }
            .sorted { lhs, rhs in
                if (lhs.state == .ready) != (rhs.state == .ready) { return lhs.state == .ready }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }

        let reservedForThreads = activeThreads.isEmpty ? 0 : min(activeThreads.count, max(1, maxLines / 5))
        let entityLimit = max(0, maxLines - reservedForThreads)

        for page in enabledEntities.prefix(entityLimit) {
            let aliasSuffix = page.aliases.isEmpty ? "" : "（别名：\(page.aliases.joined(separator: "、"))）"
            let rawBrief = !page.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? page.summary
                : page.identity
            let clippedBrief = compactDirectoryBrief(rawBrief, maxLength: NarrativeConfig.EntityFieldLimit.directoryBrief)
            if clippedBrief.isEmpty {
                lines.append("- [实体:\(page.kind.rawValue)/\(page.id)] \(page.name)\(aliasSuffix)")
            } else {
                lines.append("- [实体:\(page.kind.rawValue)/\(page.id)] \(page.name)\(aliasSuffix)：\(clippedBrief)")
            }
        }

        let remainingCapacity = max(0, maxLines - lines.count)
        for thread in activeThreads.prefix(remainingCapacity) {
            let clippedGoal = compactDirectoryBrief(thread.goal, maxLength: NarrativeConfig.EntityFieldLimit.threadGoalBrief)
            lines.append("- [伏笔:\(thread.state.rawValue)/\(thread.id)] \(clippedGoal)")
        }

        return Array(lines.prefix(maxLines))
    }

    private func compactDirectoryBrief(_ raw: String, maxLength: Int) -> String {
        let collapsed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maxLength, maxLength > 0 else { return collapsed }
        return String(collapsed.prefix(maxLength)) + "…"
    }
}
