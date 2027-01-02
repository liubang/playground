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

#pragma once

#include <cstdint>
#include <string>
#include <string_view>

#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

// Section 4.1.1: 8-bit compression algorithm ID in BlockHeader C field (0 = no compression).
enum class CompressionType : uint8_t {
    kNone = 0,
    kSnappy = 1,
    kZstd = 2,
};

Result<std::string> compressPayload(CompressionType type,
                                    std::string_view input,
                                    int zstd_level = 3);

Result<std::string> decompressPayload(CompressionType type,
                                      std::string_view input,
                                      size_t expected_uncompressed_size);

} // namespace pl::sstv2
