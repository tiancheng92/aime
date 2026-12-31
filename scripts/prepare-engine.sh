#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
app=${1:?Usage: prepare-engine.sh path/to/app}
source "$root/Engine/lexicon-sources.conf"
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
fetch librime.tar.bz2 https://github.com/rime/librime/releases/download/1.19.1/rime-1.19.1-macOS-universal.tar.bz2 d1db39b1898a43548d03342e9503c02d41430dfcbb05a160e36cf30a38edb472
fetch Squirrel.pkg https://github.com/rime/squirrel/releases/download/1.1.2/Squirrel-1.1.2.pkg 614746013212937623d5bbab9901e9c43d1ec937aa32307d6b6092a05e308287
fetch wanxiang-lts-zh-hans.gram "$wanxiang_gram_url" "$wanxiang_gram_sha256"
fetch "wanxiang-base-$wanxiang_version.zip" "$wanxiang_base_url" "$wanxiang_base_sha256"
ice_file() {
    local relative=$1 digest=$2 filename=${1##*/}
    fetch "ice-$ice_revision-$filename" "$ice_url/$relative" "$digest"
    cp "$cache/ice-$ice_revision-$filename" "$data/$relative"
}
ice_file opencc/emoji.txt "$ice_emoji_sha256"
ice_file melt_eng.schema.yaml "$ice_melt_eng_schema_sha256"
ice_file melt_eng.dict.yaml "$ice_melt_eng_dict_sha256"
ice_file en_dicts/en_ext.dict.yaml "$ice_en_ext_dict_sha256"
ice_file en_dicts/en.dict.yaml "$ice_en_dict_sha256"
ice_file radical_pinyin.schema.yaml "$ice_radical_pinyin_schema_sha256"
ice_file radical_pinyin.dict.yaml "$ice_radical_pinyin_dict_sha256"
if [[ ! -d "$cache/lib-1.19.1" ]]; then
    work=$(mktemp -d "$cache/lib-XXXXXXXX")
    tar xjf "$cache/librime.tar.bz2" -C "$work"
    mv "$work" "$cache/lib-1.19.1"
fi
if [[ ! -d "$cache/squirrel-1.1.2" ]]; then
    work=$(mktemp -d "$cache/pkg-XXXXXXXX")
    pkgutil --expand-full "$cache/Squirrel.pkg" "$work/expanded"
    mv "$work/expanded" "$cache/squirrel-1.1.2"
    rmdir "$work"
fi
dist="$cache/lib-1.19.1/dist"
squirrel="$cache/squirrel-1.1.2/Payload/Squirrel.app/Contents"
schemas="$squirrel/SharedSupport"
cp "$dist/lib/librime.1.19.1.dylib" "$frameworks/librime.1.dylib"
ln -sf librime.1.dylib "$frameworks/librime.dylib"
cp "$dist/lib/rime-plugins/librime-octagram.dylib" "$frameworks/rime-plugins/librime-octagram.dylib"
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
python3 -B "$root/scripts/prepare-typo-words.py" "$data/cn_dicts/jichu.dict.yaml" "$data/typo-words.tsv"
python3 -B "$root/scripts/prepare-prediction-words.py" "$data/cn_dicts/jichu.dict.yaml" "$data/prediction-words.sqlite3"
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
# Hash the inputs to the prism, not its embedded build timestamp. Unchanged
# dictionaries retain their IDs while edits to inherited Rime presets invalidate them.
(cd "$data" && shasum -a 256 ai_pinyin_wanxiang.*.yaml ai_shuangpin_*.schema.yaml shuangpin-*.algebra \
    cn_dicts/*.dict.yaml build/ai_pinyin_wanxiang.table.bin wanxiang-lts-zh-hans.gram \
    default.yaml default.custom.yaml key_bindings.yaml punctuation.yaml symbols.yaml ../../Frameworks/librime.1.dylib) \
    | shasum -a 256 | cut -c1-20 >"$data/fuzzy-version-wanxiang"
# VimeML zh-v2 800M. Conversion tools stay on the build machine.
vime="$cache/vime-zh-v2"
mkdir -p "$vime"
vime_base=https://huggingface.co/Voltline/vimeml-zh-v2/resolve/4f2432b38d686d1079ea9cadb0f2d6be539dd995
vime_file() {
    fetch "vime-zh-v2/${1##*/}" "$vime_base/$1" "$2"
}
vime_file 800m/inference/model.pt a2ccb627ce4a07ea91b3068ad344b63791642cac3cede2284dd5ef4481e98588
vime_file 800m/inference/tokenizer.model 68bd37c45bcb018b32b2eef5b241561ab5b6dc1b77c1c3aadcc1b41c4bf47e5a
vime_file 800m/inference/manifest.json cde3a534969c6a8cf43f7d12bc984cd6ae78fc17aed3fb90fa257e582484d6cd
vime_file readings/vime_pinyin.dict.yaml 3a1654cd5ce20ecacd88046186c34ad87e748a494f7078f23c1ad15492eb0c8a
vime_file LICENSE 230184f60bae2feaf244f10a8bac053c8ff33a183bcc365b4d8b876d2b7f4809
vime_file LICENSE-EXCEPTION 6e488424f0b9cba0a5783478b15dd649e258df3bba140d71bd4a9c442c861c29
vime_file NOTICE.md 5bd78723f631e0bbf55820a6d9822e8097a31bc2b41fbfdb862c19861954b539

poetry=https://raw.githubusercontent.com/chinese-poetry/chinese-poetry/b8594f81a89752241442f2ce267d6f66f96704ee
fetch vime-zh-v2/tang.json "$poetry/%E5%85%A8%E5%94%90%E8%AF%97/%E5%94%90%E8%AF%97%E4%B8%89%E7%99%BE%E9%A6%96.json" d77a145f7470da2ed2f79515944563c062ffc43fceda07f195a36ead66b7e5c7
fetch vime-zh-v2/song.json "$poetry/%E5%AE%8B%E8%AF%8D/%E5%AE%8B%E8%AF%8D%E4%B8%89%E7%99%BE%E9%A6%96.json" ca5d74f7fdb9d5a6acc22a7c8b4395228cad4bb8be53df44c19ba83ab6983b20
fetch vime-zh-v2/poetry-license "$poetry/LICENSE" c195319aeaa3ffcbe16aa5d26eec19eae5a42f84337dd2b3dc3c9d5ccbbd6507
unzip -p "$cache/wanxiang-base-$wanxiang_version.zip" '*/predict.userdb.txt' > "$work/predict.txt"
cedict=$(awk -F '\t' '$3 ~ /^cedict:/ {print $5; exit}' "$domains/cedict.tsv")
xcrun swift "$root/scripts/prepare-quotations.swift" "$vime" "$work/predict.txt" "$cache/domain-$cedict" "$data/vime-quotes.json"

venv="$root/.build/ml-venv"
bash "$root/scripts/prepare-model-dependencies.sh" "$venv"
site=$("$venv/bin/python" -c 'import sysconfig; print(sysconfig.get_path("purelib"))')
key=$(shasum -a 256 "$root/scripts/"{prepare-vime.py,prepare-model-dependencies.sh,prepare-engine.sh} | shasum -a 256 | cut -d' ' -f1)
packed="$vime/$key"
if ! (cd "$packed" && shasum -a 256 -c --status checksums) 2>/dev/null; then
    mkdir "$work/converted"
    "$venv/bin/python" -B "$root/scripts/prepare-vime.py" "$vime" "$work/converted"
    (cd "$work/converted" && shasum -a 256 vime-* > checksums)
    rm -rf "$packed"
    mv "$work/converted" "$packed"
fi
for asset in "$packed"/vime-*; do cp -c "$asset" "$data/" 2>/dev/null || cp "$asset" "$data/"; done
cp "$site/mlx/lib/"{libmlx.dylib,libjaccl.dylib} "$frameworks/"
# MLX looks beside its dylib. Keep the shader data in Resources for nested code signing.
cp "$site/mlx/lib/mlx.metallib" "$app/Contents/Resources/"
ln -s ../Resources/mlx.metallib "$frameworks/mlx.metallib"
xcrun clang++ -std=c++20 -O3 -target arm64-apple-macos27.0 -dynamiclib \
    -isystem "$site/mlx/include" -L "$frameworks" -lmlx -Wl,-rpath,@loader_path \
    -install_name @rpath/libvime.dylib "$root/Engine/CVime/vime.cpp" -o "$frameworks/libvime.dylib"
licenses="$app/Contents/Resources/Licenses"
cp "$site"/mlx-*.dist-info/licenses/LICENSE "$licenses/MLX.txt"
cp "$vime/poetry-license" "$licenses/Chinese-Poetry.txt"
cat "$vime/NOTICE.md" "$vime/LICENSE-EXCEPTION" "$vime/LICENSE" > "$licenses/VimeML.txt"
