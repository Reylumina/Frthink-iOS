import Foundation

extension NarrativeDeltaExtractor {

    // MARK: - 内部解析辅助

    static func parseFactsArray(
        from object: [String: Any],
        excerpt: String,
        nodeID: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        entityLookup: NarrativeEntityResolver.EntityLookupIndex,
        idMapping: NarrativeEntityResolver.ExtractionIDMapping?,
        newEntityRefs: [String: EntityPage],
        shouldResolveEntities: Bool,
        now: Date,
        ungroundedCount: inout Int
    ) -> [WorldFactEvent] {
        var factEvents: [WorldFactEvent] = []
        let rawFacts = (object["facts"] as? [[String: Any]])
            ?? (object["fact_events"] as? [[String: Any]])
            ?? []
        for (idx, item) in rawFacts.enumerated() {
            let rawEntityID = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["entity_id", "entityID", "entity"])
            let attribute = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["attribute", "attr"])
            let value = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["value"])
            let retracted = parseBool(item["retracted"]) ?? parseBool(item["is_retracted"]) ?? false
            guard !rawEntityID.isEmpty, !attribute.isEmpty, (!value.isEmpty || retracted) else {
                continue
            }

            let resolvedEntityID: String
            let resolvedEntityKind: EntityKind?
            if shouldResolveEntities {
                switch entityLookup.resolve(
                    rawID: rawEntityID,
                    mapping: idMapping,
                    newEntityRefs: newEntityRefs
                ) {
                case .matched(let page):
                    resolvedEntityID = page.id
                    resolvedEntityKind = page.kind
                case .ambiguous, .notFound:
                    ungroundedCount += 1
                    continue
                }
            } else {
                resolvedEntityID = rawEntityID
                resolvedEntityKind = nil
            }

            guard let canonicalAttr = WorldFactEvent.canonicalAttribute(
                attribute,
                entityKind: resolvedEntityKind
            ) else {
                continue
            }

            let quote = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["quote", "evidence"])
            let anchor = verifiedAnchor(
                quote: quote,
                in: excerpt,
                pageIndex: pageIndex,
                baseUTF16Offset: baseUTF16Offset
            )
            // 写前原文证据门控：未命中原文引用且非撤回事件的推测性事实拒绝写入活跃账本，防止错误锁定。
            guard let anchor else {
                ungroundedCount += 1
                if !retracted {
                    continue
                }
                factEvents.append(
                    WorldFactEvent(
                        id: "\(nodeID)_fact_\(idx)_\(SummaryKey.sha256Hex("\(resolvedEntityID):\(canonicalAttr):\(value)").prefix(8))",
                        entityID: resolvedEntityID,
                        attribute: canonicalAttr,
                        value: value,
                        nodeID: nodeID,
                        authority: .inferredByAI,
                        quoteAnchor: nil,
                        isRetracted: true,
                        createdAt: now
                    )
                )
                continue
            }
            factEvents.append(
                WorldFactEvent(
                    id: "\(nodeID)_fact_\(idx)_\(SummaryKey.sha256Hex("\(resolvedEntityID):\(canonicalAttr):\(value)").prefix(8))",
                    entityID: resolvedEntityID,
                    attribute: canonicalAttr,
                    value: value,
                    nodeID: nodeID,
                    authority: .canonProseQuote,
                    quoteAnchor: anchor,
                    isRetracted: retracted,
                    createdAt: now
                )
            )
        }
        return factEvents
    }

    static func sortedActiveBeliefs(
        _ beliefs: [EpistemicBelief],
        limit: Int
    ) -> [EpistemicBelief] {
        Array(
            beliefs
                .filter { !$0.isRetracted }
                .sorted { lhs, rhs in
                    if lhs.knowsSecret != rhs.knowsSecret { return !lhs.knowsSecret }
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.id < rhs.id
                }
                .prefix(limit)
        )
    }

    static func collectRelevantBeliefs(
        for entities: [EntityPage],
        existingBeliefsByCharacter: [String: [EpistemicBelief]],
        perCharacterLimit: Int
    ) -> [EpistemicBelief] {
        var result: [EpistemicBelief] = []
        for entity in entities where entity.kind == .character {
            result.append(
                contentsOf: sortedActiveBeliefs(
                    existingBeliefsByCharacter[entity.id] ?? [],
                    limit: perCharacterLimit
                )
            )
        }
        return result
    }

    private static func activeBeliefLookup(
        from existingBeliefsByCharacter: [String: [EpistemicBelief]]
    ) -> [String: EpistemicBelief] {
        var byID: [String: EpistemicBelief] = [:]
        for list in existingBeliefsByCharacter.values {
            for belief in list where !belief.isRetracted {
                byID[belief.id] = belief
            }
        }
        return byID
    }

    static func parseNegatedBeliefs(
        from object: [String: Any],
        nodeID: String,
        existingBeliefsByCharacter: [String: [EpistemicBelief]],
        idMapping: NarrativeEntityResolver.ExtractionIDMapping?,
        now: Date
    ) -> [EpistemicBelief] {
        let rawIDs = (object["negated_belief_ids"] as? [String])
            ?? (object["negatedBeliefIDs"] as? [String])
            ?? (object["retracted_belief_ids"] as? [String])
            ?? []
        guard !rawIDs.isEmpty else { return [] }

        let byID = activeBeliefLookup(from: existingBeliefsByCharacter)

        var seen = Set<String>()
        var retracted: [EpistemicBelief] = []
        for (idx, raw) in rawIDs.enumerated() {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let realID = idMapping?.beliefShortToReal[trimmed.uppercased()] ?? trimmed
            guard let target = byID[realID], seen.insert(target.id).inserted else { continue }
            retracted.append(
                EpistemicBelief(
                    id: "\(nodeID)_neg_belief_\(idx)_\(SummaryKey.sha256Hex(target.id).prefix(8))",
                    characterID: target.characterID,
                    topic: target.topic,
                    believedTruth: target.believedTruth,
                    knowsSecret: target.knowsSecret,
                    authority: .canonProseQuote,
                    updatedAtNodeID: nodeID,
                    quoteAnchor: nil,
                    supersedesBeliefID: target.id,
                    isRetracted: true,
                    updatedAt: now
                )
            )
        }
        return retracted
    }

    static func parseBeliefsArray(
        from object: [String: Any],
        excerpt: String,
        nodeID: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        entityLookup: NarrativeEntityResolver.EntityLookupIndex,
        existingBeliefsByCharacter: [String: [EpistemicBelief]],
        idMapping: NarrativeEntityResolver.ExtractionIDMapping?,
        newEntityRefs: [String: EntityPage],
        shouldResolveEntities: Bool,
        now: Date,
        droppedSpeculativeCount: inout Int
    ) -> [EpistemicBelief] {
        let existingByID = activeBeliefLookup(from: existingBeliefsByCharacter)

        var epistemicBeliefs: [EpistemicBelief] = []
        let rawBeliefs = (object["beliefs"] as? [[String: Any]])
            ?? (object["epistemic_beliefs"] as? [[String: Any]])
            ?? []
        for (idx, item) in rawBeliefs.enumerated() {
            let rawBeliefID = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["belief_id", "beliefID", "id"])
            let matchedExisting: EpistemicBelief?
            if !rawBeliefID.isEmpty {
                let realID = idMapping?.beliefShortToReal[rawBeliefID.uppercased()] ?? rawBeliefID
                matchedExisting = existingByID[realID]
            } else {
                matchedExisting = nil
            }

            let rawCharID = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["character_id", "characterID", "character"])
            let rawTopic = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["topic"])
            let topic = rawTopic.isEmpty ? (matchedExisting?.topic ?? "") : rawTopic
            let believedTruth = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["believed_truth", "believedTruth", "truth"])
            guard !topic.isEmpty, !believedTruth.isEmpty else {
                continue
            }

            let resolvedCharID: String
            if rawCharID.isEmpty, let matchedExisting {
                resolvedCharID = matchedExisting.characterID
            } else if rawCharID.isEmpty {
                continue
            } else if shouldResolveEntities {
                let charResolution = entityLookup.resolve(
                    rawID: rawCharID,
                    expectedKind: .character,
                    mapping: idMapping,
                    newEntityRefs: newEntityRefs
                )
                switch charResolution {
                case .matched(let page):
                    resolvedCharID = page.id
                case .ambiguous:
                    droppedSpeculativeCount += 1
                    continue
                case .notFound:
                    if case .matched(let fallbackPage) = entityLookup.resolve(
                        rawID: rawCharID,
                        expectedKind: nil,
                        mapping: idMapping,
                        newEntityRefs: newEntityRefs
                    ) {
                        resolvedCharID = fallbackPage.id
                    } else {
                        droppedSpeculativeCount += 1
                        continue
                    }
                }
            } else {
                resolvedCharID = rawCharID
            }

            let knowsSecret = parseBool(item["knows_secret"]) ?? parseBool(item["knowsSecret"]) ?? false
            let quote = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["quote", "evidence"])
            guard let anchor = verifiedAnchor(
                quote: quote,
                in: excerpt,
                pageIndex: pageIndex,
                baseUTF16Offset: baseUTF16Offset
            ) else {
                droppedSpeculativeCount += 1
                continue
            }

            // 未填 belief_id 时按归一化主题匹配同角色已有认知，避免换个相近词导致二次重写并存。
            let supersedesID: String?
            if let matchedExisting, matchedExisting.characterID == resolvedCharID {
                supersedesID = matchedExisting.id
            } else {
                let normTopic = NarrativeEntityResolver.normalizeName(topic)
                supersedesID = (existingBeliefsByCharacter[resolvedCharID] ?? []).first { existing in
                    guard !existing.isRetracted else { return false }
                    let existingNorm = NarrativeEntityResolver.normalizeName(existing.topic)
                    guard !normTopic.isEmpty, !existingNorm.isEmpty else { return false }
                    return normTopic == existingNorm
                        || (normTopic.count >= 2 && existingNorm.contains(normTopic))
                        || (existingNorm.count >= 2 && normTopic.contains(existingNorm))
                }?.id
            }

            epistemicBeliefs.append(
                EpistemicBelief(
                    id: "\(nodeID)_belief_\(idx)_\(SummaryKey.sha256Hex("\(resolvedCharID):\(topic)").prefix(8))",
                    characterID: resolvedCharID,
                    topic: topic,
                    believedTruth: believedTruth,
                    knowsSecret: knowsSecret,
                    authority: .canonProseQuote,
                    updatedAtNodeID: nodeID,
                    quoteAnchor: anchor,
                    supersedesBeliefID: supersedesID,
                    isRetracted: false,
                    updatedAt: now
                )
            )
        }
        return epistemicBeliefs
    }

    static func parseThreadsArray(
        from object: [String: Any],
        excerpt: String,
        nodeID: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        entityLookup: NarrativeEntityResolver.EntityLookupIndex,
        idMapping: NarrativeEntityResolver.ExtractionIDMapping?,
        newEntityRefs: [String: EntityPage],
        shouldResolveEntities: Bool,
        now: Date,
        droppedSpeculativeCount: inout Int
    ) -> [ProspectiveThreadEvent] {
        var threadEvents: [ProspectiveThreadEvent] = []
        let rawThreads = (object["threads"] as? [[String: Any]])
            ?? (object["thread_events"] as? [[String: Any]])
            ?? []
        for (idx, item) in rawThreads.enumerated() {
            let rawThreadID = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["thread_id", "threadID", "id"])
            let action = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["action", "kind"]).lowercased()
            if speculativeThreadActions.contains(action) {
                droppedSpeculativeCount += 1
                continue
            }
            guard !rawThreadID.isEmpty, let kind = parseThreadAction(action) else {
                continue
            }
            let threadID = idMapping?.threadShortToReal[rawThreadID.uppercased()] ?? rawThreadID
            let goal = NarrativeJSONScanner.optionalNonEmptyString(item, keys: ["goal", "title"])
            let cue = NarrativeJSONScanner.optionalNonEmptyString(item, keys: ["activation_cue", "activationCue"])
            let recurrenceRaw = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["recurrence"]).lowercased()
            let recurrence: RecurrenceKind? = recurrenceRaw.isEmpty
                ? nil
                : (recurrenceRaw == "recurring" ? .recurring : .once)
            let rawRelatedIDs = (item["related_entity_ids"] as? [String])
                ?? (item["relatedEntityIDs"] as? [String])
            let resolvedRelatedIDs: [String]?
            if let rawRelatedIDs, shouldResolveEntities {
                var mappedIDs: [String] = []
                for token in rawRelatedIDs {
                    if case .matched(let page) = entityLookup.resolve(
                        rawID: token,
                        mapping: idMapping,
                        newEntityRefs: newEntityRefs
                    ) {
                        mappedIDs.append(page.id)
                    }
                }
                resolvedRelatedIDs = NarrativeEntityResolver.deduplicatedNonEmptyStrings(mappedIDs)
            } else {
                resolvedRelatedIDs = rawRelatedIDs
            }
            let quote = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["quote", "evidence"])
            let anchor = verifiedAnchor(
                quote: quote,
                in: excerpt,
                pageIndex: pageIndex,
                baseUTF16Offset: baseUTF16Offset
            )
            let authority: AuthorityRank = anchor != nil ? .canonProseQuote : .inferredByAI

            threadEvents.append(
                ProspectiveThreadEvent(
                    id: "\(nodeID)_thread_\(idx)_\(threadID)",
                    threadID: threadID,
                    kind: kind,
                    goal: goal,
                    activationCue: cue,
                    recurrence: recurrence,
                    relatedEntityIDs: resolvedRelatedIDs,
                    evidenceAnchor: anchor,
                    authority: authority,
                    nodeID: nodeID,
                    createdAt: now
                )
            )
        }
        return threadEvents
    }

    static func parseSceneTransition(from object: [String: Any]) -> SceneTransitionSignal? {
        guard let raw = (object["scene_transition"] as? [String: Any])
            ?? (object["sceneTransition"] as? [String: Any])
        else {
            return nil
        }
        let shifted = parseBool(raw["shifted"]) ?? false
        let rawLayer = NarrativeJSONScanner.firstNonEmptyString(
            raw,
            keys: ["previous_layer", "previousLayer"]
        ).lowercased()
        let previousLayer: SceneNarrativeLayer
        switch rawLayer {
        case "canon_closed", "closed", "closed_scene":
            previousLayer = .canonClosed
        case "subjective_insert", "subjective", "flashback", "dream":
            previousLayer = .subjectiveInsert
        default:
            previousLayer = .canonOngoing
        }
        let timeAnchor = NarrativeJSONScanner.firstNonEmptyString(
            raw,
            keys: ["time_anchor", "timeAnchor"]
        )
        let neutralBridge = NarrativeJSONScanner.firstNonEmptyString(
            raw,
            keys: ["neutral_bridge", "neutralBridge"]
        )
        if !shifted && previousLayer == .canonOngoing && timeAnchor.isEmpty && neutralBridge.isEmpty {
            return nil
        }
        return SceneTransitionSignal(
            shifted: shifted,
            previousLayer: previousLayer,
            timeAnchor: timeAnchor,
            neutralBridge: neutralBridge
        )
    }

    static func prioritizeKnownEntities(
        _ entities: [EntityPage],
        in scanText: String,
        limit: Int
    ) -> [EntityPage] {
        guard !entities.isEmpty, limit > 0 else { return [] }
        return entities
            .sorted { lhs, rhs in
                let lhsMentioned = isEntityMentioned(lhs, in: scanText)
                let rhsMentioned = isEntityMentioned(rhs, in: scanText)
                if lhsMentioned != rhsMentioned { return lhsMentioned && !rhsMentioned }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }
            .prefix(limit)
            .map { $0 }
    }

    private static func isEntityMentioned(_ page: EntityPage, in scanText: String) -> Bool {
        guard !scanText.isEmpty else { return false }
        let name = page.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, scanText.localizedCaseInsensitiveContains(name) {
            return true
        }
        return page.aliases.contains { alias in
            let clean = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            return !clean.isEmpty
                && !NarrativeEntityResolver.isGenericRoleTerm(clean)
                && scanText.localizedCaseInsensitiveContains(clean)
        }
    }

    static func prioritizeActiveEvents(
        _ events: [EpisodicEvent],
        in scanText: String,
        entityNamesByID: [String: String],
        limit: Int = 12
    ) -> [EpisodicEvent] {
        guard !events.isEmpty, limit > 0 else { return [] }
        let scored = events.map { event -> (event: EpisodicEvent, score: Int) in
            var score = 0
            if !scanText.isEmpty {
                for entityID in event.participantEntityIDs {
                    if let name = entityNamesByID[entityID]?.trimmingCharacters(in: .whitespacesAndNewlines),
                       name.count >= 2,
                       scanText.localizedCaseInsensitiveContains(name) {
                        score += 3
                    }
                }
                let textTokens = [event.title, event.scene, event.arcTitle]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.count >= 2 }
                if textTokens.contains(where: { scanText.localizedCaseInsensitiveContains($0) }) {
                    score += 2
                }
            }
            return (event, score)
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.event.updatedAt != rhs.event.updatedAt { return lhs.event.updatedAt > rhs.event.updatedAt }
                return lhs.event.id < rhs.event.id
            }
            .prefix(limit)
            .map(\.event)
    }

    static func parseNewEntities(
        from object: [String: Any],
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        knownEntities: [EntityPage],
        idMapping: NarrativeEntityResolver.ExtractionIDMapping?,
        now: Date
    ) -> (upserts: [EntityPage], newEntityRefs: [String: EntityPage], droppedCount: Int) {
        let rawEntities = (object["new_entities"] as? [[String: Any]])
            ?? (object["newEntities"] as? [[String: Any]])
            ?? []
        guard !rawEntities.isEmpty else { return ([], [:], 0) }

        var lookupIndex = NarrativeEntityResolver.EntityLookupIndex(pages: knownEntities)
        var usedIDs = Set(knownEntities.map(\.id))
        var upsertsByID: [String: EntityPage] = [:]
        var orderedUpsertIDs: [String] = []
        var newEntityRefs: [String: EntityPage] = [:]
        var droppedCount = 0

        for item in rawEntities {
            let name = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["name", "title"])
            guard !name.isEmpty else { continue }
            if NarrativeEntityResolver.isGenericRoleTerm(name) {
                droppedCount += 1
                continue
            }

            let kindRaw = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["kind", "type"])
            let kind = NarrativeEntityExtractor.parseKind(kindRaw) ?? .character
            let rawID = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["id", "entity_id"])
            let incomingIdentity = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["identity", "role", "summary"])
            let rawAliases = NarrativeEntityExtractor.parseStringArray(item["aliases"])
            let sanitizedIncomingAliases = NarrativeEntityResolver.sanitizedAliases(
                rawAliases,
                canonicalName: name
            )
            let triggerKeywords = NarrativeEntityExtractor.parseStringArray(
                item["trigger_keywords"] ?? item["triggerKeywords"] ?? item["keywords"]
            )
            .filter { NarrativeEntityResolver.normalizeName($0) != NarrativeEntityResolver.normalizeName(name) }

            switch lookupIndex.resolve(
                rawID: rawID,
                name: name,
                aliases: sanitizedIncomingAliases,
                expectedKind: kind,
                mapping: idMapping,
                newEntityRefs: newEntityRefs
            ) {
            case .matched(var existing):
                let nameKey = NarrativeEntityResolver.normalizeName(name)
                let existingNameKey = NarrativeEntityResolver.normalizeName(existing.name)
                let existingAliasKeys = Set(existing.aliases.map(NarrativeEntityResolver.normalizeName))
                let extraNames = nameKey != existingNameKey ? [name] : []
                let candidateAliases = sanitizedIncomingAliases + extraNames
                let hasNewAlias = candidateAliases.contains {
                    let key = NarrativeEntityResolver.normalizeName($0)
                    return !key.isEmpty && key != existingNameKey && !existingAliasKeys.contains(key)
                }

                // 若名称与已知实体完全相同且无新增别名，直接绑定引用并跳过重复建档。
                if nameKey == existingNameKey && !hasNewAlias {
                    registerNewEntityRef(name: name, aliases: sanitizedIncomingAliases, page: existing, into: &newEntityRefs)
                    continue
                }

                let mergedAliases = NarrativeEntityResolver.sanitizedAliases(
                    existing.aliases + candidateAliases,
                    canonicalName: existing.name
                )
                let mergedKeywords = NarrativeEntityResolver.deduplicatedNonEmptyStrings(
                    existing.triggerKeywords + triggerKeywords
                )
                let mergedIdentity = NarrativeEntityResolver.appendUniqueSentences(
                    existing.identity,
                    incomingIdentity
                )
                let changed = mergedAliases != existing.aliases
                    || mergedKeywords != existing.triggerKeywords
                    || mergedIdentity != existing.identity
                if changed {
                    existing.aliases = mergedAliases
                    existing.triggerKeywords = mergedKeywords
                    existing.identity = mergedIdentity
                    existing.updatedAt = now
                    lookupIndex.register(existing)
                    if upsertsByID[existing.id] == nil {
                        orderedUpsertIDs.append(existing.id)
                    }
                    upsertsByID[existing.id] = existing
                }
                registerNewEntityRef(name: name, aliases: sanitizedIncomingAliases, page: existing, into: &newEntityRefs)
                continue

            case .ambiguous:
                droppedCount += 1
                continue

            case .notFound:
                let quote = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["quote", "evidence"])
                let groundedByName = !excerpt.isEmpty && excerpt.localizedCaseInsensitiveContains(name)
                let groundedByQuote = verifiedAnchor(
                    quote: quote,
                    in: excerpt,
                    pageIndex: pageIndex,
                    baseUTF16Offset: baseUTF16Offset
                ) != nil
                guard groundedByName || groundedByQuote else { continue }

                var slugIndex = 0
                var entityID = ""
                repeat {
                    let seed = slugIndex == 0 ? name : "\(name):\(slugIndex)"
                    entityID = "auto_\(kind.rawValue)_\(SummaryKey.sha256Hex(seed).prefix(8))"
                    slugIndex += 1
                } while !usedIDs.insert(entityID).inserted

                let created = EntityPage(
                    id: entityID,
                    kind: kind,
                    name: name,
                    aliases: sanitizedIncomingAliases,
                    triggerKeywords: triggerKeywords,
                    identity: incomingIdentity,
                    enabled: true,
                    updatedAt: now
                )
                lookupIndex.register(created)
                orderedUpsertIDs.append(entityID)
                upsertsByID[entityID] = created
                registerNewEntityRef(name: name, aliases: sanitizedIncomingAliases, page: created, into: &newEntityRefs)
            }
        }

        let upserts = orderedUpsertIDs.compactMap { upsertsByID[$0] }
        return (upserts, newEntityRefs, droppedCount)
    }

    private static func registerNewEntityRef(
        name: String,
        aliases: [String],
        page: EntityPage,
        into refs: inout [String: EntityPage]
    ) {
        let nameKey = NarrativeEntityResolver.normalizeName(name)
        if !nameKey.isEmpty, refs[nameKey] == nil {
            refs[nameKey] = page
        }
        let pageNameKey = NarrativeEntityResolver.normalizeName(page.name)
        if !pageNameKey.isEmpty, refs[pageNameKey] == nil {
            refs[pageNameKey] = page
        }
        for alias in aliases where !NarrativeEntityResolver.isGenericRoleTerm(alias) {
            let key = NarrativeEntityResolver.normalizeName(alias)
            if !key.isEmpty, refs[key] == nil {
                refs[key] = page
            }
        }
    }

    static func parseEpisodicEvents(
        from object: [String: Any],
        excerpt: String,
        nodeID: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        entityLookup: NarrativeEntityResolver.EntityLookupIndex,
        idMapping: NarrativeEntityResolver.ExtractionIDMapping?,
        newEntityRefs: [String: EntityPage],
        activeEvents: [EpisodicEvent],
        now: Date,
        droppedSpeculativeCount: inout Int
    ) -> [EpisodicEvent] {
        let rawEvents = (object["events"] as? [[String: Any]])
            ?? (object["episodic_events"] as? [[String: Any]])
            ?? (object["episodicEvents"] as? [[String: Any]])
            ?? []
        guard !rawEvents.isEmpty else { return [] }

        var activeEventsByID: [String: EpisodicEvent] = [:]
        var activeEventsByLowerTitle: [String: EpisodicEvent] = [:]
        for event in activeEvents {
            activeEventsByID[event.id] = event
            let lower = event.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lower.isEmpty, activeEventsByLowerTitle[lower] == nil {
                activeEventsByLowerTitle[lower] = event
            }
        }

        var events: [EpisodicEvent] = []
        for (idx, item) in rawEvents.enumerated() {
            let title = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["title", "name"])
            guard !title.isEmpty else { continue }
            let rawID = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["id", "event_id", "eventID"])
            let mappedEventID = idMapping?.eventShortToReal[rawID.uppercased()] ?? rawID
            let existing = (!mappedEventID.isEmpty ? activeEventsByID[mappedEventID] : nil)
                ?? activeEventsByLowerTitle[title.lowercased()]

            let quote = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["quote", "evidence"])
            let anchor = verifiedAnchor(
                quote: quote,
                in: excerpt,
                pageIndex: pageIndex,
                baseUTF16Offset: baseUTF16Offset
            )
            let matchesTitle = !excerpt.isEmpty && excerpt.localizedCaseInsensitiveContains(title)
            guard anchor != nil || matchesTitle || existing != nil else {
                droppedSpeculativeCount += 1
                continue
            }

            let arcTitle = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["arc", "arc_title", "arcTitle", "storyline"])
            let scene = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["scene", "location"])
            let cause = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["cause", "reason"])
            let development = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["development", "progress", "detail"])
            let outcome = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["outcome", "consequence", "result"])
            let statusRaw = NarrativeJSONScanner.firstNonEmptyString(item, keys: ["status", "state"]).lowercased()
            let status: EpisodicEventStatus = (statusRaw == "resolved" || statusRaw == "closed" || statusRaw == "ended" || statusRaw == "done")
                ? .resolved
                : .ongoing

            let rawParticipants = NarrativeEntityExtractor.parseStringArray(
                item["participants"] ?? item["characters"] ?? item["participant_entity_ids"] ?? item["participantEntityIDs"]
            )
            var resolvedParticipants: [String] = []
            for token in rawParticipants {
                if case .matched(let page) = entityLookup.resolve(
                    rawID: token,
                    mapping: idMapping,
                    newEntityRefs: newEntityRefs
                ) {
                    resolvedParticipants.append(page.id)
                }
            }
            let participantIDs = NarrativeEntityResolver.deduplicatedNonEmptyStrings(resolvedParticipants)

            let resolvedID = existing?.id
                ?? (mappedEventID.isEmpty ? "\(nodeID)_evt_\(idx)_\(SummaryKey.sha256Hex(title).prefix(8))" : mappedEventID)
            let authority: AuthorityRank = anchor != nil ? .canonProseQuote : .inferredByAI

            events.append(
                EpisodicEvent(
                    id: resolvedID,
                    title: title,
                    arcTitle: arcTitle,
                    scene: scene,
                    participantEntityIDs: participantIDs,
                    cause: cause,
                    development: development,
                    outcome: outcome,
                    status: status,
                    authority: authority,
                    quoteAnchor: anchor,
                    nodeID: nodeID,
                    updatedAt: now
                )
            )
        }
        return events
    }

    private static let quoteWrapperCharacters = CharacterSet(charactersIn: "「」『』“”\"\"''")

    private static let relaxedAnchorIgnoredChars: Set<Character> = [
        " ", "\t", "\n", "\r", "\u{3000}",
        "，", ",", "。", "、", "；", ";", "：", ":", "！", "!", "？", "?",
        "“", "”", "\"", "‘", "’", "'", "「", "」", "『", "』",
        "（", "(", "）", ")", "—", "–", "-", "…",
    ]

    static func verifiedAnchor(
        quote: String,
        in excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int
    ) -> TextSpanAnchor? {
        let cleanQuote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuote.isEmpty else { return nil }
        let nsExcerpt = excerpt as NSString

        let exactRange = nsExcerpt.range(of: cleanQuote)
        if exactRange.location != NSNotFound {
            let paragraph = excerpt
                .components(separatedBy: "\n")
                .first { $0.contains(cleanQuote) }
            return TextSpanAnchor.make(
                pageIndex: pageIndex,
                utf16Start: baseUTF16Offset + exactRange.location,
                utf16Length: exactRange.length,
                quote: cleanQuote,
                paragraphText: paragraph ?? cleanQuote
            )
        }

        var stripped = cleanQuote.trimmingCharacters(in: quoteWrapperCharacters)
        while stripped.hasSuffix("…") {
            stripped = String(stripped.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while stripped.hasSuffix("...") {
            stripped = String(stripped.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !stripped.isEmpty && stripped != cleanQuote {
            let strippedRange = nsExcerpt.range(of: stripped)
            if strippedRange.location != NSNotFound {
                let paragraph = excerpt
                    .components(separatedBy: "\n")
                    .first { $0.contains(stripped) }
                return TextSpanAnchor.make(
                    pageIndex: pageIndex,
                    utf16Start: baseUTF16Offset + strippedRange.location,
                    utf16Length: strippedRange.length,
                    quote: stripped,
                    paragraphText: paragraph ?? stripped
                )
            }
        }

        if let relaxedRange = relaxedAnchorRange(of: stripped.isEmpty ? cleanQuote : stripped, in: excerpt) {
            let matchedSlice = nsExcerpt.substring(with: relaxedRange)
            let paragraph = excerpt
                .components(separatedBy: "\n")
                .first { $0.contains(matchedSlice) }
            return TextSpanAnchor.make(
                pageIndex: pageIndex,
                utf16Start: baseUTF16Offset + relaxedRange.location,
                utf16Length: relaxedRange.length,
                quote: matchedSlice,
                paragraphText: paragraph ?? matchedSlice
            )
        }

        return nil
    }

    /// 对空白与全半角标点容错的原文对齐：仅在去标点后不少于 4 个字符时启用，返回原始 `excerpt` 的 UTF-16 区间。
    private static func relaxedAnchorRange(of quote: String, in excerpt: String) -> NSRange? {
        let normalizedQuoteChars = quote.lowercased().filter { !relaxedAnchorIgnoredChars.contains($0) }
        guard normalizedQuoteChars.count >= 4 else { return nil }
        let normalizedQuote = String(normalizedQuoteChars)

        var strippedChars: [Character] = []
        var utf16Starts: [Int] = []
        var utf16Ends: [Int] = []
        var utf16Cursor = 0
        for ch in excerpt {
            let chLen = ch.utf16.count
            if !relaxedAnchorIgnoredChars.contains(ch) {
                for lowerChar in ch.lowercased() {
                    strippedChars.append(lowerChar)
                    utf16Starts.append(utf16Cursor)
                    utf16Ends.append(utf16Cursor + chLen)
                }
            }
            utf16Cursor += chLen
        }

        let haystack = String(strippedChars)
        guard let found = haystack.range(of: normalizedQuote) else { return nil }
        let startIndex = haystack.distance(from: haystack.startIndex, to: found.lowerBound)
        let matchCount = haystack.distance(from: found.lowerBound, to: found.upperBound)
        let endIndex = startIndex + matchCount - 1
        guard startIndex >= 0,
              endIndex >= startIndex,
              endIndex < utf16Starts.count else {
            return nil
        }
        let startUTF16 = utf16Starts[startIndex]
        let endUTF16 = utf16Ends[endIndex]
        guard endUTF16 > startUTF16 else { return nil }
        return NSRange(location: startUTF16, length: endUTF16 - startUTF16)
    }

    private static func parseThreadAction(_ raw: String) -> ProspectiveThreadEvent.Kind? {
        switch raw {
        case "plant":
            return .plant
        case "ready", "promote_ready", "promoteready":
            return .promoteReady
        case "enacted", "mark_enacted", "markenacted":
            return .markEnacted
        case "satisfied", "mark_satisfied", "marksatisfied", "resolved":
            return .markSatisfied
        case "invalidated", "invalidate":
            return .invalidate
        case "update", "update_metadata", "updatemetadata":
            return .updateMetadata
        default:
            return nil
        }
    }

    private static func parseBool(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        if let s = raw as? String {
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }
}
