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

<div align="center">
  <img src="docs/images/vis2-dark-summary.png" width="420" alt="Dark SoloDive completion bubble, with Fresh, Copy and Accept">
  <img src="docs/images/vis2-light-summary.png" width="420" alt="Light SoloDive completion bubble">
  <br>
  <sub>Actual native renderer output using synthetic QA data. Not a promise of all live behavior.</sub>
</div>

- **One interface.** A compact native notch surface, a readable completion card and inline follow-ups without duplicate reply panels.
- **Thoughtful interaction.** Native glass treatment, quiet actions, restrained motion, accessibility and Reduce Motion support.
- **Real work, not simulated progress.** The companion routes tasks through the separately installed Agent! app, with a run-tagged result correlation path.
- **Control stays with you.** User-directed permissions, Stop, target verification and fail-closed handling for uncertain submissions.
- **Provider flexibility.** Provider settings, main model, ordered fallback and an advisory swarm design are under active development. Mock routing is not live-provider evidence.

## SoloDive vs Agent!

| | Original [Agent!](https://github.com/AgentiLoop/Agent) | SoloDive |
|---|---|---|
| ⚙️ Role | Autonomous Mac agent and execution harness | Independent native companion for that harness |
| 🪟 Experience | Main agent app and its own workflow | Compact notch bubble and optional cursor feedback |
| 💬 Conversation | Agent! provides the actual agent responses | One presentation surface for correlated replies, follow-ups, Fresh, Copy and Accept |
| 🧭 Task execution | Upstream tools and providers | Uses Agent!; does not replace or reimplement all of its tools |
| 🎛️ Workflow | Full upstream application | Bubble-first interface; keeping the backend window in the background is a release validation gate |
| 🎨 UI | Upstream interface and assets | SoloDive's own Descending Aperture icon and AppKit glass treatment |
| 🔐 Permissions | Upstream's own permission model | Companion's target/focus checks, run identity and Stop; normal macOS approval remains required |
| 🧩 Distribution | Official separately licensed Agent! releases | Companion source/build files here; no upstream executable redistributed |
| 📦 Status | Upstream app release | Development preview with a documented verification ledger |

<div align="center">
  <img src="docs/images/vis2-light-send-arrow.png" width="420" alt="Follow-up field with inline send arrow">
  <br><sub>Inline follow-up with one primary action.</sub>
</div>

## Release status

**0.2.0 development preview — December 2026.**

- Observed in the earlier installed build: a user-submitted Firefox launch reached Agent! via Accessibility confirmation and returned one correlated completion card.
- Native preview and isolated visual/logic tests have run on Apple silicon; this repository snapshot is a distinct build. See [QA status](docs/QA.md) for exactly what was rerun.
- A background-first delivery fix is being developed; no claim is made that the backend window never appears until real cold/warm integration is validated.
- Live multi-provider routing, fallback, swarm, all app coverage, continuous voice and actual portability beyond the tested machine are not certified.
- Live integration tested with **Z.AI GLM-5.3-FlashX-legal** (code + vision): one user-authorized Firefox launch completed successfully and returned a single correlated result. This is the observed model configuration, not a guarantee about other models or an endorsement.
- Conversation continuity, contextual draft insertion and optional local memory are under active development; the current preview is not a claim that those features are complete.

## Quick start

**Prerequisites:** Apple silicon Mac, the tested macOS 27.4 development environment (other versions unverified), Xcode or Command Line Tools with a matching SDK, and a working separate installation of Agent!.

1. Install Agent! using its own official [v1.1.112.312 release](https://github.com/AgentiLoop/Agent/releases/tag/v1.1.112.312) and follow its independent license and setup instructions. Do not install an unfamiliar repackaged backend.
2. Clone this companion repository and run:

   ```sh
   ./scripts/build.sh
   ```

   The build compiles only companion source, creates two complete app bundles and a checksum file in a new `dist/build-*` folder. It does **not** install or launch either app.
3. See [Installation and permissions](docs/INSTALL.md) for safe installation, startup, backup and rollback instructions. The bundle filenames currently match the upstream integration contract.
4. Choose a supported provider in the upstream Agent! interface and configure it directly through the upstream product. Keep credentials out of this repository. Do not assume local routing is live.
5. Opt in to OS permissions via the normal macOS settings prompts only. Never bypass Gatekeeper or TCC. Start with a harmless request.

**Packaging scope:** everything needed to build the SoloDive companion is in this repo; Agent! is an external runtime prerequisite. The separately installed optional local commands `skydive-web` and `zai-code` are not bundled. A feature that needs either helper is unavailable without that independently provisioned helper.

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
