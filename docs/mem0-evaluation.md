# Memory architecture: local-first evaluation

SoloDive does not include Mem0 as a dependency or automatically send task memory to a hosted service.

The [Mem0 open-source project](https://github.com/mem0ai/mem0) and its
[overview](https://docs.mem0.ai/open-source/overview) were considered for retrieval.
A hosted LLM or embedding service can transmit private context outside the Mac.
The companion instead separates scoped short-lived follow-up context from
explicitly opted-in local history and reviewed learning candidates.

A future local-only retrieval experiment would require user-selected project scope,
retention and deletion controls, an explicit backend choice, documented data
handling, and measured holdout quality and latency. It is not part of this preview.
