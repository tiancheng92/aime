#!/bin/bash
# Source from the repository root. All runtime targets link the Rust core.
aime_build_root() {
    # Resolve even missing components (e.g. new/../..) before Cargo or mkdir.
    python3 -B - "$1" "${AIME_ENGINE_FROM:-}" <<'PY'
from pathlib import Path
import sys
root, repo = Path(sys.argv[1]).resolve(), Path.cwd()
dist = (repo / "dist").resolve()
if root.exists() and root.samefile(repo):
    root = repo
if root == repo and sys.argv[2]:
    sys.exit("引擎复用需要独立的 AIME_BUILD_ROOT。")
for suffix in ("", "dist", ".build", ".build/cargo"):
    path = (root / suffix).resolve()
    if any(p.lower().endswith(".app") for p in path.parts) or (
            root != repo and (path == dist or dist in path.parents or
                              (path.exists() and dist.exists() and path.samefile(dist)))):
        sys.exit(f"构建路径不能位于应用包或默认发布目录中，当前为 {path}")
print(root)
PY
}

# Keep --build-only and --run-only paired within a single checkout.
aime_benchmark_root() {
    local temp project
    temp=$(getconf DARWIN_USER_TEMP_DIR) || return 1
    [[ "$temp" == /* ]] || return 1
    project=$(pwd -P | shasum -a 256 | cut -c1-16) || return 1
    printf '%s/aime-bench-%s\n' "${temp%/}" "$project"
}

aime_prepare_core() {
    # Reject stale build commands before writing to the default dist directory.
    if [[ "${AIME_CORE:-release}" != release ]]; then
        echo "已移除旧的核心构建模式。请取消 AIME_CORE，另设 AIME_BUILD_ROOT 可指定输出目录。" >&2
        return 2
    fi
    AIME_BUILD_ROOT=$(aime_build_root "${AIME_BUILD_ROOT:-$PWD}") || return 2

    AIME_SWIFT_FLAGS=(-swift-version 6 -target arm64-apple-macos27.0)
    if [[ -n "${AIME_SWIFT_JOBS:-}" ]]; then
        [[ "$AIME_SWIFT_JOBS" =~ ^[1-9][0-9]*$ ]] || {
            echo "AIME_SWIFT_JOBS 必须为正整数。" >&2
            return 2
        }
        AIME_SWIFT_FLAGS+=(-j "$AIME_SWIFT_JOBS")
    fi
    command -v cargo >/dev/null || { echo "构建 AIME 需要 Cargo 和 aarch64-apple-darwin 工具链。" >&2; return 1; }
    local target=aarch64-apple-darwin target_dir="$AIME_BUILD_ROOT/.build/cargo"
    MACOSX_DEPLOYMENT_TARGET=27.0 cargo build --manifest-path Engine/AimeCore/Cargo.toml \
        --lib --target "$target" --target-dir "$target_dir" --release --locked || return 1
    AIME_CORE_FLAGS=("${AIME_SWIFT_FLAGS[@]}" -I Engine/CAimeCore -I Engine/CVime "$target_dir/$target/release/libaime_core.a")
}
