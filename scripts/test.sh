#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
umask 077
mkdir -p dist
# A failed/interrupted full suite must never leave a previous publication marker.
TEST_COMMIT=""
if [[ $# == 0 ]]; then
  rm -f dist/tested-commit
  if git rev-parse --verify HEAD >/dev/null 2>&1 && [[ -z "$(git status --porcelain)" ]]; then
    TEST_COMMIT="$(git rev-parse HEAD)"
  fi
fi
TESTROOT="$(mktemp -d "$ROOT/dist/test.XXXXXX")"
export SOLODIVE_QA_DIR="$TESTROOT/qa"
export SOLODIVE_TEST_ASSETS_DIR="$ROOT/Resources/gemini-final-svg"
mkdir -p "$SOLODIVE_QA_DIR"
# Runtime isolation: even a fixture accidentally using Foundation's default
# home resolves to disposable storage. Do not inherit API tokens, session
# variables, Keychain-related environment or caller-specific paths.
run_fixture() {
  local h="$work/home" t="$work/tmp"
  mkdir -p "$h" "$t"
  /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    HOME="$h" CFFIXED_USER_HOME="$h" AGENT_TEST_DIR="$h" TMPDIR="$t/" \
    SOLODIVE_MCP_RENDER_DIR="$SOLODIVE_QA_DIR" SOLODIVE_QA_DIR="$SOLODIVE_QA_DIR" SOLODIVE_TEST_ASSETS_DIR="$SOLODIVE_TEST_ASSETS_DIR" \
    "$@"
}
# All source-test entrypoints are separately compiled and never invoke production AppDelegate startup.
# AGENT_TEST forces a disposable home-like root in integration tests.

if [[ ! -d Sources/Bubble ]]; then echo "missing Sources/Bubble"; exit 2; fi
if [[ ! -f Sources/ContextStore.swift ]]; then echo "missing Sources/ContextStore.swift"; exit 2; fi
if [[ ! -f Sources/DiscordInsert.swift ]]; then echo "missing Sources/DiscordInsert.swift"; exit 2; fi

# Non-visual suites compile the full Bubble module (minus production main.swift)
# PLUS the top-level ContextStore / DiscordInsert sources. AgentSBubble references
# ConversationContext / ContextStore / DiscordInsert, so omitting them is a
# compile error, not an optional extra.
SOURCES=()
for f in Sources/Bubble/*.swift; do [[ "$f" == */main.swift ]] || SOURCES+=("$f"); done
SOURCES+=("Sources/ContextStore.swift" "Sources/DiscordInsert.swift" "Sources/SharedExecutionGate.swift" "Sources/RunGate.swift" "Sources/UpstreamStop.swift" "Sources/LearningStore.swift" "Sources/SuggestedLearning.swift" "Sources/LearningEval.swift" "Sources/LearningCandidateEval.swift")

# Visual suites stay on the four-file VIS list; they never compile the full module.
VIS=(Sources/Bubble/Presentation.swift Sources/Bubble/PillCardContainer.swift Sources/Bubble/NativeGlyph.swift Sources/Bubble/ConfirmableField.swift)

# URLProtocolFallbackTests compiles as its own main against a minimal transport
# set only. Do not mix it with HTTPSAdapterTests (different stub types:
# FallbackStubProtocol vs the HTTPSAdapter stubs).
URLSRC=(
  Sources/Bubble/ProviderKit.swift
  Sources/Bubble/SwarmKit.swift
  Sources/Bubble/SoloDiveRuntime.swift
  Sources/Bubble/OfflineTransport.swift
  Sources/Bubble/HTTPSAdapter.swift
)
for f in "${URLSRC[@]}"; do
  [[ -f "$f" ]] || { echo "missing $f"; exit 2; }
done

SUITES=(AgentTest SafetyTests AgentContractTests ManualSubmitTests HTTPSAdapterTests RoutingTests MorphTests VisTests ContextStoreTests SetLaneTests URLProtocolFallbackTests RunGateTests UpstreamStopTests DiscordInsertTests ProvidersPaneTests LearningTests HistoryMemoryStoreTests ScopedLearningReviewTests MCPCapabilityTests AuthorizedProviderRunTests CompanionLaunchTests CompetitiveFeaturesTests MCPManagerStoreTests NativeScopedAdapterTests MCPTransportTests LearningCandidateEvalTests LocalContextPickerTests LocalOpenFlowTests WorkflowRecipeStoreTests MCPManagerBridgeTests MCPManagerLayoutTests NativeTeachHostTests RunTimelineTests ExplicitTakeoverTests HistoryMemoryLayoutTests SharedExecutionTests)
if [[ $# -gt 0 ]]; then SUITES=("$@"); fi

# Optional bounded parallel execution of the *same* isolated suites. Each
# child uses its own test root and executable; only this full clean-commit
# parent can write the publication marker, after every child succeeds.
JOBS="${SOLODIVE_TEST_JOBS:-1}"
if [[ $# == 0 && "$JOBS" =~ ^[2-4]$ ]]; then
  failed=0; pids=(); pending=0
  for suite in "${SUITES[@]}"; do
    SOLODIVE_TEST_JOBS=1 /bin/bash "$ROOT/scripts/test.sh" "$suite" >"$TESTROOT/$suite.summary.log" 2>&1 &
    pids+=("$!"); pending=$((pending + 1))
    if [[ "$pending" -ge "$JOBS" ]]; then
      for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
      pids=(); pending=0
    fi
  done
  if [[ "$pending" -gt 0 ]]; then
    for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
  fi
  for suite in "${SUITES[@]}"; do
    summary="$TESTROOT/$suite.summary.log"
    if [[ ! -f "$summary" ]] || ! grep -q '^All requested offline suites passed\.' "$summary"; then failed=1; fi
    [[ ! -f "$summary" ]] || grep -v '^All requested offline suites passed\.' "$summary" || true
  done
  if [[ "$failed" != 0 ]]; then echo "One or more offline suites failed. $TESTROOT"; exit 1; fi
  if [[ -n "$TEST_COMMIT" && "$(git rev-parse HEAD)" == "$TEST_COMMIT" && -z "$(git status --porcelain)" ]]; then
    printf '%s\n' "$TEST_COMMIT" > "$TESTROOT/tested-commit"
    mv "$TESTROOT/tested-commit" dist/tested-commit
  fi
  echo "All requested offline suites passed. $TESTROOT"
  exit 0
fi

FAILED=0
for suite in "${SUITES[@]}"; do
  case "$suite" in
    AgentTest|SafetyTests|AgentContractTests|ManualSubmitTests|HTTPSAdapterTests|RoutingTests|MorphTests|VisTests|ContextStoreTests|SetLaneTests|URLProtocolFallbackTests|RunGateTests|UpstreamStopTests|DiscordInsertTests|ProvidersPaneTests|LearningTests|HistoryMemoryStoreTests|ScopedLearningReviewTests|MCPCapabilityTests|AuthorizedProviderRunTests|CompanionLaunchTests|CompetitiveFeaturesTests|MCPManagerStoreTests|NativeScopedAdapterTests|MCPTransportTests|LearningCandidateEvalTests|LocalContextPickerTests|LocalOpenFlowTests|WorkflowRecipeStoreTests|MCPManagerBridgeTests|MCPManagerLayoutTests|NativeTeachHostTests|RunTimelineTests|ExplicitTakeoverTests|HistoryMemoryLayoutTests|SharedExecutionTests) ;;
    *) echo "Unknown suite $suite"; exit 2;;
  esac
  # A missing Tests/<suite>.swift is a hard failure, never a silent skip.
  if [[ ! -f "Tests/$suite.swift" ]]; then
    echo "$suite: missing Tests/$suite.swift"
    FAILED=1
    continue
  fi
  work="$TESTROOT/$suite"
  mkdir -p "$work"

  if [[ "$suite" == HistoryMemoryStoreTests || "$suite" == ScopedLearningReviewTests || "$suite" == LearningCandidateEvalTests ]]; then
    if ! xcrun swiftc -O Sources/SuggestedLearning.swift Sources/LearningStore.swift Sources/LearningCandidateEval.swift Sources/Bubble/HistoryMemoryStore.swift Sources/Bubble/ScopedLearningReview.swift "Tests/$suite.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -8 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; grep -E '^(FAIL|PASS=)' "$work/run.log" | tail -8 || true; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == MCPCapabilityTests ]]; then
    if ! xcrun swiftc -O Sources/Bubble/MCPCapability.swift Sources/Bubble/CapabilityPlanner.swift Tests/MCPCapabilityTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == CompanionLaunchTests ]]; then
    if ! xcrun swiftc -O Sources/Bubble/CompanionLaunchPolicy.swift Tests/CompanionLaunchTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -8 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; grep -E '^(FAIL|PASS=)' "$work/run.log" | tail -8 || true; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == CompetitiveFeaturesTests ]]; then
    if ! xcrun swiftc -O Sources/Bubble/CapabilityPlanner.swift Sources/Bubble/TaskInteraction.swift Sources/Bubble/TeachMode.swift Sources/Bubble/ScopedContextPicker.swift Sources/Bubble/WorkflowRecipes.swift Sources/Bubble/CompetitiveViews.swift Sources/SharedExecutionGate.swift Sources/RunGate.swift Tests/CompetitiveFeaturesTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == MCPManagerStoreTests ]]; then
    if ! xcrun swiftc -O Sources/Bubble/MCPCapability.swift Sources/Bubble/MCPManagerStore.swift Tests/MCPManagerStoreTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == ExplicitTakeoverTests ]]; then
    if ! xcrun swiftc -O Sources/Bubble/TaskInteraction.swift Sources/Bubble/CapabilityPlanner.swift Sources/Bubble/NativeScopedAdapter.swift Sources/Bubble/LocalOpenCommand.swift Sources/SharedExecutionGate.swift Sources/RunGate.swift Tests/ExplicitTakeoverTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == NativeScopedAdapterTests ]]; then
    if ! xcrun swiftc -O Sources/Bubble/CapabilityPlanner.swift Sources/Bubble/NativeScopedAdapter.swift Tests/NativeScopedAdapterTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == MCPTransportTests ]]; then
    if ! xcrun swiftc -O Tests/fixtures/HarmlessMCPServer.swift -o "$work/fixture-server" >"$work/fixture-compile.log" 2>&1; then
      echo "$suite: fixture compile FAIL"; tail -12 "$work/fixture-compile.log"; FAILED=1; continue
    fi
    if ! xcrun swiftc -O -D AGENT_TEST Sources/Bubble/MCPCapability.swift Sources/Bubble/MCPProtocolSession.swift Sources/Bubble/MCPTransportAdapter.swift Tests/MCPTransportTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" "$work/fixture-server" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == LocalContextPickerTests ]]; then
    if ! xcrun swiftc -O -D AGENT_TEST "${SOURCES[@]}" Tests/LocalContextPickerTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == LocalOpenFlowTests ]]; then
    if ! xcrun swiftc -O Sources/Bubble/CapabilityPlanner.swift Sources/Bubble/NativeScopedAdapter.swift Sources/Bubble/LocalOpenCommand.swift Sources/SharedExecutionGate.swift Sources/RunGate.swift Tests/LocalOpenFlowTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == WorkflowRecipeStoreTests ]]; then
    if ! xcrun swiftc -O Sources/Bubble/{WorkflowRecipeStore,WorkflowRecipeWindow,WorkflowRecipes,CompetitiveViews,CapabilityPlanner,TaskInteraction,NativeScopedAdapter,ScopedContextPicker}.swift Sources/SharedExecutionGate.swift Sources/RunGate.swift Tests/WorkflowRecipeStoreTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == MCPManagerBridgeTests || "$suite" == MCPManagerLayoutTests ]]; then
    if ! xcrun swiftc -O -D AGENT_TEST Sources/Bubble/MCPCapability.swift Sources/Bubble/MCPProtocolSession.swift Sources/Bubble/MCPTransportAdapter.swift Sources/Bubble/MCPManagerStore.swift Sources/SharedExecutionGate.swift Sources/Bubble/MCPManagerBridge.swift Sources/Bubble/MCPManagerWindow.swift "Tests/$suite.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == NativeTeachHostTests ]]; then
    if ! xcrun swiftc -O -D AGENT_TEST Sources/Bubble/CapabilityPlanner.swift Sources/Bubble/TeachMode.swift Sources/Bubble/NativeScopedAdapter.swift Sources/Bubble/NativeTeachHost.swift Tests/NativeTeachHostTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == RunTimelineTests ]]; then
    if ! xcrun swiftc -O Sources/SharedExecutionGate.swift Sources/RunGate.swift Sources/Bubble/RunReceiptTimeline.swift Tests/RunTimelineTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == HistoryMemoryLayoutTests ]]; then
    if ! xcrun swiftc -O Sources/SuggestedLearning.swift Sources/LearningStore.swift Sources/LearningCandidateEval.swift Sources/Bubble/HistoryMemoryStore.swift Sources/Bubble/ScopedLearningReview.swift Sources/Bubble/HistoryMemoryWindow.swift Tests/HistoryMemoryLayoutTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == SharedExecutionTests ]]; then
    if ! xcrun swiftc -O -D AGENT_TEST Sources/SharedExecutionGate.swift Sources/RunGate.swift Sources/Bubble/CapabilityPlanner.swift Sources/Bubble/TaskInteraction.swift Sources/Bubble/MCPCapability.swift Sources/Bubble/MCPProtocolSession.swift Sources/Bubble/MCPTransportAdapter.swift Sources/Bubble/MCPManagerStore.swift Sources/Bubble/MCPManagerBridge.swift Tests/SharedExecutionTests.swift -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; tail -12 "$work/run.log"; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == ContextStoreTests ]]; then
    # @main lives in the test file; do not rename to main.swift.
    if ! xcrun swiftc -O Sources/ContextStore.swift "Tests/ContextStoreTests.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -8 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; grep -E '^(FAIL|PASS=)' "$work/run.log" | tail -8 || true; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == RunGateTests ]]; then
    if ! xcrun swiftc -O Sources/SharedExecutionGate.swift Sources/RunGate.swift "Tests/RunGateTests.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -8 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; grep -E '^(FAIL|PASS=)' "$work/run.log" | tail -8 || true; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == UpstreamStopTests ]]; then
    if ! xcrun swiftc -O Sources/UpstreamStop.swift "Tests/UpstreamStopTests.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -8 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; grep -E '^(FAIL|PASS=|SUMMARY)' "$work/run.log" | tail -8 || true; FAILED=1
    else
      echo "$suite: $(grep -E '^(PASS=|SUMMARY)' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == DiscordInsertTests ]]; then
    # Include the production CompletionCardView offscreen action path, not only pure policy tests.
    if ! xcrun swiftc -O -D DISCORD_CARD_TEST "${VIS[@]}" Sources/DiscordInsert.swift "Tests/DiscordInsertTests.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -8 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; grep -E '^(FAIL|PASS=)' "$work/run.log" | tail -8 || true; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == SetLaneTests ]]; then
    # Staged settings tests use their own @main, vendored at Tests/SetMain.swift
    # (no private home-directory dependency).
    if [[ ! -f "Tests/SetMain.swift" ]]; then
      echo "$suite: missing Tests/SetMain.swift"
      FAILED=1; continue
    fi
    if ! xcrun swiftc -O -D AGENT_TEST "${SOURCES[@]}" \
        "Tests/SetLaneTests.swift" "Tests/SetMain.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -8 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; grep -E '^(FAIL|PASS=)' "$work/run.log" | tail -8 || true; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == LearningTests ]]; then
    LSRC=(
      Sources/LearningStore.swift Sources/SuggestedLearning.swift Sources/LearningEval.swift Sources/LearningCandidateEval.swift
    )
    for f in "${LSRC[@]}"; do [[ -f "$f" ]] || { echo "missing $f"; FAILED=1; continue 2; }; done
    if ! xcrun swiftc -O "${LSRC[@]}" "Tests/LearningTests.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -8 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; grep -E '^(FAIL|PASS=)' "$work/run.log" | tail -8 || true; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == ProvidersPaneTests ]]; then
    # Pane tests define their own agentTestDir; do not compile AgentSBubble.
    PUXSRC=(
      Sources/Bubble/ProviderKit.swift Sources/Bubble/ProviderReadiness.swift
      Sources/Bubble/ProviderSettings.swift Sources/Bubble/ProvidersPane.swift
      Sources/Bubble/SwarmKit.swift Sources/Bubble/SoloDiveRuntime.swift
      Sources/Bubble/OfflineTransport.swift Sources/Bubble/HTTPSAdapter.swift
      Sources/Bubble/RouteWire.swift Sources/Bubble/TaskMode.swift Sources/Bubble/AuthorizedProviderRun.swift
      Sources/ContextStore.swift Sources/DiscordInsert.swift Sources/SharedExecutionGate.swift Sources/RunGate.swift
    )
    if ! xcrun swiftc -O "${PUXSRC[@]}" "Tests/ProvidersPaneTests.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -8 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; grep -E '^(FAIL|PASS=)' "$work/run.log" | tail -8 || true; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  if [[ "$suite" == URLProtocolFallbackTests ]]; then
    # Compile AS main.swift (the file ends with top-level `exit(protMain())`)
    # against URLSRC only. Stage OfflineTransport.swift / SoloDiveRuntime.swift
    # next to main.swift so the in-test source-hygiene checks read real files.
    cp "Tests/URLProtocolFallbackTests.swift" "$work/main.swift"
    cp Sources/Bubble/OfflineTransport.swift Sources/Bubble/SoloDiveRuntime.swift "$work/"
    if ! xcrun swiftc -O "${URLSRC[@]}" "$work/main.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
      echo "$suite: compile FAIL"; tail -12 "$work/compile.log"; FAILED=1; continue
    fi
    if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
      echo "$suite: FAIL"; grep -E '^(FAIL|PASS=)' "$work/run.log" | tail -14 || true; FAILED=1
    else
      echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
    fi
    continue
  fi

  cp "Tests/$suite.swift" "$work/main.swift"
  if [[ "$suite" == RoutingTests ]]; then printf '\nexit(routingMain())\n' >> "$work/main.swift"; fi
  case "$suite" in MorphTests|VisTests) src=("${VIS[@]}");; *) src=("${SOURCES[@]}");; esac
  if ! xcrun swiftc -O -D AGENT_TEST "${src[@]}" "$work/main.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
    echo "$suite: compile FAIL ($work/compile.log)"
    tail -12 "$work/compile.log"
    FAILED=1; continue
  fi
  if ! run_fixture "$work/test" >"$work/run.log" 2>&1; then
    echo "$suite: FAIL ($work/run.log)"
    grep -E '^(FAIL|PASS=)' "$work/run.log" | tail -14 || true
    FAILED=1
  else
    echo "$suite: $(grep -E '^PASS=' "$work/run.log" | tail -1)"
  fi
done
if (( FAILED )); then echo "One or more offline suites failed. $TESTROOT"; exit 1; fi
echo "All requested offline suites passed. $TESTROOT"
# Only an all-suite test of a clean, committed source gets a publication marker.
if [[ $# == 0 && -n "$TEST_COMMIT" ]] && [[ "$(git rev-parse HEAD)" == "$TEST_COMMIT" ]] && [[ -z "$(git status --porcelain)" ]]; then
  printf '%s\n' "$TEST_COMMIT" > "$TESTROOT/tested-commit"
  mv "$TESTROOT/tested-commit" dist/tested-commit
fi
