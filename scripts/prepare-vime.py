"""Convert the pinned VimeML zh-v2 800M inference checkpoint for AIME's MLX runtime."""
from collections import defaultdict
from itertools import product
from pathlib import Path
import json
import math
import sys

import mlx.core as mx
import sentencepiece as spm
import torch


def convert(source, output):
    meta = json.loads((source / "manifest.json").read_text())
    ck = torch.load(source / "model.pt", map_location="cpu", weights_only=True, mmap=True)
    state = ck["model"]
    if (meta["release_name"] != "vimeml-zh-v2-800m" or ck["model_config"] != meta["model_config"]
            or not torch.equal(state["token_embedding.weight"], state["lm_head.weight"])):
        raise ValueError("unexpected VimeML architecture")
    weights = {}

    def add(name, *keys):
        arrays = [mx.array(state[key + ".weight"].numpy()).astype(mx.float16) for key in keys]
        matrix = mx.concatenate(arrays, axis=0) if len(arrays) > 1 else arrays[0]
        if matrix.ndim == 1:
            weights[name] = matrix
        else:
            packed = mx.quantize(matrix, group_size=64, bits=8)
            for part, tensor in zip(("data", "scales", "biases"), packed, strict=True):
                weights[name + "." + part] = tensor

    add("token", "token_embedding")
    add("norm", "final_norm")
    for i in range(ck["model_config"]["n_layers"]):
        def layer(name, *paths):
            add(f"{i}.{name}", *(f"blocks.{i}.{path}" for path in paths))
        layer("input", "attention_norm")
        layer("ffnorm", "ffn_norm")
        layer("query", "attention.query_norm")
        layer("key", "attention.key_norm")
        layer("qkv", "attention.query", "attention.key", "attention.value")
        layer("out", "attention.projection")
        layer("gate_up", "ffn.gate", "ffn.up")
        layer("down", "ffn.down")
        mx.eval(weights)
    mx.save_safetensors(str(output / "vime-800m-q8.safetensors"), weights)


def vocabulary(source, output):
    sp = spm.SentencePieceProcessor(model_file=str(source / "tokenizer.model"))
    tokens = [sp.id_to_piece(i) for i in range(sp.get_piece_size())]
    if (len(tokens) != 12288 or tokens[:8] != ["<pad>", "<unk>", "<s>", "</s>", "<CTX>", "<READ>", "<OUT>", "\n"]
            or not all(tokens[i + 8] == f"<0x{i:02X}>" for i in range(256))):
        raise ValueError("unexpected VimeML tokenizer")
    dump(output / "vime-vocab.json", dict(texts=tokens, scores=[sp.get_score(i) for i in range(len(tokens))]))

    # Preserve syllable boundaries separately so explicit apostrophes can constrain a multi-Han token.
    readings = defaultdict(set)
    with (source / "vime_pinyin.dict.yaml").open() as f:
        for line in f:
            fields = line.rstrip().split("\t")
            if len(fields) < 2 or len(fields[0]) != 1:
                continue
            char, code = fields[:2]
            if code.isascii() and code.isalpha() and code.islower():
                readings[char].update((code, code[0]))
                if code[:2] in ("zh", "ch", "sh"):
                    readings[char].add(code[:2])
    moves = defaultdict(set)
    for tid, piece in enumerate(tokens):
        if tid < 264 or not all(c in readings for c in piece):
            continue
        options = [readings[c] for c in piece]
        if math.prod(map(len, options)) > 4096:
            continue
        for parts in product(*options):
            moves["".join(parts)].add(tid)
    if not moves["ni"] or not moves["hao"] or len(readings) < 4000:
        raise ValueError("incomplete VimeML readings")
    dump(output / "vime-readings.json", dict(moves={k: sorted(v) for k, v in moves.items()},
                                              readings={k: sorted(v) for k, v in readings.items()}))


def dump(path, value):
    path.write_text(json.dumps(value, separators=(",", ":"), ensure_ascii=False, sort_keys=True, allow_nan=False))


if __name__ == "__main__":
    src, dest = map(Path, sys.argv[1:])
    vocabulary(src, dest)
    convert(src, dest)
