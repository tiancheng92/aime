#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
operation=--install
if [[ $# == 1 && "$1" == --build ]]; then
    # install.swift consumes dist/AIME.app. Never install an older release
    # after a benchmark build or reuse a bundle that predates a word update.
    AIME_ENGINE_FROM= AIME_BUILD_ROOT="$PWD" ./scripts/build.sh
elif [[ $# == 1 && "$1" == --repair-source ]]; then
    operation=--repair-source
elif [[ $# != 0 ]]; then
    echo "用法：scripts/install.sh [--build | --repair-source]" >&2
    exit 2
fi
identity=$(scripts/sign.sh --identity)
exec xcrun swift scripts/install.swift "$operation" "$identity"
