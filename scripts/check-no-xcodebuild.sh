#!/usr/bin/env bash
set -euo pipefail

python3 -c '
import json, re, sys
raw = sys.stdin.read()
cmd = raw
try:
    payload = json.loads(raw) if raw.strip() else {}
    if isinstance(payload, dict):
        tool_input = payload.get("tool_input")
        if isinstance(tool_input, dict) and isinstance(tool_input.get("CommandLine"), str):
            cmd = tool_input["CommandLine"]
        elif isinstance(payload.get("CommandLine"), str):
            cmd = payload["CommandLine"]
except Exception:
    pass

if re.search(r"\bxcodebuild\b", cmd):
    print(json.dumps({
        "decision": "deny",
        "reason": "Use Xcode for OpenClicky builds; run swiftc -parse or scripts/run-provider-catalog-tests.sh in terminal."
    }))
else:
    print("{}")
'
