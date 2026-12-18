#!/usr/bin/env bash

parse_zig_version() {
  local version="$1"
  local major minor patch

  IFS='.' read -r major minor patch <<<"$version"
  patch="${patch%%[^0-9]*}"

  if [[ ! "$major" =~ ^[0-9]+$ || ! "$minor" =~ ^[0-9]+$ || ! "$patch" =~ ^[0-9]+$ ]]; then
    return 1
  fi

  printf '%s %s %s\n' "$major" "$minor" "$patch"
}

resolve_zig_candidate() {
  local candidate="$1"

  if [[ "$candidate" == */* ]]; then
    echo "$candidate"
  else
    command -v "$candidate" 2>/dev/null || echo "$candidate"
  fi
}

zig_is_compatible() {
  local candidate="$1"
  local required="$2"
  local version
  local required_parts candidate_parts
  local required_major required_minor required_patch
  local candidate_major candidate_minor candidate_patch

  [[ -x "$candidate" ]] || return 1
  version="$("$candidate" version 2>/dev/null | head -n 1)" || return 1

  required_parts="$(parse_zig_version "$required")" || return 1
  candidate_parts="$(parse_zig_version "$version")" || return 1

  read -r required_major required_minor required_patch <<<"$required_parts"
  read -r candidate_major candidate_minor candidate_patch <<<"$candidate_parts"

  [[ "$candidate_major" -eq "$required_major" ]] || return 1
  [[ "$candidate_minor" -eq "$required_minor" ]] || return 1
  [[ "$candidate_patch" -ge "$required_patch" ]] || return 1
  return 0
}

find_compatible_zig() {
  local required="$1" formula="$2"
  local brew_prefix candidate seen=""
  local candidates=()

  if command -v zig >/dev/null 2>&1; then
    candidates+=("$(command -v zig)")
  fi

  if command -v brew >/dev/null 2>&1; then
    brew_prefix="$(brew --prefix "$formula" 2>/dev/null || true)"
    if [[ -n "$brew_prefix" ]]; then
      candidates+=("$brew_prefix/bin/zig")
    fi
  fi

  candidates+=(
    "/opt/homebrew/opt/$formula/bin/zig"
    "/usr/local/opt/$formula/bin/zig"
  )

  for candidate in "${candidates[@]}"; do
    [[ -n "$candidate" ]] || continue
    case "$seen" in
      *"|$candidate|"*) continue ;;
    esac
    seen="$seen|$candidate|"

    if zig_is_compatible "$candidate" "$required"; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}
