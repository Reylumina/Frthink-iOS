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
    /// 叙事状态：从项目独立加密目录惰性挂载，与既有防抖存储互不干扰。
    var narrativeState: NarrativeState?
    /// 叙事状态变更版本号，供轻量视图与详情页感知最新提交而不拷全量状态。
    var narrativeRevision = 0
    /// 有未落盘的改动时为 true，UI 可以显示「保存中」。
    var isDirty = false
    /// 解密/解码失败时只读打开；所有保存入口直接返回，避免覆盖原文件。
    var isReadOnly = false
    /// 叙事状态磁盘状态损坏时阻止自动落盘覆盖，需用户显式重置或覆盖导入后才恢复写入。
    var isNarrativeCorrupted = false

    /// 正文被「结构性地」改过几次（插入、撤销、导入替换）。
    ///
    /// 用户逐字输入通过 `updateManuscript` 处理，视为内部改动：正文编辑器自身为输入源，
    /// 无需重新回灌文本。插入、撤销及导入正文属于外部变更，编辑器需整体替换文本内容。
    /// 采用版本计数而非字符串全量比对，避免大体量文本在视图重绘时产生不必要的等值比较开销。
    var manuscriptRevision = 0

    /// 正文字数缓存。
    ///
    /// `String.count` 时间复杂度为 O(n)，大文本高频求值会阻塞主线程。
    /// 字数统计随章节扫描在后台异步更新，界面读取缓存值（至多滞后单次防抖周期）。
    var manuscriptCharacterCount: Int

    let store: FileStore
    @ObservationIgnored var saveTask: Task<Void, Never>?
    @ObservationIgnored var sourceSaveTask: Task<Void, Never>?
    @ObservationIgnored var isSourceDirty = false
    @ObservationIgnored var sourceSaveInFlight = false
    @ObservationIgnored var sourceSaveQueued = false
    @ObservationIgnored var sourceSaveWaiters: [CheckedContinuation<Void, Never>] = []

    var hasPendingSourceSave: Bool {
        isSourceDirty || sourceSaveTask != nil || sourceSaveInFlight
    }
    @ObservationIgnored var narrativeSaveTask: Task<Void, Never>?
    @ObservationIgnored var narrativeSaveInFlight = false
    @ObservationIgnored var narrativeSaveQueued = false
    @ObservationIgnored var narrativeSaveWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var lastSavedNarrativeState: NarrativeState?
    @ObservationIgnored var incrementalBM25 = ManuscriptIndex.IncrementalBM25Index()
    /// 同一时间只允许一次编码/写盘，避免多个编码任务并发抢占 CPU 与内存峰值导致输入或滚动卡顿。
    enum SaveKind: Equatable {
        /// 只写正文页和 body.meta，payload.json 不动。
        case bodyOnly
        /// 只写 payload.json（生成期检查点）：不含正文页，也不再带整份正文。
        case payloadOnly
        /// 正文页、body.meta 与 payload.json 都写。
        case all
    }

    @ObservationIgnored var saveInFlight = false
    /// 外部要整体替换磁盘内容（导入覆盖）期间暂停一切保存。
    ///
    /// 仅在 `quiesceSaves()` 中标记：当内存旧数据与磁盘新数据并存时，
    /// 避免防抖保存将磁盘上的导入结果误覆盖。
    @ObservationIgnored var savesQuiesced = false
    /// 等当前写盘结束的调用方（导入覆盖前必须等它落完）。
    @ObservationIgnored var saveCompletionWaiters: [CheckedContinuation<Void, Never>] = []
    /// 下一次落盘的范围；打字默认只写正文。
    @ObservationIgnored var nextSaveKind: SaveKind = .all
    /// 当前写盘结束后要补写的内容；没有就是 nil。
    @ObservationIgnored var queuedSaveKind: SaveKind?
    /// 章节扫描的防抖任务。
    @ObservationIgnored var chapterScanTask: Task<Void, Never>?
    /// 章节扫描的代号。后发起的扫描结果才允许写回，避免慢任务覆盖新书。
    @ObservationIgnored var chapterScanGeneration = 0
    /// 叙事状态保存代号：`saveNarrativeStateNow` 或 `replaceLoadedState` 递增后，旧后台保存不得回写状态。
    @ObservationIgnored var narrativeSaveGeneration = 0
    /// 保存代号：replaceLoadedState 递增后，旧后台保存任务不得回写当前会话状态。
    @ObservationIgnored var saveGeneration = 0
    /// 防抖窗口。正文是边打边存的，2 秒足够合并连续输入，也给背景编码留出空档。
    private let debounceInterval: Duration = .seconds(2)
    /// 正文密文是否已解密进内存。打开书时只读 body.meta，编辑/阅读/请求时才置 true。
    @ObservationIgnored var bodyLoaded: Bool
    /// 正文有未落盘的改动。
    var bodyDirty = false
    /// 上一次成功写盘的正文快照，用来只重写变化页。
    var lastSavedManuscript: String?
    /// 保存时落下的块索引；阅读页按块取页，不必拼全文。
    @ObservationIgnored var bodyBlocks: [BodyBlock]?
    @ObservationIgnored var bodyPageCount = 0
    @ObservationIgnored var bodyUTF16Length = 0
    @ObservationIgnored var bodyPageStartOffsets: [Int] = []

    /// 编辑器窗口状态：仅保留正文末尾指定页数，起止均对齐分页边界。
    /// 避免编辑与保存时将全量文本加载至内存。
    @ObservationIgnored var editorWindow: EditorWindowState?

    struct EditorWindowState {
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
            self.narrativeState = workspace
            self.lastSavedNarrativeState = workspace
            self.isNarrativeCorrupted = false
        case .corrupted:
            self.narrativeState = nil
            self.lastSavedNarrativeState = nil
            self.isNarrativeCorrupted = true
        case .keyUnavailable:
            self.narrativeState = nil
            self.lastSavedNarrativeState = nil
            self.isNarrativeCorrupted = false
        case .missing:
            self.narrativeState = nil
            self.lastSavedNarrativeState = nil
            self.isNarrativeCorrupted = false
        }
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
        case .keyUnavailable:
            isReadOnly = true
            onSaveError?("系统钥匙串暂时不可用，「\(project.title)」的正文已按只读打开，请解锁设备后重试。")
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

    /// 正文 UTF-16 长度（不触发全本解密，也不折叠编辑窗口）。
    var manuscriptUTF16Length: Int {
        manuscriptLength
    }

    /// 读取正文末尾最多 `maxUTF16` 个 UTF-16 码元，不触发全本解密也不折叠编辑窗口。
    func readManuscriptTail(maxUTF16: Int) -> String {
        guard maxUTF16 > 0 else { return "" }
        if let editorWindow {
            let ns = editorWindow.text as NSString
            if ns.length >= maxUTF16 || editorWindow.startPage == 0 {
                return Self.utf16Suffix(editorWindow.text, maxUTF16: maxUTF16)
            }
            var collected = editorWindow.text
            var collectedLen = ns.length
            var pageIdx = editorWindow.startPage - 1
            while pageIdx >= 0, collectedLen < maxUTF16 {
                guard let page = store.loadBodyPage(project.id, index: pageIdx) else { break }
                collected = page + collected
                collectedLen += (page as NSString).length
                pageIdx -= 1
            }
            return Self.utf16Suffix(collected, maxUTF16: maxUTF16)
        }
        if bodyLoaded {
            return Self.utf16Suffix(payload.manuscript, maxUTF16: maxUTF16)
        }
        guard bodyPageCount > 0 else {
            return Self.utf16Suffix(payload.manuscript, maxUTF16: maxUTF16)
        }
        var collected = ""
        var collectedLen = 0
        var pageIdx = bodyPageCount - 1
        while pageIdx >= 0, collectedLen < maxUTF16 {
            guard let page = store.loadBodyPage(project.id, index: pageIdx) else { break }
            collected = page + collected
            collectedLen += (page as NSString).length
            pageIdx -= 1
        }
        return Self.utf16Suffix(collected, maxUTF16: maxUTF16)
    }

    /// 按分页切片读取 `>= startOffset` 的正文片段，不拼回整本字符串，也不折叠编辑窗口。
    func readManuscriptPageSlices(
        fromUTF16 startOffset: Int
    ) -> [(pageIndex: Int, utf16Start: Int, text: String)] {
        let clampedStart = max(0, startOffset)
        var slices: [(pageIndex: Int, utf16Start: Int, text: String)] = []

        if bodyLoaded {
            let ns = payload.manuscript as NSString
            guard ns.length > 0 else { return [] }
            let ranges = FileStore.pageRanges(payload.manuscript)
            for (idx, range) in ranges.enumerated() {
                if range.location + range.length > clampedStart {
                    slices.append((
                        pageIndex: idx,
                        utf16Start: range.location,
                        text: ns.substring(with: range)
                    ))
                }
            }
            return slices
        }

        if let editorWindow {
            for pageIdx in 0..<editorWindow.startPage {
                let pageStart = pageStartOffset(for: pageIdx)
                let pageEnd = (pageIdx + 1 < editorWindow.startPage)
                    ? pageStartOffset(for: pageIdx + 1)
                    : editorWindow.start
                guard pageEnd > clampedStart else { continue }
                guard let page = store.loadBodyPage(project.id, index: pageIdx) else { continue }
                if pageStart + (page as NSString).length > clampedStart {
                    slices.append((pageIndex: pageIdx, utf16Start: pageStart, text: page))
                }
            }
            let ns = editorWindow.text as NSString
            if ns.length > 0 {
                let ranges = FileStore.pageRanges(editorWindow.text)
                for (offset, range) in ranges.enumerated() {
                    let globalStart = editorWindow.start + range.location
                    if globalStart + range.length > clampedStart {
                        slices.append((
                            pageIndex: editorWindow.startPage + offset,
                            utf16Start: globalStart,
                            text: ns.substring(with: range)
                        ))
                    }
                }
            }
            return slices
        }

        if bodyPageCount > 0 {
            for pageIdx in 0..<bodyPageCount {
                let pageStart = pageStartOffset(for: pageIdx)
                let pageEnd = (pageIdx + 1 < bodyPageCount)
                    ? pageStartOffset(for: pageIdx + 1)
                    : bodyUTF16Length
                if pageEnd > 0, pageEnd <= clampedStart { continue }
                guard let page = store.loadBodyPage(project.id, index: pageIdx) else { continue }
                if pageStart + (page as NSString).length > clampedStart {
                    slices.append((pageIndex: pageIdx, utf16Start: pageStart, text: page))
                }
            }
            return slices
        }

        if !payload.manuscript.isEmpty {
            let ns = payload.manuscript as NSString
            let ranges = FileStore.pageRanges(payload.manuscript)
            for (idx, range) in ranges.enumerated() {
                if range.location + range.length > clampedStart {
                    slices.append((
                        pageIndex: idx,
                        utf16Start: range.location,
                        text: ns.substring(with: range)
                    ))
                }
            }
        }
        return slices
    }

    private static func utf16Suffix(_ text: String, maxUTF16: Int) -> String {
        let ns = text as NSString
        guard ns.length > maxUTF16 else { return text }
        var start = ns.length - maxUTF16
        let unit = ns.character(at: start)
        if unit >= 0xDC00, unit <= 0xDFFF, start + 1 < ns.length {
            start += 1
        }
        return ns.substring(from: start)
    }

    func scheduleSave() {
        guard !isReadOnly, !savesQuiesced else { return }
        nextSaveKind = .all
        scheduleSaveTask()
    }

    /// 只保存正文/章节，不重写 payload.json。逐字编辑走这里。
    func scheduleBodySave() {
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
        if isSourceDirty || sourceSaveTask != nil {
            saveSourceAsync()
        }
        for _ in 0..<3 {
            await waitForSourceSaveCompletion()
            if !sourceSaveInFlight { break }
        }
        await saveNarrativeStateAndWait()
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
        if !isReadOnly, isSourceDirty {
            saveSourceAsync(bypassQuiesce: true)
        }
        if !isReadOnly, !isNarrativeCorrupted, hasUnsavedNarrativeState {
            flushNarrativeStateSave(bypassQuiesce: true)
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
        isSourceDirty = false
    }

    private func waitForSourceSaveCompletion() async {
        guard sourceSaveInFlight else { return }
        await withCheckedContinuation { continuation in
            sourceSaveWaiters.append(continuation)
        }
    }

    func resumeSourceSaveWaiters() {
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

    func resumeSaveWaiters() {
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
        // 只要正文页已落盘（或在本次写入中即将落盘），写 payload.json 时一律裁掉 manuscript，
        // 避免 `.all` 保存把 500K+ 字正文重复序列化进 payload.json。
        let hasPersistedBodyPages = bodyPageCount > 0 || lastSavedManuscript != nil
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
                hasPersistedBodyPages: hasPersistedBodyPages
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
        hasPersistedBodyPages: Bool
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
                result.savedMeta = store.loadBodyMeta(projectSnapshot.id)
            } catch {
                result.firstError = result.firstError ?? error
            }
        }
        if kind == .all || kind == .payloadOnly {
            do {
                var payloadForDisk = payloadSnapshot
                if (result.savedBody || hasPersistedBodyPages), !payloadForDisk.manuscript.isEmpty {
                    payloadForDisk.manuscript = ""
                }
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
        isSourceDirty = true
        sourceSaveTask?.cancel()
        sourceSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            self.saveSourceAsync()
        }
    }

    func saveSourceAsync(bypassQuiesce: Bool = false) {
        guard !isReadOnly, (!savesQuiesced || bypassQuiesce) else { return }
        sourceSaveTask?.cancel()
        sourceSaveTask = nil
        guard !sourceSaveInFlight else {
            sourceSaveQueued = true
            return
        }
        isSourceDirty = false
        let snapshot = sourceText
        let projectID = project.id
        let store = self.store
        sourceSaveInFlight = true
        Task { [weak self] in
            var failed = false
            do {
                try await Task.detached(priority: .utility) {
                    try store.saveSource(snapshot, projectID: projectID)
                }.value
            } catch {
                failed = true
                self?.onSaveError?("原文保存失败：\(error.localizedDescription)")
            }
            guard let self else { return }
            self.sourceSaveInFlight = false
            if failed {
                self.isSourceDirty = true
            }
            if !self.savesQuiesced, self.sourceSaveQueued {
                self.sourceSaveQueued = false
                self.saveSourceAsync()
            } else {
                self.resumeSourceSaveWaiters()
            }
        }
    }

    func saveSource() {
        guard !isReadOnly else { return }
        sourceSaveTask?.cancel()
        sourceSaveTask = nil
        do {
            try store.saveSource(sourceText, projectID: project.id)
            isSourceDirty = false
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


    private func loadBodyPageRange(_ range: Range<Int>) -> String? {
        var text = ""
        for index in range {
            guard let page = store.loadBodyPage(project.id, index: index) else { return nil }
            text += page
        }
        return text
    }
}
