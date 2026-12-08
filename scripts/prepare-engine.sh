#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
app=${1:?Usage: prepare-engine.sh path/to/app}
cache="$root/.build/engine"
frameworks="$app/Contents/Frameworks"
data="$app/Contents/Resources/Rime"
mkdir -p "$cache" "$frameworks/rime-plugins" "$data/build" "$data/opencc" "$data/cn_dicts" "$data/en_dicts"

fetch() {
    local name=$1 url=$2 digest=$3 part
    if ! echo "$digest  $cache/$name" | shasum -a 256 -c --status 2>/dev/null; then
        part=$(mktemp "$cache/$name.XXXXXXXX")
        if ! curl -fLsS --retry 2 "$url" -o "$part" || ! echo "$digest  $part" | shasum -a 256 -c --status; then
            rm -f "$part"
            return 1
        fi
        mv -f "$part" "$cache/$name"
    fi
}
fetch librime.tar.bz2 https://github.com/rime/librime/releases/download/1.18.0/rime-1.18.0-macOS-universal.tar.bz2 e82c4986b4efae96887d25097cbf712b6f47ab1cb27a36d4222dff9ff597568e
fetch Squirrel.pkg https://github.com/rime/squirrel/releases/download/1.1.2/Squirrel-1.1.2.pkg 614746013212937623d5bbab9901e9c43d1ec937aa32307d6b6092a05e308287
fetch wanxiang-lts-zh-hans.gram https://github.com/amzxyz/RIME-LMDG/releases/download/LTS/wanxiang-lts-zh-hans.gram 3fc15e6865b568fce55bee0347587bd3061faf10442f689debe598d6862eebdb
ice_revision=fbcc4a40e88062ec5924df7b302dc4c0e9f45359
ice_file() {
    local relative=$1 digest=$2 filename=${1##*/}
    fetch "ice-$ice_revision-$filename" "https://raw.githubusercontent.com/iDvel/rime-ice/$ice_revision/$relative" "$digest"
    cp "$cache/ice-$ice_revision-$filename" "$data/$relative"
}
ice_file cn_dicts/8105.dict.yaml 1f9a42b91dea6982baee2551981780271aeffd78876662b9c9f324e56b37b120
ice_file cn_dicts/base.dict.yaml 6b5dc3b0663526166bb11a558876b857bc5e29a3e461dd6c31907715e9428edc
ice_file cn_dicts/ext.dict.yaml 08ae8f6c5a2c1a5a4413559aad22accc4abfe40a5079b94e79319e04a36dd094
ice_file cn_dicts/tencent.dict.yaml af31db5df83239e50ee6da015ab5801953be544117fcf7419988ca315f55102b
ice_file cn_dicts/others.dict.yaml c7475d773e619f61b88d47fa8ec789aba02aa0d1c98edaed309e53487b048b32
ice_file opencc/emoji.txt 09e29b83ad367ea273e9ab438e572a7621649d93b36924ead28852762d2898b1
ice_file melt_eng.schema.yaml 81d01938e2c06c6b8c1cef15fee21955e3d6878cfa78e46545fffc3f51769829
ice_file melt_eng.dict.yaml e23bd4ea294d5e04e7b50fbd160fb253e489f44f28c2b8911af276d96db04973
ice_file en_dicts/en_ext.dict.yaml 67151f461391047171c18541673f0cc2d10b52b9860e489d7ddd75a1b11354ad
ice_file en_dicts/en.dict.yaml 1049164da983c1c5a933d6401df9a8e5f8a378b0c67b102e0f75f0a65226ec44
ice_file radical_pinyin.schema.yaml e5e0c5740a0114fb560870d95ff1efffd0a3951496268b98c9e8a43fdc52b240
ice_file radical_pinyin.dict.yaml 298bb907aff1d17fdc34e097f35dcfd3547e8a28d2640fa2c87340ce7e2ce058
if [[ ! -d "$cache/lib-1.18.0" ]]; then
    work=$(mktemp -d "$cache/lib-XXXXXXXX")
    tar xjf "$cache/librime.tar.bz2" -C "$work"
    mv "$work" "$cache/lib-1.18.0"
fi
if [[ ! -d "$cache/squirrel-1.1.2" ]]; then
    work=$(mktemp -d "$cache/pkg-XXXXXXXX")
    pkgutil --expand-full "$cache/Squirrel.pkg" "$work/expanded"
    mv "$work/expanded" "$cache/squirrel-1.1.2"
    rmdir "$work"
fi
dist="$cache/lib-1.18.0/dist"
squirrel="$cache/squirrel-1.1.2/Payload/Squirrel.app/Contents"
schemas="$squirrel/SharedSupport"
cp "$dist/lib/librime.1.18.0.dylib" "$frameworks/librime.1.dylib"
ln -sf librime.1.dylib "$frameworks/librime.dylib"
cp "$squirrel/Frameworks/rime-plugins/librime-octagram.dylib" "$frameworks/rime-plugins/librime-octagram.dylib"
cp -c "$cache/wanxiang-lts-zh-hans.gram" "$data/wanxiang-lts-zh-hans.gram" 2>/dev/null || cp "$cache/wanxiang-lts-zh-hans.gram" "$data/wanxiang-lts-zh-hans.gram"
for file in default.yaml key_bindings.yaml punctuation.yaml symbols.yaml; do
    cp "$schemas/$file" "$data/"
done
LC_ALL=C awk -F '\t' '$2 ~ /^[a-z]+$/ && $2 ~ /[aeiouv]/ {print $2}' "$data/cn_dicts/8105.dict.yaml" | LC_ALL=C sort -u >"$data/syllables.txt"
cp -R "$root/Engine/Licenses" "$app/Contents/Resources/."
cp "$root/Engine/"*.custom.yaml "$data/"
cp "$root/Engine/ai_pinyin_ice."{dict,schema}.yaml "$data/"
work=$(mktemp -d "$cache/deploy-XXXXXXXX")
trap 'rm -rf "$work"' EXIT
domains="$root/Engine/DomainLexicons"
python3 -B "$root/scripts/prepare-domain-lexicons.py" "$domains" --downloads >"$work/domain-downloads.tsv"
while IFS=$'\t' read -r digest url; do
    fetch "domain-$digest" "$url" "$digest"
done <"$work/domain-downloads.tsv"
python3 -B "$root/scripts/prepare-domain-lexicons.py" "$domains" "$cache" "$data/domain-lexicons.sqlite3"
cp -R "$domains" "$app/Contents/Resources/Licenses/"
# Use the exact deployed dictionaries at runtime; the first keystroke must not compile them.
RIME_PLUGINS_DIR="$frameworks/rime-plugins" DYLD_LIBRARY_PATH="$dist/lib" "$dist/bin/rime_deployer" --build "$work" "$data" "$data/build"
test -s "$data/build/ai_pinyin_ice.table.bin"
test -s "$data/build/ai_pinyin_ice.prism.bin"
test -s "$data/build/melt_eng.schema.yaml"
test -s "$data/build/melt_eng.table.bin"
test -s "$data/build/melt_eng.prism.bin"
test -s "$data/build/radical_pinyin.schema.yaml"
test -s "$data/build/radical_pinyin.table.bin"
test -s "$data/build/radical_pinyin.prism.bin"
# Index all compiled system words for auto-learning deduplication.
word_key=$(cd "$data" && shasum -a 256 ai_pinyin_ice.dict.yaml cn_dicts/*.dict.yaml \
    "$root/Engine/index-system-words.c" "$cache/librime.tar.bz2" | shasum -a 256 | cut -d' ' -f1)
word_index="$cache/system-words-$word_key.sqlite3"
if [[ ! -s "$word_index" ]]; then
    lookup="$work/lookup"
    mkdir -p "$lookup"
    DYLD_LIBRARY_PATH="$dist/lib" "$dist/bin/rime_table_decompiler" "$data/build/ai_pinyin_ice.table.bin" "$lookup/ai_pinyin_ice.tsv"
    xcrun clang -O2 -lsqlite3 "$root/Engine/index-system-words.c" -o "$lookup/index"
    "$lookup/index" "$lookup/words.sqlite3" "$lookup/ai_pinyin_ice.tsv"
    mv "$lookup/words.sqlite3" "$word_index"
fi
cp "$word_index" "$data/system-words.sqlite3"
# Shared tables and source schemas determine which user-compiled fuzzy prisms are reusable.
(cd "$data" && shasum -a 256 ai_pinyin_ice.*.yaml cn_dicts/*.dict.yaml build/ai_pinyin_ice.table.bin build/ai_pinyin_ice.prism.bin wanxiang-lts-zh-hans.gram) \
    | shasum -a 256 | cut -c1-20 >"$data/fuzzy-version-ice"
