# Continuous integration

This is the current reference for awesoMux CI. The repository separates fast
merge gates, advisory native validation, and security analysis so pull requests
receive quick deterministic feedback without executing untrusted code with a
write-capable token.

## Pull-request checks

The `Require fast CI` repository ruleset requires these stable check names:

- `Fast deterministic guards` runs the Linux source-policy, CI automation,
  localization, test-wait, toolchain, and changed-line formatting checks inside
  the pinned `swift:6.3.3-noble` container, independent of the runner's Swift.
- `CodeQL interpreted complete` aggregates the automatic Actions CodeQL
  analysis.
- `Validate PR metadata` uses a repository Actions policy scoped to
  `.github/workflows/pr-template.yml` so `pull_request_target` can run trusted
  workflow code with read-only permissions. It checks out the validator from
  the default branch and reads the PR description and changed filenames. On
  failure, the run summary lists the corrections. Dependabot pull requests skip
  this check because GitHub owns their generated bodies.

The field guide is part of both checks. `Validate PR metadata` checks the
title, file changes and [guide note](../CONTRIBUTING.md#field-guide) without
running PR code. Feature titles require an actual guide change. Other PRs
touching `Sources/`, `Resources/`, `native/` or `script/awesomux-pane` can
explain why the instructions still apply. `Fast deterministic guards` checks
the Markdown headings, screenshot syntax and internal links. Reviewers verify
the steps and any new screenshots.

The fast guard job runs independent checks in parallel after setup. The
formatter fixtures remain sequential because they modify the checkout and Git
index. Changed-line wait and format checks run in parallel only after
those fixtures finish and clean up. A new push to a pull request cancels its
older guard run. Runs on `main` always finish, because the nightly gate reads
the result for each commit.

The ruleset does not require a branch to be up to date before merging. Other
checks, including pull-request sizing and native CI, remain useful but advisory.

Run `./script/preflight.sh` before opening a PR. It runs the guards, zmx
tests and Swift suite, then stages, signs and launches the app from the debug
build that the tests compiled. On a headless Mac,
`./script/preflight.sh --checks-only` skips the final
`./script/build_and_run.sh --verify-debug` step. Report that gap separately.

Preflight does not compile the release configuration. Run
`./script/build_and_run.sh --verify` as well when a change touches `#if DEBUG`
code, `Package.swift` build settings, or code that depends on optimization. `/ci`
and the release workflow also build the release configuration.

Use Node.js 22.6 or newer on `PATH` for the Pi template test. It needs
`--experimental-strip-types`. Native CI installs Node.js 24.

Run focused native groups with:

```sh
./script/test.sh unit
./script/test.sh adapter
./script/test.sh system
./script/test.sh zmx
./script/test.sh all
```

## Manual verification harnesses

The `script/*-e2e` and `script/verify*` harnesses are manual gates; preflight
and hosted CI do not run them.

## Advisory native CI

On an open, non-draft, same-repository pull request, a login listed in the
`MAINTAINER_LOGINS_JSON` Actions variable may post one of these exact comments:

| Command | Validation |
| --- | --- |
| `/ci` | Full test suite and release-unsigned, ad-hoc-signed staged app build |
| `/ci all` | Full test suite and release-unsigned, ad-hoc-signed staged app build |
| `/ci unit` | Unit test group |
| `/ci adapter` | Adapter test group |
| `/ci system` | System test group |

Capitalization changes, leading or trailing whitespace, extra lines, and any
other arguments are rejected. Comments that do not start with `/ci`, in any
letter case, do not start a runner. The workflow reacts with eyes only after the
request is authorized.

Each accepted comment captures the pull request's current 40-character head
SHA. The request dispatcher creates a unique execution ref at the captured
trusted default-branch commit, then starts the native executor from that ref.
The executor confirms that the pull request is still eligible and still points
to the captured SHA before running. The native job checks out that SHA
recursively, verifies `HEAD` still matches it, and reports a `Native CI` check
on that exact commit. A later commit does not inherit the result; request a
fresh run with a new comment. A newer accepted request for the same pull request
cancels the older native job.

Maintainers may also dispatch the workflow manually and select `all`, `unit`,
`adapter`, or `system`. Manual dispatches validate the selected default-branch
SHA. They are restore-only and do not populate caches.

The workflow also confirms that the staged app has an ad-hoc signature. It does
not launch the GUI, alter release signing, or run the signed/notarized release
workflow.

## Trust boundaries

Native CI splits request handling, code execution, reporting, and cleanup across
trusted and untrusted workflow contexts:

1. The request workflow checks out trusted default-branch code, validates the
   command and actor, reads pull-request metadata, and captures the immutable
   SHA. It creates a unique execution ref pointing at that trusted commit,
   dispatches the executor, and only then adds the eyes reaction. Its write
   permissions are confined to dispatching the executor, managing that ref, and
   writing the reaction; it never checks out or executes pull-request code.
2. The executor starts in the unique execution-ref context and verifies the ref,
   trusted commit, current pull-request eligibility, and unchanged head SHA.
   The disposable ref is the cache security boundary: even pull-request code
   that directly abuses the Actions cache service token cannot write into the
   default-branch cache scope.
3. The native job executes the captured pull-request code with only
   `contents: read`. Checkout credentials are not persisted, and the job has no
   secrets or write-capable token. Native preparation is loaded from the exact
   trusted helper SHA captured by the resolver, not from the pull-request tree.
4. The reporter does not check out or execute pull-request code. It receives
   only the captured metadata and native result and uses `checks: write` to
   publish the completed `Native CI` check.
5. After execution and reporting finish, a trusted final executor job explicitly
   dispatches the isolated cleanup workflow. Cleanup deletes only the exact ref
   in the `native-ci-runs/run-...` namespace; neither job downloads artifacts or
   executes pull-request code.

## Native preparation and caching

On a cache miss, `.github/actions/prepare-native` installs pinned Zig and the Metal toolchain as needed,
then runs `script/ensure_ghostty_artifacts.sh` with exact-pin enforcement. There
is no general `.build` cache.

`.github/workflows/ghostty-cache.yml` fills that cache on `main` when the
Ghostty pin, its patches, its build scripts or the toolchain pins change. It also runs every five
days so the cache does not expire. Every ref can read a cache from `main`, but a
tag cannot read a cache from another tag, so this is what lets a release skip
the Ghostty build. If the cache is missing, each job builds Ghostty itself.

Slash-command and native `workflow_dispatch` runs are restore-only at the
action level and execute in a unique disposable branch cache scope. This second
boundary matters because a process running in an Actions job can access the
cache service token even when the workflow never invokes a save action. The signed release workflow keeps its existing provisioning
and cache behavior.

## CodeQL policy

Actions CodeQL runs automatically on pull requests and `main`. Its aggregate
`CodeQL interpreted complete` check does not wait for Swift.

Swift CodeQL runs on the arm64 `macos-26` image with Xcode 26.6 and Swift 6.3.3
every Tuesday at `17 8 * * 2` and through manual dispatch. CodeQL can trace
these versions but not Xcode 27 or Swift 6.4, and the app target needs Swift
6.4. The scan therefore builds only `awesoMuxAgentHook`, `awesomux-agent` and
`awesoMuxBridgeHelper` with their libraries, skips Ghostty, and uploads under
its own `/language:swift/scope:helpers` category. The app target, Ghostty and
app-only libraries are not scanned until CodeQL supports Swift 6.4. Normal
native CI and releases use the project's pinned toolchain.

## Native CI policy

General native Swift CI is intentionally advisory and on demand. It runs only
after an allowlisted maintainer posts an exact `/ci` command on an eligible pull
request or starts a manual dispatch. It does not run automatically on pull
requests, pushes to `main`, or a recurring schedule.

The `Tint contrast` job also requires manual dispatch. Its path-filtered pull
request trigger records a skipped job without starting a macOS runner. A
maintainer can run the focused `SidebarTintContrastTests` suite on the
GitHub-hosted `xcode-27` runner when needed. The job fails closed if that
filter matches no tests, so deleting `Tests/DesignSystemTests/SidebarTintContrastTests.swift`
without updating `.github/workflows/tint-contrast.yml` will break a later
dispatch. It has read-only permissions, does not use the configurable native-runner label, and remains advisory.

Making broader native CI automatic, or making any native check required for
merge, requires a separate reliability and cost review.

## Release test gate

The release pipeline is the one exception to the on-demand policy, and it is
not advisory: `release.yml` runs the hosted `all` split (zmx plus the `timing`,
`sidebar`, and `nontiming` shards — not `announcement`) in its `release-tests`
job on every lane —
`v*` tag push, manual dispatch, and nightly cron — and blocks the signing job
until all four legs report success. A failed or cancelled leg blocks signing,
including when a runner never picks up the job.

This is safe to run automatically because those
lanes execute only trusted, maintainer-owned refs: a tag points at a commit
already on `main`, and the untrusted-pull-request trust boundary (see above)
does not apply. `release-tests` holds no environment or signing secrets, runs
before the `release` environment approval prompt, and reuses
`.github/actions/prepare-native` with cache writes allowed, matching the
release job's own cache posture.

The nightly lane still applies `nightly-gate` first: when tonight is skipped as
unchanged or main-red, `release-tests` and the release job skip along with it.
A red `release-tests` leg on a nightly run publishes nothing; the next cron
recovers on its own.

There is exactly one escape hatch: the `skip_tests` input on manual dispatch.
A maintainer can bypass the gate for an emergency by dispatching with
`skip_tests: true` (and `create_draft_release: true` to reach a draft). Tag
pushes and nightlies cannot be skipped — tags carry no inputs, and the
unattended lane keeps the gate precisely because nobody is watching. Bypassed
runs emit a prominent warning annotation in the signing job's log.

This gate does not change pull-request or merge-time policy. Merged breakage
that comment-triggered native CI misses is caught at tag/dispatch/nightly time
instead of at merge time — an intentional trade per the policy above.

## Troubleshooting

- No eyes reaction: confirm the comment is an exact supported command, the pull
  request is open and non-draft, the head repository matches this repository,
  and the actor is present in `MAINTAINER_LOGINS_JSON`.
- A result belongs to an older SHA: post a fresh command after the latest commit.
- Preparation is slow: inspect the action log for the cache key and cache-hit
  output. A miss intentionally rebuilds exact-pin Ghostty artifacts.
- An execution ref remains after a run: inspect `Native CI execution-ref
  cleanup`. The ref name must be under `native-ci-runs/run-`; do not delete
  unrelated branches.
- Tests fail: download the short-lived xUnit and log artifact before rerunning.
  Do not add blanket retries or increase the timeout to hide a failure.
- Tests crash in `swift_release_dealloc` with SIGBUS/SIGSEGV locally: this is
  the classic stale incremental `.build` signature after a type's stored
  payload layout changed (modules compiled against the old layout over-release
  it), and it is indistinguishable from a genuine memory-safety bug. Rule it
  out first with `swift package clean && ./script/swift-test.sh` before
  investigating the code. CI never exhibits it because CI always builds clean
  (including the release gate); there is intentionally no general `.build`
  cache.
- The staged build fails: reproduce with `./script/build_and_run.sh
  --stage-release` and verify `dist/awesoMux.app` with `codesign` locally.
- A required check is missing: confirm its stable job name and the separate
  `Require fast CI` ruleset; do not modify the existing `Protect main` ruleset.
