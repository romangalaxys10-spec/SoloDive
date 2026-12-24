# Installation, OS permissions and rollback

This is an **ad-hoc signed development build, not notarized**. Do not bypass OS warnings, disable security, or alter permissions programmatically. If normal launch is blocked, build from reviewed source on your own Mac or use a properly notarized future release.

1. Review the companion source and license.
2. Download the independently licensed official Agent! runtime from its project's releases and install it using the upstream documentation. It must be at `/Applications/Agent!.app`; verify that it runs normally and has the permissions you chose for it.
3. Run `./scripts/build.sh` on the target Mac. Check the two ZIPs and `SHA256SUMS`.
4. Stop any active tasks. Quit only the exact companion apps. Do not stop or modify unrelated Agent! helper services. Run `./scripts/install.sh dist/build-<actual-version-directory>`. The installer requires both validated app bundles, refuses replacement while either companion is active, and keeps an old bundle as a recoverable backup outside Applications. It never launches either app.
5. Open SoloDive from Applications. If the app-level safety hold is active, do not remove or override it to make the UI appear. Resolve the underlying safety concern first. Make each required Accessibility, microphone/speech, or screen recording choice yourself in normal macOS settings; a denied permission should block the affected functionality rather than be bypassed.
6. Only after permissions and setup are understood, submit a harmless explicit user task. Try Stop, one-card result, dismissal and subsequent task separately. If the target changes or submission is uncertain, do not blindly retry.
7. Start the optional cursor overlay from Applications if desired. Backend diagnostics remain available through the explicit Agent! window option, subject to validated runtime behavior.

Current app destinations: `/Applications/SoloDiveBeta-HELD-complete.app` and `/Applications/Agent! Cursor.app`. The names are compatibility contracts despite the human-facing SoloDive brand.

## Rollback

Quit the current companion apps and stop tasks. The installer prints its backup directory. Replace only the matching app bundles with their own backup copies (retain the current copies separately), after verifying the backup signatures. Do not restore the old unsafe Bubble or old permission databases. Do not auto-launch, alter TCC or bypass any existing safety hold. If a security concern triggered the hold, stop and investigate before resuming.
