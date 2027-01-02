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

#include "cpp/pl/sstv2/metadata.h"

#include <type_traits>

#include "cpp/pl/sstv2/encoding.h"

namespace pl::sstv2 {

namespace {

std::string formatIndexGroups(const std::vector<std::vector<uint64_t>>& groups) {
    std::string out;
    for (size_t i = 0; i < groups.size(); ++i) {
        if (i > 0) {
            out.push_back(';');
        }
        for (size_t j = 0; j < groups[i].size(); ++j) {
            if (j > 0) {
                out.push_back(',');
            }
            out.append(std::to_string(groups[i][j]));
        }
    }
    return out;
}

Result<std::vector<std::vector<uint64_t>>> parseIndexGroups(std::string_view s) {
    std::vector<std::vector<uint64_t>> out;
    if (s.empty()) {
        return out;
    }
    size_t pos = 0;
    while (pos <= s.size()) {
        const size_t semi = s.find(';', pos);
        const std::string_view part =
            (semi == std::string_view::npos) ? s.substr(pos) : s.substr(pos, semi - pos);
        std::vector<uint64_t> group;
        size_t p2 = 0;
        while (p2 <= part.size()) {
            const size_t comma = part.find(',', p2);
            const std::string_view num_sv =
                (comma == std::string_view::npos) ? part.substr(p2) : part.substr(p2, comma - p2);
            if (num_sv.empty()) {
                return makeError(StatusCode::kInvalidFormat, "empty index in config key list");
            }
            try {
                group.push_back(std::stoull(std::string(num_sv)));
            } catch (...) {
                return makeError(StatusCode::kInvalidFormat, "invalid integer in config key list");
            }
            if (comma == std::string_view::npos) {
                break;
            }
            p2 = comma + 1;
        }
        out.push_back(std::move(group));
        if (semi == std::string_view::npos) {
            break;
        }
        pos = semi + 1;
    }
    return out;
}

std::string formatPrefixList(const std::vector<uint64_t>& list) {
    std::string out;
    for (size_t i = 0; i < list.size(); ++i) {
        if (i > 0) {
            out.push_back(';');
        }
        out.append(std::to_string(list[i]));
    }
    return out;
}

Result<std::vector<uint64_t>> parsePrefixList(std::string_view s) {
    std::vector<uint64_t> out;
    if (s.empty()) {
        return out;
    }
    size_t pos = 0;
    while (pos <= s.size()) {
        const size_t semi = s.find(';', pos);
        const std::string_view part =
            (semi == std::string_view::npos) ? s.substr(pos) : s.substr(pos, semi - pos);
        if (part.empty()) {
            return makeError(StatusCode::kInvalidFormat, "empty prefix entry");
        }
        try {
            out.push_back(std::stoull(std::string(part)));
        } catch (...) {
            return makeError(StatusCode::kInvalidFormat, "invalid prefix index");
        }
        if (semi == std::string_view::npos) {
            break;
        }
        pos = semi + 1;
    }
    return out;
}

// Type-safe reader over decoded Map<String, Variant> metadata sections.
class MapSectionView {
public:
    explicit MapSectionView(const std::map<std::string, Variant>& m) : map_(m) {}

    [[nodiscard]] bool contains(const std::string& key) const {
        return map_.find(key) != map_.end();
    }

    [[nodiscard]] Result<uint64_t> reqUInt64(const std::string& key) const {
        auto it = map_.find(key);
        if (it == map_.end() || it->second.type() != DataType::kUInt64) {
            return makeError(StatusCode::kDataCorruption, "missing or invalid UInt64 key: " + key);
        }
        return it->second.asUInt64();
    }

    [[nodiscard]] Result<std::string> reqString(const std::string& key) const {
        auto it = map_.find(key);
        if (it == map_.end() || !isStringType(it->second.type())) {
            return makeError(StatusCode::kDataCorruption, "missing or invalid String key: " + key);
        }
        return it->second.asBytes();
    }

    [[nodiscard]] Result<uint8_t> reqUInt8(const std::string& key) const {
        auto it = map_.find(key);
        if (it == map_.end() || it->second.type() != DataType::kUInt8) {
            return makeError(StatusCode::kDataCorruption, "missing or invalid UInt8 key: " + key);
        }
        return it->second.asUInt8();
    }

    [[nodiscard]] Result<bool> reqBool(const std::string& key) const {
        auto it = map_.find(key);
        if (it == map_.end() || it->second.type() != DataType::kBool) {
            return makeError(StatusCode::kDataCorruption, "missing or invalid Bool key: " + key);
        }
        return it->second.asBool();
    }

    [[nodiscard]] Result<std::optional<uint64_t>> optUInt64(const std::string& key) const {
        auto it = map_.find(key);
        if (it == map_.end()) {
            return std::optional<uint64_t>(std::nullopt);
        }
        if (it->second.type() != DataType::kUInt64) {
            return makeError(StatusCode::kDataCorruption, "expected UInt64 for key: " + key);
        }
        return std::optional<uint64_t>(it->second.asUInt64());
    }

    [[nodiscard]] Result<std::optional<std::string>> optString(const std::string& key) const {
        auto it = map_.find(key);
        if (it == map_.end()) {
            return std::optional<std::string>(std::nullopt);
        }
        if (!isStringType(it->second.type())) {
            return makeError(StatusCode::kDataCorruption, "expected String for key: " + key);
        }
        return std::optional<std::string>(it->second.asBytes());
    }

    [[nodiscard]] Result<std::optional<std::string>> optBinary(const std::string& key) const {
        auto it = map_.find(key);
        if (it == map_.end()) {
            return std::optional<std::string>(std::nullopt);
        }
        if (it->second.type() != DataType::kBinary) {
            return makeError(StatusCode::kDataCorruption, "expected Binary for key: " + key);
        }
        return std::optional<std::string>(it->second.asBytes());
    }

    [[nodiscard]] Result<std::optional<Version>> optVersion(const std::string& key) const {
        auto it = map_.find(key);
        if (it == map_.end()) {
            return std::optional<Version>(std::nullopt);
        }
        if (it->second.type() != DataType::kVersion) {
            return makeError(StatusCode::kDataCorruption, "expected Version for key: " + key);
        }
        return std::optional<Version>(it->second.asVersion());
    }

private:
    const std::map<std::string, Variant>& map_;
};

std::string encodeRowSizeMap(const std::map<std::string, uint64_t>& mp) {
    std::string out;
    appendVarint64(&out, mp.size());
    for (const auto& [k, sz] : mp) {
        appendVarint64(&out, k.size());
        out.append(k);
        appendVarint64(&out, sz);
    }
    return out;
}

Result<std::map<std::string, uint64_t>> decodeRowSizeMap(std::string_view data) {
    std::string_view view = data;
    auto count = decodeVarint64(&view);
    if (count.hasError()) {
        return makeError(std::move(count.error()));
    }
    std::map<std::string, uint64_t> out;
    for (uint64_t i = 0; i < count.value(); ++i) {
        auto klen = decodeVarint64(&view);
        if (klen.hasError() || view.size() < klen.value()) {
            return makeError(StatusCode::kDataCorruption, "truncated row size map key");
        }
        std::string key(view.data(), static_cast<size_t>(klen.value()));
        view.remove_prefix(static_cast<size_t>(klen.value()));
        auto sz = decodeVarint64(&view);
        if (sz.hasError()) {
            return makeError(std::move(sz.error()));
        }
        out.emplace(std::move(key), sz.value());
    }
    return out;
}

} // namespace

std::string encodeMapSection(uint32_t magic, const std::map<std::string, Variant>& entries) {
    Map m;
    for (const auto& [k, v] : entries) {
        m.emplace(Variant::fromString(k), v);
    }
    std::string body;
    encodeMap(&body, m);

    std::string out(kMetadataHeaderSize + body.size(), '\0');
    auto* dst = reinterpret_cast<uint8_t*>(out.data());
    encodeFixed32(dst + 0, magic);
    encodeFixed64(dst + 4, 0ULL);
    if (!body.empty()) {
        std::memcpy(dst + kMetadataHeaderSize, body.data(), body.size());
    }
    const uint64_t csum = crc64(dst, out.size());
    encodeFixed64(dst + 4, csum);
    return out;
}

Result<std::map<std::string, Variant>> decodeMapSection(uint32_t expected_magic,
                                                        std::string_view data) {
    if (data.size() < kMetadataHeaderSize) {
        return makeError(StatusCode::kDataCorruption, "metadata section shorter than 12B header");
    }
    const auto* src = reinterpret_cast<const uint8_t*>(data.data());
    const uint32_t magic = decodeFixed32(src + 0);
    if (magic != expected_magic) {
        return makeError(StatusCode::kDataCorruption, "metadata section magic mismatch");
    }
    const uint64_t stored_crc = decodeFixed64(src + 4);
    uint64_t crc = crc64Update(0, src, 4);
    const uint64_t zero = 0;
    crc = crc64Update(crc, &zero, sizeof(zero));
    crc = crc64Update(crc, src + kMetadataHeaderSize, data.size() - kMetadataHeaderSize);
    if (crc != stored_crc) {
        return makeError(StatusCode::kDataCorruption, "metadata section checksum mismatch");
    }

    std::string_view body = data.substr(kMetadataHeaderSize);
    auto m = decodeMap(&body);
    if (m.hasError()) {
        return makeError(std::move(m.error()));
    }
    if (!body.empty()) {
        return makeError(StatusCode::kDataCorruption, "trailing bytes in metadata section");
    }
    std::map<std::string, Variant> out;
    for (auto& [k, v] : m.value()) {
        if (!isStringType(k.type())) {
            return makeError(StatusCode::kDataCorruption, "metadata map key must be String");
        }
        out.emplace(k.asBytes(), std::move(v));
    }
    return out;
}

Result<Void> Configuration::validate(const InternalSchema& schema) const {
    if (max_data_block_size_soft_limit > max_data_block_size_hard_limit) {
        return makeError(StatusCode::kInvalidConfig, "data block soft limit must be <= hard limit");
    }
    if (max_index_block_size_soft_limit > max_index_block_size_hard_limit) {
        return makeError(StatusCode::kInvalidConfig,
                         "index block soft limit must be <= hard limit");
    }
    if (max_data_block_row_count == 0 || max_index_block_row_count < 2) {
        return makeError(StatusCode::kInvalidConfig,
                         "max data block row count >= 1 and index block row count >= 2 required");
    }
    const size_t nkeys = schema.allKeyCount();
    for (uint64_t end_idx : row_count_keys) {
        if (end_idx >= nkeys) {
            return makeError(StatusCode::kInvalidConfig, "RowCountKey index out of range");
        }
    }
    auto checkGroups = [nkeys](const std::vector<std::vector<uint64_t>>& groups,
                               const char* name) -> Result<Void> {
        for (const auto& g : groups) {
            if (g.empty()) {
                return makeError(StatusCode::kInvalidConfig,
                                 std::string(name) + " cannot contain empty group");
            }
            for (uint64_t idx : g) {
                if (idx >= nkeys) {
                    return makeError(StatusCode::kInvalidConfig,
                                     std::string(name) + " index out of range");
                }
            }
        }
        RETURN_VOID;
    };
    if (auto r = checkGroups(min_max_keys, "MinMaxKey"); r.hasError()) {
        return r;
    }
    if (auto r = checkGroups(bloom_filter_keys, "BloomFilterKey"); r.hasError()) {
        return r;
    }
    if (auto r = checkGroups(row_size_keys, "RowSizeKey"); r.hasError()) {
        return r;
    }
    RETURN_VOID;
}

std::string Configuration::encode() const {
    std::map<std::string, Variant> m;
    m["MaxEmbeddedValueSizeInByte"] = Variant::fromUInt64(max_embedded_value_size_in_byte);
    m["MaxDataBlockSizeInByte_SoftLimit"] = Variant::fromUInt64(max_data_block_size_soft_limit);
    m["MaxDataBlockSizeInByte_HardLimit"] = Variant::fromUInt64(max_data_block_size_hard_limit);
    m["MaxDataBlockRowCount"] = Variant::fromUInt64(max_data_block_row_count);
    m["MaxIndexBlockSizeInByte_SoftLimit"] = Variant::fromUInt64(max_index_block_size_soft_limit);
    m["MaxIndexBlockSizeInByte_HardLimit"] = Variant::fromUInt64(max_index_block_size_hard_limit);
    m["MaxIndexBlockRowCount"] = Variant::fromUInt64(max_index_block_row_count);
    m["RowCountKey"] = Variant::fromString(formatPrefixList(row_count_keys));
    m["MinMaxKey"] = Variant::fromString(formatIndexGroups(min_max_keys));
    m["BloomFilterKey"] = Variant::fromString(formatIndexGroups(bloom_filter_keys));
    m["RowSizeKey"] = Variant::fromString(formatIndexGroups(row_size_keys));
    return encodeMapSection(kConfigMagic, m);
}

Result<Configuration> Configuration::decode(std::string_view data) {
    auto sec = decodeMapSection(kConfigMagic, data);
    if (sec.hasError()) {
        return makeError(std::move(sec.error()));
    }
    const MapSectionView view(sec.value());
    Configuration cfg;
    auto assignU64 = [&](const std::string& key, uint64_t* dst) -> Result<Void> {
        auto r = view.reqUInt64(key);
        if (r.hasError()) {
            return makeError(std::move(r.error()));
        }
        *dst = r.value();
        RETURN_VOID;
    };
    if (auto r = assignU64("MaxEmbeddedValueSizeInByte", &cfg.max_embedded_value_size_in_byte);
        r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = assignU64("MaxDataBlockSizeInByte_SoftLimit", &cfg.max_data_block_size_soft_limit);
        r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = assignU64("MaxDataBlockSizeInByte_HardLimit", &cfg.max_data_block_size_hard_limit);
        r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = assignU64("MaxDataBlockRowCount", &cfg.max_data_block_row_count); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r =
            assignU64("MaxIndexBlockSizeInByte_SoftLimit", &cfg.max_index_block_size_soft_limit);
        r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r =
            assignU64("MaxIndexBlockSizeInByte_HardLimit", &cfg.max_index_block_size_hard_limit);
        r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = assignU64("MaxIndexBlockRowCount", &cfg.max_index_block_row_count); r.hasError()) {
        return makeError(std::move(r.error()));
    }

    if (auto s = view.optString("RowCountKey"); s.hasError()) {
        return makeError(std::move(s.error()));
    } else if (s.value().has_value()) {
        auto r = parsePrefixList(*s.value());
        if (r.hasError()) {
            return makeError(std::move(r.error()));
        }
        cfg.row_count_keys = std::move(r.value());
    }
    if (auto s = view.optString("MinMaxKey"); s.hasError()) {
        return makeError(std::move(s.error()));
    } else if (s.value().has_value()) {
        auto r = parseIndexGroups(*s.value());
        if (r.hasError()) {
            return makeError(std::move(r.error()));
        }
        cfg.min_max_keys = std::move(r.value());
    }
    if (auto s = view.optString("BloomFilterKey"); s.hasError()) {
        return makeError(std::move(s.error()));
    } else if (s.value().has_value()) {
        auto r = parseIndexGroups(*s.value());
        if (r.hasError()) {
            return makeError(std::move(r.error()));
        }
        cfg.bloom_filter_keys = std::move(r.value());
    }
    if (auto s = view.optString("RowSizeKey"); s.hasError()) {
        return makeError(std::move(s.error()));
    } else if (s.value().has_value()) {
        auto r = parseIndexGroups(*s.value());
        if (r.hasError()) {
            return makeError(std::move(r.error()));
        }
        cfg.row_size_keys = std::move(r.value());
    }
    return cfg;
}

std::string encodeSchemaSection(const InternalSchema& schema) {
    std::map<std::string, Variant> m;
    m["ColumnCount"] = Variant::fromUInt64(schema.columns.size());
    for (size_t i = 0; i < schema.columns.size(); ++i) {
        const std::string pfx = "Column" + std::to_string(i) + ".";
        m[pfx + "Name"] = Variant::fromString(schema.columns[i].name);
        m[pfx + "Type"] = Variant::fromUInt8(static_cast<uint8_t>(schema.columns[i].type));
        m[pfx + "Ascend"] = Variant::fromBool(schema.columns[i].ascend);
    }

    // Section 6.2: ChecksumKey stored as Binary containing a serialized UInt64 Array.
    Array csum_arr;
    csum_arr.reserve(schema.checksum_key.size());
    for (uint64_t idx : schema.checksum_key) {
        csum_arr.push_back(Variant::fromUInt64(idx));
    }
    std::string csum_bin;
    encodeArray(&csum_bin, csum_arr);
    m["ChecksumKey"] = Variant::fromBinary(std::move(csum_bin));
    m["SplitKey"] = Variant::fromUInt64(schema.split_key);
    m["VersionKey"] = Variant::fromUInt64(schema.version_key);
    m["SystemKey"] = Variant::fromUInt64(schema.system_key);
    m["NonKey"] = Variant::fromUInt64(schema.non_key);
    return encodeMapSection(kSchemaMagic, m);
}

Result<InternalSchema> decodeSchemaSection(std::string_view data) {
    auto sec = decodeMapSection(kSchemaMagic, data);
    if (sec.hasError()) {
        return makeError(std::move(sec.error()));
    }
    const MapSectionView view(sec.value());
    auto col_count = view.reqUInt64("ColumnCount");
    if (col_count.hasError()) {
        return makeError(std::move(col_count.error()));
    }

    InternalSchema schema;
    schema.columns.reserve(static_cast<size_t>(col_count.value()));
    for (uint64_t i = 0; i < col_count.value(); ++i) {
        const std::string pfx = "Column" + std::to_string(i) + ".";
        auto name = view.reqString(pfx + "Name");
        auto dt = view.reqUInt8(pfx + "Type");
        auto asc = view.reqBool(pfx + "Ascend");
        if (name.hasError() || dt.hasError() || asc.hasError() || !isValidDataType(dt.value())) {
            return makeError(StatusCode::kDataCorruption, "invalid Column metadata in schema");
        }
        schema.columns.push_back(ColumnSchema{
            std::move(name.value()),
            static_cast<DataType>(dt.value()),
            asc.value(),
        });
    }

    if (auto bin = view.optBinary("ChecksumKey"); bin.hasError()) {
        return makeError(std::move(bin.error()));
    } else if (bin.value().has_value()) {
        std::string_view arr_view = *bin.value();
        auto arr = decodeArray(&arr_view);
        if (arr.hasError() || !arr_view.empty()) {
            return makeError(StatusCode::kDataCorruption, "invalid ChecksumKey array");
        }
        for (const auto& elem : arr.value()) {
            if (elem.type() != DataType::kUInt64) {
                return makeError(StatusCode::kDataCorruption, "ChecksumKey element not UInt64");
            }
            schema.checksum_key.push_back(elem.asUInt64());
        }
    }

    auto split_k = view.reqUInt64("SplitKey");
    auto ver_k = view.reqUInt64("VersionKey");
    auto sys_k = view.reqUInt64("SystemKey");
    auto non_k = view.reqUInt64("NonKey");
    if (split_k.hasError() || ver_k.hasError() || sys_k.hasError() || non_k.hasError()) {
        return makeError(StatusCode::kDataCorruption, "missing required schema boundary keys");
    }
    schema.split_key = split_k.value();
    schema.version_key = ver_k.value();
    schema.system_key = sys_k.value();
    schema.non_key = non_k.value();

    if (auto valid = schema.validate(); valid.hasError()) {
        return makeError(std::move(valid.error()));
    }
    return schema;
}

std::string Statistics::encode() const {
    std::map<std::string, Variant> m;
    m["RowCount"] = Variant::fromUInt64(row_count);
    for (size_t i = 0; i < row_count_by_key.size(); ++i) {
        m["RowCountByKey" + std::to_string(i)] = Variant::fromUInt64(row_count_by_key[i]);
    }
    if (has_version_range) {
        m["VersionMin"] = Variant::fromVersion(version_min);
        m["VersionMax"] = Variant::fromVersion(version_max);
    }
    if (has_key_range) {
        m["KeyMin"] = Variant::fromBinary(encodeKeyTuple(key_min));
        m["KeyMax"] = Variant::fromBinary(encodeKeyTuple(key_max));
    }
    for (size_t i = 0; i < key_min_by_key.size(); ++i) {
        m["KeyMinByKey" + std::to_string(i)] =
            Variant::fromBinary(encodeKeyTuple(key_min_by_key[i]));
        m["KeyMaxByKey" + std::to_string(i)] =
            Variant::fromBinary(encodeKeyTuple(key_max_by_key[i]));
    }
    for (size_t i = 0; i < row_size_by_key.size(); ++i) {
        m["RowSizeByKey" + std::to_string(i)] =
            Variant::fromBinary(encodeRowSizeMap(row_size_by_key[i]));
    }
    m["IndexTreeHeight"] = Variant::fromUInt64(index_tree_height);
    for (size_t i = 0; i < value_files.size(); ++i) {
        m["ValueFile" + std::to_string(i)] = Variant::fromString(value_files[i]);
        const uint64_t sz =
            (i < per_value_file_data_size.size()) ? per_value_file_data_size[i] : 0ULL;
        m["PerValueFileDataSizeInByte" + std::to_string(i)] = Variant::fromUInt64(sz);
    }
    m["DataBlockCount"] = Variant::fromUInt64(data_block_count);
    m["DataBlockSizeInByte"] = Variant::fromUInt64(data_block_size_in_byte);
    m["IndexBlockCount"] = Variant::fromUInt64(index_block_count);
    m["IndexBlockSizeInByte"] = Variant::fromUInt64(index_block_size_in_byte);
    m["FileCreationStartTime"] = Variant::fromString(file_creation_start_time);
    m["FileCreationEndTime"] = Variant::fromString(file_creation_end_time);
    m["FileCreatorName"] = Variant::fromString(file_creator_name);
    m["FileCreatorMachineName"] = Variant::fromString(file_creator_machine_name);
    return encodeMapSection(kStatisticsMagic, m);
}

Result<Statistics> Statistics::decode(std::string_view data) {
    auto sec = decodeMapSection(kStatisticsMagic, data);
    if (sec.hasError()) {
        return makeError(std::move(sec.error()));
    }
    const MapSectionView view(sec.value());
    Statistics st;
    if (auto r = view.reqUInt64("RowCount"); r.hasError()) {
        return makeError(std::move(r.error()));
    } else {
        st.row_count = r.value();
    }

    for (size_t i = 0;; ++i) {
        auto v = view.optUInt64("RowCountByKey" + std::to_string(i));
        if (v.hasError()) {
            return makeError(std::move(v.error()));
        }
        if (!v.value().has_value()) {
            break;
        }
        st.row_count_by_key.push_back(*v.value());
    }

    auto vmin = view.optVersion("VersionMin");
    auto vmax = view.optVersion("VersionMax");
    if (vmin.hasError() || vmax.hasError()) {
        return makeError(StatusCode::kDataCorruption, "invalid VersionMin/VersionMax type");
    }
    if (vmin.value().has_value() && vmax.value().has_value()) {
        st.has_version_range = true;
        st.version_min = *vmin.value();
        st.version_max = *vmax.value();
    }

    auto kmin_bin = view.optBinary("KeyMin");
    auto kmax_bin = view.optBinary("KeyMax");
    if (kmin_bin.hasError() || kmax_bin.hasError()) {
        return makeError(StatusCode::kDataCorruption, "invalid KeyMin/KeyMax type");
    }
    if (kmin_bin.value().has_value() && kmax_bin.value().has_value()) {
        auto kmin = decodeKeyTuple(*kmin_bin.value());
        auto kmax = decodeKeyTuple(*kmax_bin.value());
        if (kmin.hasError() || kmax.hasError()) {
            return makeError(StatusCode::kDataCorruption, "failed decoding KeyMin/KeyMax");
        }
        st.has_key_range = true;
        st.key_min = std::move(kmin.value());
        st.key_max = std::move(kmax.value());
    }

    for (size_t i = 0;; ++i) {
        auto bmin = view.optBinary("KeyMinByKey" + std::to_string(i));
        auto bmax = view.optBinary("KeyMaxByKey" + std::to_string(i));
        if (bmin.hasError() || bmax.hasError()) {
            return makeError(StatusCode::kDataCorruption, "invalid KeyMinByKey/Max type");
        }
        if (!bmin.value().has_value() || !bmax.value().has_value()) {
            break;
        }
        auto kmin = decodeKeyTuple(*bmin.value());
        auto kmax = decodeKeyTuple(*bmax.value());
        if (kmin.hasError() || kmax.hasError()) {
            return makeError(StatusCode::kDataCorruption, "failed decoding KeyMinByKey/Max");
        }
        st.key_min_by_key.push_back(std::move(kmin.value()));
        st.key_max_by_key.push_back(std::move(kmax.value()));
    }

    for (size_t i = 0;; ++i) {
        auto bin = view.optBinary("RowSizeByKey" + std::to_string(i));
        if (bin.hasError()) {
            return makeError(std::move(bin.error()));
        }
        if (!bin.value().has_value()) {
            break;
        }
        auto mp = decodeRowSizeMap(*bin.value());
        if (mp.hasError()) {
            return makeError(std::move(mp.error()));
        }
        st.row_size_by_key.push_back(std::move(mp.value()));
    }

    auto readOptU64 = [&](const std::string& key, uint64_t* dst) -> Result<Void> {
        auto r = view.optUInt64(key);
        if (r.hasError()) {
            return makeError(std::move(r.error()));
        }
        if (r.value().has_value()) {
            *dst = *r.value();
        }
        RETURN_VOID;
    };
    auto readOptStr = [&](const std::string& key, std::string* dst) -> Result<Void> {
        auto r = view.optString(key);
        if (r.hasError()) {
            return makeError(std::move(r.error()));
        }
        if (r.value().has_value()) {
            *dst = std::move(*r.value());
        }
        RETURN_VOID;
    };

    if (auto r = readOptU64("IndexTreeHeight", &st.index_tree_height); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    for (size_t i = 0;; ++i) {
        auto vf = view.optString("ValueFile" + std::to_string(i));
        if (vf.hasError()) {
            return makeError(std::move(vf.error()));
        }
        if (!vf.value().has_value()) {
            break;
        }
        st.value_files.push_back(std::move(*vf.value()));
        auto sz = view.optUInt64("PerValueFileDataSizeInByte" + std::to_string(i));
        if (sz.hasError()) {
            return makeError(std::move(sz.error()));
        }
        st.per_value_file_data_size.push_back(sz.value().value_or(0ULL));
    }

    if (auto r = readOptU64("DataBlockCount", &st.data_block_count); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = readOptU64("DataBlockSizeInByte", &st.data_block_size_in_byte); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = readOptU64("IndexBlockCount", &st.index_block_count); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = readOptU64("IndexBlockSizeInByte", &st.index_block_size_in_byte); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = readOptStr("FileCreationStartTime", &st.file_creation_start_time); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = readOptStr("FileCreationEndTime", &st.file_creation_end_time); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = readOptStr("FileCreatorName", &st.file_creator_name); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = readOptStr("FileCreatorMachineName", &st.file_creator_machine_name);
        r.hasError()) {
        return makeError(std::move(r.error()));
    }
    return st;
}

Compatibility Compatibility::captureCurrentPlatform() {
    Compatibility c;
    c.entries["Bool_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(uint8_t)));
    c.entries["Int8_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(int8_t)));
    c.entries["UInt8_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(uint8_t)));
    c.entries["Int16_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(int16_t)));
    c.entries["UInt16_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(uint16_t)));
    c.entries["Int32_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(int32_t)));
    c.entries["UInt32_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(uint32_t)));
    c.entries["Int64_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(int64_t)));
    c.entries["UInt64_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(uint64_t)));
    c.entries["Float_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(float)));
    c.entries["Double_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(double)));
    c.entries["LongDouble_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(long double)));
    c.entries["Time_Size"] =
        Variant::fromUInt8(static_cast<uint8_t>(sizeof(int64_t) + sizeof(uint32_t)));
    c.entries["Version_Size"] = Variant::fromUInt8(static_cast<uint8_t>(sizeof(Version)));

    c.entries["Bool_Is_Signed"] = Variant::fromBool(std::is_signed_v<bool>);
    c.entries["Int8_Is_Signed"] = Variant::fromBool(std::is_signed_v<int8_t>);
    c.entries["UInt8_Is_Signed"] = Variant::fromBool(std::is_signed_v<uint8_t>);
    c.entries["Int16_Is_Signed"] = Variant::fromBool(std::is_signed_v<int16_t>);
    c.entries["UInt16_Is_Signed"] = Variant::fromBool(std::is_signed_v<uint16_t>);
    c.entries["Int32_Is_Signed"] = Variant::fromBool(std::is_signed_v<int32_t>);
    c.entries["UInt32_Is_Signed"] = Variant::fromBool(std::is_signed_v<uint32_t>);
    c.entries["Int64_Is_Signed"] = Variant::fromBool(std::is_signed_v<int64_t>);
    c.entries["UInt64_Is_Signed"] = Variant::fromBool(std::is_signed_v<uint64_t>);
    return c;
}

Result<Void> Compatibility::verifyMatchesCurrentPlatform() const {
    const Compatibility current = captureCurrentPlatform();
    for (const auto& [k, expected] : entries) {
        auto it = current.entries.find(k);
        if (it == current.entries.end() || it->second != expected) {
            return makeError(StatusCode::kInvalidFormat, "platform compatibility mismatch on " + k);
        }
    }
    RETURN_VOID;
}

std::string Compatibility::encode() const {
    return encodeMapSection(kCompatibilityMagic, entries);
}

Result<Compatibility> Compatibility::decode(std::string_view data) {
    auto sec = decodeMapSection(kCompatibilityMagic, data);
    if (sec.hasError()) {
        return makeError(std::move(sec.error()));
    }
    Compatibility c;
    c.entries = std::move(sec.value());
    return c;
}

std::string encodeUserDefinedSection(const UserDefinedData& data) {
    return encodeMapSection(kUserDefinedMagic, data);
}

Result<UserDefinedData> decodeUserDefinedSection(std::string_view data) {
    return decodeMapSection(kUserDefinedMagic, data);
}

std::string Locator::encode() const {
    std::map<std::string, Variant> m;
    auto putRegion = [&m](const std::string& name, const RegionHandle& h) {
        m[name + "_Offset"] = Variant::fromUInt64(h.offset);
        m[name + "_Length"] = Variant::fromUInt64(h.length);
    };
    putRegion("RootIndex", root_index);
    for (size_t i = 0; i < bloom_filters.size(); ++i) {
        putRegion("BloomFilter" + std::to_string(i), bloom_filters[i]);
    }
    putRegion("Configuration", configuration);
    putRegion("Schema", schema);
    putRegion("Statistics", statistics);
    putRegion("Compatibility", compatibility);
    putRegion("UserDefinedData", user_defined_data);
    return encodeMapSection(kLocatorMagic, m);
}

Result<Locator> Locator::decode(std::string_view data) {
    auto sec = decodeMapSection(kLocatorMagic, data);
    if (sec.hasError()) {
        return makeError(std::move(sec.error()));
    }
    const MapSectionView view(sec.value());
    auto getRegion = [&view](const std::string& name, RegionHandle* dst) -> Result<Void> {
        auto off = view.reqUInt64(name + "_Offset");
        auto len = view.reqUInt64(name + "_Length");
        if (off.hasError() || len.hasError()) {
            return makeError(StatusCode::kDataCorruption, "missing locator entry: " + name);
        }
        dst->offset = off.value();
        dst->length = len.value();
        RETURN_VOID;
    };

    Locator loc;
    if (auto r = getRegion("RootIndex", &loc.root_index); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    for (size_t i = 0;; ++i) {
        const std::string key = "BloomFilter" + std::to_string(i);
        if (!view.contains(key + "_Offset")) {
            break;
        }
        RegionHandle h;
        if (auto r = getRegion(key, &h); r.hasError()) {
            return makeError(std::move(r.error()));
        }
        loc.bloom_filters.push_back(h);
    }
    if (auto r = getRegion("Configuration", &loc.configuration); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = getRegion("Schema", &loc.schema); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = getRegion("Statistics", &loc.statistics); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = getRegion("Compatibility", &loc.compatibility); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = getRegion("UserDefinedData", &loc.user_defined_data); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    return loc;
}

std::string Tail::encode() const {
    std::string out(kTailSize, '\0');
    auto* dst = reinterpret_cast<uint8_t*>(out.data());
    encodeFixed64(dst + 0, 0ULL);
    encodeFixed64(dst + 8, locator_offset);
    encodeFixed64(dst + 16, locator_length);
    encodeFixed32(dst + 24, version);
    encodeFixed32(dst + 28, magic);
    const uint64_t csum = crc64(dst, kTailSize);
    encodeFixed64(dst + 0, csum);
    return out;
}

Result<Tail> Tail::decode(std::string_view data) {
    if (data.size() != kTailSize) {
        return makeError(StatusCode::kDataCorruption, "tail must be exactly 32 bytes");
    }
    const auto* src = reinterpret_cast<const uint8_t*>(data.data());
    Tail t;
    t.checksum = decodeFixed64(src + 0);
    t.locator_offset = decodeFixed64(src + 8);
    t.locator_length = decodeFixed64(src + 16);
    t.version = decodeFixed32(src + 24);
    t.magic = decodeFixed32(src + 28);

    if (t.magic != kTailMagic) {
        return makeError(StatusCode::kDataCorruption, "invalid SSTableV2 tail magic");
    }
    if (t.version != kFormatVersion) {
        return makeError(StatusCode::kInvalidFormat, "unsupported SSTableV2 format version");
    }

    const uint64_t zero = 0;
    uint64_t crc = crc64Update(0, &zero, sizeof(zero));
    crc = crc64Update(crc, src + 8, kTailSize - 8);
    if (crc != t.checksum) {
        return makeError(StatusCode::kDataCorruption, "tail checksum mismatch");
    }
    return t;
}

} // namespace pl::sstv2
