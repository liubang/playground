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

#include <gtest/gtest.h>
#include <limits>

#include "cpp/pl/sstv2/encoding.h"
#include "cpp/pl/sstv2/schema.h"
#include "cpp/pl/sstv2/types.h"

namespace pl::sstv2 {
namespace {

TEST(EncodingTest, Varint64RoundTrip) {
    const std::vector<uint64_t> values = {
        0,
        1,
        127,
        128,
        500,
        16383,
        16384,
        (1ULL << 32) - 1,
        1ULL << 32,
        std::numeric_limits<uint64_t>::max() - 1,
        std::numeric_limits<uint64_t>::max(),
    };
    std::string buf;
    for (uint64_t v : values) {
        const size_t before = buf.size();
        appendVarint64(&buf, v);
        EXPECT_EQ(buf.size() - before, varint64Length(v));
    }

    std::string_view view = buf;
    for (uint64_t expected : values) {
        auto dec = decodeVarint64(&view);
        ASSERT_FALSE(dec.hasError());
        EXPECT_EQ(dec.value(), expected);
    }
    EXPECT_TRUE(view.empty());
}

TEST(EncodingTest, ZigZagRoundTrip) {
    EXPECT_EQ(zigzagEncode64(0), 0ULL);
    EXPECT_EQ(zigzagEncode64(-1), 1ULL);
    EXPECT_EQ(zigzagEncode64(1), 2ULL);
    EXPECT_EQ(zigzagEncode64(-2), 3ULL);
    EXPECT_EQ(zigzagEncode64(2), 4ULL);
    EXPECT_EQ(zigzagEncode64(std::numeric_limits<int64_t>::min()),
              std::numeric_limits<uint64_t>::max());

    for (int64_t v : {int64_t{0},
                      int64_t{-1},
                      int64_t{1},
                      int64_t{-123456789},
                      int64_t{987654321},
                      std::numeric_limits<int64_t>::min(),
                      std::numeric_limits<int64_t>::max()}) {
        EXPECT_EQ(zigzagDecode64(zigzagEncode64(v)), v);
    }
    for (int32_t v : {0,
                      -1,
                      1,
                      -42,
                      42,
                      std::numeric_limits<int32_t>::min(),
                      std::numeric_limits<int32_t>::max()}) {
        EXPECT_EQ(zigzagDecode32(zigzagEncode32(v)), v);
    }
    for (int16_t v : {int16_t{0},
                      int16_t{-1},
                      int16_t{1},
                      std::numeric_limits<int16_t>::min(),
                      std::numeric_limits<int16_t>::max()}) {
        EXPECT_EQ(zigzagDecode16(zigzagEncode16(v)), v);
    }
}

TEST(EncodingTest, BitPackWriterAndRandomRead) {
    // Spec Section 4.4 example: {2, 4, 5, 0, 7} with bit width 3.
    BitPackWriter writer(3, 5);
    const std::vector<uint64_t> spec_vals = {2, 4, 5, 0, 7};
    for (uint64_t v : spec_vals) {
        writer.append(v);
    }
    ASSERT_EQ(writer.bytes().size(), 2U);
    for (size_t i = 0; i < spec_vals.size(); ++i) {
        EXPECT_EQ(readBitPacked(writer.bytes().data(), writer.bytes().size(), 3, i), spec_vals[i]);
    }

    // Stress all bit widths from 0 to 64.
    for (uint8_t bw = 0; bw <= 64; ++bw) {
        BitPackWriter w(bw, 37);
        const uint64_t mask = (bw == 64) ? ~0ULL : ((1ULL << bw) - 1ULL);
        std::vector<uint64_t> expected;
        for (size_t i = 0; i < 37; ++i) {
            const uint64_t v = ((i * 2654435761ULL) ^ (i << 17)) & mask;
            expected.push_back(v);
            w.append(v);
        }
        EXPECT_EQ(w.bytes().size(), bitPackedByteSize(37, bw));
        std::vector<uint64_t> batch(37);
        readBitPackedBatch(w.bytes().data(), w.bytes().size(), bw, 37, batch.data());
        for (size_t i = 0; i < 37; ++i) {
            EXPECT_EQ(readBitPacked(w.bytes().data(), w.bytes().size(), bw, i), expected[i])
                << "bw=" << static_cast<int>(bw) << " i=" << i;
            EXPECT_EQ(batch[i], expected[i]) << "batch bw=" << static_cast<int>(bw) << " i=" << i;
        }
    }
}

TEST(EncodingTest, Crc64EcmaStandardVectorAndIncremental) {
    // Standard CRC-64-XZ / ECMA-182 reflected check value for "123456789".
    constexpr std::string_view kCheck = "123456789";
    constexpr uint64_t kExpectedCheck = 0x995DC9BBDF1939FAULL;
    EXPECT_EQ(crc64(kCheck), kExpectedCheck);
    EXPECT_EQ(crc64(nullptr, 0), 0ULL);

    // Verify incremental streaming matches single-shot across unaligned/large sizes (exercising
    // ISA-L PMULL/PCLMULQDQ folding + scalar tail paths).
    std::string buf(131073, '\0');
    for (size_t i = 0; i < buf.size(); ++i) {
        buf[i] = static_cast<char>((i * 131U + 29U) & 0xFFU);
    }
    const uint64_t full = crc64(buf);
    uint64_t streamed = 0;
    size_t pos = 0;
    const size_t chunks[] = {0, 1, 7, 15, 16, 63, 64, 127, 257, 4096, 16384};
    size_t ci = 0;
    while (pos < buf.size()) {
        const size_t step = std::min(chunks[ci % std::size(chunks)], buf.size() - pos);
        streamed = crc64Update(streamed, buf.data() + pos, step);
        pos += step;
        ++ci;
    }
    EXPECT_EQ(streamed, full);
}

TEST(TypesTest, AllFundamentalAndCompoundRoundTrip) {
    std::vector<Value> values;
    values.push_back(Value::none());
    values.push_back(Value::fromBool(false));
    values.push_back(Value::fromBool(true));
    values.push_back(Value::fromInt8(-42));
    values.push_back(Value::fromUInt8(200));
    values.push_back(Value::fromInt16(-12345));
    values.push_back(Value::fromUInt16(54321));
    values.push_back(Value::fromInt32(-1000000));
    values.push_back(Value::fromUInt32(3000000000U));
    values.push_back(Value::fromInt64(-9000000000000LL));
    values.push_back(Value::fromUInt64(18000000000000ULL));
    values.push_back(Value::fromFloat(1.23F));
    values.push_back(Value::fromDouble(3.14159265358979));
    values.push_back(Value::fromLongDouble(2.718281828459045L));
    values.push_back(Value::fromTime(Time{1700000000LL, 123456789U}));
    values.push_back(Value::fromVersion(Version{100, 7}));
    values.push_back(Value::fromString("hello_sstv2"));
    values.push_back(Value::fromU16String(u"utf16_str"));
    values.push_back(Value::fromU32String(U"utf32_str"));
    values.push_back(Value::fromBinary(std::string("\x00\x01\xff\x00\xab", 5)));

    Array arr = {Variant::fromInt32(-5), Variant::fromString("abc"), Variant::fromBool(true)};
    values.push_back(Value::fromArray(arr));

    Map mp;
    mp.emplace(Variant::fromInt32(10), Variant::fromString("ten"));
    mp.emplace(Variant::fromString("pi"), Variant::fromDouble(3.14));
    values.push_back(Value::fromMap(mp));

    for (const auto& orig : values) {
        std::string payload;
        orig.encodePayload(&payload);
        auto dec = Value::decodePayload(orig.type(), payload);
        ASSERT_FALSE(dec.hasError()) << dec.error().describe();
        EXPECT_EQ(dec.value(), orig);

        std::string tagged;
        orig.encodeTagged(&tagged);
        std::string_view view = tagged;
        auto dec2 = Value::decodeTagged(&view);
        ASSERT_FALSE(dec2.hasError()) << dec2.error().describe();
        EXPECT_EQ(dec2.value(), orig);
        EXPECT_TRUE(view.empty());
    }
}

TEST(TypesTest, MapComparisonDoesNotInfiniteLoop) {
    Map m1;
    m1.emplace(Variant::fromInt32(1), Variant::fromString("a"));
    m1.emplace(Variant::fromInt32(2), Variant::fromString("b"));

    Map m2 = m1;
    EXPECT_EQ(compareMap(m1, m2), 0);

    m2[Variant::fromInt32(2)] = Variant::fromString("c");
    EXPECT_LT(compareMap(m1, m2), 0);
    EXPECT_GT(compareMap(m2, m1), 0);

    m2.emplace(Variant::fromInt32(3), Variant::fromString("d"));
    EXPECT_LT(compareMap(m1, m2), 0);
}

TEST(SchemaTest, ExternalToInternalAndChecksum) {
    ExternalSchema ext;
    ext.row_key_columns = {
        ColumnSchema{"Key1", DataType::kUInt32, true},
        ColumnSchema{"Key2", DataType::kString, true},
    };
    ext.checksum_key = {0, 1};
    ext.split_key = 1;

    auto internal = InternalSchema::fromExternal(ext);
    ASSERT_FALSE(internal.hasError());
    const auto& s = internal.value();
    EXPECT_EQ(s.rowKeyCount(), 2U);
    EXPECT_EQ(s.allKeyCount(), 4U);
    EXPECT_EQ(s.columnCount(), 9U);
    EXPECT_EQ(s.version_key, 2U);
    EXPECT_EQ(s.system_key, 2U);
    EXPECT_EQ(s.non_key, 4U);
    EXPECT_FALSE(s.columns[s.version_key].ascend);

    std::vector<Value> k1 = {Value::fromUInt32(1),
                             Value::fromString("abc"),
                             Value::fromVersion(Version{100, 0}),
                             Value::fromUInt8(0)};
    std::vector<Value> k2 = {Value::fromUInt32(1),
                             Value::fromString("abc"),
                             Value::fromVersion(Version{50, 0}),
                             Value::fromUInt8(0)};
    // Version is descending: Version 100 comes BEFORE Version 50.
    EXPECT_LT(compareAllKeys(s, k1, k2), 0);
    EXPECT_EQ(compareRowKeys(s, k1, k2), 0);

    const uint64_t c1 = computeRowChecksum(s, k1, Value::fromString("xyz"));
    const uint64_t c2 = computeRowChecksum(s, k1, Value::fromString("xyw"));
    EXPECT_NE(c1, c2);

    const uint64_t f_bool = RowFlag::encode(DataType::kBool, true, true);
    EXPECT_EQ(RowFlag::dataType(f_bool), DataType::kBool);
    EXPECT_TRUE(RowFlag::hasChecksum(f_bool));
    EXPECT_TRUE(RowFlag::boolValue(f_bool));
}

TEST(TypesTest, RejectsTrailingBytesInPayload) {
    std::string payload;
    Variant::fromInt32(42).encodePayload(&payload);
    payload.push_back('\x00'); // Trailing garbage byte
    auto res = Variant::decodePayload(DataType::kInt32, payload);
    EXPECT_TRUE(res.hasError());
    EXPECT_EQ(res.error().code(), StatusCode::kDataCorruption);
}

} // namespace
} // namespace pl::sstv2
