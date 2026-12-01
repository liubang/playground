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
#include <gtest/gtest.h>
#include <string>
#include <string_view>
#include <vector>

#include "cpp/pl/base64/base64.h"

namespace {

std::string ToString(const std::vector<std::uint8_t>& bytes) {
    return std::string(reinterpret_cast<const char*>(bytes.data()), bytes.size());
}

} // namespace

TEST(Base64Test, StandardRoundTrip) {
    EXPECT_EQ(pl::base64::Encode("hello"), "aGVsbG8=");

    const auto decoded = pl::base64::Decode("aGVsbG8=");
    ASSERT_TRUE(decoded.has_value());
    EXPECT_EQ(ToString(*decoded), "hello");
}

TEST(Base64Test, UrlSafeRoundTrip) {
    constexpr char kBinary[] = {'\xfb', '\xff'};
    const std::string encoded = pl::base64::Encode(std::string_view(kBinary, sizeof(kBinary)),
                                                   pl::base64::Alphabet::kUrlSafe);
    EXPECT_EQ(encoded, "-_8");

    const auto decoded = pl::base64::Decode(encoded);
    ASSERT_TRUE(decoded.has_value());
    EXPECT_EQ(std::vector<std::uint8_t>(decoded->begin(), decoded->end()),
              std::vector<std::uint8_t>({0xfb, 0xff}));
}

TEST(Base64Test, IsForgiving) {
    const auto decoded = pl::base64::Decode(" aG Vs\nbG8 ");
    ASSERT_TRUE(decoded.has_value());
    EXPECT_EQ(ToString(*decoded), "hello");
}

TEST(Base64Test, HandlesInvalidAndEmptyInput) {
    EXPECT_FALSE(pl::base64::Decode("@@@@").has_value());

    const auto decoded = pl::base64::Decode("");
    ASSERT_TRUE(decoded.has_value());
    EXPECT_TRUE(decoded->empty());
}
