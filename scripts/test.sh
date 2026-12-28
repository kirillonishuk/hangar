#!/bin/bash
# `swift test --disable-xctest` that also fails when a test process ends early with exit code 0 (a test that reached
# `exit` or `NSApp.terminate`): SwiftPM passes such a run though the tests after it never ran. Every bundle that starts
# must print its closing line. Usage: scripts/test.sh [swift test options]
set -uo pipefail

log=$(mktemp -t hangar-test)
trap 'rm -f "$log"' EXIT
swift test --disable-xctest "$@" 2>&1 | tee "$log" || exit 1

started=$(grep -c 'Test run started\.' "$log")
passed=$(grep -cE 'Test run with .* passed after' "$log")
[ "$started" -gt 0 ] && [ "$started" -eq "$passed" ] && exit 0
echo "::error::$started test process(es) started, $passed finished: one ended early (or no test matched)." >&2
exit 1
