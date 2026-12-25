# Installation, permissions and rollback

This is the **0.3.0-preview.3 ad-hoc signed development prerelease, not notarized**. It
does not certify every Mac application or an autonomous Agent! backend. Do not bypass
OS warnings, alter permission databases, or disable security. If normal launch is
blocked, build from reviewed source on your own Mac or wait for a notarized release.

1. Review companion source, [license](../LICENSE) and [upstream notices](../NOTICE.md).
2. The current installer requires the separate official Agent! runtime at
   `/Applications/Agent!.app`. Install it from its own project and follow its own
   license and setup instructions. No upstream executable is included.
3. Build and run the isolated test suite from the exact source checkout:
   ```sh
   ./scripts/build.sh
   ./scripts/test.sh
   ```
   Review the generated ZIPs and `SHA256SUMS`. Use the actual new build directory
   printed by the build script, not a stale archive.
4. Stop any active tasks. Quit the exact companion apps; leave unrelated Agent!
   helper services and tasks alone. Run
   `./scripts/install.sh dist/build-<actual-version-directory>`.
   The installer validates app signatures and identities, prompts before replacement,
   refuses active companions and preserves recoverable copies outside Applications.
   It does not launch either app.
5. Open SoloDive from Applications yourself. If the safety hold is active, resolve
   the underlying issue first; do not remove or override it just to show the UI.
   In desktop mode when Accessibility is missing, SoloDive presents its own
   setup wizard once. Choose **Enable Accessibility** to open normal macOS settings,
   or **Use text-only chat** to type without granting Accessibility. Make
   microphone/speech and screen-recording decisions yourself; denial blocks the
   affected operation. Text-only mode does not grant desktop control.
6. Start with a harmless literal request to open an installed app. Verify the
   exact app shown in the review. Reject an ambiguous app; never repeat an unknown
   outcome to try to force success. A reviewed HTTPS address handoff such as
   `open https://example.com/docs in Firefox` requires separate review of the
   exact address and browser; it does not verify a loaded page. See
   [browser scope and limits](browser-navigation.md).
7. For text-only requests, explicitly select **Text-only (ask before AI providers)**.
   Configure provider profiles and credentials through the companion's settings,
   choose main and fallback models, then review the exact task text, recipients
   and cost estimate before each authorized external request. A saved or enabled
   provider is not standing consent. Cancel is always available; a remote outcome
   can remain uncertain, even after the local worker stops.
8. Use **Selected Context**, **Task History**, **Memory Manager**, **MCP Manager**,
   **Teach**, **Task Timeline** and **Workflow Recipes** from the menu only when
   intended. Local context is a preview; memories are scoped and opt-in; recipes
   are review-only. MCP connections and calls require separate exact review. Treat
   local native executables as unsandboxed programs with your user permissions.
9. General Agent! task submission remains blocked whenever the independent companion
   cannot prove safe upstream task control. A manual Copy draft is not an executed
   task. Open Agent! explicitly only if intended; it may restore its own prior work.
   Do not bypass the companion's task interlock to clear an unresolved action.
10. The optional cursor overlay can be opened explicitly from Applications.

Current companion destinations: `/Applications/SoloDiveBeta-HELD-complete.app` and
`/Applications/Agent! Cursor.app`. Filenames are integration compatibility contracts
despite the SoloDive brand.

## Rollback

Quit the exact current companion apps and stop tasks. The installer prints its backup
directory. Restore only a matching, reviewed and safe backup bundle with its own
verified signature, retaining current copies separately. Do not restore a known
unsafe prior Bubble, resurrect duplicate apps, restore permission databases or bypass
a safety hold. If an action or security concern is unresolved, stop and investigate;
backup restoration is not proof that an external action was undone.
