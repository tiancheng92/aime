#!/bin/bash
# Exercise the shell handoff without registering an input source or touching
# the login keychain. The Swift rollback test covers the installation itself.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/project with spaces/scripts"
cd "$tmp/project with spaces"
cp "$root/scripts/install.sh" scripts/
cat >scripts/build.sh <<'STUB'
#!/bin/bash
set -eu
[[ "$AIME_BUILD_ROOT" == "$PWD" && -z "$AIME_ENGINE_FROM" ]]
echo build >>steps
exit "${BUILD_RC:-0}"
STUB
cat >scripts/sign.sh <<'STUB'
#!/bin/bash
set -eu
[[ "$*" == --identity ]]
echo identity >>steps
echo local-test
STUB
cat >xcrun <<'STUB'
#!/bin/bash
set -eu
case "$*" in
    "swift scripts/install.swift --install local-test") echo install >>steps ;;
    "swift scripts/install.swift --repair-source local-test") echo repair >>steps ;;
    *) exit 1 ;;
esac
STUB
chmod +x scripts/*.sh xcrun
export PATH="$PWD:/usr/bin:/bin" AIME_ENGINE_FROM=/stale.app AIME_BUILD_ROOT="$tmp/benchmark"
script="$PWD/scripts/install.sh"
run() {
    : >steps
    local status=0
    (cd "$tmp"; "$script" "${@:3}") || status=$?
    [[ "$status" == "$1" && "$(cat steps)" == "$2" ]]
}
run 0 $'build\nidentity\ninstall' --build
run 0 $'identity\ninstall'
run 0 $'identity\nrepair' --repair-source
run 2 '' --repair-source --build 2>/dev/null
BUILD_RC=37 run 37 build --build
run 2 '' --build unexpected 2>/dev/null
echo '一键安装检查通过，构建失败时未进入安装流程。'
