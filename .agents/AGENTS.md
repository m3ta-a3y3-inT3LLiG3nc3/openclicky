# OpenClicky — Project Rules (`M3ta A3y3 Lab` / `Meta Lotus Group, LLC`)

Read `AGENTS.md` and `SOVEREIGN-FORK.md` at the repository root before modifying any file.

## Build & Verification Discipline
- Never run `xcodebuild` from the terminal. Use Xcode for app builds and TCC permission testing.
- Verify Swift edits in terminal with `swiftc -parse <files>` and `bash scripts/run-provider-catalog-tests.sh`.

## Security, Approvals & Routing
- Keep Codex execution defaults fail-closed (`on-request` + `workspace-write`) unless explicitly overridden.
- Route app installs, pushes, credential rotations, and metered cloud spend through **QB Approval Store** (`127.0.0.1:8765`) + `Kingdom yes`.
- Never place Antigravity or Gemini CLI OAuth tokens/entitlements into OpenClicky or outside routers; use `GEMINI_API_KEY` or Vertex ADC/Express only where authorized.
- Keep `~/M3TA-Vault` separate from this repo; never commit secrets, `.env` files, or API keys.

## Brand & Surface Locks
- Public mark: **M3ta A3y3 Lab** · Legal line: **Meta Lotus Group, LLC**.
- House tokens: `#001635` (navy), `#C58E33` (gold-orange concentrate, never flood), white, titanium, Apple Liquid Glass.
- Zero `EEVLz`; never public-brand `QV` or `Quby`; keep `Meta Lotus Group` isolated from `Th3 M3ta Way`.
