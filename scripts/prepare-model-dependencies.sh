#!/bin/bash
set -euo pipefail
venv=${1:?Usage: prepare-model-dependencies.sh path/to/venv}
if [[ ! -x "$venv/bin/python" ]]; then
    uv venv "$venv" --python 3.12
fi
# A previous installation may have stopped after creating the interpreter.
# Pinned: the converted models and the conversion cache key depend on these exact versions.
uv pip install --python "$venv/bin/python" \
    torch==2.15.0 coremltools==9.0 safetensors==0.8.0 numpy==2.5.5 tokenizers==0.23.3
