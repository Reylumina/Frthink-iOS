import Foundation
import NaturalLanguage

/// 实体解析、短序号映射、泛称过滤、句级追加与候选去重的纯本地确定性辅助工具。
enum EntityResolver {

    /// 高频无归属称谓与泛称词表：单独出现时不建独立档案，也不写入实体别名以防跨角色串线。
    static let genericRoleTerms: Set<String> = [
        // 古风/武侠/宫廷称谓
        "师父", "师傅", "师兄", "师姐", "师弟", "师妹", "师叔", "师伯", "师尊", "掌门",
        "长老", "宗主", "堂主", "护法", "弟子", "掌柜", "掌事", "伙计", "账房", "小二",
        "店小二", "侍卫", "守卫", "护卫", "暗卫", "统领", "副将", "将军", "士兵", "校尉",
        "刺客", "杀手", "盗贼", "贼人", "黑衣人", "蒙面人", "白衣人", "青衣人", "道士",
        "和尚", "尼姑", "书生", "秀才", "大夫", "郎中", "船夫", "车夫", "丫鬟", "奴婢",
        "太监", "公公", "嬷嬷", "管事", "陛下", "殿下", "大人", "老爷", "夫人", "小姐",
        "公子", "姑娘", "少爷", "老者", "老人", "少年", "少女", "男子", "女子", "青年",
        "妇人", "路人", "旁人",
        // 亲属称谓
        "父亲", "母亲", "父皇", "母后", "爸爸", "妈妈", "爹", "娘", "爷爷", "奶奶",
        "外公", "外婆", "叔叔", "阿姨", "姑姑", "舅舅", "伯父", "伯母", "哥哥", "姐姐",
        "弟弟", "妹妹", "大哥", "大姐", "二哥", "二姐", "三哥", "三弟", "小妹", "表哥",
        "表姐", "表弟", "表妹", "堂哥", "堂姐", "堂弟", "堂妹", "丈夫", "妻子", "老公",
        "老婆", "儿子", "女儿", "孙子", "孙女",
        // 现代职场与社会身份
        "老师", "教授", "校长", "班主任", "同学", "同桌", "学长", "学姐", "学弟", "学妹",
        "医生", "护士", "院长", "警官", "警察", "队长", "局长", "科长", "主任", "经理",
        "主管", "秘书", "助理", "司机", "保安", "服务员", "老板", "老板娘", "房东", "律师",
        "法官", "记者", "教练", "船长", "机长",
        // 泛指人群与描述称呼
        "神秘人", "陌生人", "男人", "女人", "男孩", "女孩", "小孩", "孩子", "中年人",
        "中年男子", "中年女子", "年轻男子", "年轻女子", "众人", "大家", "所有人", "来人",
    ]

    /// 描述性修饰前缀 + 通用身份后缀组合（如「白衣少年」「年轻警官」「灰衣老者」）。
    private static let genericDescriptiveSuffixes: [String] = [
        "男子", "女子", "男人", "女人", "少年", "少女", "老者", "老人", "老头", "大叔",
        "大妈", "妇人", "青年", "黑衣人", "蒙面人", "侍卫", "护卫", "守卫", "士兵",
        "路人", "刺客", "杀手", "警官", "警察", "医生", "护士", "老师", "服务员", "保安",
        "司机", "老板", "掌柜", "小二", "伙计", "弟子", "长老", "丫鬟", "太监", "和尚", "道士",
    ]

    private static let genericDescriptivePrefixes: [String] = [
        "黑衣", "白衣", "青衣", "红衣", "灰衣", "蓝衣", "紫衣", "锦衣", "布衣", "蒙面",
        "年轻", "中年", "年迈", "老迈", "陌生", "神秘", "高大", "瘦削", "矮胖", "持剑",
        "佩刀", "带刀", "领头", "为首", "守门", "巡逻", "值守", "对面", "身旁", "角落",
        "穿黑衣的", "穿白衣的", "戴面具的", "蒙着面的",
    ]

    private static let pronounTerms: Set<String> = [
        "他", "她", "它", "我", "你", "您", "他们", "她们", "它们", "我们", "你们", "众人",
        "这人", "那人", "此人", "对方", "来者",
    ]

    private static let singleCharTitleTerms: Set<String> = [
        "哥", "姐", "弟", "妹", "叔", "姨", "伯", "爷", "奶", "爹", "娘", "总", "老", "小",
    ]

    private static let comparisonPunctuation: Set<Character> = [
        "；", ";", "，", ",", "。", "！", "!", "？", "?", "、",
        "\n", "\r", "\t", " ", "#", "-", "*",
        "“", "”", "\"", "‘", "’", "（", "(", "）", ")", "【", "[", "】", "]",
        "：", ":", "—", "…",
    ]

    private static let sentenceTerminators: Set<Character> = [
        "。", "！", "？", "!", "?", "；", ";",
    ]

    private static let trailingClosers: Set<Character> = [
        "”", "」", "』", "’", "）", ")", "\"", "'", "】", "]",
    ]

    /// 名称归一化：去首尾与内部全部空白、统一小写并折叠常见全半角符号。
    static func normalizeName(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text.lowercased() {
            if ch.isWhitespace || ch == "\u{3000}" { continue }
            switch ch {
            case "（": out.append("(")
            case "）": out.append(")")
            case "－", "—", "–": out.append("-")
            default: out.append(ch)
            }
        }
        return out
    }

    static func isGenericRoleTerm(_ text: String) -> Bool {
        let key = normalizeName(text)
        guard !key.isEmpty else { return true }
        if genericRoleTerms.contains(key) || pronounTerms.contains(key) || singleCharTitleTerms.contains(key) {
            return true
        }
        if key.count <= 8 {
            for prefix in genericDescriptivePrefixes where key.hasPrefix(prefix) {
                let tail = String(key.dropFirst(prefix.count))
                if genericDescriptiveSuffixes.contains(tail) || genericRoleTerms.contains(tail) {
                    return true
                }
            }
        }
        return false
    }

    /// 从模型输出的引用字段中规范提取请求级短编号（支持 `"E1"`、`"[E1]"`、`"E1（林清羽）"`、`"EV2"` 等）。
    static func parseShortIDToken(_ raw: String, prefix: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let stripped = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]【】()（）\"' "))
        let upper = stripped.uppercased()
        let upperPrefix = prefix.uppercased()
        guard upper.hasPrefix(upperPrefix) else { return nil }
        let afterPrefix = upper.dropFirst(upperPrefix.count)
        let digits = afterPrefix.prefix(while: \.isNumber)
        guard !digits.isEmpty else { return nil }
        let remainder = afterPrefix.dropFirst(digits.count)
        if let next = remainder.first {
            let allowedSeparators: Set<Character> = [" ", "\t", "(", "（", ":", "：", "|", "｜", "-", "—", "]", "】", ")", "）"]
            guard allowedSeparators.contains(next) else { return nil }
        }
        // 去掉前导零（如 E01 -> E1）以便命中短编号表。
        guard let num = Int(digits), num > 0 else { return nil }
        return "\(upperPrefix)\(num)"
    }

    /// 校验抽取项的 `name` 是否与已有实体兼容，防止模型把短编号 `E1` 标错给另一个人物导致别名污染。
    static func isNameCompatible(_ incomingName: String, with existing: EntityPage) -> Bool {
        let incomingKey = normalizeName(incomingName)
        guard !incomingKey.isEmpty else { return true }
        if isGenericRoleTerm(incomingName) {
            return true
        }
        let existingNameKey = normalizeName(existing.name)
        if incomingKey == existingNameKey {
            return true
        }
        for alias in existing.aliases where !isGenericRoleTerm(alias) {
            if normalizeName(alias) == incomingKey {
                return true
            }
        }
        return false
    }

    /// 按分类独立配额挑选已知实体注入提示词，防止人物被地点/物件/世界观挤出视野。
    static func prioritizeEntitiesByKindQuota(
        _ pages: [EntityPage],
        in scanText: String,
        targetKind: EntityKind? = nil,
        quotas: [EntityKind: Int] = NarrativeConfig.EntityPromptQuota.byKind
    ) -> [EntityPage] {
        guard !pages.isEmpty else { return [] }
        let orderedKinds: [EntityKind]
        if let targetKind {
            orderedKinds = [targetKind]
        } else {
            orderedKinds = [.character, .location, .artifact, .lore]
        }

        var selected: [EntityPage] = []
        for kind in orderedKinds {
            let cap = targetKind != nil
                ? max(quotas[kind] ?? NarrativeConfig.EntityPromptQuota.focusedKindMinimum, NarrativeConfig.EntityPromptQuota.focusedKindMinimum)
                : (quotas[kind] ?? 10)
            guard cap > 0 else { continue }
            let bucket = pages
                .filter { $0.kind == kind }
                .sorted { lhs, rhs in
                    let lhsMentioned = isEntityMentioned(lhs, in: scanText)
                    let rhsMentioned = isEntityMentioned(rhs, in: scanText)
                    if lhsMentioned != rhsMentioned { return lhsMentioned && !rhsMentioned }
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.id < rhs.id
                }
                .prefix(cap)
            selected.append(contentsOf: bucket)
        }
        return selected
    }

    static func isEntityMentioned(_ page: EntityPage, in scanText: String) -> Bool {
        guard !scanText.isEmpty else { return false }
        let name = page.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, scanText.localizedCaseInsensitiveContains(name) {
            return true
        }
        return page.aliases.contains { alias in
            let clean = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.count >= 2
                && !isGenericRoleTerm(clean)
                && scanText.localizedCaseInsensitiveContains(clean)
        }
    }

    /// 过滤空串、主名本身与无归属泛称，并按归一化键保序去重。
    static func sanitizedAliases(_ aliases: [String], canonicalName: String) -> [String] {
        let canonicalKey = normalizeName(canonicalName)
        var seen: Set<String> = canonicalKey.isEmpty ? [] : [canonicalKey]
        var result: [String] = []
        for raw in aliases {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = normalizeName(trimmed)
            guard !key.isEmpty,
                  !isGenericRoleTerm(trimmed),
                  seen.insert(key).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    static func deduplicatedNonEmptyStrings(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in items {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            out.append(trimmed)
        }
        return out
    }

    // MARK: - 句级去重追加

    /// 旧内容只读：新内容按换行与句末标点切句，剔除旧文本已包含的句子后追加，防止覆盖历史设定与因果。
    static func appendUniqueSentences(
        _ existing: String,
        _ incoming: String,
        separator: String = "\n"
    ) -> String {
        let oldText = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        let newText = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newText.isEmpty else { return existing }
        guard !oldText.isEmpty else { return newText }

        let oldKey = comparisonKey(oldText)
        var seen = Set<String>()
        var additions: [String] = []
        for piece in splitSentences(newText) {
            let key = comparisonKey(piece)
            guard !key.isEmpty, !oldKey.contains(key), seen.insert(key).inserted else { continue }
            additions.append(piece)
        }
        guard !additions.isEmpty else { return existing }
        let block = separator.isEmpty ? joinParagraph(additions) : additions.joined(separator: separator)
        return oldText + "\n" + block
    }

    private static func comparisonKey(_ text: String) -> String {
        text.lowercased().filter {
            !$0.isWhitespace && !comparisonPunctuation.contains($0)
        }
    }

    /// 使用系统 `NLTokenizer(unit: .sentence)` 断句（保留换行分段优先），避免小数点、省略号或引号嵌套误切。
    static func splitSentences(_ text: String) -> [String] {
        let paragraphs = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return [] }

        var sentences: [String] = []
        for para in paragraphs {
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = para
            var paraSentences: [String] = []
            tokenizer.enumerateTokens(in: para.startIndex..<para.endIndex) { range, _ in
                let piece = String(para[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !piece.isEmpty else { return true }
                if !paraSentences.isEmpty, piece.allSatisfy({ trailingClosers.contains($0) }) {
                    paraSentences[paraSentences.count - 1] += piece
                } else {
                    paraSentences.append(piece)
                }
                return true
            }
            if paraSentences.isEmpty {
                sentences.append(para)
            } else {
                sentences.append(contentsOf: paraSentences)
            }
        }
        return sentences
    }

    private static func joinParagraph(_ sentences: [String]) -> String {
        var out = ""
        for sentence in sentences {
            if !out.isEmpty, let last = out.last,
               !sentenceTerminators.contains(last), !trailingClosers.contains(last) {
                out.append("。")
            }
            out.append(sentence)
        }
        return out
    }

    /// 按完整句子顺序裁剪长度，避免抽取或展示时跳掉中间句造成断章取义。
    static func trimToSentenceBoundary(_ text: String, maxLength: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength, maxLength > 0 else { return trimmed }
        let sentences = splitSentences(trimmed)
        guard !sentences.isEmpty else { return String(trimmed.prefix(maxLength)) }

        var kept: [String] = []
        var used = 0
        for sentence in sentences {
            let cost = kept.isEmpty ? sentence.count : (sentence.count + 1)
            if used + cost > maxLength {
                break
            }
            kept.append(sentence)
            used += cost
        }
        if !kept.isEmpty {
            return joinParagraph(kept)
        }
        let first = sentences[0]
        let slice = String(first.prefix(maxLength))
        let softBreaks: Set<Character> = ["，", ",", "；", ";", "、", "：", ":"]
        if let breakIdx = slice.lastIndex(where: { softBreaks.contains($0) }),
           slice.distance(from: slice.startIndex, to: breakIdx) >= maxLength / 2 {
            return String(slice[..<breakIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return slice
    }

    /// 清除字段自身重复句，并剔除已在对照字段中完整出现的句子（防止身份、性格、声线互抄）。
    static func deduplicateCrossFieldText(
        primary: String,
        referenceTexts: [String]
    ) -> String {
        let cleanPrimary = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrimary.isEmpty else { return "" }
        let refKeys = referenceTexts
            .map { comparisonKey($0) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var kept: [String] = []
        for sentence in splitSentences(cleanPrimary) {
            let key = comparisonKey(sentence)
            guard !key.isEmpty else { continue }
            let coveredByRef = refKeys.contains { $0.contains(key) }
            guard !coveredByRef, seen.insert(key).inserted else { continue }
            kept.append(sentence)
        }
        guard !kept.isEmpty else { return "" }
        return joinParagraph(kept)
    }

    /// 判断实体档案是否存在句内重复或跨字段（identity / summary / voiceProfile）重复句。
    static func hasDuplicateSentencesAcrossFields(in page: EntityPage) -> Bool {
        var seen = Set<String>()
        let fields = [page.identity, page.summary, page.voiceProfile]
        for field in fields {
            for sentence in splitSentences(field) {
                let key = comparisonKey(sentence)
                guard !key.isEmpty else { continue }
                if !seen.insert(key).inserted {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - 请求级 Short-ID 映射

    struct ExtractionIDMapping: Hashable {
        var entityShortToReal: [String: String]
        var entityRealToShort: [String: String]
        var eventShortToReal: [String: String]
        var eventRealToShort: [String: String]
        var threadShortToReal: [String: String]
        var threadRealToShort: [String: String]
        var factShortToReal: [String: String] = [:]
        var factRealToShort: [String: String] = [:]
        var beliefShortToReal: [String: String] = [:]
        var beliefRealToShort: [String: String] = [:]

        var isEmpty: Bool {
            entityShortToReal.isEmpty
                && eventShortToReal.isEmpty
                && threadShortToReal.isEmpty
                && factShortToReal.isEmpty
                && beliefShortToReal.isEmpty
        }

        static func build(
            entities: [EntityPage],
            events: [EpisodicEvent] = [],
            threads: [ProspectiveThread] = [],
            facts: [WorldFactEvent] = [],
            beliefs: [EpistemicBelief] = []
        ) -> ExtractionIDMapping {
            var eShortToReal: [String: String] = [:]
            var eRealToShort: [String: String] = [:]
            for (idx, entity) in entities.enumerated() where !entity.id.isEmpty {
                let short = "E\(idx + 1)"
                eShortToReal[short] = entity.id
                eRealToShort[entity.id] = short
            }

            var evShortToReal: [String: String] = [:]
            var evRealToShort: [String: String] = [:]
            for (idx, event) in events.enumerated() where !event.id.isEmpty {
                let short = "EV\(idx + 1)"
                evShortToReal[short] = event.id
                evRealToShort[event.id] = short
            }

            var tShortToReal: [String: String] = [:]
            var tRealToShort: [String: String] = [:]
            for (idx, thread) in threads.enumerated() where !thread.id.isEmpty {
                let short = "T\(idx + 1)"
                tShortToReal[short] = thread.id
                tRealToShort[thread.id] = short
            }

            var fShortToReal: [String: String] = [:]
            var fRealToShort: [String: String] = [:]
            for (idx, fact) in facts.enumerated() where !fact.id.isEmpty {
                let short = "F\(idx + 1)"
                fShortToReal[short] = fact.id
                fRealToShort[fact.id] = short
            }

            var bShortToReal: [String: String] = [:]
            var bRealToShort: [String: String] = [:]
            for (idx, belief) in beliefs.enumerated() where !belief.id.isEmpty {
                let short = "B\(idx + 1)"
                bShortToReal[short] = belief.id
                bRealToShort[belief.id] = short
            }

            return ExtractionIDMapping(
                entityShortToReal: eShortToReal,
                entityRealToShort: eRealToShort,
                eventShortToReal: evShortToReal,
                eventRealToShort: evRealToShort,
                threadShortToReal: tShortToReal,
                threadRealToShort: tRealToShort,
                factShortToReal: fShortToReal,
                factRealToShort: fRealToShort,
                beliefShortToReal: bShortToReal,
                beliefRealToShort: bRealToShort
            )
        }
    }

    // MARK: - 歧义感知实体查找表

    enum EntityLookupResult: Equatable {
        case matched(EntityPage)
        case ambiguous([EntityPage])
        case notFound
    }

    struct EntityLookupIndex {
        private(set) var byID: [String: EntityPage] = [:]
        private var byNormalizedName: [EntityKind: [String: [EntityPage]]] = [:]
        private var byNormalizedAlias: [EntityKind: [String: [EntityPage]]] = [:]
        private var globalByNormalizedName: [String: [EntityPage]] = [:]
        private var globalByNormalizedAlias: [String: [EntityPage]] = [:]

        init(pages: [EntityPage]) {
            for page in pages {
                register(page)
            }
        }

        mutating func register(_ page: EntityPage) {
            guard !page.id.isEmpty else { return }
            if let old = byID[page.id] {
                removeFromBuckets(old)
            }
            byID[page.id] = page

            let nameKey = EntityResolver.normalizeName(page.name)
            if !nameKey.isEmpty {
                Self.appendUnique(page, into: &byNormalizedName[page.kind, default: [:]][nameKey, default: []])
                Self.appendUnique(page, into: &globalByNormalizedName[nameKey, default: []])
            }
            for alias in page.aliases {
                let aliasKey = EntityResolver.normalizeName(alias)
                guard !aliasKey.isEmpty,
                      aliasKey != nameKey,
                      !EntityResolver.isGenericRoleTerm(alias) else { continue }
                Self.appendUnique(page, into: &byNormalizedAlias[page.kind, default: [:]][aliasKey, default: []])
                Self.appendUnique(page, into: &globalByNormalizedAlias[aliasKey, default: []])
            }
        }

        func resolve(
            rawID: String? = nil,
            name: String? = nil,
            aliases: [String] = [],
            expectedKind: EntityKind? = nil,
            mapping: ExtractionIDMapping? = nil,
            newEntityRefs: [String: EntityPage] = [:]
        ) -> EntityLookupResult {
            let cleanID = (rawID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanName = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if !cleanID.isEmpty {
                // 1. 请求级短编号（如 E1 / [E1] / E1（林清羽））：必须交叉校验类型与姓名兼容性。
                if let shortToken = EntityResolver.parseShortIDToken(cleanID, prefix: "E"),
                   let realID = mapping?.entityShortToReal[shortToken],
                   let mapped = byID[realID] {
                    let kindOK = expectedKind == nil || mapped.kind == expectedKind
                    let nameOK = cleanName.isEmpty || EntityResolver.isNameCompatible(cleanName, with: mapped)
                    if kindOK && nameOK {
                        return .matched(mapped)
                    }
                    // 类型或真名明显冲突：判定为模型标错短编号，拒绝误绑并回退到按 name 精确查找。
                }

                // 2. 本轮新建实体引用（如 NEW:林清寒）
                if cleanID.lowercased().hasPrefix("new:") {
                    let refName = String(cleanID.dropFirst(4))
                    let refKey = EntityResolver.normalizeName(refName)
                    if !refKey.isEmpty, let created = newEntityRefs[refKey] {
                        if expectedKind == nil || created.kind == expectedKind {
                            return .matched(created)
                        }
                    }
                }

                // 3. 精确持久化 ID：同样校验类型与姓名兼容性。
                if let exactByID = byID[cleanID] {
                    let kindOK = expectedKind == nil || exactByID.kind == expectedKind
                    let nameOK = cleanName.isEmpty || EntityResolver.isNameCompatible(cleanName, with: exactByID)
                    if kindOK && nameOK {
                        return .matched(exactByID)
                    }
                }
            }

            let effectiveName = cleanName.isEmpty ? cleanID : cleanName
            let nameKey = EntityResolver.normalizeName(effectiveName)

            if !nameKey.isEmpty, let created = newEntityRefs[nameKey] {
                if expectedKind == nil || created.kind == expectedKind {
                    return .matched(created)
                }
            }

            if let expectedKind {
                return resolveWithExpectedKind(
                    expectedKind: expectedKind,
                    effectiveName: effectiveName,
                    nameKey: nameKey
                )
            }

            if !nameKey.isEmpty {
                if let nameHits = globalByNormalizedName[nameKey], !nameHits.isEmpty {
                    return uniqueOrAmbiguous(nameHits)
                }
                if !EntityResolver.isGenericRoleTerm(effectiveName),
                   let aliasHits = globalByNormalizedAlias[nameKey],
                   !aliasHits.isEmpty {
                    return uniqueOrAmbiguous(aliasHits)
                }
            }

            _ = aliases
            return .notFound
        }

        private func resolveWithExpectedKind(
            expectedKind: EntityKind,
            effectiveName: String,
            nameKey: String
        ) -> EntityLookupResult {
            guard !nameKey.isEmpty else { return .notFound }
            if let nameHits = byNormalizedName[expectedKind]?[nameKey], !nameHits.isEmpty {
                return uniqueOrAmbiguous(nameHits)
            }
            if !EntityResolver.isGenericRoleTerm(effectiveName),
               let aliasHits = byNormalizedAlias[expectedKind]?[nameKey],
               !aliasHits.isEmpty {
                return uniqueOrAmbiguous(aliasHits)
            }
            // 不再使用 incoming aliases 反查已有实体，避免共享称谓把不同人物强行合并。
            return .notFound
        }

        private func uniqueOrAmbiguous(_ hits: [EntityPage]) -> EntityLookupResult {
            var unique: [EntityPage] = []
            var seen = Set<String>()
            for item in hits where seen.insert(item.id).inserted {
                unique.append(item)
            }
            if unique.count == 1, let first = unique.first {
                return .matched(first)
            }
            if unique.count > 1 {
                return .ambiguous(unique)
            }
            return .notFound
        }

        private static func appendUnique(_ page: EntityPage, into bucket: inout [EntityPage]) {
            if let existingIndex = bucket.firstIndex(where: { $0.id == page.id }) {
                bucket[existingIndex] = page
            } else {
                bucket.append(page)
            }
        }

        private mutating func removeFromBuckets(_ page: EntityPage) {
            let nameKey = EntityResolver.normalizeName(page.name)
            if !nameKey.isEmpty {
                byNormalizedName[page.kind]?[nameKey]?.removeAll { $0.id == page.id }
                globalByNormalizedName[nameKey]?.removeAll { $0.id == page.id }
            }
            for alias in page.aliases {
                let aliasKey = EntityResolver.normalizeName(alias)
                guard !aliasKey.isEmpty else { continue }
                byNormalizedAlias[page.kind]?[aliasKey]?.removeAll { $0.id == page.id }
                globalByNormalizedAlias[aliasKey]?.removeAll { $0.id == page.id }
            }
        }
    }

    // MARK: - 按分类隔离的候选实体去重与合并

    struct EntityDedupeSuggestion: Equatable {
        var sourceID: String
        var targetID: String
        var canonicalName: String
        var extraAliases: [String]
    }

    static func buildDedupeMessages(
        kind: EntityKind,
        candidates: [EntityPage],
        existing: [EntityPage]
    ) -> (messages: [LLMMessage], candidateIDs: [String], existingIDs: [String])? {
        let sameKindCandidates = candidates.filter { $0.kind == kind && !$0.id.isEmpty }
        let sameKindExisting = existing.filter { $0.kind == kind && !$0.id.isEmpty }
        guard sameKindCandidates.count >= 2 || (!sameKindCandidates.isEmpty && !sameKindExisting.isEmpty) else {
            return nil
        }

        let rankedExisting = prioritizeExistingForDedupe(
            sameKindExisting,
            against: sameKindCandidates,
            limit: 40
        )

        let candidateIDs = sameKindCandidates.map(\.id)
        let existingIDs = rankedExisting.map(\.id)

        let systemPrompt = """
        【任务】
        核对同分类下的「本轮新增候选」之间，以及候选与「已有档案」之间是否指代同一对象或同一人物。

        【输出格式】
        仅返回严格 JSON 对象（不输出解释文字或额外键名）：
        {"resolutions":[{"id":0,"duplicate_candidate_id":-1,"merge_with_new_id":-1,"canonical_name":"","aliases":[]}]}

        【硬性约束】
        1. 每个候选 `id`（0 至 \(sameKindCandidates.count - 1)）最多出现一次。
        2. 仅当确认为同一实体（本名与别称、简称、头衔变体且身份描述兼容）时才合并；名称相似但实为不同个体或存在不确定性时，必须保持 `duplicate_candidate_id: -1` 且 `merge_with_new_id: -1`。
        3. 若命中「已有档案」，将对应 `candidate_id` 填入 `duplicate_candidate_id` 并保持 `merge_with_new_id: -1`，不要修改已有档案名称。
        4. 若未命中「已有档案」，但与更小序号的本轮候选为同一实体，保持 `duplicate_candidate_id: -1` 并将该更小序号 `id` 填入 `merge_with_new_id`。
        5. 严禁把无归属泛称或称谓（如师父、黑衣人、掌柜、哥哥、医生、警官）作为合并依据。
        """

        var userLines: [String] = ["【实体分类】\(kind.displayName)（\(kind.rawValue)）", "【本轮新增候选】"]
        for (idx, page) in sameKindCandidates.enumerated() {
            userLines.append("- id=\(idx) | \(formatPageLine(page))")
        }
        if !rankedExisting.isEmpty {
            userLines.append("【已有档案（只读参考）】")
            for (idx, page) in rankedExisting.enumerated() {
                userLines.append("- candidate_id=\(idx) | \(formatPageLine(page))")
            }
        } else {
            userLines.append("【已有档案（只读参考）】无")
        }

        return (
            messages: [.system(systemPrompt), .user(userLines.joined(separator: "\n"))],
            candidateIDs: candidateIDs,
            existingIDs: existingIDs
        )
    }

    static func parseDedupeResponse(
        from raw: String,
        candidateIDs: [String],
        existingIDs: [String]
    ) -> [EntityDedupeSuggestion]? {
        guard !candidateIDs.isEmpty,
              let dto = try? ExtractionSchema.decode(ExtractionSchema.DedupeResponseDTO.self, from: raw),
              let list = dto.resolutions else {
            return nil
        }

        var rawByIndex: [Int: (dupExisting: Int, mergeNew: Int, canonical: String, aliases: [String])] = [:]
        for item in list {
            guard let id = item.id,
                  candidateIDs.indices.contains(id),
                  rawByIndex[id] == nil else {
                continue
            }
            let dupExisting = item.duplicateCandidateID
            let mergeNew = item.mergeWithNewID
            // 单条索引越界时跳过该项，不再因局部格式瑕疵整批丢弃有效去重结果。
            if dupExisting >= 0, !existingIDs.indices.contains(dupExisting) {
                continue
            }
            if mergeNew >= 0, (!candidateIDs.indices.contains(mergeNew) || mergeNew == id) {
                continue
            }
            rawByIndex[id] = (dupExisting, mergeNew, item.canonicalName, item.aliases)
        }

        guard !rawByIndex.isEmpty else {
            return nil
        }

        var suggestions: [EntityDedupeSuggestion] = []
        for idx in candidateIDs.indices {
            guard let entry = rawByIndex[idx] else { continue }
            if entry.dupExisting >= 0 {
                let targetID = existingIDs[entry.dupExisting]
                let sourceID = candidateIDs[idx]
                if sourceID != targetID {
                    suggestions.append(
                        EntityDedupeSuggestion(
                            sourceID: sourceID,
                            targetID: targetID,
                            canonicalName: "",
                            extraAliases: entry.aliases
                        )
                    )
                }
                continue
            }

            if entry.mergeNew >= 0 {
                // 沿着候选内部合并链向上追溯最终目标（支持多跳或指向已并入已有档案的候选），防止环路。
                var cursor = entry.mergeNew
                var visited: Set<Int> = [idx]
                var resolvedExistingTarget: String?
                while visited.insert(cursor).inserted, let parent = rawByIndex[cursor] {
                    if parent.dupExisting >= 0 {
                        resolvedExistingTarget = existingIDs[parent.dupExisting]
                        break
                    }
                    if parent.mergeNew >= 0 {
                        cursor = parent.mergeNew
                    } else {
                        break
                    }
                }
                let targetID = resolvedExistingTarget ?? candidateIDs[cursor]
                let sourceID = candidateIDs[idx]
                if sourceID != targetID {
                    suggestions.append(
                        EntityDedupeSuggestion(
                            sourceID: sourceID,
                            targetID: targetID,
                            canonicalName: resolvedExistingTarget == nil ? entry.canonical : "",
                            extraAliases: entry.aliases
                        )
                    )
                }
            }
        }
        return suggestions
    }

    static func mergeEntityPage(
        into target: EntityPage,
        from source: EntityPage,
        preferredName: String? = nil,
        extraAliases: [String] = [],
        now: Date = Date()
    ) -> EntityPage {
        var merged = target
        if let preferred = preferredName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty,
           !isGenericRoleTerm(preferred),
           normalizeName(preferred) != normalizeName(target.name) {
            merged.name = preferred
        }

        let extraNames = [target.name, source.name].filter {
            normalizeName($0) != normalizeName(merged.name)
        }
        merged.aliases = sanitizedAliases(
            target.aliases + source.aliases + extraNames + extraAliases,
            canonicalName: merged.name
        )
        merged.triggerKeywords = deduplicatedNonEmptyStrings(
            target.triggerKeywords + source.triggerKeywords
        )
        if merged.kind == .lore, source.activationMode == .always {
            merged.activationMode = .always
        }
        merged.identity = appendUniqueSentences(target.identity, source.identity)
        merged.summary = appendUniqueSentences(target.summary, source.summary)
        if merged.kind == .character {
            merged.voiceProfile = appendUniqueSentences(target.voiceProfile, source.voiceProfile)
        }
        merged.hardBoundaries = deduplicatedNonEmptyStrings(
            target.hardBoundaries + source.hardBoundaries
        )
        merged.conflictWarnings = deduplicatedNonEmptyStrings(
            target.conflictWarnings + source.conflictWarnings
        )
        merged.currentFactIDs = deduplicatedNonEmptyStrings(
            target.currentFactIDs + source.currentFactIDs
        )
        merged.enabled = target.enabled || source.enabled
        merged.updatedAt = max(target.updatedAt, max(source.updatedAt, now))
        return merged
    }

    // MARK: - 内部辅助

    private static func prioritizeExistingForDedupe(
        _ existing: [EntityPage],
        against candidates: [EntityPage],
        limit: Int
    ) -> [EntityPage] {
        guard existing.count > limit else {
            return existing.sorted { $0.updatedAt > $1.updatedAt }
        }
        let candidateNameChars = Set(
            candidates.flatMap { [$0.name] + $0.aliases }
                .flatMap { Array(normalizeName($0)) }
        )
        let candidateProfileChars = Set(
            candidates.flatMap { [$0.identity, $0.summary] }
                .flatMap { Array(comparisonKey($0)) }
        )
        return existing
            .sorted { lhs, rhs in
                let lhsNameOverlap = Set(normalizeName(lhs.name)).intersection(candidateNameChars).count
                let rhsNameOverlap = Set(normalizeName(rhs.name)).intersection(candidateNameChars).count
                let lhsProfileOverlap = Set(comparisonKey(lhs.identity)).intersection(candidateProfileChars).count
                let rhsProfileOverlap = Set(comparisonKey(rhs.identity)).intersection(candidateProfileChars).count
                let lhsScore = lhsNameOverlap * 3 + min(lhsProfileOverlap, 8)
                let rhsScore = rhsNameOverlap * 3 + min(rhsProfileOverlap, 8)
                if lhsScore != rhsScore { return lhsScore > rhsScore }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }
            .prefix(limit)
            .map { $0 }
    }

    private static func formatPageLine(_ page: EntityPage) -> String {
        let aliasText = page.aliases.isEmpty ? "" : "（别名：\(page.aliases.joined(separator: "、"))）"
        let anchorSource = !page.identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? page.identity
            : page.summary
        let cleanAnchor = anchorSource
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: "；")
        let clippedAnchor = cleanAnchor.count > 80 ? String(cleanAnchor.prefix(80)) + "…" : cleanAnchor
        return clippedAnchor.isEmpty
            ? "\(page.name)\(aliasText)"
            : "\(page.name)\(aliasText)：\(clippedAnchor)"
    }
}
