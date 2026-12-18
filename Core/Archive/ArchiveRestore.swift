import Foundation

extension Archive {

    // MARK: - 语义校验

    static func validate(_ payload: ProjectArchivePayload) throws {
        guard payload.formatVersion == payloadVersion else {
            throw ArchiveError.projectVersionUnsupported
        }
        guard !payload.projects.isEmpty else {
            throw ArchiveError.emptyProjectArchive
        }
        try validateProjects(payload.projects, isFull: false)
    }

    static func validate(_ payload: FullBackupPayload) throws {
        guard payload.formatVersion == payloadVersion else {
            throw ArchiveError.payloadVersionUnsupported
        }
        try validateProjects(payload.projects, isFull: true)
    }

    private static func validateProjects(_ projects: [ProjectBackup], isFull: Bool) throws {
        var projectIDs = Set<String>()
        for backup in projects {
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

    private static func isSafeProjectID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= maxProjectIDLength else { return false }
        guard id != ".", id != ".." else { return false }
        guard !id.contains("/"), !id.contains("\\"), !id.contains("\0") else {
            return false
        }
        return !id.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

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

    /// 将校验过的书项目原子写入 `FileStore`（同 id 覆盖，其余项目不动）。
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
            var payload = backup.payload
            var project = backup.project
            if project.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                project.title = Project.untitledTitle
            }
            project.updatedAt = Date()
            project.bodyCharacterCount = payload.manuscript.count
            project.bodyUTF16Length = payload.manuscript.utf16.count

            if let anchor = payload.continuationAnchor,
               anchor < 0 || anchor > payload.manuscript.utf16.count {
                payload.continuationAnchor = nil
            }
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
                try stagedFiles.saveBody(
                    payload.manuscript,
                    chapters: payload.chapters,
                    projectID: project.id
                )
                try stagedFiles.saveSource(backup.sourceText, projectID: project.id)
                try stagedFiles.saveTranslations(translations, projectID: project.id)
                if let narrative = backup.narrative {
                    try stagedFiles.narrative.saveWorkspace(
                        narrative,
                        previous: nil,
                        projectID: project.id
                    )
                }
                try beforeCommit?()
                try files.commitStagedProject(projectID: project.id, stagingRoot: stagingRoot)
            } catch {
                throw ArchiveError.writeFailed(error.localizedDescription)
            }
            restored.append(project)
        }
        return restored
    }

    // MARK: - 设置合并

    /// 将全量存档中的设置合入本机：保留本机 `ownerID`、供应方密钥索引与外观偏好，
    /// 仅覆盖存档中明确出现的字段。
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

        func keepLocal<Value>(
            _ keyPath: WritableKeyPath<AppSettings, Value>,
            unlessArchived name: String
        ) {
            guard !archivedKeys.contains(name) else { return }
            result[keyPath: keyPath] = local[keyPath: keyPath]
        }

        if !imported.corpusLibraries.contains(where: { !$0.entries.isEmpty }) {
            result.corpusLibraries = local.corpusLibraries
            result.corpusEnabled = local.corpusEnabled
        }

        keepLocal(\.streamByDefault, unlessArchived: "streamByDefault")
        keepLocal(\.enabledUniverseEntryIDs, unlessArchived: "enabledUniverseEntryIDs")
        keepLocal(\.defaultTemperature, unlessArchived: "defaultTemperature")
        keepLocal(\.defaultMaxTokens, unlessArchived: "defaultMaxTokens")
        keepLocal(\.contextWindowTokens, unlessArchived: "contextWindowTokens")
        keepLocal(\.inputBudgetTokens, unlessArchived: "inputBudgetTokens")
        keepLocal(\.reservedOutputTokens, unlessArchived: "reservedOutputTokens")
        keepLocal(\.tokenUsageTotal, unlessArchived: "tokenUsageTotal")
        keepLocal(\.translationProviderID, unlessArchived: "translationProviderID")
        keepLocal(\.narrativeSyncProviderID, unlessArchived: "narrativeSyncProviderID")
        keepLocal(\.summaryModel, unlessArchived: "summaryModel")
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

    static func mergedUniverseEntries(
        _ imported: [UniverseEntry],
        with existing: [UniverseEntry]
    ) -> [UniverseEntry] {
        var result = existing
        var ids = Set(existing.map(\.id))
        for entry in imported where ids.insert(entry.id).inserted {
            result.append(entry)
        }
        return result
    }
}
