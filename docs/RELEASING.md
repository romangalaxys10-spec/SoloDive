# Release workflow

1. Work on the canonical SoloDive repository, not a hidden scratch checkout. Merge reviewed source changes in deliberate commits. Never mirror arbitrary local directories, user configuration/history or raw logs.
2. Run `scripts/build.sh` and `scripts/test.sh` from the exact commit. Review actual QA evidence, packaging and licenses. Resolve any failure before claiming a tested release. A functional local runtime test and notarization are separate gates.
3. Update README when behavior changes, add changelog notes, and record verified scope and limitations. Make sure release artifacts contain only SoloDive companion apps and necessary resources, not the Agent! runtime.
4. Add two verified owner repositories as named remotes `github` and `gitlab`. Use the normal platform-supported authentication mechanism; never commit a password/token. Confirm repository visibility and source authorization first.
5. Create a version tag for the tested commit. Use `scripts/publish.sh vX.Y.Z` only after the owner has approved the public license and the exact commits/artifacts. The script requires a clean tree, passing test marker for that commit, a non-draft LICENSE, both remotes and matching tag. It pushes the same branch and tag to both. No force-push; if either fails, fix the authentication or branch divergence and rerun.
6. Create matching releases using the GitHub and GitLab official release UIs/CLI with the same tag, changelog excerpt, companion ZIPs and SHA256SUMS. Validate hashes and tag parity after both uploads. Do not claim a release uploaded until both host pages show it.

A credentialed automatic mirror is deliberately not enabled: the two repository accounts are not yet connected, and unattended publication of every scratch edit is not appropriate. Use a reviewed tested-commit gate after each ZCode update. CI below builds and tests without installing, launching or secrets; publish workflows may be added after account authorization and license review.
