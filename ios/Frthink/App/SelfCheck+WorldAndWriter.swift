import Foundation

extension SelfCheck {
    @MainActor
    static func runWorldAndWriterChecks() {
        // 事件字段并段：模型按行输出单句时，不可直接展示为短句列表
        check("world.eventProse") {
            let raw = #"{"events":[{"title":"雨夜","scene":"旧书店。\n雨声很密。","development":"她推门。\n他抬头。","consequence":"两人相认。"}]}"#
            let events = try WorldJSON.parseEvents(raw)
            try expect(events.count == 1, "应解析出一条事件")
            try expect(
                events[0].scene == "旧书店。雨声很密。",
                "场景换行未并段：\(events[0].scene)"
            )
            try expect(
                events[0].development == "她推门。他抬头。",
                "经过换行未并段：\(events[0].development)"
            )

            // 空行作为段落分隔：段内合并单句，段间保留换行，避免长段落文本被压缩为单一文本块
            let paragraphic = #"{"events":[{"title":"雨夜","development":"她推门。\n他抬头。\n\n两人对视。\n谁都没说话。","consequence":"相认。"}]}"#
            let split = try WorldJSON.parseEvents(paragraphic)
            try expect(
                split[0].development == "她推门。他抬头。\n\n两人对视。谁都没说话。",
                "空行分段未保留：\(split[0].development)"
            )

            // 缺失标点、半角标点及列表符号均需在解析阶段完成修正
            let messy = #"{"events":[{"title":"雨夜。","scene":"- 旧书店\n- 雨声很密","development":"她推门.\n他抬头!","consequence":"两人相认"}]}"#
            let fixed = try WorldJSON.parseEvents(messy)
            try expect(fixed[0].title == "雨夜", "标题应去掉句读：\(fixed[0].title)")
            try expect(
                fixed[0].scene == "旧书店，雨声很密。",
                "列表符号或分隔标点未修：\(fixed[0].scene)"
            )
            try expect(
                fixed[0].development == "她推门。他抬头！",
                "半角标点未转全角：\(fixed[0].development)"
            )
            try expect(
                fixed[0].consequence == "两人相认。",
                "段末缺句号未补：\(fixed[0].consequence)"
            )

            // 反向宽度变换来自 Foundation；中文行里的半角标点通过其转换为全角标点
            try expect(
                ",".applyingTransform(.fullwidthToHalfwidth, reverse: true) == "，",
                "Foundation 反向宽度变换不可用"
            )

            let edge = #"{"events":[{"title":" 雨夜！！ ","scene":"她推门，。他抬头","development":"她推门 。他抬头。。","consequence":"他说：“走...”"}]}"#
            let cleaned = try WorldJSON.parseEvents(edge)
            try expect(cleaned[0].title == "雨夜", "标题未去句读：\(cleaned[0].title)")
            try expect(
                cleaned[0].scene == "她推门。他抬头。",
                "逗号紧贴句号未清：\(cleaned[0].scene)"
            )
            try expect(
                cleaned[0].development == "她推门。他抬头。",
                "重复句号或标点前空格未清：\(cleaned[0].development)"
            )
            try expect(
                cleaned[0].consequence == "他说：“走……”",
                "省略号未统一：\(cleaned[0].consequence)"
            )
            return "事件字段并段与标点修复 ok"
        }

        // 大作品模式：不少于 50 万码点采用单前缀策略，前缀按 1.2 安全系数控制上下文预算
        check("world.wholeTextPlan") {
            let threshold = WorldDigest.wholeTextCodePointThreshold
            try expect(
                WorldDigest.usesWholeTextPass(String(repeating: "甲", count: threshold)),
                "达到阈值时应走大书模式"
            )
            try expect(
                !WorldDigest.usesWholeTextPass(String(repeating: "甲", count: threshold - 1)),
                "低于阈值时不应走大书模式"
            )
            let text = String(repeating: "甲", count: 200)
            let prefix = WorldDigest.prefixChunk(of: text, tokenBudget: 100)
            try expect(
                !prefix.isEmpty && prefix.count < text.count,
                "前缀应非空且短于全文，实际 \(prefix.count)"
            )
            try expect(
                TokenEstimator.estimate(prefix) <= 100,
                "前缀超出预算：\(TokenEstimator.estimate(prefix))"
            )
            try expect(
                WorldDigest.prefixChunk(of: text, tokenBudget: 10_000) == text,
                "预算充足时应返回全文"
            )
            return "大书阈值 / 前缀切分 ok"
        }

        // P11/P53 的块形状是「一行一个字段：值」。合并按换行追加新事实，
        // 字段值中的换行符在渲染时需替换为「；」，避免产生无标签前缀的悬空行。
        check("world.fieldOneLine") {
            // 合并真实产出的形状：`appended` 用换行接新事实。
            let mergedPersonality = WorldMerge.appended("冷静。", "克制。")
            try expect(
                mergedPersonality.contains("\n"),
                "前置条件不成立：合并结果应是多行"
            )
            let card = CharacterCard(
                name: "林昭",
                personality: mergedPersonality,
                relationshipAttitudes: "对沈默：信任。\n对店主：警惕。",
                customEntries: [
                    CharacterCard.CustomEntry(title: "口癖", body: "嗯。\n哦。")
                ]
            )
            let block = PromptLibrary.characterBlock(for: card)
            for line in block.split(separator: "\n", omittingEmptySubsequences: false) {
                guard !line.hasPrefix("# ") else { continue }
                try expect(line.contains("："), "人物卡出现无标签续行：\(line)")
            }
            try expect(
                block.contains("性格：冷静。；克制。"),
                "字段内换行没有压成「；」：\(block)"
            )

            let events = PromptComposer.renderEvents([
                EventCard(
                    title: "雨夜来客",
                    scene: "旧书店。\n雨声很密。",
                    characters: ["林昭"],
                    cause: "找书。\n顺路。",
                    development: "进门。",
                    consequence: "相认。"
                )
            ])
            for line in events.split(separator: "\n", omittingEmptySubsequences: false) {
                guard !line.hasPrefix("【") else { continue }
                try expect(line.contains("："), "事件卡出现无标签续行：\(line)")
            }
            try expect(
                events.contains("起因：找书。；顺路。"),
                "事件字段换行没有压平：\(events)"
            )
            return "人物卡/事件卡字段单行渲染 ok"
        }

        // 说明文字包含括号时不可误作为 JSON 截断边界；代码块围栏与空数组均需支持正确解析。
        check("world.jsonExtraction") {
            let withNote = "先说明一下（[别名] 也要写全）：\n{\"characters\":[{\"name\":\"林昭\"}]}"
            let parsed = try WorldJSON.parseWorldRefresh(withNote)
            try expect(
                parsed.characters.first?.name == "林昭",
                "前置说明里的方括号截走了 JSON"
            )
            let fenced = "```json\n{\"characters\":[{\"name\":\"沈默\"}]}\n```"
            try expect(
                try WorldJSON.parseWorldRefresh(fenced).characters.first?.name == "沈默",
                "围栏 JSON 未解析"
            )
            try expect(try WorldJSON.parseEvents("[]").isEmpty, "空数组应解析成没有事件")
            return "JSON 提取 / 围栏 / 空数组 ok"
        }

        // 事件卡人物字段仅接受数组或分隔字符串；对象或数值类型需按规范报错，
        // 禁止静默处理为无人物角色。
        check("world.eventCharacters") {
            let bad = #"{"events":[{"title":"甲","characters":[{"name":"林昭"}]}]}"#
            do {
                _ = try WorldJSON.parseEvents(bad)
                throw Failure(message: "对象形态的 characters 应当报错")
            } catch let error as WorldJSONError {
                try expect(
                    error.localizedDescription.contains("事件卡人物格式无效"),
                    "报错文案不对：\(error.localizedDescription)"
                )
            }
            let ok = try WorldJSON.parseEvents(
                #"{"events":[{"title":"甲","characters":"林昭、沈默"}]}"#
            )
            try expect(ok.first?.characters == ["林昭", "沈默"], "分隔字符串未解析成人物")
            return "事件卡人物格式校验 ok"
        }

        // 规则编辑页：页面处于打开状态且 AI 更新相同字段时，若草稿未被修改则采用新值，
        // 若已被修改则保留用户编辑内容（防止「完成」操作以旧草稿覆盖 AI 生成结果）。
        check("world.ruleDraftSync") {
            try expect(
                WorldRuleDraftSync.decision(draft: "旧", baseline: "旧") == .adoptExternal,
                "没动过草稿时应收下外部新值"
            )
            try expect(
                WorldRuleDraftSync.decision(draft: "旧", baseline: "改过") == .keepDraft,
                "用户改过草稿时不应被外部新值覆盖"
            )
            return "规则草稿同步判定 ok"
        }

        // 手动「用最近对话更新」仅获取未摘要的用户消息，连续触发两次不重复消费。
        check("world.rulesPendingMessages") {
            let messages = [
                ChatMessage(id: "u1", role: .user, content: "第一条"),
                ChatMessage(id: "a1", role: .assistant, content: "回复"),
                ChatMessage(id: "u2", role: .user, content: "第二条"),
                ChatMessage(id: "u3", role: .user, content: "第三条"),
            ]
            let pending = WorldRulesWorkflow.pendingUserMessages(
                messages,
                summarized: ["u1", "u2"]
            )
            try expect(
                pending.map(\.id) == ["u3"],
                "已摘要消息被重复消费：\(pending.map(\.id))"
            )
            return "手动更新只看未摘要消息 ok"
        }

        // 长期规则「停止」：请求返回后若被取消，禁止写入摘要与新增历史版本；
        // 调用方接收到 .cancelled 时跳过写盘。
        check("world.rulesCancelKeepsSummary") {
            var world = WorldBook()
            _ = world.applySummaryUpdate(content: "旧规则", newKeys: [], now: 100)
            let revisions = world.summaryPreviousRevisions
            let updatedAt = world.summaryUpdatedAt
            let selected = [ChatMessage(id: "u1", role: .user, content: "新要求")]

            var cancelledWorld = world
            let cancelledCommit = WorldRulesWorkflow.applyRulesResult(
                "新规则",
                selected: selected,
                now: 200,
                cancelled: true,
                world: &cancelledWorld
            )
            try expect(
                cancelledCommit == .cancelled,
                "取消后应返回 cancelled，实际 \(cancelledCommit)"
            )
            try expect(cancelledWorld.longTermRules == "旧规则", "取消后规则被改写")
            try expect(
                cancelledWorld.summaryPreviousRevisions == revisions,
                "取消后历史版本变了"
            )
            try expect(
                cancelledWorld.summaryUpdatedAt == updatedAt,
                "取消后更新时间变了"
            )

            // 对照：同一份结果未取消时会写入，验证上述取消断言有效且非假阳性。
            var appliedWorld = world
            let appliedCommit = WorldRulesWorkflow.applyRulesResult(
                "新规则",
                selected: selected,
                now: 200,
                cancelled: false,
                world: &appliedWorld
            )
            try expect(appliedCommit == .updated, "未取消时应写入，实际 \(appliedCommit)")
            try expect(appliedWorld.longTermRules == "新规则", "未取消时没有写入")
            return "取消不写摘要 / 不新增历史 ok"
        }

        // 素材断点：仅在正文前缀未变更时继续断点处理，正文变更则重新开始全量归纳。
        check("world.materialCheckpoint") {
            let manuscript = String(repeating: "甲", count: 100)
            let prefix = String(manuscript.prefix(40))
            var world = WorldBook()
            world.materialSourceProgress["imitation"] = MaterialSourceProgress(
                processedUtf16: 40,
                prefixHash: ContentHash.of(prefix),
                promptHash: ContentHash.of("P40-P43")
            )
            try expect(
                WorldMaterialWorkflow.materialStart(
                    manuscript,
                    key: "imitation",
                    world: world
                ) == 40,
                "前缀没变时应从断点继续"
            )
            world.materialSourceProgress["imitation"] = MaterialSourceProgress(
                processedUtf16: 40,
                prefixHash: ContentHash.of("别的正文"),
                promptHash: ContentHash.of("P40-P43")
            )
            try expect(
                WorldMaterialWorkflow.materialStart(
                    manuscript,
                    key: "imitation",
                    world: world
                ) == 0,
                "前缀对不上时应从头归纳"
            )
            return "素材断点 / 前缀哈希 ok"
        }

        // P53 的已有事件随段数线性增长；按输入预算只保留最近的卡。
        check("world.materialBudget") {
            let events = (0..<500).map { index in
                EventCard(
                    title: "事件\(index)",
                    cause: String(repeating: "因", count: 40)
                )
            }
            let all = WorldMaterialWorkflow.promptEvents(events, budget: 1_000_000)
            try expect(all.count == events.count, "预算充足时应带全部事件：\(all.count)")
            let trimmed = WorldMaterialWorkflow.promptEvents(events, budget: 300)
            try expect(trimmed.count < events.count, "预算不足时没有裁剪")
            try expect(
                trimmed.last?.title == events.last?.title,
                "裁剪应保留最新的事件卡"
            )
            try expect(
                WorldMaterialWorkflow.promptEvents(events, budget: 0).isEmpty,
                "预算为 0 时不应带已有事件"
            )
            return "\(events.count) 张 → \(trimmed.count) 张 ok"
        }

        // 已有事件因上下文预算被裁减为空时，接口协议仍保持增量模式（P49/P51），不回退至初次归纳。
        check("world.eventIncrementalContract") {
            let messages = PromptComposer.eventMessages(
                existingEvents: [],
                digest: "本段正文",
                incremental: true
            )
            let system = messages.first?.content ?? ""
            try expect(
                system.contains(PromptLibrary.eventContractIncremental),
                "裁剪掉 P53 后退回了初次契约"
            )
            let user = messages.last?.content ?? ""
            try expect(
                !user.contains(PromptLibrary.existingPlotOutlineTitle),
                "已有事件为空时不应生成 P53 块"
            )
            return "裁剪后仍走增量契约 ok"
        }

        // 取消状态归一化：世界四类任务（刷新/事件/文风/规则）统一使用该谓词判断
        // 用户是否终止操作，误判将导致错误提示或将取消判定为成功。
        check("world.cancellationShape") {
            try expect(CancellationError().isLLMCancellation, "结构化取消未识别")
            try expect(LLMError.cancelled.isLLMCancellation, "LLMError.cancelled 未识别")
            try expect(
                URLError(.cancelled).isLLMCancellation,
                "URLSession 取消未识别"
            )
            try expect(
                !URLError(.timedOut).isLLMCancellation,
                "超时被当成了取消"
            )
            return "取消三形状归一 ok"
        }

        // 19 · 正文尾部窗口保存：窗口之前的页不动，窗口页替换后能拼回全文
        check("store.windowSave") {
            let files = FileStore()
            let projectID = "selfcheck-window-\(UUID().uuidString)"
            let prefix = String(repeating: "甲", count: 32_000)
            let oldTail = String(repeating: "旧", count: 8_000)
            let newTail = String(repeating: "乙", count: 100)
            try files.saveBody(prefix + oldTail, chapters: [], projectID: projectID)
            try files.saveBodyWindow(
                newTail,
                startPage: 1,
                windowStart: 32_000,
                prefixCharacterCount: 32_000,
                chapters: [],
                projectID: projectID
            )
            let loaded = files.loadFullPayload(projectID)
            try expect(
                loaded.manuscript == prefix + newTail,
                "窗口保存后拼回的正文不对"
            )
            try expect(
                files.loadBodyMeta(projectID)?.pageCount == 2,
                "窗口保存后的页数不对"
            )
            try? FileManager.default.removeItem(
                at: files.projectDirectory(projectID)
            )
            return "窗口页替换 / 全文拼回 ok"
        }

        // 18 · 阅读分页取文：块索引稳定，块跨页时拼接正确
        check("stream.window") {
            var window = StreamingTextWindow(maxCharacters: 8, trimStep: 4)
            let first = window.rendered(String(repeating: "a", count: 10))
            try expect(first.reset, "首次超窗应重置")
            try expect(first.text.hasPrefix("…\n"), "超窗应带省略标记")
            let second = window.rendered(String(repeating: "a", count: 11))
            try expect(!second.reset, "窗口未满前应纯追加")
            try expect(second.text.hasPrefix(first.text), "追加结果应保留旧前缀")
            let trimmed = window.rendered(String(repeating: "b", count: 40))
            try expect(trimmed.reset, "超过 max+trimStep 应重置")
            try expect(
                trimmed.text == "…\n" + String(repeating: "b", count: 8),
                "重置后只保留窗口大小"
            )
            let shrunk = window.rendered(String(repeating: "c", count: 10))
            try expect(shrunk.reset, "文本缩短后应重置窗口")
            try expect(
                shrunk.text == "…\n" + String(repeating: "c", count: 8),
                "缩短后仍保留末尾窗口"
            )
            return "\(second.text.count) 字追加 / \(trimmed.text.count) 字重置 ok"
        }

        check("reader.pageSource") {
            let pages = ["0123456789", "abcdefghij", "KLMNOPQRST"]
            let source = ReaderPageSource(
                pageCount: pages.count,
                pageSize: 10,
                loader: { pages[$0] }
            )
            try expect(
                source.text(in: NSRange(location: 8, length: 6)) == "89abcd",
                "跨页切片不对"
            )
            try expect(source.fullText == pages.joined(), "整本读取不对")

            let blocks = BodyBlockIndex.blocks(from: "第一段\n\n第二段")
            try expect(blocks.count == 2, "块数不对：应 2，实际 \(blocks.count)")
            return "跨页切片 / 块索引 ok"
        }

        // 提示词组装迁移至后台后，输出结构需严格保持：system与历史上下文与当前轮指令；
        // 续写场景将正文片段注入为 assistant 消息。
        check("writer.promptAssembly") {
            var settings = AppSettings()
            settings.globalPreset = "全局预设"
            var world = WorldBook()
            world.plotOutline = "旧梗概不应进提示词"
            world.events = [
                EventCard(
                    title: "雨夜来客",
                    scene: "旧书店",
                    characters: ["林昭"],
                    cause: "找书",
                    development: "陌生人进门",
                    consequence: "答应第二天帮忙"
                )
            ]
            let manuscript = "开头标记" + String(repeating: "甲", count: 6_000) + "末尾片段"
            var snapshot = WriterPromptSnapshot(
                action: .send(instruction: "写到雨停"),
                manuscript: manuscript,
                messages: [
                    ChatMessage(role: .user, content: "上一轮"),
                    ChatMessage(role: .assistant, content: "上一段回复"),
                ],
                world: world,
                assistantSupplement: "",
                settings: settings,
                projectID: "writer-check",
                enabledUniverseEntryIDs: [],
                bodyPromptSendWhole: false,
                bodyPromptTailCodePoints: 5_000,
                continuationAnchor: nil,
                explicitBodyRange: .full,
                inputBudget: 100_000
            )
            let prepared = WriterPromptBuilder.prepare(snapshot)
            try expect(!prepared.messages.isEmpty, "组装结果为空")
            try expect(prepared.messages.first?.role == "system", "首条应为 system")
            try expect(prepared.messages.last?.role == "user", "末条应为本轮指令")
            try expect(
                prepared.messages.last?.content.contains("写到雨停") == true,
                "本轮指令没有进请求"
            )
            try expect(
                prepared.sourceIds.contains("body:authoritative"),
                "正文块没有进来源列表"
            )
            let system = prepared.messages.first?.content ?? ""
            let joinedMessages = prepared.messages.map(\.content).joined(separator: "\n")
            try expect(joinedMessages.contains("末尾片段"), "正文末尾片段没有进请求")
            try expect(!joinedMessages.contains("开头标记"), "只发末尾时仍带了正文开头")
            try expect(system.contains("雨夜来客"), "事件卡没有渲染进剧情梗概块")
            try expect(
                !system.contains("旧梗概不应进提示词"),
                "剧情梗概块错误地使用了 plotOutline 死字段"
            )

            // 没有事件卡时 P08 整块不出现，也不回落到 plotOutline。
            snapshot.world.events = []
            let withoutEvents = WriterPromptBuilder.prepare(snapshot)
            try expect(
                !withoutEvents.sourceIds.contains("world:plot-outline"),
                "没有事件卡时仍生成了剧情梗概块"
            )

            snapshot.action = .continueWriting
            let continuation = WriterPromptBuilder.prepare(snapshot)
            let assistantMatches = continuation.messages.filter {
                $0.role == "assistant" && $0.content.hasSuffix("上一段回复")
            }
            try expect(
                assistantMatches.count == 1,
                "续写应只回灌一次最近助手片段，实际 \(assistantMatches.count) 次"
            )

            // 历史超预算裁剪时，必须保留权威正文块，只丢弃更早的聊天轮次。
            var tightSnapshot = snapshot
            tightSnapshot.action = .send(instruction: "继续写")
            tightSnapshot.manuscript = "第一章 正文锚点"
            tightSnapshot.messages = (0..<12).flatMap { idx in
                [
                    ChatMessage(role: .user, content: String(repeating: "旧指令\(idx) ", count: 40)),
                    ChatMessage(role: .assistant, content: String(repeating: "旧回复\(idx) ", count: 40))
                ]
            }
            tightSnapshot.inputBudget = 600
            let tightPrepared = WriterPromptBuilder.prepare(tightSnapshot)
            try expect(
                tightPrepared.messages.contains { $0.role == "user" && $0.content.contains("第一章 正文锚点") },
                "超预算裁剪时不应丢弃权威正文块"
            )
            try expect(
                tightPrepared.omittedHistoryMessages > 0,
                "超预算时应裁剪旧聊天历史"
            )
            try expect(
                OpenAICompatiblePreset.match(baseURL: "https://api.kimi.com/coding/v1") == .custom
                    && OpenAICompatiblePreset.match(baseURL: "https://api.moonshot.cn/v1") == .kimi
                    && OpenAICompatiblePreset.match(baseURL: "https://open.bigmodel.cn/api/paas/v4") == .zai,
                "OpenAI 兼容预设反推不准确"
            )

            // 动态按需激活：仅在超预算时筛选命中/黏性人物并保持原始顺序，并将远期无关事件压缩为单行脉络。
            var manyChars: [CharacterCard] = (0..<8).map {
                CharacterCard(
                    id: "c\($0)",
                    name: "路人\($0)",
                    identity: String(repeating: "背景设定", count: 30)
                )
            }
            manyChars.append(CharacterCard(id: "c_target", name: "沈照", aliases: ["阿照"]))
            let manyEvents: [EventCard] = (0..<10).map {
                EventCard(
                    id: "e\($0)",
                    title: "事件\($0)",
                    characters: $0 == 0 ? ["沈照"] : ["路人\($0)"],
                    consequence: String(repeating: "结果\($0) ", count: 20)
                )
            }
            var dynWorld = WorldBook()
            dynWorld.characters = manyChars
            dynWorld.events = manyEvents
            let dynSel = DynamicContextSelector.select(
                world: dynWorld,
                scanText: "阿照推门进屋",
                inputBudget: 400,
                stickyCharacterIDs: ["c2"],
                stickyEventIDs: [],
                enabled: true
            )
            try expect(
                dynSel.characters.contains { $0.id == "c_target" }
                    && dynSel.characters.contains { $0.id == "c2" }
                    && dynSel.characters.count < manyChars.count,
                "超预算时动态人物筛选应保留别名命中与 Sticky 角色并过滤无关路人"
            )
            try expect(
                dynSel.renderedEvents.contains("【前情脉络】")
                    && dynSel.renderedEvents.contains("• 【事件1】")
                    && dynSel.renderedEvents.contains("【事件9】"),
                "超预算时动态事件分层应保留近期/关联事件全貌并压缩远期无关事件"
            )

            // 深度蒸馏器：语言统计、成段节选抽取、语域标签解析与显式隔离参考块构造。
            let sampleProse = String(repeating: "风过长街。他按住刀柄，没有回头。“进来。”门后有人低声道。\n", count: 15)
            let fp = StyleDistiller.analyzeFingerprint(sampleProse)
            let exemplars = StyleDistiller.selectExemplarPassages(from: sampleProse)
            let shortSingleSentence = StyleDistiller.selectExemplarPassages(from: "他推开门，看见走廊尽头站着一个人。")
            let parsedReg = StyleDistiller.parseRegister(from: "[场景:动作｜节奏:快｜对白:低] 短句交锋推进节奏")
            let styleRef = StyleDistiller.styleReferenceBlock(
                from: [
                    PromptAssembly.Corpus(
                        libraryID: "lib1",
                        libraryName: "本书节选",
                        entryID: "e1",
                        entryName: "[场景:动作｜节奏:快｜对白:低] 雨夜长街对峙短句控制",
                        category: "仿写样本",
                        text: "风过长街。他按住刀柄，没有回头。"
                    ),
                ],
                maxSamples: 1,
                instructionText: "写一段雨夜动作交锋",
                queryText: "雨夜长街。"
            )
            try expect(
                fp.averageSentenceLength > 0
                    && fp.dialogueRatio > 0
                    && !exemplars.isEmpty
                    && shortSingleSentence.isEmpty
                    && parsedReg.sceneType == "动作"
                    && parsedReg.tempo == "快"
                    && parsedReg.dialogueDensity == "低"
                    && parsedReg.technique == "短句交锋推进节奏",
                "深度蒸馏器应正确统计语言特征、等距抽取成段节选，并解析结构化语域标签"
            )
            try expect(
                styleRef.block?.body.contains("<style_reference_only") == true
                    && styleRef.block?.body.contains("雨夜长街对峙短句控制") == true
                    && styleRef.injectedEntryIDs == ["e1"],
                "文风参考块应使用显式隔离标签并注入解析后的纯技法指令"
            )
            var isolatedSettings = AppSettings()
            isolatedSettings.corpusEnabled = true
            isolatedSettings.corpusLibraries = [
                CorpusLibrary(
                    name: "本书节选 · 甲",
                    entries: [CorpusEntry(source: "distill-1", title: "甲节选", text: "甲书正文")],
                    enabled: true,
                    projectID: "book-a"
                ),
                CorpusLibrary(
                    name: "通用语料",
                    entries: [CorpusEntry(source: "s1", title: "通用", text: "通用表达")],
                    enabled: true,
                    projectID: nil
                ),
            ]
            let bookBAssembly = PromptAssembly.from(
                world: WorldBook(),
                manuscript: "",
                assistantSupplement: "",
                settings: isolatedSettings,
                projectID: "book-b",
                enabledUniverseEntryIDs: []
            )
            try expect(
                bookBAssembly.corpus.count == 1 && bookBAssembly.corpus[0].entryName == "通用",
                "切换书时应仅注入全局语料或本书绑定语料，不得串入他书节选"
            )
            let orderAssembly = PromptAssembly.from(
                world: WorldBook(),
                manuscript: "这是当前的权威正文末尾。",
                assistantSupplement: "",
                settings: AppSettings(),
                projectID: "order-test",
                enabledUniverseEntryIDs: []
            )
            let ordered = PromptComposer.writingMessages(
                assembly: orderAssembly,
                history: [.user("历史1"), .assistant("回复1")],
                userInstruction: "继续",
                fewShotMessages: [.user("【示例】雨夜长街对峙"), .assistant("风过长街。他按住刀柄，没有回头。")]
            )
            let fewShotIdx = ordered.firstIndex(where: { $0.content.contains("雨夜长街对峙") }) ?? Int.max
            let bodyIdx = ordered.firstIndex(where: { $0.content.contains("这是当前的权威正文末尾") }) ?? -1
            try expect(
                fewShotIdx < bodyIdx,
                "示例轮次若传入应位于权威正文之前，避免紧贴末尾干扰续写衔接"
            )
            return "\(prepared.messages.count) 条消息 / \(prepared.estimatedInputTokens) tokens"
        }

        runContextEngineChecks()
        runNarrativeChecks()

        // 世界刷新协议：原版 APK 刷新入口传递增量参数 true（C0592r0.java:35），
        // 世界创建入口传递 false（M1/D1.java:60）；两个调用分支不可混用。
        check("world.refreshContract") {
            let cards = [CharacterCard(name: "林昭")]
            let refresh = PromptComposer.worldRefreshMessages(
                existingCharacters: cards,
                existingStyleTemplate: "旧模板",
                digest: "雨夜正文",
                incremental: true
            )
            let refreshSystem = refresh.first?.content ?? ""
            let refreshUser = refresh.last?.content ?? ""
            try expect(refreshSystem.contains("林昭"), "刷新丢了 P30 已有角色卡")
            try expect(
                refreshSystem.contains(PromptLibrary.readonlyIncrementalBaselineTitle),
                "刷新没有生成 P31 基线"
            )
            try expect(
                refreshSystem.contains(PromptLibrary.incrementalCharacterClause),
                "刷新没有追加 P24 增量契约"
            )
            try expect(
                refreshUser.contains("只返回正文中此前没有的新事实"),
                "刷新没有走 P28 增量指令"
            )

            let initial = PromptComposer.worldRefreshMessages(
                existingCharacters: cards,
                existingStyleTemplate: "旧模板",
                digest: "雨夜正文",
                incremental: false
            )
            let initialSystem = initial.first?.content ?? ""
            let initialUser = initial.last?.content ?? ""
            try expect(
                !initialSystem.contains(PromptLibrary.readonlyIncrementalBaselineTitle),
                "世界建立仍生成 P31 基线"
            )
            try expect(
                !initialSystem.contains(PromptLibrary.incrementalCharacterClause),
                "世界建立仍追加 P24"
            )
            try expect(
                !initialUser.contains("只返回正文中此前没有的新事实"),
                "世界建立的 user 指令仍走 P28"
            )
            return "刷新增量 / 建立非增量分流 ok"
        }

        // 提示词回看：大型快照按 token 总量控制，小型快照仍保留 30 条上限
        check("writer.snapshotBudget") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("frthink-snapshot-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "snapshot-book", title: "快照测试")
            let session = ProjectSession(
                project: project,
                payload: ProjectPayload(),
                source: "",
                translations: [],
                store: files
            )
            let big = String(repeating: "字", count: 120_000)
            for _ in 0..<4 {
                session.recordRequestSnapshot(
                    model: "deepseek-chat",
                    messages: [.user(big)],
                    sourceIds: [],
                    omittedHistoryMessages: 0,
                    maxTokens: 4_096,
                    inputBudgetTokens: 32_768,
                    contextWindow: 64_000
                )
            }
            try expect(
                session.payload.requestSnapshots.count <= 2,
                "大快照没有按 token 上限裁剪：\(session.payload.requestSnapshots.count)"
            )
            for index in 0..<40 {
                session.recordRequestSnapshot(
                    model: "deepseek-chat",
                    messages: [.user("短消息 \(index)")],
                    sourceIds: [],
                    omittedHistoryMessages: 0,
                    maxTokens: 4_096,
                    inputBudgetTokens: 32_768,
                    contextWindow: 64_000
                )
            }
            try expect(
                session.payload.requestSnapshots.count <= 30,
                "小快照没有按条数封顶：\(session.payload.requestSnapshots.count)"
            )
            return "\(session.payload.requestSnapshots.count) 条快照 ok"
        }

        // 切至后台、切换书稿及导出操作均依赖持久化完全结束：saveNowAndWait 返回后磁盘
        // 必须已写入最新数据。此项需实际 await 异步写盘任务，置于最后独立执行。
        checkAsync("archive.saveNowAndWait") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("frthink-wait-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "wait-book", title: "等待写盘")
            try files.saveProject(project)
            try files.savePayload(ProjectPayload(), projectID: project.id)
            let session = ProjectSession(
                project: project,
                payload: ProjectPayload(),
                source: "",
                translations: [],
                store: files
            )
            session.updateManuscript("落盘标记：等写盘结束")
            await session.saveNowAndWait()
            let reloaded = try FileStore(root: root).loadVerifiedFullPayload(project.id)
            try expect(
                reloaded.manuscript == "落盘标记：等写盘结束",
                "saveNowAndWait 返回后磁盘还是旧内容：\(reloaded.manuscript)"
            )
            return "saveNowAndWait 后读盘一致"
        }

        // 0.8.213 对齐：create_character_card 工具请求与 400 无条件关 thinking 重试
        check("llm.createCharacterCardRequest") {
            var req = LLMRequest(
                model: "deepseek-chat",
                messages: PromptComposer.characterIngestMessages(bubble: "林昭收剑入鞘"),
                stream: false,
                temperature: 0.2,
                maxTokens: 8_192,
                tools: [PromptComposer.createCharacterCardTool],
                toolChoiceName: "create_character_card",
                parallelToolCalls: false,
                omitThinking: true
            )
            let firstData = req.jsonBody(
                isDeepSeek: true,
                kind: .deepseek,
                providerLevel: .high,
                offStyle: .none
            )
            let firstObj = (try? JSONSerialization.jsonObject(with: firstData)) as? [String: Any] ?? [:]
            try expect(firstObj["thinking"] == nil, "首次工具调用不应发送 thinking")
            try expect(firstObj["parallel_tool_calls"] as? Bool == false, "parallel_tool_calls 应为 false")
            try expect(firstObj["max_tokens"] as? Int == 8_192, "max_tokens 应为 8192")
            try expect((firstObj["tools"] as? [[String: Any]])?.count == 1, "tools 应含 1 个函数定义")

            req.omitThinking = false
            req.forceThinkingDisabledLiteral = true
            let retryData = req.jsonBody(
                isDeepSeek: false,
                kind: .openAICompatible,
                providerLevel: .high,
                offStyle: .none
            )
            let retryObj = (try? JSONSerialization.jsonObject(with: retryData)) as? [String: Any] ?? [:]
            let thinking = retryObj["thinking"] as? [String: String]
            try expect(thinking == ["type": "disabled"], "400 重试未无条件附带 thinking disabled")
            return "首次 omitThinking + 重试 thinking disabled ok"
        }

        // 0.8.213 对齐：长期规则注入门控（enabled / rulesVersion / 暂无长期规则。 / sourceHash）
        check("prompt.longTermRulesGate") {
            var world = WorldBook(longTermRules: "保持冷峻文风")
            world.summaryEnabled = false
            try expect(
                PromptAssembly.from(world: world, manuscript: "正文").conversationSummary.isEmpty,
                "summaryEnabled=false 时不应注入"
            )
            world.summaryEnabled = true
            world.longTermRules = "暂无长期规则。"
            try expect(
                PromptAssembly.from(world: world, manuscript: "正文").conversationSummary.isEmpty,
                "暂无长期规则。 不应注入"
            )
            world.longTermRules = "保持冷峻文风"
            world.summarySourceMessageKeys = ["user:1:abc"]
            world.summarySourceHash = "wrong-hash"
            try expect(
                PromptAssembly.from(world: world, manuscript: "正文").conversationSummary.isEmpty,
                "sourceHash 不一致时不应注入"
            )
            world.summarySourceHash = SummaryKey.sourceHash(keys: ["user:1:abc"])
            try expect(
                PromptAssembly.from(world: world, manuscript: "正文").conversationSummary == "保持冷峻文风",
                "有效规则未注入"
            )
            return "长期规则 4 项门控 ok"
        }

        // 0.8.213 对齐：启用语料库全量注入（无 10 条截断）
        check("prompt.corpusFullInjection") {
            let entries = (1...12).map { i in
                CorpusEntry(source: "测试", title: "词条\(i)", text: "原句内容\(i)")
            }
            var settings = AppSettings()
            settings.corpusEnabled = true
            settings.corpusLibraries = [CorpusLibrary(name: "全量库", entries: entries, enabled: true)]
            let assembly = PromptAssembly.from(
                world: WorldBook(),
                manuscript: "",
                assistantSupplement: "",
                settings: settings,
                projectID: "corpus-check"
            )
            try expect(assembly.corpus.count == 12, "语料注入条数应为 12，实际 \(assembly.corpus.count)")
            return "12 条全量注入 ok"
        }

        // 0.8.213 对齐：人物卡连通分量合并与句子标点合并
        check("world.consolidateAndMerge") {
            let cards = [
                CharacterCard(name: "林昭", identity: "剑修"),
                CharacterCard(name: "小昭", personality: "果决"),
                CharacterCard(name: "林昭", goals: "寻剑", aliases: ["小昭"]),
            ]
            let consolidated = WorldMerge.consolidateConnected(cards)
            try expect(consolidated.count == 1, "连通分量应合并为 1 张，实际 \(consolidated.count)")
            let merged = WorldMerge.appended("冷静克制，言语不多", "冷静克制，言语不多\n重情重义，不喜张扬")
            try expect(merged.contains("冷静克制，言语不多"), "原句丢失")
            try expect(merged.contains("重情重义，不喜张扬"), "新增句丢失")
            return "连通合并 + 逗号保留 ok"
        }

        // 0.8.213 对齐：译文目标默认为 body，旧 zh-CN 解码归一化为 body
        check("translation.defaultTargetBody") {
            try expect(TranslationSegment.defaultTarget == "body", "defaultTarget 应为 body")
            let raw = Data(#"{"sourceHash":"h1","segment":0,"target":"zh-CN","payload":"译文"}"#.utf8)
            let seg = try JSONDecoder().decode(TranslationSegment.self, from: raw)
            try expect(seg.target == "body", "旧 zh-CN 应归一化为 body，实际 \(seg.target)")
            return "target=body + 旧存档兼容 ok"
        }

    }
}
