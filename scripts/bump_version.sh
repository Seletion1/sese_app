#!/usr/bin/env bash
# Automatically increments version & build number in pubspec.yaml for SeseRide
# (default: --patch, e.g. 1.0.56+57 -> 1.0.57+58). Supports --build-only, --patch,
# --minor, --major, --dry-run, and --pubspec <path>.
#
# Usage:
#   ./scripts/bump_version.sh sese_ride
#   ./scripts/bump_version.sh sese_ride --build-only
#   ./scripts/bump_version.sh sese_ride --minor
#   ./scripts/bump_version.sh sese_ride --major
#   ./scripts/bump_version.sh sese_ride --dry-run

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="sese_ride"
MODE="patch"
DRY_RUN=0
PUBSPEC_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    sese_ride|sese_hub|all)
      TARGET="$1"
      shift
      ;;
    --build-only|--build)
      MODE="build-only"
      shift
      ;;
    --patch)
      MODE="patch"
      shift
      ;;
    --minor)
      MODE="minor"
      shift
      ;;
    --major)
      MODE="major"
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --pubspec)
      PUBSPEC_OVERRIDE="$2"
      shift 2
      ;;
    *)
      echo "Usage: $0 [sese_ride|sese_hub|all] [--build-only|--patch|--minor|--major] [--dry-run] [--pubspec <path>]" >&2
      exit 1
      ;;
  esac
done

bump_pubspec() {
  local app_name="$1"
  local pubspec="${PUBSPEC_OVERRIDE:-$ROOT_DIR/$app_name/pubspec.yaml}"

  if [[ ! -f "$pubspec" ]]; then
    echo "Error: $pubspec not found" >&2
    exit 1
  fi

  python3 - "$pubspec" "$app_name" "$MODE" "$DRY_RUN" <<'PY'
import pathlib, re, sys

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

next_build = build + 1
if mode == "major":
    major, minor, patch = major + 1, 0, 0
elif mode == "minor":
    minor, patch = minor + 1, 0
elif mode == "patch":
    patch += 1

new_v = f"{major}.{minor}.{patch}+{next_build}"

if dry_run:
    print(f"[DRY-RUN] Bumped {app_name}: {old_v} -> {new_v}")
    sys.exit(0)

new_line = f"{prefix}{quote}{new_v}{quote}{suffix}{cr}"
p.write_text(text[: m.start()] + new_line + text[m.end() :], encoding="utf-8")
print(f"Bumped {app_name}: {old_v} -> {new_v}")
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
