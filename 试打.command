#!/bin/bash
set -eu
app="$HOME/Library/Input Methods/AIME.app"
if [[ ! -d "$app" ]]; then
    echo '请先在项目目录运行 scripts/build.sh 和 scripts/install.sh。' >&2
    exit 1
fi
exec /usr/bin/open "$app" --args --show-trial
