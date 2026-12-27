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
#pragma once

#include <memory>
#include <string>
#include <string_view>

#include "cpp/pl/sst/sstable_format.h"
#include "cpp/pl/status/result.h"
#include "cpp/pl/utility/utility.h"

struct ZSTD_CCtx_s;
struct ZSTD_DCtx_s;

namespace pl {

class CompressionAdapter : public DisableCopyAndMove {
public:
    virtual ~CompressionAdapter() = default;

    virtual Result<Void> compress(std::string_view input, std::string* output) = 0;

    virtual Result<Void> uncompress(std::string_view input, std::string* output) = 0;
};

using CompressionAdapterPtr = std::unique_ptr<CompressionAdapter>;

class SnappyCompressionAdapter : public CompressionAdapter {
public:
    ~SnappyCompressionAdapter() override = default;

    Result<Void> compress(std::string_view input, std::string* output) override;

    Result<Void> uncompress(std::string_view input, std::string* output) override;
};

class ZstdCompressionAdapter : public CompressionAdapter {
public:
    explicit ZstdCompressionAdapter(int compress_level = 1) : compress_level_(compress_level) {}

    ~ZstdCompressionAdapter() override;

    Result<Void> compress(std::string_view input, std::string* output) override;

    Result<Void> uncompress(std::string_view input, std::string* output) override;

private:
    int compress_level_{1};
    ZSTD_CCtx_s* cctx_{nullptr};
    ZSTD_DCtx_s* dctx_{nullptr};
};

class IsalCompressionAdapter : public CompressionAdapter {
public:
    ~IsalCompressionAdapter() override = default;

    Result<Void> compress(std::string_view input, std::string* output) override;

    Result<Void> uncompress(std::string_view input, std::string* output) override;
};

[[nodiscard]] Result<CompressionAdapterPtr> createCompressionAdapter(CompressionType type,
                                                                     int zstd_compress_level = 1);

} // namespace pl
