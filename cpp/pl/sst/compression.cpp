// Copyright (c) 2025 The Authors. All rights reserved.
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
// Created: 2025/03/21 20:29

#include "cpp/pl/sst/compression.h"

#include <zstd.h>

#include "snappy.h"

namespace pl {

Result<Void> SnappyCompressionAdapter::compress(std::string_view input, std::string* output) {
    size_t max_len = snappy::MaxCompressedLength(input.size());
    output->resize(max_len);
    size_t output_len = 0;
    snappy::RawCompress(input.data(), input.size(), output->data(), &output_len);
    output->resize(output_len);
    RETURN_VOID;
}

Result<Void> SnappyCompressionAdapter::uncompress(std::string_view input, std::string* output) {
    size_t ulen;
    if (!snappy::GetUncompressedLength(input.data(), input.size(), &ulen)) {
        output->clear();
        return makeError(StatusCode::kDataCorruption, "can't get snappy uncompressed length");
    }
    output->resize(ulen);
    if (!snappy::RawUncompress(input.data(), input.size(), output->data())) {
        output->clear();
        return makeError(StatusCode::kDataCorruption, "snappy uncompress error");
    }

    RETURN_VOID;
}

ZstdCompressionAdapter::~ZstdCompressionAdapter() {
    if (cctx_ != nullptr) {
        ZSTD_freeCCtx(cctx_);
    }
    if (dctx_ != nullptr) {
        ZSTD_freeDCtx(dctx_);
    }
}

Result<Void> ZstdCompressionAdapter::compress(std::string_view input, std::string* output) {
    size_t max_len = ZSTD_compressBound(input.size());
    if (ZSTD_isError(max_len) != 0u) {
        output->clear();
        return makeError(StatusCode::kDataCorruption, "zstd compressBound error");
    }
    if (cctx_ == nullptr) {
        cctx_ = ZSTD_createCCtx();
        if (cctx_ == nullptr) {
            output->clear();
            return makeError(StatusCode::kDataCorruption, "zstd create CCtx failed");
        }
        size_t param_ret = ZSTD_CCtx_setParameter(cctx_, ZSTD_c_compressionLevel, compress_level_);
        if (ZSTD_isError(param_ret) != 0u) {
            output->clear();
            return makeError(StatusCode::kDataCorruption, "zstd set compression level failed");
        }
    }
    output->resize(max_len);
    size_t compressed_size =
        ZSTD_compress2(cctx_, output->data(), max_len, input.data(), input.size());
    if (ZSTD_isError(compressed_size) != 0u) {
        output->clear();
        return makeError(StatusCode::kDataCorruption, "zstd compress error");
    }
    output->resize(compressed_size);
    RETURN_VOID;
}

Result<Void> ZstdCompressionAdapter::uncompress(std::string_view input, std::string* output) {
    const unsigned long long ulen = ZSTD_getFrameContentSize(input.data(), input.size());
    if (ulen == ZSTD_CONTENTSIZE_UNKNOWN || ulen == ZSTD_CONTENTSIZE_ERROR) {
        output->clear();
        return makeError(StatusCode::kDataCorruption, "zstd: cannot determine uncompressed size");
    }
    if (dctx_ == nullptr) {
        dctx_ = ZSTD_createDCtx();
        if (dctx_ == nullptr) {
            output->clear();
            return makeError(StatusCode::kDataCorruption, "zstd create DCtx failed");
        }
    }
    output->resize(static_cast<size_t>(ulen));
    size_t decompressed_size =
        ZSTD_decompressDCtx(dctx_, output->data(), output->size(), input.data(), input.size());
    if (ZSTD_isError(decompressed_size) != 0u || decompressed_size != ulen) {
        output->clear();
        return makeError(StatusCode::kDataCorruption, "zstd decompress error");
    }
    RETURN_VOID;
}

Result<Void> IsalCompressionAdapter::compress(std::string_view /*input*/, std::string* /*output*/) {
    return makeError(StatusCode::kNotImplemented, "ISAL compression not implemented");
}

Result<Void> IsalCompressionAdapter::uncompress(std::string_view /*input*/,
                                                std::string* /*output*/) {
    return makeError(StatusCode::kNotImplemented, "ISAL decompression not implemented");
}

Result<CompressionAdapterPtr> createCompressionAdapter(CompressionType type,
                                                       int zstd_compress_level) {
    switch (type) {
        case CompressionType::NONE:
            return CompressionAdapterPtr{nullptr};
        case CompressionType::SNAPPY:
            return CompressionAdapterPtr{std::make_unique<SnappyCompressionAdapter>()};
        case CompressionType::ZSTD:
            return CompressionAdapterPtr{
                std::make_unique<ZstdCompressionAdapter>(zstd_compress_level)};
        case CompressionType::ISAL:
            return CompressionAdapterPtr{std::make_unique<IsalCompressionAdapter>()};
        default:
            return makeError(StatusCode::kDataCorruption, "unknown compression type");
    }
}

} // namespace pl
