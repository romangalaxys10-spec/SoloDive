#!/bin/bash
# No launch, no TCC changes, no deletion of previous app copies.
set -euo pipefail
if [[ $# != 1 ]]; then echo "Usage: $0 dist/build-<timestamp>" >&2; exit 2; fi
BUILD="$(cd "$1" && pwd)"
B="$BUILD/SoloDiveBeta-HELD-complete.app"
C="$BUILD/Agent! Cursor.app"
for APP in "$B" "$C"; do
  [[ -d "$APP" ]] || { echo "Missing app: $APP" >&2; exit 1; }
  codesign --verify --deep --strict "$APP"
done
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$B/Contents/Info.plist")" == local.opensky.solo-dive-beta ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$C/Contents/Info.plist")" == com.local.agent-cursor-overlay ]]
[[ -d /Applications/Agent!.app ]] || { echo "Install official upstream Agent! first." >&2; exit 1; }
if pgrep -x SoloDiveBeta >/dev/null || pgrep -x AgentSBubble >/dev/null || pgrep -x AgentCursor >/dev/null; then
 echo "Quit the current companion apps and stop tasks before installing." >&2; exit 1
fi
[[ -w /Applications ]] || { echo "Applications not writable; use normal Finder installation with user approval." >&2; exit 1; }
BACKUP="$HOME/Library/Application Support/SoloDive/Backups/$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir -p "$BACKUP"
STAGE="$(mktemp -d /Applications/.solodive-install.XXXXXX)"
trap 'rm -rf -- "$STAGE"' EXIT
ditto "$B" "$STAGE/$(basename "$B")"
ditto "$C" "$STAGE/$(basename "$C")"
codesign --verify --deep --strict "$STAGE/$(basename "$B")"
codesign --verify --deep --strict "$STAGE/$(basename "$C")"
printf 'Install two signed development bundles, no launch? Backup: %s\nType INSTALL to proceed: ' "$BACKUP"
read -r accepted
[[ "$accepted" == INSTALL ]] || { echo "Cancelled."; exit 1; }
# Recheck before replacement; no surprise process launch between consent and copy.
if pgrep -x SoloDiveBeta >/dev/null || pgrep -x AgentSBubble >/dev/null || pgrep -x AgentCursor >/dev/null; then echo "Companion running; stop." >&2; exit 1; fi
for NAME in "$(basename "$B")" "$(basename "$C")"; do
  DEST="/Applications/$NAME"
  if [[ -e "$DEST" ]]; then mv "$DEST" "$BACKUP/$NAME"; fi
  if ! mv "$STAGE/$NAME" "$DEST"; then
    [[ ! -e "$BACKUP/$NAME" ]] || mv "$BACKUP/$NAME" "$DEST"
    echo "Install interrupted. Inspect the backup at $BACKUP" >&2; exit 1
  fi
  codesign --verify --deep --strict "$DEST"
done
echo "Installed without opening apps. Previous copies, if any: $BACKUP"
