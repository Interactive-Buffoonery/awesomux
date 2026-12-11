#!/usr/bin/env bash
# Mechanical checks for rules that used to live only in agent docs and ADRs.
# Each rule names the decision it enforces; the ADR keeps the reasoning.
# `--self-check` runs every rule against a fixture repo that must fail each one.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if ! command -v rg >/dev/null 2>&1; then
    echo "check_agent_policy: ripgrep (rg) is required" >&2
    exit 1
fi

failures=()
fail() {
    failures+=("$1")
    printf 'check_agent_policy: [%s] %s\n' "$1" "$2" >&2
    [[ -z "${3:-}" ]] || printf '%s\n' "$3" >&2
}

# Drops `file:line:` matches whose text starts with a // comment.
without_comments() { grep -Ev '^[^:]+:[0-9]+:[[:space:]]*//' || true; }

check_localized_keys() {
    local hits
    hits="$(rg -nU 'String\(\s*localized:[^)]*defaultValue:|NSLocalizedString\(' Sources 2>/dev/null || true)"
    [[ -z "$hits" ]] || fail localized-keys \
        "Use literal-as-key String(localized:) (ADR-0014)." "$hits"
}

check_no_xcode_project() {
    local hits
    hits="$(git ls-files '*.xcodeproj/*' '*.xcworkspace/*' '*.entitlements')"
    [[ -z "$hits" ]] || fail swiftpm-only \
        "No Xcode projects (ADR-0004) or entitlements (ADR-0019)." "$hits"
}

check_textkit2_doc_pane() {
    local hits
    # RichInputComposer is the annotation composer, not the document pane.
    hits="$({ rg -n 'NSTextTable|NSLayoutManager|\.layoutManager\b' \
        --glob '!RichInputComposer.swift' \
        Sources/awesoMux/Views/Markdown Sources/AwesoMuxCore/Markdown 2>/dev/null || true; } | without_comments)"
    [[ -z "$hits" ]] || fail textkit2 \
        "The Markdown pane stays on TextKit 2; touching layoutManager downgrades it (ADR-0018)." "$hits"
}

check_ssh_credentials() {
    local hits
    hits="$(rg -n 'SSH_ASKPASS|sshpass|PasswordAuthentication|ForwardAgent' Sources 2>/dev/null || true)"
    [[ -z "$hits" ]] || fail ssh-custody \
        "awesoMux never handles SSH credentials or agent forwarding (ADR-0022)." "$hits"
}

check_ghostty_app_actions() {
    local runtime=Sources/awesoMux/Services/GhosttyRuntime.swift tags tag count
    [[ -f "$runtime" ]] || return 0
    tags="$(sed -n '/func shouldClaimIgnoredGhosttyApplicationAction(/,/return true/p' "$runtime" \
        | rg -o 'GHOSTTY_ACTION_[A-Z_]+' || true)"
    if [[ -z "$tags" ]]; then
        fail ghostty-app-actions "Claim list not found in $runtime."
        return
    fi
    for tag in $tags; do
        count="$({ rg -cw "$tag" Sources || true; } | awk -F: '{ total += $NF } END { print total + 0 }')"
        [[ "$count" == 1 ]] || fail ghostty-app-actions \
            "$tag is claimed and ignored; handle the command in KeyboardShortcutCatalog instead (ADR-0020)." \
            "$(rg -nw "$tag" Sources)"
    done
}

check_swift_testing_only() {
    local hits
    hits="$(rg -ln '^import XCTest' Tests Sources 2>/dev/null \
        | grep -vx 'Tests/AwesoMuxCoreTests/SessionSnapshotTests.swift' || true)"
    [[ -z "$hits" ]] || fail swift-testing "Write new tests with Swift Testing." "$hits"
}

check_no_tracked_plans() {
    local hits
    # Git history and the issue tracker hold plans, reports and PR screenshots.
    hits="$(git ls-files \
        | grep -E '(^|/)(plans?|archives?|archived|debugging|verification|reference)/|^docs/testing/|(^|/)[^/]*(-plan|-research|-report|-investigation|-audit)[^/]*\.(md|json|html)$|^docs/images/' \
        | grep -vxE 'docs/images/awesomux-(social-)?preview\.png' || true)"
    [[ -z "$hits" ]] || fail no-plan-files \
        "Keep plans, reports, investigations and PR screenshots out of git; file an issue or use the PR body." "$hits"
}

check_docs_are_linked() {
    local doc needle hits=""
    while IFS= read -r doc; do
        case "$doc" in
            AGENTS.md | README.md | */LICENSE.md | .github/* | */SKILL.md | Resources/*) continue ;;
            # ADRs are reached through the directory link in AGENTS.md.
            docs/adr/*) git grep -qF 'docs/adr/' -- AGENTS.md && continue ;;
            */README.md) needle="${doc%/README.md}" ;;
            *) needle="${doc##*/}" ;;
        esac
        [[ "$doc" != docs/adr/* ]] && git grep -qF "$needle" -- ':!'"$doc" && continue
        hits+="$doc"$'\n'
    done < <(git ls-files '*.md' ':!vendor/*')
    [[ -z "$hits" ]] || fail unlinked-docs \
        "Every doc must be linked from AGENTS.md, README.md or another doc; delete it otherwise." "${hits%$'\n'}"
}

check_unit_suite_budget() {
    local budget_file=Tests/unit-test-budget.txt budget count
    [[ -d Tests ]] || return 0
    budget="$(tr -dc '0-9' <"$budget_file" 2>/dev/null || true)"
    count="$({ rg -c '^\s*@Test\b|^\s*func test[A-Z]' Tests || true; } | awk -F: '{ s += $NF } END { print s + 0 }')"
    [[ "$count" == "${budget:-missing}" ]] || fail unit-suite-budget \
        "Tests declare $count tests; $budget_file says ${budget:-nothing}. Prefer E2E evidence. Lower the budget after a cull; raise it only for isolation tests written before the code."
}

run_all() {
    check_localized_keys
    check_no_xcode_project
    check_textkit2_doc_pane
    check_ssh_credentials
    check_ghostty_app_actions
    check_swift_testing_only
    check_no_tracked_plans
    check_docs_are_linked
    check_unit_suite_budget
}

self_check() {
    local expected=(localized-keys swiftpm-only textkit2 ssh-custody ghostty-app-actions
        swift-testing no-plan-files unlinked-docs unit-suite-budget) rule
    fixture="$(mktemp -d "${TMPDIR:-/tmp}/check_agent_policy.XXXXXX")"
    trap 'rm -rf "$fixture"' EXIT
    cd "$fixture"
    git init -q
    mkdir -p Sources/awesoMux/Services Sources/awesoMux/Views/Markdown Sources/AwesoMuxCore/Markdown \
        Tests/AwesoMuxCoreTests App.xcodeproj docs/plans
    printf 'let a = String(localized: "k", defaultValue: "v")\n' >Sources/awesoMux/A.swift
    printf 'x\n' >App.xcodeproj/project.pbxproj
    printf 'let m = textView.layoutManager\n' >Sources/awesoMux/Views/Markdown/D.swift
    printf 'let e = "SSH_ASKPASS"\n' >Sources/awesoMux/S.swift
    cat >Sources/awesoMux/Services/GhosttyRuntime.swift <<'SWIFT'
func shouldClaimIgnoredGhosttyApplicationAction(_ tag: T) -> Bool {
    switch tag {
    case GHOSTTY_ACTION_NEW_SPLIT:
        return true
    }
}
func handle() { if tag == GHOSTTY_ACTION_NEW_SPLIT { split() } }
SWIFT
    printf 'import XCTest\n@Test func a() {}\n' >Tests/AwesoMuxCoreTests/T.swift
    printf '0\n' >Tests/unit-test-budget.txt
    printf 'plan\n' >docs/plans/next.md
    printf 'orphan\n' >docs/orphan.md
    printf '# root\n' >AGENTS.md
    git add -A
    run_all 2>/dev/null || true
    for rule in "${expected[@]}"; do
        if [[ " ${failures[*]} " != *" $rule "* ]]; then
            echo "check_agent_policy: self-check failed; rule $rule did not fire." >&2
            exit 1
        fi
    done
    echo "check_agent_policy: self-check passed (${#expected[@]} rules)."
}

if [[ "${1:-}" == --self-check ]]; then
    self_check
    exit 0
fi

cd "$ROOT_DIR"
run_all
if ((${#failures[@]})); then
    exit 1
fi
echo "check_agent_policy: clean."
