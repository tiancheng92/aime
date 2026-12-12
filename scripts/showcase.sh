#!/bin/bash
# Render only from the checked-in demo screenshots, system fonts and synthesized instruments.
set -euo pipefail
cd "$(dirname "$0")/.."
src=scripts/showcase
out=.build/showcase
mkdir -p "$out"
xcrun swiftc -O -whole-module-optimization "$src"/{Display,Scenes,Movie}.swift -o "$out/movie"
if [[ "${1:-}" == --preview ]]; then
    "$out/movie" "$out" --preview
    echo "$out/preview.png"
    exit
fi
xcrun swiftc -O "$src/Score.swift" -o "$out/score"
"$out/score" "$out/score.wav"
"$out/movie" "$out"
cp "$out"/aime-showcase.{mp4,png} docs/assets/
echo "docs/assets/aime-showcase.mp4"
