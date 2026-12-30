import Foundation

struct OpenAIClient {
    /// The full request for one call. `stream` adds the provider's streaming switches and nothing else.
    /// `keyOptional`: a loopback endpoint that takes no key (#239); no Authorization is sent.
    static func makeURLRequest(request: GeminiRequest, model: String, apiKey: String, baseURL: String = "", stream: Bool,
                               keyOptional: Bool = false) throws -> URLRequest {
        guard !apiKey.isEmpty || keyOptional else {
            throw URLError(.userAuthenticationRequired)
        }
        // A custom endpoint may parse special tokens out of content (`EndpointSpecialTokens`): what this request sends
        // there has each spelling broken, and nothing else.
        let tokensGuarded = EndpointSpecialTokens.applies(baseURL: baseURL)
        func sent(_ text: String) -> String { tokensGuarded ? EndpointSpecialTokens.neutralize(text) : text }
        func sent(_ object: [String: JSONValue]) -> [String: JSONValue] {
            tokensGuarded ? object.mapValues { EndpointSpecialTokens.neutralize($0) } : object
        }
        // A declaration's prose (an MCP server writes its own), never a name, type or enum value the model must send back
        // exactly (dev-2's #1952 review).
        func sentSchema(_ value: Any) -> Any {
            guard tokensGuarded else { return value }
            if let object = value as? [String: Any] {
                return Dictionary(uniqueKeysWithValues: object.map { key, inner in
                    // A property *named* `description` is a schema, not prose (dev-1's review): recurse into it.
                    (key, key == "description" ? (inner as? String).map(sent) ?? sentSchema(inner) : sentSchema(inner))
                })
            }
            if let array = value as? [Any] { return array.map(sentSchema) }
            return value
        }
        
        var openAIMessages: [[String: Any]] = []
        
        if let sysInst = request.systemInstruction, let text = sysInst.parts.first?.text {
            openAIMessages.append([
                "role": "system",
                "content": sent(text)
            ])
        }
        
        var callIdCounter = 0
        var pendingIdsForName: [String: [String]] = [:]
        
        for content in request.contents {
            let role = content.role == "model" ? "assistant" : "user"
            var message: [String: Any] = ["role": role]
            var textParts = [String]()
            var messageContentBlocks = [[String: Any]]()
            var hasInlineData = false
            var toolCalls = [[String: Any]]()
            var toolResponses = [[String: Any]]()
            
            var reasoningContent: String? = nil
            
            for part in content.parts {
                if let r = part.thought_signature ?? part.thoughtSignature, !r.isEmpty {
                    reasoningContent = r
                }
                
                if let text = part.text.map(sent) {
                    textParts.append(text)
                    messageContentBlocks.append(["type": "text", "text": text])
                }
                if let inline = part.inlineData {
                    hasInlineData = true
                    messageContentBlocks.append([
                        "type": "image_url",
                        "image_url": ["url": "data:\(inline.mimeType);base64,\(inline.data)"]
                    ])
                }
                if let fc = part.functionCall {
                    let id = fc.id ?? "call_\(fc.name)_\(callIdCounter)"
                    callIdCounter += 1
                    pendingIdsForName[fc.name, default: []].append(id)
                    let argsData = try? JSONSerialization.data(withJSONObject: sent(fc.args).mapValues { $0.anyValue }, options: [.sortedKeys])
                    let argsString = String(data: argsData ?? Data(), encoding: .utf8) ?? "{}"
                    
                    toolCalls.append([
                        "id": id,
                        "type": "function",
                        "function": [
                            "name": fc.name,
                            "arguments": argsString
                        ]
                    ])
                } else if let fr = part.functionResponse {
                    let id: String
                    if let existingId = fr.id {
                        id = existingId
                    } else if var pending = pendingIdsForName[fr.name], !pending.isEmpty {
                        id = pending.removeFirst()
                        pendingIdsForName[fr.name] = pending
                    } else {
                        id = "call_\(fr.name)_0" // Fallback if no ID is provided
                    }
                    let respData = try? JSONSerialization.data(withJSONObject: sent(fr.response).mapValues { $0.anyValue }, options: [.sortedKeys])
                    let respString = String(data: respData ?? Data(), encoding: .utf8) ?? "{}"
                    
                    toolResponses.append([
                        "role": "tool",
                        "tool_call_id": id,
                        "name": fr.name,
                        "content": respString
                    ])
                }
            }
            
            if hasInlineData {
                message["content"] = messageContentBlocks
            } else if !textParts.isEmpty {
                message["content"] = textParts.joined(separator: "\n")
            } else if toolCalls.isEmpty && toolResponses.isEmpty {
                message["content"] = ""
            }
            
            if let r = reasoningContent {
                message["reasoning_content"] = sent(r)
            }
            
            if !toolCalls.isEmpty {
                message["tool_calls"] = toolCalls
            }
            
            let hasContent = message["content"] != nil
            let hasToolCalls = message["tool_calls"] != nil
            
            if hasContent || hasToolCalls || toolResponses.isEmpty {
                openAIMessages.append(message)
            }
            
            for tr in toolResponses {
                openAIMessages.append(tr)
            }
        }
        
        // Removed old name-to-last-id fallback logic as we now preserve the real ID from the backend.
        
        var body: [String: Any] = [
            "model": model,
            "messages": openAIMessages
        ]
        // 5c §0.9: one request field that routes calls sharing a prefix to the same cache
        // (`IrisEngine.promptCacheKey` decides what shares one).
        if let key = request.cacheHints?.promptCacheKey, !key.isEmpty {
            body["prompt_cache_key"] = ConversationReader.utf8Prefix(key, maxBytes: 64)
        }
        
        // #1020: the tier's reasoning effort; `LLMClient` sets it for the direct OpenAI route only.
        if let effort = request.reasoningEffort, !effort.isEmpty { body["reasoning_effort"] = effort }

        if let tools = request.tools, let fds = tools.first?.functionDeclarations {
            var openAITools = [[String: Any]]()
            for fd in fds {
                openAITools.append([
                    "type": "function",
                    "function": [
                        "name": fd.name,
                        "description": sent(fd.description),
                        "parameters": sentSchema(parameters(of: fd))
                    ]
                ])
            }
            if !openAITools.isEmpty {
                body["tools"] = openAITools
            }
        }
        
        if stream {
            body["stream"] = true
            body["stream_options"] = ["include_usage": true]
        }

        var endpointUrl = "https://api.openai.com/v1/chat/completions"
        if !baseURL.isEmpty {
            if baseURL.hasSuffix("/chat/completions") {
                endpointUrl = baseURL
            } else {
                let trimmed = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                endpointUrl = "\(trimmed)/chat/completions"
            }
        }
        
        guard let url = URL(string: endpointUrl) else {
            throw APIError(message: "Invalid baseURL configuration: \(endpointUrl)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        if !apiKey.isEmpty { urlRequest.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        urlRequest.addValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        LLMRequestPolicy.apply(to: &urlRequest)
        return urlRequest
    }

    /// A declaration's JSON schema with its types lower-cased, as both OpenAI endpoints take it.
    static func parameters(of fd: FunctionDeclaration) -> [String: Any] {
        var parameters: [String: Any] = ["type": "object", "properties": [:] as [String: Any]]
        if let schema = fd.parameters {
            let schemaEncoder = JSONEncoder()
            schemaEncoder.outputFormatting = [.sortedKeys]
            let schemaData = try? schemaEncoder.encode(schema)
            if var dict = try? JSONSerialization.jsonObject(with: schemaData ?? Data()) as? [String: Any] {
                func lowerCaseTypes(_ dictionary: inout [String: Any]) {
                    if let type = dictionary["type"] as? String {
                        dictionary["type"] = type.lowercased()
                    }
                    if var properties = dictionary["properties"] as? [String: [String: Any]] {
                        for (k, var v) in properties {
                            lowerCaseTypes(&v)
                            properties[k] = v
                        }
                        dictionary["properties"] = properties
                    }
                    if var items = dictionary["items"] as? [String: Any] {
                        lowerCaseTypes(&items)
                        dictionary["items"] = items
                    }
                }

                lowerCaseTypes(&dict)
                parameters = dict
            }
        }
        return parameters
    }

    /// One streamed call: the same request with the streaming switches on, mapped to stream events.
    /// `label` names the provider in errors; `session` is a routed endpoint's no-redirect one.
    static func streamContent(request: GeminiRequest, model: String, apiKey: String, baseURL: String = "",
                              label: String = "OpenAI", session: URLSession = .shared,
                              keyOptional: Bool = false) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        LLMStreaming.stream(provider: label, mapper: OpenAIStreamMapper(restoresSpecialTokens: EndpointSpecialTokens.applies(baseURL: baseURL)),
                            session: session, redacting: [apiKey]) {
            try makeURLRequest(request: request, model: model, apiKey: apiKey, baseURL: baseURL, stream: true, keyOptional: keyOptional)
        }
    }

    static func generateContent(request: GeminiRequest, model: String, apiKey: String, baseURL: String = "",
                                label: String = "OpenAI", session: URLSession = .shared,
                                keyOptional: Bool = false) async throws -> GeminiResponse {
        let urlRequest = try makeURLRequest(request: request, model: model, apiKey: apiKey, baseURL: baseURL, stream: false,
                                            keyOptional: keyOptional)
        let (rawData, response) = try await session.data(for: urlRequest)
        
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError(message: "Invalid response from \(label) API")
        }
        
        if httpResponse.statusCode != 200 {
            // A provider can echo the key it was sent (#239).
            let data = SecretScrub.scrub(rawData, [apiKey])
            print("API Error (\(httpResponse.statusCode)): \(String(data: data, encoding: .utf8) ?? "<non-utf8 body>")")
            throw APIError.http(provider: label, statusCode: httpResponse.statusCode, body: data,
                                headers: httpResponse.allHeaderFields)
        }
        
        // Parse OpenAI response back to GeminiResponse
        let json = try JSONSerialization.jsonObject(with: rawData) as? [String: Any] ?? [:]
        return try parseResponse(json, restoresSpecialTokens: EndpointSpecialTokens.applies(baseURL: baseURL))
    }

    /// OpenAI's non-stream Chat Completions response back to `GeminiResponse`.
    /// `restoresSpecialTokens`: the request went to a custom endpoint, so its reply text and call arguments have
    /// `EndpointSpecialTokens`' joiner taken back out before anything stores or runs them.
    static func parseResponse(_ json: [String: Any], restoresSpecialTokens: Bool = false) throws -> GeminiResponse {
        func received(_ text: String) -> String { restoresSpecialTokens ? EndpointSpecialTokens.restore(text) : text }
        var geminiResponse = GeminiResponse()
        geminiResponse.candidates = []

        if let choices = json["choices"] as? [[String: Any]], let first = choices.first, let msg = first["message"] as? [String: Any] {
            var content = Content(role: "model", parts: [])
            
            let reasoning = msg["reasoning_content"] as? String
            
            if let text = (msg["content"] as? String).map(received), !text.isEmpty {
                content.parts.append(Part(text: text, functionCall: nil, functionResponse: nil, thought_signature: reasoning, thoughtSignature: reasoning))
            }
            
            if let toolCalls = msg["tool_calls"] as? [[String: Any]] {
                for call in toolCalls {
                    if let f = call["function"] as? [String: Any], let name = f["name"] as? String, let id = call["id"] as? String, let argsStr = f["arguments"] as? String {
                        var argsDict = (try? JSONDecoder().decode([String: JSONValue].self, from: argsStr.data(using: .utf8) ?? Data())) ?? [:]
                        if restoresSpecialTokens { argsDict = argsDict.mapValues { EndpointSpecialTokens.restore($0) } }
                        content.parts.append(Part(text: nil, functionCall: FunctionCall(name: name, args: argsDict, id: id, thought_signature: reasoning, thoughtSignature: reasoning), functionResponse: nil, thought_signature: reasoning, thoughtSignature: reasoning))
                    }
                }
            }
            
            if content.parts.isEmpty {
                // If OpenAI returns content: null and no tool calls, it results in an empty candidate.
                // We add an explicit error message part so the agent loop doesn't just exit silently.
                content.parts.append(Part(text: "Error: The model returned an empty response.", functionCall: nil, functionResponse: nil, thought_signature: nil, thoughtSignature: nil))
            }
            
            geminiResponse.candidates?.append(Candidate(content: content))
        }
        
        if let usage = json["usage"] as? [String: Any] {
            let cacheRead = (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
            geminiResponse.usageMetadata = UsageMetadata(
                promptTokenCount: usage["prompt_tokens"] as? Int,
                candidatesTokenCount: usage["completion_tokens"] as? Int,
                totalTokenCount: usage["total_tokens"] as? Int,
                cacheReadTokens: cacheRead,
                cacheWriteTokens: nil
            )
        }

        return geminiResponse
    }
}
