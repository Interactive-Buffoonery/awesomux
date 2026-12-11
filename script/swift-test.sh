#!/usr/bin/env bash
#
# swift-test.sh — `swift test` with the worktree-aware Ghostty preflight.
#
# `swift test` does not call build_and_run.sh, so a fresh git worktree fails
# at module-resolution time with "umbrella header not found." Run this wrapper
# instead — it ensures .build/ghostty is populated (symlinked from the parent
# checkout in worktrees, or rebuilt) before invoking swift test.

set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# A full Swift Testing run is not safe in one process. AppKit-heavy tests can
# exhaust libdispatch's thread soft limit while blocking suites occupy the
# cooperative executor. Keep this low-level wrapper for focused selections,
# but route the common no-argument full run through the isolated groups.
if [[ "$#" -eq 0 ]]; then
    exec "$ROOT_DIR/script/test.sh" all
fi

# The license check below rejects artifacts built from another Ghostty pin,
# so let ensure rebuild them instead of reusing them with a warning.
export AWESOMUX_GHOSTTY_REQUIRE_PIN_MATCH="${AWESOMUX_GHOSTTY_REQUIRE_PIN_MATCH:-1}"

"$ROOT_DIR/script/check-toolchain.sh"
"$ROOT_DIR/script/ensure_ghostty_artifacts.sh"
"$ROOT_DIR/script/check_ghostty_third_party_licenses.sh"
cd "$ROOT_DIR"

# A --filter that matches nothing exits 0, so a renamed test silently stops
# running.
filtered=false
filter_value=false
for argument in "$@"; do
    if [[ "$filter_value" == true ]]; then
        filter_value=false
        continue
    fi
    case "$argument" in
        -h | --help | -l | --list-tests | list | --version) exec swift test "$@" ;;
        --filter) filtered=true filter_value=true ;;
        --filter=*) filtered=true ;;
    esac
done
if [[ "$filtered" != true ]]; then
    exec swift test "$@"
fi

log="$(mktemp "${TMPDIR:-/tmp}/awesomux-swift-test.XXXXXX")"
trap 'rm -f "$log"' EXIT
status=0
swift test "$@" 2>&1 | tee "$log" || status="${PIPESTATUS[0]}"
if ((status != 0)); then
    exit "$status"
fi
# Swift Testing may prefix the summary with a platform-specific status glyph.
swift_summary='^([^[:alnum:][:space:]]+[[:space:]]+)?Test run with [1-9][0-9]* tests?( in [0-9]+ suites?)? passed after '
xctest_summary='^[[:space:]]*Executed [1-9][0-9]* tests?, with ([0-9]+ tests? skipped and )?[0-9]+ failures?'
if ! grep -qE "$swift_summary|$xctest_summary" "$log"; then
    echo "swift-test.sh: --filter matched 0 tests." >&2
    exit 1
fi
