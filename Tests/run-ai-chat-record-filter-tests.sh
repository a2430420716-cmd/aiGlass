#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

test_dir=$(mktemp -d "${TMPDIR:-/tmp}/aiglass-ai-record-filter.XXXXXX")
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -swift-version 6 -default-isolation MainActor -module-cache-path "$test_dir/cache" \
  AIGlass/AIChatRecordFilter.swift Tests/AIChatRecordFilterTests.swift \
  -o "$test_dir/filter"
"$test_dir/filter"

python3 Tests/prepare-ai-chat-session-probe.py "$test_dir/session-probe"
xcrun swiftc -swift-version 6 -default-isolation MainActor -module-cache-path "$test_dir/cache" \
  "$test_dir/session-probe/ChatFixtures.swift" "$test_dir/session-probe/AIChatSession.swift" \
  AIGlass/AIChatRecordFilter.swift Tests/AIChatSessionTests.swift \
  -o "$test_dir/session"
"$test_dir/session"
