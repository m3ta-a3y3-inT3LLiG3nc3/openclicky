#!/usr/bin/env bash
# Compile and run unit + live-loopback tests for OpenClicky's Freefall (:8766) &
# Qu3bii (:9700) integration against shipped sources:
# - cursor-buddy/ClickyCodexConfigTemplate.swift
# - cursor-buddy/FreefallBridgeClient.swift
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${TMPDIR:-/tmp}/openclicky-freefall-bridge-tests-$$"
mkdir -p "$OUT"
trap 'rm -rf "$OUT"' EXIT

SDK="$(xcrun --show-sdk-path --sdk macosx)"
TARGET="arm64-apple-macos15.0"

cat > "$OUT/AppBundleConfigurationStub.swift" <<'SWIFT'
import Foundation

nonisolated enum AppBundleConfiguration {
    static func openAIAPIKey() -> String? { nil }
    static func anthropicAPIKey() -> String? { nil }
}
SWIFT

cat > "$OUT/main.swift" <<'SWIFT'
import Darwin
import Foundation

var failures = 0
func expect(_ cond: @autoclosure () -> Bool, _ msg: String) {
    if !cond() {
        print("FAIL: \(msg)")
        failures += 1
    } else {
        print("PASS: \(msg)")
    }
}

// 1. QBAS port 8765 protection & 8766 default
expect(FreefallMCPConfiguration.defaultPort == 8766, "default Freefall port is 8766")
expect(FreefallMCPConfiguration.safePort(8765) == 8766, "QBAS port 8765 is clamped to 8766 in MCP config")
expect(FreefallBridgeClient.safePort(8765) == 8766, "QBAS port 8765 is clamped to 8766 in FreefallBridgeClient")
let bad8765 = FreefallBridgeClient.callUnixSocketSync(socketPath: "/tmp/control-8765.sock", payload: ["op": "tasks"])
if case .failure(let err) = bad8765 {
    expect(err.localizedDescription.contains("8765"), "control-8765.sock is hard-refused")
} else {
    expect(false, "control-8765.sock must fail")
}

// 2. ClickyCodexConfigTemplate renders [mcp_servers.freefall] with FREEFALL_PORT = "8766"
let rendered = ClickyCodexConfigTemplate(
    freefallMCPCommand: "/Users/c0achm3ta/freefall/.venv/bin/freefall",
    freefallMCPPort: 8765 // intentionally pass 8765 to prove clamp -> 8766
).render()
expect(rendered.contains("[mcp_servers.freefall]"), "TOML includes [mcp_servers.freefall]")
expect(rendered.contains("command = \"/Users/c0achm3ta/freefall/.venv/bin/freefall\""), "TOML includes freefall command")
expect(rendered.contains("args = [\"mcp\"]"), "TOML includes args = [\"mcp\"]")
expect(rendered.contains("FREEFALL_PORT = \"8766\""), "TOML clamps FREEFALL_PORT to 8766")
expect(!rendered.contains("FREEFALL_PORT = \"8765\""), "TOML never emits port 8765")

// 3. Voice/chat multi-badge Guide & Stop intent classifier
expect(FreefallBridgeClient.voiceIntent(for: "stop Freefall") == .stop, "stop Freefall matches .stop")
expect(FreefallBridgeClient.voiceIntent(for: "Hey Clicky, clear Freefall guide!") == .stop, "clear Freefall guide matches .stop")
expect(
    FreefallBridgeClient.voiceIntent(for: "Freefall, guide me through Xcode signing settings") == .guide(instruction: "Xcode signing settings"),
    "Freefall prefix guide matches"
)
expect(
    FreefallBridgeClient.voiceIntent(for: "walk me step by step through System Settings") == .guide(instruction: "System Settings"),
    "step by step guide matches"
)
expect(
    FreefallBridgeClient.voiceIntent(for: "walk me through the export dialog with Freefall.") == .guide(instruction: "the export dialog"),
    "trailing with Freefall matches"
)
expect(FreefallBridgeClient.voiceIntent(for: "what time is my next meeting?") == nil, "ordinary question stays nil")

// 4. Mock AF_UNIX server roundtrip
let sockPath = "/tmp/oc-ff-\(getpid()).sock"
unlink(sockPath)
let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
expect(listenFD >= 0, "mock AF_UNIX socket created")
var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(sockPath.utf8CString)
withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
    let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
    for (i, b) in pathBytes.enumerated() { raw[i] = b }
}
let bindRes = withUnsafePointer(to: &addr) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
expect(bindRes == 0 && Darwin.listen(listenFD, 4) == 0, "mock AF_UNIX socket listening")

DispatchQueue.global().async {
    for _ in 0..<2 {
        let clientFD = Darwin.accept(listenFD, nil, nil)
        guard clientFD >= 0 else { break }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.recv(clientFD, &buf, buf.count, 0)
        let text = n > 0 ? String(bytes: buf[0..<n], encoding: .utf8) ?? "" : ""
        let reply: String
        if text.contains("\"tasks\"") {
            reply = "{\"value\":[]}\n"
        } else {
            reply = "{\"value\":{\"seq\":42,\"mode\":\"guide\",\"label\":\"Listening\"}}\n"
        }
        _ = reply.withCString { cstr in Darwin.send(clientFD, cstr, strlen(cstr), 0) }
        Darwin.close(clientFD)
    }
    Darwin.close(listenFD)
    unlink(sockPath)
}

let sem = DispatchSemaphore(value: 0)
Task {
    let mockClient = FreefallBridgeClient(port: 8766, socketPath: sockPath)
    let st = await mockClient.probeStatus()
    expect(st.available && st.appConnected && !st.offline, "mock Freefall status connected")
    expect(st.mode == "guide" && st.seq == 42, "mock Freefall observe metadata parsed")

    // 5. Live loopback probe against running Freefall (:8766) & Qu3bii (:9700) if up on this Mac
    let live = await FreefallBridgeClient.shared.probeStatus()
    print("  live Freefall (:8766): \(live.summaryLabel) seq=\(live.seq ?? -1) qu3bii(:9700)=\(live.qu3biiOnline)")
    sem.signal()
}
_ = sem.wait(timeout: .now() + 10)

if failures == 0 {
    print("\nALL PASSED")
    exit(0)
} else {
    print("\n\(failures) FAILURE(S)")
    exit(1)
}
SWIFT

xcrun swiftc -O -sdk "$SDK" -target "$TARGET" \
  -o "$OUT/freefall_bridge_tests" \
  "$ROOT/cursor-buddy/OpenClickyModelCatalog.swift" \
  "$ROOT/cursor-buddy/CodexRuntimeLocator.swift" \
  "$ROOT/cursor-buddy/ClickyCodexConfigTemplate.swift" \
  "$ROOT/cursor-buddy/FreefallBridgeClient.swift" \
  "$OUT/AppBundleConfigurationStub.swift" \
  "$OUT/main.swift"

exec "$OUT/freefall_bridge_tests"
