//
//  FreefallBridgeClient.swift
//  OpenClicky
//
//  Native bridge connecting OpenClicky to Freefall (:8766 / ~/.freefall/control-8766.sock)
//  and Qu3bii A3Y3 Brain (http://127.0.0.1:9700).
//  Hard invariant: port 8765 is strictly reserved for QBAS approval store and is never touched.
//

import Darwin
import Foundation

nonisolated enum FreefallVoiceIntent: Equatable {
    case stop
    case guide(instruction: String)
}

nonisolated struct FreefallLiveStatus: Equatable {
    var available: Bool
    var appConnected: Bool
    var offline: Bool
    var port: Int
    var socketPath: String
    var mode: String?
    var label: String?
    var seq: Int?
    var activeTaskCount: Int
    var qu3biiOnline: Bool
    var error: String?

    static func unavailable(port: Int = FreefallMCPConfiguration.defaultPort, socketPath: String = "", error: String? = nil) -> FreefallLiveStatus {
        FreefallLiveStatus(
            available: false,
            appConnected: false,
            offline: true,
            port: port,
            socketPath: socketPath,
            mode: nil,
            label: nil,
            seq: nil,
            activeTaskCount: 0,
            qu3biiOnline: false,
            error: error
        )
    }

    var summaryLabel: String {
        if !available {
            return "Freefall :\(port) offline"
        }
        if !appConnected || offline {
            return "Freefall :\(port) brain up (app idle)"
        }
        let m = mode ?? "guide"
        if activeTaskCount > 0 {
            return "Freefall :\(port) · \(m) (\(activeTaskCount) active)"
        }
        return "Freefall :\(port) · \(m) ready"
    }
}

nonisolated final class FreefallBridgeClient {
    static let shared = FreefallBridgeClient()

    static let defaultPort = 8766
    static let qbasReservedPort = 8765
    static let defaultQu3biiBaseURL = URL(string: "http://127.0.0.1:9700")!

    let port: Int
    let socketPath: String
    let qu3biiBaseURL: URL

    init(
        port: Int = FreefallBridgeClient.defaultPort,
        socketPath: String? = nil,
        qu3biiBaseURL: URL = FreefallBridgeClient.defaultQu3biiBaseURL,
        homeDirectory: String = NSHomeDirectory()
    ) {
        let safe = FreefallBridgeClient.safePort(port)
        self.port = safe
        self.socketPath = socketPath ?? "\(homeDirectory)/.freefall/control-\(safe).sock"
        self.qu3biiBaseURL = qu3biiBaseURL
    }

    /// Never permit QBAS port 8765; clamp any invalid or 8765 value to 8766.
    static func safePort(_ requested: Int) -> Int {
        if requested == qbasReservedPort || requested < 1 || requested > 65535 {
            return defaultPort
        }
        return requested
    }

    // MARK: - Voice & Chat Multi-Badge Guide / Stop Intent Classification

    private static let stopPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(?:(?:please|hey|ok|okay|clicky|openclicky|qu3bii|qb)\s*[,\s]+)*(?:(?:stop|abort|cancel|clear|halt)\s+freefall(?:\s+guide)?|freefall\s+stop)\b[\s.!]*$"#,
        options: [.caseInsensitive]
    )

    private static let guidePatterns: [NSRegularExpression] = [
        #"^(?:(?:please|hey|clicky|openclicky)\s*[,\s]+)*freefall[\s,:]+(?:please\s+)?(?:guide\s+me\s+(?:through|on|to)|walk\s+me\s+through|point\s+(?:to|at|out)|show\s+me(?:\s+where)?)\s+([\s\S]+)$"#,
        #"^(?:(?:please|hey|clicky|openclicky)\s*[,\s]+)*(?:guide\s+me\s+step\s+by\s+step\s+(?:through|on|to)|walk\s+me\s+step\s+by\s+step\s+through|show\s+numbered\s+(?:steps|badges)\s+(?:for|to|on))\s+([\s\S]+)$"#,
        #"^(?:(?:please|hey|clicky|openclicky)\s*[,\s]+)*(?:guide\s+me\s+through|walk\s+me\s+through)\s+([\s\S]+?)\s+with\s+freefall[\s.!]*$"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func voiceIntent(for transcript: String) -> FreefallVoiceIntent? {
        let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let fullRange = NSRange(clean.startIndex..<clean.endIndex, in: clean)

        if let stopPattern, stopPattern.firstMatch(in: clean, options: [], range: fullRange) != nil {
            return .stop
        }

        for regex in guidePatterns {
            if let match = regex.firstMatch(in: clean, options: [], range: fullRange),
               match.numberOfRanges > 1,
               let range = Range(match.range(at: 1), in: clean) {
                let instruction = String(clean[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !instruction.isEmpty {
                    return .guide(instruction: String(instruction.prefix(1500)))
                }
            }
        }
        return nil
    }

    // MARK: - Async Operations

    func probeStatus() async -> FreefallLiveStatus {
        async let qbOk = probeQu3biiHealth()
        let tasksReply = await callUnixSocketAsync(payload: ["op": "tasks"], timeoutMs: 1500)
        let qu3biiOnline = await qbOk

        switch tasksReply {
        case .failure(let err):
            var st = FreefallLiveStatus.unavailable(port: port, socketPath: socketPath, error: err.localizedDescription)
            st.qu3biiOnline = qu3biiOnline
            return st
        case .success(let dict):
            if (dict["offline"] as? Bool) == true {
                return FreefallLiveStatus(
                    available: true,
                    appConnected: false,
                    offline: true,
                    port: port,
                    socketPath: socketPath,
                    mode: nil,
                    label: nil,
                    seq: nil,
                    activeTaskCount: 0,
                    qu3biiOnline: qu3biiOnline,
                    error: nil
                )
            }
            let tasks = dict["value"] as? [[String: Any]] ?? []
            let activeCount = tasks.filter {
                let state = ($0["state"] as? String ?? "").lowercased()
                return state != "done" && state != "stopped"
            }.count

            var mode: String?
            var label: String?
            var seq: Int?
            if case .success(let obsDict) = await callUnixSocketAsync(payload: ["op": "observe"], timeoutMs: 2500),
               let val = obsDict["value"] as? [String: Any] {
                mode = val["mode"] as? String
                label = val["label"] as? String
                seq = val["seq"] as? Int
            }

            return FreefallLiveStatus(
                available: true,
                appConnected: true,
                offline: false,
                port: port,
                socketPath: socketPath,
                mode: mode,
                label: label,
                seq: seq,
                activeTaskCount: activeCount,
                qu3biiOnline: qu3biiOnline,
                error: nil
            )
        }
    }

    /// Trigger a non-acting Freefall v0.3.0 multi-badge Guide task (locked strictly to mode="guide").
    @discardableResult
    func runGuide(text: String) async -> Result<Int?, Error> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(NSError(domain: "FreefallBridgeClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "Guide instruction cannot be empty."]))
        }
        let payload: [String: Any] = [
            "op": "run_task",
            "text": String(trimmed.prefix(1500)),
            "mode": "guide"
        ]
        let reply = await callUnixSocketAsync(payload: payload, timeoutMs: 5000)
        switch reply {
        case .failure(let err):
            return .failure(err)
        case .success(let dict):
            if (dict["offline"] as? Bool) == true {
                return .failure(NSError(domain: "FreefallBridgeClient", code: 503, userInfo: [NSLocalizedDescriptionKey: "Freefall.app is not connected on :\(port)."]))
            }
            if let errMsg = dict["error"] as? String {
                return .failure(NSError(domain: "FreefallBridgeClient", code: 502, userInfo: [NSLocalizedDescriptionKey: errMsg]))
            }
            let val = dict["value"] as? [String: Any]
            let taskID = (val?["task_id"] as? Int) ?? (val?["id"] as? Int)
            return .success(taskID)
        }
    }

    /// Immediately cancel any active Freefall Guide or desktop task on :8766.
    @discardableResult
    func stop() async -> Bool {
        if case .success(let dict) = await callUnixSocketAsync(payload: ["op": "stop"], timeoutMs: 2000) {
            return dict["error"] == nil
        }
        return false
    }

    func probeQu3biiHealth() async -> Bool {
        var req = URLRequest(url: qu3biiBaseURL.appendingPathComponent("health"))
        req.timeoutInterval = 1.5
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return false }
            if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return (obj["ok"] as? Bool) == true
            }
            return false
        } catch {
            return false
        }
    }

    // MARK: - Low-Level Unix Domain Socket Roundtrip (~/.freefall/control-8766.sock)

    private func callUnixSocketAsync(payload: [String: Any], timeoutMs: Int) async -> Result<[String: Any], Error> {
        let path = self.socketPath
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.callUnixSocketSync(socketPath: path, payload: payload, timeoutMs: timeoutMs))
            }
        }
    }

    static func callUnixSocketSync(socketPath: String, payload: [String: Any], timeoutMs: Int = 3000) -> Result<[String: Any], Error> {
        func makeError(_ code: Int, _ msg: String) -> Error {
            NSError(domain: "FreefallBridgeClient", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
        }

        if socketPath.contains("control-\(qbasReservedPort).sock") {
            return .failure(makeError(400, "Refusing QBAS port 8765 socket; Freefall uses 8766."))
        }

        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            return .failure(makeError(400, "Invalid JSON payload for Freefall socket."))
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(makeError(Int(errno), "socket(AF_UNIX) failed"))
        }
        defer { Darwin.close(fd) }

        var tv = timeval(
            tv_sec: timeoutMs / 1000,
            tv_usec: __darwin_suseconds_t((timeoutMs % 1000) * 1000)
        )
        _ = withUnsafePointer(to: &tv) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &tv) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8Path = Array(socketPath.utf8CString)
        let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8Path.count <= maxSunPath else {
            return .failure(makeError(400, "Unix socket path exceeds sun_path limit."))
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            let rawPtr = UnsafeMutableRawPointer(sunPathPtr).assumingMemoryBound(to: CChar.self)
            for (idx, ch) in utf8Path.enumerated() {
                rawPtr[idx] = ch
            }
        }

        let connectResult = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            return .failure(makeError(Int(errno), "Freefall socket unavailable at \(socketPath)"))
        }

        var lineData = bodyData
        lineData.append(0x0A) // '\n'
        let written = lineData.withUnsafeBytes { rawBuf -> Int in
            guard let base = rawBuf.baseAddress else { return -1 }
            return Darwin.send(fd, base, lineData.count, 0)
        }
        guard written == lineData.count else {
            return .failure(makeError(Int(errno), "Failed writing request to Freefall socket."))
        }

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n > 0 {
                responseData.append(chunk, count: n)
                if responseData.contains(0x0A) {
                    break
                }
            } else {
                break
            }
        }

        if let newlineIdx = responseData.firstIndex(of: 0x0A) {
            responseData = responseData.subdata(in: 0..<newlineIdx)
        }
        guard !responseData.isEmpty,
              let parsed = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any] else {
            return .failure(makeError(502, "Invalid or empty response from Freefall socket."))
        }
        return .success(parsed)
    }
}
