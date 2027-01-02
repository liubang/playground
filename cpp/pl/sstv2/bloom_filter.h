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

#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

#include "cpp/pl/sstv2/types.h"
#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

// Chapter 5: Bloom filter header constants.
inline constexpr uint32_t kBloomFilterMagic = 0x4D4F4C42U; // "BLOM" little-endian
inline constexpr uint32_t kBloomFilterVersion = 1U;
inline constexpr size_t kBloomFilterHeaderSize = 36U;

// Hash a subset of key values deterministically for BloomFilter insertion/lookup.
uint64_t hashKeyValues(const std::vector<Value>& key_values, uint64_t seed);

class BloomFilter {
public:
    BloomFilter() = default;

    // Build a BloomFilter sized for `expected_items` with target false-positive rate `fp_rate`.
    static BloomFilter create(size_t expected_items, double fp_rate = 0.01);

    // Build from a pre-collected list of distinct key hashes (optimal sizing).
    static BloomFilter buildFromHashes(const std::vector<std::pair<uint64_t, uint64_t>>& hashes,
                                       double fp_rate = 0.01);

    void add(const std::vector<Value>& key_values);
    [[nodiscard]] bool mayContain(const std::vector<Value>& key_values) const;

    // Direct 128-bit double-hash helpers (zero-allocation streaming XXH64).
    static std::pair<uint64_t, uint64_t> computeHashPair(const std::vector<Value>& key_values);
    static std::pair<uint64_t, uint64_t> computeHashPairSubset(
        const std::vector<Value>& all_key, const std::vector<uint64_t>& indices);
    void addHashPair(uint64_t h1, uint64_t h2);
    [[nodiscard]] bool mayContainHashPair(uint64_t h1, uint64_t h2) const;
    [[nodiscard]] bool mayContainSubset(const std::vector<Value>& all_key,
                                        const std::vector<uint64_t>& indices) const;

    // Serialize/deserialize per Chapter 5 Figure 46.
    [[nodiscard]] std::string encode() const;
    static Result<BloomFilter> decode(std::string_view data);

    [[nodiscard]] uint32_t version() const { return version_; }
    [[nodiscard]] uint32_t numHashes() const { return num_hashes_; }
    [[nodiscard]] uint64_t numBits() const { return num_bits_; }
    [[nodiscard]] uint64_t rowCount() const { return row_count_; }

private:
    uint32_t version_{kBloomFilterVersion};
    uint32_t num_hashes_{0};
    uint64_t num_bits_{0};
    uint64_t row_count_{0};
    std::vector<uint8_t> bits_;
};

} // namespace pl::sstv2
