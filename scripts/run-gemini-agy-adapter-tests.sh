#!/usr/bin/env bash
# Compile and run pure unit tests for GeminiAPI's headless agy Ultra adapter.
# Avoids xcodebuild (forbidden for day-to-day agent work per AGENTS.md).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${TMPDIR:-/tmp}/openclicky-gemini-agy-tests-$$"
mkdir -p "$OUT"
trap 'rm -rf "$OUT"' EXIT

SDK="$(xcrun --show-sdk-path --sdk macosx)"
TARGET="arm64-apple-macos15.0"

cat > "$OUT/MessageLogStub.swift" <<'SWIFT'
import Foundation

final class OpenClickyMessageLogStore: @unchecked Sendable {
    static let shared = OpenClickyMessageLogStore()
    func append(lane: String, direction: String, event: String, fields: [String: Any] = [:]) {}
}
SWIFT

cat > "$OUT/main.swift" <<'SWIFT'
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

// --- Model mapping ---
expect(GeminiAPI.ultraModelID(forGeminiModel: "gemini-2.5-flash") == "gemini-4-hydrogen-low", "flash maps to hydrogen-low")
expect(GeminiAPI.ultraModelID(forGeminiModel: "gemini-flash") == "gemini-4-hydrogen-low", "flash alias maps to hydrogen-low")
expect(GeminiAPI.ultraModelID(forGeminiModel: "gemini-2.5-pro") == "gemini-4-hydrogen-medium", "pro maps to hydrogen-medium")
expect(GeminiAPI.ultraModelID(forGeminiModel: "gemini-pro") == "gemini-4-hydrogen-medium", "pro alias maps to hydrogen-medium")
expect(GeminiAPI.ultraModelID(forGeminiModel: "gemini-4-neon-high") == "gemini-4-neon-high", "direct gemini-4 model preserved")
expect(GeminiAPI.ultraModelID(forGeminiModel: "gemini-helium-medium") == "gemini-helium-medium", "direct helium model preserved")
expect(GeminiAPI.ultraModelID(forGeminiModel: "gemini-pro-orchestrator-neon") == "gemini-pro-orchestrator-neon", "orchestrator preserved")
expect(GeminiAPI.ultraModelID(forGeminiModel: "unknown-model") == "gemini-4-hydrogen-low", "unknown falls back to hydrogen-low")

// --- Environment sanitization ---
let dirtyEnv: [String: String] = [
    "PATH": "/usr/bin:/bin",
    "HOME": "/Users/test",
    "GEMINI_API_KEY": "should-be-stripped",
    "GOOGLE_API_KEY": "should-be-stripped",
    "GOOGLE_GENAI_USE_VERTEXAI": "1",
    "SSH_CONNECTION": "1.2.3.4 22 5.6.7.8 22",
    "SSH_CLIENT": "1.2.3.4 22 22",
    "SSH_TTY": "/dev/ttys001",
    "LANG": "en_US.UTF-8"
]
let cleanEnv = GeminiAPI.sanitizedAgyEnvironment(from: dirtyEnv, homeDirectory: "/Users/test")
expect(cleanEnv["GEMINI_API_KEY"] == nil, "strips GEMINI_API_KEY")
expect(cleanEnv["GOOGLE_API_KEY"] == nil, "strips GOOGLE_API_KEY")
expect(cleanEnv["GOOGLE_GENAI_USE_VERTEXAI"] == nil, "strips GOOGLE_GENAI_USE_VERTEXAI")
expect(cleanEnv["SSH_CONNECTION"] == nil, "strips SSH_CONNECTION")
expect(cleanEnv["SSH_CLIENT"] == nil, "strips SSH_CLIENT")
expect(cleanEnv["SSH_TTY"] == nil, "strips SSH_TTY")
expect(cleanEnv["LANG"] == "en_US.UTF-8", "preserves unrelated env")
expect(cleanEnv["PATH"]?.hasPrefix("/Users/test/.local/bin:") == true, "prepends ~/.local/bin to PATH")

// --- Prompt builder ---
let promptWithImages = GeminiAPI.buildAgyPrompt(
    systemPrompt: "Be brief.",
    conversationHistory: [("Hi", "Hello")],
    userPrompt: "What is on screen?",
    imageCount: 2
)
expect(promptWithImages.contains("Do not use tools or create files"), "instructs no tools")
expect(promptWithImages.contains("Be brief."), "includes system prompt")
expect(promptWithImages.contains("User: Hi"), "includes history")
expect(promptWithImages.contains("2 screenshot(s)"), "notes omitted screenshots")
expect(promptWithImages.contains("What is on screen?"), "includes user prompt")

let promptTextOnly = GeminiAPI.buildAgyPrompt(
    systemPrompt: "",
    conversationHistory: [],
    userPrompt: "Ping",
    imageCount: 0
)
expect(!promptTextOnly.contains("screenshot(s)"), "omits screenshot note when imageCount == 0")

// --- JSON parser ---
let noisyStdout = """
info: starting agy
{"status":"SUCCESS","response":"  Hello from Ultra  "}
"""
let parsed = try? GeminiAPI.parseAgyJSONResponse(noisyStdout)
expect(parsed == "Hello from Ultra", "parses last JSON line with SUCCESS")

let failedStdout = "{\"status\":\"ERROR\",\"error\":\"rate limited\"}"
expect((try? GeminiAPI.parseAgyJSONResponse(failedStdout)) == nil, "rejects non-SUCCESS status")

let emptyStdout = "no json here"
expect((try? GeminiAPI.parseAgyJSONResponse(emptyStdout)) == nil, "rejects missing JSON")

// --- Executable lookup on this host ---
let resolved = GeminiAPI.resolvedAgyExecutable()
expect(resolved != nil, "finds agy-fleet or agy on this host")
print("  resolved agy executable: \(resolved?.path ?? "none")")

if failures == 0 {
    print("\nALL PASSED")
    exit(0)
} else {
    print("\n\(failures) FAILURE(S)")
    exit(1)
}
SWIFT

xcrun swiftc -O -sdk "$SDK" -target "$TARGET" \
  -o "$OUT/gemini_agy_tests" \
  "$ROOT/cursor-buddy/OpenClickyModelCatalog.swift" \
  "$ROOT/cursor-buddy/GeminiAPI.swift" \
  "$OUT/MessageLogStub.swift" \
  "$OUT/main.swift"

exec "$OUT/gemini_agy_tests"
