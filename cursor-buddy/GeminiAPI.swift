//
//  GeminiAPI.swift
//  Google Gemini API Implementation
//

import Foundation

/// Google Gemini API helper for screen-aware responses through the native
/// Gemini generateContent / streamGenerateContent REST endpoints.
class GeminiAPI {
    static let defaultBaseURL = "https://generativelanguage.googleapis.com"

    private var apiKey: String?
    private let baseURL: String
    var model: String
    var maxOutputTokens: Int
    private let session: URLSession

    init(
        apiKey: String?,
        model: String = OpenClickyModelCatalog.defaultGeminiResponseModelID,
        maxOutputTokens: Int = 65_536,
        baseURL: String = GeminiAPI.defaultBaseURL
    ) {
        self.apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseURL = Self.normalizedBaseURL(baseURL)
        self.model = model
        self.maxOutputTokens = maxOutputTokens

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = true
        config.urlCache = nil
        config.httpCookieStorage = nil
        self.session = URLSession(configuration: config)
    }

    func setAPIKey(_ apiKey: String?) {
        self.apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func analyzeImage(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)] = [],
        userPrompt: String
    ) async throws -> (text: String, duration: TimeInterval) {
        let startTime = Date()

        guard let apiKey, !apiKey.isEmpty else {
            if Self.resolvedAgyExecutable() != nil {
                return try await analyzeWithAgyHeadless(
                    images: images,
                    systemPrompt: systemPrompt,
                    conversationHistory: conversationHistory,
                    userPrompt: userPrompt
                )
            }
            throw NSError(
                domain: "GeminiAPI",
                code: -1000,
                userInfo: [NSLocalizedDescriptionKey: "Gemini is not configured. Install Antigravity CLI (agy-fleet/agy) for headless Ultra routing, or set a Gemini API key in Settings."]
            )
        }

        let apiURL = try Self.endpointURL(baseURL: baseURL, model: model, stream: false)
        var request = URLRequest(url: apiURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body = Self.makeRequestBody(
            images: images,
            systemPrompt: systemPrompt,
            conversationHistory: conversationHistory,
            userPrompt: userPrompt,
            maxOutputTokens: maxOutputTokens
        )
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        request.httpBody = bodyData
        let payloadMB = Double(bodyData.count) / 1_048_576.0
        print("Gemini request: \(String(format: "%.1f", payloadMB))MB, \(images.count) image(s), model=\(model), url=\(apiURL.absoluteString)")

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            let responseString = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NSError(
                domain: "GeminiAPI",
                code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                userInfo: [NSLocalizedDescriptionKey: "Gemini API Error: \(responseString)"]
            )
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(
                domain: "GeminiAPI",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini response format."]
            )
        }

        let text = Self.extractText(from: json)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(
                domain: "GeminiAPI",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Gemini returned an empty response."]
            )
        }

        return (text: text, duration: Date().timeIntervalSince(startTime))
    }

    func analyzeImageStreaming(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)] = [],
        userPrompt: String,
        onTextChunk: @MainActor @Sendable (String) -> Void
    ) async throws -> (text: String, duration: TimeInterval) {
        let startTime = Date()

        guard let apiKey, !apiKey.isEmpty else {
            if Self.resolvedAgyExecutable() != nil {
                let result = try await analyzeWithAgyHeadless(
                    images: images,
                    systemPrompt: systemPrompt,
                    conversationHistory: conversationHistory,
                    userPrompt: userPrompt
                )
                let text = result.text
                await MainActor.run {
                    onTextChunk(text)
                }
                return result
            }
            throw NSError(
                domain: "GeminiAPI",
                code: -1000,
                userInfo: [NSLocalizedDescriptionKey: "Gemini is not configured. Install Antigravity CLI (agy-fleet/agy) for headless Ultra routing, or set a Gemini API key in Settings."]
            )
        }

        let apiURL = try Self.endpointURL(baseURL: baseURL, model: model, stream: true)
        var request = URLRequest(url: apiURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let body = Self.makeRequestBody(
            images: images,
            systemPrompt: systemPrompt,
            conversationHistory: conversationHistory,
            userPrompt: userPrompt,
            maxOutputTokens: maxOutputTokens
        )
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        request.httpBody = bodyData
        let payloadMB = Double(bodyData.count) / 1_048_576.0
        print("Gemini streaming request: \(String(format: "%.1f", payloadMB))MB, \(images.count) image(s), model=\(model), url=\(apiURL.absoluteString)")
        OpenClickyMessageLogStore.shared.append(
            lane: "voice",
            direction: "outgoing",
            event: "gemini.streaming.request",
            fields: [
                "model": model,
                "url": apiURL.absoluteString,
                "payloadBytes": bodyData.count,
                "transport": "sse",
                "streamingMethod": "URLSession.bytes",
                "images": images.map {
                    [
                        "label": $0.label,
                        "bytes": $0.data.count
                    ]
                }
            ]
        )

        let (byteStream, response) = try await session.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(
                domain: "GeminiAPI",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid HTTP response from Gemini."]
            )
        }

        let connectedAt = Date()
        let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "unknown"
        OpenClickyMessageLogStore.shared.append(
            lane: "voice",
            direction: "incoming",
            event: "gemini.streaming.connected",
            fields: [
                "model": model,
                "statusCode": httpResponse.statusCode,
                "contentType": contentType,
                "payloadBytes": bodyData.count,
                "connectionLatencyMs": Self.elapsedMilliseconds(from: startTime, to: connectedAt),
                "transport": "sse",
                "streamingMethod": "URLSession.bytes"
            ]
        )

        guard (200...299).contains(httpResponse.statusCode) else {
            var errorBodyChunks: [String] = []
            for try await line in byteStream.lines {
                errorBodyChunks.append(line)
            }
            let errorBody = errorBodyChunks.joined(separator: "\n")
            throw NSError(
                domain: "GeminiAPI",
                code: httpResponse.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Gemini API Error (\(httpResponse.statusCode), content-type: \(contentType)): \(errorBody)"]
            )
        }

        var accumulatedResponseText = ""
        var textDeltaCount = 0
        var firstTextDeltaAt: Date?

        for try await line in byteStream.lines {
            guard line.hasPrefix("data:") else { continue }
            let jsonString = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !jsonString.isEmpty else { continue }
            guard jsonString != "[DONE]" else { break }

            guard let jsonData = jsonString.data(using: .utf8),
                  let eventPayload = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                continue
            }

            if let errorMessage = Self.extractErrorMessage(from: eventPayload) {
                throw NSError(
                    domain: "GeminiAPI",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: errorMessage]
                )
            }

            let textChunk = Self.extractText(from: eventPayload)
            guard !textChunk.isEmpty else { continue }

            textDeltaCount += 1
            if firstTextDeltaAt == nil {
                firstTextDeltaAt = Date()
                OpenClickyMessageLogStore.shared.append(
                    lane: "voice",
                    direction: "incoming",
                    event: "gemini.streaming.first_text_delta",
                    fields: [
                        "model": model,
                        "transport": "sse",
                        "streamingMethod": "URLSession.bytes",
                        "firstTokenLatencyMs": Self.elapsedMilliseconds(from: startTime, to: firstTextDeltaAt!),
                        "connectionToFirstTokenMs": Self.elapsedMilliseconds(from: connectedAt, to: firstTextDeltaAt!),
                        "chunkLength": textChunk.count
                    ]
                )
            }

            accumulatedResponseText += textChunk
            let currentAccumulatedText = accumulatedResponseText
            await MainActor.run {
                onTextChunk(currentAccumulatedText)
            }
        }

        guard !accumulatedResponseText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(
                domain: "GeminiAPI",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Gemini streaming returned an empty response."]
            )
        }

        let duration = Date().timeIntervalSince(startTime)
        OpenClickyMessageLogStore.shared.append(
            lane: "voice",
            direction: "incoming",
            event: "gemini.streaming.response",
            fields: [
                "model": model,
                "duration": duration,
                "durationMs": Self.elapsedMilliseconds(from: startTime, to: Date()),
                "textDeltaCount": textDeltaCount,
                "firstTokenLatencyMs": firstTextDeltaAt.map { Self.elapsedMilliseconds(from: startTime, to: $0) } ?? -1,
                "transport": "sse",
                "streamingMethod": "URLSession.bytes",
                "text": accumulatedResponseText
            ]
        )

        return (text: accumulatedResponseText, duration: duration)
    }

    static func endpointURL(
        baseURL: String = defaultBaseURL,
        model: String,
        stream: Bool
    ) throws -> URL {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty,
              trimmedModel.range(of: #"\A[a-zA-Z0-9._-]+\z"#, options: .regularExpression) != nil else {
            throw NSError(
                domain: "GeminiAPI",
                code: -1001,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini model identifier: \(model)"]
            )
        }

        let normalized = normalizedBaseURL(baseURL)
        let action = stream ? "streamGenerateContent?alt=sse" : "generateContent"
        guard let url = URL(string: "\(normalized)/v1beta/models/\(trimmedModel):\(action)") else {
            throw NSError(
                domain: "GeminiAPI",
                code: -1002,
                userInfo: [NSLocalizedDescriptionKey: "Could not construct Gemini endpoint URL."]
            )
        }
        return url
    }

    static func makeRequestBody(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)],
        userPrompt: String,
        maxOutputTokens: Int
    ) -> [String: Any] {
        var contents: [[String: Any]] = []
        for (userPlaceholder, assistantResponse) in conversationHistory {
            contents.append([
                "role": "user",
                "parts": [["text": userPlaceholder]]
            ])
            contents.append([
                "role": "model",
                "parts": [["text": assistantResponse]]
            ])
        }

        var userParts: [[String: Any]] = []
        for image in images {
            userParts.append(["text": image.label])
            userParts.append([
                "inlineData": [
                    "mimeType": imageMediaType(for: image.data),
                    "data": image.data.base64EncodedString()
                ]
            ])
        }
        userParts.append(["text": userPrompt])

        contents.append([
            "role": "user",
            "parts": userParts
        ])

        var body: [String: Any] = [
            "contents": contents,
            "generationConfig": [
                "maxOutputTokens": maxOutputTokens
            ]
        ]

        if !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["systemInstruction"] = [
                "parts": [["text": systemPrompt]]
            ]
        }

        return body
    }

    static func extractText(from json: [String: Any]) -> String {
        guard let candidates = json["candidates"] as? [[String: Any]],
              let firstCandidate = candidates.first,
              let content = firstCandidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            return ""
        }

        var textParts: [String] = []
        for part in parts {
            // Gemini 2.5 models can emit thinking parts marked with thought: true.
            // Skip internal reasoning so only the visible response is spoken or shown.
            if (part["thought"] as? Bool) == true {
                continue
            }
            if let text = part["text"] as? String {
                textParts.append(text)
            }
        }
        return textParts.joined()
    }

    static func extractErrorMessage(from json: [String: Any]) -> String? {
        if let error = json["error"] as? [String: Any],
           let message = error["message"] as? String,
           !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return message
        }
        return nil
    }

    static func imageMediaType(for data: Data) -> String {
        if data.count >= 4 {
            let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
            if [UInt8](data.prefix(4)) == pngSignature {
                return "image/png"
            }
        }
        return "image/jpeg"
    }

    private static func normalizedBaseURL(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed.isEmpty ? defaultBaseURL : trimmed
    }

    // MARK: - Headless Antigravity CLI (agy) Ultra Adapter

    static func resolvedAgyExecutable(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        var candidates: [String] = []
        if let override = environment["OPENCLICKY_AGY_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            candidates.append(override)
        }
        let home = NSHomeDirectory()
        candidates.append(contentsOf: [
            "\(home)/.local/bin/agy-fleet",
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy"
        ])
        for path in candidates where fileManager.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    static func ultraModelID(forGeminiModel model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        switch lower {
        case "gemini-2.5-flash", "gemini-flash", "gemini-2.5-flash-latest":
            return "gemini-4-hydrogen-low"
        case "gemini-2.5-pro", "gemini-pro", "gemini-2.5-pro-latest":
            return "gemini-4-hydrogen-medium"
        default:
            if lower.hasPrefix("gemini-4-")
                || lower.hasPrefix("gemini-helium-")
                || lower.hasPrefix("gemini-pro-orchestrator") {
                return trimmed
            }
            return "gemini-4-hydrogen-low"
        }
    }

    static func sanitizedAgyEnvironment(
        from env: [String: String],
        homeDirectory: String = NSHomeDirectory()
    ) -> [String: String] {
        var child = env
        for key in [
            "SSH_CONNECTION",
            "SSH_CLIENT",
            "SSH_TTY",
            "GEMINI_API_KEY",
            "GOOGLE_API_KEY",
            "GOOGLE_GENAI_USE_VERTEXAI"
        ] {
            child.removeValue(forKey: key)
        }
        let localBin = "\(homeDirectory)/.local/bin"
        let currentPath = child["PATH"] ?? "/usr/bin:/bin"
        let segments = currentPath.split(separator: ":").map(String.init)
        if !segments.contains(localBin) {
            child["PATH"] = "\(localBin):\(currentPath)"
        }
        return child
    }

    static func buildAgyPrompt(
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)],
        userPrompt: String,
        imageCount: Int
    ) -> String {
        var sections: [String] = [
            "Give a concise spoken answer. Do not use tools or create files. Answer in this message only."
        ]

        let trimmedSystem = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSystem.isEmpty {
            sections.append("SYSTEM INSTRUCTIONS:\n\(trimmedSystem)")
        }

        if !conversationHistory.isEmpty {
            var historyLines: [String] = ["CONVERSATION HISTORY:"]
            for (userText, assistantText) in conversationHistory {
                historyLines.append("User: \(userText)")
                historyLines.append("Assistant: \(assistantText)")
            }
            sections.append(historyLines.joined(separator: "\n"))
        }

        if imageCount > 0 {
            sections.append("NOTE: \(imageCount) screenshot(s) were attached by the user, but screenshots are omitted on the agy headless text path. Do not invent or guess visual details; say plainly if you cannot see the screen.")
        }

        sections.append("USER:\n\(userPrompt)")
        return sections.joined(separator: "\n\n")
    }

    static func parseAgyJSONResponse(_ stdout: String) throws -> String {
        let lines = stdout.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let jsonLine = lines.reversed().first(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") }),
              let data = jsonLine.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(
                domain: "GeminiAPI",
                code: -1002,
                userInfo: [NSLocalizedDescriptionKey: "agy headless returned no valid JSON response."]
            )
        }

        let status = json["status"] as? String ?? "error"
        guard status == "SUCCESS" else {
            let errorDetail = String((json["error"] as? String ?? "unknown error").prefix(200))
            throw NSError(
                domain: "GeminiAPI",
                code: -1002,
                userInfo: [NSLocalizedDescriptionKey: "agy headless failed (\(status)): \(errorDetail)"]
            )
        }

        let response = (json["response"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !response.isEmpty else {
            throw NSError(
                domain: "GeminiAPI",
                code: -1002,
                userInfo: [NSLocalizedDescriptionKey: "agy headless returned an empty response."]
            )
        }
        return response
    }

    private func analyzeWithAgyHeadless(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)],
        userPrompt: String
    ) async throws -> (text: String, duration: TimeInterval) {
        let startTime = Date()
        guard let agyExecutable = Self.resolvedAgyExecutable() else {
            throw NSError(
                domain: "GeminiAPI",
                code: -1000,
                userInfo: [NSLocalizedDescriptionKey: "Antigravity CLI (agy-fleet/agy) not found for headless Ultra routing."]
            )
        }

        let ultraModel = Self.ultraModelID(forGeminiModel: model)
        let prompt = Self.buildAgyPrompt(
            systemPrompt: systemPrompt,
            conversationHistory: conversationHistory,
            userPrompt: userPrompt,
            imageCount: images.count
        )
        let workDir = URL(fileURLWithPath: "\(NSHomeDirectory())/.m3ta-os/openclicky/agy-work", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let childEnv = Self.sanitizedAgyEnvironment(from: ProcessInfo.processInfo.environment)
        OpenClickyMessageLogStore.shared.append(
            lane: "voice",
            direction: "outgoing",
            event: "gemini.agy_headless.request",
            fields: [
                "model": model,
                "ultraModel": ultraModel,
                "imageCount": images.count,
                "transport": "agy_headless"
            ]
        )

        let (stdoutText, stderrText, exitStatus): (String, String, Int32) = try await Task.detached(priority: .userInitiated) {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = agyExecutable
                process.arguments = [
                    "--model", ultraModel,
                    "--sandbox",
                    "--disable-slash-commands",
                    "--output-format", "json",
                    "--print-timeout", "120s",
                    "-p", prompt
                ]
                process.environment = childEnv
                process.currentDirectoryURL = workDir

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let drainGroup = DispatchGroup()
                var outData = Data()
                var errData = Data()

                drainGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    drainGroup.leave()
                }

                drainGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    drainGroup.leave()
                }

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                process.waitUntilExit()
                drainGroup.wait()

                let outStr = String(data: outData, encoding: .utf8) ?? ""
                let errStr = String(data: errData, encoding: .utf8) ?? ""
                continuation.resume(returning: (outStr, errStr, process.terminationStatus))
            }
        }.value

        let text: String
        do {
            text = try Self.parseAgyJSONResponse(stdoutText)
        } catch {
            if exitStatus != 0, !stderrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let detail = String(stderrText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
                throw NSError(
                    domain: "GeminiAPI",
                    code: Int(exitStatus),
                    userInfo: [NSLocalizedDescriptionKey: "agy headless exited \(exitStatus): \(detail)"]
                )
            }
            throw error
        }

        let duration = Date().timeIntervalSince(startTime)
        OpenClickyMessageLogStore.shared.append(
            lane: "voice",
            direction: "incoming",
            event: "gemini.agy_headless.response",
            fields: [
                "model": model,
                "ultraModel": ultraModel,
                "duration": duration,
                "durationMs": Self.elapsedMilliseconds(from: startTime, to: Date()),
                "responseLength": text.count,
                "transport": "agy_headless"
            ]
        )

        return (text: text, duration: duration)
    }

    private static func elapsedMilliseconds(from start: Date, to end: Date) -> Int {
        max(0, Int((end.timeIntervalSince(start) * 1000).rounded()))
    }
}
