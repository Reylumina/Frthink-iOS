import Foundation

extension Archive {
    /// 全量存档载荷（对应原版 `I1\S`）。
    ///
    /// `credentialSecrets` 不导出：API Key 仅保存在系统钥匙串中。
    /// （原版界面文案就是「不含 API 信息」）。
    struct FullBackupPayload: Codable {
        var formatVersion: Int
        var createdAt: Int64
        var settings: AppSettings
        var projects: [ProjectBackup]
        /// 原版字段叫 `activeProjectId`；iOS 的当前书由根视图持有，导出时留空。
        var activeProjectID: String
        /// 存档 `settings` 对象里实际出现的键（iOS 属性名与 Android 键名都算），
        /// 供 `mergeSettings` 判断哪些字段可以覆盖；不写进存档。
        var settingsKeyNames: Set<String> = []

        private enum CodingKeys: String, CodingKey {
            case formatVersion, createdAt, settings, projects
            case corpusLibrary
            case activeProjectID = "activeProjectId"
        }

        /// Android 备份缺字段时的导出回落值。
        private static let fallbackTemperature = 0.2
        private static let fallbackMaxTokens = 4_096
        /// 导出给 Android 的语料库节点标识。
        private static let corpusNodeID = "ios-corpus"
        private static let corpusNodeName = "本机语料库"

        init(
            settings: AppSettings,
            projects: [ProjectBackup],
            activeProjectID: String = ""
        ) {
            self.formatVersion = Archive.payloadVersion
            self.createdAt = Archive.nowMillis
            self.settings = settings
            self.projects = projects
            self.activeProjectID = activeProjectID
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            formatVersion = (try? c.decode(Int.self, forKey: .formatVersion)) ?? 1
            createdAt = (try? c.decode(Int64.self, forKey: .createdAt)) ?? 0
            // settings 必填：书项目存档也用 `writing-workspace-backup`，靠有没有
            // settings 区分，避免把书项目存档当成全量备份而清空本机设置。
            guard c.contains(.settings),
                  (try? c.decodeNil(forKey: .settings)) != true else {
                throw DecodingError.keyNotFound(
                    CodingKeys.settings,
                    DecodingError.Context(
                        codingPath: c.codingPath,
                        debugDescription: "全量备份缺少 settings"
                    )
                )
            }
            // 先按 iOS 自己的结构宽松解，再用原版的真实字段覆盖。
            // Android 的 StoredSettings 键名和 iOS 不同，这一步是能不能把
            // 全局预设 / 技能 / 世界书 / 语料库读进来的关键。
            var merged = (try? c.decode(AppSettings.self, forKey: .settings)) ?? AppSettings(providers: [])
            if let extra = try? c.decode(SettingsExtra.self, forKey: .settings) {
                extra.apply(to: &merged)
            }
            // 语料库同时兼容顶层 `corpusLibrary`（库 → 集合嵌套）与 `settings` 内嵌列表，顶层优先。
            if let topLevelCorpus = try? c.decode(
                SettingsExtra.CorpusLibraryJSON.self,
                forKey: .corpusLibrary
            ) {
                let libraries = topLevelCorpus.libraries()
                if !libraries.isEmpty {
                    merged.corpusLibraries = libraries
                    if libraries.contains(where: \.enabled) {
                        merged.corpusEnabled = true
                    }
                }
            }
            settings = merged
            // 记下存档里明确出现的设置键。iOS 导出的存档用属性名，Android 备份
            // 用原版键名，`mergeSettings` 两种都认；缺键的字段保留本机值。
            // 解析不出来时留空集合，方向是「什么也不覆盖」，不会写坏设置。
            var keyNames: Set<String> = []
            if let rawSettings = try? c.decode(
                [String: AnyCodable].self,
                forKey: .settings
            ) {
                keyNames = Set(rawSettings.keys)
            }
            if c.contains(.corpusLibrary) { keyNames.insert("corpusLibrary") }
            settingsKeyNames = keyNames
            projects = try c.decode([ProjectBackup].self, forKey: .projects)
            activeProjectID = (try? c.decode(String.self, forKey: .activeProjectID)) ?? ""
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(formatVersion, forKey: .formatVersion)
            try c.encode(createdAt, forKey: .createdAt)
            try c.encode(androidSettingsObject, forKey: .settings)
            try c.encode(projects, forKey: .projects)
            try c.encode(activeProjectID, forKey: .activeProjectID)
            if let corpus = androidCorpusNode {
                try c.encode(corpus, forKey: .corpusLibrary)
            }
        }

        /// 导出同时保留 iOS 键和 Android 读得懂的键；Android 忽略多余键。
        private var androidSettingsObject: AnyCodable {
            let data = (try? Archive.jsonEncoder.encode(settings)) ?? Data()
            var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let provider = settings.activeProvider
            dict["globalPreset"] = settings.globalPreset
            dict["aiFlavorRules"] = settings.aiFlavorRules
            dict["worldBuildInstruction"] = settings.worldBuildInstruction
            dict["plotOutlineInstruction"] = settings.plotOutlineInstruction
            dict["imitationInstruction"] = settings.imitationInstruction
            dict["inputBudgetTokens"] = settings.inputBudgetTokens
            dict["outputBudgetTokens"] = settings.reservedOutputTokens
            dict["autoConversationSummary"] = settings.autoConversationSummary
            dict["conversationSummaryThresholdPercent"] =
                settings.conversationSummaryThresholdPercent
            dict["excludeAssistantChatHistory"] = settings.excludeAssistantChatHistory
            dict["primaryModel"] = provider?.resolvedModel ?? ""
            dict["writingModel"] = provider?.resolvedModel ?? ""
            dict["summaryModel"] = settings.summaryModel
            // 原版 `translationModel` 是模型名，不是 iOS 的供应方 id；跟随当前时留空。
            dict["translationModel"] = settings.providers
                .first { $0.id == settings.translationProviderID }?
                .resolvedModel ?? ""
            dict["baseUrl"] = provider?.baseURLForDisplay ?? ""
            dict["apiKey"] = ""
            dict["temperature"] = provider?.temperature ?? Self.fallbackTemperature
            dict["maxTokens"] = provider?.maxTokens ?? Self.fallbackMaxTokens
            dict["useStream"] = true
            dict["owner"] = settings.ownerID
            dict["corpusEnabled"] = settings.corpusEnabled
            dict["writingFontSize"] = Int(settings.bodyFontSize)
            dict["readingFontSize"] = Int(settings.bodyFontSize)
            dict["requireApproval"] = false
            dict["supportModel"] = ""
            dict["availableModels"] = [] as [Any]
            dict["modelCapabilities"] = [:] as [String: Any]
            dict["composerDraft"] = ""
            dict["apiConfigured"] = !settings.providers.isEmpty
            dict["promptTokens"] = 0
            dict["completionTokens"] = 0
            dict["credentials"] = [] as [Any]
            dict["activeCredentialId"] = ""
            dict["agents"] = [] as [Any]
            dict["aiFlavorRulesDraft"] = settings.aiFlavorRules
            dict["promptBlocks"] = [] as [Any]
            dict["motionFrameRate"] = "FPS_120"
            dict["skills"] = settings.skills.map {
                [
                    "id": $0.id,
                    "name": $0.name,
                    "prompt": $0.content,
                    "enabled": $0.enabled,
                ]
            }
            dict["worldbooks"] = settings.universeEntries
                .filter { $0.kind == .worldbook }
                .map {
                    Archive.androidWorldbookJSON(
                        id: $0.id,
                        title: $0.title,
                        content: $0.body,
                        enabled: $0.enabled
                    )
                }
            return AnyCodable(raw: dict)
        }

        private var androidCorpusNode: AnyCodable? {
            guard !settings.corpusLibraries.isEmpty else { return nil }
            let node: [String: Any] = [
                "id": Self.corpusNodeID,
                "name": Self.corpusNodeName,
                "enabled": settings.corpusEnabled,
                "collections": settings.corpusLibraries.map(Self.encodeCorpusLibrary),
            ]
            return AnyCodable(raw: node)
        }

        private static func encodeCorpusLibrary(_ library: CorpusLibrary) -> [String: Any] {
            [
                "id": library.id,
                "name": library.name,
                "enabled": library.enabled,
                "rules": library.rules,
                "processedKeys": library.processedKeys,
                "deletedTextKeys": library.deletedTextKeys,
                "classifiedKeys": library.classifiedKeys,
                "entries": library.entries.map(encodeCorpusEntry),
            ]
        }

        private static func encodeCorpusEntry(_ entry: CorpusEntry) -> [String: Any] {
            [
                "id": entry.id,
                "source": entry.source,
                "origins": entry.source.isEmpty ? [] : [entry.source],
                "title": entry.title,
                "text": entry.text,
                "category": entry.category,
                "tags": entry.tags,
                "createdAt": 0,
                "updatedAt": 0,
            ]
        }
    }

    // MARK: - 原版 settings 的适配层

    /// Android `StoredSettings` 里 iOS 也需要的那部分字段。
    ///
    /// 键名以真实备份文件为准（2026-10-30 导出的全量备份）。只声明要映射的，
    /// 其余交给 Decodable 忽略。
    struct SettingsExtra: Decodable {
        /// Android 预算字段的合法范围。
        private static let minBudgetTokens = 1_024
        private static let maxInputBudgetTokens = 1_000_000
        private static let maxOutputBudgetTokens = 100_000

        struct SkillJSON: Decodable {
            var id: String?
            var name: String?
            /// 原版字段叫 `prompt`，iOS 叫 `content`。
            var prompt: String?
            var enabled: Bool?
        }
        struct WorldbookJSON: Decodable {
            var id: String?
            var title: String?
            var content: String?
            var enabled: Bool?
        }
        struct CorpusEntryJSON: Decodable {
            var source: String?
            var title: String?
            var text: String?
            var category: String?
            var tags: [String]?
        }
        /// 语料库。原版允许「库 → 集合 → 子集合」任意嵌套，iOS 侧平铺成
        /// 多个 `CorpusLibrary`，每一层有自己的名字和条目。
        struct CorpusLibraryJSON: Decodable {
            struct NodeJSON: Decodable {
                var id: String?
                var name: String?
                var enabled: Bool?
                var entries: [CorpusEntryJSON]?
                var collections: [NodeJSON]?
            }
            var id: String?
            var name: String?
            var enabled: Bool?
            var entries: [CorpusEntryJSON]?
            var collections: [NodeJSON]?

            /// 把嵌套结构压平成 iOS 的库列表；没有名字也没有条目的节点跳过。
            func libraries() -> [CorpusLibrary] {
                var result: [CorpusLibrary] = []
                append(
                    id: id,
                    name: name,
                    enabled: enabled ?? true,
                    entries: entries ?? [],
                    into: &result
                )
                for collection in collections ?? [] {
                    flatten(collection, into: &result)
                }
                return result
            }

            private func flatten(_ node: NodeJSON, into result: inout [CorpusLibrary]) {
                append(
                    id: node.id,
                    name: node.name,
                    enabled: node.enabled ?? true,
                    entries: node.entries ?? [],
                    into: &result
                )
                for child in node.collections ?? [] {
                    flatten(child, into: &result)
                }
            }

            private func append(
                id: String?,
                name: String?,
                enabled: Bool,
                entries rawEntries: [CorpusEntryJSON],
                into result: inout [CorpusLibrary]
            ) {
                let mapped = rawEntries.compactMap { raw -> CorpusEntry? in
                    guard let text = raw.text, !text.isEmpty else { return nil }
                    return CorpusEntry(
                        source: raw.source ?? "",
                        title: raw.title ?? "",
                        text: text,
                        category: raw.category ?? "",
                        tags: raw.tags ?? []
                    )
                }
                let trimmedName = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedName.isEmpty || !mapped.isEmpty else { return }
                result.append(
                    CorpusLibrary(
                        id: id.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString,
                        name: trimmedName.isEmpty ? "导入语料" : trimmedName,
                        entries: mapped,
                        enabled: enabled
                    )
                )
            }
        }

        var globalPreset: String?
        var aiFlavorRules: String?
        var worldBuildInstruction: String?
        var plotOutlineInstruction: String?
        var imitationInstruction: String?
        var skills: [SkillJSON]?
        var worldbooks: [WorldbookJSON]?
        var corpusLibrary: CorpusLibraryJSON?
        /// 原版 `inputBudgetTokens`（长上下文预算里的输入上限）。
        var inputBudgetTokens: Int?
        /// 原版 `outputBudgetTokens`（单次生成的最大输出）。
        var outputBudgetTokens: Int?
        var autoConversationSummary: Bool?
        var conversationSummaryThresholdPercent: Int?
        var excludeAssistantChatHistory: Bool?
        var summaryModel: String?

        func apply(to settings: inout AppSettings) {
            func assignNonEmpty(_ value: String?, to keyPath: WritableKeyPath<AppSettings, String>) {
                guard let value, !value.isEmpty else { return }
                settings[keyPath: keyPath] = value
            }
            assignNonEmpty(globalPreset, to: \.globalPreset)
            assignNonEmpty(aiFlavorRules, to: \.aiFlavorRules)
            assignNonEmpty(worldBuildInstruction, to: \.worldBuildInstruction)
            assignNonEmpty(plotOutlineInstruction, to: \.plotOutlineInstruction)
            assignNonEmpty(imitationInstruction, to: \.imitationInstruction)

            if let inputBudgetTokens, inputBudgetTokens > 0 {
                settings.inputBudgetTokens = min(
                    max(inputBudgetTokens, Self.minBudgetTokens),
                    Self.maxInputBudgetTokens
                )
            }
            if let outputBudgetTokens, outputBudgetTokens > 0 {
                settings.reservedOutputTokens = min(
                    max(outputBudgetTokens, Self.minBudgetTokens),
                    Self.maxOutputBudgetTokens
                )
            }
            if let autoConversationSummary {
                settings.autoConversationSummary = autoConversationSummary
            }
            if let conversationSummaryThresholdPercent {
                settings.conversationSummaryThresholdPercent =
                    min(max(conversationSummaryThresholdPercent, 1), 100)
            }
            if let excludeAssistantChatHistory {
                settings.excludeAssistantChatHistory = excludeAssistantChatHistory
            }
            if let summaryModel {
                settings.summaryModel = summaryModel
            }
            if let skills {
                settings.skills = skills.compactMap { raw -> Skill? in
                    guard let name = raw.name, !name.isEmpty else { return nil }
                    return Skill(
                        id: raw.id ?? UUID().uuidString,
                        name: name,
                        content: raw.prompt ?? "",
                        enabled: raw.enabled ?? true
                    )
                }
            }
            if let worldbooks, !worldbooks.isEmpty, settings.universeEntries.isEmpty {
                // 只有 iOS 形状没解出任何条目时才用 Android 映射：否则会把
                // 用户自建的 .preset/.skill 宇宙条目覆盖掉，还会把停用的世界书
                // 重新启用。iOS 自己的条目已经带 kind/enabled/updatedAt。
                settings.universeEntries = worldbooks.compactMap { raw in
                    guard let title = raw.title, !title.isEmpty else { return nil }
                    return UniverseEntry(
                        id: raw.id ?? UUID().uuidString,
                        title: title,
                        body: raw.content ?? "",
                        kind: .worldbook,
                        enabled: raw.enabled ?? true
                    )
                }
                // 全局启用状态已经落在条目的 `enabled` 上；项目勾选由
                // `enabledUniverseEntryIds` 单独导入，不能再拿它当全局闸门。
            }
            if let corpusLibrary {
                let libraries = corpusLibrary.libraries()
                if !libraries.isEmpty {
                    settings.corpusLibraries = libraries
                    if libraries.contains(where: \.enabled) {
                        settings.corpusEnabled = true
                    }
                }
            }
        }
    }

    // MARK: - 导出

    /// 构建书项目存档（UTF-8 JSON 字节）。
    static func makeProjectArchive(_ backups: [ProjectBackup]) throws -> Data {
        try makeEnvelope(
            format: projectFormat,
            payload: ProjectArchivePayload(projects: normalizedTranslations(backups))
        )
    }

    /// 构建全量存档。
    static func makeFullArchive(
        settings: AppSettings,
        projects: [ProjectBackup],
        activeProjectID: String = ""
    ) throws -> Data {
        let payload = FullBackupPayload(
            settings: settings,
            projects: normalizedTranslations(projects),
            activeProjectID: activeProjectID
        )
        return try makeEnvelope(format: fullFormat, payload: payload)
    }

    /// 导出前统一译文归属。译文主键是 `(owner, project, target, segment)`，
    /// 分支复制或遗留数据可能包含其他 project id，导出备份时可能触发导入端的重复校验。
    private static func normalizedTranslations(
        _ backups: [ProjectBackup]
    ) -> [ProjectBackup] {
        backups.map { backup in
            var normalized = backup
            normalized.translations = backup.translations.map { segment in
                var copy = segment
                copy.project = backup.projectId
                return copy
            }
            return normalized
        }
    }

    /// 直接编码为明文 JSON 信封（`compression: "none"`），导出文件打开即所见。
    private static func makeEnvelope<T: Codable>(format: String, payload: T) throws -> Data {
        let envelope = PlainEnvelope(
            format: format,
            createdAt: nowMillis,
            payload: payload
        )
        do {
            return try jsonEncoder.encode(envelope)
        } catch {
            throw ArchiveError.createFailed
        }
    }

    private static let filenameDateFormat = "yyyy-MM-dd-HHmm"

    private static let filenameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Archive.filenameDateFormat
        return formatter
    }()

    /// 文件名：`project-yyyy-MM-dd-HHmm.json` /
    /// `backup-yyyy-MM-dd-HHmm.json`。
    static func filename(kind: Kind, at date: Date = Date()) -> String {
        let stamp = filenameFormatter.string(from: date)
        let prefix = kind.isFull ? "backup" : "project"
        return "\(prefix)-\(stamp).\(fileExtension)"
    }

    // MARK: - 导入

    /// 读书项目存档：支持新版纯明文 JSON 与历史 gzip+base64 信封。
    static func readProjectArchive(_ data: Data) throws -> ProjectArchivePayload {
        let header = try decodeEnvelopeHeader(data, kind: .project)
        if header.compression == plainCompressionName {
            let envelope: PlainEnvelope<ProjectArchivePayload>
            do {
                envelope = try jsonDecoder.decode(PlainEnvelope<ProjectArchivePayload>.self, from: data)
            } catch {
                throw ArchiveError.corruptedDetail(isFull: false, detail: decodeDetail(error))
            }
            try validate(envelope.payload)
            return envelope.payload
        }
        return try decodeProjectArchive(openLegacyGzipEnvelope(data, kind: .project))
    }

    private static func decodeProjectArchive(_ json: Data) throws -> ProjectArchivePayload {
        let payload: ProjectArchivePayload
        do {
            payload = try jsonDecoder.decode(ProjectArchivePayload.self, from: json)
        } catch {
            throw ArchiveError.corruptedDetail(
                isFull: false,
                detail: decodeDetail(error)
            )
        }
        try validate(payload)
        return payload
    }

    /// 自动识别格式并分派到对应读取器（同时兼容新版明文 JSON 与历史 gzip+base64 备份）。
    static func openAny(_ data: Data) throws -> Archive.AnyArchive {
        guard data.count >= 2 else { throw ArchiveError.emptyOrDamaged }
        guard data.count <= maxBytes else { throw ArchiveError.fileTooLarge(isFull: true) }

        let header: EnvelopeHeader
        do {
            header = try jsonDecoder.decode(EnvelopeHeader.self, from: data)
        } catch {
            throw ArchiveError.notAnArchive(isFull: true)
        }
        let looksFull = isAcceptedFormat(header.format, kind: .full)
        let looksProject = isAcceptedFormat(header.format, kind: .project)
        guard header.version == envelopeVersion, (looksFull || looksProject) else {
            throw ArchiveError.unsupportedFormat
        }

        if header.compression == plainCompressionName {
            var lastError: Error?
            var fullMissingSettings = false
            if looksFull {
                do {
                    let env = try jsonDecoder.decode(PlainEnvelope<FullBackupPayload>.self, from: data)
                    try validate(env.payload)
                    return .full(env.payload)
                } catch DecodingError.keyNotFound(let key, _) where key.stringValue == "settings" {
                    fullMissingSettings = true
                    lastError = ArchiveError.notAnArchive(isFull: true)
                } catch let archiveError as ArchiveError {
                    lastError = archiveError
                } catch {
                    lastError = ArchiveError.corruptedDetail(isFull: true, detail: decodeDetail(error))
                }
            }
            if looksProject {
                do {
                    let env = try jsonDecoder.decode(PlainEnvelope<ProjectArchivePayload>.self, from: data)
                    try validate(env.payload)
                    return .projects(env.payload)
                } catch let archiveError as ArchiveError {
                    if lastError == nil || fullMissingSettings { lastError = archiveError }
                } catch {
                    if lastError == nil || fullMissingSettings {
                        lastError = ArchiveError.corruptedDetail(isFull: false, detail: decodeDetail(error))
                    }
                }
            }
            throw lastError ?? ArchiveError.notAnArchive(isFull: true)
        }

        let json = try openLegacyGzipEnvelope(data, kind: looksFull ? .full : .project)
        var lastError: Error?
        if looksFull {
            do { return .full(try decodeFullBackup(json)) } catch { lastError = error }
        }
        if looksProject {
            do { return .projects(try decodeProjectArchive(json)) } catch {
                if lastError == nil { lastError = error }
            }
        }
        throw lastError ?? ArchiveError.notAnArchive(isFull: true)
    }

    /// `openAny` 的结果。
    enum AnyArchive {
        case full(FullBackupPayload)
        case projects(ProjectArchivePayload)

        var projects: [ProjectBackup] {
            switch self {
            case .full(let payload): return payload.projects
            case .projects(let payload): return payload.projects
            }
        }
    }

    /// 读全量存档：支持新版纯明文 JSON 与历史 gzip+base64 信封。
    static func readFullBackup(_ data: Data) throws -> FullBackupPayload {
        let header = try decodeEnvelopeHeader(data, kind: .full)
        if header.compression == plainCompressionName {
            let envelope: PlainEnvelope<FullBackupPayload>
            do {
                envelope = try jsonDecoder.decode(PlainEnvelope<FullBackupPayload>.self, from: data)
            } catch DecodingError.keyNotFound(let key, _) where key.stringValue == "settings" {
                throw ArchiveError.notAnArchive(isFull: true)
            } catch {
                throw ArchiveError.corruptedDetail(isFull: true, detail: decodeDetail(error))
            }
            try validate(envelope.payload)
            return envelope.payload
        }
        return try decodeFullBackup(openLegacyGzipEnvelope(data, kind: .full))
    }

    private static func decodeEnvelopeHeader(_ data: Data, kind: Kind) throws -> EnvelopeHeader {
        guard data.count >= 2 else { throw ArchiveError.emptyOrDamaged }
        guard data.count <= maxBytes else {
            throw ArchiveError.fileTooLarge(isFull: kind.isFull)
        }
        let header: EnvelopeHeader
        do {
            header = try jsonDecoder.decode(EnvelopeHeader.self, from: data)
        } catch {
            throw ArchiveError.notAnArchive(isFull: kind.isFull)
        }
        guard header.version == envelopeVersion,
              isAcceptedFormat(header.format, kind: kind) else {
            throw ArchiveError.unsupportedFormat
        }
        guard header.compression == plainCompressionName || header.compression == compressionName else {
            throw ArchiveError.unsupportedCompression
        }
        return header
    }

    private static func decodeFullBackup(_ json: Data) throws -> FullBackupPayload {
        let payload: FullBackupPayload
        do {
            payload = try jsonDecoder.decode(FullBackupPayload.self, from: json)
        } catch DecodingError.keyNotFound(let key, _) where key.stringValue == "settings" {
            // 书项目存档的 format 也在全量白名单里，但它没有 settings：
            // 按「不是有效的全量备份文件」处理，避免清空本地配置。
            throw ArchiveError.notAnArchive(isFull: true)
        } catch {
            throw ArchiveError.corruptedDetail(
                isFull: true,
                detail: decodeDetail(error)
            )
        }
        try validate(payload)
        return payload
    }

    /// 解开历史 `gzip+base64` 信封（向后兼容老备份）。
    private static func openLegacyGzipEnvelope(
        _ data: Data,
        kind: Kind
    ) throws -> Data {
        _ = try decodeEnvelopeHeader(data, kind: kind)
        let envelope: Envelope
        do {
            envelope = try jsonDecoder.decode(Envelope.self, from: data)
        } catch {
            throw ArchiveError.corrupted(isFull: kind.isFull)
        }
        guard envelope.compression == compressionName else {
            throw ArchiveError.unsupportedCompression
        }
        guard let compressed = Data(
            base64Encoded: envelope.payload,
            options: .ignoreUnknownCharacters
        ) else {
            throw ArchiveError.corrupted(isFull: kind.isFull)
        }
        do {
            return try Gzip.decompress(compressed, maxOutputBytes: maxBytes)
        } catch GzipError.outputLimitExceeded {
            throw ArchiveError.decompressedTooLarge
        } catch {
            throw ArchiveError.corrupted(isFull: kind.isFull)
        }
    }

    /// 接受规则：兼容新版 Trama 明文 JSON 与历史备份格式。
    static func isAcceptedFormat(_ format: String, kind: Kind) -> Bool {
        switch kind {
        case .project:
            return format == projectFormat || format == legacyProjectFormat
        case .full:
            return format == projectFormat
                || format == legacyProjectFormat
                || format == fullFormat
                || format == legacyFullFormat
                || format.hasSuffix("-full-backup")
        }
    }

    // MARK: - 语义校验

    /// 书项目存档的语义校验（`I1\L0.b`）。
    static func validate(_ payload: ProjectArchivePayload) throws {
        guard payload.formatVersion == payloadVersion else {
            throw ArchiveError.projectVersionUnsupported
        }
        guard !payload.projects.isEmpty else {
            throw ArchiveError.emptyProjectArchive
        }
        try validateProjects(payload.projects, isFull: false)
    }

    /// 全量存档的语义校验（`I1\L0.a`）。
    static func validate(_ payload: FullBackupPayload) throws {
        guard payload.formatVersion == payloadVersion else {
            throw ArchiveError.payloadVersionUnsupported
        }
        try validateProjects(payload.projects, isFull: true)
    }

    private static func validateProjects(_ projects: [ProjectBackup], isFull: Bool) throws {
        var projectIDs = Set<String>()
        for backup in projects {
            guard backup.formatVersion == payloadVersion else {
                throw ArchiveError.projectVersionUnsupported
            }
            guard !backup.projectId.isEmpty else {
                throw ArchiveError.corrupted(isFull: isFull)
            }
            guard isSafeProjectID(backup.projectId) else {
                throw ArchiveError.invalidProjectID(backup.projectId)
            }
            guard projectIDs.insert(backup.projectId).inserted else {
                throw ArchiveError.duplicateProjects(isFull: isFull)
            }
        }
        try validateTranslations(projects)
    }

    private static let maxProjectIDLength = 128

    /// 项目 id 直接用作目录名。仅拦截路径遍历等安全风险，不限制 id 的字符集：
    /// 历史存档可能包含非 UUID 格式 id，收紧字符集会导致有效备份无法导入。
    private static func isSafeProjectID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= maxProjectIDLength else { return false }
        guard id != ".", id != ".." else { return false }
        guard !id.contains("/"), !id.contains("\\"), !id.contains("\0") else {
            return false
        }
        return !id.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// 译文分段的主键是 `(owner, project, target, sourceHash, segment)`。
    private static func validateTranslations(_ projects: [ProjectBackup]) throws {
        var keys = Set<String>()
        for backup in projects {
            for segment in backup.translations {
                let key = [
                    segment.owner,
                    segment.project,
                    segment.target,
                    segment.sourceHash,
                    String(segment.segment),
                ].joined(separator: "\u{1F}")
                guard keys.insert(key).inserted else {
                    throw ArchiveError.duplicateTranslations
                }
            }
        }
    }

    // MARK: - 落盘

    /// 把校验过的书项目写进 `FileStore`（同 id 覆盖，其余项目不动），返回落盘的 `Project`。
    ///
    /// 译文按本机 `ownerID` 重打归属；每本书先写 UUID 暂存目录，全部成功后才整体换进
    /// 正式目录。`beforeCommit` 仅供自检注入失败。
    @discardableResult
    static func restore(
        _ backups: [ProjectBackup],
        into files: FileStore,
        ownerID: String,
        beforeCommit: (() throws -> Void)? = nil
    ) throws -> [Project] {
        var restored: [Project] = []
        let stagingRoot: URL
        do {
            stagingRoot = try files.makeImportStagingRoot()
        } catch {
            throw ArchiveError.writeFailed(error.localizedDescription)
        }
        defer { files.discardImportStagingRoot(stagingRoot) }
        let stagedFiles = FileStore(root: stagingRoot)
        for backup in backups {
            var payload = backup.snapshot.projectPayload
            let project = Project(
                id: backup.projectId,
                title: backup.title.isEmpty ? Project.untitledTitle : backup.title,
                synopsis: backup.synopsis,
                updatedAt: Date(),
                revision: 0,
                coverImagePayload: backup.coverImageBase64.isEmpty
                    ? nil
                    : backup.coverImageBase64,
                bodyCharacterCount: payload.manuscript.count,
                bodyUTF16Length: payload.manuscript.utf16.count,
                branchRootId: backup.branchRootId,
                branchOrder: backup.branchOrder,
                trashedAt: backup.trashedAt > 0
                    ? Date(timeIntervalSince1970: TimeInterval(backup.trashedAt) / 1000)
                    : nil
            )
            // 锚点为 UTF-16 偏移量，若存档来自其他版本可能出现越界，此时直接丢弃。
            if let anchor = payload.continuationAnchor,
               anchor < 0 || anchor > payload.manuscript.utf16.count {
                payload.continuationAnchor = nil
            }
            // 原版存档未包含 iOS 端章节索引（章节为扫描正文生成的派生数据）。若不执行此项补充，
            // 导入后创作台章节栏与阅读页目录将显示为空，直至用户手动编辑正文。
            if payload.chapters.isEmpty, !payload.manuscript.isEmpty {
                payload.chapters = ChapterScanner.scan(payload.manuscript)
            }

            let translations = backup.translations.map { segment -> TranslationSegment in
                var copy = segment
                copy.owner = ownerID
                copy.project = project.id
                return copy
            }

            do {
                try stagedFiles.saveProject(project)
                try stagedFiles.savePayload(payload, projectID: project.id)
                // payload.json 里的正文仅作备用；正文实际由分页文件承载。
                // 覆盖导入时必须一并重写，否则旧 body.pages 会盖住新正文。
                try stagedFiles.saveBody(
                    payload.manuscript,
                    chapters: payload.chapters,
                    projectID: project.id
                )
                try stagedFiles.saveSource(backup.sourceText, projectID: project.id)
                try stagedFiles.saveTranslations(translations, projectID: project.id)
                if let narrative = backup.tramaNarrative {
                    try stagedFiles.narrative.saveWorkspace(
                        narrative,
                        previous: nil,
                        projectID: project.id
                    )
                }
                try beforeCommit?()
                // 仅在单本书稿全部文件写入成功后，才原子替换至正式目录。发生失败或取消时，
                // 暂存目录将被清理并保留原始书稿，避免出现数据不一致。
                try files.commitStagedProject(projectID: project.id, stagingRoot: stagingRoot)
            } catch {
                throw ArchiveError.writeFailed(error.localizedDescription)
            }
            restored.append(project)
        }
        return restored
    }

    /// 全量存档里的设置并进本机。
    ///
    /// - 本机身份（译文 `owner`）不换；
    /// - 供应方按存档是否包含 providers 决定，未包含时保留本机（Keychain 按 id 索引）；
    /// - 当前供应方在存档值无效时回落到本机选中项；
    /// - 宇宙条目按 id 合并，不删本机条目；
    /// - 外观偏好与存档未写出的字段保留本机值。
    ///
    /// `archivedKeys` 是存档 `settings` 对象里实际出现的键；传空集合时按「什么都没写」
    /// 处理，只覆盖供应方与宇宙条目。
    static func mergeSettings(
        _ imported: AppSettings,
        into local: AppSettings,
        archivedKeys: Set<String> = []
    ) -> AppSettings {
        var result = imported
        result.ownerID = local.ownerID
        if result.providers.isEmpty || (!archivedKeys.isEmpty && !archivedKeys.contains("providers")) {
            result.providers = local.providers
        }
        // 存档未包含 activeProviderID（如 Android 备份）时保留本地选中的供应方；
        // 禁止直接回退至 providers.first，避免切换至未配置 API Key 的供应方。
        if !result.providers.contains(where: { $0.id == result.activeProviderID }) {
            result.activeProviderID = result.providers.contains(where: { $0.id == local.activeProviderID })
                ? local.activeProviderID
                : (result.providers.first?.id ?? "")
        }
        result.universeEntries = mergedUniverseEntries(
            imported.universeEntries,
            with: local.universeEntries
        )
        result.theme = local.theme
        result.bodyFontSize = local.bodyFontSize
        result.limitAnimationFrameRate = local.limitAnimationFrameRate
        result.hapticsEnabled = local.hapticsEnabled

        // 未映射 / 缺键的字段：Android 备份没有对应键，解出来是出厂默认值。
        func keepLocal<Value>(
            _ keyPath: WritableKeyPath<AppSettings, Value>,
            unlessArchived names: String...
        ) {
            guard !names.contains(where: { archivedKeys.contains($0) }) else { return }
            result[keyPath: keyPath] = local[keyPath: keyPath]
        }

        // 语料库按「是否有条目」判断：Android 备份常带空节点，
        // 键存在不代表有数据，不能因此清空本机语料库。
        if !imported.corpusLibraries.contains(where: { !$0.entries.isEmpty }) {
            result.corpusLibraries = local.corpusLibraries
            result.corpusEnabled = local.corpusEnabled
        }

        keepLocal(\.streamByDefault, unlessArchived: "streamByDefault", "streamingResponses")
        keepLocal(\.enabledUniverseEntryIDs, unlessArchived: "enabledUniverseEntryIDs")
        keepLocal(\.defaultTemperature, unlessArchived: "defaultTemperature")
        keepLocal(\.defaultMaxTokens, unlessArchived: "defaultMaxTokens")
        keepLocal(\.contextWindowTokens, unlessArchived: "contextWindowTokens")
        keepLocal(\.inputBudgetTokens, unlessArchived: "inputBudgetTokens")
        keepLocal(\.reservedOutputTokens, unlessArchived: "reservedOutputTokens", "outputBudgetTokens")
        keepLocal(\.tokenUsageTotal, unlessArchived: "tokenUsageTotal")
        keepLocal(\.translationProviderID, unlessArchived: "translationProviderID")
        keepLocal(\.narrativeSyncProviderID, unlessArchived: "narrativeSyncProviderID")
        keepLocal(\.summaryModel, unlessArchived: "summaryModel")
        keepLocal(\.worldBuildInstruction, unlessArchived: "worldBuildInstruction")
        keepLocal(\.plotOutlineInstruction, unlessArchived: "plotOutlineInstruction")
        keepLocal(\.imitationInstruction, unlessArchived: "imitationInstruction")
        keepLocal(\.autoConversationSummary, unlessArchived: "autoConversationSummary")
        keepLocal(\.conversationSummaryThresholdPercent, unlessArchived: "conversationSummaryThresholdPercent")
        keepLocal(\.excludeAssistantChatHistory, unlessArchived: "excludeAssistantChatHistory")
        keepLocal(\.globalPreset, unlessArchived: "globalPreset")
        keepLocal(\.aiFlavorRules, unlessArchived: "aiFlavorRules")
        keepLocal(\.skills, unlessArchived: "skills")
        keepLocal(\.sleepTimeStateSync, unlessArchived: "sleepTimeStateSync")
        keepLocal(\.autoSceneContextPruning, unlessArchived: "autoSceneContextPruning")
        keepLocal(\.reasoningContextPolicy, unlessArchived: "reasoningContextPolicy")
        keepLocal(\.enableWriterReadOnlyTools, unlessArchived: "enableWriterReadOnlyTools")
        keepLocal(\.lightPaperTheme, unlessArchived: "lightPaperTheme")
        keepLocal(\.reinforceStyleAtTail, unlessArchived: "reinforceStyleAtTail")
        return result
    }

    /// 存档里带的宇宙条目按 id 并入本机设置，已有条目不覆盖。
    static func mergedUniverseEntries(
        _ imported: [UniverseEntry],
        with existing: [UniverseEntry]
    ) -> [UniverseEntry] {
        var result = existing
        var ids = Set(existing.map { $0.id })
        for entry in imported where ids.insert(entry.id).inserted {
            result.append(entry)
        }
        return result
    }

}
