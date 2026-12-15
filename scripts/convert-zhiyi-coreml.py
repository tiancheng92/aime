"""Convert Zhiyi zhen-feather-1212 word choice and sentence / next-word decoder into CoreML + compact runtime tables."""

from pathlib import Path
import json
import os
import struct
import subprocess
import sys
import time

import coremltools as ct
import coremltools.optimize.coreml as cto
import numpy as np
from safetensors import safe_open
import torch
import torch.nn as nn
import torch.nn.functional as F

NGRAM_ROWS = 1_000_003
NGRAM_NONE = -7
MAX_SEQ_LEN = 256
MAX_MARKERS = 12
SEQ_BUCKETS = (64, 128, 192, 256)
FULL_ATTN_LAYERS = {0, 2, 4, 7}
SLIDING_WINDOW = 64
ROPE_THETA = 160_000.0
MASK_FILL = -1e4


def unpack_q4_0(raw: np.ndarray, rows: int, cols: int) -> np.ndarray:
    """Unpack ggml Q4_0 blocks (18 bytes per 32 weights: f16 scale + 16 packed nibbles)."""
    blocks = cols // 32
    raw = raw.reshape(rows, blocks, 18)
    scales = raw[:, :, :2].copy().view(np.float16).astype(np.float32)  # (rows, blocks, 1)
    q = raw[:, :, 2:]  # (rows, blocks, 16)
    lo = (q & 0x0F).astype(np.float32) - 8.0
    hi = (q >> 4).astype(np.float32) - 8.0
    out = np.concatenate([lo, hi], axis=2) * scales
    return out.reshape(rows, cols)


def hash_ngram(salt: int, keys: tuple[int, ...]) -> int:
    """Exact int64 wrapping-multiply / arithmetic-shift hash from Zhiyi config.json."""
    mask64 = (1 << 64) - 1
    sign64 = 1 << 63

    def to_i64(v: int) -> int:
        v &= mask64
        return v - (1 << 64) if (v & sign64) else v

    x = to_i64(salt * 0x9E3779B1 + 12345)
    for t in keys:
        x = to_i64((x ^ to_i64(t + 1)) * 0x100000001B3)
        x = to_i64(x ^ (x >> 29))  # Python >> on signed int is arithmetic shift
    return ((x % NGRAM_ROWS) + NGRAM_ROWS) % NGRAM_ROWS


def lookup_pq16(codes: np.ndarray, codebooks: np.ndarray, row: int) -> np.ndarray:
    idx = codes[row]  # (16,)
    return codebooks[np.arange(16), idx].reshape(64)


def compute_ngram_features(
    input_ids: list[int],
    marker_pos: list[int],
    idmap: np.ndarray,
    codes: np.ndarray,
    codebooks: np.ndarray,
    seq_len: int,
) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Compute token n-grams, candidate markers and both attention masks."""
    real_len = len(input_ids)
    tok_ng = np.zeros((1, seq_len, 128), dtype=np.float32)
    cand_mask = np.zeros((1, seq_len), dtype=np.float32)

    # First <eos> (1) ends the leading context block: positions 0..n-1.
    first_eos = input_ids.index(1)
    n = first_eos + 1
    o = [int(idmap[tid]) for tid in input_ids]
    c1 = o[n - 2] if n >= 2 else NGRAM_NONE
    c2 = o[n - 3] if n >= 3 else NGRAM_NONE

    # 1. Context token keys: 1 <= p < n - 1
    for p in range(1, n - 1):
        prev1 = o[p - 1]
        prev2 = o[p - 2] if p >= 2 else NGRAM_NONE
        r2 = hash_ngram(1, (prev1, o[p]))
        r3 = hash_ngram(2, (prev2, prev1, o[p]))
        tok_ng[0, p, :64] = lookup_pq16(codes, codebooks, r2)
        tok_ng[0, p, 64:] = lookup_pq16(codes, codebooks, r3)

    # 2. Candidate token keys: from first marker up to (not including) final <eos>
    if marker_pos:
        marker_set = set(marker_pos)
        for m in marker_pos:
            if 0 <= m < real_len:
                cand_mask[0, m] = 1.0
        cur_start = marker_pos[0]
        for p in range(marker_pos[0], real_len - 1):
            if p in marker_set:
                cur_start = p
            off = p - cur_start
            if off == 0:
                prev1, prev2 = c1, c2
            elif off == 1:
                prev1, prev2 = o[p - 1], c1
            else:
                prev1, prev2 = o[p - 1], o[p - 2]
            r2 = hash_ngram(1, (prev1, o[p]))
            r3 = hash_ngram(2, (prev2, prev1, o[p]))
            tok_ng[0, p, :64] = lookup_pq16(codes, codebooks, r2)
            tok_ng[0, p, 64:] = lookup_pq16(codes, codebooks, r3)

    # 3. Attention masks: prefix mask + padding (+ sliding window)
    full_mask = np.full((1, 1, seq_len, seq_len), MASK_FILL, dtype=np.float32)
    sliding_mask = np.full((1, 1, seq_len, seq_len), MASK_FILL, dtype=np.float32)
    for i in range(real_len):
        key_limit = n if i < n else real_len
        full_mask[0, 0, i, :key_limit] = 0.0
        lo = max(0, i - SLIDING_WINDOW)
        hi = min(key_limit, i + SLIDING_WINDOW + 1)
        sliding_mask[0, 0, i, lo:hi] = 0.0
    # Padded queries attend to position 0 so softmax never produces NaN.
    for i in range(real_len, seq_len):
        full_mask[0, 0, i, 0] = 0.0
        sliding_mask[0, 0, i, 0] = 0.0

    return tok_ng, cand_mask, full_mask, sliding_mask


class NoBiasLayerNorm(nn.Module):
    def __init__(self, dim: int, eps: float = 1e-5):
        super().__init__()
        self.weight = nn.Parameter(torch.ones(dim))
        self.eps = eps

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        mean = x.mean(dim=-1, keepdim=True)
        var = ((x - mean) ** 2).mean(dim=-1, keepdim=True)
        return (x - mean) * torch.rsqrt(var + self.eps) * self.weight


class ModernBertBlock(nn.Module):
    def __init__(self, layer_idx: int):
        super().__init__()
        self.layer_idx = layer_idx
        self.attn_norm = None if layer_idx == 0 else NoBiasLayerNorm(256)
        self.wqkv = nn.Linear(256, 768, bias=False)
        self.wo = nn.Linear(256, 256, bias=False)
        self.mlp_norm = NoBiasLayerNorm(256)
        self.wi = nn.Linear(256, 1024, bias=False)
        self.mlp_wo = nn.Linear(512, 256, bias=False)

    def forward(
        self,
        x: torch.Tensor,
        cos: torch.Tensor,
        sin: torch.Tensor,
        attn_mask: torch.Tensor,
    ) -> torch.Tensor:
        h = x if self.attn_norm is None else self.attn_norm(x)
        seq_len = h.shape[1]
        qkv = self.wqkv(h).reshape(1, seq_len, 3, 4, 64)
        q = qkv[:, :, 0].transpose(1, 2)  # (1, 4, L, 64)
        k = qkv[:, :, 1].transpose(1, 2)
        v = qkv[:, :, 2].transpose(1, 2)

        q1, q2 = q[..., :32], q[..., 32:]
        q = q * cos + torch.cat([-q2, q1], dim=-1) * sin
        k1, k2 = k[..., :32], k[..., 32:]
        k = k * cos + torch.cat([-k2, k1], dim=-1) * sin

        scores = torch.matmul(q, k.transpose(-2, -1)) * (1.0 / 8.0) + attn_mask
        probs = torch.softmax(scores, dim=-1)
        out = torch.matmul(probs, v).transpose(1, 2).reshape(1, seq_len, 256)
        x = x + self.wo(out)

        m = self.wi(self.mlp_norm(x))
        a, g = m[..., :512], m[..., 512:]
        x = x + self.mlp_wo(F.gelu(a, approximate="none") * g)
        return x


class HeadBlock(nn.Module):
    """PyTorch nn.TransformerEncoderLayer (norm_first=True, 4 heads, FFN 1024, ReLU)."""

    def __init__(self):
        super().__init__()
        self.norm1 = nn.LayerNorm(256, eps=1e-5)
        self.in_proj = nn.Linear(256, 768, bias=True)
        self.out_proj = nn.Linear(256, 256, bias=True)
        self.norm2 = nn.LayerNorm(256, eps=1e-5)
        self.linear1 = nn.Linear(256, 1024, bias=True)
        self.linear2 = nn.Linear(1024, 256, bias=True)

    def forward(self, x: torch.Tensor, attn_mask: torch.Tensor) -> torch.Tensor:
        seq_len = x.shape[1]
        h = self.norm1(x)
        qkv = self.in_proj(h)
        q = qkv[..., :256].reshape(1, seq_len, 4, 64).transpose(1, 2)
        k = qkv[..., 256:512].reshape(1, seq_len, 4, 64).transpose(1, 2)
        v = qkv[..., 512:].reshape(1, seq_len, 4, 64).transpose(1, 2)
        scores = torch.matmul(q, k.transpose(-2, -1)) * (1.0 / 8.0) + attn_mask
        probs = torch.softmax(scores, dim=-1)
        attn = torch.matmul(probs, v).transpose(1, 2).reshape(1, seq_len, 256)
        x = x + self.out_proj(attn)
        x = x + self.linear2(F.relu(self.linear1(self.norm2(x))))
        return x


class ZhiyiWordChoice(nn.Module):
    def __init__(self, weights_path: Path):
        super().__init__()
        with safe_open(str(weights_path), framework="numpy") as f:
            tok_w = unpack_q4_0(f.get_tensor("encoder.embeddings.tok_embeddings.weight"), 32000, 256)
            unit_w = unpack_q4_0(f.get_tensor("unit_emb.weight"), 3833, 256)
            tone0 = f.get_tensor("tone_emb.weight")[0].astype(np.float32)
            cand_emb = f.get_tensor("cand_emb").astype(np.float32)
            type0 = f.get_tensor("type_emb.weight")[0].astype(np.float32)

            self.tok_emb = nn.Embedding.from_pretrained(torch.from_numpy(tok_w), freeze=True)
            # Fold tone_emb[0] into unit_emb (Simplified Chinese always has tone_id == 0).
            self.unit_emb = nn.Embedding.from_pretrained(torch.from_numpy(unit_w + tone0[None, :]), freeze=True)
            self.register_buffer("cand_emb", torch.from_numpy(cand_emb).reshape(1, 1, 256))
            self.register_buffer("type0", torch.from_numpy(type0).reshape(1, 1, 256))

            self.ng_proj = nn.Linear(128, 256, bias=True)
            self.ng_proj.weight.data.copy_(torch.from_numpy(f.get_tensor("ng_proj.weight").astype(np.float32)))
            self.ng_proj.bias.data.copy_(torch.from_numpy(f.get_tensor("ng_proj.bias").astype(np.float32)))

            self.emb_norm = NoBiasLayerNorm(256)
            self.emb_norm.weight.data.copy_(torch.from_numpy(f.get_tensor("encoder.embeddings.norm.weight").astype(np.float32)))

            self.layers = nn.ModuleList()
            for i in range(8):
                blk = ModernBertBlock(i)
                p = f"encoder.layers.{i}"
                if i > 0:
                    blk.attn_norm.weight.data.copy_(torch.from_numpy(f.get_tensor(f"{p}.attn_norm.weight").astype(np.float32)))
                blk.wqkv.weight.data.copy_(torch.from_numpy(f.get_tensor(f"{p}.attn.Wqkv.weight").astype(np.float32)))
                blk.wo.weight.data.copy_(torch.from_numpy(f.get_tensor(f"{p}.attn.Wo.weight").astype(np.float32)))
                blk.mlp_norm.weight.data.copy_(torch.from_numpy(f.get_tensor(f"{p}.mlp_norm.weight").astype(np.float32)))
                blk.wi.weight.data.copy_(torch.from_numpy(f.get_tensor(f"{p}.mlp.Wi.weight").astype(np.float32)))
                blk.mlp_wo.weight.data.copy_(torch.from_numpy(f.get_tensor(f"{p}.mlp.Wo.weight").astype(np.float32)))
                self.layers.append(blk)

            self.final_norm = NoBiasLayerNorm(256)
            self.final_norm.weight.data.copy_(torch.from_numpy(f.get_tensor("encoder.final_norm.weight").astype(np.float32)))

            self.head = HeadBlock()
            self.head.norm1.weight.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.norm1.weight").astype(np.float32)))
            self.head.norm1.bias.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.norm1.bias").astype(np.float32)))
            self.head.in_proj.weight.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.self_attn.in_proj_weight").astype(np.float32)))
            self.head.in_proj.bias.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.self_attn.in_proj_bias").astype(np.float32)))
            self.head.out_proj.weight.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.self_attn.out_proj.weight").astype(np.float32)))
            self.head.out_proj.bias.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.self_attn.out_proj.bias").astype(np.float32)))
            self.head.norm2.weight.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.norm2.weight").astype(np.float32)))
            self.head.norm2.bias.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.norm2.bias").astype(np.float32)))
            self.head.linear1.weight.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.linear1.weight").astype(np.float32)))
            self.head.linear1.bias.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.linear1.bias").astype(np.float32)))
            self.head.linear2.weight.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.linear2.weight").astype(np.float32)))
            self.head.linear2.bias.data.copy_(torch.from_numpy(f.get_tensor("head.layers.0.linear2.bias").astype(np.float32)))

            self.scorer0 = nn.LayerNorm(256, eps=1e-5)
            self.scorer0.weight.data.copy_(torch.from_numpy(f.get_tensor("scorer.0.weight").astype(np.float32)))
            self.scorer0.bias.data.copy_(torch.from_numpy(f.get_tensor("scorer.0.bias").astype(np.float32)))
            self.scorer1 = nn.Linear(256, 256, bias=True)
            self.scorer1.weight.data.copy_(torch.from_numpy(f.get_tensor("scorer.1.weight").astype(np.float32)))
            self.scorer1.bias.data.copy_(torch.from_numpy(f.get_tensor("scorer.1.bias").astype(np.float32)))
            self.scorer3 = nn.Linear(256, 1, bias=True)
            self.scorer3.weight.data.copy_(torch.from_numpy(f.get_tensor("scorer.3.weight").astype(np.float32)))
            self.scorer3.bias.data.copy_(torch.from_numpy(f.get_tensor("scorer.3.bias").astype(np.float32)))

        # Precompute RoPE cos/sin tables up to MAX_SEQ_LEN.
        inv_freq = 1.0 / (ROPE_THETA ** (torch.arange(0, 64, 2, dtype=torch.float32) / 64.0))
        pos = torch.arange(MAX_SEQ_LEN, dtype=torch.float32)
        freqs = torch.outer(pos, inv_freq)
        emb = torch.cat([freqs, freqs], dim=-1)  # (MAX_SEQ_LEN, 64)
        self.register_buffer("rope_cos", emb.cos().reshape(1, 1, MAX_SEQ_LEN, 64))
        self.register_buffer("rope_sin", emb.sin().reshape(1, 1, MAX_SEQ_LEN, 64))

    def forward(
        self,
        input_ids: torch.Tensor,     # (1, L) int32
        unit_ids: torch.Tensor,      # (1, L) int32
        cand_mask: torch.Tensor,     # (1, L) float32
        tok_ng: torch.Tensor,        # (1, L, 128) float32
        full_mask: torch.Tensor,     # (1, 1, L, L) float32
        sliding_mask: torch.Tensor,  # (1, 1, L, L) float32
        marker_pos: torch.Tensor,    # (1, M) int32
    ) -> torch.Tensor:
        seq_len = input_ids.shape[1]
        x = self.tok_emb(input_ids) + self.unit_emb(unit_ids)
        x = x + cand_mask.unsqueeze(-1) * self.cand_emb
        # The upstream reference projects the whole sequence, including zero rows (bias only).
        x = x + self.ng_proj(tok_ng)
        x = self.emb_norm(x)

        cos = self.rope_cos[:, :, :seq_len, :]
        sin = self.rope_sin[:, :, :seq_len, :]
        for i, blk in enumerate(self.layers):
            mask = full_mask if i in FULL_ATTN_LAYERS else sliding_mask
            x = blk(x, cos, sin, mask)

        x = self.final_norm(x)
        h0 = self.head(x + self.type0, full_mask)  # (1, L, 256)
        idx = marker_pos.reshape(-1)  # (M,)
        gathered = h0[0, idx, :]  # (M, 256)
        logits = self.scorer3(F.gelu(self.scorer1(self.scorer0(gathered)), approximate="none"))
        return logits.reshape(1, -1), x



# The encoder is already in ZhiyiReranker. Project its hidden states once per request;
# only the single-token graph runs inside beam search (one row per active hypothesis).
BEAM = 8
PAST = 20


def decoder_weights(src_dir: Path) -> dict[str, torch.Tensor]:
    q4 = json.loads((src_dir / "config.json").read_text())["q4_0"]
    with safe_open(str(src_dir / "model.safetensors"), framework="numpy") as f:
        weights = {}
        for key in f.keys():
            if key.startswith("next.") or key == "type_emb.weight":
                raw = f.get_tensor(key)
                data = unpack_q4_0(raw, *q4[key]) if key in q4 else raw.astype(np.float32)
                if not np.isfinite(data).all():
                    raise ValueError(f"Non-finite weights: {key}")
                weights[key.removeprefix("next.")] = torch.from_numpy(data)
    return weights


def layer(module, weights, prefix):
    module.load_state_dict({k: weights[f"{prefix}.{k}"] for k in module.state_dict()})
    return module


class ZhiyiMemory(nn.Module):
    def __init__(self, w):
        super().__init__()
        self.register_buffer("type0", w["type_emb.weight"][0])
        self.mem_in = layer(nn.Sequential(nn.Linear(256, 384), nn.LayerNorm(384)), w, "mem_in")
        self.mem_proj = layer(nn.Linear(64, 384), w, "mem_proj")
        self.mem_norm = layer(nn.LayerNorm(384), w, "mem_norm")
        self.register_buffer("mem_type", w["mem_type"])
        self.slot_in = layer(nn.Linear(256, 384), w, "slot_in")
        self.cross = nn.Linear(384, 4 * 2 * 384)
        for name in ("weight", "bias"):
            values = [w[f"layers.{i}.multihead_attn.in_proj_{name}"][384:] for i in range(4)]
            getattr(self.cross, name).data.copy_(torch.cat(values))

    def forward(self, hidden, extra):
        mem = self.mem_in(hidden + self.type0)
        rows = self.mem_norm(self.mem_proj(extra) + self.mem_type)
        memory = torch.cat([mem, rows], dim=1)
        cross = self.cross(memory).reshape(-1, 4, 2, 6, 64).permute(1, 2, 3, 0, 4)
        return cross, self.slot_in(hidden)


class ZhiyiStep(nn.Module):
    def __init__(self, w, token_embedding, rows):
        super().__init__()
        # Mode indices are shared with ZhiyiDecoder.swift. Mark prediction uses
        # the unrestricted next-unit start, not the multi-character word start.
        starts = [w["start"], w["start_word"], w["start_comp"]] + [w["start"]] * 3
        self.register_buffer("starts", torch.stack(starts))
        self.register_buffer("pos", w["pos.weight"])
        self.register_buffer("bias", w["bias"])
        # Language-model rescoring uses every row; word and compose modes have distinct vocabularies.
        mask = torch.zeros(len(starts), 32000)
        mask[1:] = MASK_FILL
        mask[1, rows["zh"]] = 0
        mask[2, rows["han"]] = 0
        # Chinese normalizes over marks at every step. English does so only
        # at step 0. The beam restricts marks to standalone units afterwards.
        mask[3, rows["zh"] + rows["marks_zh"]] = 0
        mask[4, rows["en_start"] + rows["marks_en"]] = 0
        mask[5, rows["en_cont"] + [rows["end"]]] = 0
        mask[5, rows["marks_en"]] = MASK_FILL
        self.register_buffer("mask", mask)
        self.tok_in = layer(nn.Linear(256, 384), w, "tok_in")
        self.emb = token_embedding
        self.blocks = nn.ModuleList([
            layer(nn.TransformerDecoderLayer(384, 6, 1536, norm_first=True, batch_first=True), w, f"layers.{i}")
            for i in range(4)
        ])
        self.out = layer(nn.Sequential(nn.LayerNorm(384), nn.Linear(384, 256)), w, "out")

    def forward(self, prev, position, mode, first, slots, past, past_mask, cross, cross_mask):
        x = self.tok_in(self.emb(prev)) * (1.0 - first) + self.starts[mode] * first
        x = x + self.pos[position] + slots
        present = []
        for i, block in enumerate(self.blocks):
            attn = block.self_attn
            qkv = F.linear(block.norm1(x), attn.in_proj_weight, attn.in_proj_bias)
            q, k, v = qkv[:, :384], qkv[:, 384:768], qkv[:, 768:]
            present.append(torch.stack([k, v]))
            q = q.reshape(BEAM, 6, 1, 64)
            k = torch.cat([past[i, 0], k.unsqueeze(1)], 1).reshape(BEAM, PAST + 1, 6, 64)
            v = torch.cat([past[i, 1], v.unsqueeze(1)], 1).reshape(BEAM, PAST + 1, 6, 64)
            a = torch.matmul(q, k.permute(0, 2, 3, 1)) * 0.125 + past_mask
            h = torch.matmul(a.softmax(-1), v.transpose(1, 2)).reshape(BEAM, 384)
            x = x + attn.out_proj(h)

            attn = block.multihead_attn
            q = F.linear(block.norm2(x), attn.in_proj_weight[:384], attn.in_proj_bias[:384])
            q = q.reshape(BEAM, 6, 64).transpose(0, 1)
            a = torch.matmul(q, cross[i, 0].transpose(-1, -2)) * 0.125 + cross_mask
            h = torch.matmul(a.softmax(-1), cross[i, 1]).transpose(0, 1).reshape(BEAM, 384)
            x = x + attn.out_proj(h)
            x = x + block.linear2(F.relu(block.linear1(block.norm3(x))))
        logits = F.linear(self.out(x), self.emb.weight, self.bias) + self.mask[mode]
        # Normalize before syllable filtering, as in the upstream beam search.
        centered = logits - torch.amax(logits, dim=-1, keepdim=True)
        logp = centered - torch.log(torch.exp(centered).sum(dim=-1, keepdim=True))
        return logp, torch.stack(present)


def quantize(model):
    op = cto.OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8", weight_threshold=2048)
    config = cto.OptimizationConfig(global_config=op)
    # The padding embedding and unrestricted LM mask contain all-zero rows. Per-channel
    # linear quantization would divide by a zero scale. Keep these two constants exact.
    for name in ("unit_emb_weight_to_fp16", "mask_to_fp16"):
        config.set_op_name(name, None)
    return cto.linear_quantize_weights(model, config=config)


def convert_decoder(src_dir, out_dir, token_embedding):
    torch.manual_seed(1212)
    weights = decoder_weights(src_dir)
    memory = ZhiyiMemory(weights).eval()
    rows = json.loads((src_dir / "next_rows.json").read_text())
    if rows["tokens"] != list(range(32000)) or rows["end"] != 1 or rows["max_word_tokens"] != 6:
        raise ValueError("Unexpected decoder vocabulary")
    vocab = json.loads((src_dir / "tokenizer.json").read_text())["model"]["vocab"]
    texts = [piece.replace("▁", "") for piece, _ in vocab]
    rows["han"] = [1] + [i for i, s in enumerate(texts) if s and all("一" <= c <= "鿿" for c in s)]
    if any(texts[i] != rows["text_zh"][i] for i in rows["zh"] if i != 1):
        raise ValueError("Word and composition token text mismatch")
    decoder = json.loads((src_dir / "unified_vocab.json").read_text())
    allowed = {}
    for char in decoder["chars"][:decoder["ml"]["old_chars"]]:
        for reading in decoder["readings"][char]:
            allowed.setdefault("f:" + reading, set()).add(char)
            for j in range(1, len(reading) + 1):
                allowed.setdefault("p:" + reading[:j], set()).add(char)
    han = set(rows["han"][1:])
    display = [s if i in han else "" for i, s in enumerate(texts)]
    for lang, count in (("zh", 41), ("en", 50)):
        marks = rows["marks_" + lang]
        if (len(marks) != count or len(set(marks)) != count or
                not set(marks).isdisjoint(han.union(rows["zh"]))):
            raise ValueError(f"Unexpected {lang} punctuation rows")
        for i in marks:
            # English has distinct token IDs for marks after a space. Both
            # variants commit the same mark and leave preceding text alone.
            mark = rows["text_" + lang][i].strip()
            if not mark or not mark.isprintable() or (display[i] and display[i] != mark):
                raise ValueError(f"Invalid {lang} punctuation token {i}")
            display[i] = mark
    data = {
        "prefix": decoder["context_prefix"], "zh": rows["zh"],
        "marks_zh": rows["marks_zh"], "marks_en": rows["marks_en"], "texts": display,
        "allowed": {u: "".join(sorted(chars)) for u, chars in allowed.items()},
    }
    (out_dir / "zhiyi_decoder.json").write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")))
    step = ZhiyiStep(weights, token_embedding, rows).eval()
    length = ct.RangeDim(lower_bound=8, upper_bound=MAX_SEQ_LEN, default=32)
    mem_len = ct.RangeDim(lower_bound=12, upper_bound=MAX_SEQ_LEN + 4, default=36)
    mem_inputs = {"hidden": (1, length, 256), "extra": (1, 4, 64)}
    step_inputs = {
        "prev": (BEAM,), "position": (1,), "mode": (1,), "first": (1,), "slots": (BEAM, 384),
        "past": (4, 2, BEAM, PAST, 384), "past_mask": (1, 1, 1, PAST + 1),
        "cross": (4, 2, 6, mem_len, 64), "cross_mask": (1, 1, mem_len),
    }
    for name, model, inputs, outputs in (
        ("ZhiyiMemory", memory, mem_inputs, ["cross", "slots"]),
        ("ZhiyiStep", step, step_inputs, ["logp", "present"]),
    ):
        tensors, samples = [], []
        for key, shape in inputs.items():
            integer = key in {"prev", "position", "mode"}
            tensors.append(ct.TensorType(name=key, shape=shape, dtype=np.int32 if integer else np.float16))
            dims = tuple(d.default if isinstance(d, ct.RangeDim) else d for d in shape)
            samples.append(torch.zeros(dims, dtype=torch.int32) if integer else torch.randn(dims) * 0.25)
        with torch.no_grad():
            trace = torch.jit.trace(model, tuple(samples))
            expected = model(*samples)
        converted = ct.convert(
            trace, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS26,
            compute_precision=ct.precision.FLOAT16, inputs=tensors,
            outputs=[ct.TensorType(name=k, dtype=np.float16) for k in outputs],
        )
        converted = quantize(converted)
        pkg_path = out_dir / (name + ".mlpackage")
        converted.save(str(pkg_path))
        feed = {k: a.numpy().astype(np.int32 if a.dtype == torch.int32 else np.float16) for k, a in zip(inputs, samples)}
        got = converted.predict(feed)
        for key, ref in zip(outputs, expected):
            y = got[key].astype(np.float32)
            if y.shape != tuple(ref.shape) or not np.isfinite(y).all():
                raise ValueError(f"{name} invalid {key} output")
            relative = np.linalg.norm(y - ref.numpy()) / np.linalg.norm(ref.numpy())
            print(f"{name} {key} relative L2 error {relative:.4f}")
            if relative > 0.12:
                raise ValueError(f"{name} {key} differs from PyTorch")
        if name == "ZhiyiStep":
            for mode in (3, 4, 5):
                feed["mode"][:] = mode
                feed["first"][:] = mode != 5
                scores = converted.predict(feed)["logp"].astype(np.float32)
                if (not np.isfinite(scores).all() or
                        not np.all((scores < MASK_FILL / 2) == (step.mask[mode].numpy() != 0))):
                    raise ValueError(f"Invalid next-unit mask in mode {mode}")
        compile_model(pkg_path, out_dir)


def coreml_compiler() -> Path:
    """coremlc ships only with Xcode; Command Line Tools may be the selected developer directory."""
    candidates = []
    for command in (["xcrun", "--find", "coremlc"], ["xcode-select", "-p"]):
        found = subprocess.run(command, capture_output=True, text=True)
        if found.returncode == 0 and found.stdout.strip():
            path = Path(found.stdout.strip())
            candidates.append(path if path.name == "coremlc" else path / "usr/bin/coremlc")
    candidates += sorted(Path("/Applications").glob("Xcode*.app/Contents/Developer/usr/bin/coremlc"))
    for path in candidates:
        if path.is_file() and os.access(path, os.X_OK):
            return path
    raise SystemExit("Compiling CoreML models requires Xcode (coremlc was not found).")


def compile_model(pkg_path, out_dir):
    import shutil
    compiled = out_dir / (pkg_path.stem + ".mlmodelc")
    if compiled.exists():
        shutil.rmtree(compiled)
    subprocess.run([str(coreml_compiler()), "compile", str(pkg_path), str(out_dir)], check=True)
    print("Compiled:", compiled)


def export_runtime_tables(src_dir: Path, out_dir: Path) -> None:
    """Export compact binary n-gram table and compact tokenizer/unit resources."""
    with safe_open(str(src_dir / "model.safetensors"), framework="numpy") as f:
        idmap = f.get_tensor("ngram.idmap").astype("<i4")        # (32000,)
        codebooks = f.get_tensor("ngram.codebooks").astype("<f4")  # (16, 256, 4)
        codes = f.get_tensor("ngram.codes").astype(np.uint8)      # (1000003, 16)

    # Compact binary layout: magic(4) + rows(u32) + vocab(u32) + idmap + codebooks + codes
    ngram_bin = out_dir / "zhiyi_ngram.bin"
    with ngram_bin.open("wb") as out:
        out.write(b"ZYNG")
        out.write(struct.pack("<II", codes.shape[0], idmap.shape[0]))
        out.write(idmap.tobytes())
        out.write(codebooks.tobytes())
        out.write(codes.tobytes())

    # Compact tokenizer JSON: only the 32k Unigram pieces+scores and special IDs.
    tok_raw = json.loads((src_dir / "tokenizer.json").read_text(encoding="utf-8"))
    vocab_entries = tok_raw["model"]["vocab"]
    uv = json.loads((src_dir / "unified_vocab.json").read_text(encoding="utf-8"))
    units_map = {name: i for i, name in enumerate(uv["units"]) if name.startswith(("f:", "p:"))}
    letters = "abcdefghijklmnopqrstuvwxyz'-"
    for idx, ch in enumerate(letters):
        units_map[f"l:{ch}"] = 3805 + idx

    compact = {
        "bos": 2,
        "eos": 1,
        "unk": 3,
        "mask": 4,
        "context_tokens": 128,
        "candidate_tokens": 16,
        "max_slots": 24,
        "vocab": vocab_entries,
        "units": units_map,
    }
    (out_dir / "zhiyi_vocab.json").write_text(
        json.dumps(compact, ensure_ascii=False, separators=(",", ":")),
        encoding="utf-8",
    )


def check_scores(backend: str, cid: int, got: np.ndarray, want: np.ndarray) -> None:
    if got.shape != want.shape or not np.isfinite(got).all() or not np.isfinite(want).all():
        raise ValueError(f"{backend} case {cid}: invalid logits or unexpected shape")
    max_diff = float(np.max(np.abs(got - want)))
    print(f"  {backend} case {cid}: best={got.argmax()} expected={want.argmax()}, max|diff|={max_diff:.4f}")
    # The upstream goldens precede Q4 embedding rounding and CoreML's INT8 weight compression.
    if got.argmax() != want.argmax() or max_diff > 1.0:
        raise ValueError(f"{backend} case {cid}: logits differ from upstream: {got} vs {want}")


def verify_and_convert(src_dir: Path, out_dir: Path) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    weights_path = src_dir / "model.safetensors"
    tv_path = src_dir / "test_vectors.safetensors"

    with safe_open(str(weights_path), framework="numpy") as f:
        idmap = f.get_tensor("ngram.idmap")
        codes = f.get_tensor("ngram.codes")
        codebooks = f.get_tensor("ngram.codebooks")

    model = ZhiyiWordChoice(weights_path).eval()
    if not np.isfinite(codebooks).all() or any(not torch.isfinite(t).all() for t in model.state_dict().values()):
        raise ValueError("Non-finite word-choice weights or n-gram codebook")

    print("=== 1. Verifying PyTorch forward pass against upstream test_vectors.safetensors ===")
    with safe_open(str(tv_path), framework="numpy") as tv:
        cases = []
        # The 13 word-choice cases exclude the separate next*, punct* and comp* decoder cases.
        for cid in range(13):
            ids = tv.get_tensor(f"{cid}.input_ids").tolist()
            units = tv.get_tensor(f"{cid}.unit_ids").tolist()
            markers = tv.get_tensor(f"{cid}.marker_pos").tolist()
            want = tv.get_tensor(f"{cid}.logits").astype(np.float32)
            seq_len = min(b for b in SEQ_BUCKETS if b >= len(ids))
            tok_ng, cand_mask, full_mask, sliding_mask = compute_ngram_features(
                ids, markers, idmap, codes, codebooks, seq_len
            )
            pad_ids = ids + [0] * (seq_len - len(ids))
            pad_units = units + [0] * (seq_len - len(units))
            with torch.no_grad():
                got = model(
                    torch.tensor([pad_ids], dtype=torch.int32),
                    torch.tensor([pad_units], dtype=torch.int32),
                    torch.from_numpy(cand_mask),
                    torch.from_numpy(tok_ng),
                    torch.from_numpy(full_mask),
                    torch.from_numpy(sliding_mask),
                    torch.tensor([markers], dtype=torch.int32),
                )[0].numpy()[0]
            check_scores("PyTorch", cid, got, want)
            cases.append((cid, want, pad_ids, pad_units, cand_mask, tok_ng, full_mask, sliding_mask, markers))

    print("\n=== 2. Tracing & converting to CoreML MLProgram (RangeDim + INT8 weight compression) ===")
    L = 64
    ex = (
        torch.zeros((1, L), dtype=torch.int32),
        torch.zeros((1, L), dtype=torch.int32),
        torch.zeros((1, L), dtype=torch.float32),
        torch.zeros((1, L, 128), dtype=torch.float32),
        torch.zeros((1, 1, L, L), dtype=torch.float32),
        torch.zeros((1, 1, L, L), dtype=torch.float32),
        torch.zeros((1, MAX_MARKERS), dtype=torch.int32),
    )
    with torch.no_grad():
        traced = torch.jit.trace(model, ex)

    seq_dim = ct.RangeDim(lower_bound=8, upper_bound=MAX_SEQ_LEN, default=64)

    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS26,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(name="input_ids", shape=(1, seq_dim), dtype=np.int32),
            ct.TensorType(name="unit_ids", shape=(1, seq_dim), dtype=np.int32),
            ct.TensorType(name="cand_mask", shape=(1, seq_dim), dtype=np.float16),
            ct.TensorType(name="tok_ng", shape=(1, seq_dim, 128), dtype=np.float16),
            ct.TensorType(name="full_mask", shape=(1, 1, seq_dim, seq_dim), dtype=np.float16),
            ct.TensorType(name="sliding_mask", shape=(1, 1, seq_dim, seq_dim), dtype=np.float16),
            ct.TensorType(name="marker_pos", shape=(1, MAX_MARKERS), dtype=np.int32),
        ],
        outputs=[ct.TensorType(name="logits", dtype=np.float32), ct.TensorType(name="hidden", dtype=np.float16)],
    )

    mlmodel = quantize(mlmodel)

    pkg_path = out_dir / "ZhiyiReranker.mlpackage"
    mlmodel.save(str(pkg_path))
    print(f"Saved {pkg_path}")

    print("\n=== 3. Verifying CoreML model accuracy & speed on Apple Silicon ===")
    loaded = ct.models.MLModel(str(pkg_path), compute_units=ct.ComputeUnit.ALL)
    for cid, want, pad_ids, pad_units, cand_mask, tok_ng, full_mask, sliding_mask, markers in cases:
        feed = {
            "input_ids": np.array([pad_ids], dtype=np.int32),
            "unit_ids": np.array([pad_units], dtype=np.int32),
            "cand_mask": cand_mask.astype(np.float16),
            "tok_ng": tok_ng.astype(np.float16),
            "full_mask": full_mask.astype(np.float16),
            "sliding_mask": sliding_mask.astype(np.float16),
        }
        # Some goldens contain 20 candidates. Split only the final gather, keeping all tokens and markers in attention.
        scores = []
        for start in range(0, len(markers), MAX_MARKERS):
            group = markers[start : start + MAX_MARKERS]
            feed["marker_pos"] = np.array([group + [0] * (MAX_MARKERS - len(group))], dtype=np.int32)
            prediction = loaded.predict(feed)
            if not np.isfinite(prediction["hidden"]).all():
                raise ValueError(f"Non-finite encoder state for case {cid}")
            scores.append(prediction["logits"][0, : len(group)])
        check_scores("CoreML", cid, np.concatenate(scores), want)

    # Warmed latency benchmark across 64 and 192 buckets
    for bucket in (64, 128, 192):
        feed = {
            "input_ids": np.zeros((1, bucket), dtype=np.int32),
            "unit_ids": np.zeros((1, bucket), dtype=np.int32),
            "cand_mask": np.zeros((1, bucket), dtype=np.float16),
            "tok_ng": np.zeros((1, bucket, 128), dtype=np.float16),
            "full_mask": np.zeros((1, 1, bucket, bucket), dtype=np.float16),
            "sliding_mask": np.zeros((1, 1, bucket, bucket), dtype=np.float16),
            "marker_pos": np.zeros((1, MAX_MARKERS), dtype=np.int32),
        }
        for _ in range(5):
            loaded.predict(feed)
        samples = []
        for _ in range(30):
            t0 = time.perf_counter()
            loaded.predict(feed)
            samples.append((time.perf_counter() - t0) * 1000.0)
        samples.sort()
        print(f"  Latency bucket L={bucket}: p50={samples[len(samples)//2]:.2f} ms, p95={samples[int(len(samples)*0.95)]:.2f} ms")

    print("\n=== 4. Exporting runtime tables & compiling .mlmodelc ===")
    export_runtime_tables(src_dir, out_dir)
    compile_model(pkg_path, out_dir)
    convert_decoder(src_dir, out_dir, model.tok_emb)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Usage: convert-zhiyi-coreml.py <zhiyi-feather-dir> <out-dir>")
    verify_and_convert(Path(sys.argv[1]), Path(sys.argv[2]))
