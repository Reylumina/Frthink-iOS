// OpenAI Responses API 原生客户端（POST /responses）。
//
// 遵循 OpenAI Responses API（含 Open Responses 互操作规范）：
// - 无状态隐私默认 `store: false`，不将用户书稿留存在服务端；
// - `instructions` 承载系统提示词，`input` 序列化多轮对话消息；
// - 流式 SSE 消费 `response.output_text.delta`、`response.reasoning_summary_text.delta`、
//   `response.reasoning_text.delta`、`response.completed`、`response.incomplete` 与 `response.failed`；
// - 非流式支持 `complete` 与 `completeToolCall`（解析 `function_call` 输出项）。

import Foundation

final class OpenAIResponsesClient: LLMClient, @unchecked Sendable {

    private let baseURL: String
    private let apiKey: String
    private let provider: ProviderSetting
    private let onUsage: (@Sendable (Int) -> Void)?

    private var session: URLSession { OpenAICompatibleClient.sharedSession }

    init(
        baseURL: String,
        apiKey: String,
        provider: ProviderSetting,
        onUsage: (@Sendable (Int) -> Void)? = nil
    ) {
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = apiKey
        self.provider = provider
        self.onUsage = onUsage
    }

    // MARK: - 端点与请求体

    static func endpointURL(baseURL: String, path: String) throws -> URL {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else {
            throw LLMError.badURL(baseURL)
        }
        let target: String
        if path == "/responses" {
            target = trimmed.hasSuffix("/responses") ? trimmed : trimmed + "/responses"
        } else if path == "/models" {
            if trimmed.hasSuffix("/responses") {
                target = String(trimmed.dropLast("/responses".count)) + "/models"
            } else {
                target = trimmed + "/models"
            }
        } else {
            target = trimmed + path
        }
        guard let url = URL(string: target), url.scheme != nil, url.host != nil else {
            throw LLMError.badURL(target)
        }
        return url
    }

    static func requestBody(
        for request: LLMRequest,
        providerLevel: ThinkingLevel,
        offStyle: ReasoningOffStyle
    ) -> Data {
        let systemParts = request.messages
            .filter { $0.role == "system" }
            .map(\.content)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        let inputItems: [[String: Any]] = request.messages
            .filter { $0.role != "system" }
            .map { msg in
                let isAssistant = msg.role == "assistant"
                return [
                    "type": "message",
                    "role": isAssistant ? "assistant" : "user",
                    "content": [[
                        "type": isAssistant ? "output_text" : "input_text",
                        "text": msg.content,
                    ]],
                ]
            }

        let effectiveLevel = resolvedThinkingLevel(
            request: request,
            providerLevel: providerLevel
        )

        var body: [String: Any] = [
            "model": request.model,
            "input": inputItems,
            "stream": request.stream,
            "store": false,
            "max_output_tokens": max(1, request.maxTokens),
        ]

        if !systemParts.isEmpty {
            body["instructions"] = systemParts.joined(separator: "\n\n")
        }

        if effectiveLevel != .off {
            let effort: String
            switch effectiveLevel {
            case .low: effort = "low"
            case .high, .max: effort = "high"
            case .off: effort = "none"
            }
            body["reasoning"] = [
                "effort": effort,
                "summary": "auto",
            ]
        } else {
            body["temperature"] = request.temperature
            if !request.omitThinking, offStyle == .reasoningEffortNone {
                body["reasoning"] = ["effort": "none"]
            }
        }

        if let tools = request.tools, !tools.isEmpty {
            let mapped: [[String: Any]] = tools.compactMap { tool in
                guard let data = tool.parametersJSON.data(using: .utf8),
                      let params = try? JSONSerialization.jsonObject(with: data) else {
                    return nil
                }
                return [
                    "type": "function",
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": params,
                ]
            }
            if !mapped.isEmpty {
                body["tools"] = mapped
            }
        }

        if let choiceName = request.toolChoiceName, !choiceName.isEmpty {
            body["tool_choice"] = [
                "type": "function",
                "name": choiceName,
            ]
        }
        if let parallel = request.parallelToolCalls {
            body["parallel_tool_calls"] = parallel
        }

        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }

    private static func resolvedThinkingLevel(
        request: LLMRequest,
        providerLevel: ThinkingLevel
    ) -> ThinkingLevel {
        if request.omitThinking || request.forceThinkingDisabledLiteral {
            return .off
        }
        switch request.thinking {
        case false:
            return .off
        case true:
            return providerLevel.rank >= ThinkingLevel.high.rank ? providerLevel : .high
        case nil:
            return providerLevel
        }
    }

    private func makeRequest(
        path: String,
        method: String = "POST",
        body: Data? = nil,
        accept: String = "application/json",
        attemptId: String? = nil
    ) throws -> URLRequest {
        let url = try Self.endpointURL(baseURL: baseURL, path: path)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 180
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue(accept, forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        if let attemptId, !attemptId.isEmpty {
            req.setValue(attemptId, forHTTPHeaderField: "Idempotency-Key")
        }
        return req
    }

    // MARK: - 流式

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await runStream(request, continuation: continuation)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func runStream(
        _ request: LLMRequest,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async {
        await LLMHTTPTransport.runStream(continuation: continuation) {
            var req = request
            req.stream = true
            let body = Self.requestBody(
                for: req,
                providerLevel: provider.effectiveThinkingLevel,
                offStyle: provider.effectiveReasoningOffStyle
            )
            let urlRequest = try makeRequest(
                path: "/responses",
                body: body,
                accept: "text/event-stream",
                attemptId: req.attemptId
            )
            let bytes = try await LLMHTTPTransport.openBytes(urlRequest, session: session)
            try await consumeStream(bytes, request: req, continuation: continuation)
        }
    }

    private func consumeStream(
        _ bytes: URLSession.AsyncBytes,
        request: LLMRequest,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        var splitter = ThinkTagStreamSplitter()
        var emittedAnything = false
        var finishReason: String?
        var accumulatedOutput = ""
        var accumulatedReasoning = ""
        var reportedInputTokens: Int?
        var reportedOutputTokens: Int?
        var reportedTotalTokens: Int?

        defer {
            let total = LLMTokenUsage.resolveTotal(
                reportedPrompt: reportedInputTokens,
                reportedCompletion: reportedOutputTokens,
                reportedTotal: reportedTotalTokens,
                request: request,
                outputText: accumulatedOutput,
                reasoningText: accumulatedReasoning,
                emittedAnything: emittedAnything
            )
            if total > 0 {
                onUsage?(total)
            }
        }

        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload.isEmpty { continue }
            if payload == "[DONE]" { break }

            let obj: [String: Any]? = autoreleasepool {
                guard let data = payload.data(using: .utf8) else { return nil }
                return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
            guard let obj, let eventType = obj["type"] as? String else { continue }

            switch eventType {
            case "response.output_text.delta":
                if let delta = obj["delta"] as? String, !delta.isEmpty {
                    emittedAnything = true
                    for event in splitter.push(delta) {
                        switch event {
                        case .delta(let text):
                            accumulatedOutput += text
                        case .reasoning(let text):
                            accumulatedReasoning += text
                        case .finished:
                            break
                        }
                        continuation.yield(event)
                    }
                }

            case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
                if let delta = obj["delta"] as? String, !delta.isEmpty {
                    emittedAnything = true
                    accumulatedReasoning += delta
                    continuation.yield(.reasoning(delta))
                }

            case "response.completed", "response.incomplete":
                if let response = obj["response"] as? [String: Any] {
                    if let incomplete = response["incomplete_details"] as? [String: Any],
                       let reason = incomplete["reason"] as? String,
                       !reason.isEmpty {
                        finishReason = reason
                    } else if let status = response["status"] as? String, !status.isEmpty {
                        finishReason = status == "completed" ? "stop" : status
                    }
                    if let usage = response["usage"] as? [String: Any] {
                        reportedInputTokens = usage["input_tokens"] as? Int
                        reportedOutputTokens = usage["output_tokens"] as? Int
                        reportedTotalTokens = usage["total_tokens"] as? Int
                    }
                }

            case "response.failed":
                let detail = Self.extractErrorDetail(from: obj["response"] as? [String: Any] ?? obj)
                throw LLMError.streamError(detail: detail)

            case "error":
                let detail = Self.extractErrorDetail(from: obj)
                throw LLMError.streamError(detail: detail)

            default:
                break
            }
        }

        for event in splitter.finish() {
            switch event {
            case .delta(let text):
                accumulatedOutput += text
            case .reasoning(let text):
                accumulatedReasoning += text
            case .finished:
                break
            }
            continuation.yield(event)
        }

        if request.failOnLength, finishReason == "max_output_tokens" {
            throw LLMError.truncated(detail: "输出触及 max_output_tokens 上限被截断")
        }
        if !emittedAnything {
            throw LLMError.emptyResponse(detail: "Responses API 未返回任何内容")
        }
        continuation.yield(.finished(reason: finishReason))
        continuation.finish()
    }

    // MARK: - 非流式

    func complete(_ request: LLMRequest) async throws -> String {
        let parsed = try await performComplete(request)
        if request.failOnLength, parsed.incompleteReason == "max_output_tokens" {
            throw LLMError.truncated(detail: "输出触及 max_output_tokens 上限被截断")
        }
        if parsed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LLMError.emptyResponse(detail: "Responses API 返回空内容")
        }
        return parsed.text
    }

    func completeToolCall(_ request: LLMRequest) async throws -> [LLMToolCall] {
        let parsed = try await performComplete(request)
        if request.failOnLength, parsed.incompleteReason == "max_output_tokens" {
            throw LLMError.truncated(detail: "工具调用输出被截断")
        }
        return parsed.toolCalls
    }

    private struct CompletedResponse {
        var text: String
        var toolCalls: [LLMToolCall]
        var incompleteReason: String?
    }

    private func performComplete(_ request: LLMRequest) async throws -> CompletedResponse {
        var req = request
        req.stream = false
        let body = Self.requestBody(
            for: req,
            providerLevel: provider.effectiveThinkingLevel,
            offStyle: provider.effectiveReasoningOffStyle
        )
        let urlRequest = try makeRequest(
            path: "/responses",
            body: body,
            attemptId: req.attemptId
        )
        let (data, _) = try await LLMHTTPTransport.performData(urlRequest, session: session)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.decoding("无法解析 Responses API 返回 JSON")
        }
        if let err = root["error"], !(err is NSNull) {
            throw LLMError.streamError(detail: Self.extractErrorDetail(from: root))
        }

        var textParts: [String] = []
        var toolCalls: [LLMToolCall] = []

        if let outputItems = root["output"] as? [[String: Any]] {
            for item in outputItems {
                let type = item["type"] as? String ?? ""
                if type == "message", let content = item["content"] as? [[String: Any]] {
                    for part in content {
                        let partType = part["type"] as? String ?? ""
                        if (partType == "output_text" || partType == "text"),
                           let text = part["text"] as? String, !text.isEmpty {
                            textParts.append(text)
                        }
                    }
                } else if type == "function_call" {
                    let name = (item["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { continue }
                    let callID = (item["call_id"] as? String) ?? (item["id"] as? String) ?? UUID().uuidString
                    let args = item["arguments"] as? String ?? "{}"
                    toolCalls.append(LLMToolCall(id: callID, functionName: name, arguments: args))
                }
            }
        }
        if textParts.isEmpty, let directText = root["output_text"] as? String, !directText.isEmpty {
            textParts.append(directText)
        }

        let joinedText = ThinkTagStreamSplitter.stripThinkTags(from: textParts.joined()).prose
        let incompleteReason = (root["incomplete_details"] as? [String: Any])?["reason"] as? String

        if let usage = root["usage"] as? [String: Any] {
            let inputTokens = usage["input_tokens"] as? Int
            let outputTokens = usage["output_tokens"] as? Int
            let totalTokens = usage["total_tokens"] as? Int
            let resolved = LLMTokenUsage.resolveTotal(
                reportedPrompt: inputTokens,
                reportedCompletion: outputTokens,
                reportedTotal: totalTokens,
                request: req,
                outputText: joinedText,
                toolCalls: toolCalls,
                emittedAnything: !joinedText.isEmpty || !toolCalls.isEmpty
            )
            if resolved > 0 {
                onUsage?(resolved)
            }
        }

        return CompletedResponse(
            text: joinedText,
            toolCalls: toolCalls,
            incompleteReason: incompleteReason
        )
    }

    // MARK: - 模型列表与连通测试

    func listModels() async throws -> [String] {
        let urlRequest = try makeRequest(path: "/models", method: "GET")
        let (data, _) = try await LLMHTTPTransport.performData(urlRequest, session: session)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            throw LLMError.decoding("无法解析模型列表")
        }
        return list.compactMap { $0["id"] as? String }.sorted()
    }

    func testConnection() async throws {
        let model = provider.resolvedModel
        if model.isEmpty {
            _ = try await listModels()
            return
        }
        let probe = LLMRequest(
            model: model,
            messages: [.user("ping")],
            stream: false,
            temperature: 0,
            maxTokens: 16,
            thinking: false
        )
        _ = try await performComplete(probe)
    }

    private static func extractErrorDetail(from object: [String: Any]) -> String {
        if let err = object["error"] as? [String: Any] {
            if let message = err["message"] as? String, !message.isEmpty {
                return message
            }
            if let code = err["code"] as? String, !code.isEmpty {
                return code
            }
        }
        if let message = object["message"] as? String, !message.isEmpty {
            return message
        }
        return "Responses API 返回错误"
    }
}
