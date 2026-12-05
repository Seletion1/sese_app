#!/usr/bin/env bash
# Automatically increments the patch version and build number in pubspec.yaml
# (e.g. 1.0.38+39 -> 1.0.39+40) so every Play Store / App Store release build
# gets a strictly increasing versionName and versionCode.
#
# Usage:
#   ./scripts/bump_version.sh sese_ride
#   ./scripts/bump_version.sh sese_hub
#   ./scripts/bump_version.sh all
#   ./scripts/bump_version.sh sese_ride --build-only   # increments only +buildNumber

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${1:-all}"
MODE="${2:-patch}"

bump_pubspec() {
  local app_name="$1"
  local pubspec="$ROOT_DIR/$app_name/pubspec.yaml"

  if [[ ! -f "$pubspec" ]]; then
    echo "Error: $pubspec not found" >&2
    exit 1
  fi

  local current_line
  current_line="$(grep -E '^version:[[:space:]]*[0-9]+\.[0-9]+\.[0-9]+\+[0-9]+' "$pubspec" | head -n 1 || true)"
  if [[ -z "$current_line" ]]; then
    echo "Error: Could not find semantic 'version: X.Y.Z+B' line in $pubspec" >&2
    exit 1
  fi

  local current_ver="${current_line#version:}"
  current_ver="$(echo "$current_ver" | tr -d '[:space:]')"

  local semver="${current_ver%%+*}"
  local build="${current_ver##*+}"

  IFS='.' read -r major minor patch <<< "$semver"

  local next_patch="$patch"
  if [[ "$MODE" != "--build-only" ]]; then
    next_patch=$((patch + 1))
  fi
  local next_build=$((build + 1))
  local next_ver="${major}.${minor}.${next_patch}+${next_build}"

  # Cross-platform in-place replacement (macOS & Linux)
  python3 - "$pubspec" "$current_ver" "$next_ver" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1])
old_v, new_v = sys.argv[2], sys.argv[3]
text = p.read_text(encoding="utf-8")
updated = text.replace(f"version: {old_v}", f"version: {new_v}", 1)
assert updated != text, f"Failed to update version in {p}"
p.write_text(updated, encoding="utf-8")
PY

  echo "[$app_name] Bumped version: $current_ver -> $next_ver"
}

case "$TARGET" in
  sese_ride)
    bump_pubspec "sese_ride"
    ;;
  sese_hub)
    bump_pubspec "sese_hub"
    ;;
  all)
    bump_pubspec "sese_ride"
    bump_pubspec "sese_hub"
    ;;
  *)
    echo "Usage: $0 [sese_ride|sese_hub|all] [--build-only]" >&2
    exit 1
    ;;
esac
