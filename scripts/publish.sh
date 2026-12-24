#!/bin/bash
# Explicit user-driven dual push. No credentials or force push. No automatic public license decision.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# != 1 ]]; then echo "Usage: $0 vX.Y.Z" >&2; exit 2; fi
TAG=$1
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$ ]] || { echo "Invalid version tag"; exit 1; }
[[ -f LICENSE && ! -f LICENSE-DRAFT.md ]] || { echo "Finalize public license and provenance review first." >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "Working tree is not clean." >&2; exit 1; }
SHA="$(git rev-parse HEAD)"
[[ -f dist/tested-commit && "$(cat dist/tested-commit)" == "$SHA" ]] || { echo "Run all offline tests against the committed source." >&2; exit 1; }
[[ "$(git rev-parse "$TAG^{commit}")" == "$SHA" ]] || { echo "Tag must name the tested commit." >&2; exit 1; }
BRANCH="$(git symbolic-ref --short HEAD)"
[[ "$BRANCH" == main ]] || { echo "Publish from the canonical main branch." >&2; exit 1; }
for HOST in github gitlab; do
 URL="$(git remote get-url --push "$HOST")"
 case "$HOST:$URL" in
 github:https://github.com/*|github:git@github.com:*|gitlab:https://gitlab.com/*|gitlab:git@gitlab.com:*) ;;
 *) echo "Unexpected push host. Check named remotes." >&2; exit 1;;
 esac
 git ls-remote "$HOST" HEAD >/dev/null
done
printf 'Publish reviewed commit %s and tag %s to verified GitHub and GitLab repositories? Type PUBLISH: ' "$SHA" "$TAG"
read -r accepted
[[ "$accepted" == PUBLISH ]] || { echo "Cancelled."; exit 1; }
for HOST in github gitlab; do
 git push --atomic "$HOST" "HEAD:refs/heads/main" "refs/tags/$TAG"
 [[ "$(git ls-remote "$HOST" refs/heads/main | cut -f1)" == "$SHA" ]]
done
echo "Both source refs verified. Upload matching release ZIPs and SHA256SUMS using the hosts' release interfaces."
