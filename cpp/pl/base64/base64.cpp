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

#include "cpp/pl/base64/base64.h"

#include <simdutf.h>

namespace pl::base64 {
namespace {

simdutf::base64_options ToOptions(Alphabet alphabet) {
    return alphabet == Alphabet::kUrlSafe ? simdutf::base64_url : simdutf::base64_default;
}

} // namespace

std::string Encode(std::string_view binary, Alphabet alphabet) {
    const simdutf::base64_options options = ToOptions(alphabet);
    std::string encoded(simdutf::base64_length_from_binary(binary.size(), options), '\0');
    const std::size_t encoded_size =
        simdutf::binary_to_base64(binary.data(), binary.size(), encoded.data(), options);
    encoded.resize(encoded_size);
    return encoded;
}

std::optional<std::vector<std::uint8_t>> Decode(std::string_view encoded) {
    std::vector<std::uint8_t> decoded(
        simdutf::maximal_binary_length_from_base64(encoded.data(), encoded.size()));
    const simdutf::result result =
        simdutf::base64_to_binary(encoded.data(),
                                  encoded.size(),
                                  reinterpret_cast<char*>(decoded.data()),
                                  simdutf::base64_default_or_url);
    if (result.error != simdutf::error_code::SUCCESS) {
        return std::nullopt;
    }
    decoded.resize(result.count);
    return decoded;
}

} // namespace pl::base64
