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
#   ./scripts/bump_version.sh sese_ride --dry-run      # preview only, no writes

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="all"
MODE="patch"
DRY_RUN=0

for arg in "$@"; do
  case "$arg" in
    sese_ride|sese_hub|all)
      TARGET="$arg"
      ;;
    --build-only)
      MODE="build-only"
      ;;
    --dry-run)
      DRY_RUN=1
      ;;
    *)
      echo "Usage: $0 [sese_ride|sese_hub|all] [--build-only] [--dry-run]" >&2
      exit 1
      ;;
  esac
done

bump_pubspec() {
  local app_name="$1"
  local pubspec="$ROOT_DIR/$app_name/pubspec.yaml"

  if [[ ! -f "$pubspec" ]]; then
    echo "Error: $pubspec not found" >&2
    exit 1
  fi

  python3 - "$pubspec" "$app_name" "$MODE" "$DRY_RUN" <<'PY'
import pathlib
import re
import sys

p = pathlib.Path(sys.argv[1])
app_name = sys.argv[2]
mode = sys.argv[3]
dry_run = sys.argv[4] == "1"

text = p.read_text(encoding="utf-8")
m = re.search(
    r"(?m)^([ \t]*version:[ \t]*)(['\"]?)(\d+)\.(\d+)\.(\d+)\+(\d+)\2([ \t]*(?:#[^\r\n]*)?)(\r?)$",
    text,
)
if not m:
    print(f"Error: Could not find valid 'version: X.Y.Z+B' line in {p}", file=sys.stderr)
    sys.exit(1)

prefix, quote, major_s, minor_s, patch_s, build_s, suffix, cr = m.groups()
major, minor, patch, build = int(major_s), int(minor_s), int(patch_s), int(build_s)
old_v = f"{major}.{minor}.{patch}+{build}"
next_patch = patch if mode == "build-only" else patch + 1
next_build = build + 1
new_v = f"{major}.{minor}.{next_patch}+{next_build}"

if dry_run:
    print(f"[{app_name}] DRY RUN: {old_v} -> {new_v} ({p})")
    sys.exit(0)

new_line = f"{prefix}{quote}{new_v}{quote}{suffix}{cr}"
p.write_text(text[: m.start()] + new_line + text[m.end() :], encoding="utf-8")
print(f"[{app_name}] Bumped version: {old_v} -> {new_v}")
PY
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
esac
