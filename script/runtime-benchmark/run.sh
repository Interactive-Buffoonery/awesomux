#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
./script/ensure_ghostty_artifacts.sh
swift build --product AwesoMuxCore
bin="$(swift build --show-bin-path)"
work="$(mktemp -d "$PWD/.build/runtime-benchmark.XXXXXXXX")"
trap 'trash "$work"' EXIT
# Keep the fixture and file reader constant across both renderer versions.
echo "@testable import AwesoMuxCore" > "$work/Baseline.swift"
git show 7e7f77218504fae3a83ce2316b428676cdb3b786:Sources/AwesoMuxCore/Services/AgentTranscriptRenderer.swift |
    # Adapt the old Swift names and tuple access to the current reader.
    sed '
        s/AgentTranscriptRenderer/BaselineTranscriptRenderer/g
        s/\.pi\([^[:alnum:]_]\)/.piAgent\1/g
        s/let tail: Data/let tail: SecureFileSuffix/
        /let startOffset: UInt64/d
        /let precedingByte: UInt8?/d
        s/(tail, startOffset, precedingByte) =/tail =/
        s/jsonlTail: tail,/jsonlTail: tail.data,/
        s/hasEarlierBytes: startOffset/hasEarlierBytes: tail.startOffset/
        s/startsOnRecordBoundary: precedingByte/startsOnRecordBoundary: tail.precedingByte/
    ' >> "$work/Baseline.swift"
swiftc -parse-as-library -I "$bin" -L "$bin" -lAwesoMuxCore -lsqlite3 \
    -I .build/checkouts/swift-cmark/src/include \
    -I .build/checkouts/swift-cmark/extensions/include \
    -I .build/checkouts/swift-markdown/Sources/CAtomic/include \
    script/runtime-benchmark/Compare.swift "$work/Baseline.swift" -o "$work/compare"
"$work/compare" "$work/fixture.jsonl"
