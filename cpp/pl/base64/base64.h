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

#ifndef CPP_PL_BASE64_BASE64_H_
#define CPP_PL_BASE64_BASE64_H_

#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace pl::base64 {

enum class Alphabet {
    kStandard,
    kUrlSafe,
};

// Encodes arbitrary binary data. The standard alphabet uses '+' and '/' with
// padding; the URL-safe alphabet uses '-' and '_' without padding.
std::string Encode(std::string_view binary, Alphabet alphabet = Alphabet::kStandard);

// Decodes forgiving WHATWG Base64. Both standard and URL-safe alphabets are
// accepted, whitespace is ignored, and padding is optional. Returns std::nullopt
// when the input is invalid.
std::optional<std::vector<std::uint8_t>> Decode(std::string_view encoded);

} // namespace pl::base64

#endif // CPP_PL_BASE64_BASE64_H_
