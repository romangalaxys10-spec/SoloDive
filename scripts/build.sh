#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
[[ "$(uname -s)" == Darwin ]] || { echo "Requires macOS." >&2; exit 1; }
[[ "$(uname -m)" == arm64 ]] || { echo "Only Apple silicon has been validated." >&2; exit 1; }
OUT="$ROOT/dist"
mkdir -p "$OUT"
WORK="$(mktemp -d "$OUT/.build.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
BUBBLE="$WORK/SoloDiveBeta-HELD-complete.app"
CURSOR="$WORK/Agent! Cursor.app"
mkdir -p "$BUBBLE/Contents/MacOS" "$BUBBLE/Contents/Resources" "$CURSOR/Contents/MacOS"
cp packaging/Bubble-Info.plist "$BUBBLE/Contents/Info.plist"
cp packaging/Cursor-Info.plist "$CURSOR/Contents/Info.plist"
cp -R Resources/gemini-final-svg "$BUBBLE/Contents/Resources/"
cp Resources/solodive-icon.icns "$BUBBLE/Contents/Resources/"
# Explicit list: fixture/test/preview entry points are never compiled into the app.
xcrun swiftc -O \
 Sources/Bubble/AgentSBubble.swift Sources/Bubble/ConfirmableField.swift \
 Sources/Bubble/HTTPSAdapter.swift Sources/Bubble/ManualSubmit.swift \
 Sources/Bubble/NativeGlyph.swift Sources/Bubble/OfflineTransport.swift \
 Sources/Bubble/PillCardContainer.swift Sources/Bubble/Presentation.swift \
 Sources/Bubble/ProviderKit.swift Sources/Bubble/ProviderReadiness.swift \
 Sources/Bubble/ProviderSettings.swift Sources/Bubble/RouteWire.swift \
 Sources/Bubble/SoloDiveRuntime.swift Sources/Bubble/SwarmKit.swift \
 Sources/Bubble/TaskMode.swift Sources/Bubble/main.swift \
 -o "$BUBBLE/Contents/MacOS/SoloDiveBeta"
xcrun swiftc -O Sources/Cursor/main.swift -o "$CURSOR/Contents/MacOS/AgentCursor"
for APP in "$BUBBLE" "$CURSOR"; do
 codesign --force --sign - "$APP"
 codesign --verify --deep --strict "$APP"
done
# Fresh output directory avoids overwriting any prior build.
RELEASE="$OUT/build-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir "$RELEASE"
mv "$BUBBLE" "$CURSOR" "$RELEASE/"
(cd "$RELEASE"; ditto -c -k --keepParent --sequesterRsrc "SoloDiveBeta-HELD-complete.app" SoloDiveBubble-macOS-arm64.zip; ditto -c -k --keepParent --sequesterRsrc "Agent! Cursor.app" SoloDiveCursor-macOS-arm64.zip; shasum -a 256 *.zip > SHA256SUMS)
printf '\nBuilt ad-hoc signed, NOT notarized. No installation or execution performed.\n%s\n' "$RELEASE"
