#!/bin/bash
set -e

cd /Users/micheal/sese_app/sese_ride

PUBSPEC="pubspec.yaml"

# Fetch the latest release from Shorebird (source of truth for versioning)
echo "🔍 Fetching latest Shorebird release..."
SHOREBIRD_OUTPUT=$(shorebird releases list 2>/dev/null || true)

# Extract the highest version from Shorebird releases list
# Lines look like: "1019323  1.0.25+27  android: active  3.47.7"
LATEST_SHOREBIRD=$(printf '%s\n' "$SHOREBIRD_OUTPUT" | python3 -c '
import re, sys
versions = []
for m in re.finditer(r"(\d+)\.(\d+)\.(\d+)\+(\d+)", sys.stdin.read()):
    nums = tuple(int(g) for g in m.groups())
    versions.append((nums, m.group(0)))
if versions:
    print(max(versions, key=lambda item: item[0])[1])
')

if [ -n "$LATEST_SHOREBIRD" ]; then
  BASE_VERSION="$LATEST_SHOREBIRD"
  echo "📦 Latest Shorebird release: $BASE_VERSION"
else
  # Fall back to pubspec.yaml if Shorebird has no releases yet
  BASE_VERSION=$(python3 - "$PUBSPEC" <<'PY'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"(?m)^[ \t]*version:[ \t]*(['\"]?)(\d+\.\d+\.\d+\+\d+)\1[ \t]*(?:#[^\r\n]*)?\r?$", text)
if not m:
    print(f"error: Could not parse 'version: X.Y.Z+BUILD' in {sys.argv[1]}", file=sys.stderr)
    sys.exit(1)
print(m.group(2))
PY
)
  echo "⚠️  No Shorebird releases found — using pubspec.yaml: $BASE_VERSION"
fi

# Parse and increment
NAME=$(echo "$BASE_VERSION" | cut -d'+' -f1)
CODE=$(echo "$BASE_VERSION" | cut -d'+' -f2)

MAJOR=$(echo "$NAME" | cut -d'.' -f1)
MINOR=$(echo "$NAME" | cut -d'.' -f2)
PATCH=$(echo "$NAME" | cut -d'.' -f3)

NEW_PATCH=$((PATCH + 1))
NEW_CODE=$((CODE + 1))
NEW_VERSION="${MAJOR}.${MINOR}.${NEW_PATCH}+${NEW_CODE}"

# Update pubspec.yaml (preserving inline comments and line endings)
CURRENT_PUBSPEC=$(python3 - "$PUBSPEC" "$NEW_VERSION" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
new_ver = sys.argv[2]
text = p.read_text(encoding="utf-8")
m = re.search(r"(?m)^([ \t]*version:[ \t]*)(['\"]?)(\d+\.\d+\.\d+\+\d+)\2([ \t]*(?:#[^\r\n]*)?)(\r?)$", text)
if not m:
    print(f"error: Could not find valid 'version: X.Y.Z+BUILD' line in {p}", file=sys.stderr)
    sys.exit(1)
old_ver = m.group(3)
new_line = f"{m.group(1)}{m.group(2)}{new_ver}{m.group(2)}{m.group(4)}{m.group(5)}"
p.write_text(text[:m.start()] + new_line + text[m.end():], encoding="utf-8")
print(old_ver)
PY
)
echo "🚀 Version bumped: $CURRENT_PUBSPEC -> $NEW_VERSION (based on Shorebird latest: $BASE_VERSION)"

shorebird release android
