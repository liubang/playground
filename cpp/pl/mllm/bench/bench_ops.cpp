// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Authors: liubang (it.liubang@gmail.com)
// Created: 2026/08/29 22:15

// Per-kernel operator benchmarks (SPEC §13.2): RMSNorm across hidden sizes,
// GEMV at target-model dimensions (f32 and fused Q8_0), and Attention across
// sequence lengths. Run with `--backend cpu|metal`.

#include <chrono>
#include <cstdio>
#include <cstring>
#include <random>
#include <string>
#include <vector>

#include "cpp/pl/mllm/backend/backend.h"
#include "cpp/pl/mllm/backend/cpu/cpu_backend.h"
#if defined(__APPLE__)
#include "cpp/pl/mllm/backend/metal/metal_backend.h"
#endif
#include "cpp/pl/mllm/bench/bench_common.h"
#include "cpp/pl/mllm/core/buffer.h"
#include "cpp/pl/mllm/core/dtype.h"
#include "cpp/pl/mllm/core/tensor.h"

using namespace pl::mllm;

namespace {

using Clock = std::chrono::steady_clock;

// Simple owning host tensor for benchmark inputs.
struct HostBuf {
    OwnedBuffer buf;
    TensorView view;

    static HostBuf alloc(std::initializer_list<int64_t> dims, DType dtype) {
        Shape shape(dims);
        auto buf = OwnedBuffer::AllocateCpu(dtype_nbytes(dtype, shape.numel()), 64).value();
        TensorView view(buf.data(), dtype, shape);
        return {std::move(buf), view};
    }

    void fill_random(unsigned seed) {
        std::mt19937 rng(seed);
        std::uniform_real_distribution<float> dist(-1.0f, 1.0f);
        const int64_t n = view.shape().numel();
        for (int64_t i = 0; i < n; ++i) {
            view.data_as<float>()[static_cast<size_t>(i)] = dist(rng);
        }
    }
};

template <typename Fn> double bench_ms(Fn&& fn, int iters) {
    fn(); // warmup (JIT / first-launch costs)
    fn(); // second warmup (ensures shadow buffers are populated)
    const auto t0 = Clock::now();
    for (int i = 0; i < iters; ++i) {
        fn();
    }
    const auto t1 = Clock::now();
    return std::chrono::duration<double, std::milli>(t1 - t0).count() / static_cast<double>(iters);
}

// For Metal: flush deferred command buffer and wait, so we measure real
// GPU execution time, not just encode time.
void sync_backend(Backend& backend) {
    backend.Synchronize();
}

// RMSNorm

void bench_rmsnorm(Backend& backend, int hidden) {
    auto x = HostBuf::alloc({1, hidden}, DType::kF32);
    auto w = HostBuf::alloc({hidden}, DType::kF32);
    auto out = HostBuf::alloc({1, hidden}, DType::kF32);
    x.fill_random(1);
    w.fill_random(2);

    const double ms = bench_ms(
        [&] {
            auto s = backend.RmsNorm(out.view, x.view, w.view, 1e-5f);
            if (!s.ok())
                std::fprintf(stderr, "rmsnorm failed: %s\n", s.message.c_str());
            sync_backend(backend);
        },
        200);

    const double bytes = 2.0 * static_cast<double>(hidden) * 4.0; // read x, write out (both f32)
    std::printf("rmsnorm   %6d : %9.3f ms  %8.1f GB/s\n", hidden, ms, bytes / (ms / 1e3) / 1e9);
}

// GEMV (MatMul)

// The CPU reference backend stores *non-owning* weight views and ImportWeights
// uses emplace (duplicate names are ignored). Bench weights therefore must
// outlive the backend and each import needs a unique name — keep them in a
// process-lifetime pool.
namespace {

struct BenchWeight {
    HostBuf buf;
    std::string name;
};

} // namespace

// Bytes actually streamed by a decode GEMV. The weight matrix is counted in
// its NATIVE on-GPU format: MetalBackend::ImportWeights keeps Q8_0/Q4_0 raw
// and the GEMV kernels read the blocks directly, so a q4_0 matrix costs
// 18 B / 32 elements, not 4 B / element. Counting quantized weights as f32
// inflated the reported GB/s by 3.6x (q8_0) / 7.1x (q4_0) — enough to report
// 983 GB/s on a 273 GB/s machine. The f32 input vector and f32 output row are
// negligible next to the weights but are counted for completeness.
static double gemv_bytes(int64_t out_dim, int64_t in_dim, DType wdtype) {
    double wbytes = 0.0;
    switch (wdtype) {
        case DType::kQ8_0:
            wbytes = static_cast<double>(out_dim) * in_dim / kQ8_0BlockSize *
                     static_cast<double>(kQ8_0TypeSize);
            break;
        case DType::kQ4_0:
            wbytes = static_cast<double>(out_dim) * in_dim / kQ4_0BlockSize *
                     static_cast<double>(kQ4_0TypeSize);
            break;
        case DType::kF16:
            wbytes = static_cast<double>(out_dim) * in_dim * 2.0;
            break;
        default:
            wbytes = static_cast<double>(out_dim) * in_dim * 4.0;
            break;
    }
    return wbytes + static_cast<double>(in_dim + out_dim) * 4.0;
}

void bench_gemv_f32(Backend& backend, int out_dim, int in_dim) {
    static std::vector<BenchWeight> pool;
    auto& w = pool.emplace_back(HostBuf::alloc({out_dim, in_dim}, DType::kF32),
                                "w" + std::to_string(pool.size()));
    auto x = HostBuf::alloc({1, in_dim}, DType::kF32);
    auto out = HostBuf::alloc({1, out_dim}, DType::kF32);
    x.fill_random(1);
    w.buf.fill_random(2);

    std::array names = {std::string_view{w.name}};
    std::array<TensorView, 1> views = {w.buf.view};
    if (!backend.ImportWeights(views, names).ok()) {
        std::fprintf(stderr, "gemv: import failed\n");
        return;
    }

    const double ms = bench_ms(
        [&] {
            auto s = backend.MatMul(out.view, x.view, w.name);
            if (!s.ok())
                std::fprintf(stderr, "gemv failed: %s\n", s.message.c_str());
            sync_backend(backend);
        },
        50);

    const double bytes = gemv_bytes(out_dim, in_dim, DType::kF32);
    std::printf("gemv f32  %5d x %-6d : %9.3f ms  %8.1f GB/s\n",
                out_dim,
                in_dim,
                ms,
                bytes / (ms / 1e3) / 1e9);
}

void bench_gemv_f16(Backend& backend, int out_dim, int in_dim) {
    static std::vector<BenchWeight> pool;
    auto& w = pool.emplace_back(HostBuf::alloc({out_dim, in_dim}, DType::kF16),
                                "f16_" + std::to_string(out_dim) + "x" + std::to_string(in_dim));
    auto x = HostBuf::alloc({1, in_dim}, DType::kF32);
    auto out = HostBuf::alloc({1, out_dim}, DType::kF32);
    x.fill_random(1);
    {
        std::mt19937 rng(2);
        std::uniform_real_distribution<float> dist(-1.0f, 1.0f);
        auto* dst = static_cast<uint16_t*>(w.buf.view.data());
        const int64_t n = static_cast<int64_t>(out_dim) * in_dim;
        for (int64_t i = 0; i < n; ++i) {
            dst[static_cast<size_t>(i)] = fp32_to_fp16(dist(rng));
        }
    }

    std::array names = {std::string_view{w.name}};
    std::array<TensorView, 1> views = {w.buf.view};
    if (!backend.ImportWeights(views, names).ok()) {
        std::fprintf(stderr, "gemv f16: import failed\n");
        return;
    }

    constexpr int kReps = 64;
    const double chain_ms =
        bench_ms(
            [&] {
                for (int r = 0; r < kReps; ++r) {
                    auto s = backend.MatMul(out.view, x.view, w.name);
                    if (!s.ok()) {
                        std::fprintf(stderr, "gemv f16 chain failed: %s\n", s.message.c_str());
                    }
                }
                sync_backend(backend);
            },
            20) /
        kReps;

    const double bytes = gemv_bytes(out_dim, in_dim, DType::kF16);
    std::printf("gemv f16  %6d x %-6d : %9.3f ms  %8.1f GB/s (chained)\n",
                out_dim,
                in_dim,
                chain_ms,
                bytes / (chain_ms / 1e3) / 1e9);
}

void bench_gemv_q8_0(Backend& backend, int out_dim, int in_dim) {
    static std::vector<BenchWeight> pool;
    auto& w = pool.emplace_back(HostBuf::alloc({out_dim, in_dim}, DType::kQ8_0),
                                "w" + std::to_string(pool.size()));
    auto x = HostBuf::alloc({1, in_dim}, DType::kF32);
    auto out = HostBuf::alloc({1, out_dim}, DType::kF32);
    x.fill_random(1);

    // Fill with a deterministic quantized pattern.
    const int64_t num_blocks = in_dim / kQ8_0BlockSize;
    std::mt19937 rng(7);
    std::uniform_real_distribution<float> dist(-1.0f, 1.0f);
    for (int64_t blk = 0; blk < num_blocks * out_dim; ++blk) {
        float max_abs = 0.0f;
        float vals[32];
        for (int j = 0; j < 32; ++j) {
            vals[j] = dist(rng);
            max_abs = std::max(max_abs, std::abs(vals[j]));
        }
        const float scale = max_abs / 127.0f;
        auto* bytes = static_cast<uint8_t*>(w.buf.view.data()) + blk * 34;
        const uint16_t scale_bits = fp32_to_fp16(scale);
        std::memcpy(bytes, &scale_bits, 2);
        for (int j = 0; j < 32; ++j) {
            const int q = static_cast<int>(std::round(vals[j] / scale));
            bytes[2 + j] =
                static_cast<uint8_t>(static_cast<int8_t>(std::max(-128, std::min(127, q))));
        }
    }

    std::array names = {std::string_view{w.name}};
    std::array<TensorView, 1> views = {w.buf.view};
    if (!backend.ImportWeights(views, names).ok()) {
        std::fprintf(stderr, "gemv q8_0: import failed\n");
        return;
    }

    const double ms = bench_ms(
        [&] {
            auto s = backend.MatMul(out.view, x.view, w.name);
            if (!s.ok())
                std::fprintf(stderr, "gemv q8_0 failed: %s\n", s.message.c_str());
            sync_backend(backend);
        },
        50);

    // Batched: encode `kReps` dispatches into one command buffer, sync once.
    // Reveals the true per-kernel cost (kernel + GPU-side dispatch gap) once
    // the per-op commit+wait round trip is amortized away. The single-shot
    // column therefore carries a ~0.12 ms round-trip floor, which is why the
    // small decode shapes look catastrophically slow there and fine when
    // chained — only the chained column is meaningful for decode sizing.
    constexpr int kReps = 64;
    const double chain_ms =
        bench_ms(
            [&] {
                for (int r = 0; r < kReps; ++r) {
                    auto s = backend.MatMul(out.view, x.view, w.name);
                    if (!s.ok())
                        std::fprintf(stderr, "gemv q8_0 chain failed: %s\n", s.message.c_str());
                }
                sync_backend(backend);
            },
            20) /
        kReps;

    const double bytes = gemv_bytes(out_dim, in_dim, DType::kQ8_0);
    std::printf("gemv q8_0 %5d x %-6d : %9.3f ms  %8.1f GB/s   (chained: %9.3f ms, %8.1f GB/s)\n",
                out_dim,
                in_dim,
                ms,
                bytes / (ms / 1e3) / 1e9,
                chain_ms,
                bytes / (chain_ms / 1e3) / 1e9);
}

// Deterministic q8_0 fill (ggml block layout: f16 scale + 32 int8).
void fill_q8_0(HostBuf& w, int out_dim, int in_dim, unsigned seed) {
    const int64_t num_blocks = in_dim / kQ8_0BlockSize;
    std::mt19937 rng(seed);
    std::uniform_real_distribution<float> dist(-1.0f, 1.0f);
    for (int64_t blk = 0; blk < num_blocks * out_dim; ++blk) {
        float max_abs = 0.0f;
        float vals[32];
        for (int j = 0; j < 32; ++j) {
            vals[j] = dist(rng);
            max_abs = std::max(max_abs, std::abs(vals[j]));
        }
        const float scale = max_abs / 127.0f;
        auto* bytes = static_cast<uint8_t*>(w.view.data()) + blk * 34;
        const uint16_t scale_bits = fp32_to_fp16(scale);
        std::memcpy(bytes, &scale_bits, 2);
        for (int j = 0; j < 32; ++j) {
            const int q = static_cast<int>(std::round(vals[j] / scale));
            bytes[2 + j] =
                static_cast<uint8_t>(static_cast<int8_t>(std::max(-128, std::min(127, q))));
        }
    }
}

// AppendKV at prefill shape (rows x nkv x hd), chained. The LM prefill profile
// attributed ~25% of prefill time to this copy, which is far more than a
// 256-row copy should cost — this measures it in isolation.
void bench_append_kv(Backend& backend, int rows, int num_kv_heads, int head_dim) {
    if (!backend.HasDeviceKV()) {
        std::printf("append_kv: backend has no device KV cache, skipped\n");
        return;
    }
    auto k = HostBuf::alloc({rows, num_kv_heads, head_dim}, DType::kF32);
    auto v = HostBuf::alloc({rows, num_kv_heads, head_dim}, DType::kF32);
    k.fill_random(1);
    v.fill_random(2);
    backend.ConfigureDeviceKV(1, num_kv_heads, head_dim, 8192);
    sync_backend(backend);

    constexpr int kReps = 32;
    const double ms =
        bench_ms(
            [&] {
                for (int r = 0; r < kReps; ++r) {
                    if (auto s = backend.AppendKV(0, k.view, v.view, r); !s.ok()) {
                        std::fprintf(stderr, "append_kv failed: %s\n", s.message.c_str());
                    }
                }
                sync_backend(backend);
            },
            20) /
        kReps;
    const double bytes = 2.0 * static_cast<double>(rows) * num_kv_heads * head_dim * sizeof(float);
    std::printf("append_kv rows=%-5d kvh=%-2d hd=%-4d : %8.4f ms  %8.1f GB/s\n",
                rows,
                num_kv_heads,
                head_dim,
                ms,
                bytes / (ms / 1e3) / 1e9);
}

// One PaddleOCR-VL decode layer, chained.
//
// Decode issues 18 of these back to back inside a single command buffer, so
// the only per-op number that predicts end-to-end tok/s is the CHAINED one —
// a sync-per-op loop measures the ~0.12 ms commit+wait round trip instead of
// the kernel (same caveat as the chained column in bench_gemv_q8_0).
//
// Both views are printed: a per-op table (each op repeated kReps times in one
// command buffer) and the whole layer chained exactly as TransformerLayer::
// Forward issues it. The layer total is the number to move; the per-op table
// says where the time goes.
void bench_decode_layer(Backend& backend, int seq_len) {
    if (!backend.HasDeviceKV()) {
        std::printf("decode_layer: backend has no device KV cache, skipped\n");
        return;
    }
    constexpr int hidden = 1024;
    constexpr int heads = 16;
    constexpr int kv_heads = 2;
    constexpr int hd = 128;
    constexpr int inter = 8960;
    constexpr int kLayers = 18; // PaddleOCR-VL LM depth
    constexpr int kReps = 18;

    static std::vector<BenchWeight> pool;
    // Reserve up front: the references below must survive the emplace_backs
    // (a vector reallocation would dangle every earlier BenchWeight&).
    pool.reserve(pool.size() + 8);
    const auto add_w =
        [&](int out_dim, int in_dim, unsigned seed, const char* tag) -> BenchWeight& {
        auto& w = pool.emplace_back(HostBuf::alloc({out_dim, in_dim}, DType::kQ8_0),
                                    std::string(tag) + std::to_string(pool.size()));
        fill_q8_0(w.buf, out_dim, in_dim, seed);
        return w;
    };
    BenchWeight& wq = add_w(heads * hd, hidden, 1, "dl_q");
    BenchWeight& wk = add_w(kv_heads * hd, hidden, 2, "dl_k");
    BenchWeight& wv = add_w(kv_heads * hd, hidden, 3, "dl_v");
    BenchWeight& wo = add_w(hidden, heads * hd, 4, "dl_o");
    BenchWeight& wg = add_w(inter, hidden, 5, "dl_gate");
    BenchWeight& wu = add_w(inter, hidden, 6, "dl_up");
    BenchWeight& wd = add_w(hidden, inter, 7, "dl_down");

    {
        std::vector<TensorView> views = {wq.buf.view,
                                         wk.buf.view,
                                         wv.buf.view,
                                         wo.buf.view,
                                         wg.buf.view,
                                         wu.buf.view,
                                         wd.buf.view};
        std::vector<std::string_view> names = {
            wq.name, wk.name, wv.name, wo.name, wg.name, wu.name, wd.name};
        if (!backend.ImportWeights(views, names).ok()) {
            std::fprintf(stderr, "decode_layer: import failed\n");
            return;
        }
    }

    auto attn_norm = HostBuf::alloc({hidden}, DType::kF32);
    auto mlp_norm = HostBuf::alloc({hidden}, DType::kF32);
    auto x_hidden = HostBuf::alloc({1, hidden}, DType::kF32);
    auto norm_out = HostBuf::alloc({1, hidden}, DType::kF32);
    auto q = HostBuf::alloc({1, heads * hd}, DType::kF32);
    auto k = HostBuf::alloc({1, kv_heads * hd}, DType::kF32);
    auto v = HostBuf::alloc({1, kv_heads * hd}, DType::kF32);
    auto attn_ctx = HostBuf::alloc({1, heads * hd}, DType::kF32);
    auto proj = HostBuf::alloc({1, hidden}, DType::kF32);
    auto mlp_out = HostBuf::alloc({1, hidden}, DType::kF32);
    auto gate = HostBuf::alloc({1, inter}, DType::kF32);
    auto up = HostBuf::alloc({1, inter}, DType::kF32);
    auto act = HostBuf::alloc({1, inter}, DType::kF32);
    auto down = HostBuf::alloc({1, hidden}, DType::kF32);
    attn_norm.fill_random(11);
    mlp_norm.fill_random(12);
    x_hidden.fill_random(13);

    auto q_r = q.view.reshape({1, heads, hd}).value();
    auto k_r = k.view.reshape({1, kv_heads, hd}).value();
    auto v_r = v.view.reshape({1, kv_heads, hd}).value();

    RopeConfig rope_cfg{.head_dim = hd, .freq_base = 10000.0f};
    AttentionConfig attn_cfg{
        .num_heads = heads,
        .num_kv_heads = kv_heads,
        .head_dim = hd,
        .scale = 1.0f / std::sqrt(static_cast<float>(hd)),
    };

    // One KV cache per layer, like the engine: the attention number only
    // predicts decode when every rep touches a DIFFERENT cache. Repeating the
    // same cache keeps it warm in the SLC and flatters the kernel that reads
    // the most bytes (the plain decode kernel re-reads KV once per query
    // head), which is how the isolated single-cache bench ended up
    // recommending the wrong crossover length.
    backend.ConfigureDeviceKV(kLayers, kv_heads, hd, seq_len + 8);
    {
        auto keys = HostBuf::alloc({seq_len, kv_heads, hd}, DType::kF32);
        auto values = HostBuf::alloc({seq_len, kv_heads, hd}, DType::kF32);
        keys.fill_random(21);
        values.fill_random(22);
        for (int l = 0; l < kLayers; ++l) {
            backend.AppendKV(l, keys.view, values.view, 0);
        }
        sync_backend(backend);
    }

    // The op sequence of TransformerLayer::Forward, in order.
    const std::array<const char*, 11> op_names = {"attn_norm",
                                                  "qkv_fused",
                                                  "rope",
                                                  "append_kv",
                                                  "attention",
                                                  "o_proj",
                                                  "resid_norm",
                                                  "gate_up_fused",
                                                  "swiglu",
                                                  "down_proj",
                                                  "resid_add"};
    const auto op = [&](int which, int layer) -> Status {
        switch (which) {
            case 0:
                return backend.RmsNorm(norm_out.view, x_hidden.view, attn_norm.view, 1e-5f);
            case 1: {
                std::array<TensorView, 3> outs = {q.view, k.view, v.view};
                std::array<std::string_view, 3> names = {wq.name, wk.name, wv.name};
                return backend.MatMulFused(outs, norm_out.view, names);
            }
            case 2:
                return backend.RoPE(q_r, k_r, seq_len - 1, rope_cfg);
            case 3:
                return backend.AppendKV(layer, k_r, v_r, seq_len - 1);
            case 4:
                return backend.AttentionKV(attn_ctx.view, q_r, layer, seq_len, attn_cfg);
            case 5:
                return backend.MatMul(proj.view, attn_ctx.view, wo.name);
            case 6:
                return backend.RmsNormAdd(
                    mlp_out.view, x_hidden.view, proj.view, mlp_norm.view, 1e-5f);
            case 7: {
                std::array<TensorView, 2> outs = {gate.view, up.view};
                std::array<std::string_view, 2> names = {wg.name, wu.name};
                return backend.MatMulFused(outs, mlp_out.view, names);
            }
            case 8:
                return backend.SwiGLU(act.view, gate.view, up.view);
            case 9:
                return backend.MatMul(down.view, act.view, wd.name);
            default:
                return backend.AddInPlace(x_hidden.view, down.view);
        }
    };

    std::printf("# decode layer (hidden=%d heads=%d kv=%d hd=%d inter=%d), chained\n",
                hidden,
                heads,
                kv_heads,
                hd,
                inter);
    double sum = 0.0;
    for (int i = 0; i < static_cast<int>(op_names.size()); ++i) {
        const double ms = bench_ms(
                              [&] {
                                  for (int r = 0; r < kReps; ++r) {
                                      if (auto s = op(i, r % kLayers); !s.ok()) {
                                          std::fprintf(stderr,
                                                       "decode_layer %s failed: %s\n",
                                                       op_names[static_cast<size_t>(i)],
                                                       s.message.c_str());
                                      }
                                  }
                                  sync_backend(backend);
                              },
                              20) /
                          kReps;
        sum += ms;
        std::printf("  %-16s %8.4f ms\n", op_names[static_cast<size_t>(i)], ms);
    }

    const double layer_ms =
        bench_ms(
            [&] {
                for (int l = 0; l < kLayers; ++l) {
                    for (int i = 0; i < static_cast<int>(op_names.size()); ++i) {
                        (void)op(i, l);
                    }
                }
                sync_backend(backend);
            },
            20) /
        kLayers;

    const double weight_bytes = gemv_bytes(heads * hd, hidden, DType::kQ8_0) +
                                2.0 * gemv_bytes(kv_heads * hd, hidden, DType::kQ8_0) +
                                gemv_bytes(hidden, heads * hd, DType::kQ8_0) +
                                2.0 * gemv_bytes(inter, hidden, DType::kQ8_0) +
                                gemv_bytes(hidden, inter, DType::kQ8_0);
    std::printf("  %-16s %8.4f ms  (sum of the ops above)\n", "sum", sum);
    std::printf("decode_layer seq=%-5d : %8.4f ms/layer  %8.3f ms/token  %7.1f GB/s weights\n",
                seq_len,
                layer_ms,
                layer_ms * kLayers,
                weight_bytes / (layer_ms / 1e3) / 1e9);
}

void bench_gemv_q4_0(Backend& backend, int out_dim, int in_dim) {
    static std::vector<BenchWeight> pool;
    auto& w = pool.emplace_back(HostBuf::alloc({out_dim, in_dim}, DType::kQ4_0),
                                "w" + std::to_string(pool.size()));
    auto x = HostBuf::alloc({1, in_dim}, DType::kF32);
    auto out = HostBuf::alloc({1, out_dim}, DType::kF32);
    x.fill_random(1);

    // Fill with a deterministic quantized pattern (ggml Q4_0 block layout).
    const int64_t num_blocks = static_cast<int64_t>(out_dim) * in_dim / kQ4_0BlockSize;
    std::mt19937 rng(7);
    std::uniform_real_distribution<float> dist(-1.0f, 1.0f);
    for (int64_t blk = 0; blk < num_blocks; ++blk) {
        float max_abs = 0.0f;
        float vals[32];
        for (int j = 0; j < 32; ++j) {
            vals[j] = dist(rng);
            max_abs = std::max(max_abs, std::abs(vals[j]));
        }
        const float scale = max_abs / -8.0f;
        auto* bytes = static_cast<uint8_t*>(w.buf.view.data()) + blk * 18;
        const uint16_t scale_bits = fp32_to_fp16(scale);
        std::memcpy(bytes, &scale_bits, 2);
        for (int j = 0; j < 16; ++j) {
            const int q0 = std::max(-8, std::min(7, static_cast<int>(std::round(vals[j] / scale))));
            const int q1 =
                std::max(-8, std::min(7, static_cast<int>(std::round(vals[j + 16] / scale))));
            bytes[2 + j] = static_cast<uint8_t>((q0 + 8) | ((q1 + 8) << 4));
        }
    }

    std::array names = {std::string_view{w.name}};
    std::array<TensorView, 1> views = {w.buf.view};
    if (!backend.ImportWeights(views, names).ok()) {
        std::fprintf(stderr, "gemv q4_0: import failed\n");
        return;
    }

    const double ms = bench_ms(
        [&] {
            auto s = backend.MatMul(out.view, x.view, w.name);
            if (!s.ok())
                std::fprintf(stderr, "gemv q4_0 failed: %s\n", s.message.c_str());
            sync_backend(backend);
        },
        50);

    // Chained version amortizes the per-op commit+wait round trip.
    constexpr int kReps = 64;
    const double chain_ms =
        bench_ms(
            [&] {
                for (int r = 0; r < kReps; ++r) {
                    auto s = backend.MatMul(out.view, x.view, w.name);
                    if (!s.ok())
                        std::fprintf(stderr, "gemv q4_0 chain failed: %s\n", s.message.c_str());
                }
                sync_backend(backend);
            },
            20) /
        kReps;

    const double bytes = gemv_bytes(out_dim, in_dim, DType::kQ4_0);
    std::printf("gemv q4_0 %5d x %-6d : %9.3f ms  %8.1f GB/s   (chained: %9.3f ms, %8.1f GB/s)\n",
                out_dim,
                in_dim,
                ms,
                bytes / (ms / 1e3) / 1e9,
                chain_ms,
                bytes / (chain_ms / 1e3) / 1e9);
}

// Attention

void bench_attention(Backend& backend, int seq_len, int num_heads, int num_kv_heads, int head_dim) {
    auto q = HostBuf::alloc({1, num_heads, head_dim}, DType::kF32);
    auto keys = HostBuf::alloc({seq_len, num_kv_heads, head_dim}, DType::kF32);
    auto values = HostBuf::alloc({seq_len, num_kv_heads, head_dim}, DType::kF32);
    auto out = HostBuf::alloc({1, num_heads * head_dim}, DType::kF32);
    q.fill_random(1);
    keys.fill_random(2);
    values.fill_random(3);

    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };

    double ms;
    if (backend.HasDeviceKV()) {
        // Device KV path: configure, populate, then benchmark AttentionKV.
        backend.ConfigureDeviceKV(1, num_kv_heads, head_dim, seq_len);
        // Append all KV entries (outside the timed loop).
        for (int s = 0; s < seq_len; ++s) {
            // Slice one token's K/V from the full buffers.
            TensorView k_slice(static_cast<char*>(keys.view.data()) +
                                   s * num_kv_heads * head_dim * sizeof(float),
                               DType::kF32,
                               Shape({1, num_kv_heads, head_dim}));
            TensorView v_slice(static_cast<char*>(values.view.data()) +
                                   s * num_kv_heads * head_dim * sizeof(float),
                               DType::kF32,
                               Shape({1, num_kv_heads, head_dim}));
            backend.AppendKV(0, k_slice, v_slice, s);
        }
        sync_backend(backend);

        ms = bench_ms(
            [&] {
                auto s = backend.AttentionKV(out.view, q.view, 0, seq_len, cfg);
                if (!s.ok())
                    std::fprintf(stderr, "attention_kv failed: %s\n", s.message.c_str());
                sync_backend(backend);
            },
            20);
    } else {
        // Host KV path (CPU fallback).
        KVCacheView kv{
            .keys = keys.view.data(),
            .values = values.view.data(),
            .seq_len = seq_len,
            .num_kv_heads = num_kv_heads,
            .head_dim = head_dim,
            .dtype = DType::kF32,
        };
        ms = bench_ms(
            [&] {
                auto s = backend.Attention(out.view, q.view, kv, cfg);
                if (!s.ok())
                    std::fprintf(stderr, "attention failed: %s\n", s.message.c_str());
                sync_backend(backend);
            },
            20);
    }

    // FLOPs: QK (seq*seq per head) + PV (seq*seq per head), x2 for MACs.
    const double flops = 2.0 * static_cast<double>(seq_len) * static_cast<double>(num_heads) *
                         (2.0 * static_cast<double>(head_dim) * seq_len);
    std::printf("attention %6d : %9.3f ms  %7.1f GFLOP/s\n", seq_len, ms, flops / (ms / 1e3) / 1e9);
}

// Causal prefill attention over a device KV cache (AttentionPrefillKV): the
// `rows` query rows sit at positions [ctx, ctx + rows) and row i attends to
// the first ctx + i + 1 entries. The engine feeds the prompt in chunks of 256
// rows over a growing cache, so both the cold-cache (rows == ctx) and the
// late-chunk (rows << ctx) shapes matter.
void bench_attention_prefill(Backend& backend,
                             int ctx,
                             int rows,
                             int num_heads,
                             int num_kv_heads,
                             int head_dim,
                             int capacity = 0) {
    const int total = ctx + rows;
    auto q = HostBuf::alloc({rows, num_heads, head_dim}, DType::kF32);
    auto keys = HostBuf::alloc({total, num_kv_heads, head_dim}, DType::kF32);
    auto values = HostBuf::alloc({total, num_kv_heads, head_dim}, DType::kF32);
    auto out = HostBuf::alloc({rows, num_heads * head_dim}, DType::kF32);
    q.fill_random(1);
    keys.fill_random(2);
    values.fill_random(3);

    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };
    backend.ConfigureDeviceKV(1, num_kv_heads, head_dim, capacity > total ? capacity : total);
    backend.AppendKV(0, keys.view, values.view, 0);
    sync_backend(backend);

    const double ms = bench_ms(
        [&] {
            auto s = backend.AttentionPrefillKV(out.view, q.view, 0, ctx + 1, cfg);
            if (!s.ok())
                std::fprintf(stderr, "attention_prefill failed: %s\n", s.message.c_str());
            sync_backend(backend);
        },
        10);

    // Scored pairs: sum over the rows of their causal prefix length.
    const double pairs = static_cast<double>(rows) *
                         (static_cast<double>(ctx) + 0.5 * (static_cast<double>(rows) + 1.0));
    const double flops = 4.0 * pairs * static_cast<double>(num_heads) * head_dim;
    std::printf(
        "attn_prefill ctx=%-5d rows=%-5d h=%-3d kvh=%-2d hd=%-3d : %9.3f ms  %7.2f TFLOP/s\n",
        ctx,
        rows,
        num_heads,
        num_kv_heads,
        head_dim,
        ms,
        flops / (ms / 1e3) / 1e12);
}

// The engine's real pattern: `layers` KV caches, one AttentionPrefillKV each
// per chunk. Cycling over distinct per-layer caches makes the working set
// layers x ctx x kv_heads x head_dim x 4 B x 2, which is what decides whether
// the K/V reads stay cache-resident.
void bench_attention_prefill_layers(Backend& backend,
                                    int layers,
                                    int ctx,
                                    int rows,
                                    int num_heads,
                                    int num_kv_heads,
                                    int head_dim) {
    const int total = ctx + rows;
    auto q = HostBuf::alloc({rows, num_heads, head_dim}, DType::kF32);
    auto keys = HostBuf::alloc({total, num_kv_heads, head_dim}, DType::kF32);
    auto values = HostBuf::alloc({total, num_kv_heads, head_dim}, DType::kF32);
    auto out = HostBuf::alloc({rows, num_heads * head_dim}, DType::kF32);
    q.fill_random(1);
    keys.fill_random(2);
    values.fill_random(3);

    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };
    backend.ConfigureDeviceKV(layers, num_kv_heads, head_dim, total);
    for (int l = 0; l < layers; ++l) {
        backend.AppendKV(l, keys.view, values.view, 0);
    }
    sync_backend(backend);

    const double ms = bench_ms(
        [&] {
            for (int l = 0; l < layers; ++l) {
                auto s = backend.AttentionPrefillKV(out.view, q.view, l, ctx + 1, cfg);
                if (!s.ok())
                    std::fprintf(stderr, "attention_prefill failed: %s\n", s.message.c_str());
            }
            sync_backend(backend);
        },
        10);

    const double pairs = static_cast<double>(rows) *
                         (static_cast<double>(ctx) + 0.5 * (static_cast<double>(rows) + 1.0));
    const double flops = 4.0 * pairs * static_cast<double>(num_heads) * head_dim * layers;
    std::printf("attn_prefill_layers L=%-3d ctx=%-5d rows=%-4d : %9.3f ms/pass  %7.2f TFLOP/s\n",
                layers,
                ctx,
                rows,
                ms,
                flops / (ms / 1e3) / 1e12);
}

// Batched GEMM (prefill MatMul path) at PaddleOCR-VL vision shapes.
// weight [out_dim, in_dim] f16 (mmproj bf16 weights import as f16).

void bench_gemm_f16(Backend& backend, int batch, int out_dim, int in_dim) {
    static std::vector<BenchWeight> pool;
    auto& w = pool.emplace_back(HostBuf::alloc({out_dim, in_dim}, DType::kF16),
                                "g" + std::to_string(pool.size()));
    auto x = HostBuf::alloc({batch, in_dim}, DType::kF32);
    auto out = HostBuf::alloc({batch, out_dim}, DType::kF32);
    x.fill_random(1);
    // Deterministic f16 weights via f32 -> f16 conversion.
    {
        std::mt19937 rng(2);
        std::uniform_real_distribution<float> dist(-1.0f, 1.0f);
        auto* dst = static_cast<uint16_t*>(w.buf.view.data());
        const int64_t n = static_cast<int64_t>(out_dim) * in_dim;
        for (int64_t i = 0; i < n; ++i) {
            dst[static_cast<size_t>(i)] = fp32_to_fp16(dist(rng));
        }
    }

    std::array names = {std::string_view{w.name}};
    std::array<TensorView, 1> views = {w.buf.view};
    if (!backend.ImportWeights(views, names).ok()) {
        std::fprintf(stderr, "gemm f16: import failed\n");
        return;
    }

    const double ms = bench_ms(
        [&] {
            auto s = backend.MatMul(out.view, x.view, w.name);
            if (!s.ok())
                std::fprintf(stderr, "gemm f16 failed: %s\n", s.message.c_str());
            sync_backend(backend);
        },
        20);

    const double flops = 2.0 * static_cast<double>(batch) * out_dim * static_cast<double>(in_dim);
    std::printf("gemm f16  %5d x %5d x %-6d : %9.3f ms  %8.2f TFLOP/s\n",
                batch,
                out_dim,
                in_dim,
                ms,
                flops / (ms / 1e3) / 1e12);
}

// Vision bidirectional attention (AttentionFull path) at PaddleOCR-VL dims.

void bench_attention_full(Backend& backend, int n, int num_heads, int head_dim) {
    auto q = HostBuf::alloc({n, num_heads, head_dim}, DType::kF32);
    auto k = HostBuf::alloc({n, num_heads, head_dim}, DType::kF32);
    auto v = HostBuf::alloc({n, num_heads, head_dim}, DType::kF32);
    auto out = HostBuf::alloc({n, num_heads * head_dim}, DType::kF32);
    q.fill_random(1);
    k.fill_random(2);
    v.fill_random(3);

    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };

    const double ms = bench_ms(
        [&] {
            auto s = backend.AttentionFull(out.view, q.view, k.view, v.view, cfg);
            if (!s.ok())
                std::fprintf(stderr, "attention_full failed: %s\n", s.message.c_str());
            sync_backend(backend);
        },
        20);

    // FLOPs: QK^T (n*n*hd) + PV (n*n*hd) per head, x2 for MACs.
    const double flops =
        4.0 * static_cast<double>(num_heads) * static_cast<double>(n) * n * head_dim;
    std::printf("attn_full n=%-6d h=%-3d hd=%-4d : %9.3f ms  %8.2f TFLOP/s\n",
                n,
                num_heads,
                head_dim,
                ms,
                flops / (ms / 1e3) / 1e12);
}

} // namespace

int main(int argc, char** argv) {
    bool use_metal = false;
    std::string only;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--backend") == 0 && i + 1 < argc) {
            use_metal = std::strcmp(argv[++i], "metal") == 0;
        } else if (std::strcmp(argv[i], "--only") == 0 && i + 1 < argc) {
            only = argv[++i];
        } else if (std::strcmp(argv[i], "-h") == 0 || std::strcmp(argv[i], "--help") == 0) {
            std::printf("usage: %s [--backend cpu|metal] [--only <section-substring>]\n", argv[0]);
            return 0;
        }
    }

    // Section filter: `--only attn_prefill` keeps the ~100 s full sweep down to
    // the one group being A/B'd.
    const auto want = [&only](const char* name) {
        return only.empty() || std::string(name).find(only) != std::string::npos;
    };

    std::unique_ptr<Backend> backend;
#if defined(__APPLE__)
    if (use_metal) {
        backend = std::make_unique<MetalBackend>();
    } else {
        backend = std::make_unique<CpuBackend>();
    }
#else
    if (use_metal) {
        std::fprintf(stderr, "error: --backend metal requires macOS\n");
        return 1;
    }
    backend = std::make_unique<CpuBackend>();
#endif

    std::printf("# mllm bench_ops  backend=%s commit=%s\n",
                use_metal ? "metal" : "cpu",
                bench::git_commit().c_str());
    if (want("rmsnorm")) {
        std::printf("# rmsnorm hidden sizes (SPEC 13.2)\n");
        for (int h : {1024, 2048, 4096, 8192}) {
            bench_rmsnorm(*backend, h);
        }
    }
    if (want("gemv_f32")) {
        std::printf("# gemv f32 (out x in, LLaMA-like decode dims)\n");
        for (auto [o, i] : std::vector<std::pair<int, int>>{
                 {4096, 4096}, {11008, 4096}, {4096, 11008}, {32000, 4096}}) {
            bench_gemv_f32(*backend, o, i);
        }
    }
    if (want("gemv_f16")) {
        std::printf("# gemv f16 qwen3-0.6B / PaddleOCR-VL decode shapes\n");
        for (auto [o, i] : std::vector<std::pair<int, int>>{{2048, 1024},
                                                            {1024, 1024},
                                                            {1024, 2048},
                                                            {3072, 1024},
                                                            {1024, 3072},
                                                            {103424, 1024}}) {
            bench_gemv_f16(*backend, o, i);
        }
    }
    if (want("gemv_q8")) {
        std::printf("# gemv q8_0 fused dequant (metal decode path)\n");
        for (auto [o, i] : std::vector<std::pair<int, int>>{
                 {4096, 4096}, {11008, 4096}, {4096, 11008}, {32000, 4096}}) {
            bench_gemv_q8_0(*backend, o, i);
        }
        std::printf("# gemv q8_0 qwen3-0.6B decode shapes (q/k,v/o/gate,up/down/lm_head)\n");
        for (auto [o, i] : std::vector<std::pair<int, int>>{{2048, 1024},
                                                            {1024, 1024},
                                                            {1024, 2048},
                                                            {3072, 1024},
                                                            {1024, 3072},
                                                            {151936, 1024}}) {
            bench_gemv_q8_0(*backend, o, i);
        }
    }
    if (want("gemv_q4")) {
        std::printf("# gemv q4_0 fused dequant (same decode shapes as q8_0)\n");
        for (auto [o, i] : std::vector<std::pair<int, int>>{
                 {4096, 4096}, {11008, 4096}, {4096, 11008}, {32000, 4096}}) {
            bench_gemv_q4_0(*backend, o, i);
        }
        std::printf("# gemv q4_0 qwen3-0.6B decode shapes\n");
        for (auto [o, i] : std::vector<std::pair<int, int>>{{2048, 1024},
                                                            {1024, 1024},
                                                            {1024, 2048},
                                                            {3072, 1024},
                                                            {1024, 3072},
                                                            {151936, 1024}}) {
            bench_gemv_q4_0(*backend, o, i);
        }
    }
    if (want("append_kv")) {
        std::printf("# AppendKV copy (prefill chunk shapes)\n");
        for (int rows : {1, 64, 256, 869}) {
            bench_append_kv(*backend, rows, 2, 128);
        }
    }
    if (want("decode_layer")) {
        std::printf("# one decode layer chained (predicts end-to-end tok/s)\n");
        for (int seq : {1, 64, 256, 512, 870, 1024, 1536, 2048, 4096}) {
            bench_decode_layer(*backend, seq);
        }
    }
    if (want("attn_decode")) {
        std::printf("# attention seq lengths (32 heads, 8 kv heads, head_dim 128)\n");
        for (int seq : {128, 512, 2048, 4096}) {
            bench_attention(*backend, seq, 32, 8, 128);
        }
    }
    if (want("gemm_vision")) {
        std::printf(
            "# gemm f16 batched (PaddleOCR-VL vision shapes: qkv/o, mlp, patch_embd, proj)\n");
        for (auto [b, o, i] : std::vector<std::tuple<int, int, int>>{{3456, 1152, 1152},
                                                                     {3456, 4304, 1152},
                                                                     {3456, 1152, 4304},
                                                                     {3456, 1152, 588},
                                                                     {864, 4608, 4608},
                                                                     {864, 1024, 4608},
                                                                     {768, 1152, 1152},
                                                                     {768, 4304, 1152}}) {
            bench_gemm_f16(*backend, b, o, i);
        }
    }
    if (want("gemm_prefill")) {
        std::printf(
            "# gemm f16 batched (PaddleOCR-VL LM prefill shapes: qkv / o / gate-up / down)\n");
        for (auto [b, o, i] : std::vector<std::tuple<int, int, int>>{{256, 2048, 1024},
                                                                     {256, 256, 1024},
                                                                     {256, 1024, 2048},
                                                                     {256, 3072, 1024},
                                                                     {256, 6144, 1024},
                                                                     {256, 1024, 3072},
                                                                     {1024, 2048, 1024},
                                                                     {1024, 6144, 1024},
                                                                     {1024, 1024, 3072}}) {
            bench_gemm_f16(*backend, b, o, i);
        }
    }
    if (want("attn_full")) {
        std::printf("# attention_full vision dims (16 heads, head_dim 72)\n");
        for (int n : {768, 3456}) {
            bench_attention_full(*backend, n, 16, 72);
        }
    }
    if (want("attn_prefill")) {
        std::printf("# causal prefill attention (PaddleOCR-VL LM: 16 heads, 2 kv, hd 128)\n");
        for (int n : {256, 1024, 2048, 4096}) {
            bench_attention_prefill(*backend, 0, n, 16, 2, 128);
        }
        std::printf("# ... and the shape the engine actually issues: 256-row chunks over a "
                    "growing cache\n");
        for (int ctx : {0, 1024, 2048, 4096}) {
            bench_attention_prefill(*backend, ctx, 256, 16, 2, 128);
        }
        std::printf("# ... with the engine's 8192-entry KV capacity (cache footprint 2x)\n");
        for (int ctx : {1024, 4096}) {
            bench_attention_prefill(*backend, ctx, 256, 16, 2, 128, 8192);
        }
        std::printf("# head_dim sweep (register pressure of the fused causal kernel)\n");
        for (int hd : {32, 64, 96, 128}) {
            bench_attention_prefill(*backend, 2048, 256, 16, 2, hd);
        }
        std::printf("# ... and cycling over 18 per-layer KV caches like the engine does\n");
        for (int ctx : {1024, 4096}) {
            bench_attention_prefill_layers(*backend, 18, ctx, 256, 16, 2, 128);
        }
    }

    return 0;
}
