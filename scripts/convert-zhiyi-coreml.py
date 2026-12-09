"""Convert Zhiyi zhen-feather-1127 word-choice reranker into CoreML + compact runtime tables."""

from pathlib import Path
import json
import math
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
    unit_ids: list[int],
    marker_pos: list[int],
    idmap: np.ndarray,
    codes: np.ndarray,
    codebooks: np.ndarray,
    seq_len: int,
) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Compute tok_ng, slot_ng, cand_mask, full_mask, sliding_mask for padded length seq_len."""
    real_len = len(input_ids)
    tok_ng = np.zeros((1, seq_len, 128), dtype=np.float32)
    slot_ng = np.zeros((1, seq_len, 128), dtype=np.float32)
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

    # 3. Slot keys: every position with unit_id > 0
    for p in range(real_len):
        u = unit_ids[p]
        if u <= 0:
            continue
        prev_u = unit_ids[p - 1] if p >= 1 and unit_ids[p - 1] > 0 else 0
        prev2_u = unit_ids[p - 2] if prev_u > 0 and p >= 2 and unit_ids[p - 2] > 0 else 0
        if prev_u > 0:
            bi = hash_ngram(5, (prev_u, u))
            if prev2_u > 0:
                tri = hash_ngram(6, (prev2_u, prev_u, u))
            else:
                tri = hash_ngram(8, (c1, prev_u, u))
        else:
            bi = hash_ngram(7, (c1, u))
            tri = hash_ngram(9, (c2, c1, u))
        slot_ng[0, p, :64] = lookup_pq16(codes, codebooks, bi)
        slot_ng[0, p, 64:] = lookup_pq16(codes, codebooks, tri)

    # 4. Attention masks: prefix mask + padding (+ sliding window)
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

    return tok_ng, slot_ng, cand_mask, full_mask, sliding_mask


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

            self.ng_sproj = nn.Linear(128, 256, bias=True)
            self.ng_sproj.weight.data.copy_(torch.from_numpy(f.get_tensor("ng_sproj.weight").astype(np.float32)))
            self.ng_sproj.bias.data.copy_(torch.from_numpy(f.get_tensor("ng_sproj.bias").astype(np.float32)))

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
        slot_ng: torch.Tensor,       # (1, L, 128) float32
        full_mask: torch.Tensor,     # (1, 1, L, L) float32
        sliding_mask: torch.Tensor,  # (1, 1, L, L) float32
        marker_pos: torch.Tensor,    # (1, M) int32
    ) -> torch.Tensor:
        seq_len = input_ids.shape[1]
        x = self.tok_emb(input_ids) + self.unit_emb(unit_ids)
        x = x + cand_mask.unsqueeze(-1) * self.cand_emb
        x = x + self.ng_proj(tok_ng) + self.ng_sproj(slot_ng)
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
        return logits.reshape(1, -1)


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


def verify_and_convert(src_dir: Path, out_dir: Path) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    weights_path = src_dir / "model.safetensors"
    tv_path = src_dir / "test_vectors.safetensors"

    with safe_open(str(weights_path), framework="numpy") as f:
        idmap = f.get_tensor("ngram.idmap")
        codes = f.get_tensor("ngram.codes")
        codebooks = f.get_tensor("ngram.codebooks")

    model = ZhiyiWordChoice(weights_path).eval()

    print("=== 1. Verifying PyTorch forward pass against upstream test_vectors.safetensors ===")
    with safe_open(str(tv_path), framework="numpy") as tv:
        cases = []
        for cid in range(5):
            ids = tv.get_tensor(f"{cid}.input_ids").tolist()
            units = tv.get_tensor(f"{cid}.unit_ids").tolist()
            markers = tv.get_tensor(f"{cid}.marker_pos").tolist()
            want = tv.get_tensor(f"{cid}.logits").astype(np.float32)
            seq_len = min(b for b in SEQ_BUCKETS if b >= len(ids))
            tok_ng, slot_ng, cand_mask, full_mask, sliding_mask = compute_ngram_features(
                ids, units, markers, idmap, codes, codebooks, seq_len
            )
            pad_ids = ids + [0] * (seq_len - len(ids))
            pad_units = units + [0] * (seq_len - len(units))
            pad_markers = markers + [0] * (MAX_MARKERS - len(markers))
            with torch.no_grad():
                got = model(
                    torch.tensor([pad_ids], dtype=torch.int32),
                    torch.tensor([pad_units], dtype=torch.int32),
                    torch.from_numpy(cand_mask),
                    torch.from_numpy(tok_ng),
                    torch.from_numpy(slot_ng),
                    torch.from_numpy(full_mask),
                    torch.from_numpy(sliding_mask),
                    torch.tensor([pad_markers], dtype=torch.int32),
                ).numpy()[0, : len(markers)]
            max_diff = float(np.max(np.abs(got - want)))
            print(
                f"  case {cid}: best got={int(np.argmax(got))} want={int(np.argmax(want))}, "
                f"max|diff|={max_diff:.4f}, got={np.round(got, 3).tolist()}, want={np.round(want, 3).tolist()}"
            )
            assert int(np.argmax(got)) == int(np.argmax(want)), f"PyTorch mismatch on case {cid}"
            cases.append((cid, len(markers), want, seq_len, pad_ids, pad_units, cand_mask, tok_ng, slot_ng, full_mask, sliding_mask, pad_markers))

    print("\n=== 2. Tracing & converting to CoreML MLProgram (EnumeratedShapes + INT8 weight compression) ===")
    L = 64
    ex = (
        torch.zeros((1, L), dtype=torch.int32),
        torch.zeros((1, L), dtype=torch.int32),
        torch.zeros((1, L), dtype=torch.float32),
        torch.zeros((1, L, 128), dtype=torch.float32),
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
        minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(name="input_ids", shape=(1, seq_dim), dtype=np.int32),
            ct.TensorType(name="unit_ids", shape=(1, seq_dim), dtype=np.int32),
            ct.TensorType(name="cand_mask", shape=(1, seq_dim), dtype=np.float16),
            ct.TensorType(name="tok_ng", shape=(1, seq_dim, 128), dtype=np.float16),
            ct.TensorType(name="slot_ng", shape=(1, seq_dim, 128), dtype=np.float16),
            ct.TensorType(name="full_mask", shape=(1, 1, seq_dim, seq_dim), dtype=np.float16),
            ct.TensorType(name="sliding_mask", shape=(1, 1, seq_dim, seq_dim), dtype=np.float16),
            ct.TensorType(name="marker_pos", shape=(1, MAX_MARKERS), dtype=np.int32),
        ],
        outputs=[ct.TensorType(name="logits", dtype=np.float32)],
    )

    op_config = cto.OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8", weight_threshold=2048)
    quant_config = cto.OptimizationConfig(global_config=op_config)
    mlmodel = cto.linear_quantize_weights(mlmodel, config=quant_config)

    pkg_path = out_dir / "ZhiyiReranker.mlpackage"
    mlmodel.save(str(pkg_path))
    print(f"Saved {pkg_path}")

    print("\n=== 3. Verifying CoreML model accuracy & speed on Apple Silicon ===")
    loaded = ct.models.MLModel(str(pkg_path), compute_units=ct.ComputeUnit.ALL)
    times = []
    for cid, mcount, want, seq_len, pad_ids, pad_units, cand_mask, tok_ng, slot_ng, full_mask, sliding_mask, pad_markers in cases:
        feed = {
            "input_ids": np.array([pad_ids], dtype=np.int32),
            "unit_ids": np.array([pad_units], dtype=np.int32),
            "cand_mask": cand_mask.astype(np.float16),
            "tok_ng": tok_ng.astype(np.float16),
            "slot_ng": slot_ng.astype(np.float16),
            "full_mask": full_mask.astype(np.float16),
            "sliding_mask": sliding_mask.astype(np.float16),
            "marker_pos": np.array([pad_markers], dtype=np.int32),
        }
        out = loaded.predict(feed)["logits"][0, :mcount]
        max_diff = float(np.max(np.abs(out - want)))
        print(
            f"  CoreML case {cid}: best got={int(np.argmax(out))} want={int(np.argmax(want))}, "
            f"max|diff|={max_diff:.4f}, got={np.round(out, 3).tolist()}"
        )
        assert int(np.argmax(out)) == int(np.argmax(want)), f"CoreML mismatch on case {cid}"

    # Warmed latency benchmark across 64 and 192 buckets
    for bucket in (64, 128, 192):
        feed = {
            "input_ids": np.zeros((1, bucket), dtype=np.int32),
            "unit_ids": np.zeros((1, bucket), dtype=np.int32),
            "cand_mask": np.zeros((1, bucket), dtype=np.float16),
            "tok_ng": np.zeros((1, bucket, 128), dtype=np.float16),
            "slot_ng": np.zeros((1, bucket, 128), dtype=np.float16),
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
    compiled_dir = out_dir / "ZhiyiReranker.mlmodelc"
    if compiled_dir.exists():
        import shutil
        shutil.rmtree(compiled_dir)
    subprocess.run(
        [
            "/Applications/Xcode.app/Contents/Developer/usr/bin/coremlc",
            "compile",
            str(pkg_path),
            str(out_dir),
        ],
        check=True,
    )
    print("Compiled:", compiled_dir)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Usage: convert-zhiyi-coreml.py <zhiyi-feather-dir> <out-dir>")
    verify_and_convert(Path(sys.argv[1]), Path(sys.argv[2]))
