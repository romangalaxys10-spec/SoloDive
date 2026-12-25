# Reviewed browser URL handoff

SoloDive supports an explicitly requested address handoff, not general browser automation.

Examples:
- `open https://example.com/docs in Firefox`
- `open https://example.com/ in Chrome`
- `open https://example.com/ in Edge`
- `open https://example.com/ in Brave`

The browser must be a unique matching standard application in /Applications, with the expected bundle identifier and reviewed app-file metadata. The native review shows the exact address and browser path. Cancel is the default. A new explicit approval is required for each request; task history, follow-ups, Fresh, model output, and retries cannot reuse a prior approval. The approval is bound to the exact URL and application. SoloDive uses macOS NSWorkspace to pass the address to that browser with activation disabled. If the browser changes foreground focus or the callback cannot be attributed to the exact browser process, the result is uncertain. Stop cannot undo a handoff that was already sent; the prior request stays unresolved until appropriate reviewed local reconciliation.

Accepted addresses are literal HTTPS URLs with public-looking ASCII DNS names, no URL credentials, queries, fragments, IP literals, local/internal-style names, or nonstandard ports. This is syntax validation, **not** a DNS or network-boundary guarantee. The browser may use its existing session, resolve DNS, follow redirects, restore tabs, and load other resources. SoloDive does not read the page, verify successful loading, scrape a session, inspect private browser data, click, type, search automatically, execute scripts, or submit forms through this feature. The completion label is “URL handed to browser — page not verified.” Other web automation remains unavailable. Offline tests use synthetic URLs, fake workspace callbacks, and the real offscreen native review; they do not perform network requests or launch browsers.

Run `scripts/test.sh LocalOpenFlowTests NativeScopedAdapterTests ExplicitTakeoverTests` to exercise exact URL/app approval, malformed addresses, cancellation, stale review, process identity, duplicate/replay rejection, timeouts, and native review rendering.
