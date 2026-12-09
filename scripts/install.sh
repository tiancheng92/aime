#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# -eq 0 ]] || { echo "用法：scripts/install.sh" >&2; exit 2; }
identity=$(scripts/sign.sh --identity)
exec xcrun swift scripts/install.swift --install "$identity"
