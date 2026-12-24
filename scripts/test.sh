#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
mkdir -p dist
TESTROOT="$(mktemp -d "$ROOT/dist/test.XXXXXX")"
export SOLODIVE_QA_DIR="$TESTROOT/qa"
export SOLODIVE_TEST_ASSETS_DIR="$ROOT/Resources/gemini-final-svg"
mkdir -p "$SOLODIVE_QA_DIR"
# All source-test entrypoints are separately compiled and never invoke production AppDelegate startup.
# AGENT_TEST forces a disposable home-like root in integration tests.
SOURCES=()
for f in Sources/Bubble/*.swift; do [[ "$f" == */main.swift ]] || SOURCES+=("$f"); done
VIS=(Sources/Bubble/Presentation.swift Sources/Bubble/PillCardContainer.swift Sources/Bubble/NativeGlyph.swift Sources/Bubble/ConfirmableField.swift)
SUITES=(AgentTest SafetyTests AgentContractTests ManualSubmitTests HTTPSAdapterTests RoutingTests MorphTests VisTests)
if [[ $# -gt 0 ]]; then SUITES=("$@"); fi
FAILED=0
for suite in "${SUITES[@]}"; do
  case "$suite" in
    AgentTest|SafetyTests|AgentContractTests|ManualSubmitTests|HTTPSAdapterTests|RoutingTests|MorphTests|VisTests) ;;
    *) echo "Unknown suite $suite"; exit 2;;
  esac
  work="$TESTROOT/$suite"
  mkdir -p "$work"
  cp "Tests/$suite.swift" "$work/main.swift"
  if [[ "$suite" == RoutingTests ]]; then printf '\nexit(routingMain())\n' >> "$work/main.swift"; fi
  case "$suite" in MorphTests|VisTests) src=("${VIS[@]}");; *) src=("${SOURCES[@]}");; esac
  if ! xcrun swiftc -O -D AGENT_TEST "${src[@]}" "$work/main.swift" -o "$work/test" >"$work/compile.log" 2>&1; then
    echo "$suite: compile FAIL ($work/compile.log)"
    tail -12 "$work/compile.log"
    FAILED=1; continue
  fi
  if ! "$work/test" >"$work/run.log" 2>&1; then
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
if [[ $# == 0 ]] && git rev-parse --verify HEAD >/dev/null 2>&1 && [[ -z "$(git status --porcelain)" ]]; then
  git rev-parse HEAD > dist/tested-commit
fi
