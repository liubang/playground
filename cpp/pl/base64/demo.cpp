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

#include <cstdint>
#include <iostream>
#include <string>
#include <string_view>
#include <vector>

#include "cpp/pl/base64/base64.h"

namespace {

std::string ToString(const std::vector<std::uint8_t>& bytes) {
    return std::string(reinterpret_cast<const char*>(bytes.data()), bytes.size());
}

} // namespace

int main() {
    constexpr std::string_view kInput = "hello fastpybase64";

    const std::string standard = pl::base64::Encode(kInput);
    const auto standard_decoded = pl::base64::Decode(standard);
    if (!standard_decoded || ToString(*standard_decoded) != kInput) {
        return 1;
    }

    constexpr char kUrlSafeBinary[] = {'\xfb', '\xff'};
    const std::string url_safe = pl::base64::Encode(
        std::string_view(kUrlSafeBinary, sizeof(kUrlSafeBinary)), pl::base64::Alphabet::kUrlSafe);

    std::cout << "input:     " << kInput << '\n'
              << "standard:  " << standard << '\n'
              << "url-safe:  " << url_safe << '\n';
    return 0;
}
