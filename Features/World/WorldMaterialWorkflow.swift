import Foundation

/// 文风提炼工作流：从全书正文抽样代表性节选与「情境+技法重心」写入语料库，并更新仿写模板与对白基线。
@MainActor
enum WorldMaterialWorkflow {

    /// 提炼文风：抽取全书代表性原著节选与「情境+技法重心」写入语料库做示范，
    /// 并提炼或融合更新仿写模板。
    static func distillStyleProfile(
        session: ProjectSession,
        store: AppStore,
        refreshTemplate: Bool = false
    ) async throws -> String {
        let manuscript = session.manuscript
        let trimmed = manuscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorldRunError(message: "当前正文为空，无法提炼文风。")
        }
        let context = try WorldRequestContext.make(store: store)

        let fingerprint = StyleDistiller.analyzeFingerprint(trimmed)
        let exemplars = StyleDistiller.selectExemplarPassages(from: trimmed)
        let existingTemplate = session.styleTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        var updatedTemplate = false

        if existingTemplate.isEmpty || refreshTemplate {
            let budget = (try? PromptBudget.make(
                settings: store.settings,
                model: context.provider.resolvedModel
            ))?.effectiveInputBudget ?? store.settings.inputBudgetTokens
            let messages = StyleDistiller.distillMessages(
                sampleText: trimmed,
                fingerprint: fingerprint,
                existingTemplate: refreshTemplate ? existingTemplate : "",
                inputBudget: budget
            )
            let distilled = try await context.completeOrThrow(
                messages,
                errorPrefix: "提炼文风失败"
            ).trimmingCharacters(in: .whitespacesAndNewlines)

            if !distilled.isEmpty {
                session.updateStyleTemplate(
                    distilled,
                    settingsCorpusLibraries: store.settings.corpusLibraries
                )
                updatedTemplate = true
            }
        }

        let summaryMessage: String
        if !exemplars.isEmpty {
            let promptMsgs = StyleDistiller.exemplarPromptsMessages(
                for: exemplars,
                fingerprint: fingerprint
            )
            let promptRaw = (try? await context.completeOrThrow(
                promptMsgs,
                errorPrefix: "生成节选示范指令失败"
            )) ?? ""
            let inferredPrompts = StyleDistiller.parseExemplarPrompts(promptRaw, count: exemplars.count)

            let libName = "本书节选 · \(session.project.title)"
            let entries = exemplars.enumerated().map { idx, text in
                let inferred = idx < inferredPrompts.count ? inferredPrompts[idx] : ""
                let title = inferred.isEmpty ? "原著节选 \(idx + 1)" : inferred
                return CorpusEntry(
                    source: "distill-\(idx + 1)",
                    title: title,
                    text: text,
                    category: "仿写样本"
                )
            }
            var libraries = store.settings.corpusLibraries
            if let existingIdx = libraries.firstIndex(where: {
                $0.projectID == session.project.id || $0.name == libName
            }) {
                libraries[existingIdx].name = libName
                libraries[existingIdx].entries = entries
                libraries[existingIdx].enabled = true
                libraries[existingIdx].projectID = session.project.id
            } else {
                libraries.append(CorpusLibrary(
                    name: libName,
                    entries: entries,
                    enabled: true,
                    projectID: session.project.id
                ))
            }
            store.settings.corpusLibraries = libraries
            store.settings.corpusEnabled = true
            store.saveSettings()
            if updatedTemplate {
                summaryMessage = existingTemplate.isEmpty
                    ? "已提炼仿写模板，并写入 \(exemplars.count) 段示例片段"
                    : "已更新仿写模板与 \(exemplars.count) 段示例片段"
            } else {
                summaryMessage = "已更新 \(exemplars.count) 段示例片段（已有仿写模板保持不变）"
            }
        } else {
            summaryMessage = updatedTemplate
                ? "已提炼仿写模板（当前正文不足以抽取示例片段）"
                : "已有仿写模板保持不变（当前正文不足以抽取示例片段）"
        }

        session.syncCorpusLibrariesIntoNarrativeState(store.settings.corpusLibraries)
        if trimmed.count >= 400, var workspace = session.narrativeState {
            workspace.preservedStyle.baselineDialogueRatio = fingerprint.dialogueRatio
            session.noteNarrativeStateUpdated(workspace)
        }
        return summaryMessage
    }
}
