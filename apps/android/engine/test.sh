#!/bin/sh
# Compiles the engine and its tests into a temporary folder and runs them. Nothing is installed or
# downloaded, and nothing is left behind. Needs JDK 17 or later.
#   ./test.sh           the Java tests, then the comparison with the iPhone's Swift code if this Mac
#                       has swiftc
#   ./test.sh --java    the Java tests only
set -eu
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/adsync-engine.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

echo "Compiling the engine"
mkdir "$work/main" "$work/test"
# --limit-modules: only the basic Java library, so nothing Android lacks can creep in from the others.
find "$here/src/main/java" -name '*.java' > "$work/main.txt"
javac --release 17 --limit-modules java.base -Xlint:all,-options -Werror -d "$work/main" "@$work/main.txt"
find "$here/src/test/java" -name '*.java' > "$work/test.txt"
javac --release 17 -Xlint:all,-options -Werror -cp "$work/main" -d "$work/test" "@$work/test.txt"
run() { java -Xmx512m -cp "$work/main:$work/test" "com.andadapt.adsync.engine.$@"; }

run EngineTest "$work/java-tests"

[ "${1:-}" = "--java" ] && exit 0
if ! command -v swiftc > /dev/null; then
    echo "Skipped: the comparison with Swift needs a Mac with swiftc"
    exit 0
fi
echo "Compiling the iPhone's engine"
shared="$here/../../ios/Shared"
swiftc -O "$shared/Fingerprint.swift" "$shared/Sync.swift" "$shared/SpeedMatch.swift" "$shared/Subtitles.swift" \
    "$shared/Transcribe.swift" "$here/swift-compare/main.swift" -module-cache-path "$work/modules" -o "$work/swift-compare"
run SwiftCompare make "$work/compare"
"$work/swift-compare" "$work/compare"
run SwiftCompare check "$work/compare"
