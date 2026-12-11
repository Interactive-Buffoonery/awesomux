#!/usr/bin/env bash
# Greps the public source surface for internal wording: reviewer/persona
# names, maintainer emails, and real home-directory paths (the AGENTS.md
# public-surface wording rule). The patterns live in
# script/internal-wording-patterns.txt, which is excluded from the public
# seed — when that file is absent (a public checkout) this check is a no-op.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PUBLIC_SURFACE_PATHS=(
    Sources
    Tests
    AGENTS.md
    CONTEXT.md
    CONTRIBUTING.md
    README.md
    .github/pull_request_template.md
)

# grep's `|| true` below would swallow a "No such file" for a deleted path, so
# the list would go stale silently.
for path in "${PUBLIC_SURFACE_PATHS[@]}"; do
    if [[ ! -e "$path" ]]; then
        echo "check_public_wording: listed path '$path' does not exist; update PUBLIC_SURFACE_PATHS." >&2
        exit 1
    fi
done

PATTERNS_FILE="script/internal-wording-patterns.txt"
if [[ ! -f "$PATTERNS_FILE" ]]; then
    echo "check_public_wording: $PATTERNS_FILE absent (public checkout); skipping."
    exit 0
fi


# -w so short names only match as whole words, not inside identifiers.
matches="$(grep -RInwE \
    -f <(grep -Ev '^(#|$)' "$PATTERNS_FILE") \
    "${PUBLIC_SURFACE_PATHS[@]}" || true)"

if [[ -n "$matches" ]]; then
    echo "check_public_wording: internal wording found in the public surface:" >&2
    echo "$matches" >&2
    exit 1
fi
echo "check_public_wording: clean."
