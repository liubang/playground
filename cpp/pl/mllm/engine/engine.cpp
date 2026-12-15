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

#include "cpp/pl/mllm/engine/engine.h"

#include <algorithm>
#include <chrono>
#include <cstring>

#include "cpp/pl/mllm/backend/cpu/cpu_backend.h"
#if defined(__APPLE__)
#include "cpp/pl/mllm/backend/metal/metal_backend.h"
#endif
#include "cpp/pl/mllm/core/arena.h"
#include "cpp/pl/mllm/core/buffer.h"
#include "cpp/pl/mllm/core/dtype.h"
#include "cpp/pl/mllm/core/tensor.h"
#include "cpp/pl/mllm/engine/mrope.h"
#include "cpp/pl/mllm/kv_cache/kv_cache.h"
#include "cpp/pl/mllm/loader/gguf.h"
#include "cpp/pl/mllm/model/model.h"
#include "cpp/pl/mllm/sampler/sampler.h"
#include "cpp/pl/mllm/tokenizer/tokenizer.h"
#include "cpp/pl/mllm/vision/vision_tower.h"

namespace pl::mllm {

int32_t Engine::PrefillChunk() noexcept {
    static const int32_t chunk = [] {
        const char* e = std::getenv("MLLM_PREFILL_CHUNK");
        if (e == nullptr) {
            return kPrefillChunk;
        }
        char* end = nullptr;
        const long v = std::strtol(e, &end, 10);
        if (end == e || v <= 0) {
            return kPrefillChunk;
        }
        return static_cast<int32_t>(std::min<long>(v, 4096));
    }();
    return chunk;
}

// Pimpl: holds all engine-owned resources

struct Engine::Impl {
    std::shared_ptr<GGUFFile> gguf;
    ModelConfig config;
    Tokenizer tokenizer;
    std::unique_ptr<Model> model;
    std::unique_ptr<Backend> backend;
    std::unique_ptr<KVCache> cache;
    std::unique_ptr<ScratchArena> arena;

    // Prompt whose K/V prefix is still present in `cache` after the previous
    // text-only generation. Decode only appends K/V, so truncating back to a
    // common token prefix is safe. Multimodal and ring requests invalidate it.
    std::vector<int32_t> previous_prompt_tokens;

    // Ring (sliding-window) cache mode — mirrors Engine::Options.ring.
    bool ring = false;

    // Embedding lookup buffer (f32 for CPU backend).
    TensorView token_embd; // non-owning view into GGUF mmap
    std::vector<Model::WeightEntry> weight_entries;

    // Persistent hidden-state buffer for batched prefill:
    // [kPrefillChunk, hidden_size] f32. Kept engine-owned (not in the scratch
    // arena) because the residual stream must survive per-layer arena resets,
    // and RunPrefill hands a view of the last row to the sampler.
    OwnedBuffer prefill_hidden;

    // Raw `tokenizer.chat_template` from GGUF metadata (jinja source).
    // Empty = model ships no template.
    std::string chat_template;

    // Multimodal (optional): the mmproj weight file keeps the mmap alive;
    // the vision tower borrows views into it. Empty/null = text-only.
    std::shared_ptr<GGUFFile> mmproj;
    std::unique_ptr<vision::VisionTower> vision_tower;
    std::string image_placeholder = "<|IMAGE_PLACEHOLDER|>";
};

// Destructor must be in .cpp where Impl is complete.
Engine::~Engine() = default;

namespace {

using Clock = std::chrono::steady_clock;

constexpr std::string_view kHyBos = "<｜hy_begin▁of▁sentence｜>";
constexpr std::string_view kHySystemEnd = "<｜hy_place▁holder▁no▁3｜>";
constexpr std::string_view kHyUser = "<｜hy_User｜>";
constexpr std::string_view kHyAssistant = "<｜hy_Assistant｜>";

double elapsed_ms(Clock::time_point start, Clock::time_point end) {
    return std::chrono::duration<double, std::milli>(end - start).count();
}

// Q8_0 block layout (ggml-compatible, little-endian).
struct Q8Block {
    uint16_t scale; // fp16
    int8_t qs[32];
};
static_assert(sizeof(Q8Block) == kQ8_0TypeSize);

// Q4_0 block layout: fp16 scale + 16 packed 4-bit values.
struct Q4Block {
    uint16_t scale; // fp16
    uint8_t qs[16];
};
static_assert(sizeof(Q4Block) == kQ4_0TypeSize);

// Copy the embedding row for `token` (row index of token_embd.weight, shape
// [vocab, hidden]) into `out` as f32. Handles f32/f16/Q8_0/Q4_0 embeddings;
// quantized rows are dequantized on the fly (a quantized tensor cannot be
// sliced at arbitrary offsets).
Status embedding_row(const TensorView& embd, int32_t token, int32_t hidden, TensorView out) {
    if (!out.valid() || out.dtype() != DType::kF32 || out.shape().numel() != hidden) {
        return Status::Error(ErrorCode::kInvalidArgument, "embedding: bad output");
    }
    float* od = out.data_as<float>();
    if (embd.dtype() == DType::kF32) {
        const auto* src = embd.data_as<const float>() + static_cast<size_t>(token) * hidden;
        std::memcpy(od, src, static_cast<size_t>(hidden) * sizeof(float));
        return {};
    }
    if (embd.dtype() == DType::kF16) {
        const auto* src = embd.data_as<const uint16_t>() + static_cast<size_t>(token) * hidden;
        for (int32_t i = 0; i < hidden; ++i) {
            od[i] = fp16_to_fp32(src[i]);
        }
        return {};
    }
    if (embd.dtype() == DType::kBF16) {
        const auto* src = embd.data_as<const uint16_t>() + static_cast<size_t>(token) * hidden;
        for (int32_t i = 0; i < hidden; ++i) {
            od[i] = bf16_to_fp32(src[i]);
        }
        return {};
    }
    if (embd.dtype() == DType::kQ8_0) {
        const int64_t blocks_per_row = hidden / kQ8_0BlockSize;
        const auto* blocks = static_cast<const Q8Block*>(embd.data()) +
                             static_cast<size_t>(token) * static_cast<size_t>(blocks_per_row);
        for (int32_t i = 0; i < hidden; ++i) {
            const int64_t blk = i / kQ8_0BlockSize;
            const int64_t in = i % kQ8_0BlockSize;
            od[i] = fp16_to_fp32(blocks[blk].scale) * static_cast<float>(blocks[blk].qs[in]);
        }
        return {};
    }
    if (embd.dtype() == DType::kQ4_0) {
        const int64_t blocks_per_row = hidden / kQ4_0BlockSize;
        const auto* blocks = static_cast<const Q4Block*>(embd.data()) +
                             static_cast<size_t>(token) * static_cast<size_t>(blocks_per_row);
        for (int32_t i = 0; i < hidden; ++i) {
            const int64_t blk = i / kQ4_0BlockSize;
            const int64_t in = i % kQ4_0BlockSize;
            const uint8_t packed = blocks[blk].qs[in % 16];
            const int32_t nibble = (in < 16) ? (packed & 0x0F) : (packed >> 4);
            od[i] = fp16_to_fp32(blocks[blk].scale) * static_cast<float>(nibble - 8);
        }
        return {};
    }
    return Status::Error(ErrorCode::kUnsupported, "embedding: unsupported dtype");
}

} // namespace

// Ring-mode device-KV room keeper: before K/V for absolute positions
// [abs_pos, abs_pos + incoming) are appended to a device KV cache, ensure the
// window (capacity) can hold them by dropping the oldest tokens. Each drop is
// a chunk (ceil(capacity/2)) so shifts amortize to O(1) per token, mirroring
// the host-side compaction inside KVCache. The device buffers and the host shell
// are advanced together (Backend::ShiftKV + KVCache::WindowShift). Only
// called for device-KV backends in ring mode; the host cache compacts itself.
Status Engine::EnsureDeviceKvRoom(Impl& impl, int64_t abs_pos, int32_t incoming) {
    auto& cache = *impl.cache;
    const int64_t origin = cache.window_origin();
    const int64_t capacity = cache.capacity();
    const int64_t len_before = abs_pos - origin; // physical rows already cached
    const int64_t overflow = len_before + incoming - capacity;
    if (overflow <= 0) {
        return {};
    }
    // Drop at least `overflow`; prefer a half-window chunk for amortization.
    // Rounds up (ceil) so the retained span is never longer than the dropped
    // one, which keeps the device-side shift a single non-overlapping blit in
    // the common case (smaller flushes are chunked inside Backend::ShiftKV).
    int64_t drop = std::max<int64_t>(overflow, (capacity + 1) / 2);
    drop = std::min(drop, len_before);
    if (auto s = impl.backend->ShiftKV(drop); !s.ok()) {
        return s;
    }
    return cache.WindowShift(drop);
}

Result<std::unique_ptr<Engine>> Engine::Create(Options options) {
    auto gguf_result = GGUFFile::Open(options.model_path);
    if (!gguf_result.ok()) {
        return gguf_result.status();
    }
    auto gguf = std::move(gguf_result).value();

    auto cfg_result = gguf->model_config();
    if (!cfg_result.ok()) {
        return cfg_result.status();
    }
    auto config = cfg_result.value();

    // Explicit MRoPE section override (CLI/API escape hatch when the GGUF
    // lacks `<arch>.rope.mrope_section`).
    if (options.mrope_section[0] > 0) {
        config.mrope_section = options.mrope_section;
        if (auto s = config.Validate(); !s.ok()) {
            return s;
        }
    }

    auto tok_result = Tokenizer::FromGGUF(*gguf);
    if (!tok_result.ok()) {
        return tok_result.status();
    }
    auto tokenizer = std::move(tok_result).value();

    std::string chat_template;
    if (auto tmpl = gguf->string_meta("tokenizer.chat_template"); tmpl.ok()) {
        chat_template = std::move(tmpl).value();
    }
    if (config.architecture == "hunyuan-dense") {
        for (const auto marker : {kHyBos, kHySystemEnd, kHyUser, kHyAssistant}) {
            if (chat_template.find(marker) == std::string::npos ||
                !tokenizer.IsSpecialToken(marker)) {
                return Status::Error(ErrorCode::kUnsupported,
                                     "hunyuan-dense requires the Hy-MT chat marker: " +
                                         std::string(marker));
            }
        }
        // The Jinja template already emits BOS. Encoding it alone must
        // produce exactly that token, not an extra auto-prepended BOS.
        const auto bos = tokenizer.Encode(kHyBos, /*add_bos=*/true);
        if (!bos.ok() || bos.value().size() != 1 || bos.value()[0] != tokenizer.bos_id()) {
            return Status::Error(ErrorCode::kInvalidFormat,
                                 "Hy-MT requires an explicit template BOS without auto-add");
        }
    }

    // Collect weight entries from GGUF tensors.
    std::vector<Model::WeightEntry> weight_entries;
    for (const auto& ti : gguf->tensors()) {
        auto view_result = gguf->tensor(ti.name);
        if (!view_result.ok()) {
            continue;
        }
        weight_entries.push_back({ti.name, view_result.value()});
    }

    auto model_result = CreateModel(config, weight_entries);
    if (!model_result.ok()) {
        return model_result.status();
    }
    auto model = std::move(model_result).value();

    // Vision tower (optional): load the mmproj GGUF, build the tower from
    // its metadata, and merge its tensors into the backend import list (the
    // `v.`/`mm.` namespaces never collide with text weights).
    std::shared_ptr<GGUFFile> mmproj;
    std::unique_ptr<vision::VisionTower> vision_tower;
    if (!options.mmproj_path.empty()) {
        auto mm = GGUFFile::Open(options.mmproj_path);
        if (!mm.ok()) {
            return mm.status();
        }
        mmproj = std::move(mm).value();
        std::vector<vision::WeightEntry> vision_entries;
        vision_entries.reserve(mmproj->tensors().size());
        for (const auto& ti : mmproj->tensors()) {
            auto view = mmproj->tensor(ti.name);
            if (!view.ok()) {
                continue;
            }
            TensorView v = view.value();
            // Conv-style kernels (e.g. the patch embedder stored as
            // [out_channels, 3, p, p]) are used as plain [out_dim, in_dim]
            // GEMM matrices: ggml dim reversal makes the leading dim the
            // output channels and the remainder is the contiguous flattened
            // receptive field, so a 2D reshape preserves the layout exactly.
            if (v.shape().rank() > 2) {
                const int64_t out_dim = v.shape().dim(0);
                const int64_t in_dim = v.shape().numel() / out_dim;
                v = TensorView(v.data(), v.dtype(), Shape({out_dim, in_dim}));
            }
            vision_entries.push_back({ti.name, v});
        }
        auto tower = vision::CreateVisionTower(*mmproj, vision_entries);
        if (!tower.ok()) {
            return tower.status();
        }
        vision_tower = std::move(tower).value();
        if (vision_tower->config().output_dim != config.hidden_size) {
            return Status::Error(ErrorCode::kInvalidFormat,
                                 "mmproj projector output dim != model hidden_size " +
                                     std::to_string(vision_tower->config().output_dim) + " vs " +
                                     std::to_string(config.hidden_size));
        }
        for (const auto& e : vision_entries) {
            weight_entries.push_back({e.name, e.view});
        }
    }

    // Backend: CPU reference everywhere; Metal GPU only on macOS.
    std::unique_ptr<Backend> backend;
#if defined(__APPLE__)
    if (options.backend == BackendKind::kMetal) {
        backend = std::make_unique<MetalBackend>();
    } else {
        backend = std::make_unique<CpuBackend>();
    }
#else
    if (options.backend == BackendKind::kMetal) {
        return Status::Error(ErrorCode::kUnsupported, "Metal backend requires macOS");
    }
    backend = std::make_unique<CpuBackend>();
#endif
    {
        std::vector<TensorView> views;
        std::vector<std::string_view> names;
        for (const auto& e : weight_entries) {
            views.push_back(e.view);
            names.push_back(e.name);
        }
        if (auto s = backend->ImportWeights(views, names); !s.ok()) {
            return s;
        }
    }

    // The cache capacity doubles as the sliding-window size in ring mode.
    int32_t max_tokens = std::min(options.max_context, config.context_length);
    const KVCacheMode cache_mode = options.ring ? KVCacheMode::kRing : KVCacheMode::kStrict;
    std::unique_ptr<KVCache> cache;
    if (backend->HasDeviceKV()) {
        // The backend owns the real K/V storage on device; the host cache is
        // a metadata-only shell for length/capacity/origin bookkeeping. In
        // ring mode the Engine drives Backend::ShiftKV + shell WindowShift.
        if (auto s = backend->ConfigureDeviceKV(
                config.num_layers, config.num_kv_heads, config.effective_head_dim(), max_tokens);
            !s.ok()) {
            return s;
        }
        auto shell_result = KVCache::CreateShell(config, max_tokens, cache_mode);
        if (!shell_result.ok()) {
            return shell_result.status();
        }
        cache = std::make_unique<KVCache>(std::move(shell_result).value());
    } else {
        auto cache_result = KVCache::Create(config, max_tokens, DType::kF32, cache_mode);
        if (!cache_result.ok()) {
            return cache_result.status();
        }
        cache = std::make_unique<KVCache>(std::move(cache_result).value());
    }

    // Arena sizing: the decode path accumulates activations of ALL layers in
    // one forward pass (arena reset per token), so it needs ~per_layer *
    // num_layers * 2. The batched-prefill path resets the arena per layer and
    // needs ~per_layer * kPrefillChunk * 2 (chunk rows instead of one).
    // Allocate the max of both, with headroom for logits.
    const size_t per_layer_bytes =
        static_cast<size_t>(std::max(config.intermediate_size,
                                     config.num_attention_heads * config.effective_head_dim())) *
        10 * 4;
    const size_t arena_bytes = std::max(per_layer_bytes * static_cast<size_t>(config.num_layers),
                                        per_layer_bytes * static_cast<size_t>(PrefillChunk())) *
                                   2 +
                               65536;
    auto arena_result = ScratchArena::Create(arena_bytes);
    if (!arena_result.ok()) {
        return arena_result.status();
    }
    auto arena = std::make_unique<ScratchArena>(std::move(arena_result).value());

    // Token embedding view (for lookup).
    auto embd_result = gguf->tensor("token_embd.weight");
    if (!embd_result.ok()) {
        return embd_result.status();
    }

    auto engine = std::unique_ptr<Engine>(new Engine());
    engine->impl_ = std::make_unique<Impl>();
    auto prefill_buf =
        OwnedBuffer::AllocateCpu(static_cast<size_t>(PrefillChunk()) *
                                     static_cast<size_t>(config.hidden_size) * sizeof(float),
                                 64);
    if (!prefill_buf.ok()) {
        return prefill_buf.status();
    }
    engine->impl_->prefill_hidden = std::move(prefill_buf).value();
    engine->impl_->gguf = std::move(gguf);
    engine->impl_->config = config;
    engine->impl_->tokenizer = std::move(tokenizer);
    engine->impl_->model = std::move(model);
    engine->impl_->backend = std::move(backend);
    engine->impl_->cache = std::move(cache);
    engine->impl_->arena = std::move(arena);
    engine->impl_->token_embd = embd_result.value();
    engine->impl_->weight_entries = std::move(weight_entries);
    engine->impl_->chat_template = std::move(chat_template);
    engine->impl_->ring = options.ring;
    engine->impl_->mmproj = std::move(mmproj);
    engine->impl_->vision_tower = std::move(vision_tower);
    engine->impl_->image_placeholder = std::move(options.image_placeholder);

    return engine;
}

bool Engine::has_vision() const noexcept {
    return impl_->vision_tower != nullptr;
}

Result<TensorView> Engine::RunPrefill(std::span<const int32_t> tokens, int64_t start_pos) {
    auto& impl = *impl_;
    const int32_t hidden = impl.config.hidden_size;

    if (tokens.empty()) {
        return Status::Error(ErrorCode::kInvalidArgument, "prefill: empty prompt");
    }

    // Batched prefill: process the prompt in chunks of kPrefillChunk tokens.
    // All GEMMs/norms/activations run batch-wide; attention enforces causal
    // masking by giving query row i exactly the [0, chunk_start + i] prefix.
    // In ring mode a chunk must fit the window, so cap it at the cache
    // capacity (ring allows prompts longer than the window).
    const int32_t chunk_max = std::min<int32_t>(PrefillChunk(), impl.cache->capacity());
    auto* dst = static_cast<float*>(impl.prefill_hidden.data());
    int64_t row_of_last = 0;
    for (int64_t chunk_start = 0; chunk_start < static_cast<int64_t>(tokens.size());
         chunk_start += chunk_max) {
        const int32_t n = static_cast<int32_t>(
            std::min<int64_t>(chunk_max, static_cast<int64_t>(tokens.size()) - chunk_start));

        // Embed the chunk's tokens into rows of the persistent prefill
        // buffer (Forward modifies them in-place). Handles f32/f16/Q8_0.
        for (int32_t i = 0; i < n; ++i) {
            const int32_t tok = tokens[static_cast<size_t>(chunk_start + i)];
            if (tok < 0 || tok >= impl.config.vocab_size) {
                return Status::Error(ErrorCode::kInvalidArgument,
                                     "prefill: token out of vocab range");
            }
            TensorView row(dst + static_cast<size_t>(i) * hidden, DType::kF32, Shape({1, hidden}));
            if (auto s = embedding_row(impl.token_embd, tok, hidden, row); !s.ok()) {
                return s;
            }
        }
        TensorView batch(dst, DType::kF32, Shape({n, hidden}));
        // The embedding writes happened on the host, outside the backend.
        if (auto s = impl.backend->NotifyHostWrite(batch); !s.ok()) {
            return s;
        }

        const int64_t absolute_start = start_pos + chunk_start;
        // Ring mode + device KV: make room in the device window for this
        // chunk before the model appends (host caches compact themselves).
        if (impl.ring && impl.backend->HasDeviceKV()) {
            if (auto s = EnsureDeviceKvRoom(impl, absolute_start, n); !s.ok()) {
                return s;
            }
        }

        if (auto s =
                impl.model->Prefill(batch, absolute_start, *impl.cache, *impl.backend, *impl.arena);
            !s.ok()) {
            return s;
        }
        // Bring the transformed chunk back to host memory — but ONLY for the
        // final chunk. Intermediate chunks are discarded: the next iteration
        // rewrites the same buffer from host embeddings and calls
        // NotifyHostWrite, which drops the device shadow entry, and the K/V
        // produced here already lives in the device-resident KV cache. The
        // sync used to run per chunk, and because it flushes the deferred
        // command buffer and waits, it stalled the GPU pipeline once per
        // kPrefillChunk tokens (15 stalls for a 3821-token prompt).
        //
        // The final chunk does need it: the caller gets a row VIEW of
        // prefill_hidden, and that row pointer has no shadow entry, so the
        // logits path would re-upload stale host data.
        if (chunk_start + n >= static_cast<int64_t>(tokens.size())) {
            if (auto s = impl.backend->SyncToHost(batch); !s.ok()) {
                return s;
            }
        }
        row_of_last = n - 1;
    }

    // Return the final hidden state (last row of the last chunk) so the
    // caller can sample the first generated token directly.
    return TensorView(
        dst + row_of_last * static_cast<size_t>(hidden), DType::kF32, Shape({1, hidden}));
}

Result<Engine::MultimodalPrefill> Engine::RunPrefillMultimodal(
    std::span<const int32_t> tokens, std::span<const media::Image> images) {
    auto& impl = *impl_;
    const int32_t hidden = impl.config.hidden_size;
    const int32_t head_dim = impl.config.effective_head_dim();

    if (impl.vision_tower == nullptr) {
        return Status::Error(ErrorCode::kInvalidArgument,
                             "multimodal prompt but the engine has no mmproj");
    }
    if (!impl.config.has_mrope()) {
        return Status::Error(
            ErrorCode::kInvalidArgument,
            "model GGUF lacks <arch>.rope.mrope_section; pass Options::mrope_section");
    }
    const int32_t placeholder = impl.tokenizer.LookupToken(impl.image_placeholder);
    if (placeholder < 0) {
        return Status::Error(ErrorCode::kInvalidArgument,
                             "tokenizer vocab lacks the image placeholder piece: " +
                                 impl.image_placeholder);
    }

    // Encode every image up front; the tower yields LM-space embeddings
    // over the merged patch grid.
    std::vector<vision::VisionOutput> encoded;
    encoded.reserve(images.size());
    // Encode already synchronizes its host-visible result; timing this span
    // does not inject any waits into the GPU pipeline.
    const auto vision_start = Clock::now();
    for (const auto& img : images) {
        auto out = impl.vision_tower->Encode(img, *impl.backend);
        if (!out.ok()) {
            return out.status();
        }
        if (out.value().embeddings.shape().dim(1) != hidden) {
            return Status::Error(ErrorCode::kInvalidFormat,
                                 "vision tower output width != model hidden_size");
        }
        encoded.push_back(std::move(out).value());
    }
    perf_.vision_ms = elapsed_ms(vision_start, Clock::now());

    // Expand the prompt into the physical row sequence: text-token rows and
    // image rows (one per placeholder, in order), and the matching MRoPE
    // segments.
    struct RowRef {
        int32_t token; // >= 0: text row, < 0: image row
        int32_t image; // index into `encoded` for image rows
        int32_t row;   // row inside the image's embedding matrix
    };
    std::vector<RowRef> rows;
    std::vector<PromptSegment> segments;
    int32_t text_run = 0;
    size_t next_image = 0;
    auto flush_text = [&]() {
        if (text_run > 0) {
            segments.push_back(PromptSegment::Text(text_run));
            text_run = 0;
        }
    };
    for (const int32_t tok : tokens) {
        if (tok != placeholder) {
            rows.push_back({tok, -1, 0});
            ++text_run;
            continue;
        }
        if (next_image >= encoded.size()) {
            return Status::Error(ErrorCode::kInvalidArgument,
                                 "more image placeholders than images");
        }
        flush_text();
        const vision::VisionOutput& vo = encoded[next_image];
        for (int32_t r = 0; r < vo.n_tokens; ++r) {
            rows.push_back({-1, static_cast<int32_t>(next_image), r});
        }
        segments.push_back(PromptSegment::Image(vo.grid_h, vo.grid_w));
        ++next_image;
    }
    flush_text();
    if (next_image != encoded.size()) {
        return Status::Error(ErrorCode::kInvalidArgument, "fewer image placeholders than images");
    }

    // MRoPE geometry for the whole prompt, then per-row rotary tables.
    const MRopePlan plan = BuildMRopePlan(segments);
    if (plan.positions.size() != rows.size()) {
        return Status::Error(ErrorCode::kInternal, "mrope plan / row count mismatch");
    }
    std::vector<float> rope_cos, rope_sin;
    BuildMRopeTables(plan.positions,
                     head_dim,
                     impl.config.mrope_section,
                     impl.config.rope_freq_base,
                     rope_cos,
                     rope_sin);

    // Chunked prefill over the spliced rows, same chunking discipline as
    // RunPrefill: the residual stream lives in prefill_hidden; K/V offsets
    // are physical sequence indices (chunk_start), rope angles come from
    // the tables.
    const int32_t chunk_max = std::min<int32_t>(PrefillChunk(), impl.cache->capacity());
    auto* dst = static_cast<float*>(impl.prefill_hidden.data());
    const int64_t total = static_cast<int64_t>(rows.size());
    int64_t row_of_last = 0;
    for (int64_t chunk_start = 0; chunk_start < total; chunk_start += chunk_max) {
        const int32_t n = static_cast<int32_t>(std::min<int64_t>(chunk_max, total - chunk_start));
        for (int32_t i = 0; i < n; ++i) {
            const RowRef& ref = rows[static_cast<size_t>(chunk_start + i)];
            TensorView row(dst + static_cast<size_t>(i) * static_cast<size_t>(hidden),
                           DType::kF32,
                           Shape({1, hidden}));
            if (ref.token >= 0) {
                if (ref.token >= impl.config.vocab_size) {
                    return Status::Error(ErrorCode::kInvalidArgument,
                                         "prefill: token out of vocab range");
                }
                if (auto s = embedding_row(impl.token_embd, ref.token, hidden, row); !s.ok()) {
                    return s;
                }
            } else {
                const vision::VisionOutput& vo = encoded[static_cast<size_t>(ref.image)];
                const float* src = vo.embeddings.data_as<const float>() +
                                   static_cast<size_t>(ref.row) * static_cast<size_t>(hidden);
                std::memcpy(row.data(), src, static_cast<size_t>(hidden) * sizeof(float));
            }
        }
        TensorView batch(dst, DType::kF32, Shape({n, hidden}));
        if (auto s = impl.backend->NotifyHostWrite(batch); !s.ok()) {
            return s;
        }
        if (impl.ring && impl.backend->HasDeviceKV()) {
            if (auto s = EnsureDeviceKvRoom(impl, chunk_start, n); !s.ok()) {
                return s;
            }
        }
        const size_t table_off = static_cast<size_t>(chunk_start) * static_cast<size_t>(head_dim);
        TensorView cos_chunk(rope_cos.data() + table_off, DType::kF32, Shape({n, head_dim}));
        TensorView sin_chunk(rope_sin.data() + table_off, DType::kF32, Shape({n, head_dim}));
        // Each chunk is uploaded independently and cached by its host address.
        // A subsequent image can reuse that address with different positions.
        for (const auto& table : {cos_chunk, sin_chunk}) {
            if (auto s = impl.backend->NotifyHostWrite(table); !s.ok()) {
                return s;
            }
        }
        if (auto s = impl.model->PrefillRopeTables(
                batch, chunk_start, cos_chunk, sin_chunk, *impl.cache, *impl.backend, *impl.arena);
            !s.ok()) {
            return s;
        }
        // Same discipline as RunPrefill: only the FINAL chunk is pulled back
        // to host memory. Intermediate chunks are discarded — the next
        // iteration rewrites the same buffer from host embeddings/image rows
        // and calls NotifyHostWrite (dropping the device shadow entry), and
        // the K/V produced here already lives in the device-resident KV
        // cache. The per-chunk sync used to stall the GPU pipeline once per
        // kPrefillChunk tokens; a 1233-token Retina screenshot pays 4 of them.
        if (chunk_start + n >= total) {
            if (auto s = impl.backend->SyncToHost(batch); !s.ok()) {
                return s;
            }
        }
        row_of_last = n - 1;
    }

    return MultimodalPrefill{
        .hidden = TensorView(
            dst + row_of_last * static_cast<size_t>(hidden), DType::kF32, Shape({1, hidden})),
        .mrope_delta = plan.delta,
        .prompt_rows = static_cast<int32_t>(total),
    };
}

std::string_view Engine::model_architecture() const noexcept {
    return impl_->config.architecture;
}

bool Engine::has_chat_template() const noexcept {
    return !impl_->chat_template.empty();
}

Result<std::vector<int32_t>> Engine::EncodePrompt(std::string_view prompt) const {
    return impl_->tokenizer.Encode(prompt, /*add_bos=*/true);
}

// Minimal chat-template renderer. Full jinja is out of scope; instead we
// recognize the template FAMILY by its control tokens and emit the
// well-known canonical serialization for a single user turn (this matches
// what llama.cpp's jinja renderer produces for plain conversations).
std::string Engine::FormatChatPrompt(std::string_view user, std::string_view system) const {
    const std::string& tpl = impl_->chat_template;

    // Hy-MT's single-turn Jinja template. BOS is explicit (the official
    // tokenizer does not prepend it), and there are no role newlines.
    if (impl_->config.architecture == "hunyuan-dense") {
        std::string out(kHyBos);
        if (!system.empty()) {
            out += system;
            out += kHySystemEnd;
        }
        out += kHyUser;
        out += user;
        out += kHyAssistant;
        return out;
    }

    // ChatML family (Qwen, DeepSeek, ...): "<|im_start|>" markers.
    if (tpl.find("<|im_start|>") != std::string::npos) {
        std::string out;
        if (!system.empty()) {
            out += "<|im_start|>system\n";
            out += system;
            out += "<|im_end|>\n";
        }
        out += "<|im_start|>user\n";
        out += user;
        out += "<|im_end|>\n<|im_start|>assistant\n";
        return out;
    }

    // PaddleOCR-VL family: "<|begin_of_sentence|>User: ...\nAssistant:\n".
    // The template has no system slot; a system message is folded into the
    // user turn (matching the model's OCR-oriented training distribution).
    if (tpl.find("<|begin_of_sentence|>") != std::string::npos &&
        tpl.find("User: ") != std::string::npos && tpl.find("Assistant:") != std::string::npos) {
        std::string out = "<|begin_of_sentence|>User: ";
        if (!system.empty()) {
            out += system;
            out += '\n';
        }
        out += user;
        out += "\nAssistant:\n";
        return out;
    }

    // Llama-3 family: "<|start_header_id|>"/"<|eot_id|>" markers.
    if (tpl.find("<|start_header_id|>") != std::string::npos) {
        std::string out = "<|begin_of_text|>";
        if (!system.empty()) {
            out += "<|start_header_id|>system<|end_header_id|>\n\n";
            out += system;
            out += "<|eot_id|>";
        }
        out += "<|start_header_id|>user<|end_header_id|>\n\n";
        out += user;
        out += "<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n";
        return out;
    }

    // Llama-2 family: "[INST]" markers. System goes inside the first
    // instruction, per the reference template.
    if (tpl.find("[INST]") != std::string::npos) {
        std::string out = "[INST] ";
        if (!system.empty()) {
            out += "<<SYS>>\n";
            out += system;
            out += "\n<</SYS>>\n\n";
        }
        out += user;
        out += " [/INST]";
        return out;
    }

    // No recognized template: pass the user message through verbatim.
    return std::string(user);
}

Result<std::vector<int32_t>> Engine::GenerateTokens(std::string_view prompt,
                                                    GenerateParams params) {
    std::vector<int32_t> result;
    auto s = GenerateStream(prompt, params, [&](std::string_view, int32_t tok) {
        result.push_back(tok);
        return true;
    });
    if (!s.ok() && s.code != ErrorCode::kCancelled) {
        return s;
    }
    return result;
}

Result<std::vector<int32_t>> Engine::GenerateTokens(const GenerateInput& input,
                                                    GenerateParams params) {
    std::vector<int32_t> result;
    auto s = GenerateStream(input, params, [&](std::string_view, int32_t tok) {
        result.push_back(tok);
        return true;
    });
    if (!s.ok() && s.code != ErrorCode::kCancelled) {
        return s;
    }
    return result;
}

Status Engine::GenerateStream(std::string_view prompt,
                              GenerateParams params,
                              std::function<bool(std::string_view, int32_t)> on_piece) {
    auto& impl = *impl_;

    // Tokenize prompt.
    auto enc_result = impl.tokenizer.Encode(prompt, true);
    if (!enc_result.ok()) {
        return enc_result.status();
    }
    auto prompt_tokens = enc_result.value();
    perf_ = PerfStats{};

    // Ring mode allows sequences longer than the cache: overflow is handled
    // by dropping the oldest tokens (sliding window). Strict mode rejects
    // prompts that cannot fit up front.
    if (!impl.ring &&
        static_cast<int32_t>(prompt_tokens.size()) + params.max_tokens > impl.cache->capacity()) {
        return Status::Error(ErrorCode::kInvalidArgument,
                             "prompt + max_tokens exceeds cache capacity");
    }

    auto t_start = Clock::now();

    // Reuse only the longest exact token prefix from the previous text-only
    // prompt. Always leave at least the final prompt token for prefill: its
    // hidden state is needed to sample the first output token, and retaining
    // this invariant avoids storing hidden states across requests.
    size_t cached_tokens = 0;
    if (!impl.ring && prompt_tokens.size() > 1 && !impl.previous_prompt_tokens.empty()) {
        const auto mismatch = std::mismatch(impl.previous_prompt_tokens.begin(),
                                            impl.previous_prompt_tokens.end(),
                                            prompt_tokens.begin(),
                                            prompt_tokens.end());
        cached_tokens =
            std::min(static_cast<size_t>(mismatch.first - impl.previous_prompt_tokens.begin()),
                     prompt_tokens.size() - 1);
        // A low-overlap suffix still needs most of the prefill work. On Metal its
        // different GEMM batch shape can also change greedy rounding, so keep
        // low-reuse requests (notably translation-target switches) on the same
        // full-prefill path as a fresh engine.
        if (cached_tokens * 2 < prompt_tokens.size()) {
            cached_tokens = 0;
        }
    }
    if (cached_tokens > 0) {
        if (auto s = impl.cache->Truncate(static_cast<int32_t>(cached_tokens)); !s.ok()) {
            return s;
        }
    } else {
        impl.previous_prompt_tokens.clear();
        impl.cache->Clear();
    }
    perf_.cached_prompt_tokens = static_cast<int32_t>(cached_tokens);

    // Prefill only the suffix after the reusable prefix. The returned hidden
    // state belongs to the last prompt token and is used directly to sample
    // the first generated token — it must NOT be re-forwarded during decode.
    auto prefill_start = Clock::now();
    auto prefill_result =
        RunPrefill(std::span<const int32_t>(prompt_tokens).subspan(cached_tokens), cached_tokens);
    if (!prefill_result.ok()) {
        // A partial prefill may have overwritten only some layers. Never let a
        // later request mistake that incomplete state for a valid prefix.
        impl.previous_prompt_tokens.clear();
        impl.cache->Clear();
        return prefill_result.status();
    }
    if (!impl.ring) {
        impl.previous_prompt_tokens = prompt_tokens;
    }
    auto prefill_end = Clock::now();
    perf_.prefill_ms = elapsed_ms(prefill_start, prefill_end);
    perf_.prompt_tokens = static_cast<int32_t>(prompt_tokens.size());

    return DecodeStage(prefill_result.value(),
                       prompt_tokens,
                       static_cast<int32_t>(prompt_tokens.size()),
                       /*mrope_delta=*/0,
                       params,
                       t_start,
                       on_piece);
}

Status Engine::GenerateStream(const GenerateInput& input,
                              GenerateParams params,
                              std::function<bool(std::string_view, int32_t)> on_piece) {
    // A prompt without images is the plain text pipeline.
    if (input.images.empty()) {
        return GenerateStream(std::string_view(input.prompt), params, std::move(on_piece));
    }
    auto& impl = *impl_;

    auto enc_result = impl.tokenizer.Encode(input.prompt, true);
    if (!enc_result.ok()) {
        return enc_result.status();
    }
    auto prompt_tokens = enc_result.value();
    perf_ = PerfStats{};

    // Capacity estimate in physical rows: text tokens (minus placeholders)
    // plus the per-image merged-token counts.
    int64_t rows = static_cast<int64_t>(prompt_tokens.size());
    if (impl.vision_tower != nullptr) {
        for (const auto& img : input.images) {
            auto tc = impl.vision_tower->TokenCount(img.width, img.height);
            if (!tc.ok()) {
                return tc.status();
            }
            rows += tc.value() - 1; // one placeholder expands to tc rows
        }
    }
    if (!impl.ring && rows + params.max_tokens > impl.cache->capacity()) {
        return Status::Error(ErrorCode::kInvalidArgument,
                             "prompt (with images) + max_tokens exceeds cache capacity");
    }

    // Visual embeddings and MRoPE positions are incompatible with the text
    // prefix cache, even when the textual token sequences happen to match.
    impl.previous_prompt_tokens.clear();
    impl.cache->Clear();

    auto t_start = Clock::now();
    auto prefill_start = Clock::now();
    auto prefill_result = RunPrefillMultimodal(prompt_tokens, input.images);
    if (!prefill_result.ok()) {
        return prefill_result.status();
    }
    auto prefill_end = Clock::now();
    perf_.prefill_ms = elapsed_ms(prefill_start, prefill_end);
    perf_.prompt_tokens = prefill_result.value().prompt_rows;

    return DecodeStage(prefill_result.value().hidden,
                       prompt_tokens,
                       prefill_result.value().prompt_rows,
                       prefill_result.value().mrope_delta,
                       params,
                       t_start,
                       on_piece);
}

Status Engine::DecodeStage(TensorView hidden_state,
                           std::span<const int32_t> prompt_tokens,
                           int32_t prompt_rows,
                           int64_t mrope_delta,
                           GenerateParams params,
                           std::chrono::steady_clock::time_point t_start,
                           const std::function<bool(std::string_view, int32_t)>& on_piece) {
    auto& impl = *impl_;
    const int32_t hidden = impl.config.hidden_size;
    const int32_t vocab = impl.config.vocab_size;

    // Set up sampler.
    SamplerParams sp;
    sp.temperature = params.temperature;
    sp.top_k = params.top_k;
    sp.top_p = params.top_p;
    sp.repeat_penalty = params.repeat_penalty;
    sp.seed = params.seed;
    Sampler sampler(sp);

    // Logits buffer.
    auto logits_buf_result = OwnedBuffer::AllocateCpu(static_cast<size_t>(vocab) * 4, 64);
    if (!logits_buf_result.ok()) {
        return logits_buf_result.status();
    }
    auto logits_owned = std::move(logits_buf_result).value();
    TensorView logits(logits_owned.data(), DType::kF32, {1, vocab});

    // Decode loop: each step samples from the current hidden state, then
    // embeds the sampled token and forwards it to produce the next one.
    std::vector<int32_t> generated;
    generated.reserve(static_cast<size_t>(params.max_tokens));
    // Scratch for the repetition-penalty context window (only touched when
    // repeat_penalty is enabled).
    std::vector<int32_t> penalty_ctx;
    // Physical sequence index of the next appended token; its rope position
    // is mrope_delta + seq_pos (identical to seq_pos for text-only models).
    int64_t seq_pos = prompt_rows;

    auto decode_start = Clock::now();
    bool first_token = true;

    for (int32_t step = 0; step < params.max_tokens; ++step) {
        // Compute logits from the current hidden state. The arena is NOT
        // reset between Forward and ComputeLogits: `hidden_state` lives in
        // the arena and ComputeLogits' scratch allocations follow it.
        if (auto s = impl.model->ComputeLogits(hidden_state, logits, *impl.backend, *impl.arena);
            !s.ok()) {
            return s;
        }

        // The sampler reads logits on the host.
        if (auto s = impl.backend->SyncToHost(logits); !s.ok()) {
            return s;
        }

        // Sample. The repetition penalty applies to the recent context:
        // prompt tail + generated tokens, capped at a 64-token window
        // (llama.cpp's penalty_last_n default).
        if (params.repeat_penalty != 1.0f) {
            constexpr size_t kPenaltyLastN = 64;
            // Only the last kPenaltyLastN tokens of (prompt + generated)
            // matter; build the window directly instead of copying both
            // full vectors (O(window) instead of O(context) per step).
            const size_t take_gen = std::min(kPenaltyLastN, generated.size());
            size_t take_prompt = prompt_tokens.size();
            if (take_gen + take_prompt > kPenaltyLastN) {
                take_prompt = kPenaltyLastN - take_gen;
            }
            penalty_ctx.assign(prompt_tokens.end() - take_prompt, prompt_tokens.end());
            penalty_ctx.insert(penalty_ctx.end(), generated.end() - take_gen, generated.end());
            sampler.set_penalty_tokens(std::span<const int32_t>(penalty_ctx));
        }
        int32_t next = sampler.Sample(logits.span_as<float>());

        if (first_token) {
            perf_.time_to_first_token_ms = elapsed_ms(t_start, Clock::now());
            first_token = false;
        }

        // EOS check.
        if (next == impl.tokenizer.eos_id()) {
            break;
        }

        generated.push_back(next);

        // Decode and stream.
        auto text_result = impl.tokenizer.DecodeOne(next);
        if (text_result.ok()) {
            if (!on_piece(text_result.value(), next)) {
                return Status::Error(ErrorCode::kCancelled, "cancelled by callback");
            }
        }

        // No point forwarding a token nobody will sample from.
        if (step + 1 == params.max_tokens) {
            break;
        }

        // Embed the sampled token into a writable arena buffer (dequantized)
        // and forward it at the next position.
        if (next < 0 || next >= vocab) {
            return Status::Error(ErrorCode::kInternal, "token out of range");
        }

        impl.arena->Reset();
        auto embd_buf = impl.arena->AllocateTensor({1, hidden}, DType::kF32);
        if (!embd_buf.ok())
            return embd_buf.status();
        if (auto s = embedding_row(impl.token_embd, next, hidden, embd_buf.value()); !s.ok()) {
            return s;
        }
        // The embedding write happened on the host, outside the backend.
        if (auto s = impl.backend->NotifyHostWrite(embd_buf.value()); !s.ok()) {
            return s;
        }

        // Ring mode + device KV: make room in the device window for this
        // token before the model appends (host caches compact themselves).
        // Addressing is physical (seq_pos); the rope position additionally
        // carries the multimodal delta.
        if (impl.ring && impl.backend->HasDeviceKV()) {
            if (auto s = EnsureDeviceKvRoom(impl, seq_pos, 1); !s.ok()) {
                return s;
            }
        }

        if (auto s = impl.model->Forward(
                embd_buf.value(), mrope_delta + seq_pos, *impl.cache, *impl.backend, *impl.arena);
            !s.ok()) {
            return s;
        }
        // Forward updates the buffer in place; it is now the hidden state
        // for the next sampling step.
        hidden_state = embd_buf.value();
        ++seq_pos;
    }

    auto decode_end = Clock::now();
    perf_.decode_ms = elapsed_ms(decode_start, decode_end);
    perf_.generated_tokens = static_cast<int32_t>(generated.size());
    perf_.total_ms = elapsed_ms(t_start, decode_end);
    if (perf_.generated_tokens > 0 && perf_.decode_ms > 0) {
        perf_.tok_per_sec = perf_.generated_tokens / (perf_.decode_ms / 1000.0);
    }

    return {};
}

} // namespace pl::mllm
