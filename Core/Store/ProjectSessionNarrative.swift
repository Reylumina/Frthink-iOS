import Foundation

extension ProjectSession {

    // MARK: - 叙事状态

    var hasUnsavedNarrativeState: Bool {
        guard let current = narrativeState else { return false }
        return !current.hasSameRevision(as: lastSavedNarrativeState)
    }

    var hasPendingNarrativeSave: Bool {
        narrativeSaveChannel.hasPendingTask
            || narrativeSaveChannel.isInFlight
            || hasUnsavedNarrativeState
    }

    @discardableResult
    func ensureNarrativeState(
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) -> NarrativeState {
        if let narrativeState {
            return narrativeState
        }
        // 磁盘叙事状态损坏时严禁静默覆盖初始化可写工作区，仅返回只读空快照。
        if isNarrativeCorrupted {
            return NarrativeState()
        }
        let workspace = makeFreshNarrativeState(
            settingsCorpusLibraries: settingsCorpusLibraries
        )
        self.narrativeState = workspace
        self.narrativeRevision &+= 1
        return workspace
    }

    /// 用户显式确认重置已损坏的叙事状态磁盘目录并重新初始化可写工作区。
    func resetCorruptedNarrativeState(
        settingsCorpusLibraries: [CorpusLibrary] = [],
        now: Date = Date()
    ) {
        guard !isReadOnly else { return }
        CommitCoordinator.cancelPendingSync(projectID: project.id)
        narrativeSaveChannel.invalidateAndReset()

        try? store.narrative.resetWorkspace(projectID: project.id)
        isNarrativeCorrupted = false
        lastSavedNarrativeState = nil
        incrementalBM25 = ManuscriptIndex.IncrementalBM25Index()

        let workspace = makeFreshNarrativeState(
            settingsCorpusLibraries: settingsCorpusLibraries,
            now: now
        )
        self.narrativeState = workspace
        self.narrativeRevision &+= 1
        try? saveNarrativeStateNow()
    }

    /// 整段替换正文后重置同步偏移、机械锚点、行文观感报告、待同步队列与增量 BM25 索引。
    func resetNarrativeSyncAfterBodyReplace() {
        CommitCoordinator.cancelPendingSync(projectID: project.id)
        incrementalBM25 = ManuscriptIndex.IncrementalBM25Index()
        guard var workspace = narrativeState else { return }
        workspace.anchorIndex = AnchorIndex()
        workspace.latestStyleLint = nil
        workspace.syncedManuscriptUTF16Offset = 0
        workspace.pendingSyncNodeIDs = []
        noteNarrativeStateUpdated(workspace)
    }

    /// 标记叙事状态已变更，按需立即落盘或走防抖后台增量写盘。
    func noteNarrativeStateUpdated(
        _ workspace: NarrativeState,
        persistSynchronously: Bool = false
    ) {
        guard !isNarrativeCorrupted else { return }
        self.narrativeState = workspace
        narrativeRevision &+= 1
        if persistSynchronously {
            try? saveNarrativeStateNow()
        } else {
            scheduleNarrativeStateSave()
        }
    }

    /// 将所有手动事实、事件、伏笔、指令、审计清理与增量变更统一作为事件溯源节点写入 `StoryGraph`，
    /// 确保分支切换与重放永不抹除作者编辑。
    @discardableResult
    func commitNarrativeDelta(
        _ delta: PlotNodeDelta,
        summary: String,
        nodeIDPrefix: String = "manual",
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) throws -> NarrativeSnapshot {
        guard !isNarrativeCorrupted else {
            return NarrativeState().currentState()
        }
        var workspace = ensureNarrativeState(settingsCorpusLibraries: settingsCorpusLibraries)
        guard !delta.isEmpty else {
            return workspace.currentState()
        }
        let now = Date()
        let headID = workspace.storyGraph.headNodeID
        let branchLabel = workspace.storyGraph.nodes[headID]?.branchLabel ?? "主线"
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let nodeID = "\(nodeIDPrefix)_\(UUID().uuidString)"
        let node = PlotNode(
            id: nodeID,
            parentID: headID,
            branchLabel: branchLabel,
            summary: cleanSummary.isEmpty ? "手动更新设定" : cleanSummary,
            delta: delta,
            createdAt: now
        )
        try workspace.storyGraph.appendNode(node)
        let state = workspace.applyLedgerDelta(delta, sourceNodeID: nodeID, timestamp: now)
        noteNarrativeStateUpdated(workspace)
        return state
    }

    func checkoutNarrativeNode(
        _ nodeID: String,
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) throws {
        var workspace = ensureNarrativeState(settingsCorpusLibraries: settingsCorpusLibraries)
        _ = try workspace.checkoutBranch(to: nodeID)
        noteNarrativeStateUpdated(workspace)
    }

    func setActivePOVCharacter(
        _ entityID: String?,
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) {
        var workspace = ensureNarrativeState(settingsCorpusLibraries: settingsCorpusLibraries)
        guard workspace.activePOVCharacterID != entityID else { return }
        workspace.activePOVCharacterID = entityID
        noteNarrativeStateUpdated(workspace)
    }

    func addPlotBeat(
        summary: String,
        branchLabel: String? = nil,
        parentID: String? = nil,
        secondaryCausalParentIDs: [String] = [],
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) throws {
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSummary.isEmpty else { return }
        var workspace = ensureNarrativeState(settingsCorpusLibraries: settingsCorpusLibraries)
        let resolvedParentID = parentID ?? workspace.storyGraph.headNodeID
        let resolvedBranch = branchLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackBranch = workspace.storyGraph.nodes[resolvedParentID]?.branchLabel ?? "主线"
        let node = PlotNode(
            parentID: resolvedParentID,
            secondaryCausalParentIDs: secondaryCausalParentIDs,
            branchLabel: (resolvedBranch?.isEmpty == false ? resolvedBranch : nil) ?? fallbackBranch,
            summary: cleanSummary
        )
        try workspace.storyGraph.appendNode(node, moveHead: false)
        _ = try workspace.checkoutBranch(to: node.id)
        noteNarrativeStateUpdated(workspace)
    }

    func saveEntityPage(
        _ page: EntityPage,
        isReplacement: Bool = true,
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) {
        var workspace = ensureNarrativeState(settingsCorpusLibraries: settingsCorpusLibraries)
        let delta = isReplacement
            ? PlotNodeDelta(entityPageReplacements: [page], allowLockedEntityOverwrite: true)
            : PlotNodeDelta(entityPageUpserts: [page])
        workspace.applyLedgerDelta(delta, sourceNodeID: workspace.storyGraph.headNodeID)
        noteNarrativeStateUpdated(workspace)
    }

    func deleteEntityPage(
        id: String,
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) {
        var workspace = ensureNarrativeState(settingsCorpusLibraries: settingsCorpusLibraries)
        if workspace.deleteEntityPage(id: id) {
            noteNarrativeStateUpdated(workspace)
        }
    }

    struct StoryRollbackSnapshot {
        let storyGraph: StoryGraph
        let directives: AuthorDirectiveLedger
        let activeFacts: [String: WorldFactEvent]
        let epistemicBeliefs: [String: EpistemicBelief]
        let threads: [String: ProspectiveThread]
        let episodicEvents: [String: EpisodicEvent]
        let conflictWarnings: [StateConflictWarning]
        let pyramid: NarrativePyramid
        let hasLiveLedgers: Bool
        let pendingSyncNodeIDs: [String]
    }

    /// 随撤回或回退对话修剪关联剧情节拍与未绑定正文的同指令规划节拍，同步重对齐支线账本并保存完整快照供撤销恢复。
    @discardableResult
    func pruneStoryNodes(
        forMessageIDs messageIDs: Set<String>,
        removedUserContents: [String] = []
    ) -> StoryRollbackSnapshot? {
        guard var workspace = narrativeState,
              !messageIDs.isEmpty || !removedUserContents.isEmpty else { return nil }
        let previousSnapshot = StoryRollbackSnapshot(
            storyGraph: workspace.storyGraph,
            directives: workspace.directives,
            activeFacts: workspace.activeFacts,
            epistemicBeliefs: workspace.epistemicBeliefs,
            threads: workspace.threads,
            episodicEvents: workspace.episodicEvents,
            conflictWarnings: workspace.conflictWarnings,
            pyramid: workspace.pyramid,
            hasLiveLedgers: workspace.hasLiveLedgers,
            pendingSyncNodeIDs: workspace.pendingSyncNodeIDs
        )
        let headID = previousSnapshot.storyGraph.headNodeID
        let trimmedInstructions = removedUserContents
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let removed = workspace.storyGraph.pruneSubtree { node in
            if let sourceID = node.sourceMessageID, messageIDs.contains(sourceID) {
                return true
            }
            if node.id == headID, node.manuscriptAnchor == nil {
                let summary = node.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !summary.isEmpty && trimmedInstructions.contains(where: { $0 == summary || $0.hasPrefix(summary) }) {
                    return true
                }
            }
            return false
        }
        guard !removed.isEmpty else { return nil }
        let remainingNodes = workspace.storyGraph.nodes
        workspace.pendingSyncNodeIDs.removeAll { remainingNodes[$0] == nil }
        workspace.realignBranchLedgersToHead()
        noteNarrativeStateUpdated(workspace)
        return previousSnapshot
    }

    /// 撤销撤回或回退时完整还原剧情图谱与支线三账本，并保留全局实体档案与全局规则的当前状态。
    func restoreStoryRollback(_ snapshot: StoryRollbackSnapshot) {
        var workspace = ensureNarrativeState()
        let currentGlobalDirectives = workspace.directives.directives.filter { $0.scope == .global }
        let snapshotNonGlobalDirectives = snapshot.directives.directives.filter { $0.scope != .global }

        workspace.storyGraph = snapshot.storyGraph
        workspace.directives = AuthorDirectiveLedger(directives: currentGlobalDirectives + snapshotNonGlobalDirectives)
        workspace.activeFacts = snapshot.activeFacts
        workspace.epistemicBeliefs = snapshot.epistemicBeliefs
        workspace.threads = snapshot.threads
        workspace.episodicEvents = snapshot.episodicEvents
        workspace.conflictWarnings = snapshot.conflictWarnings
        workspace.pyramid = snapshot.pyramid
        workspace.hasLiveLedgers = snapshot.hasLiveLedgers
        workspace.pendingSyncNodeIDs = snapshot.pendingSyncNodeIDs
        noteNarrativeStateUpdated(workspace)
    }

    func restoreStoryGraph(_ graph: StoryGraph) {
        var workspace = ensureNarrativeState()
        workspace.storyGraph = graph
        workspace.realignBranchLedgersToHead()
        noteNarrativeStateUpdated(workspace)
    }

    func cachedBM25Index() -> ManuscriptIndex.IncrementalBM25Index {
        incrementalBM25
    }

    func storeBM25Index(_ index: ManuscriptIndex.IncrementalBM25Index) {
        incrementalBM25 = index
    }

    /// 跨线程分页读取正文切片（优先逐页加载已加密页面），统一供 BM25 索引与工具正文检索复用。
    nonisolated static func loadManuscriptPages(
        projectID: String,
        canReadByPage: Bool,
        bodyPageCount: Int,
        fileStore: FileStore,
        fallbackManuscript: String?,
        forceFallbackText: Bool = false
    ) -> [String] {
        if !forceFallbackText, canReadByPage, bodyPageCount > 0 {
            return (0..<bodyPageCount).compactMap { fileStore.loadBodyPage(projectID, index: $0) }
        }
        let source = fallbackManuscript ?? ""
        guard !source.isEmpty else { return [] }
        let ns = source as NSString
        return FileStore.pageRanges(source).map { ns.substring(with: $0) }
    }

    /// 跨线程纯值类型分页增量同步 BM25F 索引，支持取消检查，避免长篇场景阻塞主线程。
    nonisolated static func syncBM25Index(
        _ base: ManuscriptIndex.IncrementalBM25Index,
        projectID: String,
        canReadByPage: Bool,
        bodyPageCount: Int,
        fileStore: FileStore,
        fallbackManuscript: String?,
        forceFallbackText: Bool = false,
        domainTerms: Set<String> = []
    ) throws -> ManuscriptIndex.IncrementalBM25Index {
        var index = base
        try Task.checkCancellation()
        let pages = loadManuscriptPages(
            projectID: projectID,
            canReadByPage: canReadByPage,
            bodyPageCount: bodyPageCount,
            fileStore: fileStore,
            fallbackManuscript: fallbackManuscript,
            forceFallbackText: forceFallbackText
        )
        var offset = 0
        for (pageIndex, page) in pages.enumerated() {
            try Task.checkCancellation()
            _ = index.updatePage(
                index: pageIndex,
                text: page,
                utf16Start: offset,
                domainTerms: domainTerms
            )
            offset += (page as NSString).length
        }
        index.removePages(from: pages.count)
        return index
    }

    /// 收集当前叙事状态启用实体的专名词典（姓名、别名、触发词），供 BM25F 按页缓存与查询共享。
    func narrativeDomainTerms() -> Set<String> {
        narrativeState?.currentState().domainTerms() ?? []
    }

    /// 增量同步分页 BM25F 索引并返回值拷贝，供无工具通道复用而跳过未改动页分词。
    func updatedBM25Index(for manuscriptText: String? = nil) -> ManuscriptIndex.IncrementalBM25Index {
        if let synced = try? Self.syncBM25Index(
            incrementalBM25,
            projectID: project.id,
            canReadByPage: canReadByPage,
            bodyPageCount: bodyPageCount,
            fileStore: store,
            fallbackManuscript: manuscriptText ?? (canReadByPage && bodyPageCount > 0 ? nil : manuscript),
            forceFallbackText: manuscriptText != nil,
            domainTerms: narrativeDomainTerms()
        ) {
            incrementalBM25 = synced
        }
        return incrementalBM25
    }

    /// 当前书稿的仿写模板，统一读写 `NarrativeState.preservedStyle`。
    var styleTemplate: String {
        narrativeState?.preservedStyle.styleTemplate ?? ""
    }

    func updateStyleTemplate(
        _ value: String,
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) {
        var workspace = ensureNarrativeState(settingsCorpusLibraries: settingsCorpusLibraries)
        guard workspace.preservedStyle.styleTemplate != value else { return }
        workspace.preservedStyle.styleTemplate = value
        noteNarrativeStateUpdated(workspace)
    }

    /// 将语料库变更同步至已挂载的 `NarrativeState.preservedStyle`。
    func syncCorpusLibrariesIntoNarrativeState(
        _ settingsCorpusLibraries: [CorpusLibrary]
    ) {
        guard !isNarrativeCorrupted, var workspace = narrativeState else { return }
        let exemplars = collectStyleExemplars(settingsCorpusLibraries: settingsCorpusLibraries)
        var nextStyle = workspace.preservedStyle
        if nextStyle.exemplars != exemplars {
            nextStyle.exemplars = exemplars
            nextStyle.centroidExemplar = exemplars.first
        }
        if nextStyle != workspace.preservedStyle {
            workspace.preservedStyle = nextStyle
            noteNarrativeStateUpdated(workspace)
        }
    }

    private func makeFreshNarrativeState(
        settingsCorpusLibraries: [CorpusLibrary],
        now: Date = Date()
    ) -> NarrativeState {
        let exemplars = collectStyleExemplars(settingsCorpusLibraries: settingsCorpusLibraries)
        let style = StyleDistillation(
            centroidExemplar: exemplars.first,
            exemplars: exemplars
        )
        var workspace = NarrativeState(
            storyGraph: StoryGraph.makeInitial(now: now),
            preservedStyle: style,
            hasLiveLedgers: true
        )
        try? workspace.synchronizeMaterializedHead()
        return workspace
    }

    private func collectStyleExemplars(
        settingsCorpusLibraries: [CorpusLibrary]
    ) -> [CorpusEntry] {
        let cleanTitle = project.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let bookLibraryName = cleanTitle.isEmpty ? "" : "本书节选 · \(cleanTitle)"
        var rawExemplars: [CorpusEntry] = payload.corpus
        for lib in settingsCorpusLibraries {
            guard lib.enabled else { continue }
            let matchesProjectID = !project.id.isEmpty && lib.projectID == project.id
            let matchesBookTitle = !bookLibraryName.isEmpty && lib.name == bookLibraryName
            if matchesProjectID || matchesBookTitle {
                rawExemplars.append(contentsOf: lib.entries)
            }
        }
        var seen = Set<String>()
        var exemplars: [CorpusEntry] = []
        for entry in rawExemplars {
            let trimmedText = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedText.isEmpty else { continue }
            let key = "\(entry.title)\u{1F}\(trimmedText)"
            guard seen.insert(key).inserted else { continue }
            exemplars.append(entry)
        }
        return exemplars
    }

    func invalidateReFoldBoundary(fromTurnIndex turnIndex: Int) {
        guard var workspace = narrativeState else { return }
        let before = workspace.reFoldBoundary
        workspace.reFoldBoundary.invalidate(fromTurnIndex: turnIndex)
        if workspace.reFoldBoundary != before {
            noteNarrativeStateUpdated(workspace)
        }
    }

    func scheduleNarrativeStateSave() {
        guard !isReadOnly, !isNarrativeCorrupted, !savesQuiesced, narrativeState != nil else { return }
        narrativeSaveChannel.schedule { [weak self] in
            self?.flushNarrativeStateSave()
        }
    }

    func saveNarrativeStateNow() throws {
        guard !isReadOnly, !isNarrativeCorrupted, !savesQuiesced, let narrativeState else { return }
        let hadInFlight = narrativeSaveChannel.isInFlight
        NarrativeStore.advanceWriteToken(for: project.id)
        narrativeSaveChannel.invalidateAndReset()
        do {
            try store.narrative.saveWorkspace(
                narrativeState,
                previous: hadInFlight ? nil : lastSavedNarrativeState,
                projectID: project.id
            )
            lastSavedNarrativeState = narrativeState
        } catch {
            if hadInFlight {
                lastSavedNarrativeState = nil
            }
            throw error
        }
    }

    func saveNarrativeStateAndWait() async {
        guard !isReadOnly, !isNarrativeCorrupted, !savesQuiesced, narrativeState != nil else { return }
        flushNarrativeStateSave()
        for _ in 0..<3 {
            if !narrativeSaveChannel.isInFlight { break }
            await narrativeSaveChannel.waitForCompletion()
        }
    }

    func flushNarrativeStateSave(bypassQuiesce: Bool = false) {
        guard !isReadOnly, !isNarrativeCorrupted, (!savesQuiesced || bypassQuiesce), let snapshot = narrativeState else { return }
        narrativeSaveChannel.cancelDebounce()

        guard !narrativeSaveChannel.isInFlight else {
            narrativeSaveChannel.enqueue()
            return
        }
        guard !snapshot.hasSameRevision(as: lastSavedNarrativeState) else {
            narrativeSaveChannel.resumeWaiters()
            return
        }

        let previous = lastSavedNarrativeState
        let projectID = project.id
        let store = self.store
        let generation = payloadSaveChannel.generation
        let narrativeGen = narrativeSaveChannel.beginInFlight()
        let writeToken = NarrativeStore.currentWriteToken(for: projectID)

        Task { [weak self] in
            let writeError: Error? = await Task.detached(priority: .utility) {
                do {
                    try store.narrative.saveWorkspace(
                        snapshot,
                        previous: previous,
                        projectID: projectID,
                        expectedWriteToken: writeToken
                    )
                    return nil
                } catch {
                    return error
                }
            }.value
            self?.finishNarrativeSave(
                snapshot: snapshot,
                error: writeError,
                generation: generation,
                narrativeGeneration: narrativeGen
            )
        }
    }

    private func finishNarrativeSave(
        snapshot: NarrativeState,
        error: Error?,
        generation: Int,
        narrativeGeneration: Int
    ) {
        guard payloadSaveChannel.generation == generation,
              narrativeSaveChannel.generation == narrativeGeneration
        else { return }
        narrativeSaveChannel.endInFlight()
        if let error {
            narrativeSaveChannel.clearQueued()
            onSaveError?("叙事状态保存失败：\(error.localizedDescription)")
            return
        }
        lastSavedNarrativeState = snapshot
        if !savesQuiesced, narrativeSaveChannel.takeFlag() {
            flushNarrativeStateSave()
        }
    }

}
