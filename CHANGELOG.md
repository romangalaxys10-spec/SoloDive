# Changelog

The companion tracks changes separately from its external Agent! dependency.

## 0.3.0-preview.3 — development prerelease

### Added
- Typed text-only chat can be selected directly in the setup wizard without granting Accessibility. Desktop control and global hotkey setup remain gated, and text-only AI requests still require separate provider review.
- Explicit reviewed HTTPS address handoff to an exact supported browser, separate from general browser automation. Each request requires fresh approval for both the literal URL and chosen browser. Completion confirms a native handoff only, not page loading or contents. See `docs/browser-navigation.md`.

### Changed
- Desktop startup shows the app’s own missing-permission wizard once rather than triggering the system prompt automatically; explicit user action opens ordinary Accessibility settings.
- Provider billing classification is endpoint-specific: the exact documented Z.AI coding-plan HTTPS endpoint is distinct from general API and other endpoints. Other destinations require explicit external/paid consent and bounded cost policy. Existing configuration alone does not authorize a request.

### Verification
- Full isolated verification: **36 suites, 3,978 checks passed, zero failures**. Both complete companion bundles built, ad-hoc signed, and passed strict signature and archive checksum verification.
- Gemini independently approved synthetic native setup, text-only composer and browser-review visuals; exact merged renders matched the approved fixtures. These tests do not certify live browser page loading, providers, upstream Agent! or desktop automation.
- This is a development prerelease, not notarized or production-certified. Exact source revision and artifact checksums are recorded in release metadata.

## 0.3.0-preview.2 — 2026-12-25

### Added after live preview feedback
- One-task model selection in the expanded text-only Bubble; explicitly choose an exact configured model for a request without changing the default or granting external consent.
- Simple provider setup with endpoint, private API key and default model; add models and backups to the chosen provider directly, with fail-closed persistence.

### Fixed after live preview feedback
- Rebuilt AI Keys & Options, Memory/History and MCP Manager layouts with scrollable compact native controls, visible lists and state-aware actions. Independent visual-review revisions improve disclosure, contrast, explicit save/discard, permission guidance and scroll cues.
- Settings: clarify main AI, optional ordered backups, add buttons and keys/options; clarify that external requests are optional and each request still requires review.
- Settings: eliminate the blank space reserved for hidden template fields, keep management actions inside the window rather than overlapping its title, and make the actual window responsive and scrollable.
- Bubble setup: make the visible Fix Setup action clickable even in the compact nonactivating panel; keep permissions optional where appropriate and let users open the ordinary macOS Accessibility pane explicitly.
- Isolate default provider-store construction and credentials in source-level test/fixture builds.

## 0.3.0-preview.1 — 2026-12-25

### Added
- Explicit run identity and native task receipt timeline; prepare a fresh request without replay.
- Scoped, reviewed native opening of a literal installed app. Teach can show an outline for a reviewed focused field without performing its action.
- Native AI Providers settings: add, edit, disable and remove profiles; choose among models; order same- and cross-provider fallback; Keychain credential binding per HTTPS endpoint.
- Separately authorized text-only requests, bounded independent advisory comparison, exact recipient/prompt review, token and cost-estimate caps, conservative fallback and uncertain-outcome handling. No external AI tools or automatic side effects.
- One-use context: explicit user-selected typed/pasted text or local text file, local preview and literal redaction; fresh consent to the complete outgoing prompt. Project/session-bound verified conversation continuity.
- Discord draft-only prefill checks and manual Copy fallback; never Send.
- Local opt-in task history and memory tools: scoped metadata and reviewed notes, explicit correction, review/evaluate/edit/reject/rollback/recall preview, retention and deletion controls. No raw transcript import or cloud default.
- MCP configuration manager; exact, separately reviewed native stdio or HTTPS connection and approved read-only calls. No arbitrary tool mutations; native executables are not sandboxed.
- Local workflow recipe create/edit/reorder and review-only new run preview; manual import/export, fresh scope/revision checks and no saved authority.

### Changed
- Separate native local-app and text-only routes from Agent! state; keep owned unresolved runs interlocked.
- Do not treat an uncertain backend or remote outcome as completed or canceled. No unrelated queue cancellation, blind replay, guessed global input or permission bypass.
- Disable general Agent! dispatch when exact safe idle and task control cannot be demonstrated. This is an explicit supported-capability boundary rather than a workaround.
- Compact provider controls and native management windows use semantic light/dark design, native keyboard/AX labels and responsive layout. Device-specific rendering remains a QA gate.

### Verification and limitations
- Source and synthetic/offscreen tests are separate from live OS, provider and upstream behavior. The published Preview 1 passed 35 source-level suites (3,399 checks); signing and downloads were verified. Subsequent live UI feedback exposed settings and setup defects; see the fixes above.
- Actual Agent! per-task dispatch and cancel, universal app control, automatic workflow execution, live provider/swarm, live MCP coverage and on-device notch/glass remain unverified or blocked.
- Local memory and self-learning do not autonomously modify code, prompts or permissions. Mem0 / cloud memory is not shipped; see `docs/mem0-evaluation.md`.

## 0.2.0-preview.1 — 2026-12-24/25

### Added
- Native notch presentation, completion reader, quiet actions and inline follow-up.
- Descending Aperture identity and native menu glyphs.
- AppKit rendering, one coordinated pill/card state, semantic color and Reduce Motion behavior.
- Source-level provider configuration, fallback policy, offline transport and advisory swarm components (not a general live-routing certification).
- Release packaging, explicit installer instructions, offline test entry points and reviewed dual-remote release process.

### Changed
- Run-tagged completion matching and deduplication.
- Exact current companion identity for cursor integration.
- Fail-closed delivery guard, app-scoped AXConfirm and manual fallback for ambiguous outcomes.
- App-level safety hold behavior and cancellation generation checks.
- Current working snapshot includes active background-first delivery development; this is a prerelease validation gate, not a promised resolved production issue.

### Verified / limitations
- An earlier installed build handled one user-authorized Firefox-launch request via AXConfirm and presented one completion.
- Separate synthetic visual preview passed on the local Mac. See docs/QA.md for this snapshot's actual test results.
- Conversation continuity and contextual draft insertion are pending further integration; local memory evaluation is not yet shipped.
- No notarized installer or independent verification of every model/tool, live HTTPS orchestration, or all macOS versions.
