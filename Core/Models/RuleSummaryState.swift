import Foundation

/// 长期写作规则摘要的历史修订记录。
struct SummaryRevision: Codable, Hashable {
    var content: String
    var sourceMessageKeys: [String]
    var sourceHash: String
    var enabled: Bool
    var updatedAt: Int64
    var rulesVersion: Int

    init(
        content: String,
        sourceMessageKeys: [String],
        sourceHash: String,
        enabled: Bool,
        updatedAt: Int64,
        rulesVersion: Int
    ) {
        self.content = content
        self.sourceMessageKeys = sourceMessageKeys
        self.sourceHash = sourceHash
        self.enabled = enabled
        self.updatedAt = updatedAt
        self.rulesVersion = rulesVersion
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        content = (try? c.decode(String.self, forKey: .content)) ?? ""
        sourceMessageKeys = (try? c.decode([String].self, forKey: .sourceMessageKeys)) ?? []
        sourceHash = (try? c.decode(String.self, forKey: .sourceHash)) ?? ""
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        updatedAt = (try? c.decode(Int64.self, forKey: .updatedAt)) ?? 0
        rulesVersion = (try? c.decode(Int.self, forKey: .rulesVersion)) ?? 1
    }
}

/// 项目级长期写作规则归纳状态，记录已归纳消息与历史修订版本以支持回滚。
struct RuleSummaryState: Codable, Hashable {
    var rulesText: String
    var summarizedMessageIDs: [String]
    var sourceHash: String
    var sourceMessageKeys: [String]
    var enabled: Bool
    var updatedAt: Int64
    var rulesVersion: Int
    var previousRevisions: [SummaryRevision]

    init(
        rulesText: String = "",
        summarizedMessageIDs: [String] = [],
        sourceHash: String = "",
        sourceMessageKeys: [String] = [],
        enabled: Bool = true,
        updatedAt: Int64 = 0,
        rulesVersion: Int = 1,
        previousRevisions: [SummaryRevision] = []
    ) {
        self.rulesText = rulesText
        self.summarizedMessageIDs = summarizedMessageIDs
        self.sourceHash = sourceHash
        self.sourceMessageKeys = sourceMessageKeys
        self.enabled = enabled
        self.updatedAt = updatedAt
        self.rulesVersion = rulesVersion
        self.previousRevisions = previousRevisions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rulesText = (try? c.decode(String.self, forKey: .rulesText)) ?? ""
        summarizedMessageIDs = (try? c.decode([String].self, forKey: .summarizedMessageIDs)) ?? []
        sourceHash = (try? c.decode(String.self, forKey: .sourceHash)) ?? ""
        sourceMessageKeys = (try? c.decode([String].self, forKey: .sourceMessageKeys)) ?? []
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        updatedAt = (try? c.decode(Int64.self, forKey: .updatedAt)) ?? 0
        rulesVersion = (try? c.decode(Int.self, forKey: .rulesVersion)) ?? 1
        previousRevisions = (try? c.decode([SummaryRevision].self, forKey: .previousRevisions)) ?? []
    }

    /// 写入新版长期规则摘要，保留至多 10 条历史修订并更新已归纳消息键与哈希。
    @discardableResult
    mutating func applySummaryUpdate(
        content: String,
        newKeys: [String],
        now: Int64
    ) -> Bool {
        guard content != rulesText else { return false }

        if !rulesText.isEmpty {
            previousRevisions.append(
                SummaryRevision(
                    content: rulesText,
                    sourceMessageKeys: sourceMessageKeys,
                    sourceHash: sourceHash,
                    enabled: enabled,
                    updatedAt: updatedAt,
                    rulesVersion: rulesVersion
                )
            )
            previousRevisions = Array(previousRevisions.suffix(10))
        }

        var keys = sourceMessageKeys.filter { $0.hasPrefix("user:") }
        for key in newKeys where !keys.contains(key) {
            keys.append(key)
        }
        sourceMessageKeys = keys
        sourceHash = SummaryKey.sourceHash(keys: keys)
        enabled = true
        updatedAt = now
        rulesVersion = 1
        rulesText = content

        var ids = summarizedMessageIDs
        for id in keys.compactMap(SummaryKey.messageID(from:)) where !ids.contains(id) {
            ids.append(id)
        }
        summarizedMessageIDs = ids
        return true
    }

    /// 单向恢复上一版摘要记录。
    @discardableResult
    mutating func restorePreviousSummary(now: Int64) -> Bool {
        guard let revision = previousRevisions.popLast() else { return false }
        rulesText = revision.content
        sourceMessageKeys = revision.sourceMessageKeys
        sourceHash = revision.sourceHash
        enabled = revision.enabled
        updatedAt = now
        rulesVersion = revision.rulesVersion
        summarizedMessageIDs = revision.sourceMessageKeys.compactMap {
            SummaryKey.messageID(from: $0)
        }
        return true
    }
}
