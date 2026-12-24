# Companion architecture

```text
User → SoloDive (Swift / AppKit, native UI)
      │ exact run identity / scope / single-flight gate
      ├─ reviewed, literal local app open → bounded OS observation
      ├─ text-only → full prompt / recipient / budget review
      │              → configured HTTPS route or advisory comparison
      ├─ MCP Manager → separately approved connection and read-only tool
      └─ Agent! integration → only with provable safe upstream task control
                              (currently blocked when that proof is unavailable)

One local task receipt / completion surface; optional separate cursor companion.
```

- `Sources/Bubble/`: native presentation, reviewed operations, run and context
  coordination, provider settings/routing, local stores and scoped tool management.
- `Sources/Cursor/`: optional native cursor/overlay support.
- `Resources/`: SoloDive icon and menu artwork.
- `packaging/`: explicit metadata; bundle identities and paths are compatibility
  contracts.
- `Tests/`: isolated actual-source logic, protocol doubles and offscreen rendering.
- `scripts/`: build, test, explicit installation and reviewed dual-remote release.

Independent text-only routing has no desktop execution authority. An authorized
request binds the exact prompt, possible HTTPS destinations and configured estimates;
credentials for this route are bound to the specific provider/endpoint in Keychain.
Optional advisory responses are independent text requests, not additional executors.
Uncertain remote outcomes do not justify replay or a successful-cancellation label.

History and memory are opt-in local records scoped by project/session; reviewed
context is one use, not a hidden transcript. Workflow recipes store reviewed labels
and capability descriptors, not past inputs or authority. MCP configurations and
credentials are managed separately; connection and each supported read-only call
are reviewed explicitly. MCP server output is untrusted; a server's claimed
read-only hint is not assurance of its behavior.

Previous companion versions may have stored an API key or raw prompt history in
`~/.agent-s-bubble.json`. SoloDive does not open, migrate, overwrite or delete that
file. Voice/UI preferences now start at defaults and use
`~/.solodive-ui-preferences.json`, containing only fixed preference fields. Review
old settings manually if needed; do not copy old credentials or prompts into this
file. Configure native text-only routing explicitly in AI Providers with an
endpoint-bound Keychain profile, or use the upstream credential manager for Agent!.
Connection template fields are transient. Never include credentials in the
repository, logs or fixtures.

See [upstream boundary](UPSTREAM-CAPABILITY-AUDIT.md) for why undocumented Agent!
control is not treated as a safe autonomous route.
