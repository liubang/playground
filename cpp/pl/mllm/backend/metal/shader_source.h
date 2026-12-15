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

#pragma once

// Metal Shading Language source for compute kernels. Compiled at runtime via
// MTLCreateSystemDefaultDevice + newLibraryWithSource.
//
// All kernels operate on f32 buffers unless otherwise noted.  The backend
// converts f16/Q8_0 activation inputs to f32 on upload; weight buffers may
// be f16, f32, or Q8_0 (the GEMV kernels handle each natively).

namespace pl::mllm::metal {

inline constexpr const char kShaderSource[] = R"msl(
#include <metal_stdlib>
using namespace metal;

// =========================================================================
// RmsNorm
// out[row, i] = x[row, i] / sqrt(mean(x^2) + eps) * w[i]
// One threadgroup per row; threadgroup reduction for sum of squares.
// =========================================================================
kernel void mllm_rmsnorm(
    device float* out [[buffer(0)]],
    const device float* x [[buffer(1)]],
    const device float* w [[buffer(2)]],
    constant uint& n       [[buffer(3)]],
    constant float& eps    [[buffer(4)]],
    uint tid   [[thread_index_in_threadgroup]],
    uint tgid  [[threadgroup_position_in_grid]],
    uint tsize [[threads_per_threadgroup]],
    threadgroup float* scratch [[threadgroup(0)]])
{
    const uint row = tgid;
    const device float* xrow = x + (size_t)row * n;
    device float* orow = out + (size_t)row * n;

    float sum = 0.0f;
    for (uint i = tid; i < n; i += tsize) {
        const float v = xrow[i];
        sum += v * v;
    }
    scratch[tid] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint s = tsize / 2; s > 0; s >>= 1) {
        if (tid < s) {
            scratch[tid] += scratch[tid + s];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
const float denom = rsqrt(scratch[0] / (float)n + eps);
for (uint i = tid; i < n; i += tsize) {
orow[i] = xrow[i] * denom * w[i];
}
}

// =========================================================================
// Fused residual-add + RMSNorm (post-norm block boundary, one kernel):
//   residual[i] += add[i]  (in place)
//   out[i] = residual[i] / sqrt(mean(residual^2) + eps) * w[i]
// Same reduction structure as mllm_rmsnorm so results match the unfused
// composition bit-for-bit.
// =========================================================================
kernel void mllm_add_rmsnorm(
device float* out       [[buffer(0)]],
device float* residual  [[buffer(1)]],
const device float* add [[buffer(2)]],
const device float* w   [[buffer(3)]],
constant uint& n       [[buffer(4)]],
constant float& eps    [[buffer(5)]],
uint tid   [[thread_index_in_threadgroup]],
uint tgid  [[threadgroup_position_in_grid]],
uint tsize [[threads_per_threadgroup]],
threadgroup float* scratch [[threadgroup(0)]])
{
const uint row = tgid;
device float* rrow = residual + (size_t)row * n;
const device float* arow = add + (size_t)row * n;
device float* orow = out + (size_t)row * n;

float sum = 0.0f;
for (uint i = tid; i < n; i += tsize) {
const float v = rrow[i] + arow[i];
rrow[i] = v;
sum += v * v;
}
scratch[tid] = sum;
threadgroup_barrier(mem_flags::mem_threadgroup);
for (uint s = tsize / 2; s > 0; s >>= 1) {
if (tid < s) {
scratch[tid] += scratch[tid + s];
}
threadgroup_barrier(mem_flags::mem_threadgroup);
}
const float denom = rsqrt(scratch[0] / (float)n + eps);
for (uint i = tid; i < n; i += tsize) {
orow[i] = rrow[i] * denom * w[i];
}
}

// =========================================================================
// RoPE — GPT-NeoX style half-split rotation (LLaMA / Qwen)
//   x'[i]       = x[i] * cos(p*theta_i) - x[i + d/2] * sin(p*theta_i)
//   x'[i + d/2] = x[i] * sin(p*theta_i) + x[i + d/2] * cos(p*theta_i)
//   theta_i     = freq_base^(-2i/head_dim)
// One thread per (head, pair) so each rotated pair is written exactly once.
// Batch semantics: row b is rotated at `position + b` (batched prefill);
// decode uses batch == 1 with the absolute position.
// =========================================================================
kernel void mllm_rope(
    device float* q [[buffer(0)]],
    device float* k [[buffer(1)]],
    constant uint& head_dim   [[buffer(2)]],
    constant float& freq_base [[buffer(3)]],
    constant int& position    [[buffer(4)]],
    constant uint& q_elems    [[buffer(5)]],
    constant uint& q_heads    [[buffer(6)]],
    constant uint& kv_heads   [[buffer(7)]],
    uint gid [[thread_position_in_grid]])
{
    const uint hd2 = head_dim / 2;
    const uint q_pairs = (q_elems / head_dim) * hd2;

    device float* ptr;
    uint i;
    float p;
    if (gid < q_pairs) {
        const uint h = gid / hd2;
        i = gid % hd2;
        ptr = q + h * head_dim + i;
        p = (float)(position + (int)(h / q_heads));
    } else {
        const uint g2 = gid - q_pairs;
        const uint h = g2 / hd2;
        i = g2 % hd2;
        ptr = k + h * head_dim + i;
        p = (float)(position + (int)(h / kv_heads));
    }

const float theta = pow(freq_base, (float)(2 * i) / (float)head_dim);
const float angle = p / theta;
const float c = cos(angle);
const float s = sin(angle);
const float a = ptr[0];
const float b = ptr[hd2];
ptr[0] = a * c - b * s;
ptr[hd2] = a * s + b * c;
}

// =========================================================================
// Fused per-head Q/K RMSNorm + RoPE (Qwen3 family), decode (batch == 1).
// One threadgroup per head row; grid = q_heads + kv_heads groups. First
// q_heads groups handle Q, the rest handle K. The rotation consumes the
// normalized values directly from registers after the row reduction,
// replacing 2 separate norm kernels + 1 rope kernel with 1 dispatch.
// Norm math mirrors mllm_rmsnorm (denom = rsqrt(mean + eps)).
// =========================================================================
kernel void mllm_rope_qknorm(
device float* q        [[buffer(0)]],
device float* k        [[buffer(1)]],
const device float* qn [[buffer(2)]],
const device float* kn [[buffer(3)]],
constant uint& head_dim   [[buffer(4)]],
constant float& freq_base [[buffer(5)]],
constant int& position    [[buffer(6)]],
constant uint& q_heads    [[buffer(7)]],
constant float& eps       [[buffer(8)]],
uint tid   [[thread_index_in_threadgroup]],
uint tgid  [[threadgroup_position_in_grid]],
uint tsize [[threads_per_threadgroup]],
threadgroup float* scratch [[threadgroup(0)]])
{
const bool is_q = tgid < q_heads;
device float* row = is_q ? q + (size_t)tgid * head_dim
: k + (size_t)(tgid - q_heads) * head_dim;
const device float* wn = is_q ? qn : kn;

// Per-head RMSNorm: sum of squares over the row.
float sum = 0.0f;
for (uint i = tid; i < head_dim; i += tsize) {
const float v = row[i];
sum += v * v;
}
scratch[tid] = sum;
threadgroup_barrier(mem_flags::mem_threadgroup);
for (uint s = tsize / 2; s > 0; s >>= 1) {
if (tid < s) {
scratch[tid] += scratch[tid + s];
}
threadgroup_barrier(mem_flags::mem_threadgroup);
}
const float denom = rsqrt(scratch[0] / (float)head_dim + eps);

// Rotate pairs with pre-normalized values (no extra kernel round trip).
const uint hd2 = head_dim / 2;
const float p = (float)position;
for (uint i = tid; i < hd2; i += tsize) {
const float theta = pow(freq_base, (float)(2 * i) / (float)head_dim);
const float angle = p / theta;
const float c = cos(angle);
const float s = sin(angle);
const float a = row[i] * denom * wn[i];
const float b = row[i + hd2] * denom * wn[i + hd2];
row[i] = a * c - b * s;
row[i + hd2] = a * s + b * c;
}
}


// Hunyuan: rotate first, then compute RMSNorm over the rotated head. One
// SIMD group owns one 128-element head, keeping the rotated pairs in registers.
// This uses the rotated values (not the mathematically invariant unrotated
// norm) to preserve the rounding and affine order of the separate operations.
struct RopePostNormArgs {
    float freq_base;
    float eps;
    int position;
    uint q_rows;
    uint k_rows;
    uint q_heads;
    uint kv_heads;
};

kernel void mllm_rope_post_norm_128(
    device float* q [[buffer(0)]],
    device float* k [[buffer(1)]],
    const device float* qn [[buffer(2)]],
    const device float* kn [[buffer(3)]],
    constant RopePostNormArgs& args [[buffer(4)]],
    uint group [[threadgroup_position_in_grid]],
    uint simd [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]])
{
    const uint row_idx = group * 4 + simd;
    if (row_idx >= args.q_rows + args.k_rows) return;
    const bool is_q = row_idx < args.q_rows;
    const uint row = is_q ? row_idx : row_idx - args.q_rows;
    const uint heads = is_q ? args.q_heads : args.kv_heads;
    device float* values = (is_q ? q : k) + (size_t)row * 128;
    const device float* weight = is_q ? qn : kn;
    const float p = (float)(args.position + (int)(row / heads));
    const float2 pair(lane, lane + 32u);
    const float2 angle = p / pow(float2(args.freq_base), pair * (1.0f / 64.0f));
    const float2 c = cos(angle);
    const float2 s = sin(angle);
    const float2 a(values[lane], values[lane + 32]);
    const float2 b(values[lane + 64], values[lane + 96]);
    const float2 x = a * c - b * s;
    const float2 y = a * s + b * c;
    const float2 squares = x * x + y * y;
    const float denom = rsqrt(simd_sum(squares.x + squares.y) * (1.0f / 128.0f) + args.eps);
    values[lane] = x.x * denom * weight[lane];
    values[lane + 32] = x.y * denom * weight[lane + 32];
    values[lane + 64] = y.x * denom * weight[lane + 64];
    values[lane + 96] = y.y * denom * weight[lane + 96];
}

// =========================================================================
// Flash-attention style kernel (single-token decode)
//   One threadgroup per query head; tsize=128 threads cooperate.
//   Processes KV in blocks of BLOCK=128 positions with online softmax:
//     - per block: cooperative score computation, block-max via reduction,
//       block sumexp, then each thread accumulates acc[d_subset] += w*v
//       using threadgroup weights and q-broadcast.
//   Online softmax merges blocks: m_new = max(m_run, m_block);
//     acc *= exp(m_run - m_new); block_partial *= exp(m_block - m_new);
//     acc += block_partial; l likewise.
//   Handles GQA (kv_head = h / group) and arbitrary seq_len with fixed
//   threadgroup memory (~2.5KB for head_dim <= 256).
//
// Layout note: both host and device KV paths share this kernel. The KV base
// offset (in elements) is passed via kv_base; host path passes 0, device path
// passes layer*capacity*num_kv_heads*head_dim.
// =========================================================================
kernel void mllm_attention_flash(
    device float* out            [[buffer(0)]],
    const device float* q        [[buffer(1)]],
    const device float* keys     [[buffer(2)]],
    const device float* values    [[buffer(3)]],
    constant uint& num_heads     [[buffer(4)]],
    constant uint& num_kv_heads  [[buffer(5)]],
    constant uint& head_dim      [[buffer(6)]],
    constant uint& seq_len       [[buffer(7)]],
    constant float& scale        [[buffer(8)]],
    constant ulong& kv_base      [[buffer(9)]],
    uint tid   [[thread_index_in_threadgroup]],
    uint tgid  [[threadgroup_position_in_grid]],
    uint tsize [[threads_per_threadgroup]],
    threadgroup float* tg_q   [[threadgroup(0)]],
    threadgroup float* tg_sc  [[threadgroup(1)]],
    threadgroup float* tg_acc [[threadgroup(2)]],
    threadgroup float* tg_red [[threadgroup(3)]])
{
    constexpr uint BLOCK = 128;
    const uint h = tgid;
    if (h >= num_heads) return;
    const uint group = num_heads / num_kv_heads;
    const uint kv_head = h / group;
    const size_t kv_stride = (size_t)num_kv_heads * head_dim;
    const device float* kb = keys + kv_base + (size_t)kv_head * head_dim;
    const device float* vb = values + kv_base + (size_t)kv_head * head_dim;
    const device float* qh = q + (size_t)h * head_dim;

    // Load q into threadgroup memory for broadcast-friendly access.
    for (uint i = tid; i < head_dim; i += tsize) tg_q[i] = qh[i];
    // Init output accumulator.
    for (uint i = tid; i < head_dim; i += tsize) tg_acc[i] = 0.0f;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float m_run = -INFINITY;
    float l_run = 0.0f;

    for (uint j0 = 0; j0 < seq_len; j0 += BLOCK) {
        const uint bl = min(BLOCK, seq_len - j0);

        // Stage A: cooperative score computation.
        // Thread tid computes score for position j = j0 + tid (if in range).
        float s = -INFINITY;
        if (tid < bl) {
            const device float* kj = kb + (size_t)(j0 + tid) * kv_stride;
            float dot = 0.0f;
            for (uint dd = 0; dd < head_dim; ++dd) {
                dot += tg_q[dd] * kj[dd];
            }
            s = dot * scale;
        }
        tg_sc[tid] = s;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Stage B: block-max via tree reduction.
        tg_red[tid] = s;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint st = BLOCK / 2; st > 0; st >>= 1) {
            if (tid < st) tg_red[tid] = max(tg_red[tid], tg_red[tid + st]);
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        const float m_block = tg_red[0];
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Stage C: compute weights w = exp(s - m_block); accumulate block sumexp.
        float w = (tid < bl) ? exp(tg_sc[tid] - m_block) : 0.0f;
        tg_sc[tid] = w;
        tg_red[tid] = w;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint st = BLOCK / 2; st > 0; st >>= 1) {
            if (tid < st) tg_red[tid] += tg_red[tid + st];
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        const float sum_block = tg_red[0];
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Stage D: merge block into running acc using online softmax.
        const float m_new = max(m_run, m_block);
        const float corr_old = exp(m_run - m_new);
        const float corr_new = exp(m_block - m_new);

        // Rescale and add block partial: each thread handles dims
        // d = tid, tid+tsize, tid+2*tsize, ... (coalesced V reads).
        for (uint d = tid; d < head_dim; d += tsize) {
            float p = 0.0f;
            for (uint jj = 0; jj < bl; ++jj) {
                p += tg_sc[jj] * vb[(size_t)(j0 + jj) * kv_stride + d];
            }
            tg_acc[d] = tg_acc[d] * corr_old + p * corr_new;
        }
        l_run = l_run * corr_old + sum_block * corr_new;
        m_run = m_new;
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    // Final write: out[h, d] = acc / l_run.
    for (uint d = tid; d < head_dim; d += tsize) {
        out[(size_t)h * head_dim + d] = tg_acc[d] / l_run;
    }
}

// =========================================================================
// Decode attention specialization constants (shared by both decode kernels).
//
// The per-thread state of both decode attention kernels lives in local arrays
// (qreg / acc) indexed by `g * DMAX + i`. Indexing a local array with a RUNTIME
// index forces it out of the register file into stack memory, which is what
// made the 8-heads-per-key inner loop of mllm_attention_decode_gqa cost ~45 ns
// per key instead of ~12 ns. Making the two loop bounds function constants
// keeps the arrays in registers and lets both loops unroll; the host builds one
// pipeline per (group, dpl) pair.
// =========================================================================
constant uint mllm_dec_gqa_group [[function_constant(3)]]; // num_heads / num_kv_heads
constant uint mllm_dec_gqa_dpl [[function_constant(4)]];   // head_dim / 32

// =========================================================================
// Decode flash attention (single query row). One threadgroup per head;
// the 8 simdgroups of the group each own a contiguous slice of the KV
// sequence and run online softmax fully lane-local (no barriers in the hot
// loop): lanes permanently own head_dim/32 dims, scores reduce with one
// simd_sum per position. Simdgroup partials are merged once at the end
// through threadgroup memory. Requires head_dim % 32 == 0, head_dim <= 256.
// =========================================================================
kernel void mllm_attention_decode(
device float* out            [[buffer(0)]],
const device float* q        [[buffer(1)]],
const device float* keys     [[buffer(2)]],
const device float* values   [[buffer(3)]],
constant uint& num_heads     [[buffer(4)]],
constant uint& num_kv_heads  [[buffer(5)]],
constant uint& head_dim      [[buffer(6)]],
constant uint& seq_len       [[buffer(7)]],
constant float& scale        [[buffer(8)]],
constant ulong& kv_base      [[buffer(9)]],
uint lane [[thread_index_in_simdgroup]],
uint sg   [[simdgroup_index_in_threadgroup]],
uint nsg  [[simdgroups_per_threadgroup]],
uint tgid [[threadgroup_position_in_grid]],
threadgroup float* tg_mem [[threadgroup(0)]])
{
const uint h = tgid;
if (h >= num_heads) return;
const uint group = num_heads / num_kv_heads;
const uint kv_head = h / group;
const size_t kv_stride = (size_t)num_kv_heads * head_dim;
const device float* kb = keys + kv_base + (size_t)kv_head * head_dim;
const device float* vb = values + kv_base + (size_t)kv_head * head_dim;
const device float* qh = q + (size_t)h * head_dim;

const uint dpl = mllm_dec_gqa_dpl;  // dims per lane (head_dim <= 256 -> <= 8)

float qreg[8];
float acc[8];
for (uint i = 0; i < dpl; ++i) {
qreg[i] = qh[lane * dpl + i];
acc[i] = 0.0f;
}

float m_run = -INFINITY;
float l_run = 0.0f;

const uint T = (seq_len + nsg - 1) / nsg;
const uint j_begin = sg * T;
const uint j_end = min(j_begin + T, seq_len);

for (uint j = j_begin; j < j_end; ++j) {
const device float* kj = kb + (size_t)j * kv_stride;
float dot = 0.0f;
for (uint i = 0; i < dpl; ++i) {
dot += qreg[i] * kj[lane * dpl + i];
}
const float s = simd_sum(dot) * scale;
const float m_new = max(m_run, s);
const float corr = exp(m_run - m_new);
const float w = exp(s - m_new);
const device float* vj = vb + (size_t)j * kv_stride;
for (uint i = 0; i < dpl; ++i) {
acc[i] = acc[i] * corr + w * vj[lane * dpl + i];
}
l_run = l_run * corr + w;
m_run = m_new;
}

// Merge simdgroup partials: per-sg entry = [head_dim acc, m, l].
threadgroup float* my = tg_mem + sg * (head_dim + 2);
for (uint i = 0; i < dpl; ++i) {
my[lane * dpl + i] = acc[i];
}
if (lane == 0) {
my[head_dim] = m_run;
my[head_dim + 1] = l_run;
}
threadgroup_barrier(mem_flags::mem_threadgroup);

if (sg == 0) {
float face[8];
for (uint i = 0; i < dpl; ++i) face[i] = 0.0f;
float M = -INFINITY;
float L = 0.0f;
for (uint sgi = 0; sgi < nsg; ++sgi) {
const threadgroup float* e = tg_mem + sgi * (head_dim + 2);
const float m2 = e[head_dim];
const float l2 = e[head_dim + 1];
if (l2 <= 0.0f) continue; // empty slice
const float Mn = max(M, m2);
const float c1 = exp(M - Mn);
const float c2 = exp(m2 - Mn);
for (uint i = 0; i < dpl; ++i) {
face[i] = face[i] * c1 + e[lane * dpl + i] * c2;
}
L = L * c1 + l2 * c2;
M = Mn;
}
const float inv = 1.0f / L;
for (uint i = 0; i < dpl; ++i) {
out[(size_t)h * head_dim + lane * dpl + i] = face[i] * inv;
}
}
}

// =========================================================================
// GQA-aware decode attention (single query row), split over the sequence.
//
// mllm_attention_decode runs one threadgroup per *query* head, so with
// num_heads / num_kv_heads = 8 the same KV rows are re-read 8 times. Here one
// threadgroup covers (KV head, sequence split): every key is read once and
// scored against all `group` query heads sharing that KV head, which cuts the
// K/V traffic by `group`. The 8 simdgroups of the group further split the
// slice and each writes its own partial (no threadgroup memory, no barriers);
// mllm_attention_decode_gqa_merge reduces the partials.
//
// `group` and `dpl` (head_dim / 32) are FUNCTION CONSTANTS, not runtime
// arguments: the per-thread state is `qreg[GMAX * DMAX]` / `acc[GMAX * DMAX]`,
// and indexing a local array with a runtime index forces it out of the
// register file into stack memory. With the loop bounds known at compile time
// the arrays stay in registers and both loops unroll, which is what makes the
// 8-heads-per-key inner loop cheap. The host builds one pipeline per
// (group, dpl) pair.
//
// Requires head_dim % 32 == 0, head_dim <= 256, group <= 8.
// =========================================================================
kernel void mllm_attention_decode_gqa(
    device float* partial_acc     [[buffer(0)]], // [kv_head, part, group, head_dim]
    device float* partial_stat    [[buffer(1)]], // [kv_head, part, group, 2] (m, l)
    const device float* q         [[buffer(2)]], // [num_heads, head_dim]
    const device float* keys      [[buffer(3)]],
    const device float* values    [[buffer(4)]],
    constant uint& num_heads      [[buffer(5)]],
    constant uint& num_kv_heads   [[buffer(6)]],
    constant uint& head_dim       [[buffer(7)]],
    constant uint& seq_len        [[buffer(8)]],
    constant float& scale         [[buffer(9)]],
    constant ulong& kv_base       [[buffer(10)]],
    constant uint& num_splits     [[buffer(11)]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint nsg  [[simdgroups_per_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]])
{
    constexpr uint GMAX = 8;
    constexpr uint DMAX = 8; // head_dim / 32

    const uint kv_head = tgid.x;
    const uint split = tgid.y;
    const uint group = mllm_dec_gqa_group;
    if (kv_head >= num_kv_heads || split >= num_splits || group > GMAX) return;

    const size_t kv_stride = (size_t)num_kv_heads * head_dim;
    const device float* kb = keys + kv_base + (size_t)kv_head * head_dim;
    const device float* vb = values + kv_base + (size_t)kv_head * head_dim;
    const device float* qg = q + (size_t)(kv_head * group) * head_dim;
    const uint dpl = mllm_dec_gqa_dpl;

    float qreg[GMAX * DMAX];
    float acc[GMAX * DMAX];
    float m_run[GMAX];
    float l_run[GMAX];
    for (uint g = 0; g < group; ++g) {
        const device float* qh = qg + (size_t)g * head_dim;
        for (uint i = 0; i < dpl; ++i) {
            qreg[g * DMAX + i] = qh[lane * dpl + i];
            acc[g * DMAX + i] = 0.0f;
        }
        m_run[g] = -INFINITY;
        l_run[g] = 0.0f;
    }

    const uint T = (seq_len + num_splits - 1) / num_splits;
    const uint s_begin = split * T;
    const uint s_end = min(s_begin + T, seq_len);
    const uint chunk = (s_end > s_begin) ? (s_end - s_begin + nsg - 1) / nsg : 0;
    const uint j_begin = s_begin + sg * chunk;
    const uint j_end = min(j_begin + chunk, s_end);

    for (uint j = j_begin; j < j_end; ++j) {
        const device float* kj = kb + (size_t)j * kv_stride;
        const device float* vj = vb + (size_t)j * kv_stride;
        float kreg[DMAX];
        float vreg[DMAX];
        for (uint i = 0; i < dpl; ++i) {
            kreg[i] = kj[lane * dpl + i];
            vreg[i] = vj[lane * dpl + i];
        }
        for (uint g = 0; g < group; ++g) {
            float dot = 0.0f;
            for (uint i = 0; i < dpl; ++i) {
                dot += qreg[g * DMAX + i] * kreg[i];
            }
            const float s = simd_sum(dot) * scale;
            const float m_new = max(m_run[g], s);
            const float corr = exp(m_run[g] - m_new);
            const float w = exp(s - m_new);
            for (uint i = 0; i < dpl; ++i) {
                acc[g * DMAX + i] = acc[g * DMAX + i] * corr + w * vreg[i];
            }
            l_run[g] = l_run[g] * corr + w;
            m_run[g] = m_new;
        }
    }

    // One partial per (kv_head, part, g); l == 0 marks an empty slice.
    const uint part = split * nsg + sg;
    const size_t base = ((size_t)kv_head * num_splits * nsg + part) * group;
    for (uint g = 0; g < group; ++g) {
        const size_t o = base + g;
        for (uint i = 0; i < dpl; ++i) {
            partial_acc[o * head_dim + lane * dpl + i] = acc[g * DMAX + i];
        }
        if (lane == 0) {
            partial_stat[o * 2] = m_run[g];
            partial_stat[o * 2 + 1] = (j_end > j_begin) ? l_run[g] : 0.0f;
        }
    }
}

// Merge the (split x simdgroup) partials of mllm_attention_decode_gqa.
// One thread per (head, dim).
kernel void mllm_attention_decode_gqa_merge(
    device float* out             [[buffer(0)]], // [num_heads, head_dim]
    const device float* partial_acc  [[buffer(1)]],
    const device float* partial_stat [[buffer(2)]],
    constant uint& num_heads      [[buffer(3)]],
    constant uint& num_kv_heads   [[buffer(4)]],
    constant uint& head_dim       [[buffer(5)]],
    constant uint& num_parts      [[buffer(6)]],
    uint tid  [[thread_index_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]])
{
    const uint d = tid;
    const uint h = tgid.y;
    if (d >= head_dim || h >= num_heads) return;
    const uint group = num_heads / num_kv_heads;
    const uint kv_head = h / group;
    const uint g = h - kv_head * group;

    float face = 0.0f;
    float M = -INFINITY;
    float L = 0.0f;
    for (uint p = 0; p < num_parts; ++p) {
        const size_t o = ((size_t)kv_head * num_parts + p) * group + g;
        const float l2 = partial_stat[o * 2 + 1];
        if (l2 <= 0.0f) continue;
        const float m2 = partial_stat[o * 2];
        const float Mn = max(M, m2);
        const float c1 = exp(M - Mn);
        const float c2 = exp(m2 - Mn);
        face = face * c1 + partial_acc[o * head_dim + d] * c2;
        L = L * c1 + l2 * c2;
        M = Mn;
    }
    out[(size_t)h * head_dim + d] = (L > 0.0f) ? face / L : 0.0f;
}

// =========================================================================
// GQA decode attention with threadgroup-memory partial folding.
//
// mllm_attention_decode_gqa writes one partial per (kv_head, split,
// simdgroup) to GLOBAL memory and reduces them in a second kernel. At the OCR
// decode length (870 keys, 16 splits x 8 simdgroups x 2 kv heads) that round
// trip costs more than the attention itself: 256 partials x 8 query heads x
// 128 dims = 1 MiB written and read back, plus a merge dispatch whose
// 128-iteration serial loop runs on only 16 threadgroups. Measured chained:
// ~52 us of fixed cost, independent of seq_len.
//
// This variant keeps the "read every key once for all `group` query heads"
// property and the same sequence split, but folds the simdgroups of one split
// through THREADGROUP memory first, so only ONE partial per (kv_head, split)
// reaches global memory — 8x less traffic and an 8x shorter merge loop. The
// price is threadgroup memory: nsg * group * (head_dim + 2) floats, which the
// host caps at 32 KiB (it picks nsg = 8 or 4 and falls back to
// mllm_attention_decode_gqa when neither fits).
//
// Partial layout matches mllm_attention_decode_gqa_merge with
// num_parts == num_splits, so the same merge kernel consumes it.
//
// Requires head_dim % 32 == 0, head_dim <= 256, group <= 8.
// =========================================================================
kernel void mllm_attention_decode_gqa_tg(
    device float* partial_acc     [[buffer(0)]], // [kv_head, split, group, head_dim]
    device float* partial_stat    [[buffer(1)]], // [kv_head, split, group, 2] (m, l)
    const device float* q         [[buffer(2)]], // [num_heads, head_dim]
    const device float* keys      [[buffer(3)]],
    const device float* values    [[buffer(4)]],
    constant uint& num_heads      [[buffer(5)]],
    constant uint& num_kv_heads   [[buffer(6)]],
    constant uint& head_dim       [[buffer(7)]],
    constant uint& seq_len        [[buffer(8)]],
    constant float& scale         [[buffer(9)]],
    constant ulong& kv_base       [[buffer(10)]],
    constant uint& num_splits     [[buffer(11)]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint nsg  [[simdgroups_per_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]],
    threadgroup float* tg [[threadgroup(0)]])
{
    constexpr uint GMAX = 8;
    constexpr uint DMAX = 8; // head_dim / 32

    const uint kv_head = tgid.x;
    const uint split = tgid.y;
    const uint group = mllm_dec_gqa_group;
    // Uniform across the threadgroup, so the barrier below stays well defined.
    if (kv_head >= num_kv_heads || split >= num_splits || group > GMAX) return;

    const size_t kv_stride = (size_t)num_kv_heads * head_dim;
    const device float* kb = keys + kv_base + (size_t)kv_head * head_dim;
    const device float* vb = values + kv_base + (size_t)kv_head * head_dim;
    const device float* qg = q + (size_t)(kv_head * group) * head_dim;
    const uint dpl = mllm_dec_gqa_dpl;

    float qreg[GMAX * DMAX];
    float acc[GMAX * DMAX];
    float m_run[GMAX];
    float l_run[GMAX];
    for (uint g = 0; g < group; ++g) {
        const device float* qh = qg + (size_t)g * head_dim;
        for (uint i = 0; i < dpl; ++i) {
            qreg[g * DMAX + i] = qh[lane * dpl + i];
            acc[g * DMAX + i] = 0.0f;
        }
        m_run[g] = -INFINITY;
        l_run[g] = 0.0f;
    }

    const uint T = (seq_len + num_splits - 1) / num_splits;
    const uint s_begin = split * T;
    const uint s_end = min(s_begin + T, seq_len);
    const uint chunk = (s_end > s_begin) ? (s_end - s_begin + nsg - 1) / nsg : 0;
    const uint j_begin = s_begin + sg * chunk;
    const uint j_end = min(j_begin + chunk, s_end);

    for (uint j = j_begin; j < j_end; ++j) {
        const device float* kj = kb + (size_t)j * kv_stride;
        const device float* vj = vb + (size_t)j * kv_stride;
        float kreg[DMAX];
        float vreg[DMAX];
        for (uint i = 0; i < dpl; ++i) {
            kreg[i] = kj[lane * dpl + i];
            vreg[i] = vj[lane * dpl + i];
        }
        for (uint g = 0; g < group; ++g) {
            float dot = 0.0f;
            for (uint i = 0; i < dpl; ++i) {
                dot += qreg[g * DMAX + i] * kreg[i];
            }
            const float s = simd_sum(dot) * scale;
            const float m_new = max(m_run[g], s);
            const float corr = exp(m_run[g] - m_new);
            const float w = exp(s - m_new);
            for (uint i = 0; i < dpl; ++i) {
                acc[g * DMAX + i] = acc[g * DMAX + i] * corr + w * vreg[i];
            }
            l_run[g] = l_run[g] * corr + w;
            m_run[g] = m_new;
        }
    }

    // One partial per (simdgroup, query head): [head_dim acc, m, l].
    const uint slot = head_dim + 2;
    for (uint g = 0; g < group; ++g) {
        threadgroup float* e = tg + (size_t)(sg * group + g) * slot;
        for (uint i = 0; i < dpl; ++i) {
            e[lane * dpl + i] = acc[g * DMAX + i];
        }
        if (lane == 0) {
            e[head_dim] = m_run[g];
            e[head_dim + 1] = (j_end > j_begin) ? l_run[g] : 0.0f;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Simdgroup 0 folds the nsg partials of every query head into the single
    // global partial of this (kv_head, split). l == 0 marks an empty slice
    // (possible when seq_len < num_splits * nsg).
    if (sg == 0) {
        const size_t base = ((size_t)kv_head * num_splits + split) * group;
        for (uint g = 0; g < group; ++g) {
            float face[DMAX];
            for (uint i = 0; i < dpl; ++i) {
                face[i] = 0.0f;
            }
            float M = -INFINITY;
            float L = 0.0f;
            for (uint sgi = 0; sgi < nsg; ++sgi) {
                const threadgroup float* e = tg + (size_t)(sgi * group + g) * slot;
                const float l2 = e[head_dim + 1];
                if (l2 <= 0.0f) {
                    continue;
                }
                const float m2 = e[head_dim];
                const float Mn = max(M, m2);
                const float c1 = exp(M - Mn);
                const float c2 = exp(m2 - Mn);
                for (uint i = 0; i < dpl; ++i) {
                    face[i] = face[i] * c1 + e[lane * dpl + i] * c2;
                }
                L = L * c1 + l2 * c2;
                M = Mn;
            }
            const size_t o = base + g;
            for (uint i = 0; i < dpl; ++i) {
                partial_acc[o * head_dim + lane * dpl + i] = face[i];
            }
            if (lane == 0) {
                partial_stat[o * 2] = M;
                partial_stat[o * 2 + 1] = L;
            }
        }
    }
}

// Legacy mllm_attention_kv is replaced by mllm_attention_flash above.
// Host path and device path both use mllm_attention_flash; the device path
// passes kv_base = layer * capacity * num_kv_heads * head_dim.

// =========================================================================
// Batched flash attention (prefill) — same math as mllm_attention_flash,
// but one threadgroup per (head, query row). Query row i attends to exactly
// the first seq_base + i KV entries (i.e. seq_base = start_pos + 1 makes
// masking strict causal). 2D dispatch: x = head, y = query row.
// q layout:   [rows, num_heads, head_dim]
// out layout: [rows, num_heads * head_dim]
// =========================================================================
kernel void mllm_attention_flash_batch(
    device float* out            [[buffer(0)]],
    const device float* q        [[buffer(1)]],
    const device float* keys     [[buffer(2)]],
    const device float* values    [[buffer(3)]],
    constant uint& num_heads     [[buffer(4)]],
    constant uint& num_kv_heads  [[buffer(5)]],
    constant uint& head_dim      [[buffer(6)]],
    constant uint& seq_base      [[buffer(7)]],
    constant float& scale        [[buffer(8)]],
    constant ulong& kv_base      [[buffer(9)]],
    uint tid   [[thread_index_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint2 tg_sz [[threads_per_threadgroup]],
    threadgroup float* tg_q   [[threadgroup(0)]],
    threadgroup float* tg_sc  [[threadgroup(1)]],
    threadgroup float* tg_acc [[threadgroup(2)]],
    threadgroup float* tg_red [[threadgroup(3)]])
{
    constexpr uint BLOCK = 128;
    const uint tsize = tg_sz.x;
    const uint h = tgid.x;
    const uint row = tgid.y;
    if (h >= num_heads) return;
    const uint seq_len = seq_base + row; // causal prefix length for this row
    const uint group = num_heads / num_kv_heads;
    const uint kv_head = h / group;
    const size_t kv_stride = (size_t)num_kv_heads * head_dim;
    const device float* kb = keys + kv_base + (size_t)kv_head * head_dim;
    const device float* vb = values + kv_base + (size_t)kv_head * head_dim;
    const device float* qh = q + ((size_t)row * num_heads + h) * head_dim;

    // Load q into threadgroup memory for broadcast-friendly access.
    for (uint i = tid; i < head_dim; i += tsize) tg_q[i] = qh[i];
    // Init output accumulator.
    for (uint i = tid; i < head_dim; i += tsize) tg_acc[i] = 0.0f;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float m_run = -INFINITY;
    float l_run = 0.0f;

    for (uint j0 = 0; j0 < seq_len; j0 += BLOCK) {
        const uint bl = min(BLOCK, seq_len - j0);

        // Stage A: cooperative score computation.
        float s = -INFINITY;
        if (tid < bl) {
            const device float* kj = kb + (size_t)(j0 + tid) * kv_stride;
            float dot = 0.0f;
            for (uint dd = 0; dd < head_dim; ++dd) {
                dot += tg_q[dd] * kj[dd];
            }
            s = dot * scale;
        }
        tg_sc[tid] = s;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Stage B: block-max via tree reduction.
        tg_red[tid] = s;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint st = BLOCK / 2; st > 0; st >>= 1) {
            if (tid < st) tg_red[tid] = max(tg_red[tid], tg_red[tid + st]);
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        const float m_block = tg_red[0];
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Stage C: weights w = exp(s - m_block); block sumexp.
        float w = (tid < bl) ? exp(tg_sc[tid] - m_block) : 0.0f;
        tg_sc[tid] = w;
        tg_red[tid] = w;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint st = BLOCK / 2; st > 0; st >>= 1) {
            if (tid < st) tg_red[tid] += tg_red[tid + st];
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        const float sum_block = tg_red[0];
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Stage D: merge block into running acc using online softmax.
        const float m_new = max(m_run, m_block);
        const float corr_old = exp(m_run - m_new);
        const float corr_new = exp(m_block - m_new);

        for (uint d = tid; d < head_dim; d += tsize) {
            float p = 0.0f;
            for (uint jj = 0; jj < bl; ++jj) {
                p += tg_sc[jj] * vb[(size_t)(j0 + jj) * kv_stride + d];
            }
            tg_acc[d] = tg_acc[d] * corr_old + p * corr_new;
        }
        l_run = l_run * corr_old + sum_block * corr_new;
        m_run = m_new;
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    // Final write: out[row, h, d] = acc / l_run.
    device float* orow = out + (size_t)row * num_heads * head_dim + (size_t)h * head_dim;
    for (uint d = tid; d < head_dim; d += tsize) {
        orow[d] = tg_acc[d] / l_run;
    }
}

// =========================================================================
// SwiGLU
// out[i] = silu(gate[i]) * up[i]
// =========================================================================
kernel void mllm_swiglu(
    device float* out [[buffer(0)]],
    const device float* gate [[buffer(1)]],
    const device float* up   [[buffer(2)]],
    constant uint& n         [[buffer(3)]],
    uint gid [[thread_position_in_grid]])
{
    if (gid >= n) return;
    const float g = gate[gid];
    const float silu = g / (1.0f + exp(-g));
    out[gid] = silu * up[gid];
}

// =========================================================================
// AddInPlace
// x[i] += residual[i]
// =========================================================================
kernel void mllm_add_inplace(
    device float* x [[buffer(0)]],
    const device float* residual [[buffer(1)]],
    constant uint& n             [[buffer(2)]],
    uint gid [[thread_position_in_grid]])
{
    if (gid >= n) return;
    x[gid] += residual[gid];
}

// =========================================================================
// AddBiasInPlace
// x[b, i] += bias[i]
// =========================================================================
kernel void mllm_add_bias(
    device float* x [[buffer(0)]],
    const device float* bias [[buffer(1)]],
    constant uint& n           [[buffer(2)]],
    uint gid [[thread_position_in_grid]])
{
    x[gid] += bias[gid % n];
}

// =========================================================================
// AppendKV — copy K/V into the device KV cache buffer.
// KV layout: [num_layers, capacity, num_kv_heads, head_dim]
// src: [rows, num_kv_heads, head_dim] — `position` is the absolute position
// of src row 0; row b is stored at position + b (batched prefill; decode
// passes a single row).
// One thread per (row, element); dispatch rows * num_kv_heads * head_dim.
// =========================================================================
kernel void mllm_append_kv(
    device float* keys        [[buffer(0)]],
    device float* values      [[buffer(1)]],
    const device float* key   [[buffer(2)]],
    const device float* value [[buffer(3)]],
    constant uint& num_kv_heads [[buffer(4)]],
    constant uint& head_dim    [[buffer(5)]],
    constant uint& capacity    [[buffer(6)]],
    constant uint& layer       [[buffer(7)]],
    constant uint& position    [[buffer(8)]],
    uint gid [[thread_position_in_grid]])
{
    const uint elems = num_kv_heads * head_dim;
    const uint row = gid / elems;
    const uint e = gid % elems;

    const size_t layer_offset = (size_t)layer * (size_t)capacity * elems;
    const size_t pos_offset = ((size_t)position + (size_t)row) * elems;
    keys[layer_offset + pos_offset + e] = key[gid];
    values[layer_offset + pos_offset + e] = value[gid];
}

// =========================================================================
// Q8_0 fused dequant GEMV (split-K cooperative)
//   out[o] = sum_i x[i] * dequant(w[o, i])
// w layout (ggml Q8_0): [out_dim][num_blocks], block = {fp16 scale, 32 int8}
//   == 34 bytes.
// NT threads cooperate per output row (split-K); threadgroup reduction sums
// the NT partials. With NT=4 and tsize=256, each group covers 64 output rows,
// giving out_dim*4 threads → ~16x more threadgroups than the per-row kernel
// at out_dim=4096, dramatically improving GPU occupancy on Apple GPUs.
// =========================================================================
// =========================================================================
// Dequantization helpers for the batched-prefill MPS path. The MPS GEMM
// needs f32 weight matrices; quantized/f16 weights are dequantized once into
// a cached device buffer per weight.
// =========================================================================

// Q8_0 -> f32: one thread per 34-byte block ({fp16 scale, 32 int8}).
kernel void mllm_dequant_q8_0(
    const device uchar* src   [[buffer(0)]],
    device float* dst         [[buffer(1)]],
    uint gid [[thread_position_in_grid]])
{
    const device uchar* blk = src + gid * 34;
    ushort sbits = (ushort)blk[0] | ((ushort)blk[1] << 8);
    const float scale = as_type<half>(sbits);
    device float* out = dst + gid * 32;
    for (uint i = 0; i < 32; ++i) {
        out[i] = scale * (float)(char)blk[2 + i];
    }
}

// F16 -> f32: one thread per element.
kernel void mllm_dequant_f16(
    const device ushort* src [[buffer(0)]],
    device float* dst        [[buffer(1)]],
    uint gid [[thread_position_in_grid]])
{
    dst[gid] = (float)as_type<half>(src[gid]);
}

// Q4_0 -> f16 for the batched-prefill MPS path: one thread per 18-byte
// block ({fp16 scale, 16 packed nibbles}).  Low nibbles map to elements
// [0,16), high nibbles to [16,32); value = (nibble - 8) * scale.
kernel void mllm_dequant_q4_0_f16(
    const device uchar* src   [[buffer(0)]],
    device half* dst          [[buffer(1)]],
    uint gid [[thread_position_in_grid]])
{
    const device uchar* blk = src + gid * 18;
    ushort sbits = (ushort)blk[0] | ((ushort)blk[1] << 8);
    const half scale = as_type<half>(sbits);
    device half* out = dst + gid * 32;
    for (uint i = 0; i < 16; ++i) {
        const uchar packed = blk[2 + i];
        out[i] = scale * (half)((int)(packed & 0x0F) - 8);
        out[i + 16] = scale * (half)((int)(packed >> 4) - 8);
    }
}

// Q8_0 -> f16 for the batched-prefill MPS path: one thread per 34-byte
// block.  Halves both the per-weight cache memory and the MPS GEMM read
// bandwidth vs dequantizing to f32 (prefill is weight-bandwidth bound).
kernel void mllm_dequant_q8_0_f16(
    const device uchar* src   [[buffer(0)]],
    device half* dst          [[buffer(1)]],
    uint gid [[thread_position_in_grid]])
{
    const device uchar* blk = src + gid * 34;
    ushort sbits = (ushort)blk[0] | ((ushort)blk[1] << 8);
    const half scale = as_type<half>(sbits);
    device half* out = dst + gid * 32;
    for (uint i = 0; i < 32; ++i) {
        out[i] = scale * (half)(char)blk[2 + i];
    }
}

// Elementwise f32 -> f16 with explicit destination row pitch (elements), so
// the output can feed an MPS matrix layout directly.
kernel void mllm_cvt_f32_to_f16(
    const device float* src     [[buffer(0)]],
    device half* dst            [[buffer(1)]],
    constant uint& in_dim       [[buffer(2)]],
    constant uint& dst_row_elems [[buffer(3)]],
    uint gid [[thread_position_in_grid]])
{
    const uint r = gid / in_dim;
    const uint c = gid % in_dim;
    dst[r * dst_row_elems + c] = (half)src[gid];
}

// Elementwise f16 -> f32 with explicit source row pitch (elements); packs
// the MPS result matrix back into a dense f32 buffer.
kernel void mllm_cvt_f16_to_f32(
    const device half* src      [[buffer(0)]],
    device float* dst           [[buffer(1)]],
    constant uint& out_dim      [[buffer(2)]],
    constant uint& src_row_elems [[buffer(3)]],
    uint gid [[thread_position_in_grid]])
{
    const uint r = gid / out_dim;
    const uint c = gid % out_dim;
    dst[gid] = (float)src[r * src_row_elems + c];
}

kernel void mllm_gemv_q8_0(
device float* out        [[buffer(0)]],
const device float* x    [[buffer(1)]],
const device uchar* w    [[buffer(2)]],
constant uint& in_dim    [[buffer(3)]],
constant uint& out_dim   [[buffer(4)]],
uint tid   [[thread_index_in_threadgroup]],
uint tgid  [[threadgroup_position_in_grid]],
uint tsize [[threads_per_threadgroup]])
{
// One full simdgroup per output row: each lane dots one 34-byte block per
// iteration (or shares several), so the serial per-thread work is minimal
// and the reduction is a barrier-free simd_sum instead of threadgroup
// memory + barrier.
const uint rows_per_group = tsize / 32;
const uint lane = tid % 32;
const uint row = tgid * rows_per_group + (tid / 32);

float acc = 0.0f;
if (row < out_dim) {
const uint num_blocks = in_dim / 32;
const size_t row_stride = (size_t)num_blocks * 34;
const device uchar* wrow = w + (size_t)row * row_stride;
for (uint blk = lane; blk < num_blocks; blk += 32) {
const device uchar* b = wrow + (size_t)blk * 34;
const ushort sb = (ushort)b[0] | ((ushort)b[1] << 8);
const float scale = (float)as_type<half>(sb);
float dot = 0.0f;
#pragma unroll
for (uint j = 0; j < 32; ++j) {
int q = (int)b[2 + j];
if (q >= 128) q -= 256;
dot += x[blk * 32 + j] * (float)q;
}
acc += dot * scale;
}
}
acc = simd_sum(acc);
if (lane == 0 && row < out_dim) {
out[row] = acc;
}
}

// =========================================================================
// Q4_0 fused dequant GEMV (one simdgroup per output row)
//   out[o] = sum_i x[i] * dequant(w[o, i])
// w layout (ggml Q4_0): [out_dim][num_blocks], block = {fp16 scale, 16
//   packed nibbles} == 18 bytes.  Low nibbles -> elements [0,16), high
//   nibbles -> [16,32); value = (nibble - 8) * scale.
// Same structure as mllm_gemv_q8_0: each lane dots one 18-byte block per
// iteration, barrier-free simd_sum reduction.
// =========================================================================
kernel void mllm_gemv_q4_0(
    device float* out        [[buffer(0)]],
    const device float* x    [[buffer(1)]],
    const device uchar* w    [[buffer(2)]],
    constant uint& in_dim    [[buffer(3)]],
    constant uint& out_dim   [[buffer(4)]],
    uint tid   [[thread_index_in_threadgroup]],
    uint tgid  [[threadgroup_position_in_grid]],
    uint tsize [[threads_per_threadgroup]])
{
    const uint rows_per_group = tsize / 32;
    const uint lane = tid % 32;
    const uint row = tgid * rows_per_group + (tid / 32);

    float acc = 0.0f;
    if (row < out_dim) {
        const uint num_blocks = in_dim / 32;
        const size_t row_stride = (size_t)num_blocks * 18;
        const device uchar* wrow = w + (size_t)row * row_stride;
        for (uint blk = lane; blk < num_blocks; blk += 32) {
            const device uchar* b = wrow + (size_t)blk * 18;
            const ushort sb = (ushort)b[0] | ((ushort)b[1] << 8);
            const float scale = (float)as_type<half>(sb);
            float dot = 0.0f;
            #pragma unroll
            for (uint j = 0; j < 16; ++j) {
                const uchar packed = b[2 + j];
                const int lo = (int)(packed & 0x0F) - 8;
                const int hi = (int)(packed >> 4) - 8;
                dot += x[blk * 32 + j] * (float)lo +
                       x[blk * 32 + j + 16] * (float)hi;
            }
            acc += dot * scale;
        }
    }
    acc = simd_sum(acc);
    if (lane == 0 && row < out_dim) {
        out[row] = acc;
    }
}

// =========================================================================
// f16 GEMV (one simdgroup per output row)
//   out[o] = sum_i x[i] * w[o, i]  (w is f16)
// A whole simdgroup (32 lanes) cooperates on one row, 4 elements per lane
// per step, and the reduction is a barrier-free simd_sum. The previous
// NT=4 split-K variant needed threadgroup memory + a barrier per row and
// could not use full-width vector loads; measured chained throughput is
// what decode is sized against, so the geometry matters more than the
// arithmetic.
// Vector loads are only taken when in_dim % 4 == 0, which keeps every
// (row, lane) address 16-byte (float4) / 8-byte (half4) aligned.
// =========================================================================
kernel void mllm_gemv_f16(
    device float* out        [[buffer(0)]],
    const device float* x    [[buffer(1)]],
    const device half* w     [[buffer(2)]],
    constant uint& in_dim    [[buffer(3)]],
    constant uint& out_dim   [[buffer(4)]],
    uint tid   [[thread_index_in_threadgroup]],
    uint tgid  [[threadgroup_position_in_grid]],
    uint tsize [[threads_per_threadgroup]])
{
    const uint rows_per_group = tsize / 32;
    const uint lane = tid % 32;
    const uint row = tgid * rows_per_group + (tid / 32);

    float acc = 0.0f;
    if (row < out_dim) {
        const device half* wrow = w + (size_t)row * in_dim;
        if ((in_dim % 4) == 0) {
            for (uint i = lane * 4; i < in_dim; i += 128) {
                const float4 xv = *(const device float4*)(x + i);
                const half4 wv = *(const device half4*)(wrow + i);
                acc += dot(xv, float4(wv));
            }
        } else {
            for (uint i = lane; i < in_dim; i += 32) {
                acc += x[i] * (float)wrow[i];
            }
        }
    }
    acc = simd_sum(acc);
    if (lane == 0 && row < out_dim) {
        out[row] = acc;
    }
}

// =========================================================================
// Fused GEMV: compute N independent GEMVs sharing the same input x in one
// dispatch.  Up to MAX_FUSED=3 weights (Q/K/V) or 2 (gate/up).  The grid
// covers all output rows across all weights; each thread determines which
// weight segment it belongs to via cumulative offsets in the constant array.
//
// Buffers 0..N-1 = outputs, buffer N = input x, buffers N+1..2N = weights,
// buffer 2N+1 = constant params (out_dims[3], offsets[3], in_dim, n, count).
// =========================================================================

// Fused Q8_0 GEMV (max 3 weights)
kernel void mllm_gemv_q8_0_fused(
    device float* out0  [[buffer(0)]],
    device float* out1  [[buffer(1)]],
    device float* out2  [[buffer(2)]],
    const device float* x  [[buffer(3)]],
    const device uchar* w0 [[buffer(4)]],
    const device uchar* w1 [[buffer(5)]],
    const device uchar* w2 [[buffer(6)]],
    constant uint* params  [[buffer(7)]],  // [out0, out1, out2, off0, off1, off2, in_dim, n]
    uint tid   [[thread_index_in_threadgroup]],
    uint tgid  [[threadgroup_position_in_grid]],
    uint tsize [[threads_per_threadgroup]])
{
    // One full simdgroup per output row (see mllm_gemv_q8_0).
    const uint rows_per_group = tsize / 32;
    const uint lane = tid % 32;
    const uint row_global = tgid * rows_per_group + (tid / 32);

    const uint n = params[7];
    const uint in_dim = params[6];

    // Determine which weight segment this row belongs to. Row selection is
    // uniform across the whole simdgroup, so the early-out below never
    // diverges within a simdgroup (safe w.r.t. simd_sum later).
    const device uchar* wrow = nullptr;
    device float* outrow = nullptr;
    uint row = 0;

    if (n >= 1 && row_global < params[3]) { // offset[0] = 0
        wrow = w0;
        outrow = out0;
        row = row_global;
    } else if (n >= 2 && row_global < params[4]) { // offset[1] = out0
        wrow = w1;
        outrow = out1;
        row = row_global - params[3];
    } else if (n >= 3 && row_global < params[5]) { // offset[2] = out0+out1
        wrow = w2;
        outrow = out2;
        row = row_global - params[4];
    } else {
        return; // out of range
    }

    const uint num_blocks = in_dim / 32;
    const size_t row_stride = (size_t)num_blocks * 34;
    const device uchar* wr = wrow + (size_t)row * row_stride;

    float acc = 0.0f;
    for (uint blk = lane; blk < num_blocks; blk += 32) {
        const device uchar* b = wr + (size_t)blk * 34;
        const ushort sb = (ushort)b[0] | ((ushort)b[1] << 8);
        const float scale = (float)as_type<half>(sb);
        float dot = 0.0f;
        #pragma unroll
        for (uint j = 0; j < 32; ++j) {
            int q = (int)b[2 + j];
            if (q >= 128) q -= 256;
            dot += x[blk * 32 + j] * (float)q;
        }
        acc += dot * scale;
    }
    acc = simd_sum(acc);
    if (lane == 0) {
        outrow[row] = acc;
    }
}

// Fused Q4_0 GEMV (max 3 weights) — same fused-dispatch structure as
// mllm_gemv_q8_0_fused, with the Q4_0 18-byte block math from
// mllm_gemv_q4_0.
kernel void mllm_gemv_q4_0_fused(
    device float* out0  [[buffer(0)]],
    device float* out1  [[buffer(1)]],
    device float* out2  [[buffer(2)]],
    const device float* x  [[buffer(3)]],
    const device uchar* w0 [[buffer(4)]],
    const device uchar* w1 [[buffer(5)]],
    const device uchar* w2 [[buffer(6)]],
    constant uint* params  [[buffer(7)]],  // [out0, out1, out2, off0, off1, off2, in_dim, n]
    uint tid   [[thread_index_in_threadgroup]],
    uint tgid  [[threadgroup_position_in_grid]],
    uint tsize [[threads_per_threadgroup]])
{
    const uint rows_per_group = tsize / 32;
    const uint lane = tid % 32;
    const uint row_global = tgid * rows_per_group + (tid / 32);

    const uint n = params[7];
    const uint in_dim = params[6];

    const device uchar* wrow = nullptr;
    device float* outrow = nullptr;
    uint row = 0;

    if (n >= 1 && row_global < params[3]) {
        wrow = w0;
        outrow = out0;
        row = row_global;
    } else if (n >= 2 && row_global < params[4]) {
        wrow = w1;
        outrow = out1;
        row = row_global - params[3];
    } else if (n >= 3 && row_global < params[5]) {
        wrow = w2;
        outrow = out2;
        row = row_global - params[4];
    } else {
        return;
    }

    const uint num_blocks = in_dim / 32;
    const size_t row_stride = (size_t)num_blocks * 18;
    const device uchar* wr = wrow + (size_t)row * row_stride;

    float acc = 0.0f;
    for (uint blk = lane; blk < num_blocks; blk += 32) {
        const device uchar* b = wr + (size_t)blk * 18;
        const ushort sb = (ushort)b[0] | ((ushort)b[1] << 8);
        const float scale = (float)as_type<half>(sb);
        float dot = 0.0f;
        #pragma unroll
        for (uint j = 0; j < 16; ++j) {
            const uchar packed = b[2 + j];
            const int lo = (int)(packed & 0x0F) - 8;
            const int hi = (int)(packed >> 4) - 8;
            dot += x[blk * 32 + j] * (float)lo +
                   x[blk * 32 + j + 16] * (float)hi;
        }
        acc += dot * scale;
    }
    acc = simd_sum(acc);
    if (lane == 0) {
        outrow[row] = acc;
    }
}

// Fused f16 GEMV (max 3 weights) — one simdgroup per output row, same
// geometry and reduction as mllm_gemv_f16.
kernel void mllm_gemv_f16_fused(
    device float* out0  [[buffer(0)]],
    device float* out1  [[buffer(1)]],
    device float* out2  [[buffer(2)]],
    const device float* x  [[buffer(3)]],
    const device half* w0  [[buffer(4)]],
    const device half* w1  [[buffer(5)]],
    const device half* w2  [[buffer(6)]],
    constant uint* params  [[buffer(7)]],
    uint tid   [[thread_index_in_threadgroup]],
    uint tgid  [[threadgroup_position_in_grid]],
    uint tsize [[threads_per_threadgroup]])
{
    const uint rows_per_group = tsize / 32;
    const uint lane = tid % 32;
    const uint row_global = tgid * rows_per_group + (tid / 32);

    const uint n = params[7];
    const uint in_dim = params[6];

    // Row selection is uniform across the simdgroup, so the early-out never
    // diverges within one (safe w.r.t. the simd_sum below).
    const device half* wbase = nullptr;
    device float* outrow = nullptr;
    uint row = 0;

    if (n >= 1 && row_global < params[3]) {
        wbase = w0;
        outrow = out0;
        row = row_global;
    } else if (n >= 2 && row_global < params[4]) {
        wbase = w1;
        outrow = out1;
        row = row_global - params[3];
    } else if (n >= 3 && row_global < params[5]) {
        wbase = w2;
        outrow = out2;
        row = row_global - params[4];
    } else {
        return;
    }

    const device half* wrow = wbase + (size_t)row * in_dim;
    float acc = 0.0f;
    if ((in_dim % 4) == 0) {
        for (uint i = lane * 4; i < in_dim; i += 128) {
            const float4 xv = *(const device float4*)(x + i);
            const half4 wv = *(const device half4*)(wrow + i);
            acc += dot(xv, float4(wv));
        }
    } else {
        for (uint i = lane; i < in_dim; i += 32) {
            acc += x[i] * (float)wrow[i];
        }
    }
    acc = simd_sum(acc);
    if (lane == 0) {
        outrow[row] = acc;
    }
}

// Fused f32 GEMV (max 3 weights) — one simdgroup per output row.
kernel void mllm_gemv_f32_fused(
    device float* out0  [[buffer(0)]],
    device float* out1  [[buffer(1)]],
    device float* out2  [[buffer(2)]],
    const device float* x  [[buffer(3)]],
    const device float* w0 [[buffer(4)]],
    const device float* w1 [[buffer(5)]],
    const device float* w2 [[buffer(6)]],
    constant uint* params  [[buffer(7)]],
    uint tid   [[thread_index_in_threadgroup]],
    uint tgid  [[threadgroup_position_in_grid]],
    uint tsize [[threads_per_threadgroup]])
{
    const uint rows_per_group = tsize / 32;
    const uint lane = tid % 32;
    const uint row_global = tgid * rows_per_group + (tid / 32);

    const uint n = params[7];
    const uint in_dim = params[6];

    const device float* wbase = nullptr;
    device float* outrow = nullptr;
    uint row = 0;

    if (n >= 1 && row_global < params[3]) {
        wbase = w0;
        outrow = out0;
        row = row_global;
    } else if (n >= 2 && row_global < params[4]) {
        wbase = w1;
        outrow = out1;
        row = row_global - params[3];
    } else if (n >= 3 && row_global < params[5]) {
        wbase = w2;
        outrow = out2;
        row = row_global - params[4];
    } else {
        return;
    }

    const device float* wrow = wbase + (size_t)row * in_dim;
    float acc = 0.0f;
    if ((in_dim % 4) == 0) {
        for (uint i = lane * 4; i < in_dim; i += 128) {
            const float4 xv = *(const device float4*)(x + i);
            const float4 wv = *(const device float4*)(wrow + i);
            acc += dot(xv, wv);
        }
    } else {
        for (uint i = lane; i < in_dim; i += 32) {
            acc += x[i] * wrow[i];
        }
    }
    acc = simd_sum(acc);
    if (lane == 0) {
        outrow[row] = acc;
    }
}

// =========================================================================
// f32 GEMV (one simdgroup per output row)
//   out[o] = sum_i x[i] * w[o, i]  (w is f32)
// Same geometry as mllm_gemv_f16; see its comment.
// =========================================================================
kernel void mllm_gemv_f32(
    device float* out        [[buffer(0)]],
    const device float* x    [[buffer(1)]],
    const device float* w    [[buffer(2)]],
    constant uint& in_dim    [[buffer(3)]],
    constant uint& out_dim   [[buffer(4)]],
    uint tid   [[thread_index_in_threadgroup]],
    uint tgid  [[threadgroup_position_in_grid]],
    uint tsize [[threads_per_threadgroup]])
{
    const uint rows_per_group = tsize / 32;
    const uint lane = tid % 32;
    const uint row = tgid * rows_per_group + (tid / 32);

    float acc = 0.0f;
    if (row < out_dim) {
        const device float* wrow = w + (size_t)row * in_dim;
        if ((in_dim % 4) == 0) {
            for (uint i = lane * 4; i < in_dim; i += 128) {
                const float4 xv = *(const device float4*)(x + i);
                const float4 wv = *(const device float4*)(wrow + i);
                acc += dot(xv, wv);
            }
        } else {
            for (uint i = lane; i < in_dim; i += 32) {
                acc += x[i] * wrow[i];
            }
        }
    }
    acc = simd_sum(acc);
    if (lane == 0 && row < out_dim) {
        out[row] = acc;
    }
}

// =========================================================================
// Vision-encoder ops (LayerNorm / GELU / table-driven RoPE / full
// attention). Used by the multimodal vision tower and the rope-table LM
// prefill path; the causal LM decode path never touches them.
// =========================================================================

// LayerNorm with affine params (ViT family):
//   out[b, i] = (x[b, i] - mean_b) / sqrt(var_b + eps) * w[i] + b[i]
// One threadgroup per row; two threadgroup reductions (mean, then var).
kernel void mllm_layernorm(
    device float* out            [[buffer(0)]],
    const device float* x        [[buffer(1)]],
    const device float* w        [[buffer(2)]],
    const device float* b        [[buffer(3)]],
    constant uint& n             [[buffer(4)]],
    constant float& eps          [[buffer(5)]],
    constant uint& has_bias      [[buffer(6)]],
    uint tid   [[thread_index_in_threadgroup]],
    uint tgid  [[threadgroup_position_in_grid]],
    uint tsize [[threads_per_threadgroup]],
    threadgroup float* scratch   [[threadgroup(0)]])
{
    const uint row = tgid;
    const device float* xrow = x + (size_t)row * n;
    device float* orow = out + (size_t)row * n;

    float sum = 0.0f;
    for (uint i = tid; i < n; i += tsize) {
        sum += xrow[i];
    }
    scratch[tid] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint s = tsize / 2; s > 0; s >>= 1) {
        if (tid < s) {
            scratch[tid] += scratch[tid + s];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    const float mean = scratch[0] / (float)n;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float vs = 0.0f;
    for (uint i = tid; i < n; i += tsize) {
        const float d = xrow[i] - mean;
        vs += d * d;
    }
    scratch[tid] = vs;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint s = tsize / 2; s > 0; s >>= 1) {
        if (tid < s) {
            scratch[tid] += scratch[tid + s];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    const float inv = rsqrt(scratch[0] / (float)n + eps);

    for (uint i = tid; i < n; i += tsize) {
        float v = (xrow[i] - mean) * inv * w[i];
        if (has_bias != 0) {
            v += b[i];
        }
        orow[i] = v;
    }
}

// GELU in place. tanh_app != 0 selects the tanh approximation
// (SigLIP / ViT convention); 0 uses the exact erf form. MSL has no erf, so
// the exact path evaluates the Abramowitz & Stegun 7.1.26 rational
// approximation (|error| <= 1.5e-7 — far below fp32 activation noise).
kernel void mllm_gelu_inplace(
    device float* x              [[buffer(0)]],
    constant uint& n             [[buffer(1)]],
    constant uint& tanh_app      [[buffer(2)]],
    uint gid [[thread_position_in_grid]])
{
    if (gid >= n) return;
    const float v = x[gid];
    float r;
    if (tanh_app != 0) {
        const float u = 0.7978845608028654f * (v + 0.044715f * v * v * v);
        // Metal's fast-math tanh overflows (exp(2u) > FLT_MAX) for |u| >~
        // 44 and returns NaN — deep PaddleOCR-VL ViT layers hit activations
        // >10 where u exceeds that. tanh is saturated to +-1 (error < 4e-7)
        // for |u| > 15, so clamping is exact for practical purposes.
        const float uc = clamp(u, -15.0f, 15.0f);
        r = 0.5f * v * (1.0f + tanh(uc));
    } else {
        const float z = fabs(v) * 0.7071067811865476f;
        const float t = 1.0f / (1.0f + 0.3275911f * z);
        const float p = (((((1.061405429f * t - 1.453152027f) * t) +
                           1.421413741f) * t - 0.284496736f) * t +
                         0.254829592f) * t;
        const float ez = 1.0f - p * exp(-z * z);
        r = 0.5f * v * (1.0f + copysign(ez, v));
    }
    x[gid] = r;
}

// Table-driven RoPE (neox pairing): geometry is computed on the host
// (2D vision rope / 3D mrope), the kernel only applies the rotation.
// q, k: [rows, num_heads, head_dim]; cos/sin: [rows, head_dim] f32.
//   x'[i]       = x[i] * cos[i]       - x[i + d/2] * sin[i]
//   x'[i + d/2] = x[i] * sin[i]       + x[i + d/2] * cos[i + d/2]
// Grid covers q pairs then k pairs (same split as mllm_rope).
kernel void mllm_rope_apply(
    device float* q              [[buffer(0)]],
    device float* k              [[buffer(1)]],
    const device float* cs       [[buffer(2)]],
    const device float* sn       [[buffer(3)]],
    constant uint& q_heads       [[buffer(4)]],
    constant uint& k_heads       [[buffer(5)]],
    constant uint& rows          [[buffer(6)]],
    constant uint& head_dim      [[buffer(7)]],
    uint gid [[thread_position_in_grid]])
{
    const uint hd2 = head_dim / 2;
    const uint q_pairs = rows * q_heads * hd2;

    device float* ptr;
    uint heads;
    uint h;
    uint i;
    if (gid < q_pairs) {
        ptr = q;
        heads = q_heads;
        h = gid / hd2;
        i = gid % hd2;
    } else {
        const uint g2 = gid - q_pairs;
        ptr = k;
        heads = k_heads;
        h = g2 / hd2;
        i = g2 % hd2;
    }
    const uint row = h / heads;

    ptr += (size_t)h * head_dim + i;
    const size_t base = (size_t)row * head_dim + i;
    const float c = cs[base];
    const float s = sn[base];
    const float a = ptr[0];
    const float b = ptr[hd2];
    ptr[0] = a * c - b * s;
    ptr[hd2] = a * s + b * c;
}

// Full bidirectional multi-head self-attention (vision encoder): no causal
// mask, every query row attends to all n keys. Structure mirrors
// mllm_attention_flash_batch but with a constant prefix length and
// MHA layout (num_kv_heads == num_heads) supplied as flat tensors.
// q, k, v: [n, num_heads, head_dim]; out: [n, num_heads * head_dim].
// 2D dispatch: x = head, y = query row; 128 threads per group.
kernel void mllm_attention_full(
    device float* out            [[buffer(0)]],
    const device float* q        [[buffer(1)]],
    const device float* keys     [[buffer(2)]],
    const device float* values   [[buffer(3)]],
    constant uint& num_heads     [[buffer(4)]],
    constant uint& head_dim      [[buffer(5)]],
    constant uint& seq_len       [[buffer(6)]],
    constant float& scale        [[buffer(7)]],
    uint tid   [[thread_index_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint2 tg_sz [[threads_per_threadgroup]],
    threadgroup float* tg_q   [[threadgroup(0)]],
    threadgroup float* tg_sc  [[threadgroup(1)]],
    threadgroup float* tg_acc [[threadgroup(2)]],
    threadgroup float* tg_red [[threadgroup(3)]])
{
    constexpr uint BLOCK = 128;
    const uint tsize = tg_sz.x;
    const uint h = tgid.x;
    const uint row = tgid.y;
    if (h >= num_heads) return;
    const size_t row_stride = (size_t)num_heads * head_dim;
    const device float* kb = keys + (size_t)h * head_dim;
    const device float* vb = values + (size_t)h * head_dim;
    const device float* qh = q + (size_t)row * row_stride + (size_t)h * head_dim;

    // Load q into threadgroup memory for broadcast-friendly access.
    for (uint i = tid; i < head_dim; i += tsize) tg_q[i] = qh[i];
    // Init output accumulator.
    for (uint i = tid; i < head_dim; i += tsize) tg_acc[i] = 0.0f;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float m_run = -INFINITY;
    float l_run = 0.0f;

    for (uint j0 = 0; j0 < seq_len; j0 += BLOCK) {
        const uint bl = min(BLOCK, seq_len - j0);

        // Stage A: cooperative score computation.
        float s = -INFINITY;
        if (tid < bl) {
            const device float* kj = kb + (size_t)(j0 + tid) * row_stride;
            float dot = 0.0f;
            for (uint dd = 0; dd < head_dim; ++dd) {
                dot += tg_q[dd] * kj[dd];
            }
            s = dot * scale;
        }
        tg_sc[tid] = s;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Stage B: block-max via tree reduction.
        tg_red[tid] = s;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint st = BLOCK / 2; st > 0; st >>= 1) {
            if (tid < st) tg_red[tid] = max(tg_red[tid], tg_red[tid + st]);
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        const float m_block = tg_red[0];
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Stage C: weights w = exp(s - m_block); block sumexp.
        float w = (tid < bl) ? exp(tg_sc[tid] - m_block) : 0.0f;
        tg_sc[tid] = w;
        tg_red[tid] = w;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint st = BLOCK / 2; st > 0; st >>= 1) {
            if (tid < st) tg_red[tid] += tg_red[tid + st];
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        const float sum_block = tg_red[0];
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Stage D: merge block into running acc using online softmax.
        const float m_new = max(m_run, m_block);
        const float corr_old = exp(m_run - m_new);
        const float corr_new = exp(m_block - m_new);

        for (uint d = tid; d < head_dim; d += tsize) {
            float p = 0.0f;
            for (uint jj = 0; jj < bl; ++jj) {
                p += tg_sc[jj] * vb[(size_t)(j0 + jj) * row_stride + d];
            }
            tg_acc[d] = tg_acc[d] * corr_old + p * corr_new;
        }
        l_run = l_run * corr_old + sum_block * corr_new;
        m_run = m_new;
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    // Final write: out[row, h, d] = acc / l_run.
    device float* orow = out + (size_t)row * row_stride + (size_t)h * head_dim;
    for (uint d = tid; d < head_dim; d += tsize) {
        orow[d] = tg_acc[d] / l_run;
    }
}

// =========================================================================
// Generic batched GEMM fallbacks for the prefill path when the MPS matrix
// kernel cannot be used (odd inner/output dims that violate the MPS row
// alignment constraints — e.g. the 3*ps*ps*ps = 1179-column patch
// embedder). One thread per output element; B rows are read with float4
// vectorization and stay hot in L2 across the many batch rows.
//   out[r, c] = sum_i x[r, i] * w[c, i]
// =========================================================================
kernel void mllm_gemm_f32(
    device float* out        [[buffer(0)]],
    const device float* x    [[buffer(1)]],
    const device float* w    [[buffer(2)]],
    constant uint& in_dim    [[buffer(3)]],
    constant uint& out_dim   [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]])
{
    const uint c = gid.x;
    const uint r = gid.y;
    if (c >= out_dim) return;
    const device float* xr = x + (size_t)r * in_dim;
    const device float* wr = w + (size_t)c * in_dim;
    float acc = 0.0f;
    const uint vec_end = in_dim - (in_dim % 4u);
    for (uint i = 0; i < vec_end; i += 4) {
        const float4 xv = float4(xr[i], xr[i + 1], xr[i + 2], xr[i + 3]);
        const float4 wv = float4(wr[i], wr[i + 1], wr[i + 2], wr[i + 3]);
        acc += dot(xv, wv);
    }
    for (uint i = vec_end; i < in_dim; ++i) {
        acc += xr[i] * wr[i];
    }
    out[(size_t)r * out_dim + c] = acc;
}

kernel void mllm_gemm_f16(
    device float* out        [[buffer(0)]],
    const device float* x    [[buffer(1)]],
    const device half* w     [[buffer(2)]],
    constant uint& in_dim    [[buffer(3)]],
    constant uint& out_dim   [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]])
{
    const uint c = gid.x;
    const uint r = gid.y;
    if (c >= out_dim) return;
    const device float* xr = x + (size_t)r * in_dim;
    const device half* wr = w + (size_t)c * in_dim;
    float acc = 0.0f;
    for (uint i = 0; i < in_dim; ++i) {
        acc += xr[i] * (float)wr[i];
    }
    out[(size_t)r * out_dim + c] = acc;
}

// =========================================================================
// Row-wise softmax over a pitched 2D buffer (for the MPS-tiled vision
// attention): x[row, :] = softmax(x[row, :]) in place, columns [0, cols),
// row stride = row_pitch floats (padded area unused). One threadgroup per
// row; the max and sum reductions share one threadgroup scratch array.
// =========================================================================
kernel void mllm_row_softmax(
    device float* x          [[buffer(0)]],
    constant uint& cols      [[buffer(1)]],
    constant uint& row_pitch [[buffer(2)]],
    uint tid   [[thread_index_in_threadgroup]],
    uint tgid  [[threadgroup_position_in_grid]],
    uint tsize [[threads_per_threadgroup]],
    threadgroup float* scratch [[threadgroup(0)]])
{
    device float* row = x + (size_t)tgid * row_pitch;

    float m = -INFINITY;
    for (uint i = tid; i < cols; i += tsize) {
        m = max(m, row[i]);
    }
    scratch[tid] = m;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint s = tsize / 2; s > 0; s >>= 1) {
        if (tid < s) scratch[tid] = max(scratch[tid], scratch[tid + s]);
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    const float row_max = scratch[0];
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float s = 0.0f;
    for (uint i = tid; i < cols; i += tsize) {
        const float e = exp(row[i] - row_max);
        row[i] = e;
        s += e;
    }
    scratch[tid] = s;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint st = tsize / 2; st > 0; st >>= 1) {
        if (tid < st) scratch[tid] += scratch[tid + st];
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    const float inv = 1.0f / scratch[0];

    for (uint i = tid; i < cols; i += tsize) {
        row[i] = row[i] * inv;
    }
}

// =========================================================================
// Fused bidirectional vision attention (flash-style, f32, no causal mask).
//
// One threadgroup handles a 16-row query tile for one head; the 2
// simdgroups each own 8 rows. K/V stream by in 32-key blocks. The scores
// are computed as S^T = K Q^T with simdgroup 8x8 f32 matrix fragments:
// the K tiles load with the plain (non-transposed) simdgroup_load and
// Q^T is staged once per threadgroup with scalar code. (The transpose
// variant of simdgroup_load returns SCRAMBLED fragments for f32 on
// Apple GPUs -- verified empirically -- so no transpose loads are used
// anywhere in this kernel.)
//
// The S^T tile is staged key-major in threadgroup memory with a padded
// stride (conflict-free strided softmax reads), softmaxed per query row
// with simd reductions, and written back query-major so O += P V uses
// plain row-major fragments. The O accumulator lives in REGISTERS as one
// fragment per 8-wide dim tile; the online-softmax rescale by the per-row
// corr factor is a layout-safe fragment multiply by a diagonal matrix,
// skipped while no row max moved (corr == 1 for every row -- the common
// steady state once the maxima have settled).
//
// Requires: head_dim % 8 == 0, head_dim <= 80,
// n >= 8 (row-clamped fragment loads read 8 rows at a time).
// Grid: (ceil(n / 16), num_heads); 64 threads per group.
// q, k, v: [n, num_heads, head_dim]; out: [n, num_heads * head_dim].
// The softmax scale is folded into the softmax stage (Q is loaded raw).
// =========================================================================
constant uint mllm_attn_full_kt [[function_constant(0)]]; // head_dim / 8

kernel void mllm_attention_full_fused(
    device float* out            [[buffer(0)]],
    const device float* q        [[buffer(1)]],
    const device float* keys     [[buffer(2)]],
    const device float* values   [[buffer(3)]],
    constant uint& num_heads     [[buffer(4)]],
    constant uint& head_dim      [[buffer(5)]],
    constant uint& seq_len       [[buffer(6)]],
    constant float& scale        [[buffer(7)]],
    constant uint& kv_stride     [[buffer(8)]], // K/V row stride (== hd when pre-transposed)
    uint2 tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    threadgroup float* tg_s    [[threadgroup(0)]], // per-sg: Q^T staging / scores / epilogue
    threadgroup float* tg_stat [[threadgroup(1)]]) // per-sg: [8 m][8 l][8 c][64 diag]
{
    constexpr uint BM = 16;
    constexpr uint BN = 32;
    constexpr uint KT = 10; // max supported head_dim / 8
    constexpr uint SK = 9;  // padded key-major stride (bank-conflict free)

    const uint n = seq_len;
    const uint hd = head_dim;
    const uint kt = mllm_attn_full_kt;
    const uint h = tgid.y;
    const uint row0 = tgid.x * BM;
    const uint row_stride = num_heads * hd;
    const uint max_n8 = n - 8; // host guarantees n >= 8

    // Per-simdgroup views; every barrier below is simdgroup-local.
    const uint sg_base = sg * 8;
    const uint sg_s_stride = max(8 * hd, (uint)(BN * SK));
    threadgroup float* my_s = tg_s + sg * sg_s_stride;
    threadgroup float* my_m = tg_stat + sg * 88;
    threadgroup float* my_l = my_m + 8;
    threadgroup float* my_c = my_m + 16;
    threadgroup float* my_d = my_m + 24; // 8x8 diagonal rescale matrix

    if (lane < 8) {
        my_m[lane] = -INFINITY;
        my_l[lane] = 0.0f;
    }
    // Zero the diag staging; the O fragments are initialised from it.
    for (uint e = lane; e < 64; e += 32) my_d[e] = 0.0f;

    // Stage Q^T for this simdgroup's 8 query rows: my_s[d * 8 + i] holds
    // Q[qr + i][d]. Edge tiles clamp the fragment base row; padded rows
    // produce garbage that is never stored back.
    const uint sg_row = row0 + sg_base;
    const uint qr = min(sg_row, max_n8);
    const device float* qb = q + (size_t)qr * row_stride + (size_t)h * hd;
    for (uint e = lane; e < 8 * hd; e += 32) {
        const uint i = e / hd;
        const uint d = e - i * hd;
        my_s[d * 8 + i] = qb[(size_t)i * row_stride + d];
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);

    // Q^T fragments (dim, query) and zeroed O fragments, all held in
    // registers for the whole kernel.
    simdgroup_float8x8 qt[KT];
    simdgroup_float8x8 of[KT];
    for (uint kk = 0; kk < kt; ++kk) {
        simdgroup_load(qt[kk], my_s + kk * 64, 8);
        simdgroup_load(of[kk], my_d, 8); // zeros
    }
    simdgroup_barrier(mem_flags::mem_threadgroup); // my_s: now the score tile

    for (uint k0 = 0; k0 < n; k0 += BN) {
        // S^T = K Q^T: each fragment holds (key, query). Stored key-major
        // with the padded stride: my_s[(jj*8 + key) * SK + row].
        simdgroup_float8x8 st[BN / 8];
        for (uint jj = 0; jj < BN / 8; ++jj) {
            const uint kr = min(k0 + jj * 8, max_n8);
            // When the host pre-transposes K/V to [heads, n, hd] (kv_stride
            // == hd) the head offset is the plane base h*n*hd; with the
            // interleaved layout kv_stride == row_stride and the head offset
            // is h*hd. Same values, same fragment arithmetic.
            const device float* kb = keys + (size_t)kr * kv_stride +
                                     (kv_stride == hd ? (size_t)h * n * hd : (size_t)h * hd);
            for (uint kk = 0; kk < kt; ++kk) {
                simdgroup_float8x8 kf;
                simdgroup_load(kf, kb + kk * 8, kv_stride);
                if (kk == 0) {
                    simdgroup_multiply(st[jj], kf, qt[kk]);
                } else {
                    simdgroup_multiply_accumulate(st[jj], kf, qt[kk], st[jj]);
                }
            }
            simdgroup_store(st[jj], my_s + jj * 8 * SK, SK);
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);

        // Online softmax update: lane L owns score column L (key) of each
        // row; row max / sumexp are simdgroup reductions.
        //
        // Validity mask: column c of sub-tile jj holds key kr + c where
        // kr = min(k0 + jj*8, max_n8) may be clamped LEFT of the intended
        // base near the sequence tail. A column is a fresh, not-yet-seen
        // key iff c >= (k0 + jj*8) - kr; every key is covered exactly
        // once (key < n is implied since kr + 7 <= n - 1 always). The P
        // tile below pairs column jj*8+c with V row kr + c, so clamped
        // columns stay consistent between P and V.
        const uint lane_jj = lane >> 3;
        const uint lane_kc = lane & 7;
        const uint kbase = k0 + lane_jj * 8;
        const uint kshift = (kbase > max_n8) ? (kbase - max_n8) : 0;
        const bool key_valid = lane_kc >= kshift;
        // The tile is key-major with stride SK (coprime with 32, so the
        // strided per-row reads are bank-conflict free). Probs stay in
        // registers first so the query-major write-back below can
        // overwrite the key-major scores in place.
        float probs[8];
        for (uint r = 0; r < 8; ++r) {
            const float srow = key_valid ? my_s[lane * SK + r] * scale : -INFINITY;
            const float m_blk = simd_max(srow);
            const float m_old = my_m[r];
            const float m_new = max(m_old, m_blk);
            const float corr = exp(m_old - m_new); // first block: exp(-inf) = 0
            const float p = exp(srow - m_new);       // exp(-inf) = 0 on tail
            const float sum = simd_sum(p);
            probs[r] = p;
            if (lane == 0) {
                my_m[r] = m_new;
                my_l[r] = my_l[r] * corr + sum;
                my_c[r] = corr;
            }
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);

        // Write back query-major for the P V matmul: my_s[row * BN + key].
        // Safe in place: every score read above happened before the barrier.
        for (uint r = 0; r < 8; ++r) {
            my_s[r * BN + lane] = probs[r];
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);

        // Rescale the O fragments by the per-row corr via a diagonal
        // matrix multiply -- layout-safe, and skipped while no row max
        // moved (the common steady state).
        bool rescale = false;
        for (uint r = 0; r < 8; ++r) rescale = rescale || (my_c[r] != 1.0f);
        if (rescale) {
            for (uint e = lane; e < 64; e += 32) {
                my_d[e] = (e % 9 == 0) ? my_c[e / 9] : 0.0f; // diag: e == 9 * row
            }
            simdgroup_barrier(mem_flags::mem_threadgroup);
            simdgroup_float8x8 df;
            simdgroup_load(df, my_d, 8);
            for (uint dd = 0; dd < kt; ++dd) {
                simdgroup_multiply(of[dd], df, of[dd]);
            }
        }

        // O += P V. P fragments (query, key) come from the query-major
        // tile; V fragments (key, dim) stream from device memory.
        simdgroup_float8x8 pf[BN / 8];
        for (uint jj = 0; jj < BN / 8; ++jj) {
            simdgroup_load(pf[jj], my_s + jj * 8, BN);
        }
        for (uint dd = 0; dd < kt; ++dd) {
            for (uint jj = 0; jj < BN / 8; ++jj) {
                const uint vr = min(k0 + jj * 8, max_n8);
                simdgroup_float8x8 vf;
                simdgroup_load(vf,
                               values + (size_t)vr * kv_stride +
                                   (kv_stride == hd ? (size_t)h * n * hd : (size_t)h * hd) +
                                   dd * 8,
                               kv_stride);
                simdgroup_multiply_accumulate(of[dd], pf[jj], vf, of[dd]);
            }
        }
        simdgroup_barrier(mem_flags::mem_threadgroup); // my_s reuse next block
    }

    // Epilogue: stage O through my_s (dead after the last block), then
    // write valid rows. Fragment row r holds query row qr + r (clamped
    // near the tail); write only rows inside this tile's own window
    // [sg_row, sg_row + 8) so every row is written exactly once.
    for (uint dd = 0; dd < kt; ++dd) {
        simdgroup_store(of[dd], my_s + dd * 8, hd);
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    for (uint r = 0; r < 8; ++r) {
        const uint row = qr + r;
        if (row >= sg_row && row < n) {
            const float inv_l = 1.0f / my_l[r];
            for (uint d = lane; d < hd; d += 32) {
                out[(size_t)row * row_stride + (size_t)h * hd + d] = my_s[r * hd + d] * inv_l;
            }
        }
    }
}
// =========================================================================
// Fused causal prefill attention over the device KV cache (flash-style,
// f32, simdgroup 8x8 matrix fragments) — the LM prefill counterpart of
// mllm_attention_full_fused.
//
// One threadgroup handles a 16-row query tile for one head; the 2 simdgroups
// each own 8 query rows. K/V stream by in 32-key blocks from the device KV
// cache ([layer][capacity][num_kv_heads][hd], so the per-head row stride is
// num_kv_heads * hd). Scores are S^T = K Q^T with simdgroup 8x8 f32 matrix
// fragments: the K tiles load with the plain (non-transposed) simdgroup_load
// and Q^T is staged once per threadgroup with scalar code — the transpose
// variant of simdgroup_load returns SCRAMBLED fragments for f32 on Apple
// GPUs (verified empirically), so no transpose loads are used anywhere.
//
// Causal masking: query row i (within the chunk) attends to exactly the
// first seq_base + i KV entries. Per-simdgroup the 8 rows have limits that
// differ by at most 7, so the key loop runs to the LAST row's limit and
// every lane masks its own (row, key) pair against that row's limit. A key
// column is also dropped when the block base had to be clamped LEFT to keep
// the 8-row fragment load inside the KV buffer (the same "fresh column"
// rule as the vision kernel); those columns carry -inf scores, i.e. zero
// probability, so they contribute nothing to O regardless of which V row
// they read.
//
// The S^T tile is staged key-major in threadgroup memory with a padded
// stride (conflict-free strided softmax reads), softmaxed per query row
// with simd reductions, and written back query-major so O += P V uses plain
// row-major fragments. The O accumulator lives in threadgroup memory as
// [8][head_dim] (one load + one store per 8-wide dim tile per key block):
// at head_dim 128 the 16 f32 fragments it would need in registers fill the
// register file on their own. The online-softmax rescale by the per-row corr
// factor is a layout-safe fragment multiply by a diagonal matrix, skipped
// while no row max moved.
//
// Requires: head_dim % 8 == 0, head_dim <= 128, rows >= 8, capacity >= 8.
// Grid: (ceil(rows / 16), num_heads); 64 threads per group.
// q: [rows, num_heads, head_dim]; out: [rows, num_heads * head_dim].
// The softmax scale is folded into the softmax stage (Q is loaded raw).
// =========================================================================
// function_constant(1): index 0 is taken by the vision kernel above, and
// MSL requires every function constant in a library to have a unique index.
constant uint mllm_attn_causal_kt [[function_constant(1)]]; // head_dim / 8

kernel void mllm_attention_causal_fused(
    device float* out            [[buffer(0)]],
    const device float* q        [[buffer(1)]],
    const device float* keys     [[buffer(2)]],
    const device float* values   [[buffer(3)]],
    constant uint& num_heads     [[buffer(4)]],
    constant uint& num_kv_heads  [[buffer(5)]],
    constant uint& head_dim      [[buffer(6)]],
    constant uint& rows          [[buffer(7)]],  // query rows in this chunk
    constant uint& seq_base      [[buffer(8)]],  // KV entries visible to row 0
    constant float& scale        [[buffer(9)]],
    constant ulong& kv_base      [[buffer(10)]], // layer offset (elements)
    constant uint& kv_capacity   [[buffer(11)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint lane  [[thread_index_in_simdgroup]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    threadgroup float* tg_s    [[threadgroup(0)]], // per-sg: Q^T staging / scores / epilogue
    threadgroup float* tg_stat [[threadgroup(1)]]) // per-sg: [8 m][8 l][8 c][64 diag]
{
    constexpr uint BM = 16;
    constexpr uint BN = 32;
    constexpr uint KT = 16; // max supported head_dim / 8
    constexpr uint SK = 9;  // padded key-major stride (bank-conflict free)

    const uint n = rows;
    const uint hd = head_dim;
    const uint kt = mllm_attn_causal_kt;
    const uint h = tgid.y;
    const uint row0 = tgid.x * BM;
    const uint group = num_heads / num_kv_heads;
    const uint kv_head = h / group;
    const size_t kv_stride = (size_t)num_kv_heads * hd;
    const device float* kb = keys + kv_base + (size_t)kv_head * hd;
    const device float* vb = values + kv_base + (size_t)kv_head * hd;
    const uint row_stride = num_heads * hd;
    const uint max_n8 = n - 8;         // host guarantees n >= 8
    const uint cap8 = kv_capacity - 8; // host guarantees capacity >= 8

    // Per-simdgroup views; every barrier below is simdgroup-local.
    const uint sg_base = sg * 8;
    // Three regions: the 32x8 score tile (key-major stride 9 / query-major
    // 32x8), the Q^T staging area, and the O accumulator. Keeping O in
    // threadgroup memory is what makes the other two fit in the register
    // file: at head_dim 128 the O fragments alone are 16 x 8 f32 registers,
    // and holding them live next to Q^T spills (measured 0.95 vs 2.1 TFLOP/s
    // at hd 96, and 1.44 -> 1.28 ms at hd 128 once they are moved out).
    const uint sg_s_stride = (uint)(BN * SK) + 16 * hd;
    threadgroup float* my_s = tg_s + sg * sg_s_stride;
    threadgroup float* my_q = my_s + BN * SK; // [head_dim][8] Q^T staging
    threadgroup float* my_o = my_q + 8 * hd;  // [8][head_dim] O accumulator
    threadgroup float* my_m = tg_stat + sg * 88;
    threadgroup float* my_l = my_m + 8;
    threadgroup float* my_c = my_m + 16;
    threadgroup float* my_d = my_m + 24; // 8x8 diagonal rescale matrix

    if (lane < 8) {
        my_m[lane] = -INFINITY;
        my_l[lane] = 0.0f;
    }
    // Zero the diag staging; the O fragments are initialised from it.
    for (uint e = lane; e < 64; e += 32) my_d[e] = 0.0f;

    // Stage Q^T for this simdgroup's 8 query rows: my_q[d * 8 + i] holds
    // Q[qr + i][d]. Edge tiles clamp the fragment base row; padded rows
    // produce garbage that is never stored back.
    const uint sg_row = row0 + sg_base;
    const uint qr = min(sg_row, max_n8);
    const device float* qb = q + (size_t)qr * row_stride + (size_t)h * hd;
    for (uint e = lane; e < 8 * hd; e += 32) {
        const uint i = e / hd;
        const uint d = e - i * hd;
        my_q[d * 8 + i] = qb[(size_t)i * row_stride + d];
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);

    // The O accumulator lives in threadgroup memory (my_o): at head_dim 128
    // that is 16 f32 fragments = 128 registers, which on its own fills the
    // register file and spills the P fragments with it. Keeping it in memory
    // costs one load + one store per dim tile per key block.
    for (uint e = lane; e < 8 * hd; e += 32) my_o[e] = 0.0f;
    simdgroup_barrier(mem_flags::mem_threadgroup);

    // With O out of the register file the Q^T fragments fit again, so they
    // are loaded once instead of per key block.
    simdgroup_float8x8 qt[KT];
    for (uint kk = 0; kk < kt; ++kk) {
        simdgroup_load(qt[kk], my_q + kk * 64, 8);
    }

    // Exclusive key limit of the LAST fragment row; every earlier row is a
    // strict subset, so the loop bound is exact for the whole simdgroup.
    const uint kmax = seq_base + qr + 7;

    for (uint k0 = 0; k0 < kmax; k0 += BN) {
        // S^T = K Q^T: each fragment holds (key, query). Stored key-major
        // with the padded stride: my_s[(jj*8 + key) * SK + row].
        simdgroup_float8x8 st[BN / 8];
        for (uint jj = 0; jj < BN / 8; ++jj) {
            const uint kr = min(k0 + jj * 8, cap8);
            const device float* kp = kb + (size_t)kr * kv_stride;
            for (uint kk = 0; kk < kt; ++kk) {
                simdgroup_float8x8 kf;
                simdgroup_load(kf, kp + kk * 8, kv_stride);
                if (kk == 0) {
                    simdgroup_multiply(st[jj], kf, qt[kk]);
                } else {
                    simdgroup_multiply_accumulate(st[jj], kf, qt[kk], st[jj]);
                }
            }
            simdgroup_store(st[jj], my_s + jj * 8 * SK, SK);
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);

        // Online softmax update: lane L owns score column L (key) of each
        // row; row max / sumexp are simdgroup reductions.
        const uint lane_jj = lane >> 3;
        const uint lane_kc = lane & 7;
        const uint kbase = k0 + lane_jj * 8;
        const uint kr = min(kbase, cap8);
        const uint kshift = kbase - kr; // 0 unless the base was clamped LEFT
        const bool fresh = lane_kc >= kshift;
        // Key index this column actually read (== k0 + lane when the base
        // was not clamped). A clamped base rewinds into keys the previous
        // sub-tile already covered; those columns are masked out by `fresh`,
        // and the remaining ones land on [kbase, capacity) — inside this
        // sub-tile's intended range, so no key is skipped or double counted.
        const uint jkey = kr + lane_kc;
        // The tile is key-major with stride SK (coprime with 32, so the
        // strided per-row reads are bank-conflict free). Probs stay in
        // registers first so the query-major write-back below can
        // overwrite the key-major scores in place.
        float probs[8];
        for (uint r = 0; r < 8; ++r) {
            const uint limit = seq_base + qr + r; // causal prefix of row qr + r
            const bool valid = fresh && (jkey < limit);
            const float srow = valid ? my_s[lane * SK + r] * scale : -INFINITY;
            const float m_blk = simd_max(srow);
            const float m_old = my_m[r];
            const float m_new = max(m_old, m_blk);
            const float corr = exp(m_old - m_new); // first block: exp(-inf) = 0
            const float p = exp(srow - m_new);     // exp(-inf) = 0 when masked
            const float sum = simd_sum(p);
            probs[r] = p;
            if (lane == 0) {
                my_m[r] = m_new;
                my_l[r] = my_l[r] * corr + sum;
                my_c[r] = corr;
            }
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);

        // Write back query-major for the P V matmul: my_s[row * BN + key].
        // Safe in place: every score read above happened before the barrier.
        for (uint r = 0; r < 8; ++r) {
            my_s[r * BN + lane] = probs[r];
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);

        // Rescale the O fragments by the per-row corr via a diagonal
        // matrix multiply -- layout-safe, and skipped while no row max
        // moved (the common steady state).
        bool rescale = false;
        for (uint r = 0; r < 8; ++r) rescale = rescale || (my_c[r] != 1.0f);
        if (rescale) {
            for (uint e = lane; e < 64; e += 32) {
                my_d[e] = (e % 9 == 0) ? my_c[e / 9] : 0.0f; // diag: e == 9 * row
            }
            simdgroup_barrier(mem_flags::mem_threadgroup);
            simdgroup_float8x8 df;
            simdgroup_load(df, my_d, 8);
            for (uint dd = 0; dd < kt; ++dd) {
                simdgroup_float8x8 of;
                simdgroup_load(of, my_o + dd * 8, hd);
                simdgroup_multiply(of, df, of);
                simdgroup_store(of, my_o + dd * 8, hd);
            }
            simdgroup_barrier(mem_flags::mem_threadgroup);
        }

        // O += P V. P fragments (query, key) come from the query-major
        // tile; V fragments (key, dim) stream from device memory.
        simdgroup_float8x8 pf[BN / 8];
        for (uint jj = 0; jj < BN / 8; ++jj) {
            simdgroup_load(pf[jj], my_s + jj * 8, BN);
        }
        for (uint dd = 0; dd < kt; ++dd) {
            simdgroup_float8x8 of;
            simdgroup_load(of, my_o + dd * 8, hd);
            for (uint jj = 0; jj < BN / 8; ++jj) {
                const uint vr = min(k0 + jj * 8, cap8);
                simdgroup_float8x8 vf;
                simdgroup_load(vf, vb + (size_t)vr * kv_stride + dd * 8, kv_stride);
                simdgroup_multiply_accumulate(of, pf[jj], vf, of);
            }
            simdgroup_store(of, my_o + dd * 8, hd);
        }
        simdgroup_barrier(mem_flags::mem_threadgroup); // my_s / my_o reuse next block
    }

    // Epilogue: O already sits in my_o as [8][head_dim]. Row r holds query
    // row qr + r (clamped near the tail); write only rows inside this tile's
    // own window [sg_row, sg_row + 8) so every row is written exactly once.
    simdgroup_barrier(mem_flags::mem_threadgroup);
    for (uint r = 0; r < 8; ++r) {
        const uint row = qr + r;
        if (row >= sg_row && row < n) {
            const float inv_l = 1.0f / my_l[r];
            for (uint d = lane; d < hd; d += 32) {
                out[(size_t)row * row_stride + (size_t)h * hd + d] = my_o[r * hd + d] * inv_l;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// K/V transpose for the fused vision attention: [n, heads, hd] interleaved
// -> [heads, n, hd] contiguous per-head planes. Pure data movement (no
// arithmetic), used to give the fused kernel unit-stride fragment loads.
// One thread per element; both source reads and destination writes are
// coalesced along head_dim.
kernel void mllm_kv_transpose(
    device float* dst          [[buffer(0)]], // [heads, n, hd]
    const device float* src    [[buffer(1)]], // [n, heads, hd]
    constant uint& num_heads   [[buffer(2)]],
    constant uint& head_dim    [[buffer(3)]],
    constant uint& seq_len     [[buffer(4)]],
    uint gid [[thread_position_in_grid]])
{
    const uint total = num_heads * head_dim * seq_len;
    if (gid >= total) return;
    const uint d = gid % head_dim;
    const uint t = gid / head_dim;
    const uint h = t % num_heads;
    const uint r = t / num_heads;
    dst[((size_t)h * seq_len + r) * head_dim + d] =
        src[((size_t)r * num_heads + h) * head_dim + d];
}

// ---------------------------------------------------------------------------
// Same transpose, but the destination is f16. Used by the f16-K attention
// variant below: K is the only operand that gets narrowed, so this is the
// only extra pre-pass on top of mllm_kv_transpose.
// ---------------------------------------------------------------------------
kernel void mllm_kv_transpose_f16(
    device half* dst           [[buffer(0)]], // [heads, n, hd]
    const device float* src    [[buffer(1)]], // [n, heads, hd]
    constant uint& num_heads   [[buffer(2)]],
    constant uint& head_dim    [[buffer(3)]],
    constant uint& seq_len     [[buffer(4)]],
    uint gid [[thread_position_in_grid]])
{
    const uint total = num_heads * head_dim * seq_len;
    if (gid >= total) return;
    const uint d = gid % head_dim;
    const uint t = gid / head_dim;
    const uint h = t % num_heads;
    const uint r = t / num_heads;
    dst[((size_t)h * seq_len + r) * head_dim + d] =
        half(src[((size_t)r * num_heads + h) * head_dim + d]);
}

// ===========================================================================
// Fused bidirectional vision attention with an f16 K operand.
//
// Identical structure to mllm_attention_full_fused, with two differences:
//
//   1. S^T = K Q^T runs on simdgroup_half8x8 fragments. Q^T is converted to
//      half once per threadgroup while it is staged; K streams in from a
//      pre-transposed, pre-narrowed f16 plane. The 72-term score dot product
//      in half carries a relative error of ~1e-3, which the softmax absorbs.
//
//   2. O += P V stays in f32. P is written back to a float threadgroup
//      buffer and V is still read as f32, so the long (n-term) accumulation
//      keeps full precision — the part that would actually break in half.
//
// Half matrix fragments accelerate QK^T without narrowing the P V sum.
// Requiring the pre-transposed plane means this variant only runs for
// n >= 1024 (same gate as the transposed f32 path).
//
// Requires: head_dim % 8 == 0, head_dim <= 80, n >= 8, kv_stride == hd.
// Grid: (ceil(n / 16), num_heads); 64 threads per group.
// ===========================================================================
constant uint mllm_attn_full_f16k_kt [[function_constant(2)]]; // head_dim / 8

kernel void mllm_attention_full_fused_f16k(
    device float* out            [[buffer(0)]],
    const device float* q        [[buffer(1)]], // [n, num_heads, hd] f32
    const device half* keys      [[buffer(2)]], // [heads, n, hd] f16, transposed
    const device float* values   [[buffer(3)]], // [heads, n, hd] f32, transposed
    constant uint& num_heads     [[buffer(4)]],
    constant uint& head_dim      [[buffer(5)]],
    constant uint& seq_len       [[buffer(6)]],
    constant float& scale        [[buffer(7)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    threadgroup half* tg_h   [[threadgroup(0)]], // per-sg: Q^T staging / S^T tile
    threadgroup float* tg_f  [[threadgroup(1)]], // per-sg: P tile / O epilogue
    threadgroup float* tg_diag [[threadgroup(2)]]) // per-sg: 8x8 correction matrix
{
    constexpr uint BM = 16;
    constexpr uint BN = 32;
    constexpr uint KT = 10;
    constexpr uint SK = 9;

    const uint n = seq_len;
    const uint hd = head_dim;
    const uint kt = mllm_attn_full_f16k_kt;
    const uint h = tgid.y;
    const uint row0 = tgid.x * BM;
    const uint row_stride = num_heads * hd;
    const uint max_n8 = n - 8;

    const uint sg_base = sg * 8;
    const uint sg_h_stride = max(8 * hd, (uint)(BN * SK));
    threadgroup half* my_h = tg_h + sg * sg_h_stride;
    threadgroup float* my_s = tg_f + sg * max(8 * hd, (uint)(BN * 8));
    threadgroup float* my_d = tg_diag + sg * 64;

    // Lane r keeps the online softmax state for query row r. The SIMD
    // reductions preserve their order; only the state storage changes.
    float running_max = -INFINITY;
    float running_sum = 0.0f;
    for (uint e = lane; e < 64; e += 32) my_d[e] = 0.0f;

    // Stage Q^T as half: my_h[d * 8 + i] = half(Q[qr + i][d]).
    const uint sg_row = row0 + sg_base;
    const uint qr = min(sg_row, max_n8);
    const device float* qb = q + (size_t)qr * row_stride + (size_t)h * hd;
    for (uint e = lane; e < 8 * hd; e += 32) {
        const uint i = e / hd;
        const uint d = e - i * hd;
        my_h[d * 8 + i] = half(qb[(size_t)i * row_stride + d]);
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);

    simdgroup_half8x8 qt[KT];
    simdgroup_float8x8 of[KT];
    for (uint kk = 0; kk < kt; ++kk) {
        simdgroup_load(qt[kk], my_h + kk * 64, 8);
        simdgroup_load(of[kk], my_d, 8); // zeros
    }
    simdgroup_barrier(mem_flags::mem_threadgroup); // my_h: now the S^T tile

    for (uint k0 = 0; k0 < n; k0 += BN) {
        simdgroup_half8x8 st[BN / 8];
        for (uint jj = 0; jj < BN / 8; ++jj) {
            const uint kr = min(k0 + jj * 8, max_n8);
            const device half* kb = keys + ((size_t)h * n + kr) * hd;
            for (uint kk = 0; kk < kt; ++kk) {
                simdgroup_half8x8 kf;
                simdgroup_load(kf, kb + kk * 8, hd);
                if (kk == 0) {
                    simdgroup_multiply(st[jj], kf, qt[kk]);
                } else {
                    simdgroup_multiply_accumulate(st[jj], kf, qt[kk], st[jj]);
                }
            }
            simdgroup_store(st[jj], my_h + jj * 8 * SK, SK);
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);

        const uint lane_jj = lane >> 3;
        const uint lane_kc = lane & 7;
        const uint kbase = k0 + lane_jj * 8;
        const uint kshift = (kbase > max_n8) ? (kbase - max_n8) : 0;
        const bool key_valid = lane_kc >= kshift;
        float row_corr = 1.0f;
        for (uint r = 0; r < 8; ++r) {
            const float srow = key_valid ? float(my_h[lane * SK + r]) * scale : -INFINITY;
            const float m_blk = simd_max(srow);
            const float m_old = simd_broadcast(running_max, r);
            const float m_new = max(m_old, m_blk);
            const float corr = exp(m_old - m_new);
            const float p = exp(srow - m_new);
            const float sum = simd_sum(p);
            // P has its own float tile; unlike the f32 kernel it never
            // overwrites the score tile still being read by the other lanes.
            my_s[r * BN + lane] = p;
            if (lane == r) {
                running_max = m_new;
                running_sum = running_sum * corr + sum;
                row_corr = corr;
            }
        }
        const bool rescale = simd_any(row_corr != 1.0f);
        if (rescale && lane < 8) {
            my_d[lane * 9] = row_corr; // only the diagonal changes
        }
        simdgroup_barrier(mem_flags::mem_threadgroup); // publish P and diagonal together

        if (rescale) {
            simdgroup_float8x8 df;
            simdgroup_load(df, my_d, 8);
            for (uint dd = 0; dd < kt; ++dd) {
                simdgroup_multiply(of[dd], df, of[dd]);
            }
        }

        // Stream one P fragment across the output columns. Each O fragment
        // still accumulates the key tiles in increasing order.
        for (uint jj = 0; jj < BN / 8; ++jj) {
            simdgroup_float8x8 pf;
            simdgroup_load(pf, my_s + jj * 8, BN);
            const uint vr = min(k0 + jj * 8, max_n8);
            const device float* vb = values + ((size_t)h * n + vr) * hd;
            for (uint dd = 0; dd < kt; ++dd) {
                simdgroup_float8x8 vf;
                simdgroup_load(vf, vb + dd * 8, hd);
                simdgroup_multiply_accumulate(of[dd], pf, vf, of[dd]);
            }
        }
        simdgroup_barrier(mem_flags::mem_threadgroup); // my_s reuse next block
    }

    for (uint dd = 0; dd < kt; ++dd) {
        simdgroup_store(of[dd], my_s + dd * 8, hd);
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    for (uint r = 0; r < 8; ++r) {
        const uint row = qr + r;
        if (row >= sg_row && row < n) {
            const float inv_l = 1.0f / simd_broadcast(running_sum, r);
            for (uint d = lane; d < hd; d += 32) {
                out[(size_t)row * row_stride + (size_t)h * hd + d] = my_s[r * hd + d] * inv_l;
            }
        }
    }
}
)msl";

} // namespace pl::mllm::metal
