<div align="center">

<img src="Resources/gemini-final-svg/solodive-icon-1024.png" width="112" alt="SoloDive: a teal arc set in glass">

# SoloDive
**Built on Agent! Framework**

*A native, conversational AI companion that lives at your Mac's notch.*

![macOS](https://img.shields.io/badge/Platform-macOS-black?logo=apple)
![Swift](https://img.shields.io/badge/Swift-native-orange?logo=swift)
![Status](https://img.shields.io/badge/Status-development%20preview-amber)
![License](https://img.shields.io/badge/Companion%20license-MIT-green)

**Our goal is to build the best open-source alternative to OpenAI SkyDive.**

[Quick start](#quick-start) · [How it differs](#solodive-vs-agent) · [Release status](#release-status) · [Architecture](docs/ARCHITECTURE.md)

</div>

> **Development preview.** The goal above is our ambition, not a claim of parity with or endorsement by OpenAI. SoloDive is an independent companion; the Agent! backend is a separately installed dependency with its own license and terms. The independently authored companion is MIT-licensed; this does not grant a license to the Agent! backend.

## A little more alive, a little less in the way

A calm, macOS-native notch companion with a compact pill, a readable completion card,
inline follow-ups and quiet task controls. The interface is intended to feel native
rather than like a second desktop. It is not a substitute for verifying an action.

### What development preview 3 includes

The features below describe the implementation in this development prerelease; they do not
certify live compatibility, permissions or provider behavior.

| Feature | Available in preview 3 | Important limit |
|---|---|---|
| Native Bubble | One correlated completion surface, inline follow-up, Fresh, Copy, Accept, semantic light/dark and Reduce Motion | Device notch, glass, keyboard and accessibility behavior require live QA |
| Reviewed app opening | Literal request to open an installed app with an exact app review and one local dispatch | Not a general desktop executor; ambiguous targets or outcomes block |
| Reviewed browser address | Explicit HTTPS URL and exact supported browser, separately reviewed; one native URL handoff | Does not verify the page or perform web automation; see [scope and limits](docs/browser-navigation.md) |
| AI Providers | Add providers and models, choose a primary, reorder same- and cross-provider fallbacks, separate credentials in Keychain | Configuration and enabled state do not authorize a live request; only the exact documented Z.AI coding-plan endpoint receives plan classification |
| Text-only and advisory comparison | Explicit per-task review of the full outgoing prompt, HTTPS recipients, estimated limits and optional independent advisory roles | No desktop tools or automatic execution; live services are not certified |
| Follow-up and drafts | Bounded verified prior conversation, explicit scope; Discord composer prefill only after fresh thread/field checks | No Send; if target or draft is uncertain, use manual Copy |
| Selected Context | Select typed/pasted text or a local text file; preview, redact and attach once to a separately reviewed text task | No automatic clipboard/screen/folder collection; window and region capture not available |
| Task History and Memory | Opt-in local, project/session-scoped records, reviewed notes, editable learning candidates and recall preview | No hidden training, cloud sync, raw transcript import or autonomous skill execution |
| MCP Manager | Manage local native stdio and HTTPS configurations; review exact connection, discover tools and separately review allow-listed read-only calls | No arbitrary mutation; local native executables are not sandboxed; trust the exact executable |
| Teach and Timeline | Reviewed focused-field outline and local task receipts; prepare a new request and request Stop where supported | No clicks or typing in Teach; observations do not prove backend cancellation |
| Workflow Recipes | Local project templates; create, edit, reorder, review, import and export | New runs are review-only previews, not saved permissions or automatic replay |

## SoloDive vs Agent!

| | Original [Agent!](https://github.com/AgentiLoop/Agent) | SoloDive |
|---|---|---|
| ⚙️ Role | Autonomous Mac agent and execution harness | Independent native companion with limited native routes |
| 🪟 Experience | Main agent app and its own workflow | Compact notch bubble and optional cursor feedback |
| 💬 Conversation | Agent! provides its own agent responses | Correlated reply presentation and scoped follow-ups |
| 🧭 Task execution | Upstream tools and providers | Reviewed local app opening, limited browser URL handoff and separate text-only requests; general Agent! submission is gated |
| 🎛️ Workflow | Full upstream application | Bubble-first interface; automatic background backend execution is not certified |
| 🧠 Context | Upstream's own context system | Explicit selected context, local history, reviewed memory and reusable templates |
| 🧩 Integrations | Upstream's tools and integrations | Independent provider configuration and narrowly reviewed MCP manager |
| 🎨 UI | Upstream interface and assets | SoloDive's own Descending Aperture icon and native AppKit presentation |
| 🔐 Permissions | Upstream's own permission model | Exact scope, fresh validation, run identity and truthful Stop; macOS consent stays with the user |
| 📦 Distribution | Official separately licensed Agent! releases | Self-contained companion source/build files here; no upstream executable redistributed |
| 🧪 Status | Upstream app release | Development preview; the feature table is not a claim about every upstream capability |

## Release status

**0.3.0-preview.3 — development prerelease, not a production release.**
An earlier installed companion successfully submitted a
user-authorized Firefox launch through Agent! and displayed one correlated result.
That observation is historical, not proof for preview 3 or for any specific model.

Development with **Z.AI GLM-5.3-FLASH via ZCode**.

The current upstream public interface does not provide a documented, authenticated
per-task submit/status/cancel contract proving global queue idleness and safe
cancellation. The newer companion therefore refuses unproven Agent! dispatch rather
than guessing a target, synthesizing global keystrokes or automatically retrying an
uncertain action. [Upstream boundary](docs/UPSTREAM-CAPABILITY-AUDIT.md). A manual
draft may be copied for user-directed use in Agent!; that is not a verified companion
execution. Local reviewed app opening, [browser URL handoff](docs/browser-navigation.md) and explicit text-only requests are distinct routes. Browser handoff is not a page-load or browsing-result check.

Preview 3 passed **36 isolated suites, 3,978 checks, zero failures** on Apple silicon.
Gemini independently reviewed and approved the final synthetic native setup,
text-only composer (light/dark) and browser review (light/dark); merged render
outputs matched the approved fixtures byte-for-byte. Both companion bundles are
ad-hoc signed and passed strict signature and ZIP checksum verification.
The exact source revision and artifact checksums are recorded in release metadata.
See [QA status](docs/QA.md). No broad device coverage, live browser page-load,
provider/swarm/MCP certification, notarization or universal Mac app control is
claimed. Normal permissions and user review remain required.

## Quick start

**Prerequisites:** Apple silicon Mac, the tested macOS 27.4 development environment
(other versions unverified), Xcode or Command Line Tools with a matching SDK,
and a separately installed Agent! runtime required by the current installer.

1. Install Agent! using its own official [v1.1.112.312 release](https://github.com/AgentiLoop/Agent/releases/tag/v1.1.112.312) and follow its independent license and setup instructions. Do not use an unfamiliar repackaged backend.
2. Clone this companion repository and run:

   ```sh
   ./scripts/build.sh
   ./scripts/test.sh
   ```

   The build creates two complete companion app bundles, ZIPs and checksums
   in a new `dist/build-*` folder. Neither command installs or launches a production app.
3. Read [Installation and permissions](docs/INSTALL.md) for installation, startup and rollback. The bundle filenames are compatibility contracts.
4. Open SoloDive yourself. If the app is held, resolve the safety concern rather than bypassing it. In desktop mode with Accessibility missing, the app presents its own setup once; grant permission only by opening ordinary macOS settings and making your own choice. Select **Use text-only chat** to type without granting Accessibility. Desktop actions remain blocked without that permission.
5. For a harmless local action, request a literal installed-app open and review the exact target. For a reviewed browser address, use `open https://example.com/docs in Firefox` and review the exact URL and browser. For text-only use, select **Text-only (ask before AI providers)** in the menu, configure **Providers & Advisory Comparison**, and separately review any request before external connection. Keep credentials out of source, logs and fixtures.

General upstream Agent! execution is not an available safe route when its task state
cannot be proven. Do not attempt to clear unknown activity or disable safeguards to
make it run.

**Packaging scope:** everything needed to build the SoloDive companion is in this
repo; Agent! is an external runtime prerequisite of the current installer. Optional
local helpers such as `skydive-web` and `zai-code` are not bundled. Missing helpers
are not permission to download or execute unreviewed code.

## Development

```sh
./scripts/build.sh
./scripts/test.sh
```

The test script creates isolated disposable test roots and compiles a fixed set of pure/isolated tests. It does not run live AX automation, launch the backend, trigger microphone capture, or call a real provider.

Use the [release process](docs/RELEASING.md) to synchronize tested commits and version tags across GitHub and GitLab. No blind background mirroring, secret storage, or automatic force-push.

## Credits and license

- **Original execution framework:** [AgentiLoop Agent!](https://github.com/AgentiLoop/Agent) by Todd Bruss / AgentiLoop.ai (a Logos InkPen LLC company). Required upstream notice: Copyright (c) 2026 AgentiLoop.ai, a Logos InkPen LLC company (https://AgentiLoop.ai).
- The current upstream [license](https://github.com/AgentiLoop/Agent/blob/main/LICENSE) is PolyForm Noncommercial 1.0.0. Its source and binary terms must be respected; commercial use is not permitted absent a separate license. We do not redistribute its source or official signed binaries here.
- The independently authored SoloDive companion code and assets are licensed under [MIT](LICENSE), subject to the third-party notices in [NOTICE](NOTICE.md). No upstream runtime is included.
- SoloDive is independent and not affiliated with Apple, OpenAI, Agent!, or Z.AI. All third-party marks are used solely for attribution.

## Optional Z.AI invite

[![Z.AI Coding Plans — Check invite offer](docs/images/zai-referral.svg)](https://z.ai/subscribe?ic=R0K78RJKNW)

Optional referral link; the publisher may receive referral benefits. Eligibility and any discount are determined by Z.AI at checkout. No specific discount is guaranteed. This is not required to use SoloDive.

Developed with attention to the calm, expressive and fluid desktop-agent experience.
