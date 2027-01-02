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

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <filesystem>
#include <gtest/gtest.h>
#include <limits>
#include <random>
#include <set>
#include <thread>

#include "cpp/pl/sstv2/block_cache.h"
#include "cpp/pl/sstv2/encoding.h"
#include "cpp/pl/sstv2/file_system.h"
#include "cpp/pl/sstv2/pattern.h"
#include "cpp/pl/sstv2/reader.h"
#include "cpp/pl/sstv2/writer.h"

namespace pl::sstv2 {
namespace {

TEST(PatternStressTest, AllIntegralTypesExtremeValuesAndBulkDecodeConsistency) {
    auto verifyColumn = [](const ArithmeticColumnData& col) {
        std::vector<PatternType> modes = {PatternType::kNone, PatternType::kDictionary};
        if (col.type != DataType::kBool) {
            modes.push_back(PatternType::kPfor);
            modes.push_back(PatternType::kArithmeticAsc);
            modes.push_back(PatternType::kArithmeticDesc);
        }
        if (col.type == DataType::kInt16 || col.type == DataType::kUInt16 ||
            col.type == DataType::kInt32 || col.type == DataType::kUInt32 ||
            col.type == DataType::kInt64 || col.type == DataType::kUInt64) {
            modes.push_back(PatternType::kStreamVByte);
        }

        for (PatternType m : modes) {
            auto enc = encodePattern(col, m, 32);
            if (enc.hasError()) {
                // Only Mode 4/5 may decline non-arithmetic sequences.
                EXPECT_TRUE(m == PatternType::kArithmeticAsc || m == PatternType::kArithmeticDesc);
                continue;
            }
            auto r_res = PatternReader::open(col.type, enc.value());
            ASSERT_FALSE(r_res.hasError())
                << "type=" << dataTypeName(col.type) << " mode=" << static_cast<int>(m)
                << " err=" << r_res.error().describe();
            const PatternReader& reader = r_res.value();
            ASSERT_EQ(reader.count(), col.count);

            auto bulk = reader.decodeAll();
            ASSERT_FALSE(bulk.hasError()) << bulk.error().describe();
            ASSERT_EQ(bulk.value().size(), col.count);

            for (size_t i = 0; i < col.count; ++i) {
                const Variant expected = col.getVariant(i);
                auto single = reader.get(i);
                ASSERT_FALSE(single.hasError()) << single.error().describe();
                EXPECT_EQ(single.value(), expected)
                    << "type=" << dataTypeName(col.type) << " mode=" << static_cast<int>(m)
                    << " i=" << i;
                EXPECT_EQ(bulk.value()[i], expected);
            }
        }
    };

    // Signed 64-bit extremes + outliers across multiple groups and 128-element checkpoints.
    {
        ArithmeticColumnData col = ArithmeticColumnData::create(DataType::kInt64, 300);
        std::mt19937_64 rng(20270102);
        for (size_t i = 0; i < 300; ++i) {
            int64_t v = 0;
            if (i == 0) {
                v = std::numeric_limits<int64_t>::min();
            } else if (i == 1) {
                v = std::numeric_limits<int64_t>::max();
            } else if (i == 127 || i == 128 || i == 255) {
                v = -static_cast<int64_t>(rng() & 0x7FFFFFFFFFFFFFFFULL);
            } else {
                v = static_cast<int64_t>(i % 10) - 5;
            }
            col.appendInt64(v);
        }
        verifyColumn(col);
    }

    // Unsigned 64-bit extremes + full-width random values.
    {
        ArithmeticColumnData col = ArithmeticColumnData::create(DataType::kUInt64, 260);
        std::mt19937_64 rng(42);
        for (size_t i = 0; i < 260; ++i) {
            uint64_t v =
                (i == 0) ? 0ULL : ((i == 1) ? std::numeric_limits<uint64_t>::max() : rng());
            col.appendUInt64(v);
        }
        verifyColumn(col);
    }

    // Signed 16-bit small values triggering StreamVByte small-int optimization with negatives.
    {
        ArithmeticColumnData col = ArithmeticColumnData::create(DataType::kInt16, 200);
        for (int i = 0; i < 200; ++i) {
            col.appendInt16(static_cast<int16_t>((i % 200) - 100)); // zigzag <= 200 <= 255
        }
        verifyColumn(col);
    }

    // Int8 / UInt8 boundary values.
    {
        ArithmeticColumnData s8 = ArithmeticColumnData::create(DataType::kInt8, 128);
        ArithmeticColumnData u8 = ArithmeticColumnData::create(DataType::kUInt8, 128);
        for (int i = 0; i < 128; ++i) {
            s8.appendInt8(static_cast<int8_t>(i - 64));
            u8.appendUInt8(static_cast<uint8_t>(i * 2));
        }
        verifyColumn(s8);
        verifyColumn(u8);
    }
}

TEST(PropertyFuzzTest, ComplexMultiTypeSchemaIteratorStatsAndPrefixMatrix) {
    // 5-column RowKey with mixed types & mixed ascending/descending directions.
    ExternalSchema ext;
    ext.row_key_columns = {
        ColumnSchema{"PartId", DataType::kInt64, false}, // descending
        ColumnSchema{"Path", DataType::kString, true},
        ColumnSchema{"EventTime", DataType::kTime, true},
        ColumnSchema{"U16Tag", DataType::kU16String, false}, // descending
        ColumnSchema{"BinKey", DataType::kBinary, true},
    };
    ext.checksum_key = {0, 1, 2, 4};
    ext.split_key = 2;

    const InternalSchema ischema = InternalSchema::fromExternal(ext).value();

    // Generate 320 randomized rows with multi-version duplicates (some RowKeys span blocks).
    std::mt19937_64 rng(99887766ULL);
    std::vector<UserRow> truth;
    const std::vector<std::string> path_prefixes = {
        "com/baidu/cloud/table/shard_0/",
        "com/baidu/cloud/table/shard_1/",
        "com/baidu/cloud/bos/bucket_a/",
        "org/apache/doris/segment_v2/",
    };

    for (int rk_idx = 0; rk_idx < 80; ++rk_idx) {
        const int64_t part_id = (rk_idx % 5) * 10 - 20;
        const std::string path =
            path_prefixes[rk_idx % path_prefixes.size()] + "obj_" + std::to_string(rk_idx);
        const Time ts{1700000000LL + (rk_idx % 7) * 100, static_cast<uint32_t>(rk_idx * 1000)};
        const std::u16string u16 = (rk_idx % 2 == 0)
                                       ? u"alpha_tag"
                                       : std::u16string(u"beta_") + char16_t('0' + (rk_idx % 10));
        std::string bin(4, '\0');
        bin[0] = static_cast<char>(rk_idx & 0xFF);
        bin[1] = '\0'; // Embedded NUL byte
        bin[2] = static_cast<char>((rk_idx * 7) & 0xFF);
        bin[3] = static_cast<char>(0xFF);

        // 4 versions per RowKey (some rows share identical RowKey across DataBlock boundaries).
        for (uint64_t v = 0; v < 4; ++v) {
            UserRow row;
            row.all_key = {
                Value::fromInt64(part_id),
                Value::fromString(path),
                Value::fromTime(ts),
                Value::fromU16String(u16),
                Value::fromBinary(bin),
                Value::fromVersion(Version{1000 + v * 10, static_cast<uint64_t>(rk_idx)}),
                Value::fromUInt8(static_cast<uint8_t>(v % 3)),
            };
            switch ((rk_idx * 4 + v) % 10) {
                case 0:
                    row.value = Value::none();
                    break;
                case 1:
                    row.value = Value::fromBool((v & 1U) != 0U);
                    break;
                case 2:
                    row.value = Value::fromInt64(static_cast<int64_t>(rng()));
                    break;
                case 3:
                    row.value = Value::fromDouble(
                        (v == 0) ? std::numeric_limits<double>::quiet_NaN() : (rk_idx * -1.25));
                    break;
                case 4:
                    row.value = Value::fromString("small_inline_" + std::to_string(v));
                    break;
                case 5:
                    row.value = Value::fromString(
                        "large_external_" + std::string(64, 'a' + static_cast<char>(rk_idx % 26)) +
                        "_" + std::to_string(v));
                    break;
                case 6:
                    row.value = Value::fromU32String(U"utf32_payload");
                    break;
                case 7:
                    row.value = Value::fromBinary(std::string("\x00\xfe\x00\x01", 4));
                    break;
                case 8: {
                    Array a = {Variant::fromInt32(rk_idx),
                               Variant::fromBool(true),
                               Variant::fromString(path)};
                    row.value = Value::fromArray(std::move(a));
                    break;
                }
                case 9: {
                    Map m;
                    m.emplace(Variant::fromString("id"), Variant::fromInt64(part_id));
                    m.emplace(Variant::fromUInt8(1), Variant::fromDouble(3.14159));
                    row.value = Value::fromMap(std::move(m));
                    break;
                }
            }
            truth.push_back(std::move(row));
        }
    }

    // Sort ground truth strictly by InternalSchema's all_key comparator.
    std::sort(truth.begin(), truth.end(), [&](const UserRow& a, const UserRow& b) {
        return compareAllKeys(ischema, a.all_key, b.all_key) < 0;
    });

    // Test matrix across compression, pattern storage, and prefix compression rounds.
    struct MatrixCase {
        bool pattern;
        uint8_t prefix_rounds;
        CompressionType comp;
        uint64_t embed_threshold;
    };
    const std::vector<MatrixCase> cases = {
        {false, 0, CompressionType::kNone, 24},
        {true, 5, CompressionType::kNone, 24},
        {true, 15, CompressionType::kSnappy, 0},
        {true, 8, CompressionType::kZstd, 4096},
    };

    for (size_t ci = 0; ci < cases.size(); ++ci) {
        const auto& mc = cases[ci];
        FileSystemPtr fs = createInMemoryFileSystem();
        const std::string uri = "mem://fuzz/case_" + std::to_string(ci) + "/data.key";

        WriterOptions wopts;
        wopts.fs = fs;
        wopts.config.max_embedded_value_size_in_byte = mc.embed_threshold;
        wopts.config.max_data_block_row_count = 6; // Splits identical RowKeys across blocks
        wopts.config.max_index_block_row_count = 4;
        wopts.config.row_count_keys = {0, 4};      // PartId count, full RowKey count
        wopts.config.min_max_keys = {{1}, {2, 5}}; // Non-first-column MinMax
        wopts.config.bloom_filter_keys = {{0, 1}, {0, 1, 2, 3, 4}};
        wopts.config.row_size_keys = {{0}};
        wopts.data_block_options.enable_pattern_storage = mc.pattern;
        wopts.data_block_options.max_prefix_compress_rounds = mc.prefix_rounds;
        wopts.data_block_options.compression = mc.comp;
        wopts.index_block_options.enable_pattern_storage = mc.pattern;
        wopts.index_block_options.compression = mc.comp;
        // Exercise multi-threaded async block encoding pipeline on alternating matrix cases.
        wopts.encode_threads = (ci % 2 == 1) ? 4U : 0U;

        auto writer = SSTableV2Writer::create(uri, ext, wopts).value();
        for (const auto& row : truth) {
            ASSERT_FALSE(writer->add(row).hasError());
        }
        auto st = writer->finish();
        ASSERT_FALSE(st.hasError()) << st.error().describe();

        EXPECT_EQ(st.value().row_count, truth.size());
        EXPECT_EQ(st.value().row_count_by_key[0], 5U);  // 5 distinct PartIds
        EXPECT_EQ(st.value().row_count_by_key[1], 80U); // 80 distinct RowKeys

        // Verify MinMaxKey[0] (Path column) equals global min/max Path across all rows.
        std::string expected_min_path = truth[0].all_key[1].asVariant().asBytes();
        std::string expected_max_path = expected_min_path;
        for (const auto& r : truth) {
            const auto& p = r.all_key[1].asVariant().asBytes();
            expected_min_path = std::min(expected_min_path, p);
            expected_max_path = std::max(expected_max_path, p);
        }
        EXPECT_EQ(st.value().key_min_by_key[0][0].asVariant().asBytes(), expected_min_path);
        EXPECT_EQ(st.value().key_max_by_key[0][0].asVariant().asBytes(), expected_max_path);

        auto cache = createBlockCache(256 * 1024);
        ReaderOptions ropts;
        ropts.fs = fs;
        ropts.block_cache = cache;
        auto reader = SSTableV2Reader::open(uri, ropts).value();

        // Single-pass verify.
        auto vr = reader->verify();
        ASSERT_FALSE(vr.hasError()) << vr.error().describe();
        EXPECT_EQ(vr.value().total_rows_verified, truth.size());

        // Exact lookup for every single row (get, getValue, and zero-copy getPinnable).
        PinnableValue pv;
        for (const auto& expected : truth) {
            auto got = reader->get(expected.all_key);
            ASSERT_FALSE(got.hasError()) << got.error().describe();
            ASSERT_TRUE(got.value().has_value());
            EXPECT_EQ(*got.value(), expected);

            auto gv = reader->getValue(expected.all_key);
            ASSERT_FALSE(gv.hasError()) << gv.error().describe();
            ASSERT_TRUE(gv.value().has_value());
            EXPECT_EQ(*gv.value(), expected.value);

            auto gp = reader->getPinnable(expected.all_key, &pv);
            ASSERT_FALSE(gp.hasError()) << gp.error().describe();
            ASSERT_TRUE(gp.value());
            auto mat = pv.toValue();
            ASSERT_FALSE(mat.hasError()) << mat.error().describe();
            EXPECT_EQ(mat.value(), expected.value);
        }

        // Pull-based Iterator: full forward iteration.
        {
            auto it = reader->newIterator();
            size_t idx = 0;
            for (it.seekToFirst(); it.valid(); it.next()) {
                ASSERT_LT(idx, truth.size());
                EXPECT_EQ(it.row(), truth[idx]);
                ++idx;
            }
            EXPECT_TRUE(it.status().isOk());
            EXPECT_EQ(idx, truth.size());
        }

        // Pull-based Iterator: skipCurrentRowKey across all 80 distinct RowKeys (including
        // cross-block).
        {
            auto it = reader->newIterator();
            size_t distinct_count = 0;
            for (it.seekToFirst(); it.valid(); it.skipCurrentRowKey()) {
                ASSERT_LT(distinct_count * 4, truth.size());
                EXPECT_EQ(it.row(), truth[distinct_count * 4]);
                ++distinct_count;
            }
            EXPECT_TRUE(it.status().isOk());
            EXPECT_EQ(distinct_count, 80U);
        }

        // Pull-based Iterator: seek() exact, between-keys, before-first, after-last.
        {
            auto it = reader->newIterator();
            it.seek(truth[123].all_key);
            ASSERT_TRUE(it.valid());
            EXPECT_EQ(it.row(), truth[123]);

            // Key larger than all keys (PartId is descending, so INT64_MIN sorts last!).
            std::vector<Value> past_end = truth.back().all_key;
            past_end[0] = Value::fromInt64(std::numeric_limits<int64_t>::min());
            it.seek(past_end);
            EXPECT_FALSE(it.valid());
            EXPECT_TRUE(it.status().isOk());

            // Key smaller than all keys (PartId is descending, so INT64_MAX sorts first!).
            std::vector<Value> before_first = truth.front().all_key;
            before_first[0] = Value::fromInt64(std::numeric_limits<int64_t>::max());
            it.seek(before_first);
            ASSERT_TRUE(it.valid());
            EXPECT_EQ(it.row(), truth.front());
        }

        // Column scan across all 7 key columns (covering Int64, String, Time, U16String, Binary,
        // Version, UInt8).
        auto cols = reader->scanColumns({0, 1, 2, 3, 4, 5, 6});
        ASSERT_FALSE(cols.hasError()) << cols.error().describe();
        for (size_t c = 0; c < 7; ++c) {
            ASSERT_EQ(cols.value()[c].size(), truth.size());
            for (size_t r = 0; r < truth.size(); ++r) {
                EXPECT_EQ(cols.value()[c][r], truth[r].all_key[c]);
            }
        }

        // Precision scanUInt64Column and aggregateUInt64Column on column 6 (UInt8 Type).
        std::vector<uint64_t> scanned_types;
        auto sc_st = reader->scanUInt64Column(6, [&](std::span<const uint64_t> chunk) {
            scanned_types.insert(scanned_types.end(), chunk.begin(), chunk.end());
            return true;
        });
        ASSERT_FALSE(sc_st.hasError()) << sc_st.error().describe();
        ASSERT_EQ(scanned_types.size(), truth.size());
        uint64_t expected_sum = 0;
        uint64_t expected_min = std::numeric_limits<uint64_t>::max();
        uint64_t expected_max = 0;
        for (size_t r = 0; r < truth.size(); ++r) {
            const uint64_t v = truth[r].all_key[6].asVariant().asUInt8();
            EXPECT_EQ(scanned_types[r], v);
            expected_sum += v;
            expected_min = std::min(expected_min, v);
            expected_max = std::max(expected_max, v);
        }
        auto agg = reader->aggregateUInt64Column(6);
        ASSERT_FALSE(agg.hasError()) << agg.error().describe();
        EXPECT_EQ(agg.value().count, truth.size());
        EXPECT_EQ(agg.value().min_u, expected_min);
        EXPECT_EQ(agg.value().max_u, expected_max);
        EXPECT_EQ(static_cast<uint64_t>(agg.value().sum_u), expected_sum);
    }
}

TEST(BlockCacheTest, IsolationEvictionHitRateAndConcurrency) {
    FileSystemPtr fs = createInMemoryFileSystem();
    ExternalSchema ext;
    ext.row_key_columns = {ColumnSchema{"Id", DataType::kUInt64, true}};

    auto writeTable = [&](const std::string& uri, uint64_t offset_tag) {
        WriterOptions wopts;
        wopts.fs = fs;
        wopts.config.max_data_block_row_count = 4;
        wopts.config.max_index_block_row_count = 3;
        auto w = SSTableV2Writer::create(uri, ext, wopts).value();
        std::vector<UserRow> rows;
        for (uint64_t i = 0; i < 60; ++i) {
            UserRow r;
            r.all_key = {
                Value::fromUInt64(i), Value::fromVersion(Version{1, 0}), Value::fromUInt8(0)};
            r.value =
                Value::fromString("tbl_" + std::to_string(offset_tag) + "_v_" + std::to_string(i));
            EXPECT_FALSE(w->add(r).hasError());
            rows.push_back(std::move(r));
        }
        EXPECT_FALSE(w->finish().hasError());
        return rows;
    };

    const auto rows_a = writeTable("mem://cache/a.key", 1);
    const auto rows_b = writeTable("mem://cache/b.key", 2);

    // 1. Large cache: second pass must achieve 100% cache hit rate (zero additional misses).
    {
        auto cache = createBlockCache(4 * 1024 * 1024);
        ReaderOptions ropts;
        ropts.fs = fs;
        ropts.block_cache = cache;
        auto ra = SSTableV2Reader::open("mem://cache/a.key", ropts).value();
        auto rb = SSTableV2Reader::open("mem://cache/b.key", ropts).value();

        // Warm cache.
        for (size_t i = 0; i < rows_a.size(); ++i) {
            EXPECT_EQ(ra->get(rows_a[i].all_key).value().value(), rows_a[i]);
            EXPECT_EQ(rb->get(rows_b[i].all_key).value().value(), rows_b[i]);
        }
        const uint64_t misses_after_warm = cache->misses();
        const uint64_t hits_before_hot = cache->hits();

        // Hot pass: zero new misses, strictly increasing hits, no cross-file contamination.
        for (size_t i = 0; i < rows_a.size(); ++i) {
            EXPECT_EQ(ra->get(rows_a[i].all_key).value().value(), rows_a[i]);
            EXPECT_EQ(rb->get(rows_b[i].all_key).value().value(), rows_b[i]);
        }
        EXPECT_EQ(cache->misses(), misses_after_warm);
        EXPECT_GT(cache->hits(), hits_before_hot);
    }

    // 2. Tiny cache (forces constant LRU evictions) under 8-thread concurrent access.
    {
        auto tiny_cache = createBlockCache(4096, /*num_shards=*/4);
        ReaderOptions ropts;
        ropts.fs = fs;
        ropts.block_cache = tiny_cache;
        auto ra = SSTableV2Reader::open("mem://cache/a.key", ropts).value();
        auto rb = SSTableV2Reader::open("mem://cache/b.key", ropts).value();

        std::atomic<bool> failed{false};
        std::vector<std::thread> threads;
        for (int t = 0; t < 8; ++t) {
            threads.emplace_back([&, t]() {
                for (int k = 0; k < 100; ++k) {
                    const size_t idx = static_cast<size_t>((t * 11 + k * 7) % rows_a.size());
                    auto ga = ra->get(rows_a[idx].all_key);
                    auto gb = rb->get(rows_b[idx].all_key);
                    if (ga.hasError() || !ga.value().has_value() || *ga.value() != rows_a[idx] ||
                        gb.hasError() || !gb.value().has_value() || *gb.value() != rows_b[idx]) {
                        failed.store(true);
                        return;
                    }
                }
            });
        }
        for (auto& th : threads) {
            th.join();
        }
        EXPECT_FALSE(failed.load());
        EXPECT_LE(tiny_cache->usageBytes(), tiny_cache->capacityBytes());
    }
}

TEST(CorruptionMatrixTest, DetectsEveryCorruptedSectionAndPreventsIndexCycles) {
    FileSystemPtr fs = createInMemoryFileSystem();
    ExternalSchema ext;
    ext.row_key_columns = {ColumnSchema{"K", DataType::kUInt32, true}};

    const std::string base_uri = "mem://corrupt/good.key";
    WriterOptions wopts;
    wopts.fs = fs;
    wopts.config.max_embedded_value_size_in_byte = 4; // Force external value file
    wopts.config.max_data_block_row_count = 3;
    wopts.config.max_index_block_row_count = 2;
    wopts.config.bloom_filter_keys = {{0}};
    auto w = SSTableV2Writer::create(base_uri, ext, wopts).value();
    std::vector<UserRow> rows;
    for (uint32_t i = 0; i < 12; ++i) {
        UserRow r;
        r.all_key = {Value::fromUInt32(i), Value::fromVersion(Version{10, 0}), Value::fromUInt8(0)};
        r.value = Value::fromString("external_val_" + std::to_string(i));
        ASSERT_FALSE(w->add(r).hasError());
        rows.push_back(std::move(r));
    }
    ASSERT_FALSE(w->finish().hasError());

    // Snapshot raw key file bytes and locator.
    auto good_reader = SSTableV2Reader::open(base_uri, {}, fs).value();
    const Locator loc = good_reader->locator();
    auto raw_file = fs->openRandomAccess(base_uri).value();
    const std::string good_bytes = raw_file->readExact(0, raw_file->size()).value();

    auto writeMutated = [&](const std::string& name, std::string mutated) {
        const std::string uri = "mem://corrupt/" + name;
        auto wf = fs->createWritable(uri).value();
        EXPECT_FALSE(wf->append(mutated).hasError());
        EXPECT_FALSE(wf->close().hasError());
        return uri;
    };

    // Flip 1 byte in each critical section and assert open() rejects it.
    auto expectOpenFails = [&](const std::string& label, uint64_t flip_offset) {
        std::string m = good_bytes;
        m[static_cast<size_t>(flip_offset)] ^= 0x5A;
        const std::string uri = writeMutated(label + ".key", std::move(m));
        auto res = SSTableV2Reader::open(uri, {}, fs);
        EXPECT_TRUE(res.hasError()) << "expected open() failure when corrupting " << label;
    };

    expectOpenFails("tail_magic", good_bytes.size() - 1);
    expectOpenFails("tail_crc", good_bytes.size() - kTailSize);
    expectOpenFails("locator", good_reader->tail().locator_offset + 12);
    expectOpenFails("compat", loc.compatibility.offset + 12);
    expectOpenFails("schema", loc.schema.offset + 12);
    expectOpenFails("config", loc.configuration.offset + 12);
    expectOpenFails("stats", loc.statistics.offset + 12);
    expectOpenFails("user_data", loc.user_defined_data.offset + 4);
    expectOpenFails("bloom0", loc.bloom_filters[0].offset + 12);
    expectOpenFails("root_index", loc.root_index.offset + 10);

    // Flip a byte inside the first DataBlock: open succeeds (lazy read), verify/get catch CRC
    // error.
    {
        std::string m = good_bytes;
        m[kBlockHeaderSize + 2] ^= 0xFF;
        const std::string uri = writeMutated("bad_data_block.key", std::move(m));
        auto r = SSTableV2Reader::open(uri, {}, fs);
        ASSERT_FALSE(r.hasError());
        EXPECT_TRUE(r.value()->get(rows[0].all_key).hasError());
        EXPECT_TRUE(r.value()->verify().hasError());
    }

    // Craft a self-referencing RootIndex (child.offset == root.offset) with valid CRC to verify
    // locateLeafBlock immediately catches the post-order cycle violation without infinite loop!
    {
        const InternalSchema ischema = InternalSchema::fromExternal(ext).value();
        BlockBuilder rb(&ischema, BlockKind::kRootIndex, BlockBuildOptions{});
        BlockInputRow self_loop;
        self_loop.internal.all_key = rows.back().all_key;
        self_loop.internal.flag = RowFlag::encode(DataType::kIndexBlock, false);
        self_loop.internal.filename = std::string(kCurrentKeyFilename);
        self_loop.internal.offset = 0; // Points to itself (offset 0 == root offset 0)!
        self_loop.internal.length = 0; // Will be patched below
        self_loop.internal.checksum = 1;
        rb.addRow(self_loop);
        std::string fake_root = rb.finish().value();

        // Re-encode with exact self length.
        rb.reset();
        self_loop.internal.length = fake_root.size();
        rb.addRow(self_loop);
        fake_root = rb.finish().value();

        // Build minimal file containing the cyclic root + valid metadata + locator + tail.
        const std::string cyc_uri = "mem://corrupt/cyclic.key";
        auto wf = fs->createWritable(cyc_uri).value();
        auto writePart = [&](std::string_view d) -> RegionHandle {
            const uint64_t off = wf->offset();
            EXPECT_FALSE(wf->append(d).hasError());
            return RegionHandle{off, d.size()};
        };
        Locator cyc_loc;
        cyc_loc.root_index = writePart(fake_root);
        cyc_loc.configuration = writePart(Configuration{}.encode());
        cyc_loc.schema = writePart(encodeSchemaSection(ischema));
        cyc_loc.statistics = writePart(Statistics{}.encode());
        cyc_loc.compatibility = writePart(Compatibility::captureCurrentPlatform().encode());
        cyc_loc.user_defined_data = writePart(encodeUserDefinedSection({}));
        RegionHandle lh = writePart(cyc_loc.encode());
        Tail t;
        t.locator_offset = lh.offset;
        t.locator_length = lh.length;
        writePart(t.encode());
        ASSERT_FALSE(wf->close().hasError());

        auto r = SSTableV2Reader::open(cyc_uri, {}, fs);
        ASSERT_FALSE(r.hasError()) << r.error().describe();
        auto got = r.value()->get(rows[0].all_key);
        EXPECT_TRUE(got.hasError());
        EXPECT_EQ(got.error().code(), StatusCode::kDataCorruption);
    }
}

TEST(BloomFilterQualityTest, ZeroFalseNegativesAndBoundedFalsePositiveRate) {
    constexpr size_t kNumKeys = 2000;
    BloomFilter bf = BloomFilter::create(kNumKeys, 0.01);
    for (uint64_t i = 0; i < kNumKeys; ++i) {
        bf.add({Value::fromUInt64(i), Value::fromString("key_" + std::to_string(i))});
    }

    // Encode/decode round-trip.
    auto dec = BloomFilter::decode(bf.encode());
    ASSERT_FALSE(dec.hasError());
    const BloomFilter& loaded = dec.value();

    // Strictly zero false negatives.
    for (uint64_t i = 0; i < kNumKeys; ++i) {
        EXPECT_TRUE(loaded.mayContain(
            {Value::fromUInt64(i), Value::fromString("key_" + std::to_string(i))}));
    }

    // False positive rate over 2000 unseen keys should be well below 3% (target 1%).
    size_t false_positives = 0;
    for (uint64_t i = kNumKeys; i < kNumKeys * 2; ++i) {
        if (loaded.mayContain(
                {Value::fromUInt64(i), Value::fromString("key_" + std::to_string(i))})) {
            ++false_positives;
        }
    }
    const double fp_rate = static_cast<double>(false_positives) / static_cast<double>(kNumKeys);
    EXPECT_LT(fp_rate, 0.03) << "observed fp_rate=" << fp_rate;
}

TEST(PerformanceSanityTest, ThroughputCompressionAndHotLookupLatency) {
    constexpr size_t kRows = 20000;
    FileSystemPtr fs = createInMemoryFileSystem();
    ExternalSchema ext;
    ext.row_key_columns = {
        ColumnSchema{"Bucket", DataType::kUInt32, true},
        ColumnSchema{"Url", DataType::kString, true},
    };
    ext.checksum_key = {0, 1};

    std::vector<UserRow> rows;
    rows.reserve(kRows);
    for (uint32_t i = 0; i < kRows; ++i) {
        char url[96];
        std::snprintf(url,
                      sizeof(url),
                      "https://cloud.example.com/service/bucket_%02u/item_%06u",
                      i / 1000,
                      i);
        UserRow r;
        r.all_key = {Value::fromUInt32(i / 1000),
                     Value::fromString(url),
                     Value::fromVersion(Version{1000000ULL - i, 0}),
                     Value::fromUInt8(0)};
        r.value = Value::fromInt64(static_cast<int64_t>(i) * 10);
        rows.push_back(std::move(r));
    }

    // 1. Write without pattern/prefix compression as baseline.
    const std::string raw_uri = "mem://perf/raw.key";
    {
        WriterOptions wopts;
        wopts.fs = fs;
        wopts.data_block_options.enable_pattern_storage = false;
        wopts.data_block_options.max_prefix_compress_rounds = 0;
        auto w = SSTableV2Writer::create(raw_uri, ext, wopts).value();
        for (const auto& r : rows) {
            ASSERT_FALSE(w->add(r).hasError());
        }
        ASSERT_FALSE(w->finish().hasError());
    }
    const uint64_t raw_size = fs->fileSize(raw_uri).value();

    // 2. Write with pattern storage + multi-round prefix compression + BloomFilter.
    const std::string opt_uri = "mem://perf/opt.key";
    auto t0 = std::chrono::steady_clock::now();
    {
        WriterOptions wopts;
        wopts.fs = fs;
        wopts.config.bloom_filter_keys = {{0, 1}};
        wopts.data_block_options.enable_pattern_storage = true;
        wopts.data_block_options.max_prefix_compress_rounds = 6;
        auto w = SSTableV2Writer::create(opt_uri, ext, wopts).value();
        for (const auto& r : rows) {
            ASSERT_FALSE(w->add(r).hasError());
        }
        ASSERT_FALSE(w->finish().hasError());
    }
    auto t1 = std::chrono::steady_clock::now();
    const uint64_t opt_size = fs->fileSize(opt_uri).value();

    // Pattern storage + prefix compression must achieve significant size reduction without block
    // compression.
    EXPECT_LT(opt_size, raw_size / 2);

    auto cache = createBlockCache(16 * 1024 * 1024);
    ReaderOptions ropts;
    ropts.fs = fs;
    ropts.block_cache = cache;
    auto reader = SSTableV2Reader::open(opt_uri, ropts).value();

    // Warm cache + measure hot point lookup latency.
    for (size_t i = 0; i < kRows; i += 4) {
        ASSERT_TRUE(reader->get(rows[i].all_key).value().has_value());
    }
    auto t2 = std::chrono::steady_clock::now();
    constexpr size_t kLookups = 5000;
    for (size_t i = 0; i < kLookups; ++i) {
        const size_t idx = (i * 4) % kRows;
        auto got = reader->get(rows[idx].all_key);
        ASSERT_FALSE(got.hasError());
        ASSERT_TRUE(got.value().has_value());
    }
    auto t3 = std::chrono::steady_clock::now();

    // Full scan throughput.
    size_t scanned = 0;
    auto t4 = std::chrono::steady_clock::now();
    ASSERT_FALSE(reader
                     ->fullScan([&](const UserRow&) {
                         ++scanned;
                         return true;
                     })
                     .hasError());
    auto t5 = std::chrono::steady_clock::now();
    EXPECT_EQ(scanned, kRows);

    // Column scan throughput (single numeric column).
    auto t6 = std::chrono::steady_clock::now();
    auto col0 = reader->scanColumns({0});
    auto t7 = std::chrono::steady_clock::now();
    ASSERT_FALSE(col0.hasError());
    EXPECT_EQ(col0.value()[0].size(), kRows);

    const double write_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
    const double lookup_ns =
        std::chrono::duration<double, std::nano>(t3 - t2).count() / static_cast<double>(kLookups);
    const double fullscan_ms = std::chrono::duration<double, std::milli>(t5 - t4).count();
    const double colscan_ms = std::chrono::duration<double, std::milli>(t7 - t6).count();

    std::printf("[PERF] rows=%zu raw_size=%llu opt_size=%llu ratio=%.2fx | "
                "write=%.1fms hot_get=%.0fns/op full_scan=%.1fms col_scan=%.1fms cache_hits=%llu\n",
                kRows,
                static_cast<unsigned long long>(raw_size),
                static_cast<unsigned long long>(opt_size),
                static_cast<double>(raw_size) / static_cast<double>(opt_size),
                write_ms,
                lookup_ns,
                fullscan_ms,
                colscan_ms,
                static_cast<unsigned long long>(cache->hits()));
}

TEST(MmapAndEpochRcuTest, ZeroCopyMmapAndConcurrentCacheEviction) {
    namespace fs_std = std::filesystem;
    const std::string dir =
        "/tmp/sstv2_mmap_ut_" +
        std::to_string(std::chrono::steady_clock::now().time_since_epoch().count());
    fs_std::create_directories(dir);

    auto cleanup = [&]() {
        std::error_code ec;
        fs_std::remove_all(dir, ec);
    };

    FileSystemPtr mmap_fs = createMmapLocalFileSystem();
    ExternalSchema ext;
    ext.row_key_columns = {
        ColumnSchema{"Tenant", DataType::kUInt64, true},
        ColumnSchema{"DocId", DataType::kUInt64, true},
    };

    constexpr size_t kRows = 2000;
    std::vector<UserRow> rows;
    rows.reserve(kRows);
    uint64_t expected_sum = 0;
    for (size_t i = 0; i < kRows; ++i) {
        UserRow r;
        const uint64_t doc = 1000ULL + i * 3ULL;
        r.all_key = {Value::fromUInt64(i / 250),
                     Value::fromUInt64(doc),
                     Value::fromVersion(Version{1, i}),
                     Value::fromUInt8(0)};
        r.value = Value::fromString("mmap_payload_" + std::to_string(i));
        expected_sum += doc;
        rows.push_back(std::move(r));
    }

    for (CompressionType comp : {CompressionType::kNone, CompressionType::kSnappy}) {
        const std::string path = dir + "/table_" + std::to_string(static_cast<int>(comp)) + ".key";
        WriterOptions wopts;
        wopts.fs = mmap_fs;
        wopts.config.max_data_block_row_count = 64;
        wopts.config.max_index_block_row_count = 8;
        wopts.config.bloom_filter_keys = {{0, 1}};
        wopts.data_block_options.compression = comp;
        wopts.data_block_options.max_prefix_compress_rounds = 4;
        auto w = SSTableV2Writer::create(path, ext, wopts).value();
        for (const auto& r : rows) {
            ASSERT_FALSE(w->add(r).hasError());
        }
        ASSERT_FALSE(w->finish().hasError());

        // Exercise zero-copy mmap + tiny Epoch-RCU BlockCache (heavy evictions) under 8 threads.
        auto cache = createBlockCache(8192, /*num_shards=*/4);
        ReaderOptions ropts;
        ropts.fs = mmap_fs;
        ropts.block_cache = cache;
        auto reader = SSTableV2Reader::open(path, ropts).value();

        auto rep = reader->verify();
        ASSERT_FALSE(rep.hasError()) << rep.error().describe();
        EXPECT_EQ(rep.value().total_rows_verified, kRows);

        // Zero-copy mmap scanUInt64Column & aggregateUInt64Column.
        uint64_t scan_sum = 0;
        size_t scan_cnt = 0;
        ASSERT_FALSE(reader
                         ->scanUInt64Column(1,
                                            [&](std::span<const uint64_t> chunk) {
                                                for (uint64_t v : chunk) {
                                                    scan_sum += v;
                                                }
                                                scan_cnt += chunk.size();
                                                return true;
                                            })
                         .hasError());
        EXPECT_EQ(scan_cnt, kRows);
        EXPECT_EQ(scan_sum, expected_sum);

        auto agg = reader->aggregateUInt64Column(1).value();
        EXPECT_EQ(agg.count, kRows);
        EXPECT_EQ(static_cast<uint64_t>(agg.sum_u), expected_sum);
        EXPECT_EQ(agg.min_u, 1000ULL);
        EXPECT_EQ(agg.max_u, 1000ULL + (kRows - 1) * 3ULL);

        // Concurrent get / getValue / getPinnable across 8 threads with continuous RCU evictions.
        std::atomic<bool> failed{false};
        std::vector<std::thread> threads;
        for (int t = 0; t < 8; ++t) {
            threads.emplace_back([&, t]() {
                PinnableValue pv;
                for (size_t i = 0; i < 400; ++i) {
                    const size_t idx = (static_cast<size_t>(t) * 97U + i * 13U) % kRows;
                    const size_t mode = i % 3U;
                    if (mode == 0) {
                        auto g = reader->get(rows[idx].all_key);
                        if (g.hasError() || !g.value().has_value() || *g.value() != rows[idx]) {
                            failed.store(true);
                            return;
                        }
                    } else if (mode == 1) {
                        auto gv = reader->getValue(rows[idx].all_key);
                        if (gv.hasError() || !gv.value().has_value() ||
                            *gv.value() != rows[idx].value) {
                            failed.store(true);
                            return;
                        }
                    } else {
                        auto gp = reader->getPinnable(rows[idx].all_key, &pv);
                        if (gp.hasError() || !gp.value()) {
                            failed.store(true);
                            return;
                        }
                        auto tv = pv.toValue();
                        if (tv.hasError() || tv.value() != rows[idx].value) {
                            failed.store(true);
                            return;
                        }
                    }
                }
            });
        }
        for (auto& th : threads) {
            th.join();
        }
        EXPECT_FALSE(failed.load());
        EXPECT_LE(cache->usageBytes(), cache->capacityBytes());
    }

    cleanup();
}

} // namespace
} // namespace pl::sstv2
