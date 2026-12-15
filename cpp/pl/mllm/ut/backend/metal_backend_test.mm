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


// Metal backend parity tests: run identical inputs through CpuBackend and
// MetalBackend and require near-identical outputs. These are the CPU-reference
// correctness gates required by SPEC §5.2 / §5.3.

#import <Metal/Metal.h>

#include <cmath>
#include <cstring>
#include <random>
#include <vector>

#include "cpp/pl/mllm/backend/cpu/cpu_backend.h"
#include "cpp/pl/mllm/backend/metal/metal_backend.h"
#include "cpp/pl/mllm/core/buffer.h"
#include "cpp/pl/mllm/core/dtype.h"
#include "cpp/pl/mllm/core/tensor.h"
#include "gtest/gtest.h"

namespace pl::mllm {
namespace {

// Test helpers

struct HostTensor {
    OwnedBuffer buf;
    TensorView view;

    static HostTensor alloc(std::initializer_list<int64_t> dims, DType dtype) {
        Shape shape(dims);
        int64_t numel = shape.numel();
        size_t bytes = dtype_nbytes(dtype, numel);
        EXPECT_GT(bytes, 0u);
        auto buf = OwnedBuffer::AllocateCpu(bytes, 64).value();
        std::memset(buf.data(), 0, bytes);
        TensorView view(buf.data(), dtype, shape);
        return {std::move(buf), view};
    }

    static HostTensor alloc_q8_0(std::initializer_list<int64_t> dims) {
        Shape shape(dims);
        int64_t numel = shape.numel();
        EXPECT_EQ(numel % kQ8_0BlockSize, 0);
        size_t bytes = dtype_nbytes(DType::kQ8_0, numel);
        auto buf = OwnedBuffer::AllocateCpu(bytes, 64).value();
        std::memset(buf.data(), 0, bytes);
        TensorView view(buf.data(), DType::kQ8_0, shape);
        return {std::move(buf), view};
    }

    static HostTensor alloc_q4_0(std::initializer_list<int64_t> dims) {
        Shape shape(dims);
        int64_t numel = shape.numel();
        EXPECT_EQ(numel % kQ4_0BlockSize, 0);
        size_t bytes = dtype_nbytes(DType::kQ4_0, numel);
        auto buf = OwnedBuffer::AllocateCpu(bytes, 64).value();
        std::memset(buf.data(), 0, bytes);
        TensorView view(buf.data(), DType::kQ4_0, shape);
        return {std::move(buf), view};
    }
};

// Skip the enclosing test when no Metal device is available (e.g. CI without
// a GPU). Runs before any backend construction.
#define REQUIRE_METAL()                                                 \
    do {                                                                \
        @autoreleasepool {                                              \
            if (MTLCreateSystemDefaultDevice() == nil) {                \
                GTEST_SKIP() << "no Metal device available";            \
            }                                                           \
        }                                                               \
    } while (0)

void fill_random(float* data, size_t n, unsigned seed) {
    std::mt19937 rng(seed);
    std::uniform_real_distribution<float> dist(-1.0f, 1.0f);
    for (size_t i = 0; i < n; ++i) {
        data[i] = dist(rng);
    }
}

void expect_close(const TensorView& cpu, const TensorView& gpu,
                  float abs_tol, float rel_tol) {
    ASSERT_EQ(cpu.shape(), gpu.shape());
    const int64_t n = cpu.shape().numel();
    for (int64_t i = 0; i < n; ++i) {
        const float a = cpu.data_as<float>()[static_cast<size_t>(i)];
        const float b = gpu.data_as<float>()[static_cast<size_t>(i)];
        EXPECT_NEAR(a, b, std::abs(b) * rel_tol + abs_tol)
            << "index " << i;
    }
}

// Whole-tensor parity check: relative L2 (Frobenius) error against the CPU
// reference, |a - b|_2 / |a|_2.
//
// expect_close's per-element abs/rel test is the wrong tool for the f16
// prefill GEMM. Its rounding error is dominated by the f16 quantization of the
// inputs, so the per-element error is an absolute quantity that grows with the
// reduction length in_dim while the output magnitude only grows with
// sqrt(in_dim): at in_dim=1024 the error is ~0.012 regardless of whether the
// output element is 10.0 or 0.01. A relative tolerance is therefore
// meaningless for near-zero outputs and the check flips on whatever rounding
// a given GPU happens to pick (it is green on an M4 Pro and red on the CI
// runners, at a different index each run). The L2 error is scale-free and
// sits ~2.6e-4 for that same case, so a 1e-2 budget keeps a ~39x margin.
void expect_close_norm(const TensorView& cpu, const TensorView& gpu, float rel_tol) {
    ASSERT_EQ(cpu.shape(), gpu.shape());
    const int64_t n = cpu.shape().numel();
    double diff_sq = 0.0;
    double ref_sq = 0.0;
    for (int64_t i = 0; i < n; ++i) {
        const double a = cpu.data_as<float>()[static_cast<size_t>(i)];
        const double b = gpu.data_as<float>()[static_cast<size_t>(i)];
        diff_sq += (a - b) * (a - b);
        ref_sq += a * a;
    }
    const double rel = std::sqrt(diff_sq) / std::sqrt(ref_sq);
    EXPECT_LE(rel, rel_tol) << "relative L2 error over " << n << " elements";
}

struct Q8Block {
    uint16_t scale;
    int8_t qs[32];
};

// Q4_0 block (ggml layout): fp16 scale + 16 packed nibbles; low nibbles
// map to elements [0,16), high nibbles to [16,32).
struct Q4Block {
    uint16_t scale;
    uint8_t qs[16];
};
static_assert(sizeof(Q4Block) == kQ4_0TypeSize);

// Build a Q4_0 weight buffer from f32 data (block-aligned in_dim).
void fill_q4_0(HostTensor& w, const std::vector<float>& w_f32) {
    auto* blocks = static_cast<Q4Block*>(w.buf.data());
    const int64_t numel = w.view.shape().numel();
    const int64_t num_blocks = numel / kQ4_0BlockSize;
    for (int64_t blk = 0; blk < num_blocks; ++blk) {
        const float* src = w_f32.data() + blk * 32;
        float max_abs = 0.0f;
        for (int j = 0; j < 32; ++j) {
            max_abs = std::max(max_abs, std::abs(src[j]));
        }
        const float scale = max_abs >= 1e-8f ? max_abs / -8.0f : 1.0f;
        Q4Block& b = blocks[static_cast<size_t>(blk)];
        b.scale = fp32_to_fp16(scale);
        for (int j = 0; j < 16; ++j) {
            const int q0 = std::max(-8, std::min(7, static_cast<int>(std::round(src[j] / scale))));
            const int q1 =
                std::max(-8, std::min(7, static_cast<int>(std::round(src[j + 16] / scale))));
            b.qs[j] = static_cast<uint8_t>((q0 + 8) | ((q1 + 8) << 4));
        }
    }
}

// Build a Q8_0 weight buffer from f32 data (block-aligned in_dim).
void fill_q8_0(HostTensor& w, const std::vector<float>& w_f32) {
    auto* blocks = static_cast<Q8Block*>(w.buf.data());
    const int64_t numel = w.view.shape().numel();
    const int64_t num_blocks = numel / kQ8_0BlockSize;
    for (int64_t blk = 0; blk < num_blocks; ++blk) {
        float max_abs = 0.0f;
        for (int j = 0; j < 32; ++j) {
            max_abs = std::max(max_abs, std::abs(w_f32[static_cast<size_t>(blk * 32 + j)]));
        }
        const float scale = max_abs / 127.0f;
        blocks[static_cast<size_t>(blk)].scale = fp32_to_fp16(scale);
        for (int j = 0; j < 32; ++j) {
            const int q = static_cast<int>(std::round(
                w_f32[static_cast<size_t>(blk * 32 + j)] / scale));
            blocks[static_cast<size_t>(blk)].qs[j] =
                static_cast<int8_t>(std::max(-128, std::min(127, q)));
        }
    }
}

// MatMul parity

TEST(MetalParityTest, MatMulF32Weight) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 16, out_dim = 8;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc({out_dim, in_dim}, DType::kF32);
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 1);
    fill_random(w.view.data_as<float>(), out_dim * in_dim, 2);

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-4f, 1e-4f);
}

TEST(MetalParityTest, MatMulF16Weight) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 16, out_dim = 8;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc({out_dim, in_dim}, DType::kF16);
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 3);

    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 4);
    auto* wh = w.view.data_as<uint16_t>();
    for (size_t i = 0; i < w_f32.size(); ++i) {
        wh[i] = fp32_to_fp16(w_f32[i]);
    }

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    // MPS f32 math vs CPU: small fp16 weight quantization is identical (both
    // dequantize to f32), so tight tolerance holds.
    expect_close(out_cpu.view, out_gpu.view, 1e-4f, 1e-4f);
}

TEST(MetalParityTest, MatMulQ8_0Weight) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 32, out_dim = 8;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc_q8_0({out_dim, in_dim});
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 5);

    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 6);
    fill_q8_0(w, w_f32);

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    // Both dequantize Q8_0 identically to f32 before the MAC, so parity is
    // exact modulo f32 rounding in MPS vs scalar CPU.
    expect_close(out_cpu.view, out_gpu.view, 1e-3f, 1e-3f);
}

// MatMul parity at real-model dimensions (Qwen3-0.6B-like: hidden=1024,
// intermediate=3072, vocab=151936). Stresses the split-K GEMV with large
// output dimensions and validates accumulation correctness at scale.

TEST(MetalParityTest, MatMulF32WeightRealDims) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 1024, out_dim = 1024;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc({out_dim, in_dim}, DType::kF32);
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 31);
    fill_random(w.view.data_as<float>(), out_dim * in_dim, 32);

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-3f, 1e-3f);
}

TEST(MetalParityTest, MatMulF16WeightRealDims) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 1024, out_dim = 1024;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc({out_dim, in_dim}, DType::kF16);
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 33);

    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 34);
    auto* wh = w.view.data_as<uint16_t>();
    for (size_t i = 0; i < w_f32.size(); ++i) {
        wh[i] = fp32_to_fp16(w_f32[i]);
    }

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-2f, 1e-2f);
}

TEST(MetalParityTest, MatMulQ4_0Weight) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 64, out_dim = 8;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc_q4_0({out_dim, in_dim});
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 101);

    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 102);
    fill_q4_0(w, w_f32);

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    // Both dequantize Q4_0 identically before the MAC; parity is exact
    // modulo f32 accumulation order.
    expect_close(out_cpu.view, out_gpu.view, 1e-3f, 1e-3f);
}

TEST(MetalParityTest, MatMulQ8_0WeightRealDims) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 1024, out_dim = 1024;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc_q8_0({out_dim, in_dim});
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 35);

    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 36);
    fill_q8_0(w, w_f32);

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1.0f, 1e-2f);
}

// Fused MatMul parity: 3 weights (Q/K/V pattern), f32

TEST(MetalParityTest, MatMulFused3F32) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 1024;
    const int out0 = 1024, out1 = 256, out2 = 256; // Q/K/V dims
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w0 = HostTensor::alloc({out0, in_dim}, DType::kF32);
    auto w1 = HostTensor::alloc({out1, in_dim}, DType::kF32);
    auto w2 = HostTensor::alloc({out2, in_dim}, DType::kF32);
    auto o0_cpu = HostTensor::alloc({batch, out0}, DType::kF32);
    auto o1_cpu = HostTensor::alloc({batch, out1}, DType::kF32);
    auto o2_cpu = HostTensor::alloc({batch, out2}, DType::kF32);
    auto o0_gpu = HostTensor::alloc({batch, out0}, DType::kF32);
    auto o1_gpu = HostTensor::alloc({batch, out1}, DType::kF32);
    auto o2_gpu = HostTensor::alloc({batch, out2}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 41);
    fill_random(w0.view.data_as<float>(), out0 * in_dim, 42);
    fill_random(w1.view.data_as<float>(), out1 * in_dim, 43);
    fill_random(w2.view.data_as<float>(), out2 * in_dim, 44);

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}, std::string_view{"w1"}, std::string_view{"w2"}};
    std::array<TensorView, 3> views_cpu = {w0.view, w1.view, w2.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(o0_cpu.view, x.view, "w0").ok());
    ASSERT_TRUE(cpu.MatMul(o1_cpu.view, x.view, "w1").ok());
    ASSERT_TRUE(cpu.MatMul(o2_cpu.view, x.view, "w2").ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.ImportWeights(views_cpu, names_cpu).ok());
    std::array<TensorView, 3> fused_outs = {o0_gpu.view, o1_gpu.view, o2_gpu.view};
    ASSERT_TRUE(gpu.MatMulFused(fused_outs, x.view, names_cpu).ok());
    ASSERT_TRUE(gpu.SyncToHost(o0_gpu.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(o1_gpu.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(o2_gpu.view).ok());

    expect_close(o0_cpu.view, o0_gpu.view, 1e-3f, 1e-3f);
    expect_close(o1_cpu.view, o1_gpu.view, 1e-3f, 1e-3f);
    expect_close(o2_cpu.view, o2_gpu.view, 1e-3f, 1e-3f);
}

// Fused MatMul parity: 2 weights (gate/up pattern), f16

TEST(MetalParityTest, MatMulFused2F16) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 1024;
    const int out0 = 3072, out1 = 3072; // gate/up
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w0 = HostTensor::alloc({out0, in_dim}, DType::kF16);
    auto w1 = HostTensor::alloc({out1, in_dim}, DType::kF16);
    auto o0_cpu = HostTensor::alloc({batch, out0}, DType::kF32);
    auto o1_cpu = HostTensor::alloc({batch, out1}, DType::kF32);
    auto o0_gpu = HostTensor::alloc({batch, out0}, DType::kF32);
    auto o1_gpu = HostTensor::alloc({batch, out1}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 51);

    std::vector<float> w0_f32(static_cast<size_t>(out0) * in_dim);
    std::vector<float> w1_f32(static_cast<size_t>(out1) * in_dim);
    fill_random(w0_f32.data(), w0_f32.size(), 52);
    fill_random(w1_f32.data(), w1_f32.size(), 53);
    for (size_t i = 0; i < w0_f32.size(); ++i)
        w0.view.data_as<uint16_t>()[i] = fp32_to_fp16(w0_f32[i]);
    for (size_t i = 0; i < w1_f32.size(); ++i)
        w1.view.data_as<uint16_t>()[i] = fp32_to_fp16(w1_f32[i]);

    CpuBackend cpu;
    std::array names = {std::string_view{"w0"}, std::string_view{"w1"}};
    std::array<TensorView, 2> views = {w0.view, w1.view};
    ASSERT_TRUE(cpu.ImportWeights(views, names).ok());
    ASSERT_TRUE(cpu.MatMul(o0_cpu.view, x.view, "w0").ok());
    ASSERT_TRUE(cpu.MatMul(o1_cpu.view, x.view, "w1").ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.ImportWeights(views, names).ok());
    std::array<TensorView, 2> fused_outs = {o0_gpu.view, o1_gpu.view};
    ASSERT_TRUE(gpu.MatMulFused(fused_outs, x.view, names).ok());
    ASSERT_TRUE(gpu.SyncToHost(o0_gpu.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(o1_gpu.view).ok());

    expect_close(o0_cpu.view, o0_gpu.view, 1e-2f, 1e-2f);
    expect_close(o1_cpu.view, o1_gpu.view, 1e-2f, 1e-2f);
}

TEST(MetalParityTest, MatMulQ4_0WeightRealDims) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 1024, out_dim = 1024;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc_q4_0({out_dim, in_dim});
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 111);

    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 112);
    fill_q4_0(w, w_f32);

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1.0f, 1e-2f);
}

// Fused MatMul parity: 3 weights, Q8_0

TEST(MetalParityTest, MatMulFused3Q8_0) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 1024;
    const int out0 = 1024, out1 = 256, out2 = 256;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w0 = HostTensor::alloc_q8_0({out0, in_dim});
    auto w1 = HostTensor::alloc_q8_0({out1, in_dim});
    auto w2 = HostTensor::alloc_q8_0({out2, in_dim});
    auto o0_cpu = HostTensor::alloc({batch, out0}, DType::kF32);
    auto o1_cpu = HostTensor::alloc({batch, out1}, DType::kF32);
    auto o2_cpu = HostTensor::alloc({batch, out2}, DType::kF32);
    auto o0_gpu = HostTensor::alloc({batch, out0}, DType::kF32);
    auto o1_gpu = HostTensor::alloc({batch, out1}, DType::kF32);
    auto o2_gpu = HostTensor::alloc({batch, out2}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 61);

    std::vector<float> w0_f32(static_cast<size_t>(out0) * in_dim);
    std::vector<float> w1_f32(static_cast<size_t>(out1) * in_dim);
    std::vector<float> w2_f32(static_cast<size_t>(out2) * in_dim);
    fill_random(w0_f32.data(), w0_f32.size(), 62);
    fill_random(w1_f32.data(), w1_f32.size(), 63);
    fill_random(w2_f32.data(), w2_f32.size(), 64);
    fill_q8_0(w0, w0_f32);
    fill_q8_0(w1, w1_f32);
    fill_q8_0(w2, w2_f32);

    CpuBackend cpu;
    std::array names = {std::string_view{"w0"}, std::string_view{"w1"}, std::string_view{"w2"}};
    std::array<TensorView, 3> views = {w0.view, w1.view, w2.view};
    ASSERT_TRUE(cpu.ImportWeights(views, names).ok());
    ASSERT_TRUE(cpu.MatMul(o0_cpu.view, x.view, "w0").ok());
    ASSERT_TRUE(cpu.MatMul(o1_cpu.view, x.view, "w1").ok());
    ASSERT_TRUE(cpu.MatMul(o2_cpu.view, x.view, "w2").ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.ImportWeights(views, names).ok());
    std::array<TensorView, 3> fused_outs = {o0_gpu.view, o1_gpu.view, o2_gpu.view};
    ASSERT_TRUE(gpu.MatMulFused(fused_outs, x.view, names).ok());
    ASSERT_TRUE(gpu.SyncToHost(o0_gpu.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(o1_gpu.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(o2_gpu.view).ok());

    expect_close(o0_cpu.view, o0_gpu.view, 1.0f, 1e-2f);
    expect_close(o1_cpu.view, o1_gpu.view, 1.0f, 1e-2f);
    expect_close(o2_cpu.view, o2_gpu.view, 1.0f, 1e-2f);
}

TEST(MetalParityTest, MatMulFused3Q4_0) {
    REQUIRE_METAL();
    const int batch = 1, in_dim = 1024;
    const int out0 = 1024, out1 = 256, out2 = 256;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w0 = HostTensor::alloc_q4_0({out0, in_dim});
    auto w1 = HostTensor::alloc_q4_0({out1, in_dim});
    auto w2 = HostTensor::alloc_q4_0({out2, in_dim});
    auto o0_cpu = HostTensor::alloc({batch, out0}, DType::kF32);
    auto o1_cpu = HostTensor::alloc({batch, out1}, DType::kF32);
    auto o2_cpu = HostTensor::alloc({batch, out2}, DType::kF32);
    auto o0_gpu = HostTensor::alloc({batch, out0}, DType::kF32);
    auto o1_gpu = HostTensor::alloc({batch, out1}, DType::kF32);
    auto o2_gpu = HostTensor::alloc({batch, out2}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 121);

    std::vector<float> w0_f32(static_cast<size_t>(out0) * in_dim);
    std::vector<float> w1_f32(static_cast<size_t>(out1) * in_dim);
    std::vector<float> w2_f32(static_cast<size_t>(out2) * in_dim);
    fill_random(w0_f32.data(), w0_f32.size(), 122);
    fill_random(w1_f32.data(), w1_f32.size(), 123);
    fill_random(w2_f32.data(), w2_f32.size(), 124);
    fill_q4_0(w0, w0_f32);
    fill_q4_0(w1, w1_f32);
    fill_q4_0(w2, w2_f32);

    CpuBackend cpu;
    std::array names = {std::string_view{"w0"}, std::string_view{"w1"}, std::string_view{"w2"}};
    std::array<TensorView, 3> views = {w0.view, w1.view, w2.view};
    ASSERT_TRUE(cpu.ImportWeights(views, names).ok());
    ASSERT_TRUE(cpu.MatMul(o0_cpu.view, x.view, "w0").ok());
    ASSERT_TRUE(cpu.MatMul(o1_cpu.view, x.view, "w1").ok());
    ASSERT_TRUE(cpu.MatMul(o2_cpu.view, x.view, "w2").ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.ImportWeights(views, names).ok());
    std::array<TensorView, 3> fused_outs = {o0_gpu.view, o1_gpu.view, o2_gpu.view};
    ASSERT_TRUE(gpu.MatMulFused(fused_outs, x.view, names).ok());
    ASSERT_TRUE(gpu.SyncToHost(o0_gpu.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(o1_gpu.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(o2_gpu.view).ok());

    expect_close(o0_cpu.view, o0_gpu.view, 1.0f, 1e-2f);
    expect_close(o1_cpu.view, o1_gpu.view, 1.0f, 1e-2f);
    expect_close(o2_cpu.view, o2_gpu.view, 1.0f, 1e-2f);
}

// RmsNorm parity

// Batched (prefill) GEMM parity: batch > 1 routes through the Metal backend's
// MPS path with a lazily dequantized f16 weight cache and f16 GEMM
// operands.  f16 prefill is the industry standard (llama.cpp mul_mm, vLLM
// bf16) and the end-to-end byte-exact gate against llama.cpp holds; the
// tolerance therefore reflects f16 operand rounding (~1e-3 relative per
// element, RSS over the dot product) rather than f32.
// Layout/pitch bugs produce O(1) errors and are still caught.
TEST(MetalParityTest, MatMulQ8_0BatchPrefill) {
    REQUIRE_METAL();
    const int batch = 4, in_dim = 256, out_dim = 32;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc_q8_0({out_dim, in_dim});
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 51);

    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 52);
    fill_q8_0(w, w_f32);

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-2f, 1e-2f);
}

// Batched f16-weight GEMM parity: f16 weights bind directly into the f16
// MPS GEMM (no dequant copy).
TEST(MetalParityTest, MatMulF16BatchPrefill) {
    REQUIRE_METAL();
    const int batch = 4, in_dim = 256, out_dim = 32;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc({out_dim, in_dim}, DType::kF16);
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 81);

    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 82);
    auto* wh = w.view.data_as<uint16_t>();
    for (size_t i = 0; i < w_f32.size(); ++i) {
        wh[i] = fp32_to_fp16(w_f32[i]);
    }

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-2f, 1e-2f);
}

// Same as MatMulQ8_0BatchPrefill but at real model dimensions
// (Qwen3-0.6B q_proj: 15 prompt tokens, in=1024, out=2048).
TEST(MetalParityTest, MatMulQ8_0BatchPrefillRealDims) {
    REQUIRE_METAL();
    const int batch = 15, in_dim = 1024, out_dim = 2048;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc_q8_0({out_dim, in_dim});
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 71);

    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 72);
    fill_q8_0(w, w_f32);

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    // Batched prefill routes through f16 (x and the dequantized Q8_0 weights
    // are rounded to f16, C materializes as f16); see expect_close_norm for
    // why the per-element abs/rel form check is unstable at this in_dim.
    expect_close_norm(out_cpu.view, out_gpu.view, 1e-2f);
}

// Batched Q4_0 GEMM parity: the prefill path lazily dequantizes the
// weight to f16 and runs the f16 MPS GEMM.
TEST(MetalParityTest, MatMulQ4_0BatchPrefill) {
    REQUIRE_METAL();
    const int batch = 4, in_dim = 256, out_dim = 32;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc_q4_0({out_dim, in_dim});
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 131);

    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 132);
    fill_q4_0(w, w_f32);

    CpuBackend cpu;
    std::array names_cpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_cpu = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views_cpu, names_cpu).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    std::array names_gpu = {std::string_view{"w0"}};
    std::array<TensorView, 1> views_gpu = {w.view};
    ASSERT_TRUE(gpu.ImportWeights(views_gpu, names_gpu).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-2f, 1e-2f);
}

// Batched RoPE parity: row b must be rotated at position + b.
TEST(MetalParityTest, RoPEBatchPrefillParity) {
    REQUIRE_METAL();
    const int batch = 3, num_heads = 8, num_kv_heads = 4, head_dim = 64;
    auto q_cpu = HostTensor::alloc({batch, num_heads, head_dim}, DType::kF32);
    auto k_cpu = HostTensor::alloc({batch, num_kv_heads, head_dim}, DType::kF32);
    auto q_gpu = HostTensor::alloc({batch, num_heads, head_dim}, DType::kF32);
    auto k_gpu = HostTensor::alloc({batch, num_kv_heads, head_dim}, DType::kF32);
    const size_t q_n = static_cast<size_t>(q_cpu.view.shape().numel());
    const size_t k_n = static_cast<size_t>(k_cpu.view.shape().numel());
    fill_random(q_cpu.view.data_as<float>(), q_n, 61);
    fill_random(k_cpu.view.data_as<float>(), k_n, 62);
    std::memcpy(q_gpu.view.data(), q_cpu.view.data(), q_n * sizeof(float));
    std::memcpy(k_gpu.view.data(), k_cpu.view.data(), k_n * sizeof(float));

    RopeConfig cfg{.head_dim = head_dim, .freq_base = 1000000.0f};
    CpuBackend cpu;
    ASSERT_TRUE(cpu.RoPE(q_cpu.view, k_cpu.view, 5, cfg).ok());
    MetalBackend gpu;
    ASSERT_TRUE(gpu.RoPE(q_gpu.view, k_gpu.view, 5, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(q_gpu.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(k_gpu.view).ok());

    expect_close(q_cpu.view, q_gpu.view, 2e-2f, 2e-2f);
    expect_close(k_cpu.view, k_gpu.view, 2e-2f, 2e-2f);
}

TEST(MetalParityTest, RoPEPostNormMatchesSeparateRotationAndNormalization) {
    REQUIRE_METAL();
    CpuBackend cpu;
    // 128 is Hy-MT3's fused width; 64 exercises the unfused fallback. An odd
    // total head count also covers a partially occupied SIMD threadgroup.
    for (const int head_dim : {128, 64}) {
        for (const int batch : {1, 3}) {
            SCOPED_TRACE(::testing::Message() << "head_dim=" << head_dim << ", batch=" << batch);
            constexpr int q_heads = 6, kv_heads = 3;
            constexpr int position = 1023;
            auto q_ref = HostTensor::alloc({batch, q_heads, head_dim}, DType::kF32);
            auto k_ref = HostTensor::alloc({batch, kv_heads, head_dim}, DType::kF32);
            auto q_gpu = HostTensor::alloc({batch, q_heads, head_dim}, DType::kF32);
            auto k_gpu = HostTensor::alloc({batch, kv_heads, head_dim}, DType::kF32);
            auto q_weight = HostTensor::alloc({head_dim}, DType::kF32);
            auto k_weight = HostTensor::alloc({head_dim}, DType::kF32);
            fill_random(q_ref.view.data_as<float>(), q_ref.view.byte_size() / sizeof(float), 63);
            fill_random(k_ref.view.data_as<float>(), k_ref.view.byte_size() / sizeof(float), 64);
            // Nonuniform affine weights make normalize-before-RoPE observably wrong.
            fill_random(q_weight.view.data_as<float>(), q_weight.view.byte_size() / sizeof(float), 65);
            fill_random(k_weight.view.data_as<float>(), k_weight.view.byte_size() / sizeof(float), 66);
            std::memcpy(q_gpu.view.data(), q_ref.view.data(), q_ref.view.byte_size());
            std::memcpy(k_gpu.view.data(), k_ref.view.data(), k_ref.view.byte_size());

            RopeConfig cfg{.head_dim = head_dim, .freq_base = 11158840.0f};
            ASSERT_TRUE(cpu.RoPE(q_ref.view, k_ref.view, position, cfg).ok());
            auto q_rows = q_ref.view.reshape({batch * q_heads, head_dim});
            auto k_rows = k_ref.view.reshape({batch * kv_heads, head_dim});
            ASSERT_TRUE(q_rows.ok());
            ASSERT_TRUE(k_rows.ok());
            ASSERT_TRUE(cpu.RmsNorm(q_rows.value(), q_rows.value(), q_weight.view, cfg.rms_eps).ok());
            ASSERT_TRUE(cpu.RmsNorm(k_rows.value(), k_rows.value(), k_weight.view, cfg.rms_eps).ok());

            cfg.q_norm = q_weight.view;
            cfg.k_norm = k_weight.view;
            cfg.norm_after_rotation = true;
            MetalBackend gpu;
            ASSERT_TRUE(gpu.RoPE(q_gpu.view, k_gpu.view, position, cfg).ok());
            ASSERT_TRUE(gpu.SyncToHost(q_gpu.view).ok());
            ASSERT_TRUE(gpu.SyncToHost(k_gpu.view).ok());
            expect_close(q_ref.view, q_gpu.view, 3e-4f, 3e-4f);
            expect_close(k_ref.view, k_gpu.view, 3e-4f, 3e-4f);
        }
    }
}

TEST(MetalParityTest, RmsNormParity) {
    REQUIRE_METAL();
    const int batch = 2, hidden = 16;
    auto x = HostTensor::alloc({batch, hidden}, DType::kF32);
    auto w = HostTensor::alloc({hidden}, DType::kF32);
    auto out_cpu = HostTensor::alloc({batch, hidden}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, hidden}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * hidden, 7);
    fill_random(w.view.data_as<float>(), hidden, 8);

    CpuBackend cpu;
    ASSERT_TRUE(cpu.RmsNorm(out_cpu.view, x.view, w.view, 1e-5f).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.RmsNorm(out_gpu.view, x.view, w.view, 1e-5f).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-5f, 1e-5f);
}

TEST(MetalParityTest, RmsNormAndResidualNormWithNonPowerOfTwoWidth) {
    REQUIRE_METAL();
    constexpr int hidden = 896;
    auto x = HostTensor::alloc({1, hidden}, DType::kF32);
    auto residual = HostTensor::alloc({1, hidden}, DType::kF32);
    auto w = HostTensor::alloc({hidden}, DType::kF32);
    auto out_cpu = HostTensor::alloc({1, hidden}, DType::kF32);
    auto out_gpu = HostTensor::alloc({1, hidden}, DType::kF32);
    // A halving reduction over 896 lanes used to drop this lane entirely.
    x.view.data_as<float>()[hidden - 1] = 1.0f;
    w.view.data_as<float>()[hidden - 1] = 1.0f;
    CpuBackend cpu;
    MetalBackend gpu;
    ASSERT_TRUE(cpu.RmsNorm(out_cpu.view, x.view, w.view, 1e-5f).ok());
    ASSERT_TRUE(gpu.RmsNorm(out_gpu.view, x.view, w.view, 1e-5f).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());
    const float expected = out_cpu.view.data_as<float>()[hidden - 1];
    EXPECT_NEAR(expected, out_gpu.view.data_as<float>()[hidden - 1], 1e-3f);
    ASSERT_TRUE(gpu.RmsNormAdd(out_gpu.view, residual.view, x.view, w.view, 1e-5f).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());
    EXPECT_NEAR(expected, out_gpu.view.data_as<float>()[hidden - 1], 1e-3f);
}

// RoPE parity

TEST(MetalParityTest, RoPEParity) {
    REQUIRE_METAL();
    const int head_dim = 8, num_heads = 2, num_kv_heads = 1;
    auto q = HostTensor::alloc({1, num_heads, head_dim}, DType::kF32);
    auto k = HostTensor::alloc({1, num_kv_heads, head_dim}, DType::kF32);
    auto q_cpu = HostTensor::alloc({1, num_heads, head_dim}, DType::kF32);
    auto k_cpu = HostTensor::alloc({1, num_kv_heads, head_dim}, DType::kF32);
    fill_random(q.view.data_as<float>(), num_heads * head_dim, 9);
    fill_random(k.view.data_as<float>(), num_kv_heads * head_dim, 10);
    std::memcpy(q_cpu.view.data(), q.view.data(), q.view.byte_size());
    std::memcpy(k_cpu.view.data(), k.view.data(), k.view.byte_size());

    RopeConfig cfg{.head_dim = head_dim, .freq_base = 10000.0f};

    CpuBackend cpu;
    ASSERT_TRUE(cpu.RoPE(q_cpu.view, k_cpu.view, 3, cfg).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.RoPE(q.view, k.view, 3, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(q.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(k.view).ok());

    expect_close(q_cpu.view, q.view, 1e-5f, 1e-5f);
    expect_close(k_cpu.view, k.view, 1e-5f, 1e-5f);
}

// Attention parity

TEST(MetalParityTest, AttentionParity) {
    REQUIRE_METAL();
    const int num_heads = 2, num_kv_heads = 1, head_dim = 8, seq_len = 4;
    auto q = HostTensor::alloc({1, num_heads, head_dim}, DType::kF32);
    auto keys = HostTensor::alloc({seq_len, num_kv_heads, head_dim}, DType::kF32);
    auto values = HostTensor::alloc({seq_len, num_kv_heads, head_dim}, DType::kF32);
    auto out_cpu = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
    fill_random(q.view.data_as<float>(), num_heads * head_dim, 11);
    fill_random(keys.view.data_as<float>(), seq_len * num_kv_heads * head_dim, 12);
    fill_random(values.view.data_as<float>(), seq_len * num_kv_heads * head_dim, 13);

    KVCacheView kv{
        .keys = keys.view.data(),
        .values = values.view.data(),
        .seq_len = seq_len,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .dtype = DType::kF32,
    };
    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };

    CpuBackend cpu;
    ASSERT_TRUE(cpu.Attention(out_cpu.view, q.view, kv, cfg).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.Attention(out_gpu.view, q.view, kv, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-5f, 1e-5f);
}

// Device KV cache parity (AppendKV + AttentionKV)

TEST(MetalParityTest, DeviceKVAttentionParity) {
    REQUIRE_METAL();
    const int num_heads = 2, num_kv_heads = 1, head_dim = 8, seq_len = 4;
    auto q = HostTensor::alloc({1, num_heads, head_dim}, DType::kF32);
    auto keys = HostTensor::alloc({seq_len, num_kv_heads, head_dim}, DType::kF32);
    auto values = HostTensor::alloc({seq_len, num_kv_heads, head_dim}, DType::kF32);
    auto out_cpu = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
    fill_random(q.view.data_as<float>(), num_heads * head_dim, 11);
    fill_random(keys.view.data_as<float>(), seq_len * num_kv_heads * head_dim, 12);
    fill_random(values.view.data_as<float>(), seq_len * num_kv_heads * head_dim, 13);

    // CPU reference: host-KV attention.
    KVCacheView kv_host{
        .keys = keys.view.data(),
        .values = values.view.data(),
        .seq_len = seq_len,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .dtype = DType::kF32,
    };
    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };
    CpuBackend cpu;
    ASSERT_TRUE(cpu.Attention(out_cpu.view, q.view, kv_host, cfg).ok());

    // Metal: device-KV path — configure, append, then AttentionKV.
    MetalBackend gpu;
    ASSERT_TRUE(gpu.ConfigureDeviceKV(1, num_kv_heads, head_dim, seq_len).ok());
    for (int s = 0; s < seq_len; ++s) {
        TensorView k_slice(
            static_cast<char*>(keys.view.data()) +
                static_cast<size_t>(s) * num_kv_heads * head_dim * sizeof(float),
            DType::kF32,
            Shape({1, num_kv_heads, head_dim}));
        TensorView v_slice(
            static_cast<char*>(values.view.data()) +
                static_cast<size_t>(s) * num_kv_heads * head_dim * sizeof(float),
            DType::kF32,
            Shape({1, num_kv_heads, head_dim}));
        ASSERT_TRUE(gpu.AppendKV(0, k_slice, v_slice, s).ok());
    }
    ASSERT_TRUE(gpu.AttentionKV(out_gpu.view, q.view, 0, seq_len, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-5f, 1e-5f);
}

// GQA + sequence-split decode attention parity: AttentionKV routes to
// mllm_attention_decode_gqa when group = num_heads / num_kv_heads > 1,
// head_dim % 32 == 0 and seq_len >= 256 (PaddleOCR-VL: 16/2 heads, hd 64).
// seq_len is deliberately not a multiple of the split size so empty and
// ragged slices are covered too.
TEST(MetalParityTest, DeviceKVAttentionGqaSplitParity) {
    REQUIRE_METAL();
    const int num_heads = 16, num_kv_heads = 2, head_dim = 64, seq_len = 700;
    auto q = HostTensor::alloc({1, num_heads, head_dim}, DType::kF32);
    auto keys = HostTensor::alloc({seq_len, num_kv_heads, head_dim}, DType::kF32);
    auto values = HostTensor::alloc({seq_len, num_kv_heads, head_dim}, DType::kF32);
    auto out_cpu = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
    fill_random(q.view.data_as<float>(), num_heads * head_dim, 41);
    fill_random(keys.view.data_as<float>(), seq_len * num_kv_heads * head_dim, 42);
    fill_random(values.view.data_as<float>(), seq_len * num_kv_heads * head_dim, 43);

    KVCacheView kv_host{
        .keys = keys.view.data(),
        .values = values.view.data(),
        .seq_len = seq_len,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .dtype = DType::kF32,
    };
    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };
    CpuBackend cpu;
    ASSERT_TRUE(cpu.Attention(out_cpu.view, q.view, kv_host, cfg).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.ConfigureDeviceKV(1, num_kv_heads, head_dim, seq_len).ok());
    for (int s = 0; s < seq_len; ++s) {
        TensorView k_slice(
            static_cast<char*>(keys.view.data()) +
                static_cast<size_t>(s) * num_kv_heads * head_dim * sizeof(float),
            DType::kF32,
            Shape({1, num_kv_heads, head_dim}));
        TensorView v_slice(
            static_cast<char*>(values.view.data()) +
                static_cast<size_t>(s) * num_kv_heads * head_dim * sizeof(float),
            DType::kF32,
            Shape({1, num_kv_heads, head_dim}));
        ASSERT_TRUE(gpu.AppendKV(0, k_slice, v_slice, s).ok());
    }
    ASSERT_TRUE(gpu.AttentionKV(out_gpu.view, q.view, 0, seq_len, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-4f, 1e-4f);
}

// Batched prefill attention parity: batched AppendKV + AttentionPrefillKV
// must equal per-row causal CPU attention, including positions before the
// batch (causal prefix continuity).
TEST(MetalParityTest, DeviceKVPrefillAttentionParity) {
    REQUIRE_METAL();
    const int num_heads = 4, num_kv_heads = 2, head_dim = 8;
    const int start_pos = 2, n = 3, capacity = 8;

    // Prior context in the KV cache: positions [0, start_pos).
    const int hist = start_pos;
    auto hist_k = HostTensor::alloc({hist, num_kv_heads, head_dim}, DType::kF32);
    auto hist_v = HostTensor::alloc({hist, num_kv_heads, head_dim}, DType::kF32);
    auto k_rows = HostTensor::alloc({n, num_kv_heads, head_dim}, DType::kF32);
    auto v_rows = HostTensor::alloc({n, num_kv_heads, head_dim}, DType::kF32);
    auto q_rows = HostTensor::alloc({n, num_heads, head_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({n, num_heads * head_dim}, DType::kF32);
    fill_random(hist_k.view.data_as<float>(), hist * num_kv_heads * head_dim, 21);
    fill_random(hist_v.view.data_as<float>(), hist * num_kv_heads * head_dim, 22);
    fill_random(k_rows.view.data_as<float>(), n * num_kv_heads * head_dim, 23);
    fill_random(v_rows.view.data_as<float>(), n * num_kv_heads * head_dim, 24);
    fill_random(q_rows.view.data_as<float>(), n * num_heads * head_dim, 25);

    // Full combined KV [start_pos + n, kv, hd] for the CPU reference.
    const int total = start_pos + n;
    std::vector<float> all_k(static_cast<size_t>(total) * num_kv_heads * head_dim);
    std::vector<float> all_v(static_cast<size_t>(total) * num_kv_heads * head_dim);
    const size_t row_bytes = static_cast<size_t>(num_kv_heads) * head_dim * sizeof(float);
    std::memcpy(all_k.data(), hist_k.view.data(), static_cast<size_t>(hist) * row_bytes);
    std::memcpy(all_v.data(), hist_v.view.data(), static_cast<size_t>(hist) * row_bytes);
    std::memcpy(all_k.data() + static_cast<size_t>(hist) * num_kv_heads * head_dim,
                k_rows.view.data(),
                static_cast<size_t>(n) * row_bytes);
    std::memcpy(all_v.data() + static_cast<size_t>(hist) * num_kv_heads * head_dim,
                v_rows.view.data(),
                static_cast<size_t>(n) * row_bytes);

    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };

    // Metal: device-KV path with batched appends and batched attention.
    MetalBackend gpu;
    ASSERT_TRUE(gpu.ConfigureDeviceKV(1, num_kv_heads, head_dim, capacity).ok());
    ASSERT_TRUE(gpu.AppendKV(0, hist_k.view, hist_v.view, 0).ok());
    ASSERT_TRUE(gpu.AppendKV(0, k_rows.view, v_rows.view, start_pos).ok());
    ASSERT_TRUE(gpu.AttentionPrefillKV(out_gpu.view, q_rows.view, 0, start_pos + 1, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    // CPU reference per row: causal prefix [0, start_pos + i].
    CpuBackend cpu;
    for (int i = 0; i < n; ++i) {
        const int row_seq = start_pos + i + 1;
        KVCacheView kv_host{
            .keys = all_k.data(),
            .values = all_v.data(),
            .seq_len = row_seq,
            .num_kv_heads = num_kv_heads,
            .head_dim = head_dim,
            .dtype = DType::kF32,
        };
        TensorView q_row(static_cast<char*>(q_rows.view.data()) +
                             static_cast<size_t>(i) * num_heads * head_dim * sizeof(float),
                         DType::kF32,
                         Shape({1, num_heads, head_dim}));
        auto out_ref = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
        ASSERT_TRUE(cpu.Attention(out_ref.view, q_row, kv_host, cfg).ok());
        TensorView gpu_row(static_cast<char*>(out_gpu.view.data()) +
                               static_cast<size_t>(i) * num_heads * head_dim * sizeof(float),
                           DType::kF32,
                           Shape({1, num_heads * head_dim}));
        SCOPED_TRACE("row " + std::to_string(i) + " (seq=" + std::to_string(row_seq) + ")");
        expect_close(out_ref.view, gpu_row, 1e-5f, 1e-5f);
    }
}

// Fused causal prefill attention (simdgroup 8x8 fragments) parity.
//
// AttentionPrefillKV takes the fused path when head_dim % 8 == 0,
// head_dim <= 128, rows >= 8 and capacity >= 8 — the PaddleOCR-VL LM shape
// (16 heads / 2 KV heads / head_dim 128) is the production case. The fused
// kernel tiles queries 16 rows at a time and masks per (row, key), so the
// interesting cases are: a chunk whose row count is NOT a multiple of 16, a
// non-zero causal prefix (chunk 2+), an MHA (group == 1) config, the minimum
// admissible chunk, and a KV capacity that is not a multiple of 8 (which
// forces the sub-tile base to clamp LEFT mid-block).
void run_causal_fused_parity(int num_heads,
                             int num_kv_heads,
                             int head_dim,
                             int start_pos,
                             int n,
                             int capacity,
                             unsigned seed) {
    const int hist = start_pos;
    auto hist_k = HostTensor::alloc({hist > 0 ? hist : 1, num_kv_heads, head_dim}, DType::kF32);
    auto hist_v = HostTensor::alloc({hist > 0 ? hist : 1, num_kv_heads, head_dim}, DType::kF32);
    auto k_rows = HostTensor::alloc({n, num_kv_heads, head_dim}, DType::kF32);
    auto v_rows = HostTensor::alloc({n, num_kv_heads, head_dim}, DType::kF32);
    auto q_rows = HostTensor::alloc({n, num_heads, head_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({n, num_heads * head_dim}, DType::kF32);
    if (hist > 0) {
        fill_random(hist_k.view.data_as<float>(),
                    static_cast<size_t>(hist) * num_kv_heads * head_dim,
                    seed + 1);
        fill_random(hist_v.view.data_as<float>(),
                    static_cast<size_t>(hist) * num_kv_heads * head_dim,
                    seed + 2);
    }
    fill_random(k_rows.view.data_as<float>(), static_cast<size_t>(n) * num_kv_heads * head_dim,
                seed + 3);
    fill_random(v_rows.view.data_as<float>(), static_cast<size_t>(n) * num_kv_heads * head_dim,
                seed + 4);
    fill_random(q_rows.view.data_as<float>(), static_cast<size_t>(n) * num_heads * head_dim,
                seed + 5);

    const int total = start_pos + n;
    const size_t row_elems = static_cast<size_t>(num_kv_heads) * head_dim;
    std::vector<float> all_k(static_cast<size_t>(total) * row_elems);
    std::vector<float> all_v(static_cast<size_t>(total) * row_elems);
    if (hist > 0) {
        std::memcpy(all_k.data(), hist_k.view.data(), static_cast<size_t>(hist) * row_elems * 4);
        std::memcpy(all_v.data(), hist_v.view.data(), static_cast<size_t>(hist) * row_elems * 4);
    }
    std::memcpy(all_k.data() + static_cast<size_t>(hist) * row_elems, k_rows.view.data(),
                static_cast<size_t>(n) * row_elems * 4);
    std::memcpy(all_v.data() + static_cast<size_t>(hist) * row_elems, v_rows.view.data(),
                static_cast<size_t>(n) * row_elems * 4);

    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };

    MetalBackend gpu;
    ASSERT_TRUE(gpu.ConfigureDeviceKV(1, num_kv_heads, head_dim, capacity).ok());
    if (hist > 0) {
        TensorView hk(hist_k.view.data(), DType::kF32,
                      Shape({hist, num_kv_heads, head_dim}));
        TensorView hv(hist_v.view.data(), DType::kF32,
                      Shape({hist, num_kv_heads, head_dim}));
        ASSERT_TRUE(gpu.AppendKV(0, hk, hv, 0).ok());
    }
    ASSERT_TRUE(gpu.AppendKV(0, k_rows.view, v_rows.view, start_pos).ok());
    ASSERT_TRUE(gpu.AttentionPrefillKV(out_gpu.view, q_rows.view, 0, start_pos + 1, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    CpuBackend cpu;
    for (int i = 0; i < n; ++i) {
        const int row_seq = start_pos + i + 1;
        KVCacheView kv_host{
            .keys = all_k.data(),
            .values = all_v.data(),
            .seq_len = row_seq,
            .num_kv_heads = num_kv_heads,
            .head_dim = head_dim,
            .dtype = DType::kF32,
        };
        TensorView q_row(static_cast<char*>(q_rows.view.data()) +
                             static_cast<size_t>(i) * num_heads * head_dim * sizeof(float),
                         DType::kF32,
                         Shape({1, num_heads, head_dim}));
        auto out_ref = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
        ASSERT_TRUE(cpu.Attention(out_ref.view, q_row, kv_host, cfg).ok());
        TensorView gpu_row(static_cast<char*>(out_gpu.view.data()) +
                               static_cast<size_t>(i) * num_heads * head_dim * sizeof(float),
                           DType::kF32,
                           Shape({1, num_heads * head_dim}));
        SCOPED_TRACE("row " + std::to_string(i) + " (seq=" + std::to_string(row_seq) + ")");
        expect_close(out_ref.view, gpu_row, 2e-5f, 2e-5f);
    }
}

TEST(MetalParityTest, CausalFusedPrefillAttentionPaddleOcrDims) {
    REQUIRE_METAL();
    // Production LM shape: 16 heads / 2 KV heads / head_dim 128 (GQA group 8,
    // kt = 16 dim tiles), chunk 2 of a prompt (start_pos 256), ragged tail.
    run_causal_fused_parity(/*num_heads=*/16, /*num_kv_heads=*/2, /*head_dim=*/128,
                            /*start_pos=*/5, /*n=*/37, /*capacity=*/64, /*seed=*/100);
}

TEST(MetalParityTest, CausalFusedPrefillAttentionExactTile) {
    REQUIRE_METAL();
    // n == 16 (exactly one query tile), no prefix, MHA (group == 1).
    run_causal_fused_parity(/*num_heads=*/8, /*num_kv_heads=*/8, /*head_dim=*/64,
                            /*start_pos=*/0, /*n=*/16, /*capacity=*/32, /*seed=*/200);
}

TEST(MetalParityTest, CausalFusedPrefillAttentionMinRows) {
    REQUIRE_METAL();
    // n == 8: the minimum the fused kernel admits (the Q^T fragment load
    // always reads 8 rows), so every tile is fully clamped at the tail.
    run_causal_fused_parity(/*num_heads=*/4, /*num_kv_heads=*/2, /*head_dim=*/32,
                            /*start_pos=*/0, /*n=*/8, /*capacity=*/16, /*seed=*/300);
}

TEST(MetalParityTest, CausalFusedPrefillAttentionOddCapacity) {
    REQUIRE_METAL();
    // capacity is not a multiple of 8, so a sub-tile base clamps LEFT by a
    // partial amount and the "fresh column" mask has to drop exactly the
    // already-covered keys — no double counting, no skipped keys.
    run_causal_fused_parity(/*num_heads=*/4, /*num_kv_heads=*/2, /*head_dim=*/32,
                            /*start_pos=*/3, /*n=*/42, /*capacity=*/45, /*seed=*/400);
}

// Ring-mode device-KV shift parity: AppendKV writes 8 distinct positions,
// ShiftKV(3) compacts them (memmove semantics), and the attention result over
// the remaining physical range must equal CPU attention over the retained
// positions — proving the shift moved exactly the right K/V rows.
TEST(MetalParityTest, DeviceKVShiftParity) {
    REQUIRE_METAL();
    const int num_heads = 2, num_kv_heads = 1, head_dim = 8;
    const int capacity = 8, drop = 3;
    auto q = HostTensor::alloc({1, num_heads, head_dim}, DType::kF32);
    fill_random(q.view.data_as<float>(), num_heads * head_dim, 31);

    // CPU reference: attention over retained positions [drop, capacity).
    auto all_k = HostTensor::alloc({capacity, num_kv_heads, head_dim}, DType::kF32);
    auto all_v = HostTensor::alloc({capacity, num_kv_heads, head_dim}, DType::kF32);
    fill_random(all_k.view.data_as<float>(), capacity * num_kv_heads * head_dim, 32);
    fill_random(all_v.view.data_as<float>(), capacity * num_kv_heads * head_dim, 33);
    KVCacheView kv_host{
        .keys = static_cast<char*>(all_k.view.data()) +
                static_cast<size_t>(drop) * num_kv_heads * head_dim * sizeof(float),
        .values = static_cast<char*>(all_v.view.data()) +
                  static_cast<size_t>(drop) * num_kv_heads * head_dim * sizeof(float),
        .seq_len = capacity - drop,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .dtype = DType::kF32,
    };
    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };
    auto out_cpu = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
    CpuBackend cpu;
    ASSERT_TRUE(cpu.Attention(out_cpu.view, q.view, kv_host, cfg).ok());

    // Metal: device KV, full append then ShiftKV(drop).
    MetalBackend gpu;
    ASSERT_TRUE(gpu.ConfigureDeviceKV(1, num_kv_heads, head_dim, capacity).ok());
    for (int s = 0; s < capacity; ++s) {
        TensorView k_slice(
            static_cast<char*>(all_k.view.data()) +
                static_cast<size_t>(s) * num_kv_heads * head_dim * sizeof(float),
            DType::kF32,
            Shape({1, num_kv_heads, head_dim}));
        TensorView v_slice(
            static_cast<char*>(all_v.view.data()) +
                static_cast<size_t>(s) * num_kv_heads * head_dim * sizeof(float),
            DType::kF32,
            Shape({1, num_kv_heads, head_dim}));
        ASSERT_TRUE(gpu.AppendKV(0, k_slice, v_slice, s).ok());
    }
    // Invalid shift sizes are rejected up front.
    EXPECT_FALSE(gpu.ShiftKV(-1).ok());
    EXPECT_FALSE(gpu.ShiftKV(capacity + 1).ok());
    ASSERT_TRUE(gpu.ShiftKV(drop).ok());

    auto out_gpu = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
    ASSERT_TRUE(gpu.AttentionKV(out_gpu.view, q.view, 0, capacity - drop, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-5f, 1e-5f);
}

// Attention parity at real-model dimensions (Qwen3-like):
//   head_dim=128, GQA group=4 (32 q heads, 8 kv heads), seq=128.
//   This stresses the flash-attention cooperative kernel with realistic
//   sizes and validates the online-softmax merging across blocks.

TEST(MetalParityTest, AttentionParityRealDims) {
    REQUIRE_METAL();
    const int num_heads = 32, num_kv_heads = 8, head_dim = 128, seq_len = 128;
    auto q = HostTensor::alloc({1, num_heads, head_dim}, DType::kF32);
    auto keys = HostTensor::alloc({seq_len, num_kv_heads, head_dim}, DType::kF32);
    auto values = HostTensor::alloc({seq_len, num_kv_heads, head_dim}, DType::kF32);
    auto out_cpu = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({1, num_heads * head_dim}, DType::kF32);
    fill_random(q.view.data_as<float>(), num_heads * head_dim, 21);
    fill_random(keys.view.data_as<float>(), seq_len * num_kv_heads * head_dim, 22);
    fill_random(values.view.data_as<float>(), seq_len * num_kv_heads * head_dim, 23);

    KVCacheView kv{
        .keys = keys.view.data(),
        .values = values.view.data(),
        .seq_len = seq_len,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .dtype = DType::kF32,
    };
    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_kv_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };

    CpuBackend cpu;
    ASSERT_TRUE(cpu.Attention(out_cpu.view, q.view, kv, cfg).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.Attention(out_gpu.view, q.view, kv, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    // Online-softmax accumulation order differs from CPU's two-pass, so use
    // a slightly looser tolerance than the small-dim test.
    expect_close(out_cpu.view, out_gpu.view, 1e-4f, 1e-3f);
}

// SwiGLU / AddInPlace parity

TEST(MetalParityTest, SwiGLUParity) {
    REQUIRE_METAL();
    const int n = 16;
    auto gate = HostTensor::alloc({1, n}, DType::kF32);
    auto up = HostTensor::alloc({1, n}, DType::kF32);
    auto out_cpu = HostTensor::alloc({1, n}, DType::kF32);
    auto out_gpu = HostTensor::alloc({1, n}, DType::kF32);
    fill_random(gate.view.data_as<float>(), n, 14);
    fill_random(up.view.data_as<float>(), n, 15);

    CpuBackend cpu;
    ASSERT_TRUE(cpu.SwiGLU(out_cpu.view, gate.view, up.view).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.SwiGLU(out_gpu.view, gate.view, up.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-5f, 1e-5f);
}

// ---------------------------------------------------------------------------
// Vision-encoder op parity (LayerNorm / GELU / RopeApply / AttentionFull)
// ---------------------------------------------------------------------------

TEST(MetalParityTest, LayerNormParity) {
    REQUIRE_METAL();
    const int batch = 3, hidden = 64;
    auto x = HostTensor::alloc({batch, hidden}, DType::kF32);
    auto w = HostTensor::alloc({hidden}, DType::kF32);
    auto b = HostTensor::alloc({hidden}, DType::kF32);
    auto out_cpu = HostTensor::alloc({batch, hidden}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, hidden}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * hidden, 201);
    fill_random(w.view.data_as<float>(), hidden, 202);
    fill_random(b.view.data_as<float>(), hidden, 203);

    CpuBackend cpu;
    ASSERT_TRUE(cpu.LayerNorm(out_cpu.view, x.view, w.view, b.view, 1e-5f).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.LayerNorm(out_gpu.view, x.view, w.view, b.view, 1e-5f).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-5f, 1e-5f);
}

// bf16 affine weights/bias: exercises both the upload-time bf16->f32
// activation conversion and (via GPU vs CPU agreement) reference math on
// mixed-precision norm parameters, as produced by PaddleOCR-VL GGUFs.
TEST(MetalParityTest, LayerNormBf16ParamsParity) {
    REQUIRE_METAL();
    const int batch = 2, hidden = 32;
    auto x = HostTensor::alloc({batch, hidden}, DType::kF32);
    auto w = HostTensor::alloc({hidden}, DType::kBF16);
    auto b = HostTensor::alloc({hidden}, DType::kBF16);
    auto out_cpu = HostTensor::alloc({batch, hidden}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, hidden}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * hidden, 211);
    std::vector<float> wf(hidden), bf(hidden);
    fill_random(wf.data(), hidden, 212);
    fill_random(bf.data(), hidden, 213);
    for (size_t i = 0; i < wf.size(); ++i) {
        w.view.data_as<uint16_t>()[i] = fp32_to_bf16(wf[i]);
        b.view.data_as<uint16_t>()[i] = fp32_to_bf16(bf[i]);
    }

    CpuBackend cpu;
    ASSERT_TRUE(cpu.LayerNorm(out_cpu.view, x.view, w.view, b.view, 1e-6f).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.LayerNorm(out_gpu.view, x.view, w.view, b.view, 1e-6f).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-4f, 1e-4f);
}

TEST(MetalParityTest, GeluParity) {
    REQUIRE_METAL();
    const int n = 512;
    for (const bool tanh_approx : {true, false}) {
        auto x_cpu = HostTensor::alloc({1, n}, DType::kF32);
        auto x_gpu = HostTensor::alloc({1, n}, DType::kF32);
        fill_random(x_cpu.view.data_as<float>(), n, 221);
        std::memcpy(x_gpu.view.data(), x_cpu.view.data(), x_cpu.view.byte_size());

        CpuBackend cpu;
        ASSERT_TRUE(cpu.GeluInPlace(x_cpu.view, tanh_approx).ok());

        MetalBackend gpu;
        ASSERT_TRUE(gpu.GeluInPlace(x_gpu.view, tanh_approx).ok());
        ASSERT_TRUE(gpu.SyncToHost(x_gpu.view).ok());

        // The exact-erf path on Metal uses a 1.5e-7-accurate polynomial;
        // keep a comfortable absolute slack.
        expect_close(x_cpu.view, x_gpu.view, 1e-4f, 1e-4f);
    }
}

TEST(MetalParityTest, RopeApplyParity) {
    REQUIRE_METAL();
    const int n = 3, q_heads = 4, kv_heads = 4, head_dim = 16;
    auto q_cpu = HostTensor::alloc({n, q_heads, head_dim}, DType::kF32);
    auto k_cpu = HostTensor::alloc({n, kv_heads, head_dim}, DType::kF32);
    auto q_gpu = HostTensor::alloc({n, q_heads, head_dim}, DType::kF32);
    auto k_gpu = HostTensor::alloc({n, kv_heads, head_dim}, DType::kF32);
    auto cos_t = HostTensor::alloc({n, head_dim}, DType::kF32);
    auto sin_t = HostTensor::alloc({n, head_dim}, DType::kF32);
    fill_random(q_cpu.view.data_as<float>(), n * q_heads * head_dim, 231);
    fill_random(k_cpu.view.data_as<float>(), n * kv_heads * head_dim, 232);
    std::memcpy(q_gpu.view.data(), q_cpu.view.data(), q_cpu.view.byte_size());
    std::memcpy(k_gpu.view.data(), k_cpu.view.data(), k_cpu.view.byte_size());
    // Tables: unit-circle cos/sin values (arbitrary per-row angles).
    fill_random(cos_t.view.data_as<float>(), n * head_dim, 233);
    fill_random(sin_t.view.data_as<float>(), n * head_dim, 234);

    CpuBackend cpu;
    ASSERT_TRUE(cpu.RopeApply(q_cpu.view, k_cpu.view, cos_t.view, sin_t.view).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.RopeApply(q_gpu.view, k_gpu.view, cos_t.view, sin_t.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(q_gpu.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(k_gpu.view).ok());

    expect_close(q_cpu.view, q_gpu.view, 1e-5f, 1e-5f);
    expect_close(k_cpu.view, k_gpu.view, 1e-5f, 1e-5f);
}

// Bidirectional attention parity at vision-tower-like dimensions
// (heads=16, head_dim=64, n=257 tokens — odd to exercise the block tail).
TEST(MetalParityTest, AttentionFullParity) {
    REQUIRE_METAL();
    const int n = 257, num_heads = 16, head_dim = 64;
    auto q = HostTensor::alloc({n, num_heads, head_dim}, DType::kF32);
    auto k = HostTensor::alloc({n, num_heads, head_dim}, DType::kF32);
    auto v = HostTensor::alloc({n, num_heads, head_dim}, DType::kF32);
    auto out_cpu = HostTensor::alloc({n, num_heads * head_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({n, num_heads * head_dim}, DType::kF32);
    fill_random(q.view.data_as<float>(), n * num_heads * head_dim, 241);
    fill_random(k.view.data_as<float>(), n * num_heads * head_dim, 242);
    fill_random(v.view.data_as<float>(), n * num_heads * head_dim, 243);

    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };

    CpuBackend cpu;
    ASSERT_TRUE(cpu.AttentionFull(out_cpu.view, q.view, k.view, v.view, cfg).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.AttentionFull(out_gpu.view, q.view, k.view, v.view, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    // Online-softmax accumulation order differs from CPU's two-pass softmax.
    expect_close(out_cpu.view, out_gpu.view, 1e-4f, 1e-3f);
}

// Same as above but at the real PaddleOCR-VL vision dims (heads=16,
// head_dim=72) and a larger n spanning multiple 128-row tiles.
TEST(MetalParityTest, AttentionFullParityPaddleOcrDims) {
    REQUIRE_METAL();
    const int n = 632, num_heads = 16, head_dim = 72;
    auto q = HostTensor::alloc({n, num_heads, head_dim}, DType::kF32);
    auto k = HostTensor::alloc({n, num_heads, head_dim}, DType::kF32);
    auto v = HostTensor::alloc({n, num_heads, head_dim}, DType::kF32);
    auto out_cpu = HostTensor::alloc({n, num_heads * head_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({n, num_heads * head_dim}, DType::kF32);
    fill_random(q.view.data_as<float>(), n * num_heads * head_dim, 251);
    fill_random(k.view.data_as<float>(), n * num_heads * head_dim, 252);
    fill_random(v.view.data_as<float>(), n * num_heads * head_dim, 253);

    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };

    CpuBackend cpu;
    ASSERT_TRUE(cpu.AttentionFull(out_cpu.view, q.view, k.view, v.view, cfg).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.AttentionFull(out_gpu.view, q.view, k.view, v.view, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-4f, 1e-3f);
}

// Same, but large enough (n >= 1024) to select the f16-K fused variant:
// K is narrowed to f16 and S^T = K Q^T accumulates on half fragments, so the
// scores carry ~1e-3 relative error before the softmax. P and V stay f32, so
// the tolerance is dominated by the score rounding, not by the long O sum —
// hence 1e-3 / 1e-2 rather than the 1e-4 / 1e-3 the f32 variants hold.
// Set MLLM_DISABLE_VISION_F16K=1 to check the f32 path at the same size.
TEST(MetalParityTest, AttentionFullParityF16KDims) {
    REQUIRE_METAL();
    // Exercise the ragged query and key tiles as well as the full tiles.
    const int n = 1203, num_heads = 16, head_dim = 72;
    auto q = HostTensor::alloc({n, num_heads, head_dim}, DType::kF32);
    auto k = HostTensor::alloc({n, num_heads, head_dim}, DType::kF32);
    auto v = HostTensor::alloc({n, num_heads, head_dim}, DType::kF32);
    auto out_cpu = HostTensor::alloc({n, num_heads * head_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({n, num_heads * head_dim}, DType::kF32);
    fill_random(q.view.data_as<float>(), n * num_heads * head_dim, 261);
    fill_random(k.view.data_as<float>(), n * num_heads * head_dim, 262);
    fill_random(v.view.data_as<float>(), n * num_heads * head_dim, 263);

    AttentionConfig cfg{
        .num_heads = num_heads,
        .num_kv_heads = num_heads,
        .head_dim = head_dim,
        .scale = 1.0f / std::sqrt(static_cast<float>(head_dim)),
    };

    CpuBackend cpu;
    ASSERT_TRUE(cpu.AttentionFull(out_cpu.view, q.view, k.view, v.view, cfg).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.AttentionFull(out_gpu.view, q.view, k.view, v.view, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-3f, 1e-2f);
}

TEST(MetalParityTest, AttentionFullOnlineSoftmaxRescalesRowsIndependently) {
    REQUIRE_METAL();
    constexpr int n = 1027, head_dim = 72;
    auto q = HostTensor::alloc({n, 1, head_dim}, DType::kF32);
    auto k = HostTensor::alloc({n, 1, head_dim}, DType::kF32);
    auto v = HostTensor::alloc({n, 1, head_dim}, DType::kF32);
    auto out_cpu = HostTensor::alloc({n, head_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({n, head_dim}, DType::kF32);
    fill_random(v.view.data_as<float>(), n * head_dim, 271);
    for (int i = 0; i < n; ++i) {
        // Each 32-key block raises the maximum for positive queries and
        // leaves it unchanged for negative queries. The dot products are
        // exactly representable in half, isolating the online correction.
        q.view.data_as<float>()[i * head_dim] = i % 2 == 0 ? 1.0f : -1.0f;
        k.view.data_as<float>()[i * head_dim] = static_cast<float>(i / 32);
    }
    const AttentionConfig cfg{.num_heads = 1, .num_kv_heads = 1, .head_dim = head_dim, .scale = 1.0f};
    CpuBackend cpu;
    MetalBackend gpu;
    ASSERT_TRUE(cpu.AttentionFull(out_cpu.view, q.view, k.view, v.view, cfg).ok());
    ASSERT_TRUE(gpu.AttentionFull(out_gpu.view, q.view, k.view, v.view, cfg).ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());
    expect_close(out_cpu.view, out_gpu.view, 1e-5f, 1e-5f);
}

// bf16 weight import: converted to f16 on the GPU; runs the decode GEMV and
// a batched prefill GEMM, both must match the CPU bf16 reference.
TEST(MetalParityTest, MatMulBf16WeightParity) {
    REQUIRE_METAL();
    const int batch = 5, in_dim = 256, out_dim = 64;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc({out_dim, in_dim}, DType::kBF16);
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 251);
    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 252);
    for (size_t i = 0; i < w_f32.size(); ++i) {
        w.view.data_as<uint16_t>()[i] = fp32_to_bf16(w_f32[i]);
    }

    CpuBackend cpu;
    std::array names = {std::string_view{"w0"}};
    std::array<TensorView, 1> views = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views, names).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.ImportWeights(views, names).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    // Batched path goes through the f16 MPS GEMM.
    expect_close(out_cpu.view, out_gpu.view, 1e-2f, 1e-2f);
}

// Batched GEMM fallback parity: dims that violate the MPS alignment
// constraints (in_dim = 1179 like the vision patch embedder) must still
// produce correct results through the generic compute-kernel path.
TEST(MetalParityTest, MatMulGemmFallbackParity) {
    REQUIRE_METAL();
    const int batch = 37, in_dim = 1179, out_dim = 96;
    auto x = HostTensor::alloc({batch, in_dim}, DType::kF32);
    auto w = HostTensor::alloc({out_dim, in_dim}, DType::kBF16);
    auto out_cpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    auto out_gpu = HostTensor::alloc({batch, out_dim}, DType::kF32);
    fill_random(x.view.data_as<float>(), batch * in_dim, 261);
    std::vector<float> w_f32(static_cast<size_t>(out_dim) * in_dim);
    fill_random(w_f32.data(), w_f32.size(), 262);
    for (size_t i = 0; i < w_f32.size(); ++i) {
        w.view.data_as<uint16_t>()[i] = fp32_to_bf16(w_f32[i]);
    }

    CpuBackend cpu;
    std::array names = {std::string_view{"w0"}};
    std::array<TensorView, 1> views = {w.view};
    ASSERT_TRUE(cpu.ImportWeights(views, names).ok());
    ASSERT_TRUE(cpu.MatMul(out_cpu.view, x.view, "w0").ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.ImportWeights(views, names).ok());
    ASSERT_TRUE(gpu.MatMul(out_gpu.view, x.view, "w0").ok());
    ASSERT_TRUE(gpu.SyncToHost(out_gpu.view).ok());

    expect_close(out_cpu.view, out_gpu.view, 1e-2f, 1e-2f);
}

// Error propagation: a GPU-side failure must surface from Synchronize /
// SyncToHost and turn every subsequent op into an error (fail loud). Before
// the fix, flush() cleared the command buffer BEFORE checking its status, so
// the error check could never fire and device faults were silently dropped.
// Real MTLCommandBuffer errors need hardware faults, so this test injects a
// synthetic error through the test-only seam and verifies the contract.
TEST(MetalBackendErrorTest, GpuErrorIsStickyAndReported) {
    REQUIRE_METAL();
    MetalBackend gpu;
    gpu.InjectGpuErrorForTest(
        Status::Error(ErrorCode::kBackendFailure, "synthetic GPU fault"));

    auto s = gpu.Synchronize();
    ASSERT_FALSE(s.ok());
    EXPECT_EQ(s.code, ErrorCode::kBackendFailure);
    EXPECT_NE(s.message.find("synthetic GPU fault"), std::string::npos);

    auto x = HostTensor::alloc({1, 16}, DType::kF32);
    auto y = HostTensor::alloc({1, 16}, DType::kF32);
    EXPECT_FALSE(gpu.SyncToHost(x.view).ok());
    EXPECT_FALSE(gpu.AddInPlace(x.view, y.view).ok());
}

TEST(MetalParityTest, AddInPlaceParity) {
    REQUIRE_METAL();
    const int n = 16;
    auto x = HostTensor::alloc({1, n}, DType::kF32);
    auto residual = HostTensor::alloc({1, n}, DType::kF32);
    auto x_cpu = HostTensor::alloc({1, n}, DType::kF32);
    fill_random(x.view.data_as<float>(), n, 16);
    fill_random(residual.view.data_as<float>(), n, 17);
    std::memcpy(x_cpu.view.data(), x.view.data(), x.view.byte_size());

    CpuBackend cpu;
    ASSERT_TRUE(cpu.AddInPlace(x_cpu.view, residual.view).ok());

    MetalBackend gpu;
    ASSERT_TRUE(gpu.AddInPlace(x.view, residual.view).ok());
    ASSERT_TRUE(gpu.SyncToHost(x.view).ok());

    expect_close(x_cpu.view, x.view, 1e-5f, 1e-5f);
}

} // namespace
} // namespace pl::mllm
