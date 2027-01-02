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

#include "cpp/pl/sstv2/schema.h"

#include <unordered_set>

#include "cpp/pl/sstv2/encoding.h"

namespace pl::sstv2 {

Result<Void> ExternalSchema::validate() const {
    if (row_key_columns.empty()) {
        return makeError(StatusCode::kInvalidConfig, "row_key must have at least one column");
    }
    std::unordered_set<std::string> names;
    for (const auto& col : row_key_columns) {
        if (col.name.empty()) {
            return makeError(StatusCode::kInvalidConfig, "column name cannot be empty");
        }
        if (!names.insert(col.name).second) {
            return makeError(StatusCode::kInvalidConfig, "duplicate column name: " + col.name);
        }
        if (col.type == DataType::kNone || !isPublicType(col.type)) {
            return makeError(StatusCode::kInvalidConfig,
                             "row_key column must use a non-None public type");
        }
    }
    if (!names.insert(version_column_name).second) {
        return makeError(StatusCode::kInvalidConfig,
                         "duplicate column name: " + version_column_name);
    }
    if (!names.insert(optype_column_name).second) {
        return makeError(StatusCode::kInvalidConfig,
                         "duplicate column name: " + optype_column_name);
    }
    if (!names.insert(value_column_name).second) {
        return makeError(StatusCode::kInvalidConfig, "duplicate column name: " + value_column_name);
    }
    const size_t total_keys = allKeyCount();
    for (uint64_t idx : checksum_key) {
        if (idx >= total_keys) {
            return makeError(StatusCode::kInvalidConfig, "checksum_key index out of range");
        }
    }
    if (split_key > row_key_columns.size()) {
        return makeError(StatusCode::kInvalidConfig, "split_key exceeds row_key column count");
    }
    RETURN_VOID;
}

Result<InternalSchema> InternalSchema::fromExternal(const ExternalSchema& ext) {
    auto valid = ext.validate();
    if (valid.hasError()) {
        return makeError(std::move(valid.error()));
    }
    InternalSchema out;
    out.columns = ext.row_key_columns;
    out.system_key = ext.row_key_columns.size();
    out.version_key = out.system_key;
    out.columns.push_back(
        ColumnSchema{ext.version_column_name, DataType::kVersion, ext.version_ascend});
    out.columns.push_back(
        ColumnSchema{ext.optype_column_name, DataType::kUInt8, ext.optype_ascend});
    out.non_key = out.columns.size();

    out.columns.push_back(ColumnSchema{"Flag", DataType::kUInt64, true});
    out.columns.push_back(ColumnSchema{"Filename", DataType::kString, true});
    out.columns.push_back(ColumnSchema{"Offset", DataType::kUInt64, true});
    out.columns.push_back(ColumnSchema{"Length", DataType::kUInt64, true});
    out.columns.push_back(ColumnSchema{"Checksum", DataType::kUInt64, true});

    out.checksum_key = ext.checksum_key;
    out.split_key = ext.split_key;
    return out;
}

Result<Void> InternalSchema::validate() const {
    if (system_key == 0 || non_key != system_key + 2) {
        return makeError(StatusCode::kInvalidFormat, "invalid system_key/non_key layout");
    }
    if (columns.size() != non_key + 5) {
        return makeError(StatusCode::kInvalidFormat, "internal schema column count mismatch");
    }
    if (version_key >= non_key || columns[version_key].type != DataType::kVersion) {
        return makeError(StatusCode::kInvalidFormat, "version_key must point to a Version column");
    }
    if (columns[flagColIndex()].type != DataType::kUInt64 ||
        columns[filenameColIndex()].type != DataType::kString ||
        columns[offsetColIndex()].type != DataType::kUInt64 ||
        columns[lengthColIndex()].type != DataType::kUInt64 ||
        columns[checksumColIndex()].type != DataType::kUInt64) {
        return makeError(StatusCode::kInvalidFormat, "invalid internal value column types");
    }
    for (uint64_t idx : checksum_key) {
        if (idx >= non_key) {
            return makeError(StatusCode::kInvalidFormat, "checksum_key index out of range");
        }
    }
    RETURN_VOID;
}

int compareKeys(const InternalSchema& schema,
                const std::vector<Value>& lhs,
                const std::vector<Value>& rhs,
                size_t num_columns) {
    for (size_t i = 0; i < num_columns; ++i) {
        int cmp = Value::compare(lhs[i], rhs[i]);
        if (cmp != 0) {
            return schema.columns[i].ascend ? cmp : -cmp;
        }
    }
    return 0;
}

int compareKeySubset(const InternalSchema& schema,
                     const std::vector<Value>& lhs,
                     const std::vector<Value>& rhs,
                     const std::vector<uint64_t>& col_indices) {
    for (uint64_t idx : col_indices) {
        int cmp = Value::compare(lhs[idx], rhs[idx]);
        if (cmp != 0) {
            return schema.columns[idx].ascend ? cmp : -cmp;
        }
    }
    return 0;
}

std::string encodeKeyTuple(const std::vector<Value>& key_values) {
    std::string out;
    appendVarint64(&out, key_values.size());
    for (const auto& v : key_values) {
        v.encodeTagged(&out);
    }
    return out;
}

Result<std::vector<Value>> decodeKeyTuple(std::string_view data) {
    std::string_view view = data;
    auto count = decodeVarint64(&view);
    if (count.hasError()) {
        return makeError(std::move(count.error()));
    }
    std::vector<Value> out;
    out.reserve(static_cast<size_t>(count.value()));
    for (uint64_t i = 0; i < count.value(); ++i) {
        auto v = Value::decodeTagged(&view);
        if (v.hasError()) {
            return makeError(std::move(v.error()));
        }
        out.push_back(std::move(v.value()));
    }
    if (!view.empty()) {
        return makeError(StatusCode::kDataCorruption, "trailing bytes in key tuple");
    }
    return out;
}

uint64_t computeRowChecksum(const InternalSchema& schema,
                            const std::vector<Value>& all_key,
                            const Value& value) {
    uint64_t crc = 0;
    for (uint64_t idx : schema.checksum_key) {
        crc = all_key[idx].updateCrc(crc);
    }
    crc = value.updateCrc(crc);
    return crc;
}

Result<Void> validateAllKey(const InternalSchema& schema, const std::vector<Value>& all_key) {
    if (all_key.size() != schema.allKeyCount()) {
        return makeError(StatusCode::kInvalidArg, "all_key size does not match schema");
    }
    for (size_t i = 0; i < schema.allKeyCount(); ++i) {
        if (all_key[i].type() != schema.columns[i].type) {
            return makeError(StatusCode::kInvalidArg,
                             "all_key column type mismatch at column " + schema.columns[i].name);
        }
    }
    RETURN_VOID;
}

} // namespace pl::sstv2
