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
#include <random>

#include "cpp/pl/sstv2/pattern.h"
#include "cpp/pl/sstv2/prefix_compress.h"

namespace pl::sstv2 {
namespace {

TEST(PatternTest, Mode0AndFloatingTypes) {
    ArithmeticColumnData col = ArithmeticColumnData::create(DataType::kDouble, 5);
    const std::vector<double> vals = {-1.5, 0.0, 1.25, 3.14159, 1e12};
    for (double v : vals) {
        col.appendDouble(v);
    }
    auto enc = encodePattern(col, PatternType::kNone);
    ASSERT_FALSE(enc.hasError());
    auto reader = PatternReader::open(DataType::kDouble, enc.value());
    ASSERT_FALSE(reader.hasError());
    EXPECT_EQ(reader.value().patternType(), PatternType::kNone);
    for (size_t i = 0; i < vals.size(); ++i) {
        auto g = reader.value().get(i);
        ASSERT_FALSE(g.hasError());
        EXPECT_DOUBLE_EQ(g.value().asDouble(), vals[i]);
    }
}

TEST(PatternTest, Mode1StreamVByteAndSmallIntOptimization) {
    // 1. Small-integer optimization (all <= 255 -> omits control stream).
    ArithmeticColumnData small = ArithmeticColumnData::create(DataType::kUInt32, 300);
    for (uint32_t i = 0; i < 300; ++i) {
        small.appendUInt32(i % 200);
    }
    auto enc_small = encodePattern(small, PatternType::kStreamVByte);
    ASSERT_FALSE(enc_small.hasError());
    // Should be ~305 bytes (no control stream overhead).
    EXPECT_LT(enc_small.value().size(), 320U);
    auto r_small = PatternReader::open(DataType::kUInt32, enc_small.value());
    ASSERT_FALSE(r_small.hasError());
    for (size_t i = 0; i < 300; ++i) {
        EXPECT_EQ(r_small.value().getUInt64(i).value(), i % 200);
    }

    // 2. General multi-byte Stream VByte across multiple 128-element checkpoints (signed Int64).
    ArithmeticColumnData big = ArithmeticColumnData::create(DataType::kInt64, 400);
    std::vector<int64_t> expected;
    for (int64_t i = 0; i < 400; ++i) {
        const int64_t v = (i % 7 == 0) ? -(i * 1000000LL) : (i * 37LL - 500LL);
        expected.push_back(v);
        big.appendInt64(v);
    }
    auto enc_big = encodePattern(big, PatternType::kStreamVByte);
    ASSERT_FALSE(enc_big.hasError());
    auto r_big = PatternReader::open(DataType::kInt64, enc_big.value());
    ASSERT_FALSE(r_big.hasError());
    for (size_t i = 0; i < expected.size(); ++i) {
        EXPECT_EQ(r_big.value().getInt64(i).value(), expected[i]) << "index=" << i;
    }
}

TEST(PatternTest, Mode2PforWithExceptionsAndSigned) {
    ArithmeticColumnData col = ArithmeticColumnData::create(DataType::kUInt64, 300);
    std::vector<uint64_t> expected;
    for (size_t i = 0; i < 300; ++i) {
        // Mostly tight cluster around 10000..10015, with rare large outliers (triggers exceptions).
        uint64_t v = 10000ULL + (i % 15);
        if (i == 5 || i == 129 || i == 255) {
            v = 999999999999ULL + i;
        }
        expected.push_back(v);
        col.appendUInt64(v);
    }
    auto enc = encodePattern(col, PatternType::kPfor, 64);
    ASSERT_FALSE(enc.hasError());
    // Must be dramatically smaller than raw 300 * 8 = 2400 bytes.
    EXPECT_LT(enc.value().size(), 400U);

    auto reader = PatternReader::open(DataType::kUInt64, enc.value());
    ASSERT_FALSE(reader.hasError());
    EXPECT_EQ(reader.value().patternType(), PatternType::kPfor);
    for (size_t i = 0; i < expected.size(); ++i) {
        auto val = reader.value().getUInt64(i);
        ASSERT_FALSE(val.hasError()) << val.error().describe();
        EXPECT_EQ(val.value(), expected[i]) << "index=" << i;
    }

    // Signed Int32 PFOR.
    ArithmeticColumnData scol = ArithmeticColumnData::create(DataType::kInt32, 200);
    for (int32_t i = 0; i < 200; ++i) {
        scol.appendInt32((i == 100) ? -1000000 : (i % 5) - 2);
    }
    auto senc = encodePattern(scol, PatternType::kPfor, 32);
    ASSERT_FALSE(senc.hasError());
    auto sr = PatternReader::open(DataType::kInt32, senc.value());
    ASSERT_FALSE(sr.hasError());
    for (int32_t i = 0; i < 200; ++i) {
        EXPECT_EQ(sr.value().getInt64(i).value(), (i == 100) ? -1000000 : (i % 5) - 2);
    }
}

TEST(PatternTest, Mode3DictionaryAndBool) {
    ArithmeticColumnData bcol = ArithmeticColumnData::create(DataType::kBool, 100);
    for (size_t i = 0; i < 100; ++i) {
        bcol.appendBool((i % 3) == 0);
    }
    auto benc = encodeBestPattern(bcol, true);
    ASSERT_FALSE(benc.hasError());
    auto br = PatternReader::open(DataType::kBool, benc.value());
    ASSERT_FALSE(br.hasError());
    EXPECT_EQ(br.value().patternType(), PatternType::kDictionary);
    for (size_t i = 0; i < 100; ++i) {
        EXPECT_EQ(br.value().get(i).value().asBool(), (i % 3) == 0);
    }

    // Constant column: dict_size == 1 -> 0-bit index stream!
    ArithmeticColumnData ccol = ArithmeticColumnData::create(DataType::kUInt64, 500);
    for (size_t i = 0; i < 500; ++i) {
        ccol.appendUInt64(424242ULL);
    }
    auto cenc = encodePattern(ccol, PatternType::kDictionary);
    ASSERT_FALSE(cenc.hasError());
    EXPECT_LT(cenc.value().size(), 16U);
    auto cr = PatternReader::open(DataType::kUInt64, cenc.value());
    ASSERT_FALSE(cr.hasError());
    EXPECT_EQ(cr.value().getUInt64(0).value(), 424242ULL);
    EXPECT_EQ(cr.value().getUInt64(499).value(), 424242ULL);
}

TEST(PatternTest, Mode4And5ArithmeticProgressionAndDirectFind) {
    // Spec Figure 40 example: {3, 4, 7, 8, 11}, subseq_len = 2, step = 4 ascending.
    ArithmeticColumnData fig40 = ArithmeticColumnData::create(DataType::kInt32, 5);
    for (int32_t v : {3, 4, 7, 8, 11}) {
        fig40.appendInt32(v);
    }
    auto enc40 = encodePattern(fig40, PatternType::kArithmeticAsc);
    ASSERT_FALSE(enc40.hasError());
    auto r40 = PatternReader::open(DataType::kInt32, enc40.value());
    ASSERT_FALSE(r40.hasError());
    EXPECT_EQ(r40.value().patternType(), PatternType::kArithmeticAsc);
    EXPECT_EQ(r40.value().getInt64(0).value(), 3);
    EXPECT_EQ(r40.value().getInt64(1).value(), 4);
    EXPECT_EQ(r40.value().getInt64(2).value(), 7);
    EXPECT_EQ(r40.value().getInt64(3).value(), 8);
    EXPECT_EQ(r40.value().getInt64(4).value(), 11);

    // Descending with subseq_len = 1 and O(1) direct find.
    ArithmeticColumnData desc = ArithmeticColumnData::create(DataType::kInt64, 1000);
    for (int64_t i = 0; i < 1000; ++i) {
        desc.appendInt64(50000 - i * 10);
    }
    auto enc_desc = encodeBestPattern(desc, true);
    ASSERT_FALSE(enc_desc.hasError());
    EXPECT_LT(enc_desc.value().size(), 20U); // O(1) space independent of length!
    auto r_desc = PatternReader::open(DataType::kInt64, enc_desc.value());
    ASSERT_FALSE(r_desc.hasError());
    EXPECT_EQ(r_desc.value().patternType(), PatternType::kArithmeticDesc);
    EXPECT_EQ(r_desc.value().getInt64(777).value(), 50000 - 7770);

    auto hit = r_desc.value().tryDirectFind(Variant::fromInt64(50000 - 7770));
    ASSERT_TRUE(hit.has_value());
    ASSERT_TRUE(hit->has_value());
    EXPECT_EQ(**hit, 777U);

    auto miss = r_desc.value().tryDirectFind(Variant::fromInt64(50000 - 7775));
    ASSERT_TRUE(miss.has_value());
    EXPECT_FALSE(miss->has_value());
}

TEST(PatternTest, Mode100CompoundPattern) {
    ArithmeticColumnData s0 = ArithmeticColumnData::create(DataType::kUInt8, 10);
    ArithmeticColumnData s1 = ArithmeticColumnData::create(DataType::kInt32, 10);
    ArithmeticColumnData s2 = ArithmeticColumnData::create(DataType::kUInt64, 10);
    for (int i = 0; i < 10; ++i) {
        s0.appendUInt8(static_cast<uint8_t>(i % 2));
        s1.appendInt32(100 + i * 5);
        s2.appendUInt64(1000000ULL + static_cast<uint64_t>(i));
    }
    auto enc = encodeCompoundPattern({s0, s1, s2}, true);
    ASSERT_FALSE(enc.hasError());
    auto cr = CompoundPatternReader::open(enc.value());
    ASSERT_FALSE(cr.hasError());
    ASSERT_EQ(cr.value().subPatternCount(), 3U);
    for (size_t i = 0; i < 10; ++i) {
        EXPECT_EQ(cr.value().subReader(0).getUInt64(i).value(), i % 2);
        EXPECT_EQ(cr.value().subReader(1).getInt64(i).value(), 100 + static_cast<int64_t>(i) * 5);
        EXPECT_EQ(cr.value().subReader(2).getUInt64(i).value(), 1000000ULL + i);
    }
}

TEST(PrefixCompressTest, SpecExamplesAndZeroCopyCompare) {
    // Spec Table 3 / Figure 31 dataset + Figure 32 dataset + URLs.
    const std::vector<std::string> items = {
        "a",
        "ab",
        "abc",
        "abcf",
        "abx",
        "abxy",
        "aby",
        "abyz",
        "ValueFile",
        "acbd",
        "acce",
        "adbde",
        "adcf",
        "https://cloud.baidu.com/product/table/doc/v2",
        "https://cloud.baidu.com/product/table/doc/v3",
        "https://cloud.baidu.com/product/bos/doc/v1",
        "https://cloud.baidu.com/product/bos/doc/v2",
        "",
    };

    MultiPrefixCompressOptions opts;
    opts.max_rounds = 15;
    opts.converge_ratio = 0.99;
    auto res = multiPrefixCompress(items, opts);

    size_t orig_total = 0;
    for (const auto& s : items) {
        orig_total += s.size();
    }
    EXPECT_GT(res.rounds, 0U);
    EXPECT_LE(res.rounds, kMaxPrefixCompressRounds);
    EXPECT_LT(res.pool.size(), orig_total);

    // Verify lossless reconstruction and zero-copy comparison against every pair.
    for (size_t i = 0; i < items.size(); ++i) {
        EXPECT_EQ(reconstructFromSegments(res.pool, res.segments[i]), items[i]);
        for (size_t j = 0; j < items.size(); ++j) {
            const int expected = (items[i] < items[j]) ? -1 : ((items[i] > items[j]) ? 1 : 0);
            EXPECT_EQ(compareSegmentedBytes(res.pool, res.segments[i], items[j]), expected)
                << "i=" << i << " j=" << j;
        }
    }
}

TEST(PatternTest, RejectsCorruptedPforBitWidthAndNegativeStep) {
    // 1. PFOR with bit_width = 70 (> 64) must be rejected cleanly without UB.
    ArithmeticColumnData col = ArithmeticColumnData::create(DataType::kUInt32, 4);
    for (uint32_t v : {10U, 11U, 12U, 13U}) {
        col.appendUInt32(v);
    }
    auto enc = encodePattern(col, PatternType::kPfor, 4);
    ASSERT_FALSE(enc.hasError());
    // Header: mode(1) + len(1) + min(1) + max(1) + group_size(1) + exc_cnt(1) + base_bw(1) +
    // data_bw(1)...
    std::string bad_pfor = enc.value();
    bad_pfor[6] = 70; // base_bw = 70 (> 64)
    auto r1 = PatternReader::open(DataType::kUInt32, bad_pfor);
    EXPECT_TRUE(r1.hasError());
    EXPECT_EQ(r1.error().code(), StatusCode::kDataCorruption);

    // 2. Mode 4 with negative signed step must be rejected.
    ArithmeticColumnData scol = ArithmeticColumnData::create(DataType::kInt32, 3);
    for (int32_t v : {1, 3, 5}) {
        scol.appendInt32(v);
    }
    auto senc = encodePattern(scol, PatternType::kArithmeticAsc);
    ASSERT_FALSE(senc.hasError());
    std::string bad_step = senc.value();
    // Replace final zigzag-encoded step (4 -> 2) with zigzag(-1) = 1.
    bad_step.back() = 1;
    auto r2 = PatternReader::open(DataType::kInt32, bad_step);
    EXPECT_TRUE(r2.hasError());
    EXPECT_EQ(r2.error().code(), StatusCode::kDataCorruption);
}

} // namespace
} // namespace pl::sstv2
