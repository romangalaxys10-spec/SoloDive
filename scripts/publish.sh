#!/bin/bash
# Explicit user-driven dual push. No credentials or force push. No automatic public license decision.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# != 2 ]]; then echo "Usage: $0 vX.Y.Z dist/build-YYYY..." >&2; exit 2; fi
TAG=$1
BUILD_DIR=$2
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$ ]] || { echo "Invalid version tag"; exit 1; }
[[ -f LICENSE && ! -f LICENSE-DRAFT.md ]] || { echo "Finalize public license and provenance review first." >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "Working tree is not clean." >&2; exit 1; }
SHA="$(git rev-parse HEAD)"
[[ -f dist/tested-commit && "$(cat dist/tested-commit)" == "$SHA" ]] || { echo "Run all offline tests against the committed source." >&2; exit 1; }
[[ "$(git rev-parse "refs/tags/$TAG^{commit}")" == "$SHA" ]] || { echo "Tag must name the tested commit." >&2; exit 1; }
# Never stage internal development ledgers, scratch wiring, private folders or
# generated package files. This is a final fail-closed check, not a substitute
# for explicit review/allowlisting and secret scan of all source/history/assets.
if [[ -n "$(git ls-files 'docs/DOT-*' 'scripts/apply-followup-wiring.py' 'docs/images/providers-pane/*' '*.orig' '*.rej' 'dist/*' '*.app/*' '*.zip' '*.dmg')" ]]; then
  echo "Internal or generated files are tracked. Review release scope first." >&2; exit 1
fi
[[ -d "$BUILD_DIR" && ! -L "$BUILD_DIR" ]] || { echo "Missing or invalid artifact directory." >&2; exit 1; }
ROOT="$(pwd -P)"
BUILD_DIR="$(cd "$BUILD_DIR" && pwd -P)"
case "$BUILD_DIR" in "$ROOT"/dist/build-*) ;; *) echo "Artifact directory must be a build output." >&2; exit 1;; esac
for f in SOURCE_REVISION SHA256SUMS SoloDiveBubble-macOS-arm64.zip SoloDiveCursor-macOS-arm64.zip; do
  [[ -f "$BUILD_DIR/$f" && ! -L "$BUILD_DIR/$f" ]] || { echo "Missing required release artifact." >&2; exit 1; }
done
[[ "$(cat "$BUILD_DIR/SOURCE_REVISION")" == "$SHA" ]] || { echo "Build does not name this exact clean tested commit." >&2; exit 1; }
# Restrict manifest to the two expected local ZIPs, never read arbitrary paths
# from a supplied checksum manifest.
awk 'NF!=2 || length($1)!=64 || $1 !~ /^[a-f0-9]+$/ { bad=1 }
     $2=="SoloDiveBubble-macOS-arm64.zip" { b++ }
     $2=="SoloDiveCursor-macOS-arm64.zip" { c++ }
     END { exit (bad || NR!=2 || b!=1 || c!=1) }' "$BUILD_DIR/SHA256SUMS" || {
  echo "Unexpected checksum manifest entries." >&2; exit 1;
}
(cd "$BUILD_DIR" && shasum -a 256 -c SHA256SUMS) || { echo "Release checksum verification failed." >&2; exit 1; }
BRANCH="$(git symbolic-ref --short HEAD)"
[[ "$BRANCH" == main ]] || { echo "Publish from the canonical main branch." >&2; exit 1; }
for HOST in github gitlab; do
 URL="$(git remote get-url --push "$HOST")"
 FETCH="$(git remote get-url "$HOST")"
 # Display only URL shapes with no embedded credentials, query, or fragment.
 case "$HOST:$URL" in
 github:https://github.com/*|github:git@github.com:*|gitlab:https://gitlab.com/*|gitlab:git@gitlab.com:*) ;;
 *) echo "Unexpected push host. Check named remotes." >&2; exit 1;;
 esac
 [[ "$URL" =~ ^(https://(github[.]com|gitlab[.]com)/|git@(github[.]com|gitlab[.]com):)[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)+$ ]] ||
  { echo "Remote URL must contain only a clean repository path, no credentials or extra data." >&2; exit 1; }
 [[ "$FETCH" == "$URL" ]] || { echo "Fetch and push repository URLs differ. Review remotes." >&2; exit 1; }
 printf '%s destination: %s\n' "$HOST" "$URL"
done
printf 'Publish reviewed commit %s and tag %s to both exact repositories? Type PUBLISH: ' "$SHA" "$TAG"
read -r accepted
[[ "$accepted" == PUBLISH ]] || { echo "Cancelled."; exit 1; }
for HOST in github gitlab; do
 git ls-remote "$HOST" HEAD >/dev/null
 git push --atomic "$HOST" "HEAD:refs/heads/main" "refs/tags/$TAG"
 [[ "$(git ls-remote "$HOST" refs/heads/main | cut -f1)" == "$SHA" ]]
 REMOTE_TAG="$(git ls-remote "$HOST" "refs/tags/$TAG" "refs/tags/$TAG^{}" | awk -v tag="refs/tags/$TAG" '$2==tag { raw=$1 } $2==tag "^{}" { peeled=$1 } END { print (peeled ? peeled : raw) }')"
 [[ "$REMOTE_TAG" == "$SHA" ]] || { echo "Remote tag verification failed." >&2; exit 1; }
done
echo "Both source refs verified. Upload matching release ZIPs and SHA256SUMS using the hosts' release interfaces."
