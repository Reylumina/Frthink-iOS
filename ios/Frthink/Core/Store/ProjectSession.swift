import Foundation
import Observation

/// 单个书项目的编辑态。
///
/// 负责三项核心职责：持有内存中的项目 Payload、防抖持久化状态变更、提供对话事务级原子操作。
/// 模型调用与提示词组装逻辑由各 Feature 模块实现，本类不包含业务生成逻辑。
@MainActor
@Observable
final class ProjectSession {
    var project: Project
    var payload: ProjectPayload
    var sourceText: String
    var translations: [TranslationSegment]
    /// 叙事工作区：从项目独立加密目录惰性挂载，与既有防抖存储互不干扰。
    var narrativeWorkspace: NarrativeWorkspace?
    /// 叙事工作区变更版本号，供轻量视图与详情页感知最新提交而不拷全量状态。
    private(set) var narrativeRevision = 0
    /// 有未落盘的改动时为 true，UI 可以显示「保存中」。
    private(set) var isDirty = false
    /// 解密/解码失败时只读打开；所有保存入口直接返回，避免覆盖原文件。
    private(set) var isReadOnly = false
    /// 叙事工作区磁盘状态损坏时阻止自动落盘覆盖，需用户显式重置或覆盖导入后才恢复写入。
    private(set) var isNarrativeCorrupted = false

    /// 正文被「结构性地」改过几次（插入、撤销、导入替换）。
    ///
    /// 用户逐字输入通过 `updateManuscript` 处理，视为内部改动：正文编辑器自身为输入源，
    /// 无需重新回灌文本。插入、撤销及导入正文属于外部变更，编辑器需整体替换文本内容。
    /// 采用版本计数而非字符串全量比对，避免大体量文本在视图重绘时产生不必要的等值比较开销。
    private(set) var manuscriptRevision = 0

    /// 正文字数缓存。
    ///
    /// `String.count` 时间复杂度为 O(n)，大文本高频求值会阻塞主线程。
    /// 字数统计结合章节扫描在后台异步计算，界面读取缓存值（允许至多一个防抖周期的微小滞后）。
    private(set) var manuscriptCharacterCount: Int

    private let store: FileStore
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var sourceSaveTask: Task<Void, Never>?
    @ObservationIgnored private var sourceSaveInFlight = false
    @ObservationIgnored private var sourceSaveWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var narrativeSaveTask: Task<Void, Never>?
    @ObservationIgnored private var narrativeSaveInFlight = false
    @ObservationIgnored private var narrativeSaveQueued = false
    @ObservationIgnored private var narrativeSaveWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var lastSavedNarrativeWorkspace: NarrativeWorkspace?
    @ObservationIgnored private var incrementalBM25 = ManuscriptIndex.IncrementalBM25Index()
    /// 同一时间只允许一次编码/写盘，避免多个编码任务并发抢占 CPU 与内存峰值导致输入或滚动卡顿。
    private enum SaveKind: Equatable {
        /// 只写正文页和 body.meta，payload.json 不动。
        case bodyOnly
        /// 只写 payload.json（生成期检查点）：不含正文页，也不再带整份正文。
        case payloadOnly
        /// 正文页、body.meta 与 payload.json 都写。
        case all
    }

    @ObservationIgnored private var saveInFlight = false
    /// 外部要整体替换磁盘内容（导入覆盖）期间暂停一切保存。
    ///
    /// 仅在 `quiesceSaves()` 中标记：当内存旧数据与磁盘新数据并存时，
    /// 避免防抖保存将磁盘上的导入结果误覆盖。
    @ObservationIgnored private var savesQuiesced = false
    /// 等当前写盘结束的调用方（导入覆盖前必须等它落完）。
    @ObservationIgnored private var saveCompletionWaiters: [CheckedContinuation<Void, Never>] = []
    /// 下一次落盘的范围；打字默认只写正文。
    @ObservationIgnored private var nextSaveKind: SaveKind = .all
    /// 当前写盘结束后要补写的内容；没有就是 nil。
    @ObservationIgnored private var queuedSaveKind: SaveKind?
    /// 章节扫描的防抖任务。
    @ObservationIgnored private var chapterScanTask: Task<Void, Never>?
    /// 章节扫描的代号。后发起的扫描结果才允许写回，避免慢任务覆盖新书。
    @ObservationIgnored private var chapterScanGeneration = 0
    /// 叙事工作区保存代号：`saveNarrativeWorkspaceNow` 或 `replaceLoadedState` 递增后，旧后台保存不得回写状态。
    @ObservationIgnored private var narrativeSaveGeneration = 0
    /// 保存代号：replaceLoadedState 递增后，旧后台保存任务不得回写当前会话状态。
    @ObservationIgnored private var saveGeneration = 0
    /// 防抖窗口。正文是边打边存的，2 秒足够合并连续输入，也给背景编码留出空档。
    private let debounceInterval: Duration = .seconds(2)
    /// 正文密文是否已解密进内存。打开书时只读 body.meta，编辑/阅读/请求时才置 true。
    @ObservationIgnored private var bodyLoaded: Bool
    /// 正文有未落盘的改动。
    private var bodyDirty = false
    /// 上一次成功写盘的正文快照，用来只重写变化页。
    private var lastSavedManuscript: String?
    /// 保存时落下的块索引；阅读页按块取页，不必拼全文。
    @ObservationIgnored private(set) var bodyBlocks: [BodyBlock]?
    @ObservationIgnored private(set) var bodyPageCount = 0
    @ObservationIgnored private(set) var bodyUTF16Length = 0
    @ObservationIgnored private(set) var bodyPageStartOffsets: [Int] = []

    /// 编辑器窗口状态：仅保留正文末尾指定页数，起止均对齐分页边界。
    /// 避免编辑与保存时将全量文本加载至内存。
    @ObservationIgnored private var editorWindow: EditorWindowState?

    private struct EditorWindowState {
        var startPage: Int
        var start: Int
        var text: String
        var prefixCharacterCount: Int
        var totalLength: Int
    }

    var isWindowEditing: Bool { editorWindow != nil }

    /// 窗口在全文中的 UTF-16 起点；window 模式下光标要按它换算。
    var editorWindowStart: Int { editorWindow?.start ?? 0 }

    /// 全屏编辑器使用的正文。窗口存在时只返回尾部窗口。
    var editorText: String {
        if let editorWindow { return editorWindow.text }
        return manuscript
    }

    /// 窗口模式下全文 UTF-16 长度。
    var editorLength: Int {
        if let editorWindow { return editorWindow.totalLength }
        return manuscriptLength
    }

    func editorLocalCursor(_ global: Int) -> Int {
        guard let editorWindow else { return global }
        return min(max(global - editorWindow.start, 0), (editorWindow.text as NSString).length)
    }

    func editorGlobalCursor(_ local: Int) -> Int {
        guard let editorWindow else { return local }
        return editorWindow.start + local
    }

    /// 进入全屏编辑前只解密尾部两页。旧书没有页信息时回退全文。
    func beginWindowedEditing() {
        guard editorWindow == nil, !bodyLoaded else { return }
        guard let meta = store.loadBodyMeta(project.id),
              let pageCount = meta.pageCount,
              pageCount > 0,
              let blocks = meta.blocks,
              !blocks.isEmpty
        else {
            loadManuscriptIfNeeded()
            return
        }
        let pageSize = meta.pageSize ?? FileStore.bodyPageSize
        let startPage = max(0, pageCount - 2)
        let start = (meta.pageStartOffsets?.indices.contains(startPage) == true)
            ? meta.pageStartOffsets![startPage]
            : startPage * pageSize
        guard let text = loadBodyPageRange(startPage..<pageCount) else {
            loadManuscriptIfNeeded()
            return
        }
        let length = (text as NSString).length
        guard !text.isEmpty, start + length == meta.utf16Length else {
            loadManuscriptIfNeeded()
            return
        }
        editorWindow = EditorWindowState(
            startPage: startPage,
            start: start,
            text: text,
            prefixCharacterCount: max(0, meta.characterCount - text.count),
            totalLength: meta.utf16Length
        )
        manuscriptCharacterCount = meta.characterCount
    }

    func updateEditorText(_ text: String) {
        guard var window = editorWindow else {
            updateManuscript(text)
            return
        }
        let previousText = window.text
        window.text = text
        window.totalLength = window.start + (text as NSString).length
        editorWindow = window
        adjustOffsetsForManuscriptEdit(oldText: previousText, newText: text, baseOffset: window.start)
        bodyDirty = true
        manuscriptCharacterCount = window.prefixCharacterCount + text.count
        scheduleBodySave()
    }

    /// 章节跳到窗口之前时，把窗口起点扩到目标页；终点仍是书末。
    func reloadEditorWindow(containing offset: Int) {
        guard let current = editorWindow,
              let meta = store.loadBodyMeta(project.id),
              let pageCount = meta.pageCount,
              pageCount > 0
        else {
            beginWindowedEditing()
            return
        }
        let pageSize = meta.pageSize ?? FileStore.bodyPageSize
        let targetPage = min(max(0, offset / pageSize), pageCount - 1)
        guard targetPage < current.startPage else { return }
        // 只从磁盘补读前面新增的页，保留当前窗口里尚未落盘的编辑内容。
        guard let earlierText = loadBodyPageRange(targetPage..<current.startPage) else { return }
        let combined = earlierText + current.text
        let earlierUTF16 = (earlierText as NSString).length
        let newStart = max(0, current.start - earlierUTF16)
        let newTotalLength = newStart + (combined as NSString).length
        editorWindow = EditorWindowState(
            startPage: targetPage,
            start: newStart,
            text: combined,
            prefixCharacterCount: max(0, current.prefixCharacterCount - earlierText.count),
            totalLength: newTotalLength
        )
        // 窗口文本内容更新，通知编辑器重新加载。
        manuscriptRevision += 1
    }

    /// 编辑器退出时扫一遍窗口里的章节；全文不拼回来。
    func finishWindowEditing() {
        guard let window = editorWindow else { return }
        let snapshot = window.text
        let windowStart = window.start
        chapterScanGeneration &+= 1
        let token = chapterScanGeneration
        Task { [weak self] in
            let scanned = await Task.detached(priority: .utility) {
                ChapterScanner.scan(snapshot)
            }.value
            guard let self,
                  self.chapterScanGeneration == token,
                  self.editorWindow?.text == snapshot
            else { return }
            let prefix = self.payload.chapters.filter { $0.location < windowStart }
            let shifted = scanned.map {
                Chapter(title: $0.title, location: $0.location + windowStart)
            }
            self.payload.chapters = prefix + shifted
            self.scheduleBodySave()
        }
    }

    /// 外部需要整本正文时，只补读窗口之前的分页并拼回全文，避免与 `saveBodyWindow` 争抢磁盘全本读取。
    private func collapseEditorWindow() {
        guard let window = editorWindow else { return }
        let prefix: String
        if window.startPage > 0 {
            guard let loadedPrefix = loadBodyPageRange(0..<window.startPage) else {
                isReadOnly = true
                onSaveError?("正文前序分页读取失败，已切换只读以防止数据覆盖")
                return
            }
            prefix = loadedPrefix
        } else {
            prefix = ""
        }
        let full = prefix + window.text
        payload.manuscript = full
        bodyLoaded = true
        bodyDirty = true
        editorWindow = nil
        lastSavedManuscript = nil
        manuscriptCharacterCount = full.count
        // 退出窗口模式后绑定数据源切回全文，通知 UITextView 重新加载内容。
        manuscriptRevision += 1
        scheduleBodySave()
    }

    /// 阅读页分页来源是否可用。一旦正在窗口编辑、待落盘或刚进入全文态就回退全文，
    /// 避免拿旧块索引去切正在重写的新页。
    var canReadByPage: Bool {
        !bodyLoaded
            && editorWindow == nil
            && !bodyDirty
            && !saveInFlight
            && bodyPageCount > 0
            && !(bodyBlocks?.isEmpty ?? true)
    }

    /// 阅读页单页解密。只在主线程、按需调用。
    func bodyPage(_ index: Int) -> String? {
        store.loadBodyPage(project.id, index: index)
    }

    func pageStartOffset(for pageIndex: Int) -> Int {
        if bodyPageStartOffsets.indices.contains(pageIndex) {
            return bodyPageStartOffsets[pageIndex]
        }
        return max(0, pageIndex) * FileStore.bodyPageSize
    }

    init(
        project: Project,
        payload: ProjectPayload,
        source: String,
        translations: [TranslationSegment],
        store: FileStore,
        readOnly: Bool = false
    ) {
        self.project = project
        self.payload = payload
        self.sourceText = source
        self.translations = translations
        self.store = store
        self.isReadOnly = readOnly
        self.bodyLoaded = !payload.manuscript.isEmpty
        self.lastSavedManuscript = bodyLoaded ? payload.manuscript : nil
        self.manuscriptCharacterCount = payload.manuscript.isEmpty
            ? (project.bodyCharacterCount ?? 0)
            : payload.manuscript.count
        // 旧 project.json 没有正文字段时，用 body.meta 补齐（不碰正文密文）。
        // 块索引/页数也在这里读出来，阅读页打开时直接用。
        let meta = store.loadBodyMeta(project.id)
        self.bodyBlocks = meta?.blocks
        self.bodyPageCount = meta?.pageCount ?? 0
        self.bodyUTF16Length = meta?.utf16Length ?? project.bodyUTF16Length ?? 0
        self.bodyPageStartOffsets = meta?.pageStartOffsets ?? []
        if payload.manuscript.isEmpty, let meta {
            self.manuscriptCharacterCount = meta.characterCount
            self.project.bodyCharacterCount = meta.characterCount
            self.project.bodyUTF16Length = meta.utf16Length
        }
        // 若上次进程在生成中途异常退出：将断点状态转换为明确的中断标记。
        _ = self.payload.recoverInterruptedGeneration()
        // 章节信息属于派生索引，缺失时置于后台异步扫描补齐，避免阻塞会话初始化。
        if payload.chapters.isEmpty, !payload.manuscript.isEmpty {
            scanChaptersIfNeeded(payload.manuscript)
        }
        switch store.narrative.loadWorkspaceState(projectID: project.id) {
        case .loaded(let workspace):
            self.narrativeWorkspace = workspace
            self.lastSavedNarrativeWorkspace = workspace
            self.isNarrativeCorrupted = false
        case .corrupted:
            self.narrativeWorkspace = nil
            self.lastSavedNarrativeWorkspace = nil
            self.isNarrativeCorrupted = true
        case .missing:
            self.narrativeWorkspace = nil
            self.lastSavedNarrativeWorkspace = nil
            self.isNarrativeCorrupted = false
        }
    }

    // MARK: - 叙事工作区

    private var hasUnsavedNarrativeWorkspace: Bool {
        guard let current = narrativeWorkspace else { return false }
        return !current.hasSameRevision(as: lastSavedNarrativeWorkspace)
    }

    var hasPendingNarrativeSave: Bool {
        narrativeSaveTask != nil
            || narrativeSaveInFlight
            || hasUnsavedNarrativeWorkspace
    }

    @discardableResult
    func ensureNarrativeWorkspace(
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) -> NarrativeWorkspace {
        if let narrativeWorkspace {
            return narrativeWorkspace
        }
        let (workspace, _) = LegacyArchiveImporter.importFromPayload(
            payload,
            projectID: project.id,
            projectTitle: project.title,
            settingsCorpusLibraries: settingsCorpusLibraries
        )
        self.narrativeWorkspace = workspace
        self.narrativeRevision &+= 1
        return workspace
    }

    /// 标记叙事工作区已变更，按需立即落盘或走防抖后台增量写盘。
    func noteNarrativeWorkspaceUpdated(
        _ workspace: NarrativeWorkspace,
        persistSynchronously: Bool = false
    ) {
        self.narrativeWorkspace = workspace
        narrativeRevision &+= 1
        if persistSynchronously {
            try? saveNarrativeWorkspaceNow()
        } else {
            scheduleNarrativeWorkspaceSave()
        }
    }

    @discardableResult
    func commitNarrativeDelta(
        _ delta: PlotNodeDelta,
        summary _: String,
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) throws -> MaterializedNarrativeState {
        var workspace = ensureNarrativeWorkspace(settingsCorpusLibraries: settingsCorpusLibraries)
        let sourceNodeID = workspace.storyGraph.headNodeID
        let state = workspace.applyLedgerDelta(delta, sourceNodeID: sourceNodeID)
        noteNarrativeWorkspaceUpdated(workspace)
        return state
    }

    func checkoutNarrativeNode(
        _ nodeID: String,
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) throws {
        var workspace = ensureNarrativeWorkspace(settingsCorpusLibraries: settingsCorpusLibraries)
        _ = try workspace.checkoutBranch(to: nodeID)
        noteNarrativeWorkspaceUpdated(workspace)
    }

    func setActivePOVCharacter(
        _ entityID: String?,
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) {
        var workspace = ensureNarrativeWorkspace(settingsCorpusLibraries: settingsCorpusLibraries)
        guard workspace.activePOVCharacterID != entityID else { return }
        workspace.activePOVCharacterID = entityID
        noteNarrativeWorkspaceUpdated(workspace)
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
        var workspace = ensureNarrativeWorkspace(settingsCorpusLibraries: settingsCorpusLibraries)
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
        noteNarrativeWorkspaceUpdated(workspace)
    }

    func saveEntityPage(
        _ page: EntityPage,
        isReplacement: Bool = true,
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) {
        var workspace = ensureNarrativeWorkspace(settingsCorpusLibraries: settingsCorpusLibraries)
        let delta = isReplacement
            ? PlotNodeDelta(entityPageReplacements: [page])
            : PlotNodeDelta(entityPageUpserts: [page])
        workspace.applyLedgerDelta(delta, sourceNodeID: workspace.storyGraph.headNodeID)
        noteNarrativeWorkspaceUpdated(workspace)
    }

    func deleteEntityPage(
        id: String,
        settingsCorpusLibraries: [CorpusLibrary] = []
    ) {
        var workspace = ensureNarrativeWorkspace(settingsCorpusLibraries: settingsCorpusLibraries)
        if workspace.deleteEntityPage(id: id) {
            noteNarrativeWorkspaceUpdated(workspace)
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
        guard var workspace = narrativeWorkspace,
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
        noteNarrativeWorkspaceUpdated(workspace)
        return previousSnapshot
    }

    /// 撤销撤回或回退时完整还原剧情图谱与支线三账本，并保留全局实体档案与全局规则的当前状态。
    func restoreStoryRollback(_ snapshot: StoryRollbackSnapshot) {
        var workspace = ensureNarrativeWorkspace()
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
        noteNarrativeWorkspaceUpdated(workspace)
    }

    func restoreStoryGraph(_ graph: StoryGraph) {
        var workspace = ensureNarrativeWorkspace()
        workspace.storyGraph = graph
        workspace.realignBranchLedgersToHead()
        noteNarrativeWorkspaceUpdated(workspace)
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

    /// 跨线程纯值类型分页增量同步 BM25 索引，避免长篇场景阻塞主线程。
    nonisolated static func syncBM25Index(
        _ base: ManuscriptIndex.IncrementalBM25Index,
        projectID: String,
        canReadByPage: Bool,
        bodyPageCount: Int,
        fileStore: FileStore,
        fallbackManuscript: String?,
        forceFallbackText: Bool = false
    ) -> ManuscriptIndex.IncrementalBM25Index {
        var index = base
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
            _ = index.updatePage(index: pageIndex, text: page, utf16Start: offset)
            offset += (page as NSString).length
        }
        index.removePages(from: pages.count)
        return index
    }

    /// 增量同步分页 BM25 索引并返回值拷贝，供无工具通道复用而跳过未改动页分词。
    func updatedBM25Index(for manuscriptText: String? = nil) -> ManuscriptIndex.IncrementalBM25Index {
        incrementalBM25 = Self.syncBM25Index(
            incrementalBM25,
            projectID: project.id,
            canReadByPage: canReadByPage,
            bodyPageCount: bodyPageCount,
            fileStore: store,
            fallbackManuscript: manuscriptText ?? (canReadByPage && bodyPageCount > 0 ? nil : manuscript),
            forceFallbackText: manuscriptText != nil
        )
        return incrementalBM25
    }

    /// 将世界书流程更新后的文风、人物与长期规则委托给导出导入层增量并入已挂载的 `NarrativeWorkspace`。
    func syncWorldChangesIntoNarrativeWorkspace(
        settingsCorpusLibraries: [CorpusLibrary] = [],
        syncLegacyCharacters: Bool = false,
        syncLongTermRules: Bool = false
    ) {
        guard var workspace = narrativeWorkspace else { return }
        let changed = LegacyArchiveImporter.syncWorldChanges(
            from: payload,
            projectID: project.id,
            projectTitle: project.title,
            settingsCorpusLibraries: settingsCorpusLibraries,
            syncLegacyCharacters: syncLegacyCharacters,
            syncLongTermRules: syncLongTermRules,
            into: &workspace
        )
        if changed {
            noteNarrativeWorkspaceUpdated(workspace)
        }
    }

    private func invalidateReFoldBoundary(fromTurnIndex turnIndex: Int) {
        guard var workspace = narrativeWorkspace else { return }
        let before = workspace.reFoldBoundary
        workspace.reFoldBoundary.invalidate(fromTurnIndex: turnIndex)
        if workspace.reFoldBoundary != before {
            noteNarrativeWorkspaceUpdated(workspace)
        }
    }

    func scheduleNarrativeWorkspaceSave() {
        guard !isReadOnly, !isNarrativeCorrupted, !savesQuiesced, narrativeWorkspace != nil else { return }
        narrativeSaveTask?.cancel()
        narrativeSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.flushNarrativeWorkspaceSave()
        }
    }

    func saveNarrativeWorkspaceNow() throws {
        guard !isReadOnly, !isNarrativeCorrupted, !savesQuiesced, let narrativeWorkspace else { return }
        narrativeSaveTask?.cancel()
        narrativeSaveTask = nil
        narrativeSaveQueued = false
        let hadInFlight = narrativeSaveInFlight
        NarrativeStore.advanceWriteToken(for: project.id)
        narrativeSaveGeneration &+= 1
        defer {
            narrativeSaveInFlight = false
            resumeNarrativeSaveWaiters()
        }
        do {
            try store.narrative.saveWorkspace(
                narrativeWorkspace,
                previous: hadInFlight ? nil : lastSavedNarrativeWorkspace,
                projectID: project.id
            )
            lastSavedNarrativeWorkspace = narrativeWorkspace
        } catch {
            if hadInFlight {
                lastSavedNarrativeWorkspace = nil
            }
            throw error
        }
    }

    func saveNarrativeWorkspaceAndWait() async {
        guard !isReadOnly, !isNarrativeCorrupted, !savesQuiesced, narrativeWorkspace != nil else { return }
        flushNarrativeWorkspaceSave()
        for _ in 0..<3 {
            if !narrativeSaveInFlight { break }
            await waitForNarrativeSaveCompletion()
        }
    }

    private func flushNarrativeWorkspaceSave(bypassQuiesce: Bool = false) {
        guard !isReadOnly, !isNarrativeCorrupted, (!savesQuiesced || bypassQuiesce), let snapshot = narrativeWorkspace else { return }
        narrativeSaveTask?.cancel()
        narrativeSaveTask = nil

        guard !narrativeSaveInFlight else {
            narrativeSaveQueued = true
            return
        }
        guard !snapshot.hasSameRevision(as: lastSavedNarrativeWorkspace) else {
            resumeNarrativeSaveWaiters()
            return
        }

        narrativeSaveInFlight = true
        let previous = lastSavedNarrativeWorkspace
        let projectID = project.id
        let store = self.store
        let generation = saveGeneration
        let narrativeGen = narrativeSaveGeneration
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
        snapshot: NarrativeWorkspace,
        error: Error?,
        generation: Int,
        narrativeGeneration: Int
    ) {
        guard saveGeneration == generation, narrativeSaveGeneration == narrativeGeneration else { return }
        narrativeSaveInFlight = false
        resumeNarrativeSaveWaiters()
        if let error {
            narrativeSaveQueued = false
            onSaveError?("叙事工作区保存失败：\(error.localizedDescription)")
            return
        }
        lastSavedNarrativeWorkspace = snapshot
        if !savesQuiesced, narrativeSaveQueued {
            narrativeSaveQueued = false
            flushNarrativeWorkspaceSave()
        }
    }

    private func waitForNarrativeSaveCompletion() async {
        guard narrativeSaveInFlight else { return }
        await withCheckedContinuation { continuation in
            narrativeSaveWaiters.append(continuation)
        }
    }

    private func resumeNarrativeSaveWaiters() {
        guard !narrativeSaveWaiters.isEmpty else { return }
        let waiters = narrativeSaveWaiters
        narrativeSaveWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    // MARK: - 落盘

    /// 落盘失败时通知外层。`AppStore` 在创建会话时接到全局错误条：
    /// 磁盘满/写入失败不能静默把「保存中」熄掉，让用户误以为已保存。
    @ObservationIgnored var onSaveError: ((String) -> Void)?

    /// 正文是否已解密进内存。
    var isManuscriptLoaded: Bool { bodyLoaded }

    /// 按需解密正文。打开书时不会调用；编辑器、阅读器、拼提示词前调用。
    func loadManuscriptIfNeeded() {
        if editorWindow != nil {
            collapseEditorWindow()
            return
        }
        guard !bodyLoaded else { return }
        let text: String
        switch store.loadBodyResult(project.id) {
        case .loaded(let doc):
            text = doc.text
        case .missing:
            text = payload.manuscript
        case .corrupted:
            isReadOnly = true
            onSaveError?("「\(project.title)」的正文无法解密或页文件缺失，已按只读打开，当前修改不会写回磁盘。")
            return
        }
        payload.manuscript = text
        bodyLoaded = true
        manuscriptCharacterCount = text.count
        if payload.chapters.isEmpty, !text.isEmpty {
            scanChaptersIfNeeded(text)
        }
    }

    /// 正文文本。首次访问会同步解密；视图层应优先在 task/action 里调用。
    var manuscript: String {
        loadManuscriptIfNeeded()
        return payload.manuscript
    }

    /// 正文 UTF-16 长度。正文未加载时读项目元数据，不碰密文。
    var manuscriptLength: Int {
        if let editorWindow { return editorWindow.totalLength }
        if bodyLoaded { return (payload.manuscript as NSString).length }
        return bodyUTF16Length
    }

    func scheduleSave() {
        guard !isReadOnly, !savesQuiesced else { return }
        nextSaveKind = .all
        scheduleSaveTask()
    }

    /// 只保存正文/章节，不重写 payload.json。逐字编辑走这里。
    private func scheduleBodySave() {
        guard !isReadOnly, !savesQuiesced else { return }
        // 如果已经排了一次全量保存，不能被降级成只写正文。
        scheduleSaveTask()
    }

    /// 生成期检查点：只重写 payload.json 里新收的增量与生成标记。
    ///
    /// 不走 `.all`：正文页没变，`payload.manuscript` 还在内存里；每 3 秒把
    /// 56 万字正文重新编码一遍纯属浪费。正文有未落盘的改动时才升级成全量。
    func scheduleGenerationCheckpoint() {
        guard !isReadOnly, !savesQuiesced else { return }
        if nextSaveKind == .all || bodyDirty || editorWindow != nil {
            nextSaveKind = .all
        } else {
            nextSaveKind = .payloadOnly
        }
        scheduleSaveTask()
    }

    private func scheduleSaveTask() {
        guard !savesQuiesced else { return }
        isDirty = true
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.debounceInterval)
            guard !Task.isCancelled else { return }
            self.flushSave()
        }
    }

    func saveNow() {
        guard !isReadOnly, !savesQuiesced else { return }
        nextSaveKind = .all
        flushSave()
    }

    /// 落盘并等写盘真正结束。
    ///
    /// `saveNow()` 只负责起后台写盘；导出、退后台、切书这些「接下来要读磁盘」
    /// 的路径必须等它落完，否则会读到上一版内容。
    func saveNowAndWait() async {
        guard !isReadOnly, !savesQuiesced else { return }
        nextSaveKind = .all
        flushSave()
        // 写盘期间可能又排了下一轮（编辑仍在继续）：最多再等两轮。
        for _ in 0..<3 {
            await waitForSaveCompletion()
            if !saveInFlight { break }
        }
        await waitForSourceSaveCompletion()
        await saveNarrativeWorkspaceAndWait()
    }

    /// 导入覆盖同名书之前调用：停掉挂起保存，等正在进行的写盘结束。
    ///
    /// 返回后没有挂起保存、也没有进行中的写盘。在 `resumeSaving()` 或
    /// `replaceLoadedState(...)` 之前，任何编辑都只留在内存，不落盘。
    /// 挂起的编辑会先落一次盘：导入失败时用户刚打的字不能丢。
    func quiesceSaves() async {
        saveTask?.cancel()
        saveTask = nil
        sourceSaveTask?.cancel()
        sourceSaveTask = nil
        narrativeSaveTask?.cancel()
        narrativeSaveTask = nil
        queuedSaveKind = nil
        narrativeSaveQueued = false
        savesQuiesced = true
        while saveInFlight || sourceSaveInFlight || narrativeSaveInFlight {
            await waitForSaveCompletion()
            await waitForSourceSaveCompletion()
            await waitForNarrativeSaveCompletion()
        }
        if !isReadOnly, isDirty {
            nextSaveKind = .all
            flushSave(bypassQuiesce: true)
        }
        if !isReadOnly, !isNarrativeCorrupted, hasUnsavedNarrativeWorkspace {
            flushNarrativeWorkspaceSave(bypassQuiesce: true)
        }
        while saveInFlight || sourceSaveInFlight || narrativeSaveInFlight {
            await waitForSaveCompletion()
            await waitForSourceSaveCompletion()
            await waitForNarrativeSaveCompletion()
        }
        queuedSaveKind = nil
        narrativeSaveQueued = false
        nextSaveKind = .bodyOnly
        isDirty = false
    }

    private func waitForSourceSaveCompletion() async {
        guard sourceSaveInFlight else { return }
        await withCheckedContinuation { continuation in
            sourceSaveWaiters.append(continuation)
        }
    }

    private func resumeSourceSaveWaiters() {
        guard !sourceSaveWaiters.isEmpty else { return }
        let waiters = sourceSaveWaiters
        sourceSaveWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func waitForSaveCompletion() async {
        guard saveInFlight else { return }
        await withCheckedContinuation { continuation in
            saveCompletionWaiters.append(continuation)
        }
    }

    /// 这本书没有被导入覆盖（或写盘失败回滚）时恢复保存。
    func resumeSaving() {
        savesQuiesced = false
    }

    private func resumeSaveWaiters() {
        guard !saveCompletionWaiters.isEmpty else { return }
        let waiters = saveCompletionWaiters
        saveCompletionWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// 两类范围合并：相同就保持，不同就升级成全量。
    private static func merge(_ lhs: SaveKind?, _ rhs: SaveKind) -> SaveKind {
        guard let lhs, lhs != rhs else { return lhs ?? rhs }
        return .all
    }

    /// 两段正文从哪一页开始不同；只在后台写盘时调用。
    private nonisolated static func changedPageIndex(previous: String?, current: String) -> Int {
        guard let previous else { return 0 }
        let old = previous as NSString
        let new = current as NSString
        let shared = min(old.length, new.length)
        var index = 0
        while index < shared, old.character(at: index) == new.character(at: index) {
            index += 1
        }
        if index > 0, index < shared {
            let next = new.character(at: index)
            if next >= 0xDC00, next <= 0xDFFF { index -= 1 }
        }
        return index / FileStore.bodyPageSize
    }

    private func flushSave(bypassQuiesce: Bool = false) {
        guard !isReadOnly, (!savesQuiesced || bypassQuiesce) else { return }
        saveTask?.cancel()
        saveTask = nil

        let kind = nextSaveKind
        nextSaveKind = .bodyOnly

        // 上一次编码还没结束时不要并排再起一个，只记一个“待保存”。
        // 完成后用最新 payload 再写一次，保证最后一次修改一定落盘。
        guard !saveInFlight else {
            queuedSaveKind = Self.merge(queuedSaveKind, kind)
            return
        }
        saveInFlight = true

        // 正文没加载过、也没改过，就不要拿空串覆盖正文页。
        // payload-only 检查点不碰正文页，也不去动 bodyDirty 标记。
        let windowSnapshot = kind == .payloadOnly ? nil : editorWindow
        let bodySnapshot: String? = (kind == .payloadOnly || windowSnapshot != nil)
            ? nil
            : ((bodyLoaded || bodyDirty) ? payload.manuscript : nil)
        let hadBodyDirty = bodyDirty
        let generation = saveGeneration
        if kind != .payloadOnly {
            bodyDirty = false
        }

        project.updatedAt = Date()
        project.revision += 1
        let baseProjectSnapshot = project
        // payload 是值类型，拷一份丢后台去编码写盘。整份 JSON 编码 56 万字的正文
        // 在主线程做会掉帧，这活儿不该占 UI 线程。
        let payloadSnapshot = payload
        // 仅写检查点时若正文页已独立落盘，则裁掉 payload 中的 manuscript 避免重复序列化。
        let stripsBody = kind == .payloadOnly
            && !payloadSnapshot.manuscript.isEmpty
            && (bodyPageCount > 0 || lastSavedManuscript != nil)
        let store = self.store
        let previousManuscript = lastSavedManuscript
        // 先保留 dirty，等编码真正结束再清；期间界面显示“保存中”是对的。
        Task.detached(priority: .utility) { [weak self] in
            let writeResult = Self.performDiskWrite(
                store: store,
                kind: kind,
                baseProject: baseProjectSnapshot,
                payloadSnapshot: payloadSnapshot,
                windowSnapshot: windowSnapshot,
                bodySnapshot: bodySnapshot,
                previousManuscript: previousManuscript,
                stripsBody: stripsBody
            )
            await MainActor.run {
                self?.finishFlushSave(
                    writeResult: writeResult,
                    bodySnapshot: bodySnapshot,
                    hadBodyDirty: hadBodyDirty,
                    generation: generation
                )
            }
        }
    }

    private struct FlushWriteResult {
        var computedBodyChars: Int?
        var computedBodyUTF16: Int?
        var savedBody: Bool
        var savedMeta: FileStore.BodyMeta?
        var firstError: Error?
    }

    private nonisolated static func performDiskWrite(
        store: FileStore,
        kind: SaveKind,
        baseProject: Project,
        payloadSnapshot: ProjectPayload,
        windowSnapshot: EditorWindowState?,
        bodySnapshot: String?,
        previousManuscript: String?,
        stripsBody: Bool
    ) -> FlushWriteResult {
        var projectSnapshot = baseProject
        var result = FlushWriteResult(savedBody: false)
        if kind != .payloadOnly {
            if let windowSnapshot {
                let chars = windowSnapshot.prefixCharacterCount + windowSnapshot.text.count
                result.computedBodyChars = chars
                result.computedBodyUTF16 = windowSnapshot.totalLength
                projectSnapshot.bodyCharacterCount = chars
                projectSnapshot.bodyUTF16Length = windowSnapshot.totalLength
            } else if let bodySnapshot {
                let chars = bodySnapshot.count
                let utf16 = (bodySnapshot as NSString).length
                result.computedBodyChars = chars
                result.computedBodyUTF16 = utf16
                projectSnapshot.bodyCharacterCount = chars
                projectSnapshot.bodyUTF16Length = utf16
            }
        }
        do { try store.saveProject(projectSnapshot) } catch {
            result.firstError = result.firstError ?? error
        }
        if let windowSnapshot {
            do {
                try store.saveBodyWindow(
                    windowSnapshot.text,
                    startPage: windowSnapshot.startPage,
                    windowStart: windowSnapshot.start,
                    prefixCharacterCount: windowSnapshot.prefixCharacterCount,
                    chapters: payloadSnapshot.chapters,
                    projectID: projectSnapshot.id
                )
                result.savedBody = true
                result.savedMeta = store.loadBodyMeta(projectSnapshot.id)
            } catch {
                result.firstError = result.firstError ?? error
            }
        } else if let bodySnapshot {
            let fromPage = changedPageIndex(previous: previousManuscript, current: bodySnapshot)
            do {
                try store.saveBody(
                    bodySnapshot,
                    chapters: payloadSnapshot.chapters,
                    projectID: projectSnapshot.id,
                    changedFromPage: fromPage
                )
                result.savedBody = true
            } catch {
                result.firstError = result.firstError ?? error
            }
        }
        if kind == .all || kind == .payloadOnly {
            do {
                var payloadForDisk = payloadSnapshot
                if stripsBody { payloadForDisk.manuscript = "" }
                try store.savePayload(payloadForDisk, projectID: projectSnapshot.id)
            } catch {
                result.firstError = result.firstError ?? error
            }
        }
        return result
    }

    private func finishFlushSave(
        writeResult: FlushWriteResult,
        bodySnapshot: String?,
        hadBodyDirty: Bool,
        generation: Int
    ) {
        guard saveGeneration == generation else { return }
        if let chars = writeResult.computedBodyChars, let utf16 = writeResult.computedBodyUTF16 {
            project.bodyCharacterCount = chars
            project.bodyUTF16Length = utf16
        }
        if writeResult.savedBody { lastSavedManuscript = bodySnapshot }
        if let savedMeta = writeResult.savedMeta {
            bodyBlocks = savedMeta.blocks
            bodyPageCount = savedMeta.pageCount ?? 0
            bodyUTF16Length = savedMeta.utf16Length
            bodyPageStartOffsets = savedMeta.pageStartOffsets ?? []
            manuscriptCharacterCount = savedMeta.characterCount
        }
        saveInFlight = false
        resumeSaveWaiters()
        if let firstError = writeResult.firstError {
            // 保持 dirty，但不再自动重试：磁盘满时每 2 秒重试只会更糟。
            if hadBodyDirty { bodyDirty = true }
            isDirty = true
            queuedSaveKind = nil
            onSaveError?("保存失败：\(firstError.localizedDescription)")
            return
        }
        if savesQuiesced {
            // 静默期若有排队改动，保留 isDirty 交由 quiesceSaves 补写，避免丢弃写盘期间的新编辑。
            let hadQueued = queuedSaveKind != nil
            queuedSaveKind = nil
            isDirty = hadQueued
        } else if let queued = queuedSaveKind {
            queuedSaveKind = nil
            nextSaveKind = Self.merge(nextSaveKind, queued)
            // 快照之后 payload 又变了：用最新内容再写一次。
            flushSave()
        } else {
            isDirty = false
        }
    }

    func scheduleSourceSave() {
        guard !isReadOnly, !savesQuiesced else { return }
        sourceSaveTask?.cancel()
        sourceSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            self.saveSourceAsync()
        }
    }

    func saveSourceAsync() {
        guard !isReadOnly, !savesQuiesced else { return }
        sourceSaveTask?.cancel()
        sourceSaveTask = nil
        let snapshot = sourceText
        let projectID = project.id
        let store = self.store
        sourceSaveInFlight = true
        Task { [weak self] in
            do {
                try await Task.detached(priority: .utility) {
                    try store.saveSource(snapshot, projectID: projectID)
                }.value
            } catch {
                self?.onSaveError?("原文保存失败：\(error.localizedDescription)")
            }
            guard let self else { return }
            self.sourceSaveInFlight = false
            self.resumeSourceSaveWaiters()
        }
    }

    func saveSource() {
        guard !isReadOnly else { return }
        sourceSaveTask?.cancel()
        sourceSaveTask = nil
        do {
            try store.saveSource(sourceText, projectID: project.id)
        } catch {
            onSaveError?("原文保存失败：\(error.localizedDescription)")
        }
    }

    func saveTranslations() {
        guard !isReadOnly else { return }
        do {
            try store.saveTranslations(translations, projectID: project.id)
        } catch {
            onSaveError?("译文保存失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 生成状态

    func beginGeneration(messageID: String) {
        payload.generatingMessageID = messageID
        payload.interruptedMessageIDs = (payload.interruptedMessageIDs ?? [])
            .filter { $0 != messageID }
        scheduleSave()
    }

    func finishGeneration() {
        guard payload.generatingMessageID != nil else { return }
        payload.generatingMessageID = nil
        scheduleSave()
    }

    func markInterrupted(_ messageID: String) {
        payload.generatingMessageID = nil
        var ids = payload.interruptedMessageIDs ?? []
        if !ids.contains(messageID) { ids.append(messageID) }
        payload.interruptedMessageIDs = ids
        scheduleSave()
    }

    func clearInterrupted(_ messageID: String) {
        guard let ids = payload.interruptedMessageIDs, ids.contains(messageID) else {
            return
        }
        payload.interruptedMessageIDs = ids.filter { $0 != messageID }
        scheduleSave()
    }

    func isInterrupted(_ messageID: String) -> Bool {
        (payload.interruptedMessageIDs ?? []).contains(messageID)
    }

    // MARK: - 正文

    /// 章节扫描防抖并在后台执行，避免长文敲字时主线程正则卡顿。
    func updateManuscript(_ text: String) {
        let previousText = payload.manuscript
        payload.manuscript = text
        adjustOffsetsForManuscriptEdit(oldText: previousText, newText: text)
        bodyLoaded = true
        bodyDirty = true
        scheduleBodySave()
        scheduleChapterScan()
    }

    /// 正文前中段增删改写时同步平移/裁剪基于 UTF-16 偏移的锚点、场景边界与事件索引，防止偏移静默漂移。
    private func adjustOffsetsForManuscriptEdit(
        oldText: String,
        newText: String,
        baseOffset: Int = 0
    ) {
        guard oldText != newText, !textHasPureTailAppend(oldText: oldText, newText: newText) else {
            return
        }
        let oldUTF16 = Array(oldText.utf16)
        let newUTF16 = Array(newText.utf16)
        let oldLen = oldUTF16.count
        let newLen = newUTF16.count
        let minLen = min(oldLen, newLen)

        var prefix = 0
        while prefix < minLen, oldUTF16[prefix] == newUTF16[prefix] {
            prefix += 1
        }
        if prefix > 0, prefix < minLen {
            let unit = oldUTF16[prefix]
            if unit >= 0xDC00 && unit <= 0xDFFF {
                prefix -= 1
            }
        }

        var oldEnd = oldLen
        var newEnd = newLen
        while oldEnd > prefix, newEnd > prefix, oldUTF16[oldEnd - 1] == newUTF16[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }

        let oldEditLength = oldEnd - prefix
        let newEditLength = newEnd - prefix
        let delta = newEditLength - oldEditLength
        let globalPrefix = baseOffset + prefix
        let globalOldEnd = baseOffset + oldEnd

        func shift(_ offset: Int) -> Int {
            if offset >= globalOldEnd {
                return max(0, offset + delta)
            }
            if offset > globalPrefix {
                return globalPrefix
            }
            return offset
        }

        if let anchor = payload.continuationAnchor, anchor > globalPrefix {
            payload.continuationAnchor = shift(anchor)
        }
        if let boundary = payload.sceneBoundaryOffset, boundary > globalPrefix {
            payload.sceneBoundaryOffset = shift(boundary)
        }

        guard var workspace = narrativeWorkspace else { return }
        var workspaceChanged = false

        if workspace.syncedManuscriptUTF16Offset > globalPrefix {
            workspace.syncedManuscriptUTF16Offset = shift(workspace.syncedManuscriptUTF16Offset)
            workspaceChanged = true
        }

        let safePageSize = max(1, FileStore.bodyPageSize)
        var updatedNodes = workspace.storyGraph.nodes
        var nodesChanged = false
        for (nodeID, var node) in updatedNodes {
            guard var anchor = node.manuscriptAnchor, anchor.utf16Start > globalPrefix else { continue }
            anchor.utf16Start = shift(anchor.utf16Start)
            anchor.pageIndex = anchor.utf16Start / safePageSize
            node.manuscriptAnchor = anchor
            updatedNodes[nodeID] = node
            nodesChanged = true
        }
        if nodesChanged {
            workspace.storyGraph.nodes = updatedNodes
            workspaceChanged = true
        }

        if !workspace.anchorIndex.anchors.isEmpty {
            workspace.anchorIndex.adjustForEdit(
                range: NSRange(location: globalPrefix, length: oldEditLength),
                replacementUTF16Length: newEditLength,
                updatedText: baseOffset == 0 ? newText : nil,
                knownEntities: Array(workspace.currentState().entityPages.values)
            )
            workspaceChanged = true
        }

        if workspaceChanged {
            noteNarrativeWorkspaceUpdated(workspace)
        }
    }

    private func textHasPureTailAppend(oldText: String, newText: String) -> Bool {
        !oldText.isEmpty && newText.count >= oldText.count && newText.hasPrefix(oldText)
    }

    /// 全屏编辑页关闭后，通知只读正文视图重新灌一次文字。
    ///
    /// `updateManuscript` 不递增 `manuscriptRevision`：编辑视图同样监听该属性，
    /// 逐字重置会导致 UITextView 光标位置丢失。故仅在退出编辑时递增版本。
    func noteManuscriptEdited() {
        manuscriptRevision += 1
    }

    /// 章节扫描的防抖调度任务，同步计算字数以避免界面重复统计全文。
    private func scheduleChapterScan() {
        scanChapters(
            source: payload.manuscript,
            delay: .milliseconds(1500),
            updatesCharacterCount: true,
            savesBodyAfter: true
        )
    }

    /// 旧书补索引：只在章节仍为空、正文没变时写回。结果同样受代号保护。
    private func scanChaptersIfNeeded(
        _ source: String,
        updatesCharacterCount: Bool = false
    ) {
        guard payload.chapters.isEmpty, !source.isEmpty else { return }
        chapterScanGeneration &+= 1
        let token = chapterScanGeneration
        let snapshot = source
        Task { [weak self] in
            let scanned = await Task.detached(priority: .utility) {
                ChapterScanner.scan(snapshot)
            }.value
            guard let self,
                  self.chapterScanGeneration == token,
                  self.payload.chapters.isEmpty,
                  self.payload.manuscript == snapshot
            else { return }
            self.payload.chapters = scanned
            if updatesCharacterCount {
                self.manuscriptCharacterCount = snapshot.count
            }
        }
    }

    /// 后台扫描并写回章节；`savesBodyAfter` 用于正文编辑防抖（章节存在 body.meta）。
    private func scanChapters(
        source: String,
        delay: Duration,
        updatesCharacterCount: Bool,
        savesBodyAfter: Bool
    ) {
        chapterScanTask?.cancel()
        chapterScanGeneration &+= 1
        let token = chapterScanGeneration
        let snapshot = source
        chapterScanTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            let result = await Task.detached(priority: .utility) {
                (ChapterScanner.scan(snapshot), snapshot.count)
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.chapterScanGeneration == token,
                  self.payload.manuscript == snapshot
            else { return }
            self.payload.chapters = result.0
            if updatesCharacterCount {
                self.manuscriptCharacterCount = result.1
            }
            if savesBodyAfter {
                self.scheduleBodySave()
            }
        }
    }

    /// 清理历史版本：只保留当前展示的版本（原版「清理历史版本」）。
    func keepOnlySelectedVariant(for messageID: String) {
        mutateMessage(messageID) { message in
            guard message.variants.count > 1 else { return false }
            let selected = min(max(message.selectedVariant, 0), message.variants.count - 1)
            message.variants = [message.variants[selected]]
            if let reasonings = message.variantReasonings {
                let kept = reasonings.indices.contains(selected) ? reasonings[selected] : ""
                message.variantReasonings = kept.isEmpty ? nil : [kept]
            }
            message.selectedVariant = 0
            return true
        }
    }

    /// 删除单条消息，适用于用户指令与模型生成的回复。
    func deleteMessage(_ messageID: String) {
        let removedIndex = payload.messages.firstIndex { $0.id == messageID }
        payload.messages.removeAll { $0.id == messageID }
        if let removedIndex {
            invalidateReFoldBoundary(fromTurnIndex: removedIndex)
        }
        scheduleSave()
    }

    /// 撤回一条用户指令：删掉它和它之后的所有消息（含它引出的回复）。
    ///
    /// 返回被删除的消息切片，供调用方实现撤销恢复。
    @discardableResult
    func withdraw(from messageID: String) -> [ChatMessage] {
        guard let index = payload.messages.firstIndex(where: { $0.id == messageID }) else { return [] }
        let removed = Array(payload.messages[index...])
        payload.messages.removeSubrange(index...)
        invalidateReFoldBoundary(fromTurnIndex: index)
        scheduleSave()
        return removed
    }

    /// 把撤回掉的一段接回原位置。
    ///
    /// 不可直接追加至末尾：若撤回后存在新产生消息，追加至末尾会导致对话时序颠倒，
    /// 破坏上下文顺序。
    func restore(_ messages: [ChatMessage], at index: Int?) {
        guard !messages.isEmpty else { return }
        if let index, index >= 0, index <= payload.messages.count {
            payload.messages.insert(contentsOf: messages, at: index)
        } else {
            payload.messages.append(contentsOf: messages)
        }
        invalidateReFoldBoundary(fromTurnIndex: index ?? 0)
        scheduleSave()
    }

    /// 多选删除：一次移除多条消息，只发一次保存。
    func deleteMessages(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let minIndex = payload.messages.indices.first { ids.contains(payload.messages[$0].id) }
        payload.messages.removeAll { ids.contains($0.id) }
        if let minIndex {
            invalidateReFoldBoundary(fromTurnIndex: minIndex)
        }
        scheduleSave()
    }

    /// 清空码字机会话。原版没有这个入口；这是 iOS 侧的一次性清理。
    func clearConversation() {
        guard !payload.messages.isEmpty else { return }
        payload.messages.removeAll()
        invalidateReFoldBoundary(fromTurnIndex: 0)
        scheduleSave()
    }

    /// 重置本书状态：保留正文、章节与译文，清空档案、剧情、规则、世界书、对话记录与定位锚点。
    func resetBookState(now: Date = Date()) {
        guard !isReadOnly else { return }
        narrativeSaveTask?.cancel()
        narrativeSaveTask = nil
        narrativeSaveGeneration &+= 1
        narrativeSaveInFlight = false
        narrativeSaveQueued = false
        resumeNarrativeSaveWaiters()

        try? store.narrative.resetWorkspace(projectID: project.id)
        narrativeWorkspace = NarrativeWorkspace(storyGraph: StoryGraph.makeInitial(now: now))
        lastSavedNarrativeWorkspace = nil
        incrementalBM25 = ManuscriptIndex.IncrementalBM25Index()

        payload.world = WorldBook()
        payload.messages = []
        payload.deletedChatMessageIDs = []
        payload.composerDraft = ""
        payload.requestSnapshots = []
        payload.continuationAnchor = nil
        payload.sceneBoundaryOffset = nil
        payload.bodyAppendReceipts = []
        payload.lastBodyAppendUndo = nil
        payload.generatingMessageID = nil
        payload.interruptedMessageIDs = nil
        payload.assistantSupplement = ""
        payload.readerOffset = 0
        payload.readerBookmarkOffset = 0
        UserDefaults.standard.removeObject(forKey: ReaderStorageKey.position(project.id))
        UserDefaults.standard.removeObject(forKey: ReaderStorageKey.bookmark(project.id))

        narrativeRevision &+= 1
        isNarrativeCorrupted = false
        try? saveNarrativeWorkspaceNow()
        saveNow()
    }

    /// 在光标处插入文本（续写结果「插入到正文」用）。
    ///
    /// 每次插入都记一条凭据，供 `undoLastBodyAppend()` 撤销。原版用
    /// `bodyAppendReceiptIds` + `lastBodyAppendUndo` 做同一件事。
    @discardableResult
    func insertIntoManuscript(_ text: String, at offset: Int) -> BodyAppendReceipt {
        loadManuscriptIfNeeded()
        guard !isReadOnly, editorWindow == nil else {
            return BodyAppendReceipt(location: max(0, offset), text: "")
        }
        let ns = payload.manuscript as NSString
        let safe = max(0, min(offset, ns.length))
        payload.manuscript = ns.replacingCharacters(
            in: NSRange(location: safe, length: 0),
            with: text
        )
        bodyLoaded = true
        bodyDirty = true
        manuscriptRevision += 1
        rescanChapters()

        let receipt = BodyAppendReceipt(location: safe, text: text)
        payload.bodyAppendReceipts.append(receipt)
        // 凭据栈不必无限增长，保留最近 100 条足够撤销。
        if payload.bodyAppendReceipts.count > 100 {
            payload.bodyAppendReceipts.removeFirst(payload.bodyAppendReceipts.count - 100)
        }
        payload.lastBodyAppendUndo = nil
        scheduleSave()
        return receipt
    }

    /// 撤销最近一次「插入正文」。成功返回被撤销的凭据。
    @discardableResult
    func undoLastBodyAppend() -> BodyAppendReceipt? {
        loadManuscriptIfNeeded()
        guard !isReadOnly, editorWindow == nil else { return nil }
        guard let receipt = payload.bodyAppendReceipts.popLast() else { return nil }
        let ns = payload.manuscript as NSString
        let start = max(0, min(receipt.location, ns.length))
        let length = (receipt.text as NSString).length
        let safeLength = max(0, min(length, ns.length - start))
        // 仅在原始内容与位置严格匹配时执行移除，防止用户在插入区间编辑后误删。
        let current = ns.substring(with: NSRange(location: start, length: safeLength))
        guard current == receipt.text else {
            payload.bodyAppendReceipts.append(receipt)
            return nil
        }
        payload.manuscript = ns.replacingCharacters(
            in: NSRange(location: start, length: safeLength),
            with: ""
        )
        bodyLoaded = true
        bodyDirty = true
        manuscriptRevision += 1
        rescanChapters()
        payload.lastBodyAppendUndo = receipt
        scheduleSave()
        return receipt
    }

    /// 追加到正文末尾（原版「追加到正文」）。仍记回执，可撤销。
    ///
    /// 末尾追加需补充换行以分隔段落，避免与前序段落相连；
    /// 撤销凭据记录包含分隔符在内的完整增量，撤销时可完全还原。
    @discardableResult
    func appendToManuscript(_ text: String) -> BodyAppendReceipt {
        loadManuscriptIfNeeded()
        let paragraph = text.trimmingCharacters(in: .newlines)
        let body = payload.manuscript
        let separator: String
        if body.isEmpty || paragraph.isEmpty {
            separator = ""
        } else if body.hasSuffix("\n\n") {
            separator = ""
        } else if body.hasSuffix("\n") {
            separator = "\n"
        } else {
            separator = "\n\n"
        }
        let end = (body as NSString).length
        return insertIntoManuscript(separator + paragraph, at: end)
    }

    /// 整段替换正文（「导入正文」用）。同步重置阅读定位、窗口状态与叙事索引，避免落在旧文档偏移上。
    func replaceManuscript(_ text: String) {
        payload.manuscript = text
        editorWindow = nil
        bodyLoaded = true
        bodyDirty = true
        payload.continuationAnchor = nil
        payload.sceneBoundaryOffset = nil
        payload.readerOffset = 0
        payload.readerBookmarkOffset = 0
        UserDefaults.standard.removeObject(forKey: ReaderStorageKey.position(project.id))
        UserDefaults.standard.removeObject(forKey: ReaderStorageKey.bookmark(project.id))
        if var workspace = narrativeWorkspace {
            workspace.anchorIndex = AnchorIndex()
            workspace.latestStyleLint = nil
            workspace.syncedManuscriptUTF16Offset = 0
            noteNarrativeWorkspaceUpdated(workspace)
        }
        manuscriptRevision += 1
        rescanChapters()
        scheduleSave()
    }

    /// 外部整份替换 payload 后（例如导入覆盖后刷新会话）重算派生值。
    ///
    /// `payload` 是公开可写的值类型，直接赋值不会经过 `updateManuscript`；
    /// 这里补一次后台重算，避免字数/章节停留在旧书。
    func refreshDerivedValues() {
        // 正文还没按需加载时不做任何派生计算，避免把空串当成全文。
        guard bodyLoaded || !payload.manuscript.isEmpty else { return }
        // 章节已存在时跳过扫描：避免每次进入工作台触发全量正则扫描而产生性能开销。
        guard payload.chapters.isEmpty else { return }
        scanChaptersIfNeeded(payload.manuscript, updatesCharacterCount: true)
    }

    /// 覆盖导入后，把内存态整体换成磁盘上的新内容。
    ///
    /// 需整体重置会话状态：正文分页缓存、编辑器窗口、正文快照及未决保存
    /// 均需同步复位，防止后续的延迟保存覆盖磁盘上新导入的数据；
    /// 本方法不触发写盘，直接以磁盘最新数据为准。
    func replaceLoadedState(project: Project, fileStore: FileStore) {
        saveTask?.cancel()
        saveTask = nil
        sourceSaveTask?.cancel()
        sourceSaveTask = nil
        narrativeSaveTask?.cancel()
        narrativeSaveTask = nil
        chapterScanTask?.cancel()
        chapterScanTask = nil
        chapterScanGeneration &+= 1
        saveGeneration &+= 1
        narrativeSaveGeneration &+= 1
        NarrativeStore.advanceWriteToken(for: project.id)
        saveInFlight = false
        sourceSaveInFlight = false
        narrativeSaveInFlight = false
        savesQuiesced = false
        resumeSaveWaiters()
        resumeSourceSaveWaiters()
        resumeNarrativeSaveWaiters()
        queuedSaveKind = nil
        narrativeSaveQueued = false
        nextSaveKind = .all
        isReadOnly = false
        isNarrativeCorrupted = false
        bodyLoaded = false
        bodyDirty = false
        lastSavedManuscript = nil
        editorWindow = nil
        isDirty = false

        self.project = project
        payload = fileStore.loadPayload(project.id)
        sourceText = fileStore.loadSource(project.id)
        translations = fileStore.loadTranslations(project.id)
        incrementalBM25 = ManuscriptIndex.IncrementalBM25Index()
        switch fileStore.narrative.loadWorkspaceState(projectID: project.id) {
        case .loaded(let workspace):
            self.narrativeWorkspace = workspace
            self.lastSavedNarrativeWorkspace = workspace
            self.isNarrativeCorrupted = false
        case .corrupted:
            self.narrativeWorkspace = nil
            self.lastSavedNarrativeWorkspace = nil
            self.isNarrativeCorrupted = true
        case .missing:
            self.narrativeWorkspace = nil
            self.lastSavedNarrativeWorkspace = nil
            self.isNarrativeCorrupted = false
        }
        narrativeRevision &+= 1

        if let meta = fileStore.loadBodyMeta(project.id) {
            bodyBlocks = meta.blocks
            bodyPageCount = meta.pageCount ?? 0
            bodyUTF16Length = meta.utf16Length
            bodyPageStartOffsets = meta.pageStartOffsets ?? []
            manuscriptCharacterCount = meta.characterCount
        } else {
            bodyBlocks = nil
            bodyPageCount = 0
            bodyPageStartOffsets = []
            bodyUTF16Length = (payload.manuscript as NSString).length
            manuscriptCharacterCount = payload.manuscript.count
        }
        manuscriptRevision += 1
    }

    /// 插入、撤销及导入后的章节重扫：置于后台执行，避免阻塞主线程响应。
    private func rescanChapters() {
        scanChapters(
            source: payload.manuscript,
            delay: .zero,
            updatesCharacterCount: true,
            savesBodyAfter: false
        )
    }

    /// 设置/取消续写锚点（原版「放置续写锚」）。
    ///
    /// 锚点是 UTF-16 偏移：续写时只把正文到锚点之前的部分发给模型，从锚点之后
    /// 接着写。传 nil、或传越界值，都等于恢复「从正文末尾续写」。
    func setContinuationAnchor(_ offset: Int?) {
        let length = manuscriptLength
        if let offset, offset >= 0, offset <= length {
            payload.continuationAnchor = offset
        } else {
            payload.continuationAnchor = nil
        }
        scheduleSave()
    }

    /// 更新单条对话消息的上下文参与策略（正常发送 / 仅发摘要 / 排除）。
    func setMessageContextMode(
        _ mode: MessageContextMode,
        summary: String = "",
        for messageID: String
    ) {
        guard let idx = payload.messages.firstIndex(where: { $0.id == messageID }) else { return }
        payload.messages[idx].contextMode = mode
        if mode == .summaryOnly {
            payload.messages[idx].prunedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if mode == .normal {
            payload.messages[idx].prunedSummary = ""
        }
        invalidateReFoldBoundary(fromTurnIndex: idx)
        scheduleSave()
    }

    /// 自动换场剪枝：仅收起目标消息之前仍为 `.normal` 状态的旧场气泡，绝不覆盖用户手工设定或伤及新消息。
    @discardableResult
    func autoPruneMessagesBefore(messageID: String?, bridgeSummary: String) -> Int {
        guard let messageID,
              let targetIdx = payload.messages.firstIndex(where: { $0.id == messageID }),
              targetIdx > 0
        else {
            return 0
        }
        let normalIndices = (0..<targetIdx).filter { idx in
            let msg = payload.messages[idx]
            return msg.contextMode == .normal
                && !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !normalIndices.isEmpty, let firstIdx = normalIndices.first else { return 0 }

        let cleanBridge = bridgeSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastNormalIdx = normalIndices[normalIndices.count - 1]
        for idx in normalIndices {
            if idx == lastNormalIdx && !cleanBridge.isEmpty {
                payload.messages[idx].contextMode = .summaryOnly
                payload.messages[idx].prunedSummary = cleanBridge
            } else {
                payload.messages[idx].contextMode = .excluded
            }
        }
        invalidateReFoldBoundary(fromTurnIndex: firstIdx)
        scheduleSave()
        return normalIndices.count
    }

    /// 设置或取消当前场次正文起点：仅将起点之后的新场正文放入活跃上下文窗口。
    func setSceneBoundaryOffset(_ offset: Int?) {
        let length = manuscriptLength
        if let offset, offset >= 0, offset <= length {
            payload.sceneBoundaryOffset = offset
        } else {
            payload.sceneBoundaryOffset = nil
        }
        scheduleSave()
    }

    // MARK: - 对话

    @discardableResult
    func addUserMessage(_ text: String) -> ChatMessage {
        let message = ChatMessage(role: .user, content: text)
        payload.messages.append(message)
        scheduleSave()
        return message
    }

    /// 先插入一条空的助手消息，流式增量往它里面写。
    @discardableResult
    func beginAssistantMessage(model: String?) -> ChatMessage {
        let message = ChatMessage(role: .assistant, content: "", model: model)
        payload.messages.append(message)
        return message
    }

    func appendDelta(_ text: String, to messageID: String) {
        mutateMessage(messageID, save: false) { message in
            message.content += text
            return true
        }
    }

    func resetStreamingContent(of messageID: String) {
        mutateMessage(messageID, save: false) { message in
            guard !message.content.isEmpty else { return false }
            message.content = ""
            return true
        }
    }

    func finishAssistantMessage(_ messageID: String, model: String?, reasoning: String? = nil) {
        mutateMessage(messageID) { message in
            message.model = model ?? message.model
            if let reasoning, !reasoning.isEmpty {
                message.setReasoning(reasoning, forVariant: message.selectedVariant)
            }
            return true
        }
    }

    /// 重新生成：为当前助手消息创建新分支，历史生成内容保留在 variants 中。
    func addVariant(to messageID: String) {
        mutateMessage(messageID, save: false) { message in
            message.variants.append("")
            if message.variantReasonings != nil {
                message.variantReasonings?.append("")
            }
            message.selectedVariant = message.variants.count - 1
            return true
        }
    }

    func selectVariant(_ variant: Int, for messageID: String) {
        mutateMessage(messageID) { message in
            guard message.variants.indices.contains(variant) else { return false }
            message.selectedVariant = variant
            return true
        }
    }

    private func loadBodyPageRange(_ range: Range<Int>) -> String? {
        var text = ""
        for index in range {
            guard let page = store.loadBodyPage(project.id, index: index) else { return nil }
            text += page
        }
        return text
    }

    private func mutateMessage(
        _ messageID: String,
        save: Bool = true,
        _ transform: (inout ChatMessage) -> Bool
    ) {
        guard let index = payload.messages.firstIndex(where: { $0.id == messageID }) else { return }
        var message = payload.messages[index]
        guard transform(&message) else { return }
        payload.messages[index] = message
        if save { scheduleSave() }
    }

    /// 删除当前展示的版本（原版「删除当前版本」）。
    ///
    /// 存在多个版本时仅删除当前版本；若仅剩单版本则连同消息气泡一并移除。
    /// （遵循气泡级单版本回退规则，不涉及会话级状态回滚）。
    func deleteSelectedVariant(for messageID: String) {
        guard let index = payload.messages.firstIndex(where: { $0.id == messageID })
        else { return }
        var message = payload.messages[index]
        if message.variants.count <= 1 {
            payload.messages.remove(at: index)
            invalidateReFoldBoundary(fromTurnIndex: index)
        } else {
            let removed = min(max(message.selectedVariant, 0), message.variants.count - 1)
            message.variants.remove(at: removed)
            if var reasonings = message.variantReasonings, reasonings.indices.contains(removed) {
                reasonings.remove(at: removed)
                message.variantReasonings = reasonings
            }
            if message.selectedVariant >= message.variants.count {
                message.selectedVariant = message.variants.count - 1
            }
            payload.messages[index] = message
        }
        scheduleSave()
    }

    /// 把对话回退到某条消息之前（Android 端的「回到这条消息对应的用户指令之前」）。
    func rollbackToMessage(_ messageID: String) {
        guard let index = payload.messages.firstIndex(where: { $0.id == messageID })
        else { return }
        payload.messages.removeSubrange(index..<payload.messages.count)
        invalidateReFoldBoundary(fromTurnIndex: index)
        scheduleSave()
    }

    /// 记录一次请求快照（「提示词回看」）。
    ///
    /// 仅限制 30 条数量上限可能导致大文本快照占用过多体积，增加后续序列化开销。
    /// 引入 Token 总量预算约束（中文约 3 字节/Token），且至少保留最新一条记录。
    func recordRequestSnapshot(
        model: String,
        messages: [LLMMessage],
        sourceIds: [String],
        omittedHistoryMessages: Int,
        maxTokens: Int,
        inputBudgetTokens: Int,
        contextWindow: Int,
        estimatedInputTokens: Int? = nil
    ) {
        let snapshot = RequestSnapshot(
            createdAt: Date(),
            modelId: model,
            sourceIds: sourceIds,
            messages: messages,
            estimatedInputTokens: estimatedInputTokens
                ?? TokenEstimator.estimate(messages: messages),
            inputBudgetTokens: inputBudgetTokens,
            modelContextWindowTokens: contextWindow,
            outputReserveTokens: maxTokens,
            omittedHistoryMessages: omittedHistoryMessages
        )
        payload.requestSnapshots.append(snapshot)
        trimRequestSnapshots()
        scheduleSave()
    }

    /// 提示词回看的总量预算上限（估算 Token），满足最近数次请求的回溯需求。
    private static let requestSnapshotTokenBudget = 200_000

    private func trimRequestSnapshots() {
        var totalTokens = payload.requestSnapshots.reduce(0) {
            $0 + $1.estimatedInputTokens
        }
        while payload.requestSnapshots.count > 30
            || (totalTokens > Self.requestSnapshotTokenBudget
                && payload.requestSnapshots.count > 1) {
            totalTokens -= payload.requestSnapshots.removeFirst().estimatedInputTokens
        }
    }

    /// 删除单条/多条回看记录。只清审计日志，不影响后续请求。
    func deleteRequestSnapshots(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        payload.requestSnapshots.removeAll { ids.contains($0.id) }
        scheduleSave()
    }

    func clearRequestSnapshots() {
        guard !payload.requestSnapshots.isEmpty else { return }
        payload.requestSnapshots.removeAll()
        scheduleSave()
    }

    var lastUserMessage: ChatMessage? {
        payload.messages.last { $0.role == .user }
    }

    var lastAssistantMessage: ChatMessage? {
        payload.messages.last { $0.role == .assistant }
    }
}

/// 从正文里扫出章节标题。
///
/// 正则取自 Android 端的字符串表，原文是：
/// `^(?:第[零〇一二三四五六七八九十百千万两0-9]+[章节回卷部篇](?:[：:]?[^，,。！？!?；;：:]{0,48})?|…`
enum ChapterScanner {
    private static let pattern = #"^(?:第[零〇一二三四五六七八九十百千万两0-9]+[章节回卷部篇](?:[：:]?[^，,。！？!?；;：:]{0,48})?|[一二三四五六七八九十百]+[、．.]\s*[^，,。！？!?；;：:]{1,48}|序章|楔子|尾声|后记|番外(?:篇)?(?:第?[零〇一二三四五六七八九十百千万两0-9]+)?|Chapter\s+\d+(?:\b.*)?)$"#

    private static let regex = try? NSRegularExpression(pattern: pattern)

    static func scan(_ text: String) -> [Chapter] {
        guard let regex else { return [] }
        let ns = text as NSString
        var chapters: [Chapter] = []
        var lineStart = 0
        while lineStart < ns.length {
            let range = ns.lineRange(for: NSRange(location: lineStart, length: 0))
            let line = ns.substring(with: range)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty, line.count <= 60 {
                let candidate = line as NSString
                if regex.firstMatch(
                    in: line,
                    options: [],
                    range: NSRange(location: 0, length: candidate.length)
                ) != nil {
                    chapters.append(Chapter(title: line, location: range.location))
                }
            }
            lineStart = range.location + range.length
            if range.length == 0 { break }
        }
        return chapters
    }
}
