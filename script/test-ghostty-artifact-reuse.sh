#!/usr/bin/env bash
# Checks that a worktree reuses Ghostty artifacts only from a worktree that built
# the same pin. A wrong match would link the app against the wrong terminal core.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMP_DIR="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/ghostty-reuse.XXXXXX")" && pwd -P)"
trap 'rm -rf "$TEMP_DIR"' EXIT
unset AWESOMUX_GHOSTTY_OPTIMIZE AWESOMUX_GHOSTTY_REQUIRE_PIN_MATCH

# shellcheck source=script/ghostty_link_archives.sh
source "$ROOT_DIR/script/ghostty_link_archives.sh"

git clone --quiet --shared "$ROOT_DIR" "$TEMP_DIR/main"
git -C "$TEMP_DIR/main" worktree add --quiet --detach "$TEMP_DIR/built"
git -C "$TEMP_DIR/main" worktree add --quiet --detach "$TEMP_DIR/fresh"
for checkout in main built fresh; do
  cp "$ROOT_DIR/script/ensure_ghostty_artifacts.sh" "$TEMP_DIR/$checkout/script/"
done

artifacts="$TEMP_DIR/built/.build/ghostty"
mkdir -p "$artifacts/GhosttyKit.xcframework/macos-arm64/Headers" \
  "$artifacts/share/terminfo/78" "$artifacts/share/ghostty/shell-integration"
touch "$artifacts/GhosttyKit.xcframework/macos-arm64/Headers/ghostty.h" \
  "$artifacts/share/terminfo/78/xterm-ghostty"
for archive in "${GHOSTTY_LINK_ARCHIVES[@]}"; do
  destination="$artifacts/$(ghostty_link_archive_dest_path "$archive")"
  mkdir -p "$(dirname "$destination")"
  echo sibling > "$destination"
done
echo 0 > "$artifacts/.built-zig-version"
echo ReleaseFast > "$artifacts/.built-optimize"
python3 "$TEMP_DIR/built/script/prepare_ghostty_source.py" --fingerprint > "$artifacts/.built-awesomux-extension"

# Without a match the script falls through to a rebuild, which stops here because
# the submodule is not initialized.
expect_no_reuse() {
  if "$TEMP_DIR/fresh/script/ensure_ghostty_artifacts.sh" >/dev/null 2>&1 \
      || [[ -e "$TEMP_DIR/fresh/.build/ghostty" ]]; then
    echo "error: reused artifacts from a worktree with $1" >&2
    exit 1
  fi
}

echo 0000000000000000000000000000000000000000 > "$artifacts/.built-from-sha"
expect_no_reuse "a different Ghostty pin"

git -C "$TEMP_DIR/built" rev-parse HEAD:vendor/ghostty > "$artifacts/.built-from-sha"
echo "# changed" >> "$TEMP_DIR/built/script/zig_toolchain.sh"
touch -t 200001010000 "$TEMP_DIR/built/script"/*.sh
expect_no_reuse "a different build script"

git -C "$TEMP_DIR/built" checkout --quiet -- script/zig_toolchain.sh
touch -t 209901010000 "$TEMP_DIR/built/script/zig_toolchain.sh"
expect_no_reuse "a build script newer than the artifacts"

touch -t 200001010000 "$TEMP_DIR/built/script/zig_toolchain.sh"
blob="$(git -C "$TEMP_DIR/built" hash-object -w "$artifacts/.built-optimize")"
git -C "$TEMP_DIR/built" update-index --add --cacheinfo "100644,$blob,.BUILD/ghostty/.built-optimize"
expect_no_reuse "artifacts committed to its branch"

git -C "$TEMP_DIR/built" reset --quiet
"$TEMP_DIR/fresh/script/ensure_ghostty_artifacts.sh"
if [[ -L "$TEMP_DIR/fresh/.build/ghostty" ]] || ! diff -r "$artifacts" "$TEMP_DIR/fresh/.build/ghostty"; then
  echo "error: exact-pin artifacts were not cloned from the other worktree" >&2
  exit 1
fi

echo "test-ghostty-artifact-reuse: all passed."
