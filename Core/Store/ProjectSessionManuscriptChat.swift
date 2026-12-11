import Foundation

extension ProjectSession {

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
    func adjustOffsetsForManuscriptEdit(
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

        guard var workspace = narrativeState else { return }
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
                updatedText: baseOffset == 0 ? newText : "",
                knownEntities: Array(workspace.currentState().entityPages.values)
            )
            workspaceChanged = true
        }

        if workspaceChanged {
            noteNarrativeStateUpdated(workspace)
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
    func scanChaptersIfNeeded(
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
        narrativeState = NarrativeState(storyGraph: StoryGraph.makeInitial(now: now))
        lastSavedNarrativeState = nil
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
        try? saveNarrativeStateNow()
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
        let previousText = payload.manuscript
        let ns = previousText as NSString
        let safe = max(0, min(offset, ns.length))
        let updated = ns.replacingCharacters(
            in: NSRange(location: safe, length: 0),
            with: text
        )
        payload.manuscript = updated
        adjustOffsetsForManuscriptEdit(oldText: previousText, newText: updated)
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
        let previousText = payload.manuscript
        let updated = ns.replacingCharacters(
            in: NSRange(location: start, length: safeLength),
            with: ""
        )
        payload.manuscript = updated
        adjustOffsetsForManuscriptEdit(oldText: previousText, newText: updated)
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
        if var workspace = narrativeState {
            workspace.anchorIndex = AnchorIndex()
            workspace.latestStyleLint = nil
            workspace.syncedManuscriptUTF16Offset = 0
            noteNarrativeStateUpdated(workspace)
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
            self.narrativeState = workspace
            self.lastSavedNarrativeState = workspace
            self.isNarrativeCorrupted = false
        case .corrupted:
            self.narrativeState = nil
            self.lastSavedNarrativeState = nil
            self.isNarrativeCorrupted = true
        case .missing:
            self.narrativeState = nil
            self.lastSavedNarrativeState = nil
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
