import Foundation

/// 语料收集、翻译与长期写作规则归纳。
extension PromptComposer {

    // MARK: - 语料收集

    static func corpusMessages(
        rules: String,
        fragments: [String],
        categories: [String] = []
    ) -> [LLMMessage] {
        [
            .system(PromptLibrary.corpusSystem),
            .user(PromptLibrary.corpusRequestBody(
                rules: rules.isEmpty ? nil : rules,
                categories: categories,
                fragments: fragments
            )),
        ]
    }

    // MARK: - 翻译

    static func translationMessages(_ segment: String) -> [LLMMessage] {
        [.system(PromptLibrary.translationSystem), .user(segment)]
    }

    // MARK: - 长期写作规则归纳

    static func longTermRulesMessages(existingLog: String, recentUserMessages: [String]) -> [LLMMessage] {
        [
            .system(PromptLibrary.conversationRulesSystem),
            .user(PromptLibrary.longTermRulesUserMessage(
                priorSummary: existingLog,
                turns: recentUserMessages
            )),
        ]
    }
}
