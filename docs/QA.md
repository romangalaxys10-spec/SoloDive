# Verification ledger

## 0.3.0-preview.3 development prerelease

- Apple silicon / macOS development toolchain: **36 isolated suites, 3,978 passing checks, zero failures**. The full suite completed with four-way isolated scheduling, not a sum of partial runs.
- Both complete companion bundles built and passed strict ad-hoc signature verification. Release ZIP checksums verified. The exact tested commit, build SOURCE_REVISION and SHA256SUMS are recorded in release metadata.
- Gemini independently reviewed the synthetic native setup wizard, compact text-only composer in light/dark and reviewed browser URL alert in light/dark. All five merged fixture outputs matched the approved renders byte-for-byte. Visual signoff is not live automation certification; raw local QA images and diagnostic files are not release assets.
- Actual source-level regressions cover one setup presentation, visible-wizard coalescing, explicit reopening, normal Settings-only Accessibility action, typed chat without Accessibility, persistent drafts, one-use browser/URL review, malformed addresses, duplicate/replay rejection, wrong target, Stop and late callback handling, and endpoint-specific provider billing/consent.
- This is a development prerelease, not notarized. The reviewed browser route proves only an attributed URL handoff, **not** successful page load or contents. Actual live macOS permission grants, keyboard focus, device notch rendering, provider calls/spend, upstream Agent! task control, broad app/OS coverage and live MCP/swarm execution are not certified by these tests. No production apps or real provider requests were launched for this build verification.

## Historical evidence

An earlier installed companion successfully submitted one user-authorized Firefox task through Agent! and showed a correlated result. An earlier native visual fixture rendered a completion card on the actual notch without dispatching a task or changing permission or safety state. Those observations concern different builds, not Preview 3 certification.

## Repository snapshot build and offline checks (2026-12-24/25)

- Apple silicon / macOS 27.4 toolchain: both companion apps compiled, ad-hoc signed and passed strict code-signature verification. ZIPs and SHA256SUMS generated locally. No live app launch or install performed.
- AgentTest 44 pass / 0 fail.
- SafetyTests 43 pass / 0 fail.
- AgentContractTests initially 99/1: a stale source assertion expected the old inline placeholder literal. Updated the test to verify the shared predicate is actually called and rejects wrong role/placeholder. Rerun 100/0.
- ManualSubmitTests 72/0.
- HTTPSAdapterTests 223/0. Fixture-only key literals normalized for the repository; final rerun again 223/0.
- VisTests 305/0; MorphTests 153/0. Repeated after making the QA resource path explicit: both again passed.
- RoutingTests compile was interrupted by a concurrent packaging edit to a test-only resource helper. Final rerun 133/0.
- No actual live AX dispatch, OS permissions, model calls, provider spend, startup changes or background-window behavior tested by this repository build.
- Captured source is an intermediate development snapshot. Integrate the final reviewed ZCode changes and rerun all QA before promotion.

**Combined observed evidence: 1,073 passing assertions over eight suites**, using separately compiled suites and targeted reruns, with no unresolved assertion failure. This was not one clean all-suite run of the final commit, therefore no automatic publication/test marker was written. The last packaging adaptation affects only AGENT_TEST resource lookup. The exact-commit all-suite gate still applies before public release.
