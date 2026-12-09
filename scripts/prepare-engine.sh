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
fetch wanxiang-lts-zh-hans.gram https://github.com/amzxyz/rime-wanxiang-data/releases/download/LTS/wanxiang-lts-zh-hans.gram 9dee9f9135e46dd953cfd4d233d566d839f2447738503d6047211b2313ef8bf6
wanxiang_version=v18.2.4
fetch "wanxiang-base-$wanxiang_version.zip" "https://github.com/amzxyz/rime-wanxiang/releases/download/$wanxiang_version/rime-wanxiang-base.zip" a62c2c580d343c679a0871c841fe7febae2caa612cdebe8efb553afe0dd0058d
ice_revision=fbcc4a40e88062ec5924df7b302dc4c0e9f45359
ice_file() {
    local relative=$1 digest=$2 filename=${1##*/}
    fetch "ice-$ice_revision-$filename" "https://raw.githubusercontent.com/iDvel/rime-ice/$ice_revision/$relative" "$digest"
    cp "$cache/ice-$ice_revision-$filename" "$data/$relative"
}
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
readings_key=$(shasum -a 256 "$cache/wanxiang-base-$wanxiang_version.zip" "$root/scripts/prepare-wanxiang-dicts.py" | shasum -a 256 | cut -d' ' -f1)
readings_db="$cache/pinyin-readings-$readings_key.sqlite3"
if [[ -s "$readings_db" ]]; then
    python3 -B "$root/scripts/prepare-wanxiang-dicts.py" "$cache/wanxiang-base-$wanxiang_version.zip" "$data/cn_dicts" "$data/syllables.txt"
else
    # BSD mktemp only randomizes trailing X's; a fixed name would block every build after one failure.
    readings_tmp=$(mktemp "$cache/pinyin-readings.XXXXXXXX")
    if ! python3 -B "$root/scripts/prepare-wanxiang-dicts.py" "$cache/wanxiang-base-$wanxiang_version.zip" "$data/cn_dicts" "$data/syllables.txt" "$readings_tmp"; then
        rm -f "$readings_tmp"
        exit 1
    fi
    mv "$readings_tmp" "$readings_db"
fi
cp "$readings_db" "$data/pinyin-readings.sqlite3"
# Shuangpin layouts reuse Wanxiang's own spelling algebra over the same dictionary and user dictionary.
python3 -B "$root/scripts/prepare-shuangpin.py" "$cache/wanxiang-base-$wanxiang_version.zip" "$data/syllables.txt" "$data"
cp -R "$root/Engine/Licenses" "$app/Contents/Resources/."
cp "$root/Engine/"*.custom.yaml "$data/"
cp "$root/Engine/ai_pinyin_wanxiang."{dict,schema}.yaml "$data/"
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
test -s "$data/build/ai_pinyin_wanxiang.table.bin"
test -s "$data/build/ai_pinyin_wanxiang.prism.bin"
test -s "$data/build/melt_eng.schema.yaml"
test -s "$data/build/melt_eng.table.bin"
test -s "$data/build/melt_eng.prism.bin"
test -s "$data/build/radical_pinyin.schema.yaml"
test -s "$data/build/radical_pinyin.table.bin"
test -s "$data/build/radical_pinyin.prism.bin"
for layout in flypy mspy sogou; do
    test -s "$data/build/ai_shuangpin_$layout.schema.yaml"
    test -s "$data/build/ai_shuangpin_$layout.prism.bin"
done
# Index all compiled system words for auto-learning deduplication.
word_key=$(cd "$data" && shasum -a 256 ai_pinyin_wanxiang.dict.yaml cn_dicts/*.dict.yaml \
    "$root/Engine/index-system-words.c" "$cache/librime.tar.bz2" | shasum -a 256 | cut -d' ' -f1)
word_index="$cache/system-words-$word_key.sqlite3"
if [[ ! -s "$word_index" ]]; then
    lookup="$work/lookup"
    mkdir -p "$lookup"
    DYLD_LIBRARY_PATH="$dist/lib" "$dist/bin/rime_table_decompiler" "$data/build/ai_pinyin_wanxiang.table.bin" "$lookup/ai_pinyin_wanxiang.tsv"
    xcrun clang -O2 -lsqlite3 "$root/Engine/index-system-words.c" -o "$lookup/index"
    "$lookup/index" "$lookup/words.sqlite3" "$lookup/ai_pinyin_wanxiang.tsv"
    mv "$lookup/words.sqlite3" "$word_index"
fi
cp "$word_index" "$data/system-words.sqlite3"
# Shared tables and source schemas determine which user-compiled fuzzy prisms are reusable.
(cd "$data" && shasum -a 256 ai_pinyin_wanxiang.*.yaml ai_shuangpin_*.schema.yaml shuangpin-*.algebra cn_dicts/*.dict.yaml build/ai_pinyin_wanxiang.table.bin build/ai_pinyin_wanxiang.prism.bin wanxiang-lts-zh-hans.gram) \
    | shasum -a 256 | cut -c1-20 >"$data/fuzzy-version-wanxiang"
# Bundle Zhiyi zhen-feather-1127 word-choice CoreML reranker (Apache-2.0, runs on Apple Silicon ANE/GPU).
zhiyi_commit=bdc47101727eb486fec256b5d9b95a1be4134c32
zhiyi_src="$cache/zhiyi-feather"
mkdir -p "$zhiyi_src"
zhiyi_file() {
    local name=$1 digest=$2
    fetch "zhiyi-feather/$name" "https://huggingface.co/zhiyi-ime/zhiyi-zhen-feather-E28M/resolve/$zhiyi_commit/$name" "$digest"
}
zhiyi_file model.safetensors 76a4da57d7328d77fb089c0b352e6587465492ec93748a2ba1f33c3256378f72
zhiyi_file config.json d0c8e99479aa8524545fc0a66ea29ed91885304b064e3a93e0d18278134f83f7
zhiyi_file tokenizer.json c15b29233af2d53707b61d999037bef16433b48a652651521f038220eb4cf814
zhiyi_file unified_vocab.json 815f236a184359a1170cc962d186c4775d803f1390124916db8811de3e949af2
zhiyi_file test_vectors.safetensors 716f69923eb451c1a885a69ca416f372b4e0cee727edab26b52c69c22542930b
zhiyi_key=$(shasum -a 256 "$zhiyi_src/model.safetensors" "$zhiyi_src/tokenizer.json" "$zhiyi_src/unified_vocab.json" \
    "$root/scripts/convert-zhiyi-coreml.py" | shasum -a 256 | cut -d' ' -f1)
zhiyi_out="$cache/zhiyi-coreml-$zhiyi_key"
if [[ ! -d "$zhiyi_out/ZhiyiReranker.mlmodelc" || ! -s "$zhiyi_out/zhiyi_ngram.bin" || ! -s "$zhiyi_out/zhiyi_vocab.json" ]]; then
    ml_python="$root/.build/ml-venv/bin/python"
    if [[ ! -x "$ml_python" ]]; then
        uv venv "$root/.build/ml-venv" --python 3.12
        uv pip install --python "$ml_python" torch coremltools safetensors numpy tokenizers
    fi
    zhiyi_tmp=$(mktemp -d "$cache/zhiyi-build-XXXXXXXX")
    "$ml_python" "$root/scripts/convert-zhiyi-coreml.py" "$zhiyi_src" "$zhiyi_tmp"
    rm -rf "$zhiyi_tmp/ZhiyiReranker.mlpackage" "$zhiyi_out"
    mv "$zhiyi_tmp" "$zhiyi_out"
fi
cp -R "$zhiyi_out/ZhiyiReranker.mlmodelc" "$data/ZhiyiReranker.mlmodelc"
cp -c "$zhiyi_out/zhiyi_ngram.bin" "$data/zhiyi_ngram.bin" 2>/dev/null || cp "$zhiyi_out/zhiyi_ngram.bin" "$data/zhiyi_ngram.bin"
cp "$zhiyi_out/zhiyi_vocab.json" "$data/zhiyi_vocab.json"
