import Foundation

extension SelfCheck {
    @MainActor
    static func runNarrativeLedgersAndMemoryChecks() {
        // 验证增量脏写不会重写未修改的兄弟实体密文，以及轨道式情节图谱分叉与汇合拓扑。
        check("narrative.incrementalStoreAndRailLayout") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("frthink-inc-store-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let pid = "inc-book"

            let entityA = EntityPage(id: "e_a", kind: .character, name: "林昭", summary: "初版")
            let entityB = EntityPage(id: "e_b", kind: .location, name: "旧书店", summary: "初版")
            let t0 = Date(timeIntervalSince1970: 1_795_700_000)

            var graph = StoryGraph.makeInitial(rootID: "root", branchLabel: "主线", summary: "开篇", now: t0)
            try graph.appendNode(
                PlotNode(
                    id: "main_1",
                    parentID: "root",
                    branchLabel: "主线",
                    summary: "采纳正文：雨夜推门",
                    manuscriptAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 10, quote: "雨夜推门"),
                    createdAt: t0.addingTimeInterval(10)
                )
            )
            try graph.appendNode(
                PlotNode(
                    id: "side_1",
                    parentID: "main_1",
                    branchLabel: "支线",
                    summary: "采纳正文：地窖试探",
                    manuscriptAnchor: TextSpanAnchor.make(utf16Start: 10, utf16Length: 10, quote: "地窖试探"),
                    createdAt: t0.addingTimeInterval(20)
                ),
                moveHead: false
            )
            try graph.appendNode(
                PlotNode(
                    id: "main_2",
                    parentID: "main_1",
                    branchLabel: "主线",
                    summary: "采纳正文：钟楼会面",
                    manuscriptAnchor: TextSpanAnchor.make(utf16Start: 12, utf16Length: 8, quote: "钟楼会面"),
                    createdAt: t0.addingTimeInterval(25)
                )
            )
            try graph.appendNode(
                PlotNode(
                    id: "merge_1",
                    parentID: "main_2",
                    secondaryCausalParentIDs: ["side_1"],
                    branchLabel: "主线",
                    summary: "两线汇合",
                    manuscriptAnchor: TextSpanAnchor.make(utf16Start: 20, utf16Length: 10, quote: "两线汇合"),
                    createdAt: t0.addingTimeInterval(30)
                )
            )

            let ws1 = NarrativeWorkspace(storyGraph: graph, entityPages: ["e_a": entityA, "e_b": entityB])
            try files.narrative.saveWorkspace(ws1, previous: nil, projectID: pid)

            let bURL = files.narrative.entityFileURL(entityID: "e_b", projectID: pid)
            let pastDate = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: pastDate], ofItemAtPath: bURL.path)

            var ws2 = ws1
            ws2.entityPages["e_a"]?.summary = "更新摘要"
            try files.narrative.saveWorkspace(ws2, previous: ws1, projectID: pid)

            let bAttrs = try FileManager.default.attributesOfItem(atPath: bURL.path)
            let bMTime = bAttrs[.modificationDate] as? Date
            try expect(
                bMTime == pastDate,
                "未变更的兄弟实体文件不应被增量写盘重新覆盖"
            )

            let activeLayout = StoryActivePathLayout.build(graph: graph)
            let visibleIDs = Set(activeLayout.rows.map(\.id))
            let main1Row = activeLayout.rows.first { $0.id == "main_1" }
            let mergeRow = activeLayout.rows.first { $0.id == "merge_1" }
            try expect(
                visibleIDs.contains("main_1")
                    && visibleIDs.contains("main_2")
                    && visibleIDs.contains("merge_1")
                    && !visibleIDs.contains("side_1")
                    && activeLayout.totalNodeCount == 5
                    && (main1Row?.alternateBranches.contains { $0.tipNode.id == "side_1" && $0.branchLabel == "支线" } ?? false)
                    && activeLayout.otherBranchTips.contains { $0.tipNode.id == "side_1" }
                    && mergeRow?.isHead == true
                    && mergeRow?.node.secondaryCausalParentIDs == ["side_1"],
                "激活主路径布局应线性展开当前分支，并在分叉节点汇总可用支线入口与汇合关系"
            )
            return "增量脏写保护 + 激活主路径布局 ok"
        }

        // 验证分支作用域写作规则注入、回退历史后 ReFold 存根清理及叙事工作区超预算重试裁剪至预算内。
        check("narrative.branchDirectiveAndBudgetTrimming") {
            let t0 = Date(timeIntervalSince1970: 1_795_800_000)
            var graph = StoryGraph.makeInitial(rootID: "root", branchLabel: "主线", summary: "开篇", now: t0)
            let branchRule = AuthorDirective(
                id: "d_side",
                verbatimRule: "支线必须保留雨声与铜铎风响。",
                scope: .branch(id: "夜探支线"),
                createdAt: t0
            )
            try graph.appendNode(
                PlotNode(
                    id: "side_branch",
                    parentID: "root",
                    branchLabel: "夜探支线",
                    summary: "开启夜探支线",
                    delta: PlotNodeDelta(directiveAdds: [branchRule]),
                    createdAt: t0.addingTimeInterval(10)
                )
            )
            var workspace = NarrativeWorkspace(storyGraph: graph)
            try workspace.synchronizeMaterializedHead()

            var settings = AppSettings()
            settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-chat")]
            settings.activeProviderID = settings.providers[0].id

            let onBranch = NarrativeContextOrchestrator.compose(
                workspace: workspace,
                manuscript: "长街寂静。",
                history: [],
                userInstruction: "继续写",
                settings: settings,
                enabledUniverseEntryIDs: [],
                inputBudget: 16_000,
                enableTools: false
            )
            try expect(
                onBranch.messages.map(\.content).joined(separator: "\n").contains("支线必须保留雨声与铜铎风响"),
                "分支作用域写作规则应在处于对应分支时注入提示词"
            )

            try workspace.storyGraph.checkout(nodeID: "root")
            try workspace.synchronizeMaterializedHead()
            let onMain = NarrativeContextOrchestrator.compose(
                workspace: workspace,
                manuscript: "长街寂静。",
                history: [],
                userInstruction: "继续写",
                settings: settings,
                enabledUniverseEntryIDs: [],
                inputBudget: 16_000,
                enableTools: false
            )
            try expect(
                !onMain.messages.map(\.content).joined(separator: "\n").contains("支线必须保留雨声与铜铎风响"),
                "切回主线分支后不得继续注入其他分支局部写作规则"
            )

            // 验证对话缩短后 ReFold 清理过期存根键。
            let staleBoundary = ReFoldBoundary(
                boundaryTurnIndex: 6,
                stride: 3,
                foldedStepNotes: [0: "旧零", 5: "过期五"],
                deduplicatedStubs: [1: "step:0", 7: "step:2"]
            )
            let shrunk = ReFoldManager.apply(
                history: [.user("新首轮"), .assistant("新首答")],
                boundary: staleBoundary,
                modelContextWindow: 64_000,
                effectiveInputBudget: 16_000
            )
            try expect(
                shrunk.updatedBoundary.foldedStepNotes.isEmpty
                    && shrunk.updatedBoundary.deduplicatedStubs.isEmpty,
                "对话回退缩短后必须清理失效的 ReFold 存根记录"
            )

            // 验证开启叙事工作区且超预算时 retryAfterTrimming 可准确裁至预算内并回传 ReFold 边界。
            let longBody = String(repeating: "城楼夜雪落满石阶与铁甲。", count: 500)
            let tightSnapshot = WriterPromptSnapshot(
                action: .send(instruction: "继续写城楼"),
                manuscript: longBody,
                messages: [],
                world: WorldBook(),
                assistantSupplement: "",
                settings: settings,
                projectID: "trim-book",
                enabledUniverseEntryIDs: [],
                bodyPromptSendWhole: true,
                bodyPromptTailCodePoints: 12_000,
                continuationAnchor: nil,
                explicitBodyRange: .full,
                inputBudget: 1_800,
                narrativeWorkspace: workspace,
                enableReadOnlyTools: false
            )
            let trimResult = try WriterPromptBuilder.retryAfterTrimming(tightSnapshot)
            var trimmedAccepted = false
            if case .prepared(let trimmedPrepared) = trimResult {
                trimmedAccepted = trimmedPrepared.estimatedInputTokens <= 1_800
                    && trimmedPrepared.updatedReFoldBoundary != nil
            }
            try expect(trimmedAccepted, "叙事工作区超预算时 retryAfterTrimming 应成功收敛至预算以内")
            return "分支规则 + 存根清理 + 超预算收敛 ok"
        }

        // 验证单源实时账本直写与 ledgers.json 持久化/缺失回填、纯剧情因果脉络检索、多厂商工具序列化与缓存 BM25 回退。
        check("narrative.liveLedgersToolsAndCausalGraph") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("frthink-live-ledger-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let pid = "live-ledger-book"
            let t0 = Date(timeIntervalSince1970: 1_795_900_000)

            var graph = StoryGraph.makeInitial(rootID: "root", branchLabel: "主线", summary: "开篇", now: t0)
            try graph.appendNode(
                PlotNode(
                    id: "beat_a",
                    parentID: "root",
                    branchLabel: "主线",
                    summary: "码头接头",
                    manuscriptAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 8, quote: "老码头停着无灯乌篷"),
                    delta: PlotNodeDelta(
                        entityPageUpserts: [
                            EntityPage(id: "e_lin", kind: .character, name: "林昭", summary: "码头来客")
                        ],
                        factEvents: [
                            WorldFactEvent(
                                entityID: "e_lin",
                                attribute: WorldFactEvent.StandardAttribute.possession,
                                value: "青铜短匙",
                                nodeID: "beat_a",
                                quoteAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 8, quote: "怀里揣着青铜短匙"),
                                createdAt: t0.addingTimeInterval(5)
                            )
                        ]
                    ),
                    createdAt: t0.addingTimeInterval(10)
                )
            )
            try graph.appendNode(
                PlotNode(
                    id: "beat_b",
                    parentID: "beat_a",
                    branchLabel: "支线",
                    summary: "密室破译",
                    manuscriptAnchor: TextSpanAnchor.make(utf16Start: 10, utf16Length: 8, quote: "暗格夹层铜钥匙"),
                    createdAt: t0.addingTimeInterval(20)
                ),
                moveHead: false
            )
            try graph.appendNode(
                PlotNode(
                    id: "beat_c",
                    parentID: "beat_a",
                    secondaryCausalParentIDs: ["beat_b"],
                    branchLabel: "主线",
                    summary: "雨夜对峙",
                    manuscriptAnchor: TextSpanAnchor.make(utf16Start: 20, utf16Length: 10, quote: "两人同时掏出铜钥匙"),
                    createdAt: t0.addingTimeInterval(30)
                )
            )

            let ancestors = graph.causalAncestorSummaries(of: "beat_c", limit: 8)
            let ancestorJoined = ancestors.joined(separator: "\n")
            let impactedIDs = Set(graph.downstreamImpactedNodes(of: "beat_b").map(\.id))
            try expect(
                ancestorJoined.contains("码头接头")
                    && ancestorJoined.contains("密室破译")
                    && impactedIDs.contains("beat_c"),
                "纯剧情因果图谱应跨越汇合边提取双亲祖先脉络并准确找出下游受影响节拍"
            )

            let linPage = EntityPage(id: "e_lin", kind: .character, name: "林昭", summary: "码头来客")
            var workspace = NarrativeWorkspace(storyGraph: graph, entityPages: ["e_lin": linPage])
            let nodeCountBefore = workspace.storyGraph.nodes.count

            let liveDelta = PlotNodeDelta(
                directiveAdds: [
                    AuthorDirective(
                        id: "d_live",
                        verbatimRule: "雨夜戏禁止使用现代时钟词汇。",
                        createdAt: t0.addingTimeInterval(40)
                    )
                ],
                factEvents: [
                    WorldFactEvent(
                        entityID: "e_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "钟楼顶层",
                        nodeID: "direct",
                        quoteAnchor: TextSpanAnchor.make(utf16Start: 24, utf16Length: 6, quote: "登上钟楼顶层"),
                        createdAt: t0.addingTimeInterval(40)
                    )
                ],
                threadEvents: [
                    ProspectiveThreadEvent(
                        threadID: "th_bell",
                        kind: .plant,
                        goal: "铜钟裂痕",
                        activationCue: "敲响午夜钟声",
                        relatedEntityIDs: ["e_lin"],
                        intendedHorizonNodeOffset: 4,
                        evidenceAnchor: TextSpanAnchor.make(utf16Start: 28, utf16Length: 6, quote: "钟面生出细纹"),
                        nodeID: "direct",
                        createdAt: t0.addingTimeInterval(40)
                    )
                ]
            )
            let liveState = workspace.applyLedgerDelta(liveDelta)
            try expect(
                workspace.hasLiveLedgers
                    && workspace.storyGraph.nodes.count == nodeCountBefore
                    && liveState.directiveLedger.activeDirectives().count == 1
                    && liveState.activeFacts.values.contains { $0.value == "钟楼顶层" }
                    && liveState.threads["th_bell"]?.goal == "铜钟裂痕",
                "单源实时账本应支持 O(1) 原位更新且不向剧情图谱追加管理节点"
            )

            try files.narrative.saveWorkspace(workspace, previous: nil, projectID: pid)
            let ledgersURL = files.narrative.narrativeDirectory(pid).appendingPathComponent("ledgers.json")
            try expect(
                FileManager.default.fileExists(atPath: ledgersURL.path),
                "保存叙事工作区时必须写出加密的 ledgers.json 实时账本文件"
            )

            guard case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: pid) else {
                throw UnexpectedStoreStateError.notLoaded
            }
            try expect(
                reloaded.hasLiveLedgers
                    && reloaded.threads["th_bell"]?.goal == "铜钟裂痕"
                    && reloaded.activeFacts.values.contains { $0.value == "钟楼顶层" }
                    && reloaded.directives.activeDirectives().contains { $0.id == "d_live" },
                "从磁盘加载工作区应完整恢复实时账本与写作规则"
            )

            try FileManager.default.removeItem(at: ledgersURL)
            guard case .loaded(let backfilled) = files.narrative.loadWorkspaceState(projectID: pid) else {
                throw UnexpectedStoreStateError.notLoaded
            }
            try expect(
                backfilled.hasLiveLedgers
                    && backfilled.activeFacts.values.contains { $0.value == "青铜短匙" },
                "当 ledgers.json 缺失时加载路径应自动从图谱基线回填实时账本"
            )

            let toolCall = LLMToolCall(
                id: "tc_1",
                functionName: NarrativeReadTools.grepManuscriptName,
                arguments: #"{"pattern":"铜钟"}"#
            )
            let toolReq = LLMRequest(
                model: "claude-sonnet-4-5",
                messages: [
                    .system("系统提示"),
                    .user("检索铜钟线索"),
                    .assistantToolCalls([toolCall], content: ""),
                    .toolResult(callID: "tc_1", content: "第 2 页：铜钟裂痕贯顶。"),
                ],
                tools: NarrativeReadTools.definitions
            )

            let anthropicData = AnthropicClient.requestBody(for: toolReq, providerLevel: .high)
            let anthropicJSON = (try? JSONSerialization.jsonObject(with: anthropicData)) as? [String: Any]
            let anthropicMessages = (anthropicJSON?["messages"] as? [[String: Any]]) ?? []
            let anthropicTools = (anthropicJSON?["tools"] as? [[String: Any]]) ?? []
            let hasAnthropicToolUse = anthropicMessages.contains { msg in
                let blocks = (msg["content"] as? [[String: Any]]) ?? []
                return blocks.contains { ($0["type"] as? String) == "tool_use" && ($0["id"] as? String) == "tc_1" }
            }
            let hasAnthropicToolResult = anthropicMessages.contains { msg in
                let blocks = (msg["content"] as? [[String: Any]]) ?? []
                return blocks.contains {
                    ($0["type"] as? String) == "tool_result" && ($0["tool_use_id"] as? String) == "tc_1"
                }
            }
            try expect(
                hasAnthropicToolUse && hasAnthropicToolResult && !anthropicTools.isEmpty,
                "Anthropic 请求体必须准确序列化 tool_use 与 tool_result 轮次"
            )

            let geminiData = GeminiClient.requestBody(for: toolReq, providerLevel: .high)
            let geminiJSON = (try? JSONSerialization.jsonObject(with: geminiData)) as? [String: Any]
            let geminiContents = (geminiJSON?["contents"] as? [[String: Any]]) ?? []
            let geminiTools = (geminiJSON?["tools"] as? [[String: Any]]) ?? []
            let hasGeminiCall = geminiContents.contains { item in
                let parts = (item["parts"] as? [[String: Any]]) ?? []
                return parts.contains { part in
                    let call = part["functionCall"] as? [String: Any]
                    return (call?["name"] as? String) == NarrativeReadTools.grepManuscriptName
                }
            }
            let hasGeminiResponse = geminiContents.contains { item in
                let parts = (item["parts"] as? [[String: Any]]) ?? []
                return parts.contains { part in
                    let resp = part["functionResponse"] as? [String: Any]
                    return (resp?["name"] as? String) == NarrativeReadTools.grepManuscriptName
                }
            }
            try expect(
                hasGeminiCall && hasGeminiResponse && !geminiTools.isEmpty,
                "Gemini 请求体必须准确序列化 functionCall 与 functionResponse 轮次"
            )

            let page0 = "老码头青石阶下压着半截铜钥匙，林昭曾在此低声立誓。"
            let page1 = String(repeating: "风吹长街灯影微明。", count: 30) + "\n夜雨未歇，林昭独自望向街角。"
            let fullManuscript = page0 + "\n\n" + page1
            var bm25 = ManuscriptIndex.IncrementalBM25Index()
            _ = bm25.updatePage(index: 0, text: page0, utf16Start: 0)
            _ = bm25.updatePage(index: 1, text: page1, utf16Start: (page0 as NSString).length + 2)

            var settings = AppSettings()
            settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-chat")]
            settings.activeProviderID = settings.providers[0].id

            let composed = NarrativeContextOrchestrator.compose(
                workspace: workspace,
                manuscript: fullManuscript,
                history: [],
                userInstruction: "查明铜钥匙下落",
                settings: settings,
                enabledUniverseEntryIDs: [],
                tailCodePointLimitOverride: 20,
                inputBudget: 16_000,
                enableTools: false,
                bm25Index: bm25
            )
            let mergedPrompt = composed.messages.map(\.content).joined(separator: "\n")
            try expect(
                composed.usedFallbackBM25
                    && mergedPrompt.contains("老码头青石阶下压着半截铜钥匙")
                    && mergedPrompt.contains("码头接头")
                    && mergedPrompt.contains("密室破译"),
                "关闭原生工具时编排器应使用缓存增量 BM25 召回早期正文，并将多亲本因果脉络注入工作区"
            )

            try expect(
                workspace.storyGraph.plannedBeatSummary() == nil,
                "已关联正文的节点不应误判为待写规划节拍"
            )
            try workspace.storyGraph.appendNode(
                PlotNode(
                    id: "plan_d",
                    parentID: "beat_c",
                    branchLabel: "主线",
                    summary: "码头当面拆穿假信",
                    createdAt: t0.addingTimeInterval(45)
                )
            )
            try expect(
                workspace.storyGraph.plannedBeatSummary() == "[主线] 码头当面拆穿假信",
                "未绑定正文的当前规划节拍应被准确提取"
            )
            let plannedPrompt = NarrativeContextOrchestrator.compose(
                workspace: workspace,
                manuscript: fullManuscript,
                history: [],
                userInstruction: "继续写",
                settings: settings,
                enabledUniverseEntryIDs: [],
                inputBudget: 16_000,
                enableTools: false,
                bm25Index: bm25
            )
            let plannedText = plannedPrompt.messages.map(\.content).joined(separator: "\n")
            try expect(
                plannedText.contains("【本幕待写目标】") && plannedText.contains("码头当面拆穿假信"),
                "当前待写规划节拍必须直接注入提示词工作区，不得被祖先过滤误伤"
            )

            let syncSession = ProjectSession(
                project: Project(id: "sync-book", title: "测试书"),
                payload: ProjectPayload(),
                source: "",
                translations: [],
                store: files,
                readOnly: true
            )
            _ = syncSession.ensureNarrativeWorkspace()
            syncSession.payload.world.styleTemplate = "短句白描，重动作少形容。"
            syncSession.payload.world.summaryEnabled = true
            syncSession.payload.world.longTermRules = "全书禁止出现现代热兵器。"
            syncSession.payload.world.characters = [
                CharacterCard(id: "c_shen", name: "沈夜", identity: "守夜人")
            ]
            syncSession.syncWorldChangesIntoNarrativeWorkspace(
                syncLegacyCharacters: true,
                syncLongTermRules: true
            )

            let syncedState = syncSession.ensureNarrativeWorkspace().currentState()
            try expect(
                syncSession.narrativeWorkspace?.preservedStyle.styleTemplate == "短句白描，重动作少形容。"
                    && syncedState.entityPages["c_shen"]?.identity == "守夜人"
                    && syncedState.directiveLedger.activeDirectives().contains {
                        $0.verbatimRule == "全书禁止出现现代热兵器。"
                    },
                "世界书流程写回的人物、仿写模板与长期规则应同步进叙事工作区"
            )

            syncSession.payload.world.longTermRules = "全书保持冷峻克制笔调。"
            syncSession.syncWorldChangesIntoNarrativeWorkspace(
                syncLegacyCharacters: true,
                syncLongTermRules: true
            )
            let updatedRules = syncSession.ensureNarrativeWorkspace()
                .currentState()
                .directiveLedger
                .activeDirectives()
                .map(\.verbatimRule)
            try expect(
                updatedRules.contains("全书保持冷峻克制笔调。")
                    && !updatedRules.contains("全书禁止出现现代热兵器。"),
                "更新长期规则后应替换旧导入规则，避免新旧条目并存冲突"
            )

            return "实时账本 + 纯因果图谱 + 多端工具请求 + BM25 回退 + 规划目标 + 同步联动 ok"
        }

        // 验证撤回对话关联剧情节拍级联修剪/撤销恢复、四类设定抽取合并及级联删除。
        check("narrative.entityExtractionAndRollback") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("frthink-entity-rollback-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let session = ProjectSession(
                project: Project(id: "rollback-book", title: "回退与设定测试"),
                payload: ProjectPayload(),
                source: "",
                translations: [],
                store: files,
                readOnly: true
            )
            var ws = session.ensureNarrativeWorkspace()
            let t0 = Date(timeIntervalSince1970: 1_796_000_000)

            try ws.storyGraph.appendNode(
                PlotNode(
                    id: "c1",
                    parentID: "root",
                    branchLabel: "主线",
                    summary: "第一幕",
                    manuscriptAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 4, quote: "雨落石阶"),
                    sourceMessageID: "msg_ai_1",
                    delta: PlotNodeDelta(
                        entityPageUpserts: [
                            EntityPage(id: "char_lin", kind: .character, name: "林昭")
                        ],
                        factEvents: [
                            WorldFactEvent(
                                entityID: "char_lin",
                                attribute: WorldFactEvent.StandardAttribute.location,
                                value: "青石巷",
                                nodeID: "c1"
                            )
                        ]
                    ),
                    createdAt: t0.addingTimeInterval(10)
                )
            )
            try ws.storyGraph.appendNode(
                PlotNode(
                    id: "c2",
                    parentID: "c1",
                    branchLabel: "主线",
                    summary: "第二幕",
                    manuscriptAnchor: TextSpanAnchor.make(utf16Start: 4, utf16Length: 4, quote: "推门入室"),
                    sourceMessageID: "msg_ai_2",
                    delta: PlotNodeDelta(
                        factEvents: [
                            WorldFactEvent(
                                entityID: "char_lin",
                                attribute: WorldFactEvent.StandardAttribute.location,
                                value: "暗室",
                                nodeID: "c2"
                            )
                        ],
                        epistemicBeliefs: [
                            EpistemicBelief(
                                characterID: "char_lin",
                                topic: "暗格",
                                believedTruth: "已打开",
                                knowsSecret: true,
                                updatedAtNodeID: "c2"
                            )
                        ]
                    ),
                    createdAt: t0.addingTimeInterval(20)
                )
            )
            try ws.synchronizeMaterializedHead()
            session.noteNarrativeWorkspaceUpdated(ws)

            guard let savedSnapshot = session.pruneStoryNodes(forMessageIDs: ["msg_ai_1"]) else {
                try expect(false, "撤回绑定节拍的消息时必须剪除对应节拍及其下游子节拍")
                return ""
            }
            try expect(
                session.narrativeWorkspace?.storyGraph.nodes["c1"] == nil
                    && session.narrativeWorkspace?.storyGraph.nodes["c2"] == nil
                    && session.narrativeWorkspace?.storyGraph.headNodeID == "root"
                    && session.narrativeWorkspace?.activeFacts.isEmpty == true
                    && session.narrativeWorkspace?.epistemicBeliefs.isEmpty == true,
                "撤回早期消息应级联修剪其引出的剧情子树并将头节点与支线账本同步退回根节拍"
            )

            session.restoreStoryRollback(savedSnapshot)
            let restoredState = session.narrativeWorkspace?.currentState()
            try expect(
                session.narrativeWorkspace?.storyGraph.nodes["c1"] != nil
                    && session.narrativeWorkspace?.storyGraph.nodes["c2"] != nil
                    && session.narrativeWorkspace?.storyGraph.headNodeID == "c2"
                    && restoredState?.facts(for: "char_lin").first?.value == "暗室"
                    && restoredState?.beliefs(for: "char_lin").first?.believedTruth == "已打开",
                "撤销撤回提示条后应完整恢复先前修剪的剧情线及对应的支线事实与认知"
            )

            try session.addPlotBeat(summary: "夜探：地窖试探")
            _ = session.pruneStoryNodes(
                forMessageIDs: ["msg_u_3"],
                removedUserContents: ["夜探：地窖试探（触发伏笔）"]
            )
            try expect(
                session.narrativeWorkspace?.storyGraph.headNodeID == "c2"
                    && !(session.narrativeWorkspace?.storyGraph.nodes.values.contains {
                        $0.summary == "夜探：地窖试探"
                    } ?? false),
                "撤回携带规划节拍指令的用户消息时应同步清理未动笔的同名规划节拍"
            )

            let existingChar = EntityPage(
                id: "char_lin",
                kind: .character,
                name: "林昭",
                aliases: ["阿昭"],
                summary: "初入码头",
                currentFactIDs: ["fact_1"],
                conflictWarnings: ["待核对旧伤"],
                enabled: true,
                updatedAt: t0
            )
            let extractRaw = """
            {"entities":[
              {"id":"char_lin","kind":"character","name":"林昭","aliases":["林捕快"],"identity":"巡夜捕快","summary":"发现暗格铜匙","voice_profile":"言简意赅","hard_boundaries":["绝不留活口"]},
              {"id":"","kind":"location","name":"旧书店","aliases":["沈记书铺"],"identity":"接头据点","summary":"地窖通往河道"},
              {"id":"","kind":"artifact","name":"青铜短匙","aliases":[],"identity":"库房钥匙","summary":"齿痕缺角"},
              {"id":"","kind":"lore","name":"宵禁律","aliases":[],"identity":"城防制度","summary":"亥时后禁行主街"}
            ]}
            """
            let parsed = try NarrativeEntityExtractor.parseEntities(
                from: extractRaw,
                existingPages: [existingChar],
                now: t0.addingTimeInterval(30)
            )
            let byKind = Dictionary(grouping: parsed.upserts, by: \.kind)
            let mergedLin = parsed.upserts.first { $0.id == "char_lin" }
            try expect(
                parsed.added == 3
                    && parsed.updated == 1
                    && byKind[.character]?.count == 1
                    && byKind[.location]?.count == 1
                    && byKind[.artifact]?.count == 1
                    && byKind[.lore]?.count == 1
                    && mergedLin?.summary.contains("初入码头") == true
                    && mergedLin?.summary.contains("发现暗格铜匙") == true
                    && mergedLin?.aliases.contains("阿昭") == true
                    && mergedLin?.aliases.contains("林捕快") == true
                    && mergedLin?.conflictWarnings == ["待核对旧伤"]
                    && mergedLin?.currentFactIDs == ["fact_1"],
                "设定提取器应覆盖四类设定并在更新已有设定时保留原告警、原别名与事实索引"
            )

            var delWorkspace = NarrativeWorkspace(storyGraph: StoryGraph.makeInitial(now: t0))
            delWorkspace.applyLedgerDelta(
                PlotNodeDelta(
                    entityPageUpserts: [existingChar],
                    factEvents: [
                        WorldFactEvent(entityID: "char_lin", attribute: "所在地", value: "旧书店", nodeID: "root")
                    ],
                    epistemicBeliefs: [
                        EpistemicBelief(characterID: "char_lin", topic: "密室", believedTruth: "未知", knowsSecret: false, updatedAtNodeID: "root")
                    ]
                )
            )
            let deleted = delWorkspace.deleteEntityPage(id: "char_lin")
            try expect(
                deleted
                    && delWorkspace.entityPages["char_lin"] == nil
                    && delWorkspace.activeFacts.isEmpty
                    && delWorkspace.epistemicBeliefs.isEmpty,
                "删除设定档案时应同步级联清除绑定到该设定的已知事实与角色认知"
            )

            return "撤回修剪恢复 + 四类设定提取合并 + 级联删除 ok"
        }

        // 验证五项记忆补强：分支账本隔离与全局保留、工具开启下轻量保底预检+金字塔/POV注入、
        // 新实体自动发现去重、分层金字塔滚动汇总，以及 pendingSync/activePOV 持久化往返。
        check("narrative.memorySystemUpgrades") {
            let t0 = Date(timeIntervalSince1970: 1_795_900_000)
            let lin = EntityPage(id: "c_lin", kind: .character, name: "林昭", aliases: ["阿昭"])
            let shen = EntityPage(id: "c_shen", kind: .character, name: "沈砚")
            let globalRule = AuthorDirective(
                id: "d_global",
                verbatimRule: "全文维持冷峻克制笔触。",
                scope: .global,
                createdAt: t0
            )
            let rootInit = PlotNode(
                id: "root",
                branchLabel: "主线",
                summary: "开篇",
                delta: PlotNodeDelta(
                    directiveAdds: [globalRule],
                    entityPageUpserts: [lin, shen]
                ),
                createdAt: t0
            )
            var graph = StoryGraph(rootNodeID: "root", headNodeID: "root", nodes: ["root": rootInit])
            try graph.appendNode(
                PlotNode(
                    id: "main_1",
                    parentID: "root",
                    branchLabel: "主线",
                    summary: "林昭独探码头",
                    delta: PlotNodeDelta(
                        factEvents: [
                            WorldFactEvent(entityID: "c_lin", attribute: "location", value: "老码头", nodeID: "main_1", authority: .canonProseQuote)
                        ],
                        epistemicBeliefs: [
                            EpistemicBelief(characterID: "c_lin", topic: "暗门", believedTruth: "通向江边", knowsSecret: true, authority: .canonProseQuote, updatedAtNodeID: "main_1"),
                            EpistemicBelief(characterID: "c_shen", topic: "内鬼", believedTruth: "赵二才是叛徒", knowsSecret: true, authority: .canonProseQuote, updatedAtNodeID: "main_1"),
                        ],
                        threadEvents: [
                            ProspectiveThreadEvent(threadID: "th_a", kind: .plant, goal: "归还铜匙", nodeID: "main_1")
                        ]
                    ),
                    createdAt: t0.addingTimeInterval(10)
                )
            )
            try graph.appendNode(
                PlotNode(
                    id: "branch_b",
                    parentID: "root",
                    branchLabel: "支线B",
                    summary: "改走北门客栈",
                    delta: PlotNodeDelta(
                        factEvents: [
                            WorldFactEvent(entityID: "c_lin", attribute: "location", value: "北门客栈", nodeID: "branch_b", authority: .canonProseQuote)
                        ]
                    ),
                    createdAt: t0.addingTimeInterval(20)
                ),
                moveHead: false
            )

            var ws = NarrativeWorkspace(storyGraph: graph)
            try ws.synchronizeMaterializedHead()
            let manualLore = EntityPage(id: "lore_manual", kind: .lore, name: "海禁密令", identity: "子时闭港")
            ws.applyLedgerDelta(PlotNodeDelta(entityPageUpserts: [manualLore]), sourceNodeID: "main_1")

            let branchBState = try ws.checkoutBranch(to: "branch_b", now: t0.addingTimeInterval(30))
            try expect(
                branchBState.threads["th_a"] == nil
                    && branchBState.epistemicBeliefs["c_lin\u{1F}暗门"] == nil
                    && branchBState.activeFacts["c_lin\u{1F}location"]?.value == "北门客栈"
                    && branchBState.directiveLedger.activeDirectives().contains { $0.id == "d_global" }
                    && branchBState.entityPages["lore_manual"] != nil,
                "切换支线后应隔离目标分支账本事件，同时保留全局规则与手动新增设定页"
            )

            let mainRestored = try ws.checkoutBranch(to: "main_1", now: t0.addingTimeInterval(40))
            try expect(
                mainRestored.threads["th_a"] != nil
                    && mainRestored.activeFacts["c_lin\u{1F}location"]?.value == "老码头"
                    && mainRestored.entityPages["lore_manual"] != nil,
                "回切旧分支时应完整恢复该支线的缓存账本快照而不丢失增量"
            )

            ws.pyramid = NarrativePyramid(
                volumeOneLiners: ["第一卷：雾港潮声下的暗线初现"],
                closedPlotlines: ["林昭在旧书店识破伪造信函"],
                recentSceneCards: ["雨夜潜行至老码头岸边"]
            )
            let p0 = "林昭记得老码头青石阶下压着半截铜钥匙，雨点打在石缝间发出闷响。"
            let p1 = String(repeating: "夜色沉沉，潮声漫过堤岸。", count: 12) + "林昭与沈砚在廊下对视。"
            let fullText = p0 + "\n\n" + p1
            var bm25 = ManuscriptIndex.IncrementalBM25Index()
            _ = bm25.updatePage(index: 0, text: p0, utf16Start: 0)
            _ = bm25.updatePage(index: 1, text: p1, utf16Start: (p0 as NSString).length + 2)

            var settings = AppSettings()
            settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-chat")]
            settings.activeProviderID = settings.providers[0].id

            let composed = NarrativeContextOrchestrator.compose(
                workspace: ws,
                manuscript: fullText,
                history: [],
                userInstruction: "铜钥匙，老码头，留意沈砚神色",
                settings: settings,
                enabledUniverseEntryIDs: [],
                tailCodePointLimitOverride: 40,
                inputBudget: 16_000,
                enableTools: true,
                povCharacterID: "c_lin",
                bm25Index: bm25
            )
            let merged = composed.messages.map(\.content).joined(separator: "\n")
            let volumeCount = merged.components(separatedBy: "第一卷：雾港潮声下的暗线初现").count - 1
            try expect(
                !composed.usedFallbackBM25
                    && volumeCount == 1
                    && !composed.frozenSystemPrefix.contains("第一卷：雾港潮声下的暗线初现")
                    && !composed.frozenSystemPrefix.contains("bookIndexLines")
                    && merged.contains("第一卷：雾港潮声下的暗线初现")
                    && merged.contains("林昭在旧书店识破伪造信函")
                    && merged.contains("高关联早期细节预检")
                    && merged.contains("老码头青石阶下压着半截铜钥匙")
                    && !merged.contains("赵二才是叛徒"),
                "开启工具时应把易变卷纲置于动态槽位以维持冻结前缀稳定性，并保持 POV 私有认知隔离"
            )

            var oneHopWS = ws
            let zhaoOffStage = EntityPage(id: "c_zhao", kind: .character, name: "赵二", identity: "漕帮暗桩")
            oneHopWS.applyLedgerDelta(
                PlotNodeDelta(
                    entityPageUpserts: [zhaoOffStage],
                    factEvents: [
                        WorldFactEvent(
                            entityID: "c_lin",
                            attribute: WorldFactEvent.StandardAttribute.relation,
                            value: "暗中追查赵二行踪",
                            nodeID: "main_1",
                            authority: .canonProseQuote
                        )
                    ]
                ),
                sourceNodeID: "main_1"
            )
            let oneHopPrompt = NarrativeContextOrchestrator.compose(
                workspace: oneHopWS,
                manuscript: "林昭独自站在老码头石阶前。",
                history: [],
                userInstruction: "林昭查看码头潮水",
                settings: settings,
                enabledUniverseEntryIDs: [],
                tailCodePointLimitOverride: 40,
                inputBudget: 16_000,
                enableTools: false
            )
            let oneHopJoined = oneHopPrompt.messages.map(\.content).joined(separator: "\n")
            try expect(
                oneHopPrompt.onStageEntityIDs.contains("c_lin")
                    && !oneHopPrompt.onStageEntityIDs.contains("c_zhao")
                    && oneHopJoined.contains("【关联离场实体（一跳）】")
                    && oneHopJoined.contains("赵二")
                    && oneHopJoined.contains("漕帮暗桩"),
                "纯符号一跳关系扩展应将在场实体关系指向的离场启用实体轻量带入上下文"
            )

            var recencyBM25 = ManuscriptIndex.IncrementalBM25Index()
            let rP0 = "青铜短匙静静躺在潮湿石缝里。"
            let rP1 = String(repeating: "风吹过长廊暮色渐沉。", count: 3)
            let rP2 = "青铜短匙静静躺在潮湿石缝里。"
            _ = recencyBM25.updatePage(index: 0, text: rP0, utf16Start: 0)
            _ = recencyBM25.updatePage(index: 1, text: rP1, utf16Start: (rP0 as NSString).length + 2)
            _ = recencyBM25.updatePage(
                index: 2,
                text: rP2,
                utf16Start: (rP0 as NSString).length + (rP1 as NSString).length + 4
            )
            let recencyHits = recencyBM25.recall(
                queryTerms: ["青铜短匙"],
                instructionText: "石缝",
                excludeTrailingUTF16: 0,
                maxResults: 1,
                maxTokens: 500
            )
            try expect(
                recencyHits.first?.index == 2 && recencyHits.first?.text == rP2,
                "BM25 词法得分相近时应借助极轻加法近因决胜优先召回更近段落"
            )

            var deleteBranchWS = ws
            _ = deleteBranchWS.deleteEntityPage(id: "c_lin")
            let afterDeleteToB = try deleteBranchWS.checkoutBranch(to: "branch_b", now: t0.addingTimeInterval(50))
            let afterDeleteToMain = try deleteBranchWS.checkoutBranch(to: "main_1", now: t0.addingTimeInterval(60))
            try expect(
                afterDeleteToB.entityPages["c_lin"] == nil
                    && afterDeleteToB.facts(for: "c_lin").isEmpty
                    && afterDeleteToMain.entityPages["c_lin"] == nil
                    && afterDeleteToMain.facts(for: "c_lin").isEmpty,
                "全局删除实体档案后跨分支切换不得在快照重放中复活该实体及其残留事实"
            )

            let excerpt = "沈清秋推开松鹤楼的后门，低声提起那只南诏秘匣。"
            let discoveryJSON = """
            {"new_entities":[
              {"name":"林昭","kind":"character","identity":"重复实体"},
              {"name":"松鹤楼","kind":"location","identity":"南城茶楼","quote":"松鹤楼的后门"},
              {"name":"南诏秘匣","kind":"artifact","identity":"紫檀木盒","aliases":["秘匣"]},
              {"name":"莫须有刺客","kind":"character","identity":"原文不存在"}
            ],"facts":[]}
            """
            let discovered = try NarrativeDeltaExtractor.parseDelta(
                from: discoveryJSON,
                excerpt: excerpt,
                nodeID: "main_1",
                knownEntities: [lin]
            )
            try expect(
                discovered.delta.entityPageUpserts.count == 2
                    && Set(discovered.delta.entityPageUpserts.map(\.name)) == ["松鹤楼", "南诏秘匣"],
                "增量解析应自动发现原文中出现的新实体，过滤已知实体与无原文依据的幻觉实体"
            )

            var pyramid = NarrativePyramid(
                recentSceneCards: ["幕1", "幕2", "幕3", "幕4", "幕5", "幕6"]
            )
            try expect(NarrativePyramidConsolidator.needsSceneRollup(in: pyramid), "6 张场拍卡应触发阶段滚动汇总")
            let cards = NarrativePyramidConsolidator.pendingSceneCardsForRollup(in: pyramid)
            let sceneSummary = NarrativePyramidConsolidator.deterministicFallbackSummary(cards, maxChars: 120)
            NarrativePyramidConsolidator.applySceneRollup(summary: sceneSummary, consumedCount: cards.count, to: &pyramid)
            try expect(
                pyramid.recentSceneCards == ["幕5", "幕6"] && pyramid.closedPlotlines.count == 1,
                "阶段滚动汇总后应保留最近 2 张场拍卡并压入 closedPlotlines"
            )

            pyramid.closedPlotlines = (1...10).map { "阶段\($0)" }
            try expect(NarrativePyramidConsolidator.needsVolumeRollup(in: pyramid), "10 条阶段摘要应触发卷纲滚动汇总")
            let plots = NarrativePyramidConsolidator.pendingPlotlinesForRollup(in: pyramid)
            let volSummary = NarrativePyramidConsolidator.deterministicFallbackSummary(plots, maxChars: 150)
            NarrativePyramidConsolidator.applyVolumeRollup(summary: volSummary, consumedCount: plots.count, to: &pyramid)
            try expect(
                pyramid.closedPlotlines == ["阶段9", "阶段10"] && pyramid.volumeOneLiners.count == 1,
                "卷纲滚动汇总后应保留最近 2 条阶段摘要并压入 volumeOneLiners"
            )

            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("frthink-mem-upgrade-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tempRoot) }
            let files = FileStore(root: tempRoot)
            ws.pendingSyncNodeIDs = ["main_1", "main_2"]
            ws.activePOVCharacterID = "c_lin"
            try files.narrative.saveWorkspace(ws, projectID: "mem_p1")
            if case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: "mem_p1") {
                try expect(
                    reloaded.pendingSyncNodeIDs == ["main_1", "main_2"]
                        && reloaded.activePOVCharacterID == "c_lin",
                    "待补抽节点队列与激活 POV 视角必须经 manifest 加密往返持久化"
                )
            } else {
                throw UnexpectedStoreStateError.notLoaded
            }

            return "分支账本隔离 + 混合预检 + 新实体自动发现 + 金字塔滚动 + POV/脏队列持久化 ok"
        }

    }
}
