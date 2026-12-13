#if DEBUG
import Foundation

/// 运行时自检。
///
/// 通过启动参数 `-runSelfCheck` 触发，执行完成后将结果输出至标准输出并退出。
/// CI 的 `xcrun simctl launch --console-pty` 会把输出抓下来，所以这是
/// **「业务逻辑实际执行」**的验证，而非仅验证「可编译」。
///
/// 仅测试纯业务逻辑，不依赖网络与用户数据，覆盖静态检查无法验证的运行时行为。
/// 提示词块顺序、token 估算数值、预算推导、存档 gzip 往返。
enum SelfCheck {

    static var isRequested: Bool {
        LaunchArguments.runsSelfCheck
    }

    struct Failure: Error {
        let message: String
    }

    private static var lines: [String] = []
    private static var failures = 0

    static func check(_ name: String, _ body: () throws -> String) {
        do {
            let detail = try body()
            lines.append("PASS  \(name)  \(detail)")
        } catch let failure as Failure {
            failures += 1
            lines.append("FAIL  \(name)  \(failure.message)")
        } catch {
            failures += 1
            lines.append("FAIL  \(name)  \(error.localizedDescription)")
        }
    }

    static func expect(
        _ condition: Bool,
        _ message: @autoclosure () -> String
    ) throws {
        if !condition { throw Failure(message: message()) }
    }

    /// 异步自检的结果。只在主线程读写，`checkAsync` 泵 RunLoop 等它落值。
    private static var asyncResult: Result<String, Error>?

    /// 异步自检：把 body 交给 MainActor 任务后泵主线程，等它真正完成。
    ///
    /// `saveNowAndWait()` 要等后台写盘，写盘完成回调又回到 MainActor；同步的
    /// `check` 为同步方法无法直接 await，若直接阻塞主线程会导致死锁。此处让出主线程调度（RunLoop
    /// 会处理 MainActor 上的任务），最多等 15 秒。
    static func checkAsync(
        _ name: String,
        _ body: @escaping @MainActor () async throws -> String
    ) {
        asyncResult = nil
        Task { @MainActor in
            do {
                asyncResult = .success(try await body())
            } catch {
                asyncResult = .failure(error)
            }
        }
        let deadline = Date().addingTimeInterval(15)
        while asyncResult == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        guard let result = asyncResult else {
            failures += 1
            lines.append("FAIL  \(name)  等待主线程回调超时")
            return
        }
        switch result {
        case .success(let detail):
            lines.append("PASS  \(name)  \(detail)")
        case .failure(let error):
            failures += 1
            let message = (error as? Failure)?.message ?? error.localizedDescription
            lines.append("FAIL  \(name)  \(message)")
        }
    }

    @MainActor
    static func run() -> Int32 {
        #if DEBUG
        PayloadCipher.useSelfCheckKey()
        #endif
        lines.append("=== SelfCheck ===")

        // 1 · token 估算（权重与原版严格对齐，计算结果完全一致）
        check("token.estimate") {
            // "你好" = 2 个汉字 → 2.0 * 1.2 = 2.4 → ceil 3 → +6 = 9
            let cjk = TokenEstimator.estimate("你好")
            try expect(cjk == 9, "「你好」应为 9，实际 \(cjk)")
            // "abc" = 3 个 ASCII 字母 → 0.84 * 1.2 = 1.008 → ceil 2 → +6 = 8
            let ascii = TokenEstimator.estimate("abc")
            try expect(ascii == 8, "「abc」应为 8，实际 \(ascii)")
            // 空串至少是固定开销
            let empty = TokenEstimator.estimate("")
            try expect(empty == 6, "空串应为 6，实际 \(empty)")
            return "cjk=\(cjk) ascii=\(ascii) empty=\(empty)"
        }

        // 1b · LLMTokenUsage 统计（优先采用服务端 usage，缺失时自动回退至本地 TokenEstimator）
        check("token.usageResolution") {
            let req = LLMRequest(
                model: "deepseek-chat",
                messages: [
                    .system("你是小说续写助手"),
                    .user("请继续写下一段"),
                ],
                stream: true,
                temperature: 0.7,
                maxTokens: 1024,
                thinkingIntent: .atLeast(.high)
            )
            let reported = LLMTokenUsage.resolveTotal(
                reportedPrompt: 320,
                reportedCompletion: 180,
                reportedTotal: 500,
                request: req,
                outputText: "少年推开木门。",
                reasoningText: "先描写推门动作",
                toolCalls: [],
                emittedAnything: true
            )
            try expect(reported == 500, "服务端已返回 total_tokens=500 时应优先采用，实际 \(reported)")

            let partialReported = LLMTokenUsage.resolveTotal(
                reportedPrompt: 320,
                reportedCompletion: 0,
                reportedTotal: nil,
                request: req,
                outputText: "少年推开木门。",
                reasoningText: "先描写推门动作",
                toolCalls: [],
                emittedAnything: true
            )
            let expectedCompletion = TokenEstimator.estimate("少年推开木门。\n先描写推门动作")
            try expect(
                partialReported == 320 + expectedCompletion,
                "仅返回 input_tokens 时应补齐输出估算 \(320 + expectedCompletion)，实际 \(partialReported)"
            )

            let fallback = LLMTokenUsage.resolveTotal(
                reportedPrompt: nil,
                reportedCompletion: nil,
                reportedTotal: nil,
                request: req,
                outputText: "少年推开木门。",
                reasoningText: "",
                toolCalls: [],
                emittedAnything: true
            )
            try expect(fallback > 15, "未返回 usage 时应按请求与响应文本回退估算，实际 \(fallback)")

            let notEmitted = LLMTokenUsage.resolveTotal(
                reportedPrompt: nil,
                reportedCompletion: nil,
                reportedTotal: nil,
                request: req,
                outputText: "",
                reasoningText: "",
                toolCalls: [],
                emittedAnything: false
            )
            try expect(notEmitted == 0, "未产出任何内容的失败请求不应计费，实际 \(notEmitted)")
            return "reported=\(reported) partial=\(partialReported) fallback=\(fallback)"
        }

        // 2 · 预算推导
        check("budget.formula") {
            var settings = AppSettings()
            settings.inputBudgetTokens = 32_768
            settings.reservedOutputTokens = 30_000
            settings.contextWindowTokens = 64_000
            let plan = try PromptBudget.make(
                settings: settings,
                model: "deepseek-chat",
                contextWindowOverride: 64_000
            )
            // avail = 64000 - (30000 + 1024) = 32976；min(32768, 32976) = 32768
            try expect(plan.effectiveInputBudget == 32_768,
                       "有效输入预算应为 32768，实际 \(plan.effectiveInputBudget)")
            return "input=\(plan.inputBudget) out=\(plan.outputBudget) eff=\(plan.effectiveInputBudget)"
        }

        check("budget.followModel") {
            var settings = AppSettings()
            settings.inputBudgetTokens = 0
            settings.reservedOutputTokens = 30_000
            settings.contextWindowTokens = 1_000_000
            let plan = try PromptBudget.make(
                settings: settings,
                model: "deepseek-flash",
                contextWindowOverride: 1_000_000
            )
            let expected = 1_000_000 - 30_000 - 1_024
            try expect(plan.effectiveInputBudget == expected,
                       "跟随模型应为 \(expected)，实际 \(plan.effectiveInputBudget)")
            return "eff=\(plan.effectiveInputBudget)"
        }

        // 3 · 提示词块顺序（规格 §1 的 14 行）
        check("prompt.blockOrder") {
            var settings = AppSettings()
            settings.globalPreset = "GLOBAL_PRESET_MARKER"
            settings.aiFlavorRules = "AI_FLAVOR_MARKER"
            settings.skills = [
                Skill(name: "SKILL_MARKER", content: "skill body")
            ]
            var world = WorldBook()
            world.styleTemplate = "IMITATION_MARKER"
            world.longTermRules = "RULES_MARKER"
            world.characters = [
                CharacterCard(name: "CHARACTER_MARKER")
            ]
            world.worldbookEntries = [
                WorldbookEntry(title: "WORLDBOOK_MARKER", body: "wb body")
            ]
            let assembly = PromptAssembly.from(
                world: world,
                manuscript: "BODY_MARKER",
                assistantSupplement: "SUPPLEMENT_MARKER",
                settings: settings,
                projectID: "p1"
            )
            let system = PromptComposer.systemPrompt(
                from: PromptComposer.writingBlocks(assembly)
            )

            let order = [
                "SUPPLEMENT_MARKER",
                "GLOBAL_PRESET_MARKER",
                "SKILL_MARKER",
                "AI_FLAVOR_MARKER",
                "IMITATION_MARKER",
                "WORLDBOOK_MARKER",
                "CHARACTER_MARKER",
                "RULES_MARKER",
                "BODY_MARKER",
            ]
            var cursor = system.startIndex
            for marker in order {
                guard let range = system.range(of: marker, range: cursor..<system.endIndex)
                else {
                    throw Failure(message: "块顺序错：找不到 \(marker) 或其位置在 \(cursor) 之前")
                }
                cursor = range.upperBound
            }
            return "9 个块的先后顺序正确，system \(system.count) 字"
        }

        // 4 · 续写只发末尾 N 码点
        check("prompt.tailBody") {
            let body = String(repeating: "字", count: 20_000)
            let tail = PromptComposer.codePointTail(body, limit: 5000)
            try expect(tail.count == 5000, "末尾切片应为 5000，实际 \(tail.count)")
            return "20000 → \(tail.count) 码点"
        }

        // 5 · 存档 gzip 往返（RFC1952，Android 用的是同一个）
        check("archive.gzipRoundTrip") {
            let payload = String(repeating: "小说正文测试 ", count: 2_000)
            let data = Data(payload.utf8)
            let compressed = try Gzip.compress(data)
            try expect(Array(compressed.prefix(2)) == [0x1F, 0x8B], "gzip 魔数不对")
            let restored = try Gzip.decompress(compressed, maxOutputBytes: 10_000_000)
            try expect(restored == data, "往返后内容不一致")
            return "\(data.count) → \(compressed.count) → \(restored.count) 字节"
        }

        // 6 · CRC32 已知向量
        check("archive.crc32") {
            let crc = Gzip.crc32(Data("123456789".utf8))
            try expect(crc == 0xCBF4_3926, "crc32(123456789) 应为 0xCBF43926，实际 \(String(format: "%08X", crc))")
            return String(format: "0x%08X", crc)
        }

        // 7 · 章节识别分层文法（含中/英/IF/Markdown 标题与误判排除）
        check("chapter.regex") {
            let text = """
            # 序章 归来
            正文段落。
            第一卷 第一章 · 码头
            正文。
            **第二章：谁的错？（上）**
            「第三章不能这样写。」
            第四章还没看完，他便合上了书。
            If he knew the truth
            卷二 暗潮
            番外一 旧梦
            终章 落幕
            IF章 另一种结局
            IF线：分歧点
            IF 2 平行分支
            CHAPTER 5: Dawn
            Chapter Twenty-One: The Return
            Part Three
            Prologue
            ## 自定义分节标题
            一、紧贴正文的列表项不误判

            一、独立成段的中文序号章
            随便一行
            """
            let chapters = ChapterScanner.scan(text)
            let titles = chapters.map(\.title)
            try expect(
                titles == [
                    "序章 归来",
                    "第一卷 第一章 · 码头",
                    "第二章：谁的错？（上）",
                    "卷二 暗潮",
                    "番外一 旧梦",
                    "终章 落幕",
                    "IF章 另一种结局",
                    "IF线：分歧点",
                    "IF 2 平行分支",
                    "CHAPTER 5: Dawn",
                    "Chapter Twenty-One: The Return",
                    "Part Three",
                    "Prologue",
                    "自定义分节标题",
                    "一、独立成段的中文序号章",
                ],
                "章节识别不符预期：\(titles)"
            )
            return titles.joined(separator: " / ")
        }

        // 8 · 空结果标记
        check("prompt.markers") {
            try expect(PromptMarkers.noAdditions.rawValue == "[NO_ADDITIONS]",
                       "noAdditions 标记被改动了")
            return PromptMarkers.noAdditions.rawValue
        }

        // 9 · Android 形状的全量备份：解码 → 映射 → 写盘 → 再读回
        check("archive.androidFullImport") {
            let data = try ArchiveFixture.androidFullBackup()
            let archive = try Archive.openAny(data)
            guard case .full(let backup) = archive else {
                throw Failure(message: "chapleap-full-backup 应被识别成全量备份")
            }
            try expect(backup.projects.count == 2,
                       "应导入 2 本书，实际 \(backup.projects.count)")

            let first = backup.projects[0]
            let payload = first.snapshot.projectPayload
            try expect(payload.manuscript.contains("第一章"),
                       "正文没解出来：\(payload.manuscript.prefix(20))")
            // 4 条消息里 1 条在墓碑中，导入后应剩 3 条。
            try expect(payload.messages.count == 3,
                       "墓碑过滤后应 3 条消息，实际 \(payload.messages.count)")

            let branches = payload.messages.first { $0.id == "m-assistant-1" }
            try expect(branches?.variants.count == 2 && branches?.selectedVariant == 1,
                       "有两个版本的回复应选中第 2 版")
            try expect(branches?.content == "版本二（选中）",
                       "选中版本内容不对：\(branches?.content ?? "nil")")

            let failedVersion = payload.messages.first { $0.id == "m-assistant-2" }
            try expect(failedVersion?.content == "有正文的版本",
                       "失败版本（content 为 null）不应占掉选中位置")

            try expect(payload.world.characters.count == 2,
                       "人物卡应 2 张，实际 \(payload.world.characters.count)")
            try expect(payload.world.characters.first?.customEntries.count == 1,
                       "人物卡自定义词条丢失")
            try expect(payload.world.worldbookEntries.count == 1,
                       "世界书应 1 条，实际 \(payload.world.worldbookEntries.count)")
            try expect(payload.world.events.count == 1,
                       "world.plotEvents 应转成事件卡，实际 \(payload.world.events.count)")
            try expect(payload.world.plotOutline == "剧情梗概占位",
                       "剧情梗概丢失")
            try expect(payload.world.relationships == ["林昭 → 沈默：店主与客人"],
                       "人物关系丢失")
            try expect(
                payload.world.characterSummaries == ["林昭 · 旧书店店主", "沈默 · 找书的客人"],
                "world.characters 条目丢失"
            )
            try expect(payload.world.materialChunkHashes["chunk-0"] == "abc123",
                       "材料分块哈希丢失")
            try expect(payload.world.materialSourceProgress["src-1"]?.processedUtf16 == 12_000,
                       "材料进度丢失")
            try expect(payload.world.longTermRules == "长期规则占位",
                       "长期规则丢失")
            try expect(payload.world.characters.first?.memories?.first?.content
                        == "父亲留下的书店",
                       "人物卡 memories 丢失")
            try expect(payload.world.analysisSourceCodePointCount == 100
                        && payload.world.analysisSegments.count == 2
                        && payload.world.analysisSegments.first?.endCodePoint == 50,
                       "checkpoint 段详情丢失")
            try expect(payload.world.analysisMergedCards.count == 2,
                       "checkpoint mergedCards 丢失")
            try expect(payload.world.analysisCharacterBaselineSHA256 == "baseline-sha"
                        && payload.world.analysisWorldRefreshComplete,
                       "checkpoint 其余字段丢失")
            try expect(payload.world.summarySourceHash == "hash"
                        && payload.world.summaryRulesVersion == 2,
                       "摘要元数据丢失")
            try expect(payload.world.summaryPreviousRevisions.first?.content == "旧规则",
                       "摘要历史版本丢失")
            try expect(first.sourceText == "原文占位内容",
                       "原文没有从 localSourceDocuments 回填")
            try expect(payload.requestSnapshots.count == 1
                        && payload.requestSnapshots[0].omittedHistoryMessages == 3,
                       "请求快照没解出来")
            try expect(payload.readerOffset == 12 && payload.readerBookmarkOffset == 34,
                       "阅读位置丢失")
            try expect(payload.enabledUniverseEntryIDs == ["wb-global"],
                       "本书启用的宇宙条目丢失")
            try expect(payload.assistantSupplement == "补充指令",
                       "项目补充指令丢失")

            try expect(backup.settings.globalPreset == "FIXTURE_PRESET",
                       "全局预设没导入")
            try expect(backup.settings.skills.count == 1,
                       "技能应 1 个，实际 \(backup.settings.skills.count)")
            try expect(backup.settings.universeEntries.contains { $0.id == "wb-global" },
                       "共享世界书没进宇宙条目")
            try expect(backup.settings.corpusLibraries.contains {
                $0.name == "FIXTURE_CORPUS" && $0.entries.count == 1
            }, "顶层 corpusLibrary 没导入")
            try expect(backup.settings.inputBudgetTokens == 100_000,
                       "输入预算没导入：\(backup.settings.inputBudgetTokens)")
            try expect(
                backup.settings.plotOutlineInstruction == "FIXTURE_PLOT_INSTRUCTION"
                    && backup.settings.imitationInstruction == "FIXTURE_IMITATION",
                "剧情/仿写归纳预设没有导入"
            )

            // 写盘与读回：验证持久化存储链路完整可用，而非仅验证解码成功。
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("selfcheck-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let restored = try Archive.restore(
                backup.projects,
                into: files,
                ownerID: "fixture-owner"
            )
            try expect(restored.count == 2, "应落盘 2 本书")
            try expect(files.loadProjects().count == 2, "书架读不回 2 本书")
            try expect(files.loadProjects().contains { $0.title == "旧稿" && $0.isTrashed },
                       "回收站状态没写进去")

            let reloaded = files.loadFullPayload(ArchiveFixture.firstProjectID)
            try expect(reloaded.manuscript == payload.manuscript, "正文写盘后不一致")
            try expect(reloaded.chapters.count == 2,
                       "导入后应扫出 2 章，实际 \(reloaded.chapters.count)")
            try expect(files.loadSource(ArchiveFixture.firstProjectID) == "原文占位内容",
                       "原文没有落盘")

            // 再导出一次：新字段按原版键名写回，重新打开后不丢。
            let exported = try Archive.makeFullArchive(
                settings: backup.settings,
                projects: backup.projects,
                activeProjectID: backup.activeProjectID
            )
            let reopened = try Archive.readFullBackup(exported)
            let exportedWorld = reopened.projects[0].snapshot.projectPayload.world
            try expect(exportedWorld.relationships == ["林昭 → 沈默：店主与客人"],
                       "导出后人物关系丢失")
            try expect(
                exportedWorld.characterSummaries == ["林昭 · 旧书店店主", "沈默 · 找书的客人"],
                "导出后 world.characters 丢失"
            )
            try expect(exportedWorld.characters.first?.memories?.first?.content
                        == "父亲留下的书店",
                       "导出后人物记忆丢失")
            try expect(exportedWorld.analysisSegments.count == 2
                        && exportedWorld.analysisMergedCards.count == 2,
                       "导出后 checkpoint 丢失")
            try expect(exportedWorld.summarySourceHash == "hash"
                        && exportedWorld.summaryPreviousRevisions.count == 1,
                       "导出后摘要元数据丢失")
            try expect(exportedWorld.materialSourceProgress["src-1"]?.processedUtf16 == 12_000,
                       "导出后材料进度丢失")
            return "2 本 / 正文 \(reloaded.manuscript.count) 字 / 章节 \(reloaded.chapters.count) / 人物卡 \(reloaded.world.characters.count) 张"
        }

        // 覆盖导入同名项目：第二次 restore 必须重写正文页，不能被旧 body.meta 盖住
        check("archive.restoreOverwrite") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("restore-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "restore-book", title: "恢复测试")
            func backup(_ text: String) -> Archive.ProjectBackup {
                Archive.ProjectBackup(
                    project: project,
                    payload: ProjectPayload(manuscript: text),
                    sourceText: "",
                    translations: [],
                    universeEntries: []
                )
            }

            _ = try Archive.restore([backup("第一版正文")], into: files, ownerID: "self")
            try expect(
                files.loadFullPayload(project.id).manuscript == "第一版正文",
                "首次导入正文不对"
            )
            _ = try Archive.restore([backup("第二版正文")], into: files, ownerID: "self")
            let overwritten = files.loadFullPayload(project.id)
            try expect(
                overwritten.manuscript == "第二版正文",
                "覆盖导入后仍是旧正文：\(overwritten.manuscript)"
            )
            return "覆盖导入重写正文页 ok"
        }

        // 导入失败必须回滚：旧稿还在，暂存目录不留垃圾
        check("archive.importFailureRollsBack") {
            struct InjectedFailure: Error {}
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("rollback-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "rollback-book", title: "回滚测试")
            func backup(_ text: String) -> Archive.ProjectBackup {
                Archive.ProjectBackup(
                    project: project,
                    payload: ProjectPayload(manuscript: text),
                    sourceText: "",
                    translations: [],
                    universeEntries: []
                )
            }
            _ = try Archive.restore([backup("旧稿正文")], into: files, ownerID: "self")

            var didFail = false
            do {
                _ = try Archive.restore(
                    [backup("新稿正文")],
                    into: files,
                    ownerID: "self"
                ) {
                    throw InjectedFailure()
                }
            } catch let error as ArchiveError {
                guard case .writeFailed = error else { throw error }
                didFail = true
            }
            try expect(didFail, "注入写盘失败后 restore 没有报错")
            let kept = files.loadFullPayload(project.id).manuscript
            try expect(kept == "旧稿正文", "导入失败后旧正文被改坏：\(kept)")
            let staging = root.appendingPathComponent("staging", isDirectory: true)
            let leftovers = (try? FileManager.default.contentsOfDirectory(
                atPath: staging.path
            )) ?? []
            try expect(leftovers.isEmpty, "暂存目录没有清理：\(leftovers)")
            return "失败回滚并清理暂存 ok"
        }

        // 项目 id 会被当成目录名，存档里的路径穿越必须直接拒绝
        check("archive.rejectUnsafeProjectID") {
            var payload = ArchiveFixture.payload()
            var projects = payload["projects"] as? [[String: Any]] ?? []
            projects[0]["projectId"] = "../escape"
            payload["projects"] = projects
            let data = try ArchiveFixture.envelope(payload: payload)
            do {
                _ = try Archive.openAny(data)
            } catch let error as ArchiveError {
                guard case .invalidProjectID = error else {
                    throw Failure(message: "错误类型不对：\(error)")
                }
                return "拒绝 ../escape"
            }
            throw Failure(message: "带路径穿越的项目 id 没有被拒绝")
        }

        // 分支复制带的译文必须重打 project，否则导出后被自己的重复校验拒收
        check("archive.branchTranslations") {
            func project(_ id: String) -> Project {
                Project(id: id, title: "分支-\(id)")
            }
            func segment(_ index: Int, staleProject: String) -> TranslationSegment {
                TranslationSegment(
                    owner: "self",
                    project: staleProject,
                    sourceHash: "hash-\(index)",
                    segment: index,
                    payload: "译文 \(index)"
                )
            }
            let first = Archive.ProjectBackup(
                project: project("branch-a"),
                payload: ProjectPayload(manuscript: "甲"),
                sourceText: "",
                translations: [segment(0, staleProject: "root-book")],
                universeEntries: []
            )
            let second = Archive.ProjectBackup(
                project: project("branch-b"),
                payload: ProjectPayload(manuscript: "乙"),
                sourceText: "",
                translations: [segment(0, staleProject: "root-book")],
                universeEntries: []
            )
            let data = try Archive.makeFullArchive(
                settings: AppSettings(),
                projects: [first, second]
            )
            let reopened = try Archive.readFullBackup(data)
            for backup in reopened.projects {
                try expect(
                    backup.translations.allSatisfy { $0.project == backup.projectId },
                    "译文 project 没有重打：\(backup.translations.map(\.project))"
                )
            }
            return "2 本书译文归属 ok"
        }

        // snapshot 解码失败必须中断整本书导入，禁止以空快照静默覆盖同名书稿
        check("archive.rejectBrokenSnapshot") {
            var payload = ArchiveFixture.payload()
            var projects = payload["projects"] as? [[String: Any]] ?? []
            projects[0]["snapshot"] = NSNull()
            payload["projects"] = projects
            let data = try ArchiveFixture.envelope(payload: payload)
            do {
                _ = try Archive.openAny(data)
            } catch let error as ArchiveError {
                let text = error.errorDescription ?? ""
                try expect(
                    text.contains("snapshot") || text.contains("无法解析"),
                    "错误文案没有指出 snapshot：\(text)"
                )
                return "坏 snapshot 被拒绝"
            }
            throw Failure(message: "snapshot 为 null 时仍然导入成功")
        }

        // Android 形状的译文、共享世界书与顶层人物分组要能映射进 iOS 模型
        check("archive.androidShapes") {
            var payload = ArchiveFixture.payload()
            var projects = payload["projects"] as? [[String: Any]] ?? []
            projects[0]["translations"] = [
                [
                    "target": "body",
                    "sourceHash": String(repeating: "a", count: 64),
                    "index": 0,
                    "chunkHash": String(repeating: "b", count: 64),
                    "text": "译文内容",
                    "model": "deepseek-chat",
                ],
            ]
            projects[0]["universeEntries"] = [
                [
                    "id": "shared-1",
                    "title": "共享设定",
                    "content": "共享正文",
                    "enabled": true,
                    "keywords": "",
                    "dynamic": false,
                ],
            ]
            var snapshot = projects[0]["snapshot"] as? [String: Any] ?? [:]
            snapshot["characterGroups"] = [
                ["id": "group-1", "name": "主角组", "enabled": true],
            ]
            snapshot["world"] = ["events": ["旧事件一", "旧事件二"]]
            projects[0]["snapshot"] = snapshot
            payload["projects"] = projects
            let data = try ArchiveFixture.envelope(payload: payload)
            let archive = try Archive.openAny(data)
            guard case .full(let backup) = archive else {
                throw Failure(message: "fixture 应被识别为全量备份")
            }
            let first = backup.projects[0]
            try expect(first.translations.count == 1, "译文没有映射进来")
            try expect(
                first.translations[0].payload == "译文内容"
                    && first.translations[0].segment == 0
                    && first.translations[0].target == TranslationSegment.defaultTarget,
                "译文映射字段不对：\(first.translations[0])"
            )
            try expect(
                first.universeEntries.first?.body == "共享正文",
                "共享世界书正文没有映射：\(first.universeEntries.first?.body ?? "nil")"
            )
            try expect(
                first.snapshot.projectPayload.world.characterGroups.first?.name == "主角组",
                "顶层人物分组没有映射"
            )
            try expect(
                first.snapshot.projectPayload.world.events.map(\.title)
                    == ["旧事件一", "旧事件二"],
                "旧事件字符串没有映射"
            )
            return "译文 / 共享世界书 / 分组 / 旧事件 ok"
        }

        // Android 两份书都用 index 0 起排的 TranslationRecord；没有 project 字段，
        // 导入时必须按所属项目补齐，否则会因判定为重复译文导致整体导入失败。
        check("archive.androidMultiBookTranslations") {
            var payload = ArchiveFixture.payload()
            var projects = payload["projects"] as? [[String: Any]] ?? []
            for index in projects.indices {
                projects[index]["translations"] = [
                    [
                        "target": "body",
                        "sourceHash": "hash-\(index)",
                        "index": 0,
                        "text": "第 \(index) 本译文",
                    ],
                ]
            }
            payload["projects"] = projects
            let data = try ArchiveFixture.envelope(payload: payload)
            let archive = try Archive.openAny(data)
            guard case .full(let backup) = archive, backup.projects.count == 2 else {
                throw Failure(message: "两份 Android 书应能一起导入")
            }
            for project in backup.projects {
                try expect(
                    project.translations.first?.project == project.projectId,
                    "译文没有按所属项目补齐"
                )
                try expect(
                    project.translations.first?.payload.hasPrefix("第 ") == true,
                    "译文内容没有映射"
                )
            }
            return "2 本书各自 index 0 译文不撞键"
        }

        // Android 备份没有 providers 键：导入后必须保留本机供应方与外观偏好
        check("archive.fullRestoreKeepsLocalSettings") {
            var local = AppSettings(
                providers: [ProviderSetting(kind: .deepseek)]
            )
            local.theme = .dark
            local.lightPaperTheme = .ochreGazette
            local.bodyFontSize = 22
            var imported = AppSettings(providers: [])
            imported.theme = .system
            imported.lightPaperTheme = .oatPaper
            imported.bodyFontSize = 18
            let merged = Archive.mergeSettings(imported, into: local)
            try expect(
                merged.providers.map(\.id) == local.providers.map(\.id),
                "导入后供应方 id 变了，Keychain 里的 Key 会失联"
            )
            try expect(merged.theme == .dark, "主题被存档默认值覆盖")
            try expect(merged.lightPaperTheme == .ochreGazette, "纸感主题被存档默认值覆盖")
            try expect(merged.bodyFontSize == 22, "正文字号被存档默认值覆盖")
            let palettes = LightPaperTheme.allCases.map { EditorialPalette.palette(for: $0) }
            try expect(Set(palettes.map(\.pageLight)).count == 3, "三套浅色纸感主题底色应互异")
            return "供应方与外观偏好保留 ok"
        }

        // 书项目存档没有 settings，全量入口必须拒绝，不能补默认设置后接受。
        check("archive.projectArchiveNotFull") {
            let data = try Archive.makeProjectArchive([])
            do {
                _ = try Archive.readFullBackup(data)
                throw Failure(message: "书项目存档被当成了全量备份")
            } catch let error as ArchiveError {
                guard case .notAnArchive(let isFull) = error, isFull else {
                    throw Failure(message: "错误类型不对：\(error)")
                }
            }
            return "书项目存档不会被全量入口接受"
        }

        // 全量恢复：Android 备份没有 activeProviderID，导入后必须保留本机选中的
        // 供应方；若直接回退至列表第一项，可能导致切换至未配置 API Key 的供应商。
        check("archive.fullRestoreKeepsActiveProvider") {
            let deepseek = ProviderSetting(kind: .deepseek)
            let openRouter = ProviderSetting(kind: .openRouter)
            var local = AppSettings(providers: [deepseek, openRouter])
            local.activeProviderID = openRouter.id
            // Android 形状：没有 providers、没有 activeProviderID。
            let imported = AppSettings(providers: [])
            let merged = Archive.mergeSettings(imported, into: local)
            try expect(
                merged.providers.map(\.id) == [deepseek.id, openRouter.id],
                "导入后供应方列表变了"
            )
            try expect(
                merged.activeProviderID == openRouter.id,
                "当前供应方被换成列表第一个：\(merged.activeProviderID)"
            )

            // 存档带了供应方、但选中的那条不存在：回落到本机当前项（它还在列表里）。
            var foreign = AppSettings(providers: [deepseek, openRouter])
            foreign.activeProviderID = "not-in-any-list"
            let kept = Archive.mergeSettings(foreign, into: local)
            try expect(
                kept.activeProviderID == openRouter.id,
                "存档选中项失效时没有回落到本机当前供应方"
            )
            return "active provider 保留本机选择 ok"
        }

        // Android 备份缺 iOS 独有设置键：解出来是出厂默认值，合并时不能拿它
        // 覆盖本机的流式开关、上下文窗口、累计用量等（真实备份 39 个键里没有这些）。
        check("archive.mergeSettingsKeepsUnmapped") {
            var local = AppSettings(providers: [ProviderSetting(kind: .deepseek)])
            local.streamByDefault = false
            local.contextWindowTokens = 128_000
            local.tokenUsageTotal = 123_456
            local.summaryModel = "local-summary"
            local.globalPreset = "LOCAL_PRESET"
            local.defaultTemperature = 0.4
            local.enabledUniverseEntryIDs = ["entry-1"]

            var imported = AppSettings(providers: [])
            imported.streamByDefault = true
            imported.contextWindowTokens = 0
            imported.tokenUsageTotal = 0
            imported.summaryModel = ""
            imported.globalPreset = "ARCHIVE_PRESET"

            // Android 备份实际只写了 globalPreset 这类原版键。
            let merged = Archive.mergeSettings(
                imported,
                into: local,
                archivedKeys: ["globalPreset"]
            )
            try expect(merged.globalPreset == "ARCHIVE_PRESET", "存档里有的字段没有导入")
            try expect(!merged.streamByDefault, "流式开关被出厂默认值覆盖")
            try expect(merged.contextWindowTokens == 128_000, "上下文窗口被清零")
            try expect(merged.tokenUsageTotal == 123_456, "累计用量被清零")
            try expect(merged.summaryModel == "local-summary", "摘要模型被空串覆盖")
            try expect(merged.defaultTemperature == 0.4, "默认温度被覆盖")
            try expect(
                merged.enabledUniverseEntryIDs == ["entry-1"],
                "宇宙启用集合被清空"
            )
            return "缺键设置保留本机值 ok"
        }

        // 真实 Android 备份需解析出「实际存在的设置键」，以确保合并时的缺键保留策略生效；
        // 此用例同时使用真实数据验证缺失键不会被 iOS 默认值覆盖。
        check("archive.androidSettingsKeyNames") {
            guard let url = Bundle.main.url(
                forResource: "android-backup-sample",
                withExtension: "json"
            ) else {
                return "skipped (no fixture)"
            }
            let data = try Data(contentsOf: url)
            let archive = try Archive.openAny(data)
            guard case .full(let backup) = archive else {
                throw Failure(message: "真实备份应识别为全量备份")
            }
            try expect(
                backup.settingsKeyNames.contains("globalPreset"),
                "没有记录到 globalPreset：\(backup.settingsKeyNames.sorted())"
            )
            try expect(
                backup.settingsKeyNames.contains("skills"),
                "没有记录到 skills"
            )
            try expect(
                backup.settingsKeyNames.contains("corpusLibrary"),
                "没有记录到顶层 corpusLibrary"
            )
            try expect(
                !backup.settingsKeyNames.contains("streamByDefault"),
                "Android 备份不应出现 iOS 独有键"
            )

            var local = AppSettings(providers: [ProviderSetting(kind: .deepseek)])
            local.streamByDefault = false
            local.contextWindowTokens = 256_000
            let merged = Archive.mergeSettings(
                backup.settings,
                into: local,
                archivedKeys: backup.settingsKeyNames
            )
            try expect(!merged.streamByDefault, "真实备份导入把流式开关重置了")
            try expect(
                merged.contextWindowTokens == 256_000,
                "真实备份导入把上下文窗口清零了"
            )
            return "真实备份设置键 \(backup.settingsKeyNames.count) 个"
        }

        // 本机 settings.json 中单个供应方损坏时，禁止将整组供应方反序列化为空数组：
        // 否则启动后供应方丢失，后续持久化会将空列表写盘。
        check("archive.loadSettingsRecoversProviders") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("settings-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let good = ProviderSetting(kind: .deepseek)
            let broken = ProviderSetting(kind: .openRouter)
            let settingsURL = root.appendingPathComponent("settings.json")
            let encoded = try Archive.jsonEncoder.encode(
                AppSettings(providers: [broken, good])
            )
            let json = try JSONSerialization.jsonObject(with: encoded)
            guard var object = json as? [String: Any],
                  var providers = object["providers"] as? [[String: Any]]
            else { throw Failure(message: "设置 JSON 结构不对") }

            // 一条坏（类型不对）+ 一条好的：整组解码会失败，逐条补解应保住好的。
            providers[0]["temperature"] = "hot"
            object["providers"] = providers
            try JSONSerialization.data(withJSONObject: object)
                .write(to: settingsURL, options: .atomic)
            let recovered = files.loadSettings()
            try expect(
                recovered.providers.map(\.id) == [good.id],
                "坏条目应只丢自己，实际：\(recovered.providers.map(\.id))"
            )
            try expect(recovered.activeProviderID == good.id, "当前供应方没有回落到能解的那条")

            // 全坏：补回出厂供应方，但 ownerID 与其它设置不能被重置。
            providers[1]["temperature"] = "hot"
            object["providers"] = providers
            try JSONSerialization.data(withJSONObject: object)
                .write(to: settingsURL, options: .atomic)
            let fallback = files.loadSettings()
            try expect(!fallback.providers.isEmpty, "全坏时应补回出厂供应方")
            try expect(fallback.ownerID == recovered.ownerID, "ownerID 被重置，译文归属会对不上")
            return "单条坏供应方不影响其余条目 ok"
        }

        // 导出前必须检查 payload 状态：损坏或缺页的书稿禁止导出为缺失对话、
        // 世界或正文的不完整备份，避免后续恢复造成数据丢失。
        check("archive.exportRejectsCorruptPayload") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("export-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)

            let corrupt = Project(id: "corrupt-export", title: "坏 payload")
            try files.saveProject(corrupt)
            try files.saveBody("正文还在", chapters: [], projectID: corrupt.id)
            let payloadURL = files.projectDirectory(corrupt.id)
                .appendingPathComponent("payload.json")
            try Data("不是 JSON".utf8).write(to: payloadURL, options: .atomic)
            do {
                _ = try files.loadVerifiedFullPayload(corrupt.id)
                throw Failure(message: "payload 损坏时导出仍然成功")
            } catch let error as FileStore.BodyLoadError {
                guard case .payloadUnavailable = error else {
                    throw Failure(message: "错误类型不对：\(error)")
                }
            }

            let missing = Project(id: "missing-page", title: "缺页")
            try files.saveProject(missing)
            try files.savePayload(ProjectPayload(), projectID: missing.id)
            try files.saveBody(
                String(repeating: "字", count: FileStore.bodyPageSize + 100),
                chapters: [],
                projectID: missing.id
            )
            try FileManager.default.removeItem(
                at: files.projectDirectory(missing.id)
                    .appendingPathComponent("body.pages", isDirectory: true)
                    .appendingPathComponent("0001.bin")
            )
            do {
                _ = try files.loadVerifiedFullPayload(missing.id)
                throw Failure(message: "缺页时导出仍然成功")
            } catch let error as FileStore.BodyLoadError {
                guard case .missingPage(let index) = error, index == 1 else {
                    throw Failure(message: "错误类型不对：\(error)")
                }
            }
            return "损坏 payload / 缺页导出被拒绝 ok"
        }

        // 覆盖导入后，已缓存会话必须替换为磁盘中的最新内容并重置只读状态，防止旧会话
        // 将旧数据写回磁盘，以及阅读页继续持有陈旧的分页缓存。
        check("archive.overwriteRefreshesSession") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("overwrite-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "overwrite-session", title: "覆盖会话")
            try files.saveProject(project)
            try files.savePayload(ProjectPayload(manuscript: "旧稿"), projectID: project.id)
            try files.saveBody("旧稿", chapters: [], projectID: project.id)

            // 模拟「损坏 payload 只读打开」：内存态为空且所有保存入口被拦住。
            let session = ProjectSession(
                project: project,
                payload: ProjectPayload(),
                source: "",
                translations: [],
                store: files,
                readOnly: true
            )
            let newText = String(repeating: "新稿段落\n\n", count: 40)
            let replacement = Project(id: project.id, title: project.title)
            _ = try Archive.restore(
                [Archive.ProjectBackup(
                    project: replacement,
                    payload: ProjectPayload(manuscript: newText),
                    sourceText: "新原文",
                    translations: [],
                    universeEntries: []
                )],
                into: files,
                ownerID: "self"
            )
            let revisionBefore = session.manuscriptRevision
            session.replaceLoadedState(project: replacement, fileStore: files)
            try expect(!session.isReadOnly, "覆盖导入后会话仍是只读")
            try expect(
                session.manuscriptRevision > revisionBefore,
                "覆盖后没有递增 manuscriptRevision，阅读页不会重建分页"
            )
            try expect(
                session.bodyPageCount > 0 && !(session.bodyBlocks ?? []).isEmpty,
                "分页缓存没有换成新稿的块索引"
            )
            try expect(session.sourceText == "新原文", "原文没有换成新稿")
            session.scheduleSave()
            try expect(session.isDirty, "覆盖后保存入口仍被拦住")
            return "覆盖导入复位会话与分页缓存 ok"
        }

        runArchiveAndStoreChecks()
        runWorldAndWriterChecks()

        lines.append("=== \(failures == 0 ? "ALL PASS" : "\(failures) FAILED") ===")
        for line in lines { print(line) }
        fflush(stdout)
        return failures == 0 ? 0 : 1
    }
}
#endif
