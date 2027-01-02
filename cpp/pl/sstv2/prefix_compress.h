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

namespace pl::sstv2 {

// Maximum prefix compression rounds supported by the 4-bit PC field in BlockHeader (0..15).
inline constexpr uint8_t kMaxPrefixCompressRounds = 15;

struct PrefixSegment {
    uint64_t offset{
        0}; // Offset relative to the start of the compressed pool (add base offset for block)
    uint64_t length{0}; // 0 indicates empty/unused segment slot
};

struct MultiPrefixCompressOptions {
    uint8_t max_rounds{0};       // 0 disables prefix compression; up to 15 rounds
    double converge_ratio{0.95}; // Stop when after_bytes / before_bytes > converge_ratio
};

struct MultiPrefixCompressResult {
    // Actual number of prefix compression rounds performed (0..15).
    // Each input item is represented by `rounds + 1` PrefixSegment slots.
    uint8_t rounds{0};
    // Deduplicated fragment pool bytes to store in the block DataTable.
    std::string pool;
    // segments[item_idx][slot], where slot in [0, rounds].
    std::vector<std::vector<PrefixSegment>> segments;
};

// Section 4.2: Multi-Round Prefix Compression.
// Deduplicates and iteratively extracts common prefixes using the LCP polyline local-minima
// partitioning algorithm. Guaranteed lossless reconstruction for arbitrary binary strings.
MultiPrefixCompressResult multiPrefixCompress(const std::vector<std::string>& items,
                                              const MultiPrefixCompressOptions& options);

// Reconstruct an original byte string from its segments and the block buffer.
// `segments` offsets are already relative to `block_data.data()`.
std::string reconstructFromSegments(std::string_view block_data,
                                    const std::vector<PrefixSegment>& segments);

// Zero-copy lexicographical comparison between a segmented string in `block_data` and `target`
// without allocating or concatenating the segments (Section 4.2 design goal).
int compareSegmentedBytes(std::string_view block_data,
                          const std::vector<PrefixSegment>& segments,
                          std::string_view target);

} // namespace pl::sstv2
