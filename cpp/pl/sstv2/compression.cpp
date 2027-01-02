// Copyright (c) 2027 The Authors. All rights reserved.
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

#include "cpp/pl/sstv2/compression.h"

#include <memory>
#include <zstd.h>

#include "snappy.h"

namespace pl::sstv2 {

namespace {

struct ZstdCCtxDeleter {
    void operator()(ZSTD_CCtx* ctx) const noexcept {
        if (ctx != nullptr) {
            ZSTD_freeCCtx(ctx);
        }
    }
};

struct ZstdDCtxDeleter {
    void operator()(ZSTD_DCtx* ctx) const noexcept {
        if (ctx != nullptr) {
            ZSTD_freeDCtx(ctx);
        }
    }
};

ZSTD_CCtx* threadLocalZstdCCtx() {
    thread_local std::unique_ptr<ZSTD_CCtx, ZstdCCtxDeleter> ctx(ZSTD_createCCtx());
    return ctx.get();
}

ZSTD_DCtx* threadLocalZstdDCtx() {
    thread_local std::unique_ptr<ZSTD_DCtx, ZstdDCtxDeleter> ctx(ZSTD_createDCtx());
    return ctx.get();
}

} // namespace

Result<std::string> compressPayload(CompressionType type, std::string_view input, int zstd_level) {
    switch (type) {
        case CompressionType::kNone:
            return std::string(input);
        case CompressionType::kSnappy: {
            std::string out;
            snappy::Compress(input.data(), input.size(), &out);
            return out;
        }
        case CompressionType::kZstd: {
            const size_t bound = ZSTD_compressBound(input.size());
            std::string out(bound, '\0');
            ZSTD_CCtx* cctx = threadLocalZstdCCtx();
            const size_t res =
                (cctx != nullptr)
                    ? ZSTD_compressCCtx(
                          cctx, out.data(), out.size(), input.data(), input.size(), zstd_level)
                    : ZSTD_compress(out.data(), out.size(), input.data(), input.size(), zstd_level);
            if (ZSTD_isError(res) != 0U) {
                return makeError(StatusCode::kIOError,
                                 std::string("zstd compress failed: ") + ZSTD_getErrorName(res));
            }
            out.resize(res);
            return out;
        }
        default:
            return makeError(StatusCode::kInvalidArg, "unsupported compression type");
    }
}

Result<std::string> decompressPayload(CompressionType type,
                                      std::string_view input,
                                      size_t expected_uncompressed_size) {
    switch (type) {
        case CompressionType::kNone:
            return std::string(input);
        case CompressionType::kSnappy: {
            std::string out;
            if (!snappy::Uncompress(input.data(), input.size(), &out)) {
                return makeError(StatusCode::kDataCorruption, "snappy decompress failed");
            }
            if (out.size() != expected_uncompressed_size) {
                return makeError(StatusCode::kDataCorruption, "snappy decompressed size mismatch");
            }
            return out;
        }
        case CompressionType::kZstd: {
            std::string out(expected_uncompressed_size, '\0');
            ZSTD_DCtx* dctx = threadLocalZstdDCtx();
            const size_t res =
                (dctx != nullptr)
                    ? ZSTD_decompressDCtx(dctx, out.data(), out.size(), input.data(), input.size())
                    : ZSTD_decompress(out.data(), out.size(), input.data(), input.size());
            if (ZSTD_isError(res) != 0U) {
                return makeError(StatusCode::kDataCorruption,
                                 std::string("zstd decompress failed: ") + ZSTD_getErrorName(res));
            }
            if (res != expected_uncompressed_size) {
                return makeError(StatusCode::kDataCorruption, "zstd decompressed size mismatch");
            }
            return out;
        }
        default:
            return makeError(StatusCode::kInvalidFormat, "unknown compression algorithm id");
    }
}

} // namespace pl::sstv2
