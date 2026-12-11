# vendor/

Third-party code lives here, all MIT/Apache-2.0/BSD/permissive only. Never anything GPL.

## Dependencies

- `vendor/ghostty/` — git submodule of `ghostty-org/ghostty` (MIT), pinned; `git submodule status` shows the commit.

Ghostty's Darwin `GhosttyKit.xcframework` is built from the submodule with [`../script/build_ghostty_xcframework.sh`](../script/build_ghostty_xcframework.sh).
See [`../docs/ghostty-integration.md`](../docs/ghostty-integration.md).

## Rules

- Submodules pinned to a tag or specific commit, not `main`.
- License of each dep documented in this README before it's added.
- No GPL. Period. Reading GPL'd source while writing awesoMux code is a GPL contamination risk.
