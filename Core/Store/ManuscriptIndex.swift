import Foundation

/// 端侧轻量 BM25F 历史正文句窗检索（纯内存计算，零外部依赖、零网络调用）。
///
/// 仅在存在「未被当前发送窗口覆盖的早期正文」时工作，用于找回长篇早期（15%–30%）
/// 确立但已滑出编辑末尾窗口的地理、时间、物件与设定细节。
enum ManuscriptIndex {

    /// 正文句窗双字段 BM25F 规格：窗口内命中的领域专名（`entities`）权重高于常规正文（`body`）；
    /// `entities` 为稀疏字段，采用较低长度归一化系数（`b = 0.15`）避免含多个专名的窗口被过度惩罚。
    static let windowFieldSpecs: [BM25FEngine.FieldSpec] = [
        BM25FEngine.FieldSpec(name: "entities", weight: 3.5, b: 0.15),
        BM25FEngine.FieldSpec(name: "body", weight: 1.0, b: 0.75),
    ]

    /// 构造带查询侧权重的词元：用户指令线索词（`1.5`）高于高频在场实体名（`0.8`），避免主角名淹没指令核心线索。
    static func weightedQueryTerms(
        queryTerms: [String],
        instructionText: String,
        domainTerms: Set<String>
    ) -> [BM25FEngine.QueryTerm] {
        var weighted: [BM25FEngine.QueryTerm] = []

        let cleanInstruction = instructionText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanInstruction.isEmpty {
            for token in tokenize(cleanInstruction, domainTerms: domainTerms) {
                weighted.append(BM25FEngine.QueryTerm(token: token, weight: 1.5))
            }
            for raw in cleanInstruction.components(
                separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
            ) {
                let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower.count >= 2 && lower.count <= 6 && !stopTokens.contains(lower) {
                    weighted.append(BM25FEngine.QueryTerm(token: lower, weight: 1.5))
                }
            }
        }

        let explicitTerms = queryTerms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
        if !explicitTerms.isEmpty {
            let explicitWeight = cleanInstruction.isEmpty ? 1.0 : 0.8
            for token in tokenize(explicitTerms.joined(separator: " "), domainTerms: domainTerms) {
                weighted.append(BM25FEngine.QueryTerm(token: token, weight: explicitWeight))
            }
            for term in explicitTerms {
                let lower = term.lowercased()
                if !stopTokens.contains(lower) {
                    weighted.append(BM25FEngine.QueryTerm(token: lower, weight: explicitWeight))
                }
            }
        }

        return BM25FEngine.deduplicateQueryTerms(weighted)
    }

    /// 相邻重叠窗去重（NMS）+ Token 预算裁剪：防止 3 句滑窗的共享高分句同时霸占全部召回名额。
    static func selectExcerptsWithNMS(
        from scored: [Excerpt],
        maxResults: Int,
        maxTokens: Int
    ) -> [Excerpt] {
        guard !scored.isEmpty, maxResults > 0 else { return [] }
        let ranked = scored.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.index < $1.index
        }
        var picked: [Excerpt] = []
        for item in ranked {
            let overlapsPicked = picked.contains { abs($0.index - item.index) <= 1 }
            if overlapsPicked { continue }
            picked.append(item)
            if picked.count >= maxResults { break }
        }
        let ordered = picked.sorted { $0.index < $1.index }
        var selected: [Excerpt] = []
        var usedTokens = 0
        for item in ordered {
            let cost = TokenEstimator.estimate(item.text)
            if !selected.isEmpty && usedTokens + cost > maxTokens { continue }
            usedTokens += cost
            selected.append(item)
        }
        return selected
    }

    struct Excerpt: Equatable {
        let index: Int
        let text: String
        let score: Double
    }

    struct SentenceWindow: Equatable {
        let text: String
        let utf16Start: Int
        let utf16Length: Int
    }

    struct GrepMatch: Equatable {
        let pageIndex: Int
        let lineNumber: Int
        let utf16Start: Int
        let utf16Length: Int
        let matchedText: String
        let contextSnippet: String
    }

    struct GrepSearchResult: Equatable {
        let matches: [GrepMatch]
        let totalMatchCount: Int
        let regexError: String?
        let pageDistributionSummary: String

        init(
            matches: [GrepMatch],
            totalMatchCount: Int,
            regexError: String?,
            pageDistributionSummary: String = ""
        ) {
            self.matches = matches
            self.totalMatchCount = totalMatchCount
            self.regexError = regexError
            self.pageDistributionSummary = pageDistributionSummary
        }
    }

    /// 按页缓存分词、句窗、双字段（`entities` + `body`）与文档频率的增量 BM25F 索引：
    /// 正文尾页改动时仅重算受影响页，其余页直接命中缓存。
    struct IncrementalBM25Index {
        private struct CachedPage {
            let pageIndex: Int
            let contentHash: String
            let domainHash: String
            let utf16Start: Int
            let utf16Length: Int
            let windows: [SentenceWindow]
            let windowBodyTokens: [[String]]
            let windowEntityTokens: [[String]]
            let pageDF: [String: Int]
            let pageBodyTokenCount: Int
            let pageEntityTokenCount: Int
            let pageNonEmptyEntityWindows: Int
        }

        private var cachedPages: [Int: CachedPage] = [:]

        var cachedPageCount: Int { cachedPages.count }

        /// 返回 `true` 表示该页内容、偏移或专名词典发生变更并已重算；返回 `false` 表示命中缓存跳过重分词。
        /// 正文未变而仅 `domainTerms` 变更时，复用已分词的 `windows` 与 `windowBodyTokens`，仅重扫轻量专名字段，避免全书重分词雪崩。
        @discardableResult
        mutating func updatePage(
            index: Int,
            text: String,
            utf16Start: Int,
            domainTerms: Set<String> = []
        ) -> Bool {
            let hash = SummaryKey.sha256Hex(text)
            let sortedTerms = ManuscriptIndex.sortedDomainTerms(domainTerms)
            let domainHash = sortedTerms.isEmpty
                ? ""
                : SummaryKey.sha256Hex(sortedTerms.joined(separator: "\u{1F}"))
            if let existing = cachedPages[index],
               existing.contentHash == hash,
               existing.domainHash == domainHash,
               existing.utf16Start == utf16Start {
                return false
            }

            let windows: [SentenceWindow]
            let windowBodyTokens: [[String]]
            let pageBodyTokenCount: Int

            if let existing = cachedPages[index], existing.contentHash == hash {
                windows = existing.windows
                windowBodyTokens = existing.windowBodyTokens
                pageBodyTokenCount = existing.pageBodyTokenCount
            } else {
                let rawWindows = ManuscriptIndex.buildSentenceWindows(from: text)
                windows = rawWindows.map {
                    SentenceWindow(text: $0.text, utf16Start: $0.utf16Start, utf16Length: $0.utf16Length)
                }
                var bodies: [[String]] = []
                bodies.reserveCapacity(windows.count)
                var bodyCount = 0
                for window in windows {
                    let bodyTokens = ManuscriptIndex.tokenize(window.text, includeDomainMatches: false)
                    bodies.append(bodyTokens)
                    bodyCount += bodyTokens.count
                }
                windowBodyTokens = bodies
                pageBodyTokenCount = bodyCount
            }

            var windowEntityTokens: [[String]] = []
            windowEntityTokens.reserveCapacity(windows.count)
            var pageDF: [String: Int] = [:]
            var pageEntityTokenCount = 0
            var pageNonEmptyEntityWindows = 0

            for (localIdx, window) in windows.enumerated() {
                let entityTokens = ManuscriptIndex.extractDomainTermMatches(
                    in: window.text,
                    sortedTerms: sortedTerms
                )
                windowEntityTokens.append(entityTokens)
                pageEntityTokenCount += entityTokens.count
                if !entityTokens.isEmpty {
                    pageNonEmptyEntityWindows += 1
                }
                var seenInWindow = Set(windowBodyTokens[localIdx])
                seenInWindow.formUnion(entityTokens)
                for token in seenInWindow {
                    pageDF[token, default: 0] += 1
                }
            }

            cachedPages[index] = CachedPage(
                pageIndex: index,
                contentHash: hash,
                domainHash: domainHash,
                utf16Start: utf16Start,
                utf16Length: (text as NSString).length,
                windows: windows,
                windowBodyTokens: windowBodyTokens,
                windowEntityTokens: windowEntityTokens,
                pageDF: pageDF,
                pageBodyTokenCount: pageBodyTokenCount,
                pageEntityTokenCount: pageEntityTokenCount,
                pageNonEmptyEntityWindows: pageNonEmptyEntityWindows
            )
            return true
        }

        mutating func removePages(from startIndex: Int) {
            for key in cachedPages.keys where key >= startIndex {
                cachedPages.removeValue(forKey: key)
            }
        }

        func recall(
            queryTerms: [String],
            instructionText: String = "",
            domainTerms: Set<String> = [],
            causalLimit: Int? = nil,
            minUTF16Offset: Int = 0,
            excludeTrailingUTF16: Int = 0,
            maxResults: Int = 3,
            maxTokens: Int = 600
        ) -> [Excerpt] {
            guard !cachedPages.isEmpty else { return [] }
            let sortedPages = cachedPages.keys.sorted().compactMap { cachedPages[$0] }
            let maxIndexedEnd = sortedPages.map { $0.utf16Start + $0.utf16Length }.max() ?? 0
            let upperBound = causalLimit.map { min($0, maxIndexedEnd) } ?? maxIndexedEnd
            let effectiveLimit: Int?
            if excludeTrailingUTF16 > 0 {
                effectiveLimit = max(0, upperBound - excludeTrailingUTF16)
            } else {
                effectiveLimit = causalLimit
            }

            let weightedQuery = ManuscriptIndex.weightedQueryTerms(
                queryTerms: queryTerms,
                instructionText: instructionText,
                domainTerms: domainTerms
            )
            guard !weightedQuery.isEmpty else { return [] }
            let queryTokenSet = Set(weightedQuery.map(\.token))

            var matchedCandidates: [(globalIndex: Int, text: String, bodyTokens: [String], entityTokens: [String])] = []
            var globalDF: [String: Int] = [:]
            var totalDocCount = 0
            var totalBodyTokens = 0
            var totalEntityTokens = 0
            var nonEmptyEntityDocs = 0

            for page in sortedPages {
                if let limit = effectiveLimit, page.utf16Start >= limit { break }
                let pageEnd = page.utf16Start + page.utf16Length
                if minUTF16Offset > 0, pageEnd <= minUTF16Offset { continue }
                let fullPageIncluded = (effectiveLimit == nil || pageEnd <= (effectiveLimit ?? pageEnd))
                    && minUTF16Offset <= page.utf16Start

                if fullPageIncluded {
                    let pageBaseIndex = totalDocCount
                    totalDocCount += page.windows.count
                    totalBodyTokens += page.pageBodyTokenCount
                    totalEntityTokens += page.pageEntityTokenCount
                    nonEmptyEntityDocs += page.pageNonEmptyEntityWindows

                    var pageHasHit = false
                    for token in queryTokenSet {
                        if let count = page.pageDF[token], count > 0 {
                            globalDF[token, default: 0] += count
                            pageHasHit = true
                        }
                    }
                    // 页级 DF 剪枝：整页未命中任何查询词时直接跳过窗口扫描。
                    guard pageHasHit else { continue }
                    for (localIdx, window) in page.windows.enumerated() {
                        matchedCandidates.append((
                            globalIndex: pageBaseIndex + localIdx,
                            text: window.text,
                            bodyTokens: page.windowBodyTokens[localIdx],
                            entityTokens: page.windowEntityTokens[localIdx]
                        ))
                    }
                } else {
                    for (localIdx, window) in page.windows.enumerated() {
                        let globalWindowStart = page.utf16Start + window.utf16Start
                        let globalWindowEnd = globalWindowStart + window.utf16Length
                        if minUTF16Offset > 0, globalWindowStart < minUTF16Offset { continue }
                        if let limit = effectiveLimit, globalWindowEnd > limit { continue }
                        let globalIndex = totalDocCount
                        totalDocCount += 1
                        let bodyTokens = page.windowBodyTokens[localIdx]
                        let entityTokens = page.windowEntityTokens[localIdx]
                        totalBodyTokens += bodyTokens.count
                        totalEntityTokens += entityTokens.count
                        if !entityTokens.isEmpty { nonEmptyEntityDocs += 1 }

                        var windowHit = false
                        var seen = Set<String>()
                        for token in bodyTokens where queryTokenSet.contains(token) {
                            seen.insert(token)
                            windowHit = true
                        }
                        for token in entityTokens where queryTokenSet.contains(token) {
                            seen.insert(token)
                            windowHit = true
                        }
                        if windowHit {
                            for token in seen {
                                globalDF[token, default: 0] += 1
                            }
                            matchedCandidates.append((
                                globalIndex: globalIndex,
                                text: window.text,
                                bodyTokens: bodyTokens,
                                entityTokens: entityTokens
                            ))
                        }
                    }
                }
            }

            guard totalDocCount > 0, !matchedCandidates.isEmpty else { return [] }
            let docCount = Double(totalDocCount)
            let avgBodyLen = max(1.0, Double(totalBodyTokens) / docCount)
            let avgEntityLen = max(1.0, Double(totalEntityTokens) / Double(max(1, nonEmptyEntityDocs)))
            let k1 = 1.5
            let entitySpec = ManuscriptIndex.windowFieldSpecs[0]
            let bodySpec = ManuscriptIndex.windowFieldSpecs[1]

            var scored: [Excerpt] = []
            for item in matchedCandidates {
                var bodyTF: [String: Int] = [:]
                for t in item.bodyTokens where queryTokenSet.contains(t) {
                    bodyTF[t, default: 0] += 1
                }
                var entityTF: [String: Int] = [:]
                for t in item.entityTokens where queryTokenSet.contains(t) {
                    entityTF[t, default: 0] += 1
                }
                guard !bodyTF.isEmpty || !entityTF.isEmpty else { continue }

                let bodyNorm = max(0.1, (1.0 - bodySpec.b) + bodySpec.b * (Double(item.bodyTokens.count) / avgBodyLen))
                let entityNorm = max(0.1, (1.0 - entitySpec.b) + entitySpec.b * (Double(item.entityTokens.count) / avgEntityLen))

                var score = 0.0
                for q in weightedQuery {
                    let df = Double(globalDF[q.token, default: 0])
                    guard df > 0 else { continue }
                    var pseudoTF = 0.0
                    if let ef = entityTF[q.token], ef > 0 {
                        pseudoTF += entitySpec.weight * (Double(ef) / entityNorm)
                    }
                    if let bf = bodyTF[q.token], bf > 0 {
                        pseudoTF += bodySpec.weight * (Double(bf) / bodyNorm)
                    }
                    guard pseudoTF > 0 else { continue }

                    let idf = log((docCount - df + 0.5) / (df + 0.5) + 1.0)
                    let saturated = (pseudoTF * (k1 + 1.0)) / (pseudoTF + k1)
                    score += q.weight * idf * saturated
                }

                if score >= 0.35 {
                    if totalDocCount > 1 {
                        score += 0.05 * (Double(item.globalIndex) / Double(totalDocCount - 1))
                    }
                    scored.append(Excerpt(index: item.globalIndex, text: item.text, score: score))
                }
            }

            return ManuscriptIndex.selectExcerptsWithNMS(
                from: scored,
                maxResults: maxResults,
                maxTokens: maxTokens
            )
        }
    }

    /// 从完整正文中扣除已被 `activeWindowText` 覆盖的末尾部分，并遵循 `causalLimit` 截断未来剧情，使用 BM25F 检索最相关的早期句窗。
    static func recallHistoricalExcerpts(
        fullManuscript: String,
        activeWindowText: String,
        queryTerms: [String],
        instructionText: String = "",
        domainTerms: Set<String> = [],
        causalLimit: Int? = nil,
        maxResults: Int = 3,
        maxTokens: Int = 600
    ) -> [Excerpt] {
        let prefix = uncoveredHistoryPrefix(
            fullManuscript: fullManuscript,
            activeWindowText: activeWindowText,
            causalLimit: causalLimit
        )
        guard !prefix.isEmpty else { return [] }

        let windows = buildSentenceWindows(from: prefix)
        guard !windows.isEmpty else { return [] }

        let weightedQuery = weightedQueryTerms(
            queryTerms: queryTerms,
            instructionText: instructionText,
            domainTerms: domainTerms
        )
        guard !weightedQuery.isEmpty else { return [] }

        let sortedTerms = sortedDomainTerms(domainTerms)
        let totalWindows = windows.count
        let documents: [BM25FEngine.Document<Int>] = windows.enumerated().map { idx, window in
            let entityTokens = extractDomainTermMatches(in: window.text, sortedTerms: sortedTerms)
            let bodyTokens = tokenize(window.text, includeDomainMatches: false)
            let recency = totalWindows > 1 ? Double(idx) / Double(totalWindows - 1) : 0.0
            return BM25FEngine.Document(
                id: idx,
                fields: [
                    "entities": entityTokens,
                    "body": bodyTokens,
                ],
                recencyBias: recency
            )
        }

        let hits = BM25FEngine.rank(
            documents: documents,
            fieldSpecs: windowFieldSpecs,
            queryTerms: weightedQuery,
            k1: 1.5,
            minScore: 0.35,
            limit: max(maxResults * 2, maxResults + 2)
        )
        guard !hits.isEmpty else { return [] }

        let scored = hits.map { Excerpt(index: $0.id, text: windows[$0.id].text, score: $0.score) }
        return selectExcerptsWithNMS(
            from: scored,
            maxResults: maxResults,
            maxTokens: maxTokens
        )
    }

    /// 将正文切分为重叠的 3 句滑动窗口并记录精确 UTF-16 起止范围；无句读长段回退为定长字符窗口。
    static func buildSentenceWindows(
        from text: String,
        windowSentences: Int = 3,
        stride: Int = 2
    ) -> [(text: String, utf16Start: Int, utf16Length: Int)] {
        let nsText = text as NSString
        guard nsText.length > 0 else { return [] }

        var rawSpans: [NSRange] = []
        var currentStart = 0
        var idx = 0

        func flushSpan(upTo end: Int) {
            guard end > currentStart else { return }
            let span = NSRange(location: currentStart, length: end - currentStart)
            let trimmed = nsText.substring(with: span).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                rawSpans.append(span)
            }
            currentStart = end
        }

        let terminators: Set<unichar> = [0x3002, 0xFF01, 0xFF1F, 0x0021, 0x003F] // 。！？!?
        let closingQuotes: Set<unichar> = [0x201D, 0x300D, 0x300F, 0x0022]

        while idx < nsText.length {
            let ch = nsText.character(at: idx)
            if ch == 0x000A {
                flushSpan(upTo: idx)
                currentStart = idx + 1
                idx += 1
                continue
            }
            if terminators.contains(ch) {
                var end = idx + 1
                while end < nsText.length, closingQuotes.contains(nsText.character(at: end)) {
                    end += 1
                }
                flushSpan(upTo: end)
                idx = end
                continue
            }
            idx += 1
        }
        flushSpan(upTo: nsText.length)

        // 展平过长无标点段落，避免单个窗口过大挤占上下文预算。
        var normalizedSpans: [NSRange] = []
        for span in rawSpans {
            if span.length <= 420 {
                normalizedSpans.append(span)
            } else {
                var offset = span.location
                let endLimit = span.location + span.length
                while offset < endLimit {
                    var sliceLen = min(280, endLimit - offset)
                    if offset + sliceLen < endLimit, sliceLen > 1 {
                        let ch = nsText.character(at: offset + sliceLen)
                        if ch >= 0xDC00, ch <= 0xDFFF { sliceLen -= 1 }
                    }
                    normalizedSpans.append(NSRange(location: offset, length: sliceLen))
                    if offset + sliceLen >= endLimit { break }
                    var nextOffset = offset + max(1, sliceLen - 40)
                    if nextOffset < endLimit {
                        let ch = nsText.character(at: nextOffset)
                        if ch >= 0xDC00, ch <= 0xDFFF {
                            nextOffset = max(offset + 1, nextOffset - 1)
                        }
                    }
                    offset = nextOffset
                }
            }
        }

        guard !normalizedSpans.isEmpty else { return [] }
        let winSize = max(1, windowSentences)
        let step = max(1, stride)
        var windows: [(text: String, utf16Start: Int, utf16Length: Int)] = []

        if normalizedSpans.count <= winSize {
            let start = normalizedSpans[0].location
            let end = normalizedSpans[normalizedSpans.count - 1].location
                + normalizedSpans[normalizedSpans.count - 1].length
            let combined = NSRange(location: start, length: max(0, end - start))
            let slice = nsText.substring(with: combined).trimmingCharacters(in: .whitespacesAndNewlines)
            if !slice.isEmpty {
                windows.append((text: slice, utf16Start: combined.location, utf16Length: combined.length))
            }
            return windows
        }

        var cursor = 0
        while cursor < normalizedSpans.count {
            let endIdx = min(normalizedSpans.count - 1, cursor + winSize - 1)
            let start = normalizedSpans[cursor].location
            let end = normalizedSpans[endIdx].location + normalizedSpans[endIdx].length
            let combined = NSRange(location: start, length: max(0, end - start))
            let slice = nsText.substring(with: combined).trimmingCharacters(in: .whitespacesAndNewlines)
            if !slice.isEmpty {
                windows.append((text: slice, utf16Start: combined.location, utf16Length: combined.length))
            }
            if endIdx == normalizedSpans.count - 1 { break }
            cursor += step
        }
        return windows
    }

    /// 无索引直查分页原稿：在匹配与提取上下文前按 `causalLimit` 截断，避免泄露后续章节正文。
    static func grepManuscript(
        pages: [String],
        pattern: String,
        contextLines: Int = 1,
        regex: Bool = false,
        causalLimit: Int? = nil,
        maxMatches: Int = 12
    ) -> [GrepMatch] {
        grepManuscriptDetailed(
            pages: pages,
            pattern: pattern,
            contextLines: contextLines,
            regex: regex,
            causalLimit: causalLimit,
            maxMatches: maxMatches
        ).matches
    }

    /// 详细正文检索：保留全量命中计数、显式正则错误、实体别名展开、多词共现、时间分桶均衡取样与页段分布统计。
    static func grepManuscriptDetailed(
        pages: [String],
        pattern: String,
        contextLines: Int = 1,
        regex: Bool = false,
        causalLimit: Int? = nil,
        maxMatches: Int = 12,
        aliasGroups: [[String]] = []
    ) -> GrepSearchResult {
        let query = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, maxMatches > 0 else {
            return GrepSearchResult(matches: [], totalMatchCount: 0, regexError: nil)
        }

        let compiledRegex: NSRegularExpression?
        if regex {
            do {
                compiledRegex = try NSRegularExpression(pattern: query)
            } catch {
                return GrepSearchResult(
                    matches: [],
                    totalMatchCount: 0,
                    regexError: error.localizedDescription
                )
            }
        } else {
            compiledRegex = nil
        }

        // 非正则模式支持空格分隔多词共现（最多 4 组），并对命中 aliasGroups 的词自动展开同组全部别名。
        let literalGroups: [[String]] = {
            guard compiledRegex == nil else { return [] }
            let normalizedAliasGroups: [[String]] = aliasGroups.compactMap { group in
                let cleaned = group
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                return cleaned.count >= 2 ? cleaned : nil
            }
            var aliasLookup: [String: [String]] = [:]
            for group in normalizedAliasGroups {
                for term in group {
                    let key = term.lowercased()
                    var merged = aliasLookup[key] ?? []
                    for candidate in group where !merged.contains(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                        merged.append(candidate)
                    }
                    aliasLookup[key] = merged
                }
            }
            let rawTokens = query
                .components(separatedBy: .whitespacesAndNewlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let queryTerms = rawTokens.count > 1 ? Array(rawTokens.prefix(4)) : [query]
            return queryTerms.map { term in
                if let expanded = aliasLookup[term.lowercased()], !expanded.isEmpty {
                    return expanded
                }
                return [term]
            }
        }()

        var allCandidates: [GrepMatch] = []
        var pageHitCounts: [Int: Int] = [:]
        var totalMatchCount = 0
        var pageStartUTF16 = 0
        let safeContext = max(0, contextLines)

        for (pageIdx, rawPage) in pages.enumerated() {
            let rawLength = (rawPage as NSString).length
            defer {
                pageStartUTF16 += rawLength
            }

            if let limit = causalLimit, pageStartUTF16 >= limit {
                break
            }

            let visiblePage: String
            if let limit = causalLimit, pageStartUTF16 + rawLength > limit {
                let rawNS = rawPage as NSString
                let rawCutoff = max(0, min(limit - pageStartUTF16, rawNS.length))
                let safeCutoff = rawCutoff < rawNS.length
                    ? rawNS.rangeOfComposedCharacterSequence(at: rawCutoff).location
                    : rawCutoff
                visiblePage = rawNS.substring(to: safeCutoff)
            } else {
                visiblePage = rawPage
            }

            guard !visiblePage.isEmpty else { continue }
            let lines = splitLinesWithUTF16Offsets(visiblePage)
            var pageKeptHead: [GrepMatch] = []
            var pageKeptLast: GrepMatch?

            for (lineArrayIdx, lineInfo) in lines.enumerated() {
                let nsLine = lineInfo.text as NSString
                var matchRange = NSRange(location: NSNotFound, length: 0)

                if let compiledRegex {
                    if let first = compiledRegex.firstMatch(
                        in: lineInfo.text,
                        range: NSRange(location: 0, length: nsLine.length)
                    ) {
                        matchRange = first.range
                    }
                } else {
                    var earliestMatch = NSRange(location: NSNotFound, length: 0)
                    var allGroupsHit = true
                    for group in literalGroups {
                        var groupMatch = NSRange(location: NSNotFound, length: 0)
                        for candidate in group {
                            let found = nsLine.range(of: candidate, options: [.caseInsensitive])
                            if found.location != NSNotFound {
                                groupMatch = found
                                break
                            }
                        }
                        if groupMatch.location == NSNotFound {
                            allGroupsHit = false
                            break
                        }
                        if earliestMatch.location == NSNotFound || groupMatch.location < earliestMatch.location {
                            earliestMatch = groupMatch
                        }
                    }
                    if allGroupsHit {
                        matchRange = earliestMatch
                    }
                }

                guard matchRange.location != NSNotFound else { continue }
                totalMatchCount += 1
                pageHitCounts[pageIdx, default: 0] += 1

                let buildMatch = { () -> GrepMatch in
                    let matchedText = nsLine.substring(with: matchRange)
                    let ctxStart = max(0, lineArrayIdx - safeContext)
                    let ctxEnd = min(lines.count - 1, lineArrayIdx + safeContext)
                    let renderedLines = (ctxStart...ctxEnd).map { idx -> String in
                        let lineText = lines[idx].text
                        if idx == lineArrayIdx {
                            return clippedLineAroundMatch(lineText, matchRange: matchRange, maxLength: 220)
                        }
                        if lineText.count > 90 {
                            return idx < lineArrayIdx
                                ? "…" + String(lineText.suffix(80))
                                : String(lineText.prefix(80)) + "…"
                        }
                        return lineText
                    }
                    let contextSnippet = renderedLines.joined(separator: "\n")
                    return GrepMatch(
                        pageIndex: pageIdx,
                        lineNumber: lineArrayIdx + 1,
                        utf16Start: pageStartUTF16 + lineInfo.utf16Start + matchRange.location,
                        utf16Length: matchRange.length,
                        matchedText: matchedText,
                        contextSnippet: contextSnippet
                    )
                }

                // 少页模式提高单页候选上限，确保时间分桶抽样能覆盖中段命中；多页模式保持低内存上限。
                let perPageCap = pages.count <= 2 ? max(maxMatches * 4, 32) : max(2, min(4, maxMatches))
                if pageKeptHead.count < perPageCap {
                    pageKeptHead.append(buildMatch())
                } else {
                    pageKeptLast = buildMatch()
                }
            }

            allCandidates.append(contentsOf: pageKeptHead)
            if let last = pageKeptLast {
                allCandidates.append(last)
            }
        }

        let sampledMatches: [GrepMatch]
        if allCandidates.count <= maxMatches {
            sampledMatches = allCandidates
        } else {
            sampledMatches = sampleTimeBucketMatches(from: allCandidates, limit: maxMatches)
        }

        let distributionSummary = formatPageDistributionSummary(
            pageHitCounts: pageHitCounts,
            totalPageCount: pages.count
        )

        return GrepSearchResult(
            matches: sampledMatches,
            totalMatchCount: totalMatchCount,
            regexError: nil,
            pageDistributionSummary: distributionSummary
        )
    }

    /// 按文本位置将候选命中均分为多个时间桶并轮询抽样，确保早、中、后期均保留代表性结果。
    private static func sampleTimeBucketMatches(
        from candidates: [GrepMatch],
        limit: Int
    ) -> [GrepMatch] {
        guard candidates.count > limit, limit > 0 else { return Array(candidates.prefix(limit)) }
        guard let minOffset = candidates.first?.utf16Start,
              let maxOffset = candidates.last?.utf16Start,
              maxOffset > minOffset else {
            return Array(candidates.prefix(limit))
        }

        let bucketCount = min(limit, max(3, min(5, limit)))
        let span = Double(maxOffset - minOffset + 1)
        var buckets: [[GrepMatch]] = Array(repeating: [], count: bucketCount)
        for item in candidates {
            let ratio = Double(item.utf16Start - minOffset) / span
            let idx = min(bucketCount - 1, max(0, Int(ratio * Double(bucketCount))))
            buckets[idx].append(item)
        }

        var picked: [GrepMatch] = []
        var round = 0
        while picked.count < limit {
            var addedThisRound = false
            for bIdx in 0..<bucketCount {
                guard round < buckets[bIdx].count else { continue }
                picked.append(buckets[bIdx][round])
                addedThisRound = true
                if picked.count >= limit { break }
            }
            if !addedThisRound { break }
            round += 1
        }
        return picked.sorted { $0.utf16Start < $1.utf16Start }
    }

    private static func formatPageDistributionSummary(
        pageHitCounts: [Int: Int],
        totalPageCount: Int
    ) -> String {
        guard !pageHitCounts.isEmpty, totalPageCount > 1 else { return "" }
        let sortedPages = pageHitCounts.keys.sorted()
        guard let firstPage = sortedPages.first, let lastPage = sortedPages.last else { return "" }
        let span = lastPage - firstPage + 1
        if span <= 4 {
            return sortedPages
                .map { "第\($0 + 1)页(\(pageHitCounts[$0] ?? 0))" }
                .joined(separator: "｜")
        }
        let segmentCount = min(4, span)
        var parts: [String] = []
        for seg in 0..<segmentCount {
            let segStart = firstPage + (seg * span) / segmentCount
            let segEnd = seg == segmentCount - 1
                ? lastPage
                : max(segStart, firstPage + ((seg + 1) * span) / segmentCount - 1)
            let count = (segStart...segEnd).reduce(0) { $0 + (pageHitCounts[$1] ?? 0) }
            guard count > 0 else { continue }
            if segStart == segEnd {
                parts.append("第\(segStart + 1)页(\(count))")
            } else {
                parts.append("第\(segStart + 1)–\(segEnd + 1)页(\(count))")
            }
        }
        return parts.joined(separator: "｜")
    }

    private static func clippedLineAroundMatch(
        _ line: String,
        matchRange: NSRange,
        maxLength: Int
    ) -> String {
        let nsLine = line as NSString
        guard nsLine.length > maxLength,
              matchRange.location != NSNotFound,
              matchRange.location < nsLine.length else {
            return line
        }
        let sideContext = max(20, (maxLength - matchRange.length) / 2)
        var start = max(0, matchRange.location - sideContext)
        if start > 0 && start < nsLine.length {
            let ch = nsLine.character(at: start)
            if ch >= 0xDC00 && ch <= 0xDFFF { start -= 1 }
        }
        var end = min(nsLine.length, matchRange.location + matchRange.length + sideContext)
        if end > start && end < nsLine.length {
            let ch = nsLine.character(at: end - 1)
            if ch >= 0xD800 && ch <= 0xDBFF { end -= 1 }
        }
        let slice = nsLine.substring(with: NSRange(location: start, length: max(0, end - start)))
        let prefix = start > 0 ? "…" : ""
        let suffix = end < nsLine.length ? "…" : ""
        return prefix + slice + suffix
    }

    static func grepManuscript(
        fullManuscript: String,
        pattern: String,
        contextLines: Int = 1,
        regex: Bool = false,
        causalLimit: Int? = nil,
        maxMatches: Int = 12
    ) -> [GrepMatch] {
        grepManuscript(
            pages: [fullManuscript],
            pattern: pattern,
            contextLines: contextLines,
            regex: regex,
            causalLimit: causalLimit,
            maxMatches: maxMatches
        )
    }

    private static func splitLinesWithUTF16Offsets(
        _ text: String
    ) -> [(text: String, utf16Start: Int)] {
        let nsText = text as NSString
        guard nsText.length > 0 else { return [] }
        var lines: [(text: String, utf16Start: Int)] = []
        var lineStart = 0
        var idx = 0

        while idx < nsText.length {
            if nsText.character(at: idx) == 0x000A {
                let len = idx - lineStart
                let line = nsText.substring(with: NSRange(location: lineStart, length: len))
                lines.append((text: line, utf16Start: lineStart))
                lineStart = idx + 1
            }
            idx += 1
        }
        if lineStart <= nsText.length {
            let len = nsText.length - lineStart
            if len > 0 || lines.isEmpty {
                let line = nsText.substring(with: NSRange(location: lineStart, length: len))
                lines.append((text: line, utf16Start: lineStart))
            }
        }
        return lines
    }

    // MARK: - 内部切分与分词

    private static func uncoveredHistoryPrefix(
        fullManuscript: String,
        activeWindowText: String,
        causalLimit: Int?
    ) -> String {
        let ns = fullManuscript as NSString
        let causalText: String
        if let limit = causalLimit, limit >= 0, limit <= ns.length {
            if limit == 0 {
                return ""
            }
            let safeLimit = limit < ns.length
                ? ns.rangeOfComposedCharacterSequence(at: limit).location
                : limit
            causalText = ns.substring(to: safeLimit)
        } else {
            causalText = fullManuscript
        }
        let fullCount = causalText.count
        let activeCount = activeWindowText.count
        guard fullCount > activeCount + 80 else { return "" }
        let endIndex = causalText.index(causalText.endIndex, offsetBy: -activeCount)
        return String(causalText[..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
