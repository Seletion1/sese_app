#!/usr/bin/env bash
# Bumps sese_ride/pubspec.yaml version/build number and builds an obfuscated
# Android release App Bundle (.aab) with zero stale-cache mismatch.
#
# Usage:
#   ./scripts/build_sese_ride_aab.sh               # patch+build bump + release AAB
#   ./scripts/build_sese_ride_aab.sh --build-only  # build-only bump (+1) + release AAB
#   ./scripts/build_sese_ride_aab.sh --minor       # minor bump + release AAB
#   ./scripts/build_sese_ride_aab.sh --major       # major bump + release AAB

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/sese_ride"

"$ROOT_DIR/scripts/bump_version.sh" sese_ride "$@"

cd "$APP_DIR"
# Pass skipVersionBump=true so the Gradle hook does not double-bump after bump_version.sh.
flutter build appbundle --release \
  --obfuscate \
  --split-debug-info=build/app/outputs/symbols \
  --android-project-arg=skipVersionBump=true

echo "✓ Release AAB ready: $APP_DIR/build/app/outputs/bundle/release/app-release.aab"
