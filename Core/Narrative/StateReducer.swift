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

/// 绑定在单个剧情节点上的增量变更载荷，交由确定性归约器统一结算覆写与冲突。
struct PlotNodeDelta: Codable, Hashable {
    var directiveAdds: [AuthorDirective]
    var directiveSupersedes: [DirectiveSupersede]
    var entityPageUpserts: [EntityPage]
    /// 整页替换实体档案（用于清理膨胀列表或忽略已审校告警），重放时覆盖同名字段而非追加并集。
    var entityPageReplacements: [EntityPage]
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
            let cleanName = page.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanName.count >= 2 { terms.insert(cleanName) }
            for alias in page.aliases {
                let clean = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.count >= 2 { terms.insert(clean) }
            }
            for kw in page.triggerKeywords {
                let clean = kw.trimmingCharacters(in: .whitespacesAndNewlines)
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
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                if lhs.kind.rawValue != rhs.kind.rawValue {
                    return lhs.kind.rawValue < rhs.kind.rawValue
                }
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                return lhs.id < rhs.id
            }

        let activeThreads = threads.values
            .filter { !$0.state.isTerminal }
            .sorted { lhs, rhs in
                if (lhs.state == .ready) != (rhs.state == .ready) {
                    return lhs.state == .ready
                }
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.id < rhs.id
            }

        let reservedForThreads = activeThreads.isEmpty
            ? 0
            : min(activeThreads.count, max(1, maxLines / 5))
        let entityLimit = max(0, maxLines - reservedForThreads)

        for page in enabledEntities.prefix(entityLimit) {
            let aliasSuffix = page.aliases.isEmpty
                ? ""
                : "（别名：\(page.aliases.joined(separator: "、"))）"
            let rawBrief = !page.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? page.summary
                : page.identity
            let clippedBrief = compactDirectoryBrief(rawBrief, maxLength: 36)
            if clippedBrief.isEmpty {
                lines.append("- [实体:\(page.kind.rawValue)/\(page.id)] \(page.name)\(aliasSuffix)")
            } else {
                lines.append("- [实体:\(page.kind.rawValue)/\(page.id)] \(page.name)\(aliasSuffix)：\(clippedBrief)")
            }
        }

        let remainingCapacity = max(0, maxLines - lines.count)
        for thread in activeThreads.prefix(remainingCapacity) {
            let clippedGoal = compactDirectoryBrief(thread.goal, maxLength: 60)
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

/// 确定性状态归约器：统一仲裁权威等级覆写、分离客观事实与角色认知，并推进伏笔状态机。
enum StateReducer {
    static func emptyState(rootNodeID: String) -> NarrativeSnapshot {
        NarrativeSnapshot(atNodeID: rootNodeID, pathNodeIDs: [])
    }

    static func apply(
        delta: PlotNodeDelta,
        nodeID: String,
        to state: inout NarrativeSnapshot
    ) {
        applyDirectives(delta: delta, nodeID: nodeID, to: &state)
        var affectedEntityIDs = mergeEntityPages(delta.entityPageUpserts, into: &state)
        affectedEntityIDs.formUnion(replaceEntityPages(delta.entityPageReplacements, into: &state))
        applyFactEvents(
            delta.factEvents,
            nodeID: nodeID,
            affectedEntityIDs: &affectedEntityIDs,
            to: &state
        )
        recomputeCurrentFactIDs(for: affectedEntityIDs, in: &state)
        applyEpistemicBeliefs(delta.epistemicBeliefs, nodeID: nodeID, to: &state)
        applyThreadEvents(delta.threadEvents, to: &state)
        applyEpisodicEvents(
            delta.episodicEvents,
            removedIDs: delta.removedEpisodicEventIDs,
            nodeID: nodeID,
            to: &state
        )
        if let patch = delta.pyramidPatch {
            applyPyramidPatch(patch, to: &state.pyramid)
        }
        state.atNodeID = nodeID
        state.pathNodeIDs.append(nodeID)
    }

    private static func applyDirectives(
        delta: PlotNodeDelta,
        nodeID: String,
        to state: inout NarrativeSnapshot
    ) {
        for directive in delta.directiveAdds {
            let trimmed = directive.verbatimRule.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if directive.status == .active {
                state.directiveLedger.appendVerbatim(
                    trimmed,
                    scope: directive.scope,
                    sourceNodeID: directive.sourceNodeID ?? nodeID,
                    id: directive.id,
                    now: directive.createdAt
                )
            } else if !state.directiveLedger.directives.contains(where: { $0.id == directive.id }) {
                var clean = directive
                clean.verbatimRule = trimmed
                state.directiveLedger.directives.append(clean)
            }
        }

        for item in delta.directiveSupersedes {
            _ = state.directiveLedger.supersede(
                id: item.targetID,
                replacement: item.replacement
            )
        }
    }

    private static func mergeEntityPages(
        _ upserts: [EntityPage],
        into state: inout NarrativeSnapshot
    ) -> Set<String> {
        var affected = Set<String>()
        for incoming in upserts where !incoming.id.isEmpty {
            affected.insert(incoming.id)
            guard var existing = state.entityPages[incoming.id] else {
                state.entityPages[incoming.id] = incoming
                continue
            }
            // 已人工锁定的档案跳过自动增量覆写，保留作者手改的基础设定字段。
            if existing.isLocked {
                continue
            }
            if !incoming.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.name = incoming.name
            }
            existing.kind = incoming.kind
            existing.aliases = deduplicatedStrings(existing.aliases + incoming.aliases)
            existing.triggerKeywords = deduplicatedStrings(
                existing.triggerKeywords + incoming.triggerKeywords
            )
            if existing.kind == .lore, incoming.activationMode == .always {
                existing.activationMode = .always
            } else if existing.kind != .lore {
                existing.activationMode = .mentioned
            }
            if !incoming.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.summary = incoming.summary
            }
            if !incoming.identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.identity = incoming.identity
            }
            if existing.kind == .character,
               !incoming.voiceProfile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.voiceProfile = incoming.voiceProfile
            }
            existing.hardBoundaries = deduplicatedStrings(
                existing.hardBoundaries + incoming.hardBoundaries
            )
            existing.conflictWarnings = deduplicatedStrings(
                existing.conflictWarnings + incoming.conflictWarnings
            )
            existing.enabled = incoming.enabled
            if incoming.updatedAt > existing.updatedAt {
                existing.updatedAt = incoming.updatedAt
            }
            state.entityPages[incoming.id] = existing
        }
        return affected
    }

    private static func replaceEntityPages(
        _ replacements: [EntityPage],
        into state: inout NarrativeSnapshot
    ) -> Set<String> {
        var affected = Set<String>()
        for incoming in replacements where !incoming.id.isEmpty {
            var clean = incoming
            clean.aliases = deduplicatedStrings(incoming.aliases)
            clean.triggerKeywords = deduplicatedStrings(incoming.triggerKeywords)
            if clean.kind != .lore {
                clean.activationMode = .mentioned
            }
            if clean.kind != .character {
                clean.voiceProfile = ""
            }
            clean.hardBoundaries = deduplicatedStrings(incoming.hardBoundaries)
            clean.conflictWarnings = deduplicatedStrings(incoming.conflictWarnings)
            state.entityPages[clean.id] = clean
            affected.insert(clean.id)
        }
        return affected
    }

    private static func applyFactEvents(
        _ events: [WorldFactEvent],
        nodeID: String,
        affectedEntityIDs: inout Set<String>,
        to state: inout NarrativeSnapshot
    ) {
        for rawEvent in events where !rawEvent.entityID.isEmpty && !rawEvent.attribute.isEmpty {
            guard state.entityPages[rawEvent.entityID] != nil else { continue }
            var event = rawEvent
            if event.isRetracted {
                if state.activeFacts[event.slotKey] == nil,
                   let canonicalAttr = WorldFactEvent.canonicalAttribute(
                       event.attribute,
                       entityKind: state.entityPages[event.entityID]?.kind
                   ),
                   state.activeFacts["\(event.entityID)\u{1F}\(canonicalAttr)"] != nil {
                    event.attribute = canonicalAttr
                }
            } else {
                let canonicalAttr = WorldFactEvent.canonicalAttribute(
                    event.attribute,
                    entityKind: state.entityPages[event.entityID]?.kind
                )
                if let canonicalAttr {
                    event.attribute = canonicalAttr
                } else if event.authority < .authorDirective {
                    continue
                }
            }
            state.factHistory.append(event)
            affectedEntityIDs.insert(event.entityID)

            if let current = state.activeFacts[event.slotKey], event.authority < current.authority {
                if event.isRetracted || event.value != current.value {
                    let attempted = event.isRetracted ? "<撤回>" : event.value
                    let warning = StateConflictWarning(
                        entityID: event.entityID,
                        attribute: event.attribute,
                        existingEventID: current.id,
                        existingAuthority: current.authority,
                        existingValue: current.value,
                        rejectedEventID: event.id,
                        rejectedAuthority: event.authority,
                        rejectedValue: attempted,
                        nodeID: nodeID,
                        message: "「\(event.attribute)」保留高权威设定「\(current.value)」，已拦截低权威变更为「\(attempted)」"
                    )
                    recordWarning(warning, entityID: event.entityID, in: &state)
                }
                continue
            }

            let previousID = state.activeFacts[event.slotKey]?.id
            if event.isRetracted {
                state.activeFacts.removeValue(forKey: event.slotKey)
            } else {
                var accepted = event
                if accepted.supersedesEventID == nil {
                    accepted.supersedesEventID = previousID
                }
                state.activeFacts[event.slotKey] = accepted
            }
        }
    }

    private static func recomputeCurrentFactIDs(
        for entityIDs: Set<String>,
        in state: inout NarrativeSnapshot
    ) {
        for entityID in entityIDs {
            guard var page = state.entityPages[entityID] else { continue }
            page.currentFactIDs = state.facts(for: entityID).map(\.id)
            state.entityPages[entityID] = page
        }
    }

    private static func applyEpistemicBeliefs(
        _ beliefs: [EpistemicBelief],
        nodeID: String,
        to state: inout NarrativeSnapshot
    ) {
        for belief in beliefs where !belief.characterID.isEmpty && !belief.topic.isEmpty {
            guard state.entityPages[belief.characterID] != nil else { continue }
            state.beliefHistory.append(belief)

            // 若显式指向被覆盖的旧认知 ID，仅限同一角色内按 ID 定位原槽位，防止跨角色误删或换措辞残留双份。
            let supersededEntry: (key: String, value: EpistemicBelief)?
            if let targetID = belief.supersedesBeliefID, !targetID.isEmpty {
                supersededEntry = state.epistemicBeliefs.first {
                    $0.value.characterID == belief.characterID && $0.value.id == targetID
                }
            } else {
                supersededEntry = nil
            }
            let targetSlotCurrent = state.epistemicBeliefs[belief.slotKey]
            let candidates = [supersededEntry?.value, targetSlotCurrent].compactMap { $0 }
            let current = candidates.max { lhs, rhs in
                if lhs.authority != rhs.authority { return lhs.authority < rhs.authority }
                return lhs.updatedAt < rhs.updatedAt
            }

            if let current, belief.authority < current.authority {
                if belief.isRetracted
                    || belief.believedTruth != current.believedTruth
                    || belief.knowsSecret != current.knowsSecret {
                    let attempted = belief.isRetracted ? "<撤回>" : belief.believedTruth
                    let warning = StateConflictWarning(
                        entityID: belief.characterID,
                        attribute: "belief:\(belief.topic)",
                        existingEventID: current.id,
                        existingAuthority: current.authority,
                        existingValue: current.believedTruth,
                        rejectedEventID: belief.id,
                        rejectedAuthority: belief.authority,
                        rejectedValue: attempted,
                        nodeID: nodeID,
                        message: "角色认知「\(belief.topic)」保留高权威记录「\(current.believedTruth)」，已拦截低权威修改"
                    )
                    recordWarning(warning, entityID: belief.characterID, in: &state)
                }
                continue
            }

            if let oldKey = supersededEntry?.key, oldKey != belief.slotKey {
                state.epistemicBeliefs.removeValue(forKey: oldKey)
            }
            if belief.isRetracted {
                state.epistemicBeliefs.removeValue(forKey: supersededEntry?.key ?? belief.slotKey)
            } else {
                var accepted = belief
                if accepted.supersedesBeliefID == nil {
                    accepted.supersedesBeliefID = current?.id
                }
                state.epistemicBeliefs[accepted.slotKey] = accepted
            }
        }
    }

    private static func applyThreadEvents(
        _ events: [ProspectiveThreadEvent],
        to state: inout NarrativeSnapshot
    ) {
        for event in events where !event.threadID.isEmpty {
            switch event.kind {
            case .plant:
                guard var existing = state.threads[event.threadID] else {
                    let goalText = (event.goal?.isEmpty == false)
                        ? (event.goal ?? event.threadID)
                        : event.threadID
                    let created = ProspectiveThread(
                        id: event.threadID,
                        goal: goalText,
                        activationCue: event.activationCue ?? "",
                        recurrence: event.recurrence ?? .once,
                        relatedEntityIDs: deduplicatedStrings(event.relatedEntityIDs ?? []),
                        intendedHorizonNodeOffset: event.intendedHorizonNodeOffset,
                        evidenceAnchors: event.evidenceAnchor.map { [$0] } ?? [],
                        state: .pending,
                        authority: event.authority,
                        plantedAtNodeID: event.nodeID,
                        updatedAtNodeID: event.nodeID,
                        updatedAt: event.createdAt
                    )
                    state.threads[event.threadID] = created
                    continue
                }
                guard event.authority >= existing.authority else { continue }
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing

            case .promoteReady:
                guard var existing = state.threads[event.threadID] else { continue }
                if existing.state.isTerminal, event.authority < .authorDirective {
                    continue
                }
                // 一次性伏笔进入 enacted 后加锁，防止被低权威事件重复激活。
                if existing.state == .enacted,
                   existing.recurrence == .once,
                   event.authority < .authorDirective {
                    let warning = StateConflictWarning(
                        entityID: existing.relatedEntityIDs.first ?? existing.id,
                        attribute: "thread:\(existing.id)",
                        existingEventID: existing.id,
                        existingAuthority: existing.authority,
                        existingValue: existing.state.rawValue,
                        rejectedEventID: event.id,
                        rejectedAuthority: event.authority,
                        rejectedValue: ThreadLifecycle.ready.rawValue,
                        nodeID: event.nodeID,
                        message: "一次性伏笔「\(existing.goal)」已处于 enacted 锁定态，已阻止重复激活"
                    )
                    state.conflictWarnings.append(warning)
                    continue
                }
                guard event.authority >= existing.authority else { continue }
                existing.state = .ready
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing

            case .markEnacted:
                guard var existing = state.threads[event.threadID] else { continue }
                if existing.state.isTerminal, event.authority < .authorDirective {
                    continue
                }
                guard event.authority >= existing.authority else { continue }
                existing.state = .enacted
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing

            case .markSatisfied:
                guard var existing = state.threads[event.threadID] else { continue }
                guard event.authority >= existing.authority else { continue }
                existing.state = .satisfied
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing

            case .invalidate:
                guard var existing = state.threads[event.threadID] else { continue }
                guard event.authority >= existing.authority else { continue }
                existing.state = .invalidated
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing

            case .updateMetadata:
                guard var existing = state.threads[event.threadID] else { continue }
                guard event.authority >= existing.authority else { continue }
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing
            }
        }
    }

    private static func mergeThreadMetadata(
        from event: ProspectiveThreadEvent,
        into thread: inout ProspectiveThread
    ) {
        if let goal = event.goal, !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            thread.goal = goal
        }
        if let cue = event.activationCue, !cue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            thread.activationCue = cue
        }
        if let recurrence = event.recurrence {
            thread.recurrence = recurrence
        }
        if let related = event.relatedEntityIDs {
            thread.relatedEntityIDs = deduplicatedStrings(thread.relatedEntityIDs + related)
        }
        if let horizon = event.intendedHorizonNodeOffset {
            thread.intendedHorizonNodeOffset = horizon
        }
        if let anchor = event.evidenceAnchor, !thread.evidenceAnchors.contains(anchor) {
            thread.evidenceAnchors.append(anchor)
        }
        if event.authority > thread.authority {
            thread.authority = event.authority
        }
        thread.updatedAtNodeID = event.nodeID
        thread.updatedAt = event.createdAt
    }

    private static func applyEpisodicEvents(
        _ events: [EpisodicEvent],
        removedIDs: [String],
        nodeID: String,
        to state: inout NarrativeSnapshot
    ) {
        for removedID in removedIDs where !removedID.isEmpty {
            state.episodicEvents.removeValue(forKey: removedID)
        }

        for incoming in events {
            let trimmedTitle = incoming.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTitle.isEmpty else { continue }

            let resolvedNodeID = incoming.nodeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nodeID
                : incoming.nodeID
            let incomingParticipants = deduplicatedStrings(incoming.participantEntityIDs)

            let existingKey: String?
            if !incoming.id.isEmpty, state.episodicEvents[incoming.id] != nil {
                existingKey = incoming.id
            } else {
                existingKey = state.episodicEvents.first { _, candidate in
                    candidate.title
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .caseInsensitiveCompare(trimmedTitle) == .orderedSame
                }?.key
            }

            guard let targetKey = existingKey, var merged = state.episodicEvents[targetKey] else {
                let assignedID = incoming.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "evt_\(SummaryKey.sha256Hex(trimmedTitle).prefix(12))"
                    : incoming.id
                let created = EpisodicEvent(
                    id: assignedID,
                    title: trimmedTitle,
                    arcTitle: incoming.arcTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                    scene: incoming.scene.trimmingCharacters(in: .whitespacesAndNewlines),
                    participantEntityIDs: incomingParticipants,
                    cause: incoming.cause.trimmingCharacters(in: .whitespacesAndNewlines),
                    development: incoming.development.trimmingCharacters(in: .whitespacesAndNewlines),
                    outcome: incoming.outcome.trimmingCharacters(in: .whitespacesAndNewlines),
                    status: incoming.status,
                    authority: incoming.authority,
                    quoteAnchor: incoming.quoteAnchor,
                    nodeID: resolvedNodeID,
                    updatedAt: incoming.updatedAt
                )
                state.episodicEvents[assignedID] = created
                continue
            }

            merged.participantEntityIDs = deduplicatedStrings(merged.participantEntityIDs + incomingParticipants)
            if incoming.authority < merged.authority {
                if merged.arcTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    merged.arcTitle = incoming.arcTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if merged.scene.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    merged.scene = incoming.scene.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if merged.cause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    merged.cause = incoming.cause.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if merged.development.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    merged.development = incoming.development.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if merged.outcome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    merged.outcome = incoming.outcome.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if merged.quoteAnchor == nil {
                    merged.quoteAnchor = incoming.quoteAnchor
                }
                state.episodicEvents[targetKey] = merged
                continue
            }

            merged.title = trimmedTitle
            let cleanArc = incoming.arcTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanArc.isEmpty { merged.arcTitle = cleanArc }
            let cleanScene = incoming.scene.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanScene.isEmpty { merged.scene = cleanScene }
            let cleanCause = incoming.cause.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanCause.isEmpty {
                merged.cause = EntityResolver.appendUniqueSentences(
                    merged.cause,
                    cleanCause,
                    separator: ""
                )
            }
            let cleanDev = incoming.development.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanDev.isEmpty {
                merged.development = EntityResolver.appendUniqueSentences(
                    merged.development,
                    cleanDev,
                    separator: ""
                )
            }
            let cleanOutcome = incoming.outcome.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanOutcome.isEmpty {
                merged.outcome = EntityResolver.appendUniqueSentences(
                    merged.outcome,
                    cleanOutcome,
                    separator: ""
                )
            }
            if merged.status != .resolved || incoming.authority == .authorDirective || incoming.status == .resolved {
                merged.status = incoming.status
            }
            if incoming.authority > merged.authority {
                merged.authority = incoming.authority
            }
            if let anchor = incoming.quoteAnchor {
                merged.quoteAnchor = anchor
            }
            merged.nodeID = resolvedNodeID
            if incoming.updatedAt >= merged.updatedAt {
                merged.updatedAt = incoming.updatedAt
            }
            state.episodicEvents[targetKey] = merged
        }
    }

    private static func applyPyramidPatch(
        _ patch: NarrativePyramidPatch,
        to pyramid: inout NarrativePyramid
    ) {
        pyramid.volumeOneLiners = deduplicatedStrings(
            pyramid.volumeOneLiners + patch.addedVolumeOneLiners
        )
        pyramid.closedPlotlines = deduplicatedStrings(
            pyramid.closedPlotlines + patch.addedClosedPlotlines
        )
        pyramid.recentSceneCards = deduplicatedStrings(
            pyramid.recentSceneCards + patch.addedRecentSceneCards
        )
        if let version = patch.anchorIndexVersion, version > pyramid.anchorIndexVersion {
            pyramid.anchorIndexVersion = version
        }
    }

    private static func recordWarning(
        _ warning: StateConflictWarning,
        entityID: String,
        in state: inout NarrativeSnapshot
    ) {
        state.conflictWarnings.append(warning)
        if var page = state.entityPages[entityID],
           !page.conflictWarnings.contains(warning.message) {
            page.conflictWarnings.append(warning.message)
            state.entityPages[entityID] = page
        }
    }

    private static func deduplicatedStrings(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in items {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            out.append(trimmed)
        }
        return out
    }
}
