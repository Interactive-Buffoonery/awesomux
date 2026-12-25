#!/usr/bin/env bash
#
# Canonical Ghostty archive list for the artifact scripts. Package.swift cannot
# source shell files; keep these paths in sync with Package.swift.

GHOSTTY_LINK_ARCHIVES=(
  libghostty-fat.a
)

ghostty_link_archive_source_name() {
  local archive="$1"

  case "$archive" in
    libghostty-fat.a)
      echo "libghostty-internal-fat.a"
      ;;
    *)
      echo "$archive"
      ;;
  esac
}

ghostty_link_archive_dest_path() {
  local archive="$1"

  echo "GhosttyKit.xcframework/macos-arm64/$archive"
}

# Identifies the scripts that decide how Ghostty is built in the checkout at $1.
ghostty_build_scripts_digest() {
  (cd "$1/script" && shasum -a 256 build_ghostty_xcframework.sh ghostty_link_archives.sh zig_toolchain.sh) \
    | shasum -a 256
}
