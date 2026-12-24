# Verification ledger

**Historical preview evidence below.** For the next candidate, the exact-commit all-suite run, signed build hashes and live validation have not yet been pinned. No new release or complete test total is asserted here.

Snapshot: see SNAPSHOT.txt. Local build/logic/render results will be appended below; the earlier working installed version is a separate binary, not proof for a newer checkout.

- Earlier local install: one user-authorized Firefox task successfully confirmed via Agent! AX and one result shown. Backend should not steal focus; that remains a validation gate for the background-first change.
- Earlier native visual fixture rendered a completion card on the actual notch and closed without dispatching a task, granting permission or changing safety hold.
- Earlier native render tests used synthetic data. Raw QA images and diagnostic evidence are not approved for release publication.
- No notarized release, broad device coverage or live provider/swarm certification.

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
