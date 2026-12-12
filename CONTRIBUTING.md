# Contributing to awesoMux

Thanks for wanting to help with awesoMux!! This project is still early in its development, and the
maintainers are careful about scope because every review takes time and energy, and every feature adds technical debt.

Small, focused changes are **much** easier to review and much more likely to be merged.

## AI-assisted contributions

AI tools are welcome here. awesoMux is built for people who work with coding
agents, and we expect contributors to use the tools that help them think, test,
and build well.

Our rule is: a human must own and be involved with every contribution.

If you use AI while preparing a pull request:

- Read and understand what the code, docs, tests, and commands you submit actually do
- Be ready to explain what changed and why without sending reviewers back to an AI transcript
- Personally verify the behavior you claim is fixed or added
- List the models you used after `Models:` in the pull request's Notes, or write
  `None`
- Write pull request text and merge risk updates in simple English or ASD-STE100
  (Simplified Technical English)
- Review AI-drafted summaries, test plans, comments, and replies before posting them

Knowing AI was used gives us context when reviewing PRs. It is not a mark against a pull request. The same quality
bar applies either way: the change should be clear, tested where practical, and
small enough for a maintainer to review with confidence.

AI-assisted first drafts are permitted when a person proficient in the language
substantively reviews and corrects them. Do not use AI or machine translation as
the sole way to translate text. Human-reviewed translation pull requests are
welcome; see
[`docs/localization.md`](docs/localization.md) for the locale, review, and
validation requirements. AI and other tools may still help with mechanical work
such as catalog extraction, formatting, and placeholder validation.

If you can translate awesoMux but are not comfortable editing code or string
catalogs, reach out to
[contact@interactivebuffoonery.com](mailto:contact@interactivebuffoonery.com).
We would be happy to take a reviewed list of English phrases and their
translations and help turn it into app resources and a pull request.

Do not let an autonomous agent open pull requests, push commits, post review
comments, or reply to maintainers **without direct human approval and ownership of
the result.** If a pull request looks like unreviewed generated work, maintainers
may close it without reviewing. We want humans, not anonymous clankers. :)

## Build from source

Check the [toolchain requirements](docs/toolchain.md), then clone the repository with its submodules.

```sh
git clone --recursive https://github.com/Interactive-Buffoonery/awesomux.git
cd awesomux
```

If you cloned without submodules:

```sh
git submodule update --init --recursive
```

### Optional worktree

To create an isolated feature branch and worktree, initialize its submodules,
and launch an agent TUI from it:

```sh
./script/new-worktree.sh
```

The script prompts for a branch name and your choice of Pi, Claude Code, Codex,
OpenCode, or Grok, then creates the checkout under the sibling
`awesomux-worktrees` directory. Pass the branch and TUI directly for
non-interactive use, or add `--no-launch` to prepare the worktree without
starting an agent:

```sh
./script/new-worktree.sh --tui codex feature/my-change
./script/new-worktree.sh --no-launch feature/my-other-change
```

### Build and run

`zig` must be on PATH the first time (or anytime) Ghostty libraries need to be built; [`script/build_ghostty_xcframework.sh`](script/build_ghostty_xcframework.sh) drives that step. Xcode's **Metal Toolchain** must also be installed so Ghostty can compile its Metal shaders:

```sh
xcodebuild -downloadComponent MetalToolchain
```

If Xcode exposes the downloaded compiler through a separate Metal toolchain, the Ghostty build script selects it automatically.

SwiftPM builds and bundles the macOS app (no Xcode project required for daily dev):

```sh
./script/build_and_run.sh
```

The script builds Ghostty artifacts when missing, runs `swift build`, stages **`dist/awesoMux.app`**, copies Ghostty **`share`** resources into the bundle, ad-hoc signs, and launches the app. To replace the local daily-driver copy in `~/Applications` and launch that installed bundle:

```sh
./script/build_and_run.sh --install
```

### Terminal color diagnostics

For terminal color/theme regressions, run the gated diagnostic launch, install
the current bundle, and then capture a probe from inside the installed app:

```sh
./script/build_and_run.sh --terminal-diagnostics
./script/build_and_run.sh --install
script/terminal-color-probe.sh --label awesomux-installed-open --claude
```

The diagnostic loop is documented in
[`docs/terminal-color-diagnostics.md`](docs/terminal-color-diagnostics.md).
Ghostty integration notes live in [`docs/ghostty-integration.md`](docs/ghostty-integration.md).

Default keyboard shortcuts (workspace, panes, floating panel) are listed in [`docs/shortcuts.md`](docs/shortcuts.md).
Release planning and checklists live in [`docs/releasing.md`](docs/releasing.md).

## Local preflight

awesoMux uses a local preflight before merging. Run it before pushing or merging app changes:

```sh
./script/preflight.sh
```

For a headless session, `./script/preflight.sh --checks-only` runs every guard
and test while omitting the final staged-app build, signing, and launch
verification. Report it as checks-only validation, with native verification
still pending. The full gate remains `./script/preflight.sh`.

For docs-only changes, run `git diff --check`. State which checks you ran in your PR.

To run the tests without the rest of the preflight:

```sh
./script/test.sh all                          # zmx plus the full Swift suite
./script/test.sh zmx                          # the vendored zmx unit suite
./script/swift-test.sh --filter SomeTests     # one suite, by type name
```

`--filter` matches Swift **identifiers** — a suite's type name or a test's
function name — and not the display strings in `@Suite("…")` or `@Test("…")`. So
`--filter AboutWindowInfoTests` and `--filter creditNamesUnique` both work, while
`--filter "Credit names are unique"` matches nothing. The
`./script/swift-test.sh` wrapper fails if a filter matches zero tests.
Check the reported count to confirm you ran the tests you intended.

The preflight runs the fast source, formatting, licensing, and automation guards,
then the full zmx and Swift test suite (`./script/test.sh all`), followed by a
build that stages, ad-hoc signs, and launch-verifies `dist/awesoMux.app`.
Maintainers can request advisory hosted
native validation for an exact pull-request SHA with `/ci`; the full local
preflight remains the strongest pre-PR gate. Required checks, native scopes,
trust boundaries, and troubleshooting are documented in
[`docs/ci.md`](docs/ci.md).

Format only the Swift files you intentionally changed, then inspect the diff:

```sh
./script/format.sh Sources/AwesoMuxCore/Example.swift Tests/AwesoMuxCoreTests/ExampleTests.swift
git diff --check
./script/format.sh --lint
```

Swift and `swift-format` versions are pinned; see [`docs/toolchain.md`](docs/toolchain.md).

## Field guide

Update [the guide](docs/guide.md) in the PR that changes what someone can do.
Write for developers who already use a terminal and Git. Explain what
awesoMux does, using the labels from the app. Include the keybinding or
command palette route alongside the action. Mention relevant defaults and
what happens to files or running processes. Keep examples optional.
Reviewers should try the steps against the change.

- Use `##` for a chapter and `###` for a task. Give each a unique, plain
  heading and a short introduction. Headings become public links.
- Link to another heading with `[Panes and splits](#panes-and-splits)`.
  Run `node .github/scripts/check-guide.mjs` before review.
- Use real screenshots with sample projects and no personal data. Add the
  image to the website first, then reference its public asset URL on its own
  line with descriptive alt text. Add a caption only when it explains
  something the screenshot doesn’t show. Keep steps in text.
  Give a replacement image a new filename so the released guide stays intact.

The required PR check looks for a guide edit on `feat:` and `feat(scope):` PRs.
For other app changes, update the instructions or explain in **Notes** why
they still apply. For example, `Docs: No change because this fixes a crash
while opening an existing workspace.` Release builds publish the guide from
the same app tag as the download.

## Pull requests

Before opening a pull request:

- Search existing issues, pull requests, and docs so you do not duplicate work.
- Keep the change focused on one problem or one slice of a larger plan.
- Link any issues or prior discussion when one exists.
- Include screenshots or a short video for visible UI changes.
- List the commands or manual checks you actually ran.
- For non-docs changes, run `./script/preflight.sh`, then the
  [`merge-risk`](.agents/skills/merge-risk/SKILL.md) skill, and add its one-line
  result to the pull request's Notes. Docs-only changes can use `git diff --check`.

Large features or changes that affect product direction should start with
discussion before code. A draft pull request is fine for showing work in
progress, but it should still explain the intended shape and what feedback you
need.

Any other questions? Reach out to [contact@interactivebuffoonery.com](mailto:contact@interactivebuffoonery.com) or open a GitHub issue.
