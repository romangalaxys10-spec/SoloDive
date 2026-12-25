#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
[[ "$(uname -s)" == Darwin ]] || { echo "Requires macOS." >&2; exit 1; }
[[ "$(uname -m)" == arm64 ]] || { echo "Only Apple silicon has been validated." >&2; exit 1; }
OUT="$ROOT/dist"
mkdir -p "$OUT"
BUILD_COMMIT=""
if git rev-parse --verify HEAD >/dev/null 2>&1 && [[ -z "$(git status --porcelain)" ]]; then
  BUILD_COMMIT="$(git rev-parse HEAD)"
fi
WORK="$(mktemp -d "$OUT/.build.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
BUBBLE="$WORK/SoloDiveBeta-HELD-complete.app"
CURSOR="$WORK/Agent! Cursor.app"
mkdir -p "$BUBBLE/Contents/MacOS" "$BUBBLE/Contents/Resources" "$CURSOR/Contents/MacOS"
# Only explicitly reviewed bundle assets; never recursively copy an asset
# folder that could contain ignored logs, local screenshots or other files.
ASSETS=(Resources/gemini-final-svg/solodive-glyph-16.png Resources/gemini-final-svg/solodive-glyph-16.svg
        Resources/gemini-final-svg/solodive-glyph-32.png Resources/gemini-final-svg/solodive-glyph-32.svg
        Resources/gemini-final-svg/solodive-icon-1024.png Resources/gemini-final-svg/solodive-icon-1024.svg)
for dir in packaging Resources Resources/gemini-final-svg; do
  [[ -d "$dir" && ! -L "$dir" ]] || { echo "Invalid input directory: $dir" >&2; exit 1; }
done
for f in packaging/Bubble-Info.plist packaging/Cursor-Info.plist Resources/solodive-icon.icns "${ASSETS[@]}"; do
  [[ -f "$f" && ! -L "$f" ]] || { echo "Missing or symlinked build input: $f" >&2; exit 1; }
  if [[ -n "$BUILD_COMMIT" ]] && ! git ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then BUILD_COMMIT=""; fi
done
cp packaging/Bubble-Info.plist "$BUBBLE/Contents/Info.plist"
cp packaging/Cursor-Info.plist "$CURSOR/Contents/Info.plist"
mkdir -p "$BUBBLE/Contents/Resources/gemini-final-svg"
for f in "${ASSETS[@]}"; do cp "$f" "$BUBBLE/Contents/Resources/gemini-final-svg/"; done
cp Resources/solodive-icon.icns "$BUBBLE/Contents/Resources/"
# Fail on stale explicit source lists before compiling. Source filenames in
# this project are simple Swift paths, not shell fragments.
LC_ALL=C find Sources -type f -name '*.swift' | LC_ALL=C sort > "$WORK/actual-sources"
LC_ALL=C grep -Eo 'Sources/[A-Za-z0-9_./]+[.]swift' "$ROOT/scripts/build.sh" | LC_ALL=C sort -u > "$WORK/listed-sources"
# The generic grep pattern above cannot match a concrete Sources path in itself.
if ! diff -u "$WORK/actual-sources" "$WORK/listed-sources"; then
  echo "Build source list differs from production Swift source inventory." >&2; exit 1
fi
# A clean marker requires every compile input to be tracked, not ignored.
if [[ -n "$BUILD_COMMIT" ]]; then
  while IFS= read -r f; do
    if ! git ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then BUILD_COMMIT=""; break; fi
  done < "$WORK/listed-sources"
fi
# Explicit list: fixture/test/preview entry points are never compiled into the app.
xcrun swiftc -O \
 Sources/Bubble/AgentSBubble.swift Sources/Bubble/CompanionLaunchPolicy.swift Sources/Bubble/ConfirmableField.swift \
 Sources/Bubble/HTTPSAdapter.swift Sources/Bubble/ManualSubmit.swift \
 Sources/Bubble/NativeGlyph.swift Sources/Bubble/OfflineTransport.swift \
 Sources/Bubble/PillCardContainer.swift Sources/Bubble/Presentation.swift \
 Sources/Bubble/ProviderKit.swift Sources/Bubble/ProviderReadiness.swift \
 Sources/Bubble/ProviderSettings.swift Sources/Bubble/ProvidersPane.swift Sources/Bubble/RouteWire.swift \
 Sources/Bubble/SoloDiveRuntime.swift Sources/Bubble/SwarmKit.swift \
 Sources/Bubble/AuthorizedProviderRun.swift Sources/Bubble/OneTaskModelPicker.swift Sources/Bubble/TaskMode.swift Sources/Bubble/MCPCapability.swift Sources/Bubble/MCPProtocolSession.swift Sources/Bubble/MCPTransportAdapter.swift Sources/Bubble/MCPManagerStore.swift Sources/Bubble/MCPManagerBridge.swift Sources/Bubble/MCPManagerWindow.swift Sources/Bubble/CapabilityPlanner.swift Sources/Bubble/NativeScopedAdapter.swift Sources/Bubble/LocalOpenCommand.swift Sources/Bubble/TaskInteraction.swift Sources/Bubble/TeachMode.swift Sources/Bubble/NativeTeachHost.swift Sources/Bubble/ScopedContextPicker.swift Sources/Bubble/LocalContextPickerWindow.swift Sources/Bubble/WorkflowRecipes.swift Sources/Bubble/WorkflowRecipeStore.swift Sources/Bubble/WorkflowRecipeWindow.swift Sources/Bubble/CompetitiveViews.swift Sources/Bubble/RunReceiptTimeline.swift Sources/Bubble/HistoryMemoryStore.swift Sources/Bubble/ScopedLearningReview.swift Sources/Bubble/HistoryMemoryWindow.swift Sources/Bubble/main.swift \
 Sources/ContextStore.swift Sources/DiscordInsert.swift Sources/SharedExecutionGate.swift Sources/RunGate.swift Sources/UpstreamStop.swift Sources/LearningStore.swift Sources/SuggestedLearning.swift Sources/LearningEval.swift Sources/LearningCandidateEval.swift \
 -o "$BUBBLE/Contents/MacOS/SoloDiveBeta"
xcrun swiftc -O Sources/Cursor/main.swift Sources/Bubble/CompanionLaunchPolicy.swift -o "$CURSOR/Contents/MacOS/AgentCursor"
for APP in "$BUBBLE" "$CURSOR"; do
 codesign --force --sign - "$APP"
 codesign --verify --deep --strict "$APP"
done
# Fresh output directory avoids overwriting any prior build.
RELEASE="$OUT/build-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir "$RELEASE"
mv "$BUBBLE" "$CURSOR" "$RELEASE/"
(cd "$RELEASE"; ditto -c -k --keepParent --sequesterRsrc "SoloDiveBeta-HELD-complete.app" SoloDiveBubble-macOS-arm64.zip; ditto -c -k --keepParent --sequesterRsrc "Agent! Cursor.app" SoloDiveCursor-macOS-arm64.zip; shasum -a 256 *.zip > SHA256SUMS)
if [[ -n "$BUILD_COMMIT" ]] && [[ "$(git rev-parse HEAD)" == "$BUILD_COMMIT" ]] && [[ -z "$(git status --porcelain)" ]]; then
  printf '%s\n' "$BUILD_COMMIT" > "$RELEASE/SOURCE_REVISION"
else
  printf '%s\n' "UNCOMMITTED" > "$RELEASE/SOURCE_REVISION"
fi
printf '\nBuilt ad-hoc signed, NOT notarized. No installation or execution performed.\n%s\n' "$RELEASE"
