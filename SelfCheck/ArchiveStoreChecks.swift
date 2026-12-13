#if DEBUG
import Foundation

extension SelfCheck {
    @MainActor
    static func runArchiveAndStoreChecks() {
        // 分段要带正确的码点范围：P27/P28/P29 靠它告诉模型本段在全文的位置
        check("world.chunkRanges") {
            let line = "第一卷 雨夜\n她把伞收起来，走进书店。\n\n"
            let source = String(repeating: line, count: 12)
            let chunks = WorldDigest.chunks(of: source, tokenBudget: 24, overlapTokens: 6)
            try expect(chunks.count > 1, "测试正文应被切成多段")
            let scalars = Array(source.unicodeScalars)
            for chunk in chunks {
                try expect(
                    chunk.startCodePoint >= 0
                        && chunk.endCodePoint <= scalars.count
                        && chunk.startCodePoint < chunk.endCodePoint,
                    "码点范围越界：\(chunk.startCodePoint)..<\(chunk.endCodePoint)"
                )
                var view = String.UnicodeScalarView()
                for scalar in scalars[chunk.startCodePoint..<chunk.endCodePoint] {
                    view.append(scalar)
                }
                let slice = String(view)
                try expect(slice == chunk.text, "码点范围与段文本不一致")
            }
            try expect(chunks.first?.startCodePoint == 0, "首段起点应为 0")
            try expect(
                chunks.last?.endCodePoint == scalars.count,
                "末段终点应为全文字数"
            )
            return "\(chunks.count) 段范围 ok"
        }

        // 哈希字段用完整 SHA-256（64 hex），与 Android sourceSha256 对齐
        check("hash.sha256") {
            let hash = ContentHash.of("abc")
            try expect(
                hash == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                "SHA-256 向量不对：\(hash)"
            )
            return "SHA-256 64hex ok"
        }

        // 导出往返：消息多版本与文风笔记不能只剩当前一版/空串
        check("archive.roundTripVariants") {
            var payload = ProjectPayload()
            payload.world.styleNotes = "STYLE_NOTE"
            var message = ChatMessage(id: "m-roundtrip", role: .assistant, content: "v0")
            message.variants = ["v0", "v1", "v2"]
            message.selectedVariant = 1
            payload.messages = [message]
            let project = Project(id: "roundtrip", title: "往返")
            let backup = Archive.ProjectBackup(
                project: project,
                payload: payload,
                sourceText: "",
                translations: [
                    TranslationSegment(
                        owner: "owner",
                        project: project.id,
                        sourceHash: "hash-1",
                        segment: 0,
                        payload: "第一段译文"
                    )
                ],
                universeEntries: []
            )
            let data = try Archive.makeFullArchive(
                settings: AppSettings(),
                projects: [backup],
                activeProjectID: project.id
            )
            let reopened = try Archive.readFullBackup(data)
            let restored = reopened.projects[0].snapshot.projectPayload
            try expect(
                restored.messages.first?.variants == ["v0", "v1", "v2"],
                "导出后消息版本丢失：\(restored.messages.first?.variants ?? [])"
            )
            try expect(
                restored.messages.first?.selectedVariant == 1,
                "导出后选中版本错位：\(restored.messages.first?.selectedVariant ?? -1)"
            )
            try expect(
                restored.world.styleNotes == "STYLE_NOTE",
                "导出后文风笔记丢失：\(restored.world.styleNotes)"
            )
            let restoredTranslation = reopened.projects[0].translations.first
            try expect(
                restoredTranslation?.payload == "第一段译文"
                    && restoredTranslation?.segment == 0
                    && restoredTranslation?.project == project.id,
                "导出后译文分段丢失或归属错位"
            )
            return "消息多版本 / 文风笔记 / 译文往返 ok"
        }

        // 10 · 解码失败需明确指出缺失的具体键名
        check("archive.decodeDetail") {
            var broken = ArchiveFixture.payload()
            broken.removeValue(forKey: "projects")
            let data = try ArchiveFixture.envelope(payload: broken)
            do {
                _ = try Archive.openAny(data)
                throw Failure(message: "缺 projects 的存档不应导入成功")
            } catch let error as ArchiveError {
                let message = error.errorDescription ?? ""
                try expect(message.contains("projects"),
                           "错误信息应带缺失键名 projects，实际：\(message)")
                return message
            }
        }

        // 12 · 思考档位与能力矩阵（按服务商与协议模式精确映射、禁止越界与互斥约束）
        check("llm.thinkingLevel") {
            let base = LLMRequest(model: "m", messages: [.user("hi")], stream: false)

            func body(
                _ request: LLMRequest,
                provider: ProviderSetting
            ) throws -> [String: Any] {
                let data = request.jsonBody(provider: provider)
                return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            }

            let dsOff = ProviderSetting(kind: .deepseek, model: "m", thinkingLevel: .off)
            let off = try body(base, provider: dsOff)
            try expect((off["thinking"] as? [String: String])?["type"] == "disabled",
                       "DeepSeek 关闭时应发 thinking.disabled")
            try expect(off["reasoning_effort"] == nil, "关闭时不应发 reasoning_effort")

            let dsMax = ProviderSetting(kind: .deepseek, model: "m", thinkingLevel: .max)
            let deep = try body(base, provider: dsMax)
            try expect((deep["thinking"] as? [String: String])?["type"] == "enabled",
                       "DeepSeek 开启时应发 thinking.enabled")
            try expect(deep["reasoning_effort"] as? String == "max",
                       "DeepSeek 应发 reasoning_effort=max")

            let routerLow = ProviderSetting(kind: .openRouter, model: "m", thinkingLevel: .low)
            let router = try body(base, provider: routerLow)
            try expect((router["reasoning"] as? [String: String])?["effort"] == "low",
                       "OpenRouter 应发 reasoning.effort=low")
            try expect(router["reasoning_effort"] == nil,
                       "OpenRouter 不应同时发 reasoning_effort")

            let compatHigh = ProviderSetting(kind: .openAICompatible, model: "m", thinkingLevel: .high)
            let compat = try body(base, provider: compatHigh)
            try expect(compat["reasoning_effort"] as? String == "high",
                       "OpenAI 兼容应发 reasoning_effort=high")

            // 显式关闭思考时，即使把供应方档位设为最高也必须覆盖。
            let forcedOff = LLMRequest(
                model: "m",
                messages: [.user("hi")],
                stream: false,
                thinkingIntent: .disabled,
                failOnLength: true
            )
            let structured = try body(forcedOff, provider: dsMax)
            try expect(
                (structured["thinking"] as? [String: String])?["type"] == "disabled",
                "显式关闭时应覆盖供应方档位，关闭 thinking"
            )
            try expect(structured["reasoning_effort"] == nil,
                       "关闭 thinking 后不应再发 reasoning_effort")

            // 未知自定义端点关闭思考时不发送私有推理字段；Qwen 仅发 enable_thinking=false。
            let customOff = ProviderSetting(kind: .openAICompatible, model: "m", thinkingLevel: .off)
            let quiet = try body(base, provider: customOff)
            try expect(quiet["reasoning"] == nil && quiet["enable_thinking"] == nil && quiet["reasoning_effort"] == nil,
                       "未知自定义端点默认关闭思考不应追加推理字段")

            let qwenOff = ProviderSetting(kind: .openAICompatible, model: "qwen4-max", thinkingLevel: .off, preset: .qwen)
            let localOff = try body(base, provider: qwenOff)
            try expect(localOff["enable_thinking"] as? Bool == false,
                       "Qwen 关闭思考应发 enable_thinking=false")

            // GLM / Kimi 不可关闭，归一化最低为 low；Grok 最高为 xhigh。
            let zaiProvider = ProviderSetting(kind: .openAICompatible, thinkingLevel: .off, preset: .zai)
            try expect(zaiProvider.effectiveThinkingLevel == .low,
                       "智谱 GLM 内置思考最低应归一化为 low")
            try expect(!zaiProvider.thinkingCapability.selectableLevels.contains(.off),
                       "智谱 GLM 选项列表不应包含关闭")
            let grokMax = ProviderSetting(kind: .openAICompatible, thinkingLevel: .max, preset: .grok)
            try expect(grokMax.effectiveThinkingLevel == .xhigh,
                       "Grok 最高档位应归一化为 xhigh")

            let miniMaxOff = ProviderSetting(kind: .openAICompatible, thinkingLevel: .off, preset: .miniMax)
            try expect(miniMaxOff.effectiveThinkingLevel == .low,
                       "MiniMax 不可关闭思考，最低应归一化为 low")
            let miniMaxBody = try body(base, provider: miniMaxOff)
            try expect(miniMaxBody["reasoning_effort"] as? String == "low",
                       "MiniMax 最低档位应发送 reasoning_effort=low")

            let hunyuanOff = ProviderSetting(kind: .openAICompatible, thinkingLevel: .off, preset: .hunyuan)
            let hunyuanBody = try body(base, provider: hunyuanOff)
            try expect(hunyuanBody["reasoning_effort"] as? String == "no_think",
                       "混元关闭思考应发送 reasoning_effort=no_think")
            let hunyuanMed = ProviderSetting(kind: .openAICompatible, thinkingLevel: .medium, preset: .hunyuan)
            let hunyuanMedBody = try body(base, provider: hunyuanMed)
            try expect(hunyuanMedBody["reasoning_effort"] as? String == "medium",
                       "混元开启中档思考应发送 reasoning_effort=medium")

            let qwenXHigh = ProviderSetting(kind: .openAICompatible, thinkingLevel: .xhigh, preset: .qwen)
            let qwenBody = try body(base, provider: qwenXHigh)
            try expect(qwenBody["enable_thinking"] as? Bool == true
                       && qwenBody["reasoning_effort"] as? String == "xhigh",
                       "Qwen 开启超高档思考应同时发送 enable_thinking=true 与 reasoning_effort=xhigh")

            let kimiAnthropic = ProviderSetting(
                kind: .openAICompatible,
                thinkingLevel: .high,
                preset: .kimi,
                wireProtocol: .anthropicMessages
            )
            try expect(!kimiAnthropic.thinkingCapability.isSupported,
                       "Kimi Anthropic 模式由服务端固定控制，不应透传冲突字段")

            // 验证 /models 下发的推理档位与能力标志能动态覆盖默认档位。
            let dynamicJSON = """
            {
              "data": [
                { "id": "dyn-reasoning", "thinking_levels": ["low", "high"] },
                { "id": "dyn-plain", "supported_parameters": ["temperature", "max_tokens"] }
              ]
            }
            """.data(using: .utf8)!
            let dynamicID = "selfcheck-dynamic-provider"
            let parsedIDs = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(
                from: dynamicJSON,
                providerID: dynamicID
            )
            try expect(parsedIDs == ["dyn-plain", "dyn-reasoning"], "动态模型解析列表不匹配")
            let dynReasoning = ProviderSetting(
                id: dynamicID,
                kind: .openAICompatible,
                model: "dyn-reasoning",
                thinkingLevel: .medium
            )
            try expect(dynReasoning.thinkingCapability.selectableLevels == [.off, .low, .high],
                       "动态解析到的档位应直接驱动可选列表")
            let dynPlain = ProviderSetting(
                id: dynamicID,
                kind: .openAICompatible,
                model: "dyn-plain",
                thinkingLevel: .high
            )
            try expect(!dynPlain.thinkingCapability.isSupported,
                       "supported_parameters 不含 reasoning 时应标记为不支持思考")

            return "off/deep/router/compat/capability-matrix/dynamic-models ok"
        }

        // 服务商线路配置：预设端点、协议切换、会话头与模型列表根地址
        check("provider.wireConfig") {
            let go = ProviderSetting(kind: .openAICompatible, preset: .openCodeGo)
            try expect(go.baseURL == "https://opencode.ai/inference/go/openai/v1",
                       "OpenCode Go Chat 根地址错误：\(go.baseURL)")
            try expect(go.requestStyle.sessionHeader == "x-opencode-session",
                       "OpenCode Go 应发送会话头")
            try expect(go.requestStyle.sendsStreamOptions == false,
                       "OpenCode Go 不应发送 stream_options")
            try expect(go.resolvedModel == "deepseek-v4.1-flash",
                       "OpenCode Go 默认模型错误")
            try expect(go.wireBaseURL == "https://opencode.ai/inference/go/openai/v1",
                       "OpenCode Go Chat 请求地址错误")
            try expect(go.modelsBaseURL == "https://opencode.ai/inference/go/openai/v1",
                       "OpenCode Go 模型列表地址错误")

            var messagesGo = go
            messagesGo.applyWireProtocol(.anthropicMessages)
            try expect(messagesGo.baseURL == "https://opencode.ai/inference/go/anthropic/v1",
                       "切换 Messages 后地址未迁移：\(messagesGo.baseURL)")
            try expect(messagesGo.wireBaseURL == "https://opencode.ai/inference/go/anthropic/v1",
                       "Messages 请求地址错误：\(messagesGo.wireBaseURL)")

            let kimi = ProviderSetting(kind: .openAICompatible, preset: .kimi)
            var kimiMessages = kimi
            kimiMessages.applyWireProtocol(.anthropicMessages)
            try expect(kimiMessages.modelsBaseURL == "https://api.moonshot.cn/v1",
                       "Kimi Messages 的模型列表应回到 Chat 根地址：\(kimiMessages.modelsBaseURL)")

            let proxy = ProviderSetting(
                kind: .openAICompatible,
                baseURL: "https://proxy.example.com/v1",
                model: "m",
                preset: .openCodeGo
            )
            try expect(proxy.wireBaseURL == "https://proxy.example.com/v1",
                       "自定义代理地址不应被预设覆盖：\(proxy.wireBaseURL)")
            try expect(proxy.requestStyle.sessionHeader != nil,
                       "绑定 Go 预设时仍应发送会话头")

            try expect(OpenAICompatiblePreset.commandCode.defaultBaseURL == "https://api.commandcode.ai/provider/v1",
                       "Command Code 地址错误")
            try expect(OpenAICompatiblePreset.openDesign.defaultBaseURL == "https://amr-link.open-design.ai/v1",
                       "OpenDesign 地址错误")

            let miniMax = ProviderSetting(kind: .openAICompatible, preset: .miniMax)
            let openDesign = ProviderSetting(kind: .openAICompatible, preset: .openDesign)
            try expect(miniMax.requestStyle.messagesAuth == .bearer,
                       "MiniMax Messages 应使用 Bearer")
            try expect(openDesign.requestStyle.messagesAuth == .bearer,
                       "OpenDesign Messages 应使用 Bearer")
            try expect(go.requestStyle.messagesAuth == .xApiKey,
                       "OpenCode Go Messages 应使用 x-api-key")
            try expect(ProviderSetting(kind: .anthropic).requestStyle.messagesAuth == .xApiKey,
                       "Anthropic Messages 应使用 x-api-key")
            return "preset endpoints / protocol switch / session header ok"
        }

        // Anthropic /v1/messages 请求体与供应方品牌识别
        check("llm.anthropicAndBranding") {
            let leadingAssistant = LLMRequest(
                model: "claude-opus-5-5",
                messages: [.system("sys"), .assistant("prev"), .user("u1"), .user("u2")],
                stream: false,
                temperature: 0.7,
                maxTokens: 4096
            )
            let anthropicHigh = ProviderSetting(kind: .anthropic, model: "claude-opus-5-5", thinkingLevel: .high)
            let data = AnthropicClient.requestBody(for: leadingAssistant, provider: anthropicHigh)
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            try expect(obj["system"] as? String == "sys", "Anthropic 应把 system 拆到顶层字段")
            let msgs = obj["messages"] as? [[String: Any]] ?? []
            try expect(msgs.first?["role"] as? String == "user", "Anthropic 首条非 system 消息必须为 user")
            try expect(msgs.count == 3, "连续两条 user 应合并为一条")
            try expect((obj["thinking"] as? [String: Any])?["type"] as? String == "adaptive",
                       "Anthropic 开启思考应发 thinking.adaptive")
            try expect((obj["output_config"] as? [String: Any])?["effort"] as? String == "high",
                       "Anthropic 开启思考应发顶层 output_config.effort")
            try expect(obj["temperature"] == nil,
                       "Anthropic 2026-10-21 协议不再发送 temperature")

            let toolReq = LLMRequest(
                model: "claude-opus-5-5",
                messages: [.user("extract")],
                stream: false,
                maxTokens: 4096,
                tools: [LLMToolDefinition(name: "create_character_card", description: "d", parametersJSON: #"{"type":"object"}"#)],
                toolChoiceName: "create_character_card",
                parallelToolCalls: false
            )
            let anthropicMax = ProviderSetting(kind: .anthropic, model: "claude-opus-5-5", thinkingLevel: .max)
            let toolData = AnthropicClient.requestBody(for: toolReq, provider: anthropicMax)
            let toolObj = try JSONSerialization.jsonObject(with: toolData) as? [String: Any] ?? [:]
            try expect(toolObj["thinking"] == nil, "强制 tool_choice 时不应发 thinking")
            try expect((toolObj["tool_choice"] as? [String: Any])?["name"] as? String == "create_character_card",
                       "Anthropic tool_choice 应指定工具名")

            // 品牌识别（OpenAI 兼容不包含 DeepSeek / OpenRouter / Claude，未知 host 回落 ProviderOpenAI）
            try expect(ProviderKind.anthropic.logoAssetName(forBaseURL: nil) == "ProviderAnthropic",
                       "Claude 应使用 ProviderAnthropic")
            try expect(ProviderKind.openAICompatible.logoAssetName(forBaseURL: "https://api.kimi.com/coding/v1") == "ProviderKimi",
                       "Kimi Coding Plan 应识别为 ProviderKimi")
            try expect(ProviderKind.openAICompatible.logoAssetName(forBaseURL: "https://open.bigmodel.cn/api/coding/paas/v4") == "ProviderZai",
                       "GLM Coding Plan 应识别为 ProviderZai")
            try expect(ProviderKind.openAICompatible.logoAssetName(forBaseURL: "https://api.deepseek.com") == "ProviderOpenAI",
                       "OpenAI 兼容不应再匹配 DeepSeek")
            try expect(ProviderKind.openAICompatible.logoAssetName(forBaseURL: "https://proxy.example.com/openai/v1") == "ProviderOpenAI",
                       "未知 host 不应受路径 /openai/ 干扰，应回落 ProviderOpenAI")
            try expect(ModelCatalog.latest(for: .anthropic) == "claude-opus-5-5",
                       "Anthropic 默认模型应为最新 claude-opus-5-5")
            try expect(TokenEstimator.contextWindow(for: "claude-opus-5-5") == 1_000_000,
                       "Claude 5.5 上下文窗口应为 1M")

            return "anthropic request + brand rules ok"
        }

        // 200 流里的 error 块不能被静默丢弃
        check("llm.streamError") {
            let errorJSON = #"{"error":{"message":"rate limit exceeded","type":"rate_limit"}}"#
            try expect(
                OpenAICompatibleClient.streamErrorDetail(from: Data(errorJSON.utf8))
                    == "rate_limit：rate limit exceeded",
                "SSE 错误块没有解出详情"
            )
            let normalJSON = #"{"choices":[{"delta":{"content":"hi"}}]}"#
            try expect(
                OpenAICompatibleClient.streamErrorDetail(from: Data(normalJSON.utf8)) == nil,
                "正常 chunk 不应被当成错误"
            )
            try expect(
                LLMError.streamError(detail: "x").localizedDescription == "生成中断：x",
                "streamError 文案不对"
            )
            return "SSE 错误块识别 ok"
        }

        // 13 · 真实备份（Real Archive Verify 注入 fixture）：解码 → 再导出 → 重开 → 落盘读回
        check("archive.realBackup") {
            guard let url = Bundle.main.url(
                forResource: "android-backup-sample",
                withExtension: "json"
            ) else {
                return "skipped (no fixture)"
            }
            let data = try Data(contentsOf: url)
            let archive = try Archive.openAny(data)
            guard case .full(let original) = archive else {
                throw Failure(message: "真实备份应识别为全量备份")
            }
            try expect(original.projects.count == 2,
                       "应 2 本书，实际 \(original.projects.count)")

            let first = original.projects[0].snapshot.projectPayload
            let second = original.projects[1].snapshot.projectPayload
            try expect(first.manuscript.count == 564_212,
                       "第一本正文应为 564212，实际 \(first.manuscript.count)")
            try expect(second.manuscript.count == 554_514,
                       "第二本正文应为 554514，实际 \(second.manuscript.count)")
            try expect(first.messages.count == 46 && second.messages.count == 42,
                       "消息数不对：\(first.messages.count)/\(second.messages.count)")
            try expect(first.world.characters.count == 24
                        && second.world.characters.count == 24,
                       "人物卡数不对")
            try expect(first.world.worldbookEntries.count == 1,
                       "世界书数不对")
            try expect(first.world.events.isEmpty,
                       "事件卡数不对")
            try expect(original.settings.autoConversationSummary,
                       "自动摘要开关没导入")
            try expect(original.settings.conversationSummaryThresholdPercent == 95,
                       "自动摘要阈值没导入")
            try expect(original.settings.inputBudgetTokens == 1_000_000,
                       "输入预算没导入")

            let exported = try Archive.makeFullArchive(
                settings: original.settings,
                projects: original.projects,
                activeProjectID: original.activeProjectID
            )
            let reopened = try Archive.readFullBackup(exported)
            try expect(reopened.projects.count == original.projects.count,
                       "导出后书数变了")
            for (before, after) in zip(original.projects, reopened.projects) {
                let a = before.snapshot.projectPayload
                let b = after.snapshot.projectPayload
                try expect(a.manuscript == b.manuscript, "导出后正文变了")
                try expect(a.messages.count == b.messages.count, "导出后消息数变了")
                try expect(a.world.characters.count == b.world.characters.count,
                           "导出后人物卡数变了")
                try expect(a.world.events.count == b.world.events.count,
                           "导出后事件卡数变了")
                try expect(a.world.currentState == b.world.currentState,
                           "导出后世界状态变了")
                try expect(before.sourceText == after.sourceText, "导出后原文变了")
            }

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("real-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let restored = try Archive.restore(
                original.projects,
                into: files,
                ownerID: "real-fixture"
            )
            try expect(restored.count == 2, "真实备份落盘失败")
            let reloaded = files.loadFullPayload(restored[0].id)
            try expect(reloaded.manuscript.count == first.manuscript.count,
                       "落盘正文长度变了")
            return "real backup import/export/restore PASS"
        }

        // 14 · 书稿落盘加密：密文、读回、旧明文迁移、篡改拒绝
        check("store.encryption") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("enc-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let projectID = "enc-fixture"
            var payload = ProjectPayload()
            payload.manuscript = "ENCRYPTION_MARKER 正文"
            try files.savePayload(payload, projectID: projectID)

            let url = files.projectDirectory(projectID)
                .appendingPathComponent("payload.json")
            let sealed = try Data(contentsOf: url)
            try expect(PayloadCipher.isEncrypted(sealed), "payload.json 应带加密魔数")
            try expect(sealed.range(of: Data("ENCRYPTION_MARKER".utf8)) == nil,
                       "密文里不应出现正文标记")
            try expect(files.loadPayload(projectID).manuscript == payload.manuscript,
                       "解密读回不一致")

            // 旧明文需自动迁移：写入明文数据后执行单次读取，文件应自动迁移为密文格式。
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(payload).write(to: url, options: .atomic)
            try expect(files.loadPayload(projectID).manuscript == payload.manuscript,
                       "旧明文读不回")
            let migrated = try Data(contentsOf: url)
            try expect(PayloadCipher.isEncrypted(migrated), "旧明文没有加密迁移")

            // 认证标签被篡改后必须解密失败，禁止静默返回错误数据。
            var tampered = sealed
            tampered[tampered.count - 1] ^= 0xFF
            var rejected = false
            do { _ = try PayloadCipher.open(tampered) } catch { rejected = true }
            try expect(rejected, "被篡改的密文不应解密成功")

            // 原文、译文与 payload 用同一套落盘加密。
            let sourceText = "SOURCE_MARKER 原文"
            try files.saveSource(sourceText, projectID: projectID)
            let sourceURL = files.projectDirectory(projectID)
                .appendingPathComponent("source.json")
            let sealedSource = try Data(contentsOf: sourceURL)
            try expect(PayloadCipher.isEncrypted(sealedSource), "source.json 应带加密魔数")
            try expect(
                sealedSource.range(of: Data("SOURCE_MARKER".utf8)) == nil,
                "source 密文里不应出现原文标记"
            )
            try expect(files.loadSource(projectID) == sourceText, "source 解密读回不一致")

            let segment = TranslationSegment(
                owner: "owner",
                project: projectID,
                sourceHash: "h",
                segment: 0,
                payload: "TRANSLATION_MARKER 译文",
                // ISO-8601 只保留整秒；固定时间戳避免 Date 亚秒精度导致相等断言失败。
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
            try files.saveTranslations([segment], projectID: projectID)
            let translationURL = files.projectDirectory(projectID)
                .appendingPathComponent("translations.json")
            let sealedTranslation = try Data(contentsOf: translationURL)
            try expect(
                PayloadCipher.isEncrypted(sealedTranslation),
                "translations.json 应带加密魔数"
            )
            try expect(
                sealedTranslation.range(of: Data("TRANSLATION_MARKER".utf8)) == nil,
                "translations 密文里不应出现译文标记"
            )
            try expect(
                files.loadTranslations(projectID) == [segment],
                "translations 解密读回不一致"
            )

            // 旧明文迁移：source 与 translations 都要转成密文。
            try encoder.encode(FileStore.SourceDocument(text: "OLD_SOURCE"))
                .write(to: sourceURL, options: .atomic)
            try expect(files.loadSource(projectID) == "OLD_SOURCE", "旧 source 明文读不回")
            let migratedSource = try Data(contentsOf: sourceURL)
            try expect(
                PayloadCipher.isEncrypted(migratedSource),
                "旧 source 明文没有加密迁移"
            )

            try encoder.encode([segment])
                .write(to: translationURL, options: .atomic)
            try expect(
                files.loadTranslations(projectID) == [segment],
                "旧 translations 明文读不回"
            )
            let migratedTranslation = try Data(contentsOf: translationURL)
            try expect(
                PayloadCipher.isEncrypted(migratedTranslation),
                "旧 translations 明文没有加密迁移"
            )

            // 正文独立文件：优先于 payload.json 里的旧 manuscript。
            try files.saveBody(
                "BODY_MARKER 正文",
                chapters: [Chapter(title: "第一章", location: 0)],
                projectID: projectID
            )
            let pagesURL = files.projectDirectory(projectID)
                .appendingPathComponent("body.pages", isDirectory: true)
            let pageURL = pagesURL.appendingPathComponent("0000.bin")
            let metaURL = files.projectDirectory(projectID)
                .appendingPathComponent("body.meta.json")
            let sealedPage = try Data(contentsOf: pageURL)
            try expect(PayloadCipher.isEncrypted(sealedPage), "正文页应带加密魔数")
            try expect(
                sealedPage.range(of: Data("BODY_MARKER".utf8)) == nil,
                "正文页密文里不应出现正文标记"
            )
            let sealedMeta = try Data(contentsOf: metaURL)
            try expect(PayloadCipher.isEncrypted(sealedMeta), "body.meta.json 应加密")
            try expect(files.loadBodyMeta(projectID)?.pageCount == 1, "页数元数据不对")
            try expect(
                files.loadBodyPage(projectID, index: 0) == "BODY_MARKER 正文",
                "单页解密不一致"
            )
            let bodyLoaded = files.loadFullPayload(projectID)
            try expect(bodyLoaded.manuscript == "BODY_MARKER 正文", "正文文件读回不一致")
            try expect(bodyLoaded.chapters.first?.title == "第一章", "章节索引读回不一致")

            // 缺正文文件时回退到旧 payload.json，兼容拆分前的书。
            try FileManager.default.removeItem(at: pagesURL)
            try FileManager.default.removeItem(at: metaURL)
            try expect(
                files.loadPayload(projectID).manuscript == payload.manuscript,
                "缺正文页时应回退旧 payload"
            )

            return "落盘密文 / 读回 / 明文迁移 / 篡改拒绝 / 原文与译文 / 正文独立文件 均通过"
        }

        // 损坏的 payload 禁止作为空书稿处理：以只读模式打开，且阻止任何写盘操作
        check("store.corruptPayload") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("corrupt-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "corrupt-book", title: "损坏测试")
            try files.saveProject(project)
            let payloadURL = files.projectDirectory(project.id)
                .appendingPathComponent("payload.json")
            try Data("这不是 JSON".utf8).write(to: payloadURL, options: .atomic)

            let store = AppStore(fileStore: files)
            let session = store.openSession(for: project)
            try expect(session.isReadOnly, "损坏 payload 应按只读打开")
            try expect(
                store.errorMessage?.contains("只读") == true,
                "应上屏只读原因：\(store.errorMessage ?? "nil")"
            )

            let before = try Data(contentsOf: payloadURL)
            session.payload.composerDraft = "不应落盘"
            session.saveNow()
            let after = try Data(contentsOf: payloadURL)
            try expect(before == after, "只读会话不应覆盖 payload.json")
            return "损坏 payload 只读保护 ok"
        }

        // 15 · 摘要元数据：键格式、sourceHash、历史版本
        check("summary.metadata") {
            let helloKey = SummaryKey.messageKey(id: "abc", content: "hello")
            try expect(
                helloKey
                    == "user:abc:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
                "summary key 格式不对：\(helloKey)"
            )
            var world = WorldBook(longTermRules: "旧规则", summaryUpdatedAt: 1)
            let changed = world.applySummaryUpdate(
                content: "新规则",
                newKeys: [helloKey],
                now: 123
            )
            try expect(changed && world.longTermRules == "新规则", "摘要内容没更新")
            try expect(
                world.summarySourceHash
                    == "942c595c944e9ab6c574e53335124f9a97e0a51602586b80a2aebfc80b57edb0",
                "sourceHash 不对：\(world.summarySourceHash)"
            )
            try expect(world.summarizedMessageIDs == ["abc"], "消息 id 没回填")
            try expect(
                world.summaryPreviousRevisions.last?.content == "旧规则",
                "旧内容没进历史版本"
            )
            try expect(
                world.summaryRulesVersion == 1 && world.summaryUpdatedAt == 123,
                "规则版本或更新时间不对"
            )

            let worldKey = SummaryKey.messageKey(id: "def", content: "world")
            _ = world.applySummaryUpdate(content: "再新", newKeys: [worldKey], now: 456)
            try expect(
                world.summarySourceHash
                    == "770926506986066dc43911ce2e4ef13f0e575124d24c1806db0db24f8b6dbe9a",
                "多键 sourceHash 不对：\(world.summarySourceHash)"
            )
            for index in 0..<12 {
                _ = world.applySummaryUpdate(
                    content: "v\(index)",
                    newKeys: [],
                    now: Int64(index)
                )
            }
            try expect(
                world.summaryPreviousRevisions.count == 10,
                "历史版本应只保留 10 条，实际 \(world.summaryPreviousRevisions.count)"
            )
            return "键 / SHA-256 / 历史版本 均通过"
        }

        // 恢复上一版摘要：弹出最后一条历史记录，回滚内容与源键，并更新 updatedAt 为当前时间
        check("summary.restore") {
            var world = WorldBook()
            let key = SummaryKey.messageKey(id: "m1", content: "要求")
            _ = world.applySummaryUpdate(content: "第一版", newKeys: [key], now: 100)
            _ = world.applySummaryUpdate(content: "第二版", newKeys: [], now: 200)
            try expect(
                world.summaryPreviousRevisions.count == 1,
                "应用两次后应有一条历史，实际 \(world.summaryPreviousRevisions.count)"
            )
            try expect(world.restorePreviousSummary(now: 300), "应能恢复上一版")
            try expect(world.longTermRules == "第一版", "恢复内容不对：\(world.longTermRules)")
            try expect(
                world.summaryPreviousRevisions.isEmpty,
                "恢复后历史应弹出"
            )
            try expect(world.summaryUpdatedAt == 300, "恢复后更新时间应为当前")
            try expect(
                world.summarySourceMessageKeys == [key],
                "恢复后源键未回滚：\(world.summarySourceMessageKeys)"
            )
            try expect(
                !world.restorePreviousSummary(now: 400),
                "没有历史时不应恢复"
            )
            return "恢复上一版 / 时间戳 ok"
        }

        // 生成中断恢复：进程在生成过程中被终止后，下次启动需将消息标记为中断状态。
        check("generation.recovery") {
            var payload = ProjectPayload()
            payload.generatingMessageID = "msg-1"
            try expect(
                payload.recoverInterruptedGeneration() == "msg-1",
                "未恢复生成中的消息"
            )
            try expect(payload.generatingMessageID == nil, "generatingMessageID 未清空")
            try expect(
                payload.interruptedMessageIDs == ["msg-1"],
                "中断标记未写入"
            )
            try expect(
                payload.recoverInterruptedGeneration() == nil,
                "没有生成任务时不应重复标记"
            )
            return "生成中断恢复通过"
        }

        // 16 · 大正文 JSON 编解码耗时（只记录，不做硬门槛）
        check("perf.manuscriptCodec") {
            let body = String(repeating: "字", count: 200_000)
            let payload = ProjectPayload(manuscript: body)
            let started = Date()
            let data = try Archive.jsonEncoder.encode(payload)
            let decoded = try Archive.jsonDecoder.decode(
                ProjectPayload.self,
                from: data
            )
            let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
            try expect(decoded.manuscript.count == body.count,
                       "编解码后正文长度不一致")
            return "20 万字 payload 编解码 \(milliseconds)ms，\(data.count / 1024)KB"
        }

        // 17 · 章节扫描耗时（正文是拼出来的，避免测到 I/O）
        check("perf.chapterScan") {
            var parts: [String] = []
            parts.reserveCapacity(2_000)
            for index in 0..<2_000 {
                parts.append("第\(index)章 测试\n这是一段正文。\n")
            }
            let body = parts.joined()
            let started = Date()
            let chapters = ChapterScanner.scan(body)
            let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
            try expect(chapters.count == 2_000,
                       "章节数不对：应 2000，实际 \(chapters.count)")
            return "\(body.count) 字扫出 \(chapters.count) 章，\(milliseconds)ms"
        }

        // 世界书空正文仍要生成块：APK 只按 enabled 过滤，不看 content
        check("prompt.emptyWorldbook") {
            var world = WorldBook()
            world.worldbookEntries = [
                WorldbookEntry(title: "EMPTY_WORLDBOOK", body: "")
            ]
            let assembly = PromptAssembly.from(
                world: world,
                manuscript: "",
                assistantSupplement: "",
                settings: AppSettings(),
                projectID: "p-empty"
            )
            let system = PromptComposer.systemPrompt(
                from: PromptComposer.writingBlocks(assembly)
            )
            try expect(
                system.contains("# EMPTY_WORLDBOOK"),
                "空正文世界书没有生成标题块"
            )
            return "空正文世界书块 ok"
        }

        // 宇宙条目：全局启用与本书勾选，缺一不可
        check("universe.enabledGate") {
            var settings = AppSettings()
            settings.universeEntries = [
                UniverseEntry(id: "on", title: "启用"),
                UniverseEntry(id: "off", title: "停用", enabled: false),
            ]
            let injected = settings.enabledUniverseEntries(for: ["on", "off", "missing"])
            try expect(
                injected.map(\.id) == ["on"],
                "只应注入全局启用且本书勾选的条目，实际 \(injected.map(\.id))"
            )
            try expect(
                settings.enabledUniverseEntries(for: []).isEmpty,
                "本书未勾选时不应注入"
            )
            let legacy = Data(
                #"{"id":"x","title":"旧","body":"","kind":"worldbook","updatedAt":"2026-01-01T00:00:00Z"}"#
                    .utf8
            )
            let decoded = try Archive.jsonDecoder.decode(
                UniverseEntry.self,
                from: legacy
            )
            try expect(decoded.enabled, "旧存档缺少 enabled 时应默认启用")
            return "宇宙全局启用 / 本书勾选 ok"
        }

    }
}
#endif
