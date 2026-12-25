#!/usr/bin/env bash
# Build an engine-less (< 45 MB) self-signed FamilyPocket iOS IPA without NodeMobile or iSH.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP_DIR="$ROOT/app"
OUT_DIR="${1:-$ROOT/build/ipa}"
mkdir -p "$OUT_DIR"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: iOS IPA signing requires macOS with Xcode installed." >&2
  exit 1
fi

# Verify no NodeMobile / iSH frameworks are accidentally bundled.
if [[ -d "$APP_DIR/ios/Frameworks/DshNodeHost.framework" || -d "$APP_DIR/ios/Frameworks/DshGuest.framework" ]]; then
  echo "Error: Remove DshNodeHost.framework / DshGuest.framework before building engine-less FamilyPocket IPA." >&2
  exit 1
fi

(cd "$APP_DIR" && flutter build ipa --release --export-method development)

IPA_PATH="$(find "$APP_DIR/build/ios/ipa" -name '*.ipa' | head -n 1)"
if [[ -z "$IPA_PATH" ]]; then
  echo "Error: IPA not found after flutter build ipa." >&2
  exit 1
fi

SIZE_MB="$(du -m "$IPA_PATH" | awk '{print $1}')"
echo "Built IPA: $IPA_PATH (${SIZE_MB} MB)"
if (( SIZE_MB >= 45 )); then
  echo "Warning: IPA size ${SIZE_MB} MB >= 45 MB budget — verify no model weights were bundled!" >&2
  exit 1
fi

cp "$IPA_PATH" "$OUT_DIR/FamilyPocket.ipa"
echo "Copied signed IPA to $OUT_DIR/FamilyPocket.ipa"
