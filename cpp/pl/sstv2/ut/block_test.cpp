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

#include "cpp/pl/sstv2/block.h"

namespace pl::sstv2 {
namespace {

InternalSchema makeTestSchema() {
    ExternalSchema ext;
    ext.row_key_columns = {
        ColumnSchema{"Key1", DataType::kUInt32, true},
        ColumnSchema{"Key2", DataType::kString, true},
    };
    ext.checksum_key = {0, 1};
    return InternalSchema::fromExternal(ext).value();
}

TEST(BlockTest, DataBlockPrefixCompressionPatternAndBitmap) {
    InternalSchema schema = makeTestSchema();

    for (CompressionType comp :
         {CompressionType::kNone, CompressionType::kSnappy, CompressionType::kZstd}) {
        BlockBuildOptions opts;
        opts.enable_pattern_storage = true;
        opts.enable_rk_bitmap = true;
        opts.max_prefix_compress_rounds = 4;
        opts.compression = comp;

        BlockBuilder builder(&schema, BlockKind::kData, opts);
        // 6 rows: row 0&1 share RowKey (1,"abc"), row 2&3&4 share RowKey (2,"abcf"), row 5 is
        // (3,"abx").
        struct SpecRow {
            uint32_t k1;
            std::string k2;
            uint64_t ver;
            Value val;
            bool embedded;
        };
        std::vector<SpecRow> rows = {
            {1, "abc", 200, Value::fromString("hello"), true},
            {1, "abc", 100, Value::fromInt32(-99), true},
            {2, "abcf", 300, Value::fromBool(true), false},
            {2, "abcf", 200, Value::none(), false},
            {2,
             "abcf",
             100,
             Value::fromString("hello"),
             true}, // Duplicate embedded string -> dedup!
            {3, "abx", 50, Value::fromDouble(3.14), true},
        };

        for (const auto& sr : rows) {
            BlockInputRow in;
            in.internal.all_key = {Value::fromUInt32(sr.k1),
                                   Value::fromString(sr.k2),
                                   Value::fromVersion(Version{sr.ver, 0}),
                                   Value::fromUInt8(0)};
            const bool bval =
                (sr.val.type() == DataType::kBool) ? sr.val.asVariant().asBool() : false;
            in.internal.flag = RowFlag::encode(sr.val.type(), true, bval);
            in.internal.checksum = computeRowChecksum(schema, in.internal.all_key, sr.val);
            if (sr.embedded) {
                in.internal.filename = std::string(kEmbeddedFilename);
                in.embedded_value = sr.val;
            }
            builder.addRow(std::move(in));
        }

        auto encoded = builder.finish();
        ASSERT_FALSE(encoded.hasError()) << encoded.error().describe();

        auto reader_res = BlockReader::open(&schema, encoded.value());
        ASSERT_FALSE(reader_res.hasError()) << reader_res.error().describe();
        const BlockReader& reader = reader_res.value();

        EXPECT_EQ(reader.rowCount(), rows.size());
        EXPECT_EQ(reader.header().magic, kDataBlockMagic);
        EXPECT_EQ(reader.header().compression(), comp);
        EXPECT_TRUE(reader.header().patternStorage());
        EXPECT_TRUE(reader.header().hasRowKeyBitmap());

        // Verify duplicate RowKey bitmap skips accurately.
        EXPECT_EQ(reader.nextDistinctRowKey(0), 2U);
        EXPECT_EQ(reader.nextDistinctRowKey(1), 2U);
        EXPECT_EQ(reader.nextDistinctRowKey(2), 5U);
        EXPECT_EQ(reader.nextDistinctRowKey(5), 6U);

        // Verify embedded dedup: row 0 and row 4 both have "hello" -> same Offset & Length!
        auto r0 = reader.getInternalRow(0).value();
        auto r4 = reader.getInternalRow(4).value();
        EXPECT_EQ(r0.offset, r4.offset);
        EXPECT_EQ(r0.length, r4.length);

        // Verify exact binary search and value decoding for every row.
        for (size_t i = 0; i < rows.size(); ++i) {
            std::vector<Value> key = {Value::fromUInt32(rows[i].k1),
                                      Value::fromString(rows[i].k2),
                                      Value::fromVersion(Version{rows[i].ver, 0}),
                                      Value::fromUInt8(0)};
            auto idx = reader.findExactAllKey(key);
            ASSERT_FALSE(idx.hasError());
            ASSERT_TRUE(idx.value().has_value());
            EXPECT_EQ(*idx.value(), i);

            auto irow = reader.getInternalRow(i).value();
            if (rows[i].embedded) {
                auto val =
                    reader.getEmbeddedValue(RowFlag::dataType(irow.flag), irow.offset, irow.length);
                ASSERT_FALSE(val.hasError());
                EXPECT_EQ(val.value(), rows[i].val);
            }
        }

        // Tamper a payload byte and verify CRC rejection.
        std::string corrupted = encoded.value();
        corrupted[corrupted.size() - 1] ^= 0x01;
        auto bad = BlockReader::open(&schema, std::move(corrupted));
        EXPECT_TRUE(bad.hasError());
    }
}

} // namespace
} // namespace pl::sstv2
