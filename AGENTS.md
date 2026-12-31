# Agent instructions — awesoMux

SwiftPM macOS 15+ terminal on libghostty.
Decisions: [docs/adr/](docs/adr/); read the ADR before changing what it governs.

## Where to look

- Ghostty build/pin/patches: [ghostty-integration](docs/ghostty-integration.md).
  `amx` automation: [amx-automation](docs/amx-automation.md). Agent hooks and
  `AWESOMUX_*` env: [agent-runtime-side-channel](docs/agent-runtime-side-channel.md).
- Client contracts: [local-agent-api](docs/local-agent-api.md),
  [plan-annotations](docs/plan-annotations.md).
- [ci](docs/ci.md), [releasing](docs/releasing.md), [toolchain](docs/toolchain.md),
  [testing](docs/testing.md) (test naming, folders, serialization).
- Commands and shortcuts: `KeyboardShortcutCatalog` + menus/palette, never
  Ghostty app actions (ADR-0020).
- Read [DESIGN.md](DESIGN.md) and the [design references](docs/architecture.md#design-references)
  before UI work. Find an existing use and reuse its components, styles and
  tokens. Never duplicate a control to save time. Keep one-off layout local.
  Explain any gap requiring a new control or variant in the PR.
- Private plans: [read-awesomux-plan](.agents/skills/read-awesomux-plan/SKILL.md), only when asked.

## Guardrails

- Do not push to `main`. Get direct human approval of action and content before
  publishing issues, pushing, opening PRs, or posting comments. In review, report
  approval violations only with affirmative evidence.
- External contributors need issue assignment or a handoff before updating a PR;
  maintainers `serabi` and `edequalsawesome` are exempt.
- GitHub and synced Linear issues (workspace `interactive-buffoonery`, team `INT`)
  are public: no private notes, links, or credentials. Draft roadmap issues for
  review; get approval before restructuring synced issues. Neutral review wording.
- Never read or copy GPL-3.0 source. Ghostty, Ghostling and zmx are MIT; attribute.
- `vendor/ghostty` and `vendor/zmx` are pinned submodules: no local work, pin
  changes only on request; after pulling run `git submodule update --init --recursive`.
- Fork PRs: check `command -v kodus` first; run fork code (builds, tests,
  preflight) only in a disposable environment without reviewer credentials,
  else report those checks as pending. Rebase once, before the final preflight.

## Changes

- Narrow changes, no shims for nonexistent paths. Format only changed Swift
  files: `./script/format.sh path/to/File.swift`.
- Before pushing Swift changes, run `./script/format.sh --lint` and
  `./script/swiftlint.py`. Report both results. Fix new findings. Do not add
  suppressions, relax rules or change the comparison base to pass a check.
- Fix Swift compiler warnings in app, helper and test targets at the source.
  Preflight and CI builds treat them as errors. For a focused run, set
  `AWESOMUX_WARNINGS_AS_ERRORS=1` before the build or test command.
  Report dependency and packaging diagnostics separately.
- Update the [field guide](docs/guide.md) in the same PR as a new feature or
  changed instructions. See [contributing](CONTRIBUTING.md#field-guide).
- UI copy: literal-as-key `String(localized: "Text")`; counts via `LocalizedPluralStrings`.
- Comments explain non-obvious reasons. Conventional Commits, imperative
  lowercase, no period, ≤72 chars.
- Plans, reports and screenshots go in the issue or PR body, never git.
  `./script/check_agent_policy.sh` enforces that and the ADR rules.

## Verification and PRs

- For UI changes, check the affected controls with the app's font and text
  size settings. Check contrast against the actual background, including
  selected and hovered states.
- When a change affects the sidebar, check **Workspaces** and **Agents** in
  the running app with a shell and an active agent. Switch both ways. Check
  selection, keyboard focus, the footer and any affected previews or rail.
  For layout, try 250 pt at 135% text size. For color, use distinct app and
  group colors in light and dark themes and check Increase Contrast.
  Report evidence and gaps for each view under UI / UX.
- Prefer E2E evidence with a repeatable artifact. `Tests/unit-test-budget.txt`
  caps the unit suite (rule `unit-suite-budget`). Add an isolation test only when
  E2E cannot reach the failure: name the failure mode in the PR and write the
  Swift Testing test before the production code. Report E2E, tests, preflight,
  native UI and accessibility results separately.
- `./script/build_and_run.sh` runs the app; `./script/test.sh all` runs tests;
  `./script/swift-test.sh --filter <Suite>/<test>` reruns one (fails on 0 matches).
- Each `script/terminal-lifecycle-e2e` run gets a fresh profile it owns.
- Non-docs PRs: `./script/preflight.sh` (keep its exit status), then
  [merge-risk](.agents/skills/merge-risk/SKILL.md) under Notes, and the
  [PR template](.github/pull_request_template.md) with the linked issue.
  Never bypass hooks.

### Runtime verification

Run `process-gate ./script/verify-runtime.sh` on a logged-in Mac with Accessibility
and Screen Recording. It builds the sidebar and Watch harnesses, then stages the
app in isolated profiles for the path bar and transcript Find journeys. Keep the
printed evidence directory and the native reports it references. A failed
permission probe or a foreground macOS security prompt skips the UI journeys and fails the run. Run
`process-gate ./script/native-ui.sh --sidebar` with Codex installed to check
both sidebar views and previews at 250 pt and 135% text. It starts Codex in
an isolated home and supplies a synthetic prompt event. Inspect the captures
for selection and layout.

Run `process-gate ./script/runtime-benchmark/run.sh` with Git history available
to compare the current renderer with the version at `7e7f77218`. It alternates
four runs each on the same synthetic Claude transcript and checks every output
byte before reporting median speedup. This measures debug rendering only.
