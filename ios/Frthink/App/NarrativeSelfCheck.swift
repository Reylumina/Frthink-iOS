import Foundation

extension SelfCheck {

    @MainActor
    static func runNarrativeChecks() {
        // 验证剧情图 DAG 拓扑构建、因果汇合及环/重复/断链防护。
        check("narrative.storyGraphDAGAndCycleGuard") {
            let t0 = Date(timeIntervalSince1970: 1_795_000_000)
            var graph = StoryGraph.makeInitial(
                rootID: "root",
                branchLabel: "主线",
                summary: "开篇",
                now: t0
            )
            try graph.appendNode(
                PlotNode(id: "n1", parentID: "root", summary: "入城", createdAt: t0.addingTimeInterval(10))
            )
            try graph.appendNode(
                PlotNode(id: "n2", parentID: "n1", summary: "夜探", createdAt: t0.addingTimeInterval(20))
            )
            try graph.appendNode(
                PlotNode(
                    id: "n_side",
                    parentID: "root",
                    branchLabel: "支线",
                    summary: "线人送信",
                    createdAt: t0.addingTimeInterval(15)
                ),
                moveHead: false
            )
            try graph.appendNode(
                PlotNode(
                    id: "merge",
                    parentID: "n2",
                    secondaryCausalParentIDs: ["n_side"],
                    summary: "两线汇合",
                    createdAt: t0.addingTimeInterval(30)
                )
            )
            try graph.validateAcyclic()

            let order = try graph.lineage(to: "merge").map(\.id)
            let idxRoot = order.firstIndex(of: "root") ?? -1
            let idxN1 = order.firstIndex(of: "n1") ?? -1
            let idxN2 = order.firstIndex(of: "n2") ?? -1
            let idxSide = order.firstIndex(of: "n_side") ?? -1
            let idxMerge = order.firstIndex(of: "merge") ?? -1
            try expect(
                idxRoot >= 0
                    && idxRoot < idxN1
                    && idxN1 < idxN2
                    && idxRoot < idxSide
                    && idxN2 < idxMerge
                    && idxSide < idxMerge,
                "DAG 拓扑序应保证所有因果父节点先于汇合节点，实际：\(order)"
            )

            var cycleRejected = false
            do {
                try graph.addCausalEdge(from: "merge", to: "n1")
            } catch StoryGraphError.cycleDetected {
                cycleRejected = true
            }
            try expect(cycleRejected, "制造二跳因果环时必须抛出 cycleDetected")
            try expect(
                graph.nodes["n1"]?.secondaryCausalParentIDs.isEmpty == true,
                "环检测拒绝后不得残留脏边污染图结构"
            )

            var selfLoopRejected = false
            do {
                try graph.addCausalEdge(from: "n1", to: "n1")
            } catch StoryGraphError.cycleDetected {
                selfLoopRejected = true
            }
            try expect(selfLoopRejected, "自环边必须被拒绝")

            var duplicateRejected = false
            do {
                try graph.appendNode(PlotNode(id: "n1", parentID: "root"))
            } catch StoryGraphError.duplicateNodeID("n1") {
                duplicateRejected = true
            }
            try expect(duplicateRejected, "重复节点 ID 必须抛出 duplicateNodeID")

            var missingParentRejected = false
            do {
                try graph.appendNode(PlotNode(id: "orphan", parentID: "ghost"))
            } catch StoryGraphError.missingParent {
                missingParentRejected = true
            }
            try expect(missingParentRejected, "缺失父节点必须抛出 missingParent")

            return "DAG 汇合拓扑 + 环/重复/断链防护 ok"
        }

        // 验证分支重放、检查点复用、客观事实与角色认知分离及无损回滚。
        check("narrative.branchReplayLosslessRollback") {
            let t0 = Date(timeIntervalSince1970: 1_795_100_000)
            let linEntity = EntityPage(
                id: "c_lin",
                kind: .character,
                name: "林昭",
                aliases: ["阿昭"],
                summary: "旧书店店主",
                voiceProfile: "短句克制，少用虚词",
                hardBoundaries: ["绝不在外人面前暴露左手旧伤"]
            )
            let rootDelta = PlotNodeDelta(
                directiveAdds: [
                    AuthorDirective(
                        id: "d_no_slang",
                        verbatimRule: "禁止使用现代网络流行语。",
                        scope: .global,
                        sourceNodeID: "root",
                        createdAt: t0
                    )
                ],
                entityPageUpserts: [linEntity],
                factEvents: [
                    WorldFactEvent(
                        id: "f_loc_root",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "雾港旧书店",
                        nodeID: "root",
                        authority: .canonProseQuote,
                        quoteAnchor: TextSpanAnchor.make(
                            utf16Start: 0,
                            utf16Length: 10,
                            quote: "林昭坐在雾港旧书店柜台后"
                        ),
                        createdAt: t0
                    )
                ],
                epistemicBeliefs: [
                    EpistemicBelief(
                        id: "b_seal_root",
                        characterID: "c_lin",
                        topic: "玄铁令",
                        believedTruth: "只当是寻常铁牌当物",
                        knowsSecret: false,
                        authority: .canonProseQuote,
                        updatedAtNodeID: "root",
                        updatedAt: t0
                    )
                ],
                threadEvents: [
                    ProspectiveThreadEvent(
                        id: "te_plant_seal",
                        threadID: "th_seal",
                        kind: .plant,
                        goal: "玄铁令引出南疆旧部",
                        activationCue: "雨夜访客亮出同源家徽",
                        recurrence: .once,
                        relatedEntityIDs: ["c_lin"],
                        authority: .canonProseQuote,
                        nodeID: "root",
                        createdAt: t0
                    )
                ],
                pyramidPatch: NarrativePyramidPatch(addedVolumeOneLiners: ["第一卷：雾港起风"])
            )

            var graph = StoryGraph.makeInitial(rootID: "root", initialDelta: rootDelta, now: t0)
            _ = try graph.recordCheckpoint(at: "root", now: t0)

            let branchADelta1 = PlotNodeDelta(
                directiveSupersedes: [
                    DirectiveSupersede(
                        targetID: "d_no_slang",
                        replacement: AuthorDirective(
                            id: "d_secret_argot",
                            verbatimRule: "黑市暗号桥段允许使用江湖切口，旁白仍保持冷峻。",
                            scope: .global,
                            sourceNodeID: "a1",
                            createdAt: t0.addingTimeInterval(30)
                        )
                    )
                ],
                factEvents: [
                    WorldFactEvent(
                        id: "f_loc_a1",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "南疆祭坛",
                        nodeID: "a1",
                        authority: .canonProseQuote,
                        createdAt: t0.addingTimeInterval(30)
                    )
                ],
                epistemicBeliefs: [
                    EpistemicBelief(
                        id: "b_seal_a1",
                        characterID: "c_lin",
                        topic: "玄铁令",
                        believedTruth: "确认其为南疆王族失落的调兵符",
                        knowsSecret: true,
                        authority: .canonProseQuote,
                        updatedAtNodeID: "a1",
                        updatedAt: t0.addingTimeInterval(30)
                    )
                ],
                threadEvents: [
                    ProspectiveThreadEvent(
                        id: "te_ready_seal",
                        threadID: "th_seal",
                        kind: .promoteReady,
                        authority: .canonProseQuote,
                        nodeID: "a1",
                        createdAt: t0.addingTimeInterval(30)
                    )
                ]
            )
            try graph.appendNode(
                PlotNode(
                    id: "a1",
                    parentID: "root",
                    branchLabel: "南疆线",
                    delta: branchADelta1,
                    createdAt: t0.addingTimeInterval(30)
                )
            )
            _ = try graph.recordCheckpoint(at: "a1", now: t0.addingTimeInterval(35))

            let branchADelta2 = PlotNodeDelta(
                factEvents: [
                    WorldFactEvent(
                        id: "f_cond_a2",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.condition,
                        value: "右肩中箭",
                        nodeID: "a2",
                        authority: .canonProseQuote,
                        createdAt: t0.addingTimeInterval(60)
                    )
                ],
                threadEvents: [
                    ProspectiveThreadEvent(
                        id: "te_enacted_seal",
                        threadID: "th_seal",
                        kind: .markEnacted,
                        authority: .canonProseQuote,
                        nodeID: "a2",
                        createdAt: t0.addingTimeInterval(60)
                    )
                ]
            )
            try graph.appendNode(
                PlotNode(
                    id: "a2",
                    parentID: "a1",
                    branchLabel: "南疆线",
                    delta: branchADelta2,
                    createdAt: t0.addingTimeInterval(60)
                )
            )

            let stateA2 = try graph.replay(to: "a2")
            try expect(
                stateA2.facts(for: "c_lin")
                    .first(where: { $0.attribute == WorldFactEvent.StandardAttribute.location })?.value == "南疆祭坛"
                    && stateA2.facts(for: "c_lin")
                    .first(where: { $0.attribute == WorldFactEvent.StandardAttribute.condition })?.value == "右肩中箭",
                "分支 A2 应累计位置与伤势状态"
            )
            try expect(
                stateA2.beliefs(for: "c_lin").first?.knowsSecret == true
                    && stateA2.threads["th_seal"]?.state == .enacted,
                "分支 A2 角色认知与伏笔状态未推进"
            )
            let activeRuleIDsA2 = stateA2.directiveLedger.activeDirectives().map(\.id)
            try expect(
                activeRuleIDsA2 == ["d_secret_argot"],
                "废止替换后生效指令应为 d_secret_argot，实际：\(activeRuleIDsA2)"
            )
            let md = stateA2.entityPages["c_lin"]?.renderedMarkdown(
                resolvedFacts: stateA2.facts(for: "c_lin"),
                beliefs: stateA2.beliefs(for: "c_lin")
            ) ?? ""
            try expect(
                md.contains("南疆祭坛") && md.contains("南疆王族失落的调兵符"),
                "实体页 Markdown 渲染应同时包含世界事实与角色认知"
            )

            // 从根节点分叉到并行分支，确认无跨分支状态残留。
            let branchBDelta = PlotNodeDelta(
                factEvents: [
                    WorldFactEvent(
                        id: "f_loc_b1",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "长安西市",
                        nodeID: "b1",
                        authority: .canonProseQuote,
                        createdAt: t0.addingTimeInterval(90)
                    )
                ]
            )
            try graph.appendNode(
                PlotNode(
                    id: "b1",
                    parentID: "root",
                    branchLabel: "长安线",
                    delta: branchBDelta,
                    createdAt: t0.addingTimeInterval(90)
                )
            )
            try graph.checkout(nodeID: "b1")
            let stateB1 = try graph.replay()
            try expect(
                stateB1.facts(for: "c_lin")
                    .first(where: { $0.attribute == WorldFactEvent.StandardAttribute.location })?.value == "长安西市"
                    && stateB1.facts(for: "c_lin")
                    .first(where: { $0.attribute == WorldFactEvent.StandardAttribute.condition }) == nil,
                "切换分支 B1 后不得残留分支 A2 的右肩伤势"
            )
            try expect(
                stateB1.beliefs(for: "c_lin").first?.knowsSecret == false
                    && stateB1.threads["th_seal"]?.state == .pending
                    && stateB1.directiveLedger.activeDirectives().map(\.id) == ["d_no_slang"],
                "回滚至根节点后分叉，认知、伏笔与作者指令必须无损还原"
            )

            let stateRoot = try graph.replay(to: "root")
            try expect(
                stateRoot.facts(for: "c_lin").first?.value == "雾港旧书店",
                "根节点原始状态必须随时无损重放"
            )
            return "分支重放 + 事实/认知分离 + 无损回滚 ok"
        }

        // 验证三级权威仲裁优先级与一次性伏笔重入锁止。
        check("narrative.authorityRankProtection") {
            let t0 = Date(timeIntervalSince1970: 1_795_200_000)
            let rootDelta = PlotNodeDelta(
                entityPageUpserts: [EntityPage(id: "c_lin", kind: .character, name: "林昭")],
                factEvents: [
                    WorldFactEvent(
                        id: "f_auth_loc",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "洛阳古塔",
                        nodeID: "root",
                        authority: .authorDirective,
                        createdAt: t0
                    )
                ],
                epistemicBeliefs: [
                    EpistemicBelief(
                        id: "b_auth",
                        characterID: "c_lin",
                        topic: "师父下落",
                        believedTruth: "仍在北境闭关",
                        knowsSecret: true,
                        authority: .authorDirective,
                        updatedAtNodeID: "root",
                        updatedAt: t0
                    )
                ],
                threadEvents: [
                    ProspectiveThreadEvent(
                        id: "te_once_p",
                        threadID: "th_once",
                        kind: .plant,
                        goal: "古塔钟声示警",
                        recurrence: .once,
                        relatedEntityIDs: ["c_lin"],
                        authority: .canonProseQuote,
                        nodeID: "root",
                        createdAt: t0
                    ),
                    ProspectiveThreadEvent(
                        id: "te_once_e",
                        threadID: "th_once",
                        kind: .markEnacted,
                        authority: .canonProseQuote,
                        nodeID: "root",
                        createdAt: t0
                    ),
                    ProspectiveThreadEvent(
                        id: "te_rec_p",
                        threadID: "th_rec",
                        kind: .plant,
                        goal: "月圆夜旧疾复发",
                        recurrence: .recurring,
                        relatedEntityIDs: ["c_lin"],
                        authority: .canonProseQuote,
                        nodeID: "root",
                        createdAt: t0
                    ),
                    ProspectiveThreadEvent(
                        id: "te_rec_e",
                        threadID: "th_rec",
                        kind: .markEnacted,
                        authority: .canonProseQuote,
                        nodeID: "root",
                        createdAt: t0
                    ),
                ]
            )

            var graph = StoryGraph.makeInitial(rootID: "root", initialDelta: rootDelta, now: t0)
            let attackDelta = PlotNodeDelta(
                factEvents: [
                    WorldFactEvent(
                        id: "f_ai_loc",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "街头客栈",
                        nodeID: "n1",
                        authority: .inferredByAI,
                        createdAt: t0.addingTimeInterval(10)
                    ),
                    WorldFactEvent(
                        id: "f_prose_loc",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "港口码头",
                        nodeID: "n1",
                        authority: .canonProseQuote,
                        createdAt: t0.addingTimeInterval(11)
                    ),
                ],
                epistemicBeliefs: [
                    EpistemicBelief(
                        id: "b_ai_override",
                        characterID: "c_lin",
                        topic: "师父下落",
                        believedTruth: "已死于魔教伏击",
                        knowsSecret: false,
                        authority: .inferredByAI,
                        updatedAtNodeID: "n1",
                        updatedAt: t0.addingTimeInterval(12)
                    )
                ],
                threadEvents: [
                    ProspectiveThreadEvent(
                        id: "te_once_rearm",
                        threadID: "th_once",
                        kind: .promoteReady,
                        authority: .inferredByAI,
                        nodeID: "n1",
                        createdAt: t0.addingTimeInterval(13)
                    ),
                    ProspectiveThreadEvent(
                        id: "te_rec_rearm",
                        threadID: "th_rec",
                        kind: .promoteReady,
                        authority: .canonProseQuote,
                        nodeID: "n1",
                        createdAt: t0.addingTimeInterval(14)
                    ),
                ]
            )
            try graph.appendNode(
                PlotNode(id: "n1", parentID: "root", delta: attackDelta, createdAt: t0.addingTimeInterval(10))
            )

            let afterAttack = try graph.replay(to: "n1")
            try expect(
                afterAttack.facts(for: "c_lin").first?.value == "洛阳古塔",
                "低权威推断与常规引用不得覆盖作者手改设定"
            )
            try expect(
                afterAttack.beliefs(for: "c_lin").first?.believedTruth == "仍在北境闭关",
                "低权威推断不得覆盖高权威角色认知"
            )
            try expect(
                afterAttack.conflictWarnings.count >= 4
                    && !(afterAttack.entityPages["c_lin"]?.conflictWarnings.isEmpty ?? true),
                "拦截低权威覆写后应记录温和冲突标警"
            )
            try expect(
                afterAttack.threads["th_once"]?.state == .enacted,
                "一次性伏笔处于 enacted 时应阻止重复激活"
            )
            try expect(
                afterAttack.threads["th_rec"]?.state == .ready,
                "可重复伏笔允许再次回到 ready"
            )

            let authorOverrideDelta = PlotNodeDelta(
                factEvents: [
                    WorldFactEvent(
                        id: "f_auth_loc_updated",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "剑阁密室",
                        nodeID: "n2",
                        authority: .authorDirective,
                        createdAt: t0.addingTimeInterval(20)
                    )
                ]
            )
            try graph.appendNode(
                PlotNode(
                    id: "n2",
                    parentID: "n1",
                    delta: authorOverrideDelta,
                    createdAt: t0.addingTimeInterval(20)
                )
            )
            let afterAuthor = try graph.replay(to: "n2")
            let updatedFact = afterAuthor.facts(for: "c_lin").first
            try expect(
                updatedFact?.value == "剑阁密室" && updatedFact?.supersedesEventID == "f_auth_loc",
                "同级最高权威修改必须生效并记录 supersedesEventID 替换链"
            )
            return "三级权威仲裁 + 冲突标警 + 一次性伏笔锁止 ok"
        }

        // 验证分文件 AES-256-GCM 加密写盘、单实体孤立更新及密文篡改拦截。
        check("narrative.encryptedStoreRoundTrip") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("frthink-narrative-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }

            let files = FileStore(root: root)
            let projectID = "book-enc"
            let t0 = Date(timeIntervalSince1970: 1_795_300_000)

            let e1 = EntityPage(id: "实体/测试:A", kind: .character, name: "林昭", summary: "初版摘要")
            let e2 = EntityPage(id: "loc_tower", kind: .location, name: "洛阳古塔", summary: "九层废塔")
            let delta = PlotNodeDelta(
                directiveAdds: [AuthorDirective(id: "d1", verbatimRule: "禁用水字旁废词", createdAt: t0)],
                entityPageUpserts: [e1, e2],
                factEvents: [
                    WorldFactEvent(
                        id: "f1",
                        entityID: "实体/测试:A",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "洛阳古塔",
                        nodeID: "root",
                        createdAt: t0
                    )
                ]
            )
            let graph = StoryGraph.makeInitial(rootID: "root", initialDelta: delta, now: t0)
            let anchorIndex = AnchorIndex(
                version: 1,
                anchors: [
                    MechanicalAnchor(
                        id: "anc_past",
                        kind: .location,
                        surfaceText: "雾港旧书店",
                        span: TextSpanAnchor.make(utf16Start: 10, utf16Length: 5, quote: "雾港旧书店")
                    ),
                    MechanicalAnchor(
                        id: "anc_future",
                        kind: .location,
                        surfaceText: "未来皇城",
                        span: TextSpanAnchor.make(utf16Start: 120, utf16Length: 4, quote: "未来皇城")
                    ),
                ],
                indexedUTF16Length: 140
            )
            var workspace = NarrativeWorkspace(
                storyGraph: graph,
                anchorIndex: anchorIndex,
                reFoldBoundary: ReFoldBoundary(
                    boundaryTurnIndex: 3,
                    stride: 3,
                    foldedStepNotes: [0: "开篇设定完成"]
                ),
                preservedStyle: PreservedStyleDistillation(styleTemplate: "短句冷峻")
            )
            try workspace.synchronizeMaterializedHead()

            try files.narrative.saveWorkspace(workspace, projectID: projectID)

            let storeDir = files.narrative.narrativeDirectory(projectID)
            let entityFiles = [
                files.narrative.entityFileURL(entityID: e1.id, projectID: projectID),
                files.narrative.entityFileURL(entityID: e2.id, projectID: projectID),
            ]
            let allEncryptedURLs = [
                storeDir.appendingPathComponent("manifest.json"),
                storeDir.appendingPathComponent("story_graph.json"),
                storeDir.appendingPathComponent("directives.json"),
                storeDir.appendingPathComponent("pyramid.json"),
            ] + entityFiles

            for url in allEncryptedURLs {
                let raw = try Data(contentsOf: url)
                try expect(
                    PayloadCipher.isEncrypted(raw),
                    "叙事工作区文件必须经过 AES-256-GCM 加密：\(url.lastPathComponent)"
                )
            }

            // 单实体孤立写盘后，确认兄弟实体密文完全未被重写。
            let towerRawBefore = try Data(contentsOf: entityFiles[1])
            var updatedE1 = e1
            updatedE1.summary = "修订后摘要"
            try files.narrative.saveEntityPage(updatedE1, projectID: projectID)
            let towerRawAfter = try Data(contentsOf: entityFiles[1])
            try expect(towerRawBefore == towerRawAfter, "单实体独立更新不得重写兄弟实体文件")
            try expect(
                files.narrative.loadEntityPage(id: e1.id, projectID: projectID)?.summary == "修订后摘要",
                "孤立读取单实体页应返回最新修订"
            )

            try files.narrative.saveEntityPage(e1, projectID: projectID)
            guard case .loaded(let loaded) = files.narrative.loadWorkspaceState(projectID: projectID) else {
                throw UnexpectedStoreStateError.notLoaded
            }
            try expect(loaded.entityPages.count == 2, "实体页往返数量应为 2")
            try expect(loaded.reFoldBoundary.foldedStepNotes[0] == "开篇设定完成", "折叠边界信息丢失")
            try expect(
                loaded.anchorIndex.anchors(beforeUTF16: 50).map(\.id) == ["anc_past"],
                "机械索引查询必须遵循因果偏移截断"
            )
            let loadedState = try loaded.materializedState()
            try expect(
                loadedState.facts(for: e1.id).first?.value == "洛阳古塔",
                "落盘读回后重放剧情图应保持一致"
            )

            // 破坏密文字节时必须明确报损坏，不可静默回退空白工作区。
            var tampered = try Data(contentsOf: entityFiles[0])
            tampered[tampered.count - 1] ^= 0xFF
            try tampered.write(to: entityFiles[0])
            let corruptedState = files.narrative.loadWorkspaceState(projectID: projectID)
            var isCorrupted = false
            if case .corrupted = corruptedState { isCorrupted = true }
            try expect(isCorrupted, "密文损坏时必须返回 .corrupted")

            return "分文件加密 + 孤立实体读写 + 损坏拦截 ok"
        }

        // 验证旧版存档导入可初始化叙事工作区并完整保留深度蒸馏资产与逐字规则。
        check("narrative.legacyArchiveImport") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("frthink-legacy-import-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)

            let androidData = try ArchiveFixture.androidFullBackup()
            let androidImported = try LegacyArchiveImporter.importFromArchiveData(
                androidData,
                into: files,
                ownerID: "local-owner"
            )
            try expect(androidImported.count == 2, "全量备份样本应导入 2 本书")
            var firstLoaded = false
            if case .loaded(let firstWS) = files.narrative.loadWorkspaceState(
                projectID: ArchiveFixture.firstProjectID
            ) {
                firstLoaded = firstWS.migratedFromLegacyAt != nil
                    && firstWS.entityPages.count >= 3
                    && !firstWS.directives.activeDirectives().isEmpty
            }
            try expect(firstLoaded, "备份首本书应自动初始化并落盘叙事工作区")

            let projectID = "distill-book"
            let title = "雾港夜行录"
            let project = Project(id: projectID, title: title, synopsis: "测试长篇")
            var world = WorldBook()
            world.styleTemplate = "短句压迫感为主；对白不加多余副词；感官锚定雨声与铁锈。"
            world.styleNotes = "动作桥段切忌空洞四字堆砌"
            world.longTermRules = "主角左手有旧伤不可无故使重剑。\n全书严格保持第一人称限知视角。"
            world.summaryEnabled = true
            world.characters = [
                CharacterCard(
                    id: "c_lin",
                    name: "林昭",
                    identity: "旧书店店主",
                    personality: "冷静寡言",
                    voice: "句尾常收在名词，反问克制",
                    goals: "查明玄铁令来源",
                    boundaries: "绝不出卖师兄\n不伤无辜百姓",
                    aliases: ["阿昭"],
                    personalMemory: "十年前见过同一枚家徽",
                    dynamicSnapshot: CharacterDynamicSnapshot(
                        location: "旧书店地窖",
                        condition: "左臂微麻",
                        possessions: ["玄铁令"]
                    )
                )
            ]
            world.worldbookEntries = [
                WorldbookEntry(
                    id: "wb_on",
                    title: "雾港潮汐历",
                    body: "每月初一雾港退潮露出一截古石阶。",
                    enabled: true
                ),
                WorldbookEntry(
                    id: "wb_off",
                    title: "废弃设定",
                    body: "不应导入禁用词条。",
                    enabled: false
                ),
            ]
            world.openThreads = [
                PlotThread(
                    id: "t_open",
                    title: "地窖铜锁",
                    obligation: "用祖传铜匙开启夹层",
                    plantedContext: "地窖墙砖后藏着一把铜锁",
                    relatedCharacters: ["林昭"],
                    status: .open
                ),
                PlotThread(
                    id: "t_done",
                    title: "当铺暗号",
                    obligation: "已对上暗号",
                    status: .resolved
                ),
            ]

            let payload = ProjectPayload(
                manuscript: "第一章 夜雨\n林昭推开木门，檐角雨水顺着石阶滴落。",
                chapters: [Chapter(title: "第一章 夜雨", location: 0)],
                world: world,
                assistantSupplement: "禁止跳过打斗细节直接总结结果。"
            )
            let backup = FrthinkArchive.ProjectBackup(
                project: project,
                payload: payload,
                sourceText: "",
                translations: [],
                universeEntries: []
            )

            var settings = AppSettings()
            settings.corpusLibraries = [
                CorpusLibrary(
                    id: "lib-style",
                    name: "本书节选 · \(title)",
                    entries: [
                        CorpusEntry(
                            source: title,
                            title: "质心段·动作短句",
                            text: "风声掠过砖缝。他反手扣住刀柄，没回头。",
                            category: "仿写样本"
                        ),
                        CorpusEntry(
                            source: title,
                            title: "变奏段·茶席对白",
                            text: "“茶凉了。”\n“那就添炭。”",
                            category: "仿写样本"
                        ),
                    ],
                    enabled: true,
                    projectID: projectID
                )
            ]
            let customArchive = try FrthinkArchive.makeFullArchive(
                settings: settings,
                projects: [backup],
                activeProjectID: projectID
            )
            let customImported = try LegacyArchiveImporter.importFromArchiveData(
                customArchive,
                into: files,
                ownerID: "local-owner"
            )
            try expect(customImported.count == 1, "自定义存档应导入 1 本书")
            let result = customImported[0]
            try expect(
                result.workspace.preservedStyle.styleTemplate == world.styleTemplate
                    && result.workspace.preservedStyle.styleNotes == world.styleNotes
                    && result.workspace.preservedStyle.exemplars.count == 2
                    && result.workspace.preservedStyle.centroidExemplar?.title == "质心段·动作短句",
                "深度蒸馏模板、笔记与代表节选必须原封保留"
            )

            let renderedRules = result.workspace.directives.renderedAuthorityBlock()
            try expect(
                renderedRules.contains("主角左手有旧伤不可无故使重剑。")
                    && renderedRules.contains("禁止跳过打斗细节直接总结结果。")
                    && !renderedRules.contains("参考"),
                "长期规则与补充指令应逐字进入规则账本且不含弱化表述"
            )

            let state = try result.workspace.materializedState()
            try expect(
                state.entityPages["c_lin"]?.hardBoundaries.count == 2
                    && state.entityPages["wb_on"]?.kind == .lore
                    && state.entityPages["wb_off"] == nil,
                "角色独立页、启用世界书应落位，禁用词条应跳过"
            )
            try expect(
                state.threads["t_open"]?.state == .pending
                    && state.threads["t_done"]?.state == .satisfied
                    && state.threads["t_open"]?.relatedEntityIDs == ["c_lin"],
                "未决/已决伏笔状态及角色 ID 关联不正确"
            )
            try expect(
                state.bookIndexLines(maxLines: 200).count <= 200
                    && files.loadBody(projectID)?.text == payload.manuscript,
                "目录索引行数不得越界且分页正文须完整还原"
            )

            return "深度蒸馏保留 + 逐字规则 + 独立页/伏笔导入 ok"
        }


        runNarrativeCacheAndToolsChecks()
        runNarrativeLedgersAndMemoryChecks()
        runNarrativePersistenceAndEventsChecks()
        runNarrativeSyncAndPruningChecks()
        runNarrativeOrchestratorAndHygieneChecks()
        runNarrativeStyleAndRetrievalChecks()
    }
}
