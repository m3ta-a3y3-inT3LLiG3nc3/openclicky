import Foundation
import SwiftUI

nonisolated enum ClickyTextRoute: String, CaseIterable {
    case ollama = "Ollama (local)", mlx = "oMLX (local)", gemini = "Gemini (hosted)"
}

private final class ClickyNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

nonisolated enum ClickyTextTransport {
    static func reply(_ route: ClickyTextRoute, model: String, secret: String, prompt: String, allowHosted: Bool = false) async throws -> String {
        func fail(_ message: String) -> NSError { NSError(domain: "OpenClicky.Text", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !model.isEmpty else { throw fail("Enter a model ID and message.") }
        let url: URL
        let body: [String: Any]
        switch route {
        case .ollama, .mlx:
            guard route != .ollama || model == "llama3.1:8b" else { throw fail("Only the verified local Ollama model is enabled.") }
            url = URL(string: route == .ollama ? "http://127.0.0.1:11434/api/chat" : "http://127.0.0.1:8000/v1/chat/completions")!
            body = ["model": model, "stream": false, "messages": [["role": "user", "content": prompt]]]
        case .gemini:
            guard allowHosted, !secret.isEmpty, model.range(of: #"\A[a-zA-Z0-9._-]+\z"#, options: .regularExpression) != nil else { throw fail("Enter a Google model ID and API key, and authorize this hosted request.") }
            url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!
            body = ["contents": [["parts": [["text": prompt]]]]]
        }
        var request = URLRequest(url: url); request.httpMethod = "POST"; request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if route == .mlx && !secret.isEmpty { request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization") }
        if route == .gemini { request.setValue(secret, forHTTPHeaderField: "x-goog-api-key") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil; config.httpCookieStorage = nil; config.urlCache = nil
        if route != .gemini { config.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: config, delegate: ClickyNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw fail("Provider returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0). No fallback used.") }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let text: String?
        switch route {
        case .ollama: text = (json?["message"] as? [String: Any])?["content"] as? String
        case .mlx: text = (((json?["choices"] as? [[String: Any]])?.first?["message"]) as? [String: Any])?["content"] as? String
        case .gemini:
            let content = (json?["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any]
            text = (content?["parts"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
        }
        guard let text, !text.isEmpty else { throw fail("Provider returned no text.") }; return text
    }
}

struct OpenClickyTextProviderPanel: View {
    @State private var route = ClickyTextRoute.ollama
    @State private var model = ""
    @State private var secret = ""
    @State private var prompt = ""
    @State private var result = ""
    @State private var hosted = false
    @State private var busy = false
    var body: some View {
        GroupBox("Text chat • no tools, screen context or fallback") {
            VStack(alignment: .leading) {
                Picker("Provider", selection: $route) { ForEach(ClickyTextRoute.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    .onChange(of: route) { _, _ in model = ""; secret = ""; prompt = ""; result = ""; hosted = false }
                if route == .ollama { Text("llama3.1:8b · 127.0.0.1:11434") } else {
                    TextField("Exact model ID", text: $model)
                    SecureField(route == .mlx ? "oMLX bearer token (session only)" : "Gemini API key (session only)", text: $secret)
                }
                if route == .gemini { Toggle("Allow this hosted request (may incur charges)", isOn: $hosted) }
                TextField("Message", text: $prompt)
                Button(busy ? "Sending…" : "Send text") {
                    let allowed = hosted; hosted = false; busy = true; result = ""
                    Task { defer { busy = false }; do { result = try await ClickyTextTransport.reply(route, model: route == .ollama ? "llama3.1:8b" : model, secret: secret, prompt: prompt, allowHosted: allowed) } catch { result = error.localizedDescription } }
                }.disabled(prompt.isEmpty || (route == .gemini && !hosted))
                if !result.isEmpty { Text(verbatim: result).textSelection(.enabled) }
            }.disabled(busy).padding(6)
        }
    }
}
