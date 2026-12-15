#!/bin/bash
# Render only from the checked-in demo screenshots, system fonts and synthesized instruments.
set -euo pipefail
cd "$(dirname "$0")/.."
src=scripts/showcase
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
xcrun swiftc -O -whole-module-optimization "$src"/{Display,Scenes,Movie}.swift -o "$out/movie"
if [[ "${1:-}" == --preview ]]; then
    mkdir -p dist/showcase
    "$out/movie" "$PWD/dist/showcase" --preview
    echo "dist/showcase/preview.png"
    exit
fi
xcrun swiftc -O "$src/Score.swift" -o "$out/score"
"$out/score" "$out/score.wav"
"$out/movie" "$out"
cp "$out"/aime-showcase.{mp4,png} docs/assets/
echo "docs/assets/aime-showcase.mp4"
