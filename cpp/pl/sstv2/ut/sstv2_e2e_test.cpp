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

#include <atomic>
#include <cstdio>
#include <filesystem>
#include <gtest/gtest.h>
#include <thread>
#include <unistd.h>

#include "cpp/pl/sstv2/reader.h"
#include "cpp/pl/sstv2/writer.h"

namespace pl::sstv2 {
namespace {

class TempDir {
public:
    TempDir() {
        static int seq = 0;
        path_ = std::filesystem::temp_directory_path() /
                ("sstv2_ut_" + std::to_string(getpid()) + "_" + std::to_string(++seq));
        std::filesystem::create_directories(path_);
    }
    ~TempDir() {
        std::error_code ec;
        std::filesystem::remove_all(path_, ec);
    }
    [[nodiscard]] const std::filesystem::path& path() const { return path_; }

private:
    std::filesystem::path path_;
};

ExternalSchema makeMultiTypeSchema() {
    ExternalSchema ext;
    ext.row_key_columns = {
        ColumnSchema{"TenantId", DataType::kUInt32, true},
        ColumnSchema{"RowName", DataType::kString, true},
    };
    ext.checksum_key = {0, 1};
    ext.split_key = 1;
    return ext;
}

TEST(SSTableV2E2ETest, EmptyAndSingleBlockFiles) {
    TempDir dir;
    const ExternalSchema schema = makeMultiTypeSchema();

    // 1. Empty key file (Footnote 6 exception 1: 0-row RootIndex).
    {
        const std::string key_path = (dir.path() / "empty.key").string();
        auto w = SSTableV2Writer::create(key_path, schema);
        ASSERT_FALSE(w.hasError()) << w.error().describe();
        auto st = w.value()->finish();
        ASSERT_FALSE(st.hasError()) << st.error().describe();
        EXPECT_EQ(st.value().row_count, 0U);
        EXPECT_EQ(st.value().data_block_count, 0U);
        EXPECT_EQ(st.value().index_block_count, 1U);
        EXPECT_EQ(st.value().index_tree_height, 1U);

        auto r = SSTableV2Reader::open(key_path);
        ASSERT_FALSE(r.hasError()) << r.error().describe();
        auto vr = r.value()->verify();
        ASSERT_FALSE(vr.hasError()) << vr.error().describe();
        EXPECT_EQ(vr.value().total_rows_verified, 0U);
        EXPECT_TRUE(r.value()->fullScanAll().value().empty());
    }

    // 2. Single DataBlock file (Footnote 6 exception 2: 1-row RootIndex).
    {
        const std::string key_path = (dir.path() / "single.key").string();
        auto w = SSTableV2Writer::create(key_path, schema);
        ASSERT_FALSE(w.hasError());
        UserRow row;
        row.all_key = {Value::fromUInt32(7),
                       Value::fromString("only_key"),
                       Value::fromVersion(Version{42, 1}),
                       Value::fromUInt8(0)};
        row.value = Value::fromString("only_value");
        ASSERT_FALSE(w.value()->add(row).hasError());
        auto st = w.value()->finish();
        ASSERT_FALSE(st.hasError());
        EXPECT_EQ(st.value().data_block_count, 1U);
        EXPECT_EQ(st.value().index_block_count, 1U);
        EXPECT_EQ(st.value().index_tree_height, 1U);

        auto r = SSTableV2Reader::open(key_path);
        ASSERT_FALSE(r.hasError());
        EXPECT_FALSE(r.value()->verify().hasError());
        auto got = r.value()->get(row.all_key);
        ASSERT_FALSE(got.hasError());
        ASSERT_TRUE(got.value().has_value());
        EXPECT_EQ(*got.value(), row);
    }
}

TEST(SSTableV2E2ETest, FullFeatureMultiLevelTreeScannersAndKvSeparation) {
    TempDir dir;
    const ExternalSchema schema = makeMultiTypeSchema();
    const std::string key_path = (dir.path() / "full.key").string();

    WriterOptions opts;
    opts.config.max_embedded_value_size_in_byte = 32; // Small inline, large to ValueFile
    opts.config.max_data_block_row_count = 7;         // Force many DataBlocks
    opts.config.max_index_block_row_count = 3;        // Force multi-level (height >= 3) index tree
    opts.config.row_count_keys = {0, 1}; // Distinct TenantId, distinct (TenantId, RowName)
    opts.config.min_max_keys = {{1}, {0, 2}};
    opts.config.bloom_filter_keys = {{0, 1}, {1}};
    opts.config.row_size_keys = {{0}};
    opts.data_block_options.enable_pattern_storage = true;
    opts.data_block_options.enable_rk_bitmap = true;
    opts.data_block_options.max_prefix_compress_rounds = 6;
    opts.data_block_options.compression =
        CompressionType::kNone; // Test zero-copy column scan prefetch
    opts.index_block_options.enable_pattern_storage = true;
    opts.auto_value_file_max_size = 512; // Force multiple rotated Value files
    opts.user_defined_data["env"] = Variant::fromString("test_v1");

    auto writer_res = SSTableV2Writer::create(key_path, schema, opts);
    ASSERT_FALSE(writer_res.hasError()) << writer_res.error().describe();
    auto& writer = *writer_res.value();

    // Generate 120 rows: 10 tenants * 4 row names * 3 versions (descending: 300, 200, 100).
    std::vector<UserRow> all_rows;
    for (uint32_t tenant = 1; tenant <= 10; ++tenant) {
        for (int rn = 0; rn < 4; ++rn) {
            const std::string row_name =
                "prefix/group_" + std::to_string(tenant % 3) + "/item_" + std::to_string(rn);
            for (uint64_t ver : {300ULL, 200ULL, 100ULL}) {
                UserRow row;
                row.all_key = {Value::fromUInt32(tenant),
                               Value::fromString(row_name),
                               Value::fromVersion(Version{ver, tenant}),
                               Value::fromUInt8(0)};
                const size_t idx = all_rows.size();
                switch (idx % 9) {
                    case 0:
                        row.value = Value::none();
                        break;
                    case 1:
                        row.value = Value::fromBool((idx % 2) == 0);
                        break;
                    case 2:
                        row.value = Value::fromInt64(-static_cast<int64_t>(idx) * 1000);
                        break;
                    case 3:
                        row.value = Value::fromDouble(static_cast<double>(idx) * 0.5);
                        break;
                    case 4:
                        row.value =
                            Value::fromString("small_" + std::to_string(idx)); // Embedded @1
                        break;
                    case 5:
                        // Large value (> 32 bytes) -> spills to ValueFile.
                        row.value = Value::fromString("large_payload_in_value_file_" +
                                                      std::string(40, 'A' + (idx % 26)) + "_" +
                                                      std::to_string(idx));
                        break;
                    case 6:
                        row.value = Value::fromTime(Time{1700000000LL + static_cast<int64_t>(idx),
                                                         static_cast<uint32_t>(idx * 10)});
                        break;
                    case 7: {
                        Array arr = {Variant::fromUInt32(tenant), Variant::fromString(row_name)};
                        row.value = Value::fromArray(std::move(arr));
                        break;
                    }
                    case 8: {
                        Map mp;
                        mp.emplace(Variant::fromString("k"), Variant::fromUInt64(ver));
                        mp.emplace(Variant::fromString("blob"),
                                   Variant::fromString(std::string(50, 'x')));
                        row.value = Value::fromMap(std::move(mp));
                        break;
                    }
                }
                ASSERT_FALSE(writer.add(row).hasError());
                all_rows.push_back(std::move(row));
            }
        }
    }

    // Adding an out-of-order key must fail.
    EXPECT_TRUE(writer.add(all_rows.back()).hasError());

    auto st_res = writer.finish();
    ASSERT_FALSE(st_res.hasError()) << st_res.error().describe();
    const Statistics& st = st_res.value();

    EXPECT_EQ(st.row_count, 120U);
    ASSERT_EQ(st.row_count_by_key.size(), 2U);
    EXPECT_EQ(st.row_count_by_key[0], 10U); // 10 distinct tenants
    EXPECT_EQ(st.row_count_by_key[1], 40U); // 40 distinct (tenant, row_name)
    EXPECT_GE(st.index_tree_height, 3U);    // Multi-level index tree
    EXPECT_GT(st.value_files.size(), 1U);   // Multiple rotated Value files
    EXPECT_EQ(st.value_files.size(), st.per_value_file_data_size.size());
    EXPECT_EQ(st.version_min, (Version{100, 1}));
    EXPECT_EQ(st.version_max, (Version{300, 10}));

    // Open reader and run full single-pass verification.
    auto reader_res = SSTableV2Reader::open(key_path);
    ASSERT_FALSE(reader_res.hasError()) << reader_res.error().describe();
    const auto& reader = *reader_res.value();

    auto vrep = reader.verify();
    ASSERT_FALSE(vrep.hasError()) << vrep.error().describe();
    EXPECT_EQ(vrep.value().total_rows_verified, 120U);
    EXPECT_EQ(vrep.value().bloom_filters_verified, 2U);

    // 1. Random exact lookup for every row + miss lookup.
    for (const auto& expected : all_rows) {
        auto got = reader.get(expected.all_key);
        ASSERT_FALSE(got.hasError()) << got.error().describe();
        ASSERT_TRUE(got.value().has_value());
        EXPECT_EQ(*got.value(), expected);
    }
    std::vector<Value> missing_key = {Value::fromUInt32(999),
                                      Value::fromString("no_such_row"),
                                      Value::fromVersion(Version{1, 0}),
                                      Value::fromUInt8(0)};
    auto miss = reader.get(missing_key);
    ASSERT_FALSE(miss.hasError());
    EXPECT_FALSE(miss.value().has_value());

    // 2. RowKey multi-version lookup (expects 3 versions descending: 300, 200, 100).
    auto rk_rows =
        reader.getByRowKey({Value::fromUInt32(5), Value::fromString("prefix/group_2/item_2")});
    ASSERT_FALSE(rk_rows.hasError());
    ASSERT_EQ(rk_rows.value().size(), 3U);
    EXPECT_EQ(rk_rows.value()[0].all_key[2].asVariant().asVersion().major, 300U);
    EXPECT_EQ(rk_rows.value()[1].all_key[2].asVariant().asVersion().major, 200U);
    EXPECT_EQ(rk_rows.value()[2].all_key[2].asVariant().asVersion().major, 100U);

    // 3. Full sequential scan matches exact insertion order.
    auto scanned = reader.fullScanAll();
    ASSERT_FALSE(scanned.hasError());
    EXPECT_EQ(scanned.value(), all_rows);

    // 4. Range scan (index-bounded + sequential streaming).
    auto range = reader.scanRange(all_rows[10].all_key, all_rows[55].all_key);
    ASSERT_FALSE(range.hasError());
    ASSERT_EQ(range.value().size(), 46U);
    for (size_t i = 0; i < 46; ++i) {
        EXPECT_EQ(range.value()[i], all_rows[10 + i]);
    }

    // 5. Column scan (reads only TenantId=0, RowName=1, Version=2 with 52B prefetch).
    auto cols = reader.scanColumns({0, 1, 2});
    ASSERT_FALSE(cols.hasError()) << cols.error().describe();
    ASSERT_EQ(cols.value().size(), 3U);
    ASSERT_EQ(cols.value()[0].size(), 120U);
    for (size_t i = 0; i < 120; ++i) {
        EXPECT_EQ(cols.value()[0][i], all_rows[i].all_key[0]);
        EXPECT_EQ(cols.value()[1][i], all_rows[i].all_key[1]);
        EXPECT_EQ(cols.value()[2][i], all_rows[i].all_key[2]);
    }
}

TEST(SSTableV2E2ETest, ManyToManySharedValueFileAndCompressedColumnScan) {
    TempDir dir;
    const ExternalSchema schema = makeMultiTypeSchema();
    // Two Key files share a single ValueFileWriter (Figure 9).
    ValueFileWriter shared_val(dir.path().string(), "shared.val", 0);

    WriterOptions opts;
    opts.config.max_embedded_value_size_in_byte =
        0; // Force every non-Bool/None value into shared ValueFile
    opts.config.max_data_block_row_count = 5;
    opts.data_block_options.compression = CompressionType::kZstd;
    opts.index_block_options.compression = CompressionType::kSnappy;
    opts.external_value_writer = &shared_val;

    const std::string key1_path = (dir.path() / "k1.key").string();
    const std::string key2_path = (dir.path() / "k2.key").string();

    auto w1 = SSTableV2Writer::create(key1_path, schema, opts).value();
    auto w2 = SSTableV2Writer::create(key2_path, schema, opts).value();

    std::vector<UserRow> rows1;
    std::vector<UserRow> rows2;
    for (uint32_t i = 0; i < 20; ++i) {
        UserRow r1;
        r1.all_key = {Value::fromUInt32(i),
                      Value::fromString("k1_" + std::to_string(i)),
                      Value::fromVersion(Version{10, 0}),
                      Value::fromUInt8(0)};
        r1.value = Value::fromString("val_from_k1_" + std::to_string(i));
        ASSERT_FALSE(w1->add(r1).hasError());
        rows1.push_back(std::move(r1));

        UserRow r2;
        r2.all_key = {Value::fromUInt32(100 + i),
                      Value::fromString("k2_" + std::to_string(i)),
                      Value::fromVersion(Version{20, 0}),
                      Value::fromUInt8(0)};
        r2.value = Value::fromString("val_from_k2_" + std::to_string(i));
        ASSERT_FALSE(w2->add(r2).hasError());
        rows2.push_back(std::move(r2));
    }

    ASSERT_FALSE(w1->finish().hasError());
    ASSERT_FALSE(w2->finish().hasError());
    ASSERT_FALSE(shared_val.finish().hasError());

    auto rd1 = SSTableV2Reader::open(key1_path, dir.path().string()).value();
    auto rd2 = SSTableV2Reader::open(key2_path, dir.path().string()).value();

    EXPECT_FALSE(rd1->verify().hasError());
    EXPECT_FALSE(rd2->verify().hasError());
    EXPECT_EQ(rd1->fullScanAll().value(), rows1);
    EXPECT_EQ(rd2->fullScanAll().value(), rows2);

    // Column scan on Zstd-compressed blocks.
    auto cols1 = rd1->scanColumns({0, 1}).value();
    ASSERT_EQ(cols1[0].size(), 20U);
    for (size_t i = 0; i < 20; ++i) {
        EXPECT_EQ(cols1[0][i], rows1[i].all_key[0]);
        EXPECT_EQ(cols1[1][i], rows1[i].all_key[1]);
    }
}

TEST(SSTableV2E2ETest, AppendOnlyMetadataUpdateAndCorruptionDetection) {
    TempDir dir;
    const ExternalSchema schema = makeMultiTypeSchema();
    const std::string key_path = (dir.path() / "append.key").string();

    WriterOptions opts;
    opts.enable_row_checksum = true;
    opts.user_defined_data["stage"] = Variant::fromString("initial");
    opts.config.max_embedded_value_size_in_byte = 4; // Force ValueFile
    auto w = SSTableV2Writer::create(key_path, schema, opts).value();

    UserRow r;
    r.all_key = {Value::fromUInt32(1),
                 Value::fromString("alpha"),
                 Value::fromVersion(Version{1, 0}),
                 Value::fromUInt8(0)};
    r.value = Value::fromString("long_value_in_external_file");
    ASSERT_FALSE(w->add(r).hasError());
    ASSERT_FALSE(w->finish().hasError());

    // Append updated UserDefinedData (Chapter 3 Figure 22).
    UserDefinedData updated;
    updated["stage"] = Variant::fromString("appended_v2");
    updated["revision"] = Variant::fromUInt64(2);
    ASSERT_FALSE(SSTableV2Reader::appendMetadataUpdate(key_path, updated).hasError());

    {
        auto rd = SSTableV2Reader::open(key_path);
        ASSERT_FALSE(rd.hasError()) << rd.error().describe();
        EXPECT_EQ(rd.value()->userDefinedData().at("stage").asBytes(), "appended_v2");
        EXPECT_EQ(rd.value()->userDefinedData().at("revision").asUInt64(), 2U);
        EXPECT_FALSE(rd.value()->verify().hasError());
        EXPECT_EQ(rd.value()->get(r.all_key).value().value(), r);
    }

    // Corrupt external value file and verify row checksum catches it!
    const auto val_path = dir.path() / "append.val";
    {
        std::FILE* fp = std::fopen(val_path.c_str(), "r+b");
        ASSERT_NE(fp, nullptr);
        char b = 0;
        ASSERT_EQ(std::fread(&b, 1, 1, fp), 1U);
        b ^= 0x55;
        ASSERT_EQ(std::fseek(fp, 0, SEEK_SET), 0);
        ASSERT_EQ(std::fwrite(&b, 1, 1, fp), 1U);
        std::fclose(fp);
    }
    ReaderOptions ropts;
    ropts.verify_row_checksums = true;
    auto rd_after = SSTableV2Reader::open(key_path, ropts);
    ASSERT_FALSE(rd_after.hasError());
    auto corrupted_get = rd_after.value()->get(r.all_key);
    EXPECT_TRUE(corrupted_get.hasError());
    EXPECT_EQ(corrupted_get.error().code(), StatusCode::kDataCorruption);
}

TEST(SSTableV2E2ETest, ConcurrentRandomReadsAndScans) {
    TempDir dir;
    const ExternalSchema schema = makeMultiTypeSchema();
    const std::string key_path = (dir.path() / "concurrent.key").string();

    WriterOptions opts;
    opts.config.max_embedded_value_size_in_byte = 16;
    opts.config.max_data_block_row_count = 6;
    opts.config.max_index_block_row_count = 3;
    opts.config.bloom_filter_keys = {{0, 1}};
    opts.auto_value_file_max_size =
        256; // Multiple Value files to stress concurrent ValueFileReader
    opts.data_block_options.max_prefix_compress_rounds = 4;

    auto w = SSTableV2Writer::create(key_path, schema, opts).value();
    std::vector<UserRow> rows;
    for (uint32_t i = 0; i < 80; ++i) {
        UserRow r;
        r.all_key = {Value::fromUInt32(i / 2),
                     Value::fromString("conc/key/" + std::to_string(i)),
                     Value::fromVersion(Version{1000 - i, 0}),
                     Value::fromUInt8(0)};
        r.value =
            (i % 2 == 0)
                ? Value::fromString("short_" + std::to_string(i))
                : Value::fromString("external_payload_" + std::string(30, 'Z') + std::to_string(i));
        ASSERT_FALSE(w->add(r).hasError());
        rows.push_back(std::move(r));
    }
    ASSERT_FALSE(w->finish().hasError());

    auto reader = SSTableV2Reader::open(key_path).value();
    ASSERT_FALSE(reader->verify().hasError());

    std::atomic<bool> failed{false};
    std::vector<std::thread> threads;
    for (int t = 0; t < 8; ++t) {
        threads.emplace_back([&, t]() {
            for (int iter = 0; iter < 40; ++iter) {
                const size_t idx = static_cast<size_t>((t * 17 + iter * 13) % rows.size());
                auto got = reader->get(rows[idx].all_key);
                if (got.hasError() || !got.value().has_value() || *got.value() != rows[idx]) {
                    failed.store(true);
                    return;
                }
                if (iter % 10 == 0) {
                    auto range = reader->scanRange(rows[5].all_key, rows[25].all_key);
                    if (range.hasError() || range.value().size() != 21U) {
                        failed.store(true);
                        return;
                    }
                    auto cols = reader->scanColumns({0, 1});
                    if (cols.hasError() || cols.value()[0].size() != rows.size()) {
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
}

TEST(SSTableV2E2ETest, TightHardLimitsAndTypeSafeMetadataDecode) {
    TempDir dir;
    const ExternalSchema schema = makeMultiTypeSchema();
    const std::string key_path = (dir.path() / "tight.key").string();

    WriterOptions opts;
    opts.config.max_embedded_value_size_in_byte = 512;
    opts.config.max_data_block_size_soft_limit = 220;
    opts.config.max_data_block_size_hard_limit = 350;
    opts.config.max_data_block_row_count = 16;
    opts.config.max_index_block_size_soft_limit = 220;
    opts.config.max_index_block_size_hard_limit = 350;
    opts.config.max_index_block_row_count = 4;

    auto w = SSTableV2Writer::create(key_path, schema, opts).value();
    std::vector<UserRow> rows;
    for (uint32_t i = 0; i < 45; ++i) {
        UserRow r;
        r.all_key = {Value::fromUInt32(i),
                     Value::fromString("row_" + std::to_string(i)),
                     Value::fromVersion(Version{i + 1, 0}),
                     Value::fromUInt8(0)};
        // Row 10 intentionally exceeds HardLimit on its own to test the 1-row HardLimit exception.
        r.value = (i == 10) ? Value::fromString(std::string(420, 'X'))
                            : Value::fromString("val_" + std::to_string(i));
        ASSERT_FALSE(w->add(r).hasError());
        rows.push_back(std::move(r));
    }
    auto st = w->finish();
    ASSERT_FALSE(st.hasError()) << st.error().describe();

    auto reader = SSTableV2Reader::open(key_path).value();
    auto vr = reader->verify();
    ASSERT_FALSE(vr.hasError()) << vr.error().describe();
    EXPECT_EQ(vr.value().total_rows_verified, rows.size());
    EXPECT_EQ(reader->fullScanAll().value(), rows);

    // Type-safe Statistics::decode: malformed field type must return kDataCorruption, not throw.
    std::map<std::string, Variant> bad_stats;
    bad_stats["RowCount"] = Variant::fromUInt64(1);
    bad_stats["DataBlockCount"] = Variant::fromString("not_a_uint64");
    auto bad_res = Statistics::decode(encodeMapSection(kStatisticsMagic, bad_stats));
    EXPECT_TRUE(bad_res.hasError());
    EXPECT_EQ(bad_res.error().code(), StatusCode::kDataCorruption);
}

TEST(FileSystemTest, UriPathUtilitiesAndInMemoryDfsEndToEnd) {
    FileSystemPtr mem_fs = createInMemoryFileSystem();
    EXPECT_EQ(mem_fs->name(), "memory");
    EXPECT_EQ(defaultLocalFileSystem()->name(), "local");

    // Verify URI-aware path helpers for both DFS URIs and local POSIX paths.
    EXPECT_TRUE(mem_fs->isAbsolutePath("hdfs://cluster:8020/db/table/shard0.key"));
    EXPECT_TRUE(mem_fs->isAbsolutePath("/tmp/shard0.key"));
    EXPECT_FALSE(mem_fs->isAbsolutePath("shard0.val.0"));
    EXPECT_EQ(mem_fs->parentPath("hdfs://cluster:8020/db/table/shard0.key"),
              "hdfs://cluster:8020/db/table");
    EXPECT_EQ(mem_fs->fileName("hdfs://cluster:8020/db/table/shard0.key"), "shard0.key");
    EXPECT_EQ(mem_fs->fileStem("hdfs://cluster:8020/db/table/shard0.key"), "shard0");
    EXPECT_EQ(mem_fs->joinPath("hdfs://cluster:8020/db/table", "shard0.val.0"),
              "hdfs://cluster:8020/db/table/shard0.val.0");

    // Full SSTableV2 lifecycle running entirely over InMemoryFileSystem with DFS-style URIs
    // (zero local disk I/O).
    const ExternalSchema schema = makeMultiTypeSchema();
    const std::string dfs_key_uri = "hdfs://cluster:8020/ns/table/part_0001.key";

    WriterOptions opts;
    opts.fs = mem_fs;
    opts.sync_on_close = true;
    opts.config.max_embedded_value_size_in_byte = 16;
    opts.config.max_data_block_row_count = 5;
    opts.config.max_index_block_row_count = 3;
    opts.config.bloom_filter_keys = {{0, 1}};
    opts.auto_value_file_max_size = 128; // Rotate multiple Value files under the DFS URI prefix
    opts.data_block_options.max_prefix_compress_rounds = 4;
    opts.user_defined_data["backend"] = Variant::fromString("dfs_sim");

    auto writer = SSTableV2Writer::create(dfs_key_uri, schema, opts).value();
    std::vector<UserRow> rows;
    for (uint32_t i = 0; i < 30; ++i) {
        char name_buf[32];
        std::snprintf(name_buf, sizeof(name_buf), "dfs/path/row_%02u", i);
        UserRow r;
        r.all_key = {Value::fromUInt32(i / 3),
                     Value::fromString(name_buf),
                     Value::fromVersion(Version{500 - i, 0}),
                     Value::fromUInt8(0)};
        r.value = (i % 3 == 0) ? Value::fromString("inline_" + std::to_string(i))
                               : Value::fromString("dfs_spilled_value_" + std::string(32, 'D') +
                                                   std::to_string(i));
        ASSERT_FALSE(writer->add(r).hasError());
        rows.push_back(std::move(r));
    }
    auto st = writer->finish();
    ASSERT_FALSE(st.hasError()) << st.error().describe();
    EXPECT_GT(st.value().value_files.size(), 1U);
    EXPECT_TRUE(mem_fs->exists(dfs_key_uri).value());

    // Append-only metadata update on DFS URI.
    UserDefinedData updated;
    updated["backend"] = Variant::fromString("dfs_sim_v2");
    ASSERT_FALSE(
        SSTableV2Reader::appendMetadataUpdate(dfs_key_uri, updated, std::nullopt, mem_fs, true)
            .hasError());

    auto reader = SSTableV2Reader::open(dfs_key_uri, {}, mem_fs).value();
    EXPECT_EQ(reader->userDefinedData().at("backend").asBytes(), "dfs_sim_v2");
    auto vr = reader->verify();
    ASSERT_FALSE(vr.hasError()) << vr.error().describe();
    EXPECT_EQ(vr.value().total_rows_verified, rows.size());
    EXPECT_EQ(reader->fullScanAll().value(), rows);

    for (const auto& expected : rows) {
        auto got = reader->get(expected.all_key);
        ASSERT_FALSE(got.hasError());
        ASSERT_TRUE(got.value().has_value());
        EXPECT_EQ(*got.value(), expected);
    }

    auto cols = reader->scanColumns({0, 1});
    ASSERT_FALSE(cols.hasError());
    ASSERT_EQ(cols.value()[0].size(), rows.size());
    for (size_t i = 0; i < rows.size(); ++i) {
        EXPECT_EQ(cols.value()[0][i], rows[i].all_key[0]);
        EXPECT_EQ(cols.value()[1][i], rows[i].all_key[1]);
    }
}

} // namespace
} // namespace pl::sstv2
