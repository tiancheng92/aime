#!/bin/bash
set -euo pipefail
prepare=$(cd "$(dirname "$0")/../scripts" && pwd)/prepare-model-dependencies.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

# Simulate an interrupted first install that leaves a working interpreter behind.
cat > uv <<'STUB'
#!/bin/bash
set -euo pipefail
if [[ "$1" == venv ]]; then
    mkdir "$2" "$2/bin"
    ln -s /bin/bash "$2/bin/python"
    exit 0
fi
[[ "$1" == pip && "$2" == install && "$3" == --python && "$4" == "$PWD/venv/bin/python" && -x "$4" ]] || exit 2
if [[ ! -e interrupted ]]; then
    touch interrupted
    exit 71
fi
touch ready
STUB
chmod +x uv
export PATH="$PWD:/usr/bin:/bin"
status=0
bash "$prepare" "$PWD/venv" || status=$?
[[ $status == 71 && -x venv/bin/python && ! -e ready ]] || { echo '首次安装未按预期中断' >&2; exit 1; }
bash "$prepare" "$PWD/venv"
[[ -e ready ]] || { echo '重试时未补装模型转换依赖' >&2; exit 1; }
echo '模型转换依赖检查通过：首次安装中断后可复用环境并补齐依赖。'
