#!/bin/zsh
# Builds the recording store and speech engines with their scenario tests and runs them.
set -euo pipefail
here=${0:A:h}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc "$here/../Sources/Recordings.swift" "$here/../Sources/T3.swift" "$here/../Sources/Destinations.swift" "$here/../Sources/Speech.swift" "$here/../Sources/Vocabulary.swift" "$here/../Sources/Config.swift" "$here/../Sources/Capture.swift" "$here/../Sources/HotKeys.swift" "$here/../Sources/Events.swift" "$here/main.swift" -o "$out/tests"
"$out/tests"
