# Test organization

These rules apply when changing existing tests, or when an isolation test is
required under [`AGENTS.md`](../AGENTS.md). They are not a request to add unit
coverage after a production change. `script/test.sh` owns the test groups and
their filters.

## Naming

- Name files `<Subject>Tests.swift` after the behavior or production type under
  test.
- Name suites after the subject they cover.
- Name tests for the condition and expected outcome.
- Do not use issue or pull request numbers as the main test name.

## Folders

- Put tests under `Tests/<ProductionTarget>Tests`.
- Use a feature subfolder when several related test files are easier to find
  together. Keep a single test file at the target root.
- Do not create a separate folder hierarchy that duplicates production folders
  without making the tests easier to find.

## Ownership

- Put a test in the lowest production target that can exercise the behavior.
- Unit tests use controlled inputs and do not require the running app or a real
  external boundary.
- Adapter tests exercise one boundary, such as a helper protocol or process
  interface, while keeping the behavior on the other side controlled.
- System tests exercise app or operating-system integration. Tests that import
  the `awesoMux` executable remain in the system group until a later change
  extracts the behavior into a lower target.

## Serialization

- Tests run concurrently by default.
- Use `.serialized` only when tests share process-wide or operating-system state
  that cannot be isolated, such as AppKit lifecycle state, environment changes,
  or one fixed socket endpoint.
- A serialized suite must restore the shared state it changes.
- Do not serialize a suite to hide a race or timing failure. Replace the shared
  state or timing dependency instead.
- Serialize the smallest affected suite, not the full test group.

## Waits

`script/check_test_waits.sh` and `ProcessWaitBoundedGuardTests` enforce these;
the reasons live beside them.

- Use controlled clocks, gates, or event sources in production, unit, and
  adapter tests. Real sleeps and polling are allowed only in `Tests/awesoMuxTests`
  and must stay bounded.
- Never call `Process.waitUntilExit()` in a test. Use
  `try process.waitUntilExitEventually()` from `AwesoMuxTestSupport`; in a
  `defer`, wrap it in `#expect(throws: Never.self)` rather than `try?`. Drain
  pipes concurrently with the wait, because a blocking read before it can still
  hang forever.
- Never write a bare sentinel spin in a shell fixture. Use
  `ShellWait.untilExists(path:)` or `ShellWait.untilExists(variable:)`.

## Local API end-to-end checks

Build `awesomux-agent` and `local-api-e2e` in the same configuration. Pass
the helper path and a fresh artifact directory to `local-api-e2e` for the
contract and transport checks. If the build uses Xcode's dynamic
`Testing.framework`, symlink that framework into the bin directory beside
`local-api-e2e` so the harness and its child processes can find it.

The native pane checks use Ghostty and require macOS 26 or newer. Prepare
Ghostty with `./script/ensure_ghostty_artifacts.sh`, then run the Debug
fixture with an isolated home directory.

```sh
swift build --product awesomux-agent
AWESOMUX_PANE_IO_E2E=1 swift build --product local-api-e2e
artifacts="$(mktemp -d "$PWD/.build/pane-io-e2e.XXXXXX")"
mkdir -p "$artifacts/home/Library/Application Support"
HOME="$artifacts/home" CFFIXED_USER_HOME="$artifacts/home" XDG_CONFIG_HOME="$artifacts" \
  .build/debug/local-api-e2e --pane-io .build/debug/awesomux-agent "$artifacts"
```

Use `--discovery` in place of `--pane-io` to check helper help, live grant
changes and connection diagnostics. The fixture uses `sandbox-exec` to
exercise a real macOS denial against its own listening socket.

Use `./script/local-api-e2e/watch.sh` to exercise the bundled helper, the
app's Local API service, a native Ghostty surface and the pinned zmx daemon
together. The script uses a fresh home, API profile and daemon directory.
Its output identifies the directory containing the captured JSON lines.

Run `script/verified-kill-e2e/run.py` after `script/build_amx.sh` to check
that End Session never kills a daemon that replaced the one it approved.
