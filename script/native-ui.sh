#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
MODE="${1:-run}"
if [[ "$#" -gt 1 || ( "$MODE" != run && "$MODE" != --check-prerequisites && "$MODE" != --diagnose-startup && "$MODE" != --scrollback && "$MODE" != --sidebar && "$MODE" != --pathbar && "$MODE" != --document-find ) ]]; then
    echo "Usage: script/native-ui.sh [--check-prerequisites|--diagnose-startup|--scrollback|--sidebar|--pathbar|--document-find]" >&2
    exit 64
fi
mkdir -p .build/native-ui
OUTPUT="$(mktemp -d "$ROOT_DIR/.build/native-ui/run.XXXXXXXX")"
printf 'Native UI evidence: %s\n' "$OUTPUT"
swiftc script/terminal-lifecycle-e2e/native.swift -o "$OUTPUT/native"
"$OUTPUT/native" probe > "$OUTPUT/prerequisites.json"
python3 - "$OUTPUT/prerequisites.json" <<'PY'
import json, sys
from pathlib import Path
probe = json.loads(Path(sys.argv[1]).read_text())
print(json.dumps(probe, indent=2))
if probe.get('securityPromptFrontmost'):
    raise SystemExit('macOS SecurityAgent has focus. Have the Mac owner review the prompt before running native UI checks.')
if not all(probe.get(key) is True for key in ('console', 'accessibility', 'screenCapture')):
    raise SystemExit('Native macOS UI prerequisites unavailable; no app was built or launched')
PY
if [[ "$MODE" == --check-prerequisites ]]; then
    exit 0
fi
if [[ "$MODE" == run || "$MODE" == --scrollback ]]; then
    ./script/preflight.sh
fi
./script/build_and_run.sh --stage-local-api-e2e
if [[ "$MODE" == --scrollback || "$MODE" == --sidebar || "$MODE" == --pathbar ]]; then
    python3 script/terminal-lifecycle-e2e/run.py "$MODE" --output "$OUTPUT/${MODE#--}"
    exit 0
fi
if [[ "$MODE" == --document-find ]]; then
    PR775_SCALE=1.0 python3 script/terminal-lifecycle-e2e/run.py --project-transcripts --document-find --output "$OUTPUT/document-find"
    exit 0
fi
if [[ "$MODE" == --diagnose-startup ]]; then
    PR775_SCALE=1.0 python3 script/terminal-lifecycle-e2e/run.py --project-transcripts --diagnose-startup --output "$OUTPUT/startup"
    exit 0
fi
PR775_SCALE=1.0 python3 script/terminal-lifecycle-e2e/run.py --project-transcripts --output "$OUTPUT/normal"
PR775_SCALE=1.35 python3 script/terminal-lifecycle-e2e/run.py --project-transcripts --output "$OUTPUT/enlarged"
