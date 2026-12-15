#!/bin/bash
# Default: two private fixture processes. --installed exercises the selected IMK service.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/core-build.sh
mode=--fixture
if [[ "${1:-}" == "--installed" ]]; then
    mode=--installed
    shift
fi
app="${1:-$PWD/dist/AIME.app}"
[[ "$app" == /* ]] || app="$PWD/$app"
workdir=$(mktemp -d "${TMPDIR:-/tmp}/aime-frames.XXXXXXXX")
trap 'rm -rf "$workdir"' EXIT
export AIME_BUILD_ROOT="$workdir" AIME_SWIFT_JOBS="${AIME_SWIFT_JOBS:-6}"
aime_prepare_core
fw="$app/Contents/Frameworks"
sources=()
for f in Sources/*.swift; do
    [[ "$f" == Sources/main.swift ]] || sources+=("$f")
done
xcrun swiftc -O -parse-as-library "${AIME_CORE_FLAGS[@]}" -D AIME_FRAME_PROBE -D AIME_PREPARE_PANEL \
    -I Engine/CRime -L "$fw" -lrime -Xlinker -rpath -Xlinker "$fw" \
    "${sources[@]}" Tests/Performance/{CoreWarm,FrameProbe}.swift -o "$workdir/probe"
mkdir "$workdir/home"
cd "$workdir"
HOME="$workdir/home" CFFIXED_USER_HOME="$workdir/home" TMPDIR="$workdir/home/" \
    "$workdir/probe" "$app/Contents/Resources/Rime" "$mode"
