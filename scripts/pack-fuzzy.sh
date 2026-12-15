#!/bin/bash
# Run only in the unsigned staging bundle. Rime is process-global, so each
# worker gets an isolated home and staging path, including for cached builds.
set -euo pipefail
stage=${1:?}
cache_root=${2:?}
rime="$stage/AIME.app/Contents/Resources/Rime"
# No source tables are needed after prepare-engine.sh. Rime reuses the compiled
# table checksum instead of rereading 48 MiB for every mask.
# Reusing an engine may bring over a complete previous set. Only remove
# generated files from this temporary copy, never from the signed source.
if [[ -d "$rime/Fuzzy" ]]; then
    find "$rime/build" -type f \( -name 'ai_fuzzy_*.schema.yaml' -o -name 'ai_fuzzy_*.prism.bin' \) -delete
fi
for asset in ai_pinyin_wanxiang.dict.yaml cn_dicts Fuzzy; do
    if [[ -e "$rime/$asset" ]]; then mv "$rime/$asset" "$stage/"; fi
done
key=$(cd "$rime" && shasum -a 256 fuzzy-version-* ../../Frameworks/librime.1.dylib | shasum -a 256 | cut -c1-24)
cache="$cache_root/fuzzy-v1/$key"
mkdir -p "$cache" "$rime/Fuzzy"
jobs=8
pids=()
for ((i=0; i<jobs; ++i)); do
    home="$stage/fuzzy-$i"
    mkdir "$home"
    HOME="$home" CFFIXED_USER_HOME="$home" TMPDIR="$home/" \
        "$stage/prepare-fuzzy" "$rime" "$home/Rime" "$cache" "$i" "$jobs" >"$home/log" 2>&1 &
    pids+=("$!")
done
status=0
for ((i=0; i<jobs; ++i)); do
    log="$stage/fuzzy-$i/log"
    if wait "${pids[$i]}"; then
        # Only omit the expected table-only warning after successful validation.
        grep -vF "ai_pinyin_wanxiang.dict.yaml' does not exist." "$log" || true
    else
        tail -40 "$log" >&2
        status=1
    fi
done
exit "$status"
