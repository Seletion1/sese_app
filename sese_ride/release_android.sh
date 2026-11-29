#!/bin/bash
set -e

cd /Users/micheal/sese_app/sese_ride

PUBSPEC="pubspec.yaml"

# Fetch the latest release from Shorebird (source of truth for versioning)
echo "🔍 Fetching latest Shorebird release..."
SHOREBIRD_OUTPUT=$(shorebird releases list 2>/dev/null || true)

# Extract the highest version from Shorebird releases list
# Lines look like: "1019323  1.0.25+27  android: active  3.47.7"
LATEST_SHOREBIRD=$(echo "$SHOREBIRD_OUTPUT" \
  | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+\+[0-9]+' \
  | sort -t. -k1,1n -k2,2n -k3,3n \
  | tail -1)

if [ -n "$LATEST_SHOREBIRD" ]; then
  BASE_VERSION="$LATEST_SHOREBIRD"
  echo "📦 Latest Shorebird release: $BASE_VERSION"
else
  # Fall back to pubspec.yaml if Shorebird has no releases yet
  BASE_VERSION=$(grep "^version:" "$PUBSPEC" | awk '{print $2}')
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

# Update pubspec.yaml
CURRENT_PUBSPEC=$(grep "^version:" "$PUBSPEC" | awk '{print $2}')
sed -i '' "s/^version: .*/version: ${NEW_VERSION}/" "$PUBSPEC"
echo "🚀 Version bumped: $CURRENT_PUBSPEC -> $NEW_VERSION (based on Shorebird latest: $BASE_VERSION)"

shorebird release android
