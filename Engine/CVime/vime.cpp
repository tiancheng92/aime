#include "vime.h"
#include <mlx/fast.h>
#include <mlx/io.h>
#include <mlx/memory.h>
#include <mlx/ops.h>
#include <mlx/transforms.h>
#include <cmath>
#include <cstring>
#include <memory>
#include <mutex>

namespace mx = mlx::core;
using mx::array;
using std::vector;

namespace {
constexpr int vocab = 12288, layers = 23, heads = 28, kvHeads = 7, dim = 64;
constexpr int hidden = heads * dim;
std::mutex inference;
}

struct VimeModel {
    std::unordered_map<std::string, array> weights;
    array linear(const array &x, const std::string &name) const {
        return mx::quantized_matmul(x, weights.at(name + ".data"), weights.at(name + ".scales"),
                                    weights.at(name + ".biases"), true, 64, 8);
    }
    array norm(const array &x, const std::string &name) const {
        return mx::fast::rms_norm(x, weights.at(name), 1e-5f);
    }
};

struct VimeState {
    vector<int> parents;
    vector<array> cache;
};

VimeModel *vime_load(const char *path) try {
    if (!path) return nullptr;
    std::lock_guard lock(inference);
    mx::set_cache_limit(96 << 20);
    auto model = std::make_unique<VimeModel>();
    auto &w = model->weights;
    w = mx::load_safetensors(path).first;
    if (w.size() != 4 + layers * 16 ||
        w.at("token.data").shape() != mx::Shape{vocab, hidden / 4} ||
        w.at("norm").shape() != mx::Shape{hidden}) return nullptr;
    vector<array> tensors;
    for (const auto &[name, weight] : w) tensors.push_back(weight);
    mx::eval(std::move(tensors));
    return model.release();
} catch (...) { return nullptr; }

void vime_close(VimeModel *model) { delete model; }
VimeState *vime_state_create() { return new (std::nothrow) VimeState; }
void vime_state_free(VimeState *state) { delete state; }
void vime_clear_cache() try {
    std::lock_guard lock(inference);
    mx::clear_cache();
} catch (...) {}

bool vime_forward(const VimeModel *model, VimeState *state, const int32_t *tokens,
                  const int32_t *parents, int count, int rows, float *output, size_t capacity) try {
    if (!model || !tokens || !parents || !output || count < 1 || count > 512 ||
        rows < 1 || rows > count || capacity < size_t(rows) * vocab) return false;
    VimeState scratch;
    auto &s = state ? *state : scratch;
    int past = int(s.parents.size()), total = past + count;
    if (total > 4096 || (past && s.cache.size() != 2 * layers)) return false;

    // Shared prefixes stay in one KV tree. A branch can see only itself and its ancestors.
    bool chain = true;
    vector<int> positions(count);
    vector<uint8_t> visible(count * total);
    for (int i = 0; i < count; ++i) {
        int node = past + i;
        if (tokens[i] < 0 || tokens[i] >= vocab || parents[i] >= node ||
            parents[i] < (node == 0 ? -1 : 0)) return false;
        s.parents.push_back(parents[i]);
        for (int p = node; p >= 0; p = s.parents[p]) {
            visible[i * total + p] = 1;
            if (p != node) ++positions[i];
        }
        if (positions[i] >= 512) return false;
        chain &= positions[i] == node;
    }

    std::lock_guard lock(inference);
    auto ids = array(tokens, {count});
    auto pos = array(positions.begin(), {count});
    std::optional<array> mask;
    if (!chain) mask = array(visible.begin(), {count, total}, mx::bool_);
    auto embedding = [&](const char *key) { return mx::take(model->weights.at(key), ids, 0); };
    auto h = mx::dequantize(embedding("token.data"), embedding("token.scales"),
                            embedding("token.biases"), 64, 8);
    auto rotate = [&](const array &x) {
        auto rotated = mx::fast::rope(mx::expand_dims(x, 2), dim, false, 10000.f, 1.f, pos);
        return mx::transpose(rotated, {2, 1, 0, 3});
    };
    vector<array> cache;
    for (int i = 0; i < layers; ++i) {
        auto prefix = std::to_string(i) + ".";
        auto qkv = model->linear(model->norm(h, prefix + "input"), prefix + "qkv");
        auto parts = mx::split(mx::reshape(qkv, {count, heads + 2 * kvHeads, dim}),
                               mx::Shape{heads, heads + kvHeads}, 1);
        auto q = rotate(model->norm(parts[0], prefix + "query"));
        auto k = rotate(model->norm(parts[1], prefix + "key"));
        auto v = mx::expand_dims(mx::transpose(parts[2], {1, 0, 2}), 0);
        if (past) {
            k = mx::concatenate({s.cache[2 * i], k}, 2);
            v = mx::concatenate({s.cache[2 * i + 1], v}, 2);
        }
        if (state) {
            cache.push_back(k);
            cache.push_back(v);
        }
        auto attention = mx::fast::scaled_dot_product_attention(q, k, v, 0.125f, -1,
                                                                chain ? "causal" : "", mask);
        auto joined = mx::reshape(mx::transpose(attention, {0, 2, 1, 3}), {count, hidden});
        h = h + model->linear(joined, prefix + "out");
        auto gate = mx::split(model->linear(model->norm(h, prefix + "ffnorm"), prefix + "gate_up"), 2, 1);
        h = h + model->linear(gate[0] * mx::sigmoid(gate[0]) * gate[1], prefix + "down");
    }
    if (rows < count) h = mx::slice(h, {count - rows, 0}, {count, hidden});
    auto logits = mx::astype(model->linear(model->norm(h, "norm"), "token"), mx::float32);
    auto scores = mx::contiguous(logits - mx::logsumexp(logits, -1, true));
    cache.push_back(scores);
    mx::eval(cache);
    cache.pop_back();
    s.cache = std::move(cache);
    if (scores.size() != size_t(rows) * vocab) return false;
    const auto *data = scores.data<float>();
    for (size_t i = 0; i < scores.size(); ++i) if (!std::isfinite(data[i])) return false;
    std::memcpy(output, data, scores.size() * sizeof(float));
    return true;
} catch (...) { return false; }
