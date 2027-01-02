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
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "cpp/pl/sstv2/schema.h"
#include "cpp/pl/sstv2/types.h"
#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

// Chapter 6, 7, 8 Magic codes and constants.
inline constexpr uint32_t kConfigMagic = 0x47494643U;        // "CFIG"
inline constexpr uint32_t kSchemaMagic = 0x414D4553U;        // "SEMA"
inline constexpr uint32_t kStatisticsMagic = 0x54415453U;    // "STAT"
inline constexpr uint32_t kCompatibilityMagic = 0x504D4F43U; // "COMP"
inline constexpr uint32_t kUserDefinedMagic = 0x52455355U;   // "USER"
inline constexpr uint32_t kLocatorMagic = 0x41434F4CU;       // "LOCA"
inline constexpr uint32_t kTailMagic = 0x00545353U;          // "SST\0"
inline constexpr uint32_t kFormatVersion = 2U;
inline constexpr size_t kMetadataHeaderSize = 12U; // Magic(4) + Checksum(8)
inline constexpr size_t kTailSize = 32U;

struct RegionHandle {
    uint64_t offset{0};
    uint64_t length{0};

    bool operator==(const RegionHandle&) const = default;
    [[nodiscard]] bool valid() const { return length > 0; }
};

// Generic Section 6/7 map section codec: [Magic(4B)] [Checksum(8B)] [Map<String, Variant>].
std::string encodeMapSection(uint32_t magic, const std::map<std::string, Variant>& entries);
Result<std::map<std::string, Variant>> decodeMapSection(uint32_t expected_magic,
                                                        std::string_view data);

// Section 6.1: Configuration metadata.
struct Configuration {
    uint64_t max_embedded_value_size_in_byte{128};

    uint64_t max_data_block_size_soft_limit{64 * 1024};
    uint64_t max_data_block_size_hard_limit{256 * 1024};
    uint64_t max_data_block_row_count{4096};

    uint64_t max_index_block_size_soft_limit{16 * 1024};
    uint64_t max_index_block_size_hard_limit{64 * 1024};
    uint64_t max_index_block_row_count{1024};

    // Each RowCountKey is a prefix of all_key: represented by the inclusive end index (e.g., 1 =>
    // {0,1}).
    std::vector<uint64_t> row_count_keys;
    // Each MinMaxKey is a list of all_key column indices.
    std::vector<std::vector<uint64_t>> min_max_keys;
    // Each BloomFilterKey is a list of all_key column indices.
    std::vector<std::vector<uint64_t>> bloom_filter_keys;
    // Each RowSizeKey is a list of all_key column indices.
    std::vector<std::vector<uint64_t>> row_size_keys;

    [[nodiscard]] Result<Void> validate(const InternalSchema& schema) const;
    [[nodiscard]] std::string encode() const;
    static Result<Configuration> decode(std::string_view data);
};

// Section 6.2: Schema metadata serialization.
std::string encodeSchemaSection(const InternalSchema& schema);
Result<InternalSchema> decodeSchemaSection(std::string_view data);

// Section 6.3: Statistics metadata.
struct Statistics {
    uint64_t row_count{0};
    std::vector<uint64_t> row_count_by_key;

    bool has_version_range{false};
    Version version_min{};
    Version version_max{};

    bool has_key_range{false};
    std::vector<Value> key_min;
    std::vector<Value> key_max;

    std::vector<std::vector<Value>> key_min_by_key;
    std::vector<std::vector<Value>> key_max_by_key;

    // For each RowSizeKey: map of encoded key subset -> accumulated bytes.
    std::vector<std::map<std::string, uint64_t>> row_size_by_key;

    uint64_t index_tree_height{0};

    std::vector<std::string> value_files;
    std::vector<uint64_t> per_value_file_data_size;

    uint64_t data_block_count{0};
    uint64_t data_block_size_in_byte{0};
    uint64_t index_block_count{0};
    uint64_t index_block_size_in_byte{0};

    std::string file_creation_start_time;
    std::string file_creation_end_time;
    std::string file_creator_name;
    std::string file_creator_machine_name;

    [[nodiscard]] std::string encode() const;
    static Result<Statistics> decode(std::string_view data);
};

// Section 6.4: Compatibility metadata.
struct Compatibility {
    std::map<std::string, Variant> entries;

    static Compatibility captureCurrentPlatform();
    [[nodiscard]] Result<Void> verifyMatchesCurrentPlatform() const;
    [[nodiscard]] std::string encode() const;
    static Result<Compatibility> decode(std::string_view data);
};

// Section 6.5: User-defined metadata.
using UserDefinedData = std::map<std::string, Variant>;
std::string encodeUserDefinedSection(const UserDefinedData& data);
Result<UserDefinedData> decodeUserDefinedSection(std::string_view data);

// Chapter 7: Locator.
struct Locator {
    RegionHandle root_index;
    std::vector<RegionHandle> bloom_filters;
    RegionHandle configuration;
    RegionHandle schema;
    RegionHandle statistics;
    RegionHandle compatibility;
    RegionHandle user_defined_data;

    [[nodiscard]] std::string encode() const;
    static Result<Locator> decode(std::string_view data);
};

// Chapter 8: Tail (fixed 32 bytes at end of key file).
struct Tail {
    uint64_t checksum{0};
    uint64_t locator_offset{0};
    uint64_t locator_length{0};
    uint32_t version{kFormatVersion};
    uint32_t magic{kTailMagic};

    [[nodiscard]] std::string encode() const;
    static Result<Tail> decode(std::string_view data);
};

} // namespace pl::sstv2
