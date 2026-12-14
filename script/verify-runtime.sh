#!/usr/bin/env bash
# Run from a clean checkout through process-gate on a Mac with a GUI session.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/runtime-evidence
output="$(mktemp -d "$PWD/.build/runtime-evidence/run.XXXXXXXX")"
echo "Runtime evidence: $output"
git rev-parse HEAD > "$output/revision"
git -C vendor/zmx rev-parse HEAD > "$output/zmx-revision"
git status --short > "$output/status"
failed=0
verify() {
    local name="$1"
    shift
    if "$@" 2>&1 | tee "$output/$name.log"; then
        echo "PASS $name" | tee -a "$output/results"
    else
        echo "FAIL $name" | tee -a "$output/results"
        failed=1
    fi
}
verify sidebar ./script/agents-sidebar-e2e/run.sh
verify watch ./script/local-api-e2e/watch.sh
verify native ./script/native-ui.sh --check-prerequisites
if grep -qx 'PASS native' "$output/results"; then
    verify pathbar ./script/native-ui.sh --pathbar
    verify documents ./script/native-ui.sh --document-find
fi
exit "$failed"
