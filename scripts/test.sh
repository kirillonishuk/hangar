#!/bin/bash
# `swift test --disable-xctest` that also fails when a test process ends early with exit code 0 (a test that reached
# `exit` or `NSApp.terminate`): SwiftPM passes such a run though the tests after it never ran. Every bundle that starts
# must print its closing line. Usage: scripts/test.sh [swift test options]
#
# Tests in flight are limited to twice the cores. swift-testing's default is no limit: all ~1400 UI tests start at once and
# share the main actor, every `await` waits a whole round of them (over a minute on CI's 3 cores), and deadlines pass.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

log=$(mktemp -t hangar-test)
trap 'rm -f "$log"' EXIT
swift test --disable-xctest --experimental-maximum-parallelization-width $((2 * $(sysctl -n hw.ncpu))) "$@" 2>&1 | tee "$log" || exit 1

started=$(grep -c 'Test run started\.' "$log")
passed=$(grep -cE 'Test run with .* passed after' "$log")
want=$(ls -d Tests/*Tests | wc -l)  # a full run starts every bundle
[[ " $*" =~ \ --(filter|skip)([\ =]|$) ]] && want=1
[ "$started" -ge 1 ] && [ "$started" -ge "$want" ] && [ "$started" -eq "$passed" ] && exit 0
echo "::error::$started test process(es) started, $passed finished, at least $((want)) expected: one ended early or never started (or no test matched)." >&2
exit 1
