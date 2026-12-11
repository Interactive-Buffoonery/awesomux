# Ghostty Integration

awesoMux vendors Ghostty (MIT, `https://github.com/ghostty-org/ghostty.git`) as
the pinned submodule `vendor/ghostty`. awesoMux-only extensions live in
`native/ghostty/` and are applied to a generated build copy by
`script/prepare_ghostty_source.py`; the submodule and its pin stay unchanged.
The libxev kqueue patch is explained in [`native/libxev/README.md`](../native/libxev/README.md).
For terminal color regressions, see [terminal color diagnostics](terminal-color-diagnostics.md).

## Build The XCFramework

Prerequisites:

- Full Xcode selected with `xcode-select`.
- Zig available on `PATH`.
- Ghostty submodules initialized if its build asks for them.

```sh
./script/build_ghostty_xcframework.sh
```

The script builds the native macOS XCFramework only, which is faster than a
universal Apple-platform framework.

Ghostty combines libghostty and all of its C/C++ dependency archives into a
single `libghostty-internal-fat.a` (copied here as `libghostty-fat.a`), which
the app force-loads alone. Run this script before `swift build` or `swift test`
on a fresh checkout. The app run script does this automatically if the local
archives are missing.

The script publishes atomically: artifacts are assembled under a transient
`.build/ghostty/.staging.<pid>/` directory and swapped into place at the end.
Stray `.staging*` or `*.old` entries under `.build/ghostty/` are leftovers
from an interrupted run — safe to delete, and cleaned up automatically on the
next build.

Current Ghostty artifacts link cleanly with the default linker. `ld_classic` is
deprecated; do not reintroduce it unless a new blocker is captured with current
linker output.

## Pane environment contract

awesoMux sets these variables in every pane; your shell decides what to do
with them.

- `TERM=xterm-ghostty`, `COLORTERM=truecolor`, and a light/dark `COLORFGBG`
  advertise terminal capability.
- `TERM_PROGRAM=awesoMux` (with `TERM_PROGRAM_VERSION` set to the app's bundle
  version) names the terminal for env-trusting tools, while
  `TERM=xterm-ghostty` stays the Ghostty-capability signal. Fastfetch 2.71.0
  looks at the process tree first, so it can show `amx` even when
  `TERM_PROGRAM` is `awesoMux`. Background `amx` sessions spawned before an
  identity change keep their original env until the session itself is
  recreated — a live process's environment can't be rewritten from outside.
- `AWESOMUX_PROFILE=production|development|development:<id>` is set after
  inherited values are scrubbed, so profile-aware maintenance commands target
  the app that created the pane.
- Compact terminal surfaces export `AWESOMUX_COMPACT_TERMINAL=1`. The Floating
  Panel also keeps its narrower `AWESOMUX_FLOATING_PANEL=1` marker; the global
  Pop-up Terminal does not pretend to be a Floating Panel. For example, a zsh
  startup file can keep fastfetch out of both compact surfaces:

  ```zsh
  [[ -z ${AWESOMUX_COMPACT_TERMINAL:-} ]] && fastfetch
  ```

To display awesoMux's name and version, run this in a local awesoMux pane.
It shows only the Terminal line and leaves your config files unchanged.
Fastfetch 2.71.0 no longer supports `--terminal-format`.

```zsh
if [[ ${TERM_PROGRAM:-} == awesoMux &&
      -z ${TMUX:-} &&
      -z ${SSH_CONNECTION:-} &&
      -z ${SSH_CLIENT:-} &&
      -z ${SSH_TTY:-} ]]; then
  fastfetch --config - <<'JSON'
{"logo":null,"modules":[{"type":"terminal","format":"{$TERM_PROGRAM} {$TERM_PROGRAM_VERSION}"}]}
JSON
else
  fastfetch
fi
```

When tmux or SSH markers are set, this runs ordinary fastfetch. These
environment checks are only a guard: inherited values may be stale, and the
version may be empty.

## Patching a vendored dependency for local diagnostics

If you ever need to add temporary diagnostic instrumentation to a vendored
Zig dependency (e.g. libxev) to debug it in place, three separate traps stack
on top of each other (see `Interactive-Buffoonery/awesomux#176`):

1. **Wrong cache location.** `script/build_ghostty_xcframework.sh` fetches
   dependencies into a **project-local** `ZIG_GLOBAL_CACHE_DIR`
   (`.build/ghostty/zig-global-cache-<mode>/p/<pkg>-<hash>/`), not the default
   `~/.cache/zig/p/`. Patch the file under `.build/ghostty/...`, not the user
   global cache — the latter is never read by this build.
2. **The build script wipes that exact directory on every invocation**
   (`rm -rf "$AWESOMUX_ZIG_CACHE_DIR" "$AWESOMUX_ZIG_GLOBAL_CACHE_DIR"`
   unconditionally). Re-running the script to pick up a patch destroys the
   patch first. To test a patch: edit the real
   `script/build_ghostty_xcframework.sh` in place to skip clearing
   `$AWESOMUX_ZIG_GLOBAL_CACHE_DIR` for that one run, build, then
   `git checkout -- script/build_ghostty_xcframework.sh` immediately after
   (confirm clean via `git status --short`). Check `git diff` on the script
   *before* the temporary edit — `git checkout --` discards ALL local edits
   to the file, including unrelated ones you had in flight; stash or save
   those first. Do not copy the script elsewhere
   to edit it — its `ROOT_DIR` is computed relative to its own location and
   breaks if run from a different path.
3. **SwiftPM will not relink against the rebuilt archive.** `Package.swift`
   links `libghostty-fat.a` via a raw path string inside `GhosttyKitLinker`'s
   `unsafeFlags` (`-Xlinker -force_load -Xlinker <path>`). SwiftPM/llbuild
   treats that as opaque command-line text and never stats the archive — the
   link step looks "up to date" no matter how many times the archive's
   *content* changes, so `swift build`/`./script/build_and_run.sh` reports
   "Build complete!" without actually relinking. Force it by deleting the stale
   output before rebuilding:

   ```bash
   rm .build/arm64-apple-macosx/release/awesoMux   # and/or debug/, matching your build config
   ./script/build_and_run.sh build
   ```

   Verify with `strings dist/awesoMux.app/Contents/MacOS/awesoMux | grep -q
   '<your diagnostic string>'` before trusting a rebuild — this is systemic
   and will recur on every future Ghostty/libxev rebuild until the target
   moves to a real `binaryTarget` (which SwiftPM does checksum) or the build
   script gains a staleness guard for the linked archive.

## Updating The Pin

```sh
cd vendor/ghostty
git fetch --tags
git checkout <new-tag-or-commit>
cd ../..
git add vendor/ghostty
```

After updating, rebuild the XCFramework and run the awesoMux test/build checks.
Zig 0.17.1's build runner has crashed at `-j2` on one Mac while `-j1`
succeeded; if a pin build crashes inside Zig's build runner, retry at `-j1`
before suspecting the pin.
