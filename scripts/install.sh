#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-}" in
    ""|--remove-legacy) ;;
    *) echo "用法：scripts/install.sh [--remove-legacy]" >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || exit 2
identity=$(scripts/sign.sh --identity)
exec xcrun swift scripts/install.swift "${1:---install}" "$identity"
