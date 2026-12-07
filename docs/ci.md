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

The fast guard job runs independent checks in parallel after setup. The
formatter fixtures remain sequential because they modify the checkout and Git
index. Changed-line wait and format checks run in parallel only after
those fixtures finish and clean up.

The ruleset does not require a branch to be up to date before merging. Other
checks, including pull-request sizing and native CI, remain useful but advisory.

The strongest pre-PR gate remains local:

```sh
./script/preflight.sh
```

Native preparation installs Node.js 24 for Swift test fixtures. Local
contributors need Node.js 22.6 or newer on `PATH`. The Pi integration regression
test validates support for
`--experimental-strip-types` before evaluating the bundled TypeScript template;
an unsupported runtime fails with an explicit prerequisite diagnostic.

It runs the fast guards, the complete Swift suite, and the existing staged-app
build, signing, and launch verification. For headless validation, use
`./script/preflight.sh --checks-only`: it runs all the same guards and tests,
omitting only the final `./script/build_and_run.sh --verify`. A checks-only
pass leaves staged-app build, signing, and launch verification unverified;
it is not a full preflight pass. Unknown arguments are rejected.

Run focused native groups with:

```sh
./script/test.sh unit
./script/test.sh adapter
./script/test.sh system
./script/test.sh zmx
./script/test.sh all
```

## Manual verification harnesses

Run the relevant harness when changing its area and retain its logs, report,
or screenshots with the review. These are manual gates; preflight and hosted
CI do not run them. Commands below run from the repository root on macOS;
linked guides describe prerequisites and the limits of each proof.

- Remote Markdown queued admission: `python3 script/verify_remote_markdown_admission.py`; [proof and UI follow-up](verification/remote-markdown-admission.md).
- Remote Markdown authorization: `python3 script/verify_remote_markdown_authorization.py`; [proof and limits](verification/remote-markdown-authorization.md).
- Remote Markdown SSH transport and quoting: `python3 script/verify-remote-markdown-transport.py --host <SSH-alias> --report .build/verification/remote-markdown-transport.json`; [verification guide](verification/unmanaged-ssh-file-links.md).
- Stale local hostname titles: `python3 script/verify-stale-hostname-title.py --output /tmp/issue-698.log`; [proof and native checklist](verification/stale-local-hostname-title.md).
- OpenCode V2 shared-server status and managed installation: follow [the isolated checks](../script/opencode-integration-e2e/README.md); the real CLI harness retains `report.json` and per-client helper receipts.
- Installed Codex plugin discovery: `./script/test_live_codex_plugin.sh` probes hooks through the production app-server client; requires an installed plugin.
- Companion pairing and authenticated requests: `./script/run_companion_pairing_e2e.sh`; writes per-run logs and `result.json` under `/tmp/companion-pairing-e2e/`.
- Deterministic native terminal lifecycle: `python3 script/terminal-lifecycle-e2e/run.py --output /tmp/terminal-lifecycle-run`; [prerequisites, contracts, freshness, and evidence](../script/terminal-lifecycle-e2e/README.md).
- Sidebar attention projections and navigation: `python3 script/sidebar-attention-e2e/run.py --output /tmp/sidebar-attention-run`; retains `journey.log`, `report.json`, and `source.json`; [scope and evidence](../script/sidebar-attention-e2e/README.md). This does not launch the app or verify hook transport.
- Terminal-file validation, quoting, and simulated default registration: `./script/default-terminal-e2e/run.sh --output /tmp/default-terminal-run`; [deadlines, evidence, and limits](../script/default-terminal-e2e/README.md). This does not change OS associations or verify native consent/Gatekeeper behavior.
- Floating-panel workspace rebinding: `./script/smoke-floating-rebind.sh`; requires macOS Accessibility access and a staged development app, and prints artifact paths.
- Unmanaged SSH provider identity: follow [the fixture and screenshot checklist](../script/agent-identity-e2e/README.md), starting with `ssh -t localhost python3 "$PWD/script/agent-identity-e2e/fixture.py"`.
- Codex subprocess lifecycle and transport: `python3 script/codex-transport-e2e/run.py --contracts`; [cases and report locations](../script/codex-transport-e2e/README.md).
- Local API client peer closure: `python3 script/local-api-e2e/verify-peer-close.py --output .build/local-api-peer-close`; retain its report; [full local API verification](local-agent-api.md#repeatable-verification).
- SSH terminal compatibility: follow [the generated-integration run command](../script/ssh-terminal-e2e/README.md) for `python3 script/ssh-terminal-e2e/run.py`; retain `report.txt` and logs.
- Backend reaping ownership and failures: `./script/amx-reap-e2e.sh`; [scenario report](amx-reap-e2e-report.md).
- Remote browser forwarding: `./script/test-remote-browser-e2e.sh`; [journey and UI follow-up](remote-browser-forwarding.md#real-ssh-end-to-end-check).
- Read-only skill archive packaging: `python3 -B script/test-dot-skill-package.py`; retains a reproducible archive and `report.json` under `.build/dot-skill-e2e/`.

The Companion pairing harness checks the macOS firewall after staging the app and
before launching. With the firewall enabled, the exact staged executable path
(`dist/awesoMux.app/Contents/MacOS/awesoMux` in that checkout) must have an
Allow incoming connections record, and Block all incoming connections must be
off. Missing or blocked entries print shell-quoted commands for manual approval;
the harness never changes firewall settings. Query failures stop the run.

## Local menu gate

For menu-touching changes, also run the opt-in [launched-app menu check](../script/menu-e2e/README.md).
It captures the running app's real `NSApp.mainMenu` and compares titles, order,
separators, enablement and key equivalents against a reviewed observed baseline.
Capture-only mode does not assert a regression pass. The harness uses a fresh
bundle/profile and verifies its owned staging/app groups have exited before
cleanup; it requires no Accessibility grant.
Workspace and compact-surface transitions remain separate manual/E2E coverage.
The existing `script/smoke-floating-rebind.sh` covers one floating-panel rebind
journey and needs existing Accessibility authorization. Neither check runs in
preflight or hosted CI by default; no paid macOS runner is added.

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
other arguments are rejected. The workflow reacts with eyes only after the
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

The `all` scope runs the existing interfaces rather than introducing another
build system. Hosted native CI and `release.yml` use four parallel test jobs
plus a release-build job:

```sh
./script/test.sh zmx         # vendored Zig backend suite
./script/test.sh timing      # one runner, one swift test process
./script/test.sh sidebar     # a second runner, AppKit-heavy sidebar suites
./script/test.sh nontiming   # a third runner, remaining tests minus announcement
./script/build_and_run.sh --stage-release   # after all test jobs succeed
codesign --verify --deep --strict --verbose=2 dist/awesoMux.app
```

Local `./script/test.sh all` also runs `./script/test.sh announcement` between
`sidebar` and `nontiming`. Hosted `all` does not; `nontiming` skips those
suites, so announcement tests are uncovered on `/ci all` and the release gate.
See [`testing.md`](testing.md) for the live group-to-target map.

The zmx job installs the Zig version declared by `vendor/zmx` and runs from the
package directory. This avoids Zig 0.16's relative `--build-file` build-root
failure and keeps zmx's toolchain independent from the app's Ghostty toolchain.

`timing` isolates the suites that make real, synchronous, blocking OS calls
(Unix-socket handshakes, subprocesses, file watchers, file locks) into their
own `swift test` process. The Pi hook deadline fixture runs in this shard too,
so its real one-second helper timeout is measured without the bulk suite.
Swift Testing schedules `@Test`s concurrently within
one process regardless of the `swift test --parallel` flag; when those
blocking calls and ~4600 unrelated tests share one process on a
CPU-constrained hosted runner, the shared Swift Concurrency thread pool starves
and even unrelated tests can miss real-clock deadlines. Isolating those suites
removes that cross-suite contention. The timing shard also includes
`MarkdownDiffLineStylingTests`, whose large-document fold measures real layout
time against a performance ceiling; running it alongside thousands of tests
measures contention as well as layout cost. The `sidebar` shard separately bounds
concurrent AppKit animation waits; those suites can reach the dispatch thread
soft limit when scheduled with the rest of the target even without the timing
suites. `nontiming` contains the remaining tests (`all` minus `timing`,
`sidebar`, and `announcement`). Local `./script/test.sh all` and
`./script/preflight.sh` run zmx and the four Swift shards sequentially, reusing
the first Swift shard's build for the others. Hosted `all` omits `announcement`.

The sidebar shard enables the test-only AppKit host with
`AWESOMUX_APPKIT_TEST_HOST=1`. It starts `NSApplication` before tests run so
AppKit event-loop stops cannot end Swift's async main loop before the test
report is written. Use the same environment variable for focused hosted sidebar
tests through `./script/swift-test.sh`. The host does not run in the app or in
the separate XCTest process.

The `timing`, `sidebar`, `announcement`, and `nontiming` entry points validate
reports for both local and CI runs. Without `--xunit-output`, reports go in a
temporary directory printed at startup; local `all` puts all shard reports in
one directory.
Each of those Swift shards must produce a complete report with at least one
executed Swift Testing case. An exit status of zero without a complete report
fails the gate; the reports remain available for diagnosis. If a cull empties
a named shard, update its filter and the local `all` sequence in
`script/test.sh`, plus the fixed group lists in
`.github/workflows/native-ci-executor.yml` and `.github/workflows/release.yml`,
in the same change. Otherwise, a dispatched empty shard fails report validation.

`./script/test.sh all` intentionally rejects additional `swift test` arguments:
the old fallback ran every test in one process and could exhaust AppKit's
dispatch-thread limit. Use `zmx`, `timing`, `sidebar`, `announcement`, and
`nontiming` explicitly when you need custom arguments. Give each shard a
distinct path when collecting `--xunit-output`.

Manual `unit`/`adapter`/`system` dispatches stay single jobs, unaffected by the
split.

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

The shared `.github/actions/prepare-native` action assumes the caller has
already checked out the exact target. It reads the committed Ghostty gitlink and
the active Xcode identity, then restores `.build/ghostty` with a cache key that
includes:

- cache namespace;
- operating system and architecture;
- Ghostty SHA and optimize mode;
- pinned Swift version; and
- Xcode version and build identity.

On a miss, the action installs pinned Zig and the Metal toolchain as needed,
then runs `script/ensure_ghostty_artifacts.sh` with exact-pin enforcement. There
is no general `.build` cache.

Slash-command and native `workflow_dispatch` runs are restore-only at the
action level and execute in a unique disposable branch cache scope. This second
boundary matters because a process running in an Actions job can access the
cache service token even when the workflow never invokes a save action. The signed release workflow keeps its existing provisioning
and cache behavior.

## Results and artifacts

Every native job uploads `.build/test-results/` for three days. The artifact
contains:

- `native-ci.xml`, an xUnit report from the selected test group or an explicit
  infrastructure failure report; and
- `native-ci.log`, the captured test, staging, and signature output.

The Actions summary records the scope, exact SHA, trigger, duration, result, and
artifact link. Native CI is advisory; failures should still be investigated and
classified as product/test, runner, or workflow infrastructure failures.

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
until all four legs are green. This is safe to run automatically because those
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
