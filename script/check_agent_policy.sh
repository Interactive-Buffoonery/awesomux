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

# The only XCTest file left; everything else uses Swift Testing.
XCTEST_FILE=Tests/AwesoMuxCoreTests/SessionSnapshotTests.swift

# ADR-0020: Ghostty must keep claiming and ignoring these app actions.
# awesoMux owns the matching commands in KeyboardShortcutCatalog.
GHOSTTY_IGNORED_APP_ACTIONS="QUIT NEW_WINDOW NEW_TAB CLOSE_TAB NEW_SPLIT CLOSE_ALL_WINDOWS
    TOGGLE_MAXIMIZE TOGGLE_FULLSCREEN TOGGLE_TAB_OVERVIEW TOGGLE_WINDOW_DECORATIONS
    TOGGLE_QUICK_TERMINAL TOGGLE_COMMAND_PALETTE TOGGLE_VISIBILITY TOGGLE_BACKGROUND_OPACITY
    MOVE_TAB GOTO_TAB GOTO_SPLIT GOTO_WINDOW RESIZE_SPLIT EQUALIZE_SPLITS TOGGLE_SPLIT_ZOOM
    PRESENT_TERMINAL RESET_WINDOW_SIZE INITIAL_SIZE INSPECTOR SHOW_GTK_INSPECTOR
    RENDER_INSPECTOR OPEN_CONFIG RELOAD_CONFIG CONFIG_CHANGE CLOSE_WINDOW FLOAT_WINDOW
    UNDO REDO CHECK_FOR_UPDATES SHOW_ON_SCREEN_KEYBOARD COPY_TITLE_TO_CLIPBOARD SET_WINDOW_THEME"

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
    hits="$({ rg -n 'SSH_ASKPASS|sshpass|PasswordAuthentication|ForwardAgent|"-A"' Sources 2>/dev/null || true; } | without_comments)"
    [[ -z "$hits" ]] || fail ssh-custody \
        "awesoMux never handles SSH credentials or agent forwarding (ADR-0022)." "$hits"
}

check_ghostty_app_actions() {
    local runtime=Sources/awesoMux/Services/GhosttyRuntime.swift claimed tag count
    local bindings=Sources/awesoMux/Services/GhosttyRuntime+MenuBindings.swift
    [[ -f "$runtime" ]] || return 0
    if [[ -f "$bindings" ]]; then runtime="$bindings"; fi
    claimed="$(sed -n '/func shouldClaimIgnoredGhosttyApplicationAction(/,/return true/p' "$runtime" | sed 's://.*$::')"
    for tag in $GHOSTTY_IGNORED_APP_ACTIONS; do
        tag="GHOSTTY_ACTION_$tag"
        count="$({ rg -nw "$tag" Sources || true; } | sed 's://.*$::' | { grep -ow "$tag" || true; } | wc -l | tr -d ' ')"
        if ! grep -qw "$tag" <<<"$claimed" || [[ "$count" != 1 ]]; then
            fail ghostty-app-actions \
                "$tag must stay claimed and ignored; handle the command in KeyboardShortcutCatalog instead (ADR-0020)." \
                "$(rg -nw "$tag" Sources || true)"
        fi
    done
}

check_swift_testing_only() {
    local hits
    hits="$(rg -ln '^import XCTest' Tests Sources 2>/dev/null \
        | grep -vx "$XCTEST_FILE" || true)"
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
    local doc needle escaped hits=""
    while IFS= read -r -d '' doc; do
        case "$doc" in
            AGENTS.md | README.md | */LICENSE.md | .github/* | */SKILL.md | Resources/*) continue ;;
            # ADRs are reached through the directory link in AGENTS.md.
            docs/adr/*) git grep -qF 'docs/adr/' -- AGENTS.md && continue ;;
            */README.md) needle="${doc%/README.md}" ;;
            *) needle="${doc##*/}" ;;
        esac
        escaped="$(printf '%s' "$needle" | sed 's/[][\\.^$*+?(){}|]/\\&/g')"
        [[ "$doc" != docs/adr/* ]] &&
            git grep -qE "\]\(([^)]*/)?${escaped}[/#)]" -- '*.md' ":(exclude,literal)$doc" && continue
        hits+="$doc"$'\n'
    done < <(git ls-files -z '*.md' ':!vendor/*')
    [[ -z "$hits" ]] || fail unlinked-docs \
        "Every doc must be linked from AGENTS.md, README.md or another doc; delete it otherwise." "${hits%$'\n'}"
}

check_unit_suite_budget() {
    local budget_file=Tests/unit-test-budget.txt budget count
    [[ -d Tests ]] || return 0
    budget="$(tr -dc '0-9' <"$budget_file" 2>/dev/null || true)"
    count="$({ rg -c '^\s*@Test\b' Tests || true; rg -c '^\s*func test[A-Z]' "$XCTEST_FILE" 2>/dev/null || true; } |
        awk -F: '{ s += $NF } END { print s + 0 }')"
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
    # Git hooks and rebase --exec can pass the caller's index into the fixture.
    local git_var
    while IFS= read -r git_var; do
        unset "$git_var"
    done < <(git rev-parse --local-env-vars)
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
