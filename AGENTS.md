# OpenClicky Agent Instructions

## Non-Negotiable Rules

1. Check model validity before making assumptions about current model releases or identifiers.
2. Never use emoji unless the user explicitly asks for them.
3. Do not run `xcodebuild` from the terminal. Use Xcode for app builds and permission testing.
4. Do not rename the legacy `cursor-buddy` project folder or scheme unless the user explicitly asks.

## Overview

OpenClicky is a macOS menu-bar companion app by Jason Kneen. It uses SwiftUI with AppKit bridging for a custom floating panel, cursor overlay, Agent Mode dashboard, and macOS permission flows.

The product identity is OpenClicky:

- Bundle identifier: `com.m3ta.openclicky` (MetaOS sovereign fork, Team `J299Y77V8C`; upstream was `com.jkneen.openclicky`)
- Display name: `OpenClicky`
- Copyright: Jason Kneen (upstream) / Meta Lotus Group, LLC (MetaOS fork)

## Architecture

- App type: menu-bar app using `LSUIElement=true`
- Frameworks: SwiftUI, AppKit, AVFoundation, ScreenCaptureKit
- Pattern: `@MainActor` state orchestration with observable SwiftUI views
- Voice input: push-to-talk via a global CGEvent tap and pluggable transcription providers
- Voice response: Claude through Anthropic API-key configuration
- Text-to-speech: ElevenLabs through local key configuration
- Screen context: ScreenCaptureKit screenshots when the user invokes help
- Agent Mode: bundled Codex runtime and OpenClicky resource pack in `AppResources/OpenClicky`

## Key Files

- `cursor-buddy/cursor_buddyApp.swift`: app entry point and delegate hookup.
- `cursor-buddy/CompanionManager.swift`: central app state machine for voice, screen capture, Claude, TTS, overlay, settings, and Agent Mode.
- `cursor-buddy/MenuBarPanelManager.swift`: menu-bar item and floating panel lifecycle.
- `cursor-buddy/CompanionPanelView.swift`: main OpenClicky panel and settings subscreen.
- `cursor-buddy/OverlayWindow.swift`: cursor overlay, agent dock icons, captions, and response cards.
- `cursor-buddy/CodexHUDWindowManager.swift`: Agent Mode dashboard window.
- `cursor-buddy/CodexHomeManager.swift`: prepares the local Codex home using OpenClicky bundled resources.
- `cursor-buddy/ClickyCodexConfigTemplate.swift`: renders Codex configuration for OpenClicky Agent Mode.
- `cursor-buddy/ClickyNextStageParityModels.swift`: knowledge index, permission guide, response-card, and handoff support models.
- `AppResources/OpenClicky/`: bundled Agent Mode instructions, skills, wiki seed, runtime, and completion sound.

## Configuration

OpenClicky should use local keys and user configuration. Do not add Google login or hosted key sync:

- `ANTHROPIC_API_KEY` for Claude responses
- `ELEVENLABS_API_KEY` for ElevenLabs TTS
- `OPENAI_API_KEY` for Codex/Agent Mode where needed

Do not introduce a hard dependency on a Cloudflare Worker for the final app.

## Inference Routing

Two independent layers — keep them straight:

1. **Provider selection (driven by Settings + bubble/notch selector).** Every model in `OpenClickyModelCatalog` carries a `provider` (`.apple` / `.anthropic` / `.openAI` / `.codex` / `.deepgram`). `CompanionManager.analyzeVoiceResponse` and the element-pointing path switch on the selected model's provider to choose the backend family:
   - `.apple` -> on-device Apple Foundation Models (`AppleFoundationModelsVoiceClient`; free, no API key; text-only)
   - `.anthropic` -> Claude (`ClaudeAgentSDKAPI` then `ClaudeAPI`)
   - `.openAI` -> `OpenAIAPI` (with Codex app-server first for non-speech models)
   - `.codex` -> `CodexVoiceSession` / `CodexPointDetector` (selecting e.g. `gpt-5.6-sol` means Codex handles it)
   - `.deepgram` -> Deepgram Voice Agent
   Coarse family chips (Apple / Codex / Claude) live on the response bubble and notch via `OpenClickyVoiceBackendSelector` + `OpenClickyProviderDiscovery` (auto-detect installed CLI / on-device availability — do not package runtimes).
2. **Within-provider ordering (money rule).** For the Claude branch, the Claude Agent SDK is the PRIMARY path because it uses the local Claude Code sign-in already paid for. Direct `ClaudeAPI` HTTP is FALLBACK ONLY (SDK nil or throws). Never short-circuit to direct REST for latency or capability reasons — direct REST bills per token. The OpenAI/Codex branch follows the same shape: Codex app server first, OpenAI key fallback. Apple is always free/local. EXEMPTION: realtime speech models (`gpt-realtime-2.1-mini` default, `gpt-realtime-2.1`, `gpt-realtime-1.5`; legacy `gpt-realtime-2` aliases to mini) use the direct Realtime API path only.

Do not delete `ClaudeAPI.swift` or the HTTP path — it is the deliberate fallback. Before editing any Claude/OpenAI call site, confirm the order is SDK/app-server -> key fallback.


## Development Rules

- Prefer existing design-system tokens and local view patterns.
- Keep UI state updates on the main actor.
- Use async/await for asynchronous work.
- Use AppKit only where SwiftUI cannot provide the needed macOS behavior.
- Keep changes scoped to the requested behavior.
- Preserve user or generated changes in the worktree unless explicitly told to revert them.
- User-facing copy should use the OpenClicky product name.

## Verification

Use lightweight checks that do not disturb macOS permissions:

```sh
swiftc -parse <relevant Swift source files>
```

Do not launch unsigned or throwaway builds for TCC permission testing.

<!-- BEGIN DELIVERABLES-RULE 2026-12-15 (updated 2026-12-22, approved by C0ach via QB: a0671881-7398-4a53-bfce-914e7e4d360c / a9e79b27-6304-4dd4-9cb2-dc52c49fc10a) -->
## 7. Deliverables Rule (all agents: Hey Clicky, OpenClicky, QB.ai, QB)
- One folder per task: `~/.m3ta-os/deliverables/<YYYY-MM-DD Task title>/` with `files/` (finished, clearly named, one copy), `work/` (scratch), `inputs/`. *(Historical `~/Roamies/Agents/` stays read-only after the 2026-12-22 Roamies retirement into QB.ai.)*
- Every deliverable must be openable (normal extension, non-empty, real path); read it back; give C0ach the full path in the reply.
- Add a `README.md` in the task folder (date, agent, ICM lane, status). Bank substantive runs in `50-Records/Sessions/<agent>/`.
- Name the ICM lane. Non-restricted deliverables may be linked into the lane home; restricted lanes (life-ops, health, family, credentials) stay local and never go to Tana or cloud tools.
- Register non-restricted deliverables in Tana as PROPOSALS only (createItems, autoApprove=false). Never auto-apply.
- Anything awaiting approval is marked `DRAFT - awaiting approval`; outside-facing text `DRAFT - not approved`. Never send, post or publish from a task folder.
<!-- END DELIVERABLES-RULE -->
