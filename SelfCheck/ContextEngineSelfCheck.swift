#if DEBUG
import Foundation

extension SelfCheck {

    static func runContextEngineChecks() {
        // 统一叙事编排、语域门控、因果截断与架构回归断言
        check("writer.orchestratorAndRegressions") {
            var ws = NarrativeState()
            ws.applyLedgerDelta(
                PlotNodeDelta(
                    entityPageUpserts: [
                        EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "旧书店店主"),
                        EntityPage(id: "c_off", kind: .character, name: "远方配角", identity: "闲人"),
                    ],
                    factEvents: [
                        WorldFactEvent(
                            id: "f_loc",
                            entityID: "c_lin",
                            attribute: "location",
                            value: "客栈二楼",
                            nodeID: ws.storyGraph.headNodeID,
                            authority: .canonProseQuote
                        ),
                    ],
                    threadEvents: [
                        ProspectiveThreadEvent(
                            threadID: "th_seal",
                            kind: .plant,
                            goal: "半枚印章",
                            activationCue: "揭开印章所属势力",
                            nodeID: ws.storyGraph.headNodeID
                        ),
                    ]
                ),
                sourceNodeID: ws.storyGraph.headNodeID
            )
            let settings = AppSettings()
            let prepared = WriterPromptBuilder.prepare(
                WriterPromptSnapshot(
                    action: .send(instruction: "林昭推开窗观察街面"),
                    manuscript: "夜色已深，林昭坐在客栈里。",
                    messages: [],
                    world: WorldBook(),
                    settings: settings,
                    projectID: "book-state",
                    enabledUniverseEntryIDs: [],
                    bodyPromptSendWhole: false,
                    bodyPromptTailCodePoints: 1_000,
                    continuationAnchor: nil,
                    explicitBodyRange: .full,
                    inputBudget: 16_000,
                    narrativeState: ws
                )
            )
            let systemText = prepared.messages.first(where: { $0.role == "system" })?.content ?? ""
            let lastUser = prepared.messages.last?.content ?? ""
            try expect(
                !systemText.contains("半枚印章") && !systemText.contains("客栈二楼"),
                "动态场景工作记忆不应写入 system 前缀破坏缓存"
            )
            try expect(
                lastUser.contains("林昭推开窗观察街面") && lastUser.contains("客栈二楼"),
                "尾部工作区应包含用户指令与在场状态"
            )

            // 回归 1：AnchorExtractor.appendPage 同页分块不得抹除前块锚点
            var anchorIdx = AnchorIndex()
            let entities = [EntityPage(id: "c_lin", kind: .character, name: "林昭")]
            AnchorExtractor.appendPage("林昭推开了第一扇木门。", pageIndex: 0, baseUTF16Offset: 0, knownEntities: entities, to: &anchorIdx)
            AnchorExtractor.appendPage("林昭走上第二层石阶。", pageIndex: 0, baseUTF16Offset: 3_500, knownEntities: entities, to: &anchorIdx)
            let hasFirstChunk = anchorIdx.anchors.contains { $0.span.utf16Start < 100 }
            let hasSecondChunk = anchorIdx.anchors.contains { $0.span.utf16Start >= 3_500 }
            try expect(
                hasFirstChunk && hasSecondChunk,
                "同页多块 AnchorExtractor.appendPage 必须同时保留前块与后块锚点"
            )

            // 回归 2：ReFoldManager 不得重复计算已折叠前缀导致每轮前移边界
            var longHistory: [LLMMessage] = []
            for i in 0..<12 {
                longHistory.append(.user("第\(i)轮：" + String(repeating: "内容", count: 80)))
                longHistory.append(.assistant("回复\(i)：" + String(repeating: "正文", count: 80)))
            }
            let firstFold = ReFoldManager.apply(
                history: longHistory,
                boundary: ReFoldBoundary(boundaryTurnIndex: 0, stride: 4),
                modelContextWindow: 32_000,
                effectiveInputBudget: 2_000,
                allowRestoreTool: false
            )
            let secondFold = ReFoldManager.apply(
                history: longHistory,
                boundary: firstFold.updatedBoundary,
                modelContextWindow: 32_000,
                effectiveInputBudget: 2_000,
                allowRestoreTool: false
            )
            try expect(
                secondFold.updatedBoundary.boundaryTurnIndex == firstFold.updatedBoundary.boundaryTurnIndex,
                "ReFold 折叠后在相同历史上再次调用不得继续前移 boundaryTurnIndex"
            )

            // 场景动态匹配文风参考（MUSE 语域对齐与宁缺毋滥门控）
            let combatSample = PromptAssembly.Corpus(
                libraryID: "lib",
                libraryName: "节选",
                entryID: "s_combat",
                entryName: "[场景:动作｜节奏:快｜对白:低] 短句动作交锋与节奏压迫",
                category: "仿写样本",
                text: "刀光一闪。他侧身避开，反手扣住对方手腕。"
            )
            let dialogueSample = PromptAssembly.Corpus(
                libraryID: "lib",
                libraryName: "节选",
                entryID: "s_dlg",
                entryName: "[场景:对白｜节奏:中｜对白:高] 人物对白试探与言外之意留白",
                category: "仿写样本",
                text: "“茶凉了。”他没有抬头。“凉了正好醒神。”"
            )
            let routed = StyleDistiller.styleReferenceBlock(
                from: [combatSample, dialogueSample],
                maxSamples: 1,
                instructionText: "写一段两人喝茶试探的克制对白",
                queryText: "茶盏轻响。"
            )
            try expect(
                routed.injectedEntryIDs == ["s_dlg"] && routed.block != nil,
                "文风参考应按结构化语域标签优先匹配契合当前场景的样本"
            )
            let mismatchFiltered = StyleDistiller.styleReferenceBlock(
                from: [dialogueSample],
                maxSamples: 1,
                instructionText: "写一段大雨荒原环境描写",
                queryText: "暴雨倾盆而下，他独自穿过荒原石阶，风声灌满长廊，远山灯火熄灭。"
            )
            try expect(
                mismatchFiltered.injectedEntryIDs.isEmpty && mismatchFiltered.block == nil,
                "描写/叙述场景遇到对白语域样本时应严格按语域门控返回 nil（宁缺毋滥）"
            )

            // 因果截断（Causal Cutoff）：锚点之后的未来文本不得被 BM25 召回
            let pastChapter = "第一章：林昭在雾港城捡到一枚玄铁令牌。\n"
                + String(repeating: "街巷行人匆匆而过。\n", count: 25)
            let midCurrent = "第五章：林昭正准备前往客栈。"
            let futureSpoiler = "\n第十章未来剧透：其实玄铁令牌是南疆王族信物。"
            let fullBook = pastChapter + midCurrent + futureSpoiler
            let causalEnd = (pastChapter + midCurrent as NSString).length
            let recalledPast = ManuscriptIndex.recallHistoricalExcerpts(
                fullManuscript: fullBook,
                activeWindowText: midCurrent,
                queryTerms: ["林昭", "玄铁令牌", "南疆王族"],
                instructionText: "玄铁令牌是什么",
                causalLimit: causalEnd
            ).map(\.text).joined(separator: "\n")
            try expect(
                recalledPast.contains("雾港城") && !recalledPast.contains("南疆王族信物"),
                "BM25 检索必须遵守因果截断，不得泄漏锚点之后的未来剧情"
            )
            return "统一叙事编排 / Anchor 分块保留 / ReFold 缓存稳定 / 因果截断 ok"
        }

        // 流式 <think>...</think> 剥离状态机与原生客户端请求体协议验证
        check("llm.thinkTagStreamSplitter") {
            var inlineSplitter = ThinkTagStreamSplitter()
            let iEvents = inlineSplitter.push("<th") + inlineSplitter.push("ink>思考</think>\r\n正文")
                + inlineSplitter.finish()
            let inlineReasoning = iEvents.compactMap {
                if case .reasoning(let s) = $0 { return s }
                return nil
            }.joined()
            let inlineProse = iEvents.compactMap {
                if case .delta(let s) = $0 { return s }
                return nil
            }.joined()
            try expect(
                inlineReasoning == "思考" && inlineProse == "正文",
                "普通流式遇到 <think>...</think> 应自动剥离进 reasoning"
            )

            let nonStreamSplit = ThinkTagStreamSplitter.stripThinkTags(
                from: "<think>\n内部推演</think>\n真正正文内容"
            )
            try expect(
                nonStreamSplit.reasoning == "内部推演" && nonStreamSplit.prose == "真正正文内容",
                "非流式 stripThinkTags 应剥离 <think> 与正文"
            )

            // 独立 Gemini 原生客户端协议与 baseURL 规范化自检
            let normalizedGeminiURL = GeminiClient.normalizedBaseURL(
                "https://generativelanguage.googleapis.com/v1beta/"
            )
            try expect(
                normalizedGeminiURL == "https://generativelanguage.googleapis.com"
                    && ProviderKind.gemini.defaultBaseURL == "https://generativelanguage.googleapis.com"
                    && ModelCatalog.latest(for: .gemini) == "gemini-4-carbon",
                "Gemini 独立服务商的域名规范化与默认模型应正确"
            )
            let geminiBody = GeminiClient.requestBody(
                for: LLMRequest(
                    model: "gemini-4-carbon",
                    messages: [.system("系统设定"), .user("第一句"), .assistant("回复")],
                    stream: true,
                    temperature: 0.7,
                    maxTokens: 2048
                ),
                provider: ProviderSetting(kind: .gemini, model: "gemini-4-carbon", thinkingLevel: .high)
            )
            let geminiJSON = String(data: geminiBody, encoding: .utf8) ?? ""
            try expect(
                geminiJSON.contains("\"systemInstruction\"")
                    && geminiJSON.contains("\"model\"")
                    && geminiJSON.contains("\"thinkingConfig\""),
                "Gemini 原生请求体应包含 systemInstruction、model 角色与 thinkingConfig"
            )
            return "ThinkTagStreamSplitter / Gemini 原生协议 ok"
        }

        // 端侧 BM25 仅检索未被末尾窗口覆盖的早期历史片段
        check("store.manuscriptBM25Recall") {
            let early = "第一章：林昭在雾港城老码头买下一艘黑木船，船舱暗格里藏着一张泛黄海图。\n"
            let filler = String(repeating: "夜风吹过长街，众人各自沉默赶路。\n", count: 30)
            let recent = "第十章：林昭站在客栈二楼，望着远处海面。"
            let full = early + filler + recent
            let recalled = ManuscriptIndex.recallHistoricalExcerpts(
                fullManuscript: full,
                activeWindowText: recent,
                queryTerms: ["林昭", "海图"],
                instructionText: "林昭取出早年买船时藏起来的东西"
            )
            try expect(!recalled.isEmpty, "应召回早期黑木船与海图设定")
            let combined = recalled.map(\.text).joined(separator: "\n")
            try expect(combined.contains("泛黄海图"), "召回内容应包含早期硬事实")
            try expect(!combined.contains("站在客栈二楼"), "不应重复召回当前末尾窗口已有的片段")
            return "BM25 早期历史召回 \(recalled.count) 段 ok"
        }

    }
}
#endif
