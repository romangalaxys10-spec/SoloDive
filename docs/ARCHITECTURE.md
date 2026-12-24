# Companion architecture

```text
User ──> SoloDive (Swift / AppKit notch)
          │   native UI and input
          │   target identity + run correlation
          ▼
         Agent! application (separately installed)
          │   upstream tools / providers
          ▼
         correlated terminal result
          │
          └────> SoloDive completion card
                   │
         Cursor overlay (optional companion feedback)
```

- `Sources/Bubble/`: native presentation, reducer, field confirmation, control guard, provider and offline routing.
- `Sources/Cursor/`: cursor and overlay support, companion identity coordination.
- `Resources/`: SoloDive icon and menu glyph art.
- `packaging/`: explicit app metadata. Bundle IDs and expected install paths are stable contracts and must be changed only with a migration plan.
- `Tests/`: isolated logic and rendering sources. Source assertions read the code from the checkout, not a developer's machine.
- `scripts/`: local build, test, explicit installation and dual-remote release helper.

Default desktop tasks rely on the configured Agent! backend. Local text-only routing and optional helper-based paths are separate; check availability and authorization, and do not assume the provider transports are enabled.

The legacy companion configuration file can store an API key in a user-readable JSON file with mode 0600; this is not Keychain protection. Prefer the upstream credential manager and do not enter real secrets into preview builds, fixtures, or logs. The repository never includes configuration or history files. Future migration to keychain-backed storage remains a release security review item.
