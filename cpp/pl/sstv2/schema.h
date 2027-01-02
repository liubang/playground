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
#include <vector>

#include "cpp/pl/sstv2/types.h"
#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

// Special filename tokens defined by SSTableV2 spec:
// "@1": value is embedded inside the current DataBlock's DataTable (Section 4.3).
// "@2": pointer refers to a block inside the current Key file (Section 4.5).
inline constexpr std::string_view kEmbeddedFilename = "@1";
inline constexpr std::string_view kCurrentKeyFilename = "@2";

// Section 2.5 Figure 20: Internal table Flag layout (64-bit unsigned, low 10 bits defined).
// Bits [7:0] : DT (DataType code, 0..255)
// Bit  8     : C  (Checksum present: 1=present, 0=none; in IndexBlock must be 0)
// Bit  9     : B  (Bool value when DT==kBool: 1=TRUE, 0=FALSE; otherwise 0)
struct RowFlag {
    static constexpr uint64_t kDataTypeMask = 0xFFULL;
    static constexpr uint64_t kChecksumBit = 1ULL << 8;
    static constexpr uint64_t kBoolBit = 1ULL << 9;

    static constexpr uint64_t encode(DataType dt, bool has_checksum, bool bool_value = false) {
        uint64_t flag = static_cast<uint64_t>(static_cast<uint8_t>(dt)) & kDataTypeMask;
        if (has_checksum) {
            flag |= kChecksumBit;
        }
        if (dt == DataType::kBool && bool_value) {
            flag |= kBoolBit;
        }
        return flag;
    }

    static constexpr DataType dataType(uint64_t flag) {
        return static_cast<DataType>(flag & kDataTypeMask);
    }

    static constexpr bool hasChecksum(uint64_t flag) { return (flag & kChecksumBit) != 0ULL; }

    static constexpr bool boolValue(uint64_t flag) { return (flag & kBoolBit) != 0ULL; }
};

struct ColumnSchema {
    std::string name;
    DataType type{DataType::kNone};
    bool ascend{true};

    bool operator==(const ColumnSchema&) const = default;
};

// Section 2.2 & 6.2: External schema supplied by the user.
// Layout: [row_key cols (1+)] [Version (kVersion, desc)] [OpType (kUInt8, asc)] [Value (dynamic)]
struct ExternalSchema {
    std::vector<ColumnSchema> row_key_columns;
    std::string version_column_name{"Version"};
    bool version_ascend{false}; // Spec default: Version descending (latest first).
    std::string optype_column_name{"OpType"};
    bool optype_ascend{true}; // Spec default: OpType ascending.
    std::string value_column_name{"Value"};

    // Column indices (0-based into all_key) included in row checksum calculation.
    std::vector<uint64_t> checksum_key;
    // Row key prefix length for sharding metadata (1-based count or last index; stored as UInt64).
    uint64_t split_key{0};

    [[nodiscard]] Result<Void> validate() const;
    [[nodiscard]] size_t rowKeyCount() const { return row_key_columns.size(); }
    [[nodiscard]] size_t allKeyCount() const { return row_key_columns.size() + 2; }
};

// Section 2.2 & 6.2: Internal schema persisted in the key file.
// Columns: [all_key...] [Flag(UInt64), Filename(String), Offset(UInt64), Length(UInt64),
// Checksum(UInt64)]
struct InternalSchema {
    std::vector<ColumnSchema> columns;
    std::vector<uint64_t> checksum_key;
    uint64_t split_key{0};
    uint64_t version_key{0}; // index of Version column
    uint64_t system_key{0};  // index where system key starts (== row_key_count)
    uint64_t non_key{0};     // index of Flag column (== all_key_count)

    static Result<InternalSchema> fromExternal(const ExternalSchema& ext);
    [[nodiscard]] Result<Void> validate() const;

    [[nodiscard]] size_t rowKeyCount() const { return static_cast<size_t>(system_key); }
    [[nodiscard]] size_t allKeyCount() const { return static_cast<size_t>(non_key); }
    [[nodiscard]] size_t flagColIndex() const { return static_cast<size_t>(non_key); }
    [[nodiscard]] size_t filenameColIndex() const { return static_cast<size_t>(non_key + 1); }
    [[nodiscard]] size_t offsetColIndex() const { return static_cast<size_t>(non_key + 2); }
    [[nodiscard]] size_t lengthColIndex() const { return static_cast<size_t>(non_key + 3); }
    [[nodiscard]] size_t checksumColIndex() const { return static_cast<size_t>(non_key + 4); }
    [[nodiscard]] size_t columnCount() const { return columns.size(); }
};

// User row passed to writer / returned by reader.
struct UserRow {
    // Length must equal schema.allKeyCount(); each element matches the column's DataType.
    std::vector<Value> all_key;
    Value value;

    bool operator==(const UserRow&) const = default;
};

// Internal row stored in DataBlock / IndexBlock.
struct InternalRow {
    std::vector<Value> all_key;
    uint64_t flag{0};
    std::string filename;
    uint64_t offset{0};
    uint64_t length{0};
    uint64_t checksum{0};
};

// Key comparison respecting each column's ascend/descend order.
int compareKeys(const InternalSchema& schema,
                const std::vector<Value>& lhs,
                const std::vector<Value>& rhs,
                size_t num_columns);

inline int compareAllKeys(const InternalSchema& schema,
                          const std::vector<Value>& lhs,
                          const std::vector<Value>& rhs) {
    return compareKeys(schema, lhs, rhs, schema.allKeyCount());
}

inline int compareRowKeys(const InternalSchema& schema,
                          const std::vector<Value>& lhs,
                          const std::vector<Value>& rhs) {
    return compareKeys(schema, lhs, rhs, schema.rowKeyCount());
}

// Compare key subset (specified by column indices), respecting each column's ordering.
int compareKeySubset(const InternalSchema& schema,
                     const std::vector<Value>& lhs,
                     const std::vector<Value>& rhs,
                     const std::vector<uint64_t>& col_indices);

// Serialize/deserialize a key tuple (used for Statistics KeyMin/KeyMax/MinMaxKey).
std::string encodeKeyTuple(const std::vector<Value>& key_values);
Result<std::vector<Value>> decodeKeyTuple(std::string_view data);

// Compute Section 2.5 row CRC-64 over configured ChecksumKey columns + value.
uint64_t computeRowChecksum(const InternalSchema& schema,
                            const std::vector<Value>& all_key,
                            const Value& value);

// Validate all_key column count and types against schema.
Result<Void> validateAllKey(const InternalSchema& schema, const std::vector<Value>& all_key);

} // namespace pl::sstv2
