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

#include "cpp/pl/sstv2/prefix_compress.h"

#include <algorithm>
#include <cstring>
#include <unordered_map>

namespace pl::sstv2 {

namespace {

size_t commonPrefixLength(std::string_view a, std::string_view b) {
    const size_t n = std::min(a.size(), b.size());
    size_t i = 0;
    while (i < n && a[i] == b[i]) {
        ++i;
    }
    return i;
}

// Section 4.2.1: Partition sorted unique strings using LCP polyline local minima and zeros.
// Footnote 9: If a flat local minimum has multiple equal points, pick the last one as boundary.
std::vector<std::pair<size_t, size_t>> partitionByLcp(const std::vector<std::string>& sorted) {
    const size_t m = sorted.size();
    std::vector<std::pair<size_t, size_t>> groups;
    if (m == 0) {
        return groups;
    }
    if (m == 1) {
        groups.emplace_back(0, 1);
        return groups;
    }

    std::vector<size_t> lcp(m, 0);
    for (size_t i = 1; i < m; ++i) {
        lcp[i] = commonPrefixLength(sorted[i - 1], sorted[i]);
    }

    std::vector<size_t> boundaries;
    boundaries.push_back(0);

    size_t i = 1;
    while (i < m) {
        if (lcp[i] == 0) {
            boundaries.push_back(i);
            ++i;
            continue;
        }
        // Look for local minimum: previous was strictly greater (or declining), then plateau, then
        // strictly rises.
        if (i >= 2 && lcp[i] < lcp[i - 1]) {
            size_t j = i;
            while (j + 1 < m && lcp[j + 1] == lcp[i]) {
                ++j;
            }
            if (j + 1 < m && lcp[j + 1] > lcp[i]) {
                // Local minimum (or flat bottom); pick last point `j` as next group's start.
                boundaries.push_back(j);
                i = j + 1;
                continue;
            }
        }
        ++i;
    }

    for (size_t b = 0; b < boundaries.size(); ++b) {
        const size_t start = boundaries[b];
        const size_t end = (b + 1 < boundaries.size()) ? boundaries[b + 1] : m;
        if (start < end) {
            groups.emplace_back(start, end);
        }
    }
    return groups;
}

struct SplitEntry {
    size_t rep_index{0};
    size_t matched_len{0};
    std::string remainder;
};

struct RoundSplit {
    // Pool strings committed in this round (sorted unique).
    std::vector<std::string> first_half;
    // Map each input string to (index in first_half, prefix_len, remainder).
    std::unordered_map<std::string, SplitEntry> mapping;
    // Remaining non-empty unique strings for next round.
    std::vector<std::string> second_half;
    size_t total_bytes{0};
};

RoundSplit runSingleRound(const std::vector<std::string>& sorted_unique) {
    RoundSplit split;
    auto groups = partitionByLcp(sorted_unique);

    std::unordered_map<std::string, size_t> first_index;
    std::unordered_map<std::string, bool> second_set;

    auto internFirst = [&](const std::string& s) -> size_t {
        auto [it, inserted] = first_index.emplace(s, split.first_half.size());
        if (inserted) {
            split.first_half.push_back(s);
            split.total_bytes += s.size();
        }
        return it->second;
    };

    for (const auto& [start, end] : groups) {
        if (end - start == 1) {
            const std::string& s = sorted_unique[start];
            const size_t idx = internFirst(s);
            split.mapping.emplace(s, SplitEntry{idx, s.size(), {}});
            continue;
        }

        // Take the longest LCP between adjacent elements in this group as representative prefix.
        size_t best_lcp = 0;
        size_t best_idx = start + 1;
        for (size_t i = start + 1; i < end; ++i) {
            const size_t l = commonPrefixLength(sorted_unique[i - 1], sorted_unique[i]);
            if (l > best_lcp) {
                best_lcp = l;
                best_idx = i;
            }
        }

        if (best_lcp == 0) {
            for (size_t i = start; i < end; ++i) {
                const std::string& s = sorted_unique[i];
                const size_t idx = internFirst(s);
                split.mapping.emplace(s, SplitEntry{idx, s.size(), {}});
            }
            continue;
        }

        const std::string rep = sorted_unique[best_idx].substr(0, best_lcp);
        const size_t rep_idx = internFirst(rep);

        for (size_t i = start; i < end; ++i) {
            const std::string& s = sorted_unique[i];
            const size_t matched = commonPrefixLength(s, rep);
            if (matched == 0) {
                const size_t idx = internFirst(s);
                split.mapping.emplace(s, SplitEntry{idx, s.size(), {}});
            } else {
                std::string rem = s.substr(matched);
                if (!rem.empty()) {
                    second_set[rem] = true;
                }
                split.mapping.emplace(s, SplitEntry{rep_idx, matched, std::move(rem)});
            }
        }
    }

    split.second_half.reserve(second_set.size());
    for (const auto& [s, _] : second_set) {
        split.second_half.push_back(s);
        split.total_bytes += s.size();
    }
    std::sort(split.second_half.begin(), split.second_half.end());
    return split;
}

} // namespace

MultiPrefixCompressResult multiPrefixCompress(const std::vector<std::string>& items,
                                              const MultiPrefixCompressOptions& options) {
    MultiPrefixCompressResult res;
    const uint8_t max_rounds = std::min(options.max_rounds, kMaxPrefixCompressRounds);

    // Collect sorted unique non-empty strings.
    std::vector<std::string> current;
    current.reserve(items.size());
    for (const auto& s : items) {
        if (!s.empty()) {
            current.push_back(s);
        }
    }
    std::sort(current.begin(), current.end());
    current.erase(std::unique(current.begin(), current.end()), current.end());

    // Track per-round mapping so we can emit exact fragment chains for every input item.
    struct CommittedRound {
        std::vector<std::string> reps;
        std::unordered_map<std::string, SplitEntry> mapping;
    };
    std::vector<CommittedRound> committed_rounds;
    std::vector<std::string> committed_pool_entries;

    size_t prev_bytes = 0;
    for (const auto& s : current) {
        prev_bytes += s.size();
    }

    for (uint8_t r = 0; r < max_rounds && current.size() > 1; ++r) {
        RoundSplit split = runSingleRound(current);
        if (split.second_half.empty() && split.total_bytes >= prev_bytes) {
            break;
        }
        // Check convergence ratio: stop if compression did not shrink sufficiently.
        if (prev_bytes > 0 &&
            static_cast<double>(split.total_bytes) / static_cast<double>(prev_bytes) >
                options.converge_ratio) {
            break;
        }

        committed_pool_entries.insert(
            committed_pool_entries.end(), split.first_half.begin(), split.first_half.end());
        committed_rounds.push_back(
            CommittedRound{std::move(split.first_half), std::move(split.mapping)});
        current = std::move(split.second_half);

        prev_bytes = 0;
        for (const auto& s : current) {
            prev_bytes += s.size();
        }
        if (current.empty()) {
            break;
        }
    }

    // Remaining `current` entries go into the final pool.
    committed_pool_entries.insert(committed_pool_entries.end(), current.begin(), current.end());

    // Deduplicate final pool entries while keeping deterministic order.
    std::unordered_map<std::string, uint64_t> pool_offsets;
    for (const auto& entry : committed_pool_entries) {
        if (entry.empty()) {
            continue;
        }
        if (pool_offsets.find(entry) == pool_offsets.end()) {
            const uint64_t off = res.pool.size();
            pool_offsets.emplace(entry, off);
            res.pool.append(entry);
        }
    }

    res.rounds = static_cast<uint8_t>(committed_rounds.size());
    const size_t num_slots = static_cast<size_t>(res.rounds) + 1U;
    res.segments.resize(items.size(), std::vector<PrefixSegment>(num_slots));

    for (size_t i = 0; i < items.size(); ++i) {
        std::string cur = items[i];
        size_t slot = 0;
        for (size_t r = 0; r < committed_rounds.size() && !cur.empty(); ++r) {
            auto it = committed_rounds[r].mapping.find(cur);
            if (it == committed_rounds[r].mapping.end()) {
                break;
            }
            const SplitEntry& entry = it->second;
            const std::string& rep = committed_rounds[r].reps[entry.rep_index];
            res.segments[i][slot] = PrefixSegment{pool_offsets.at(rep), entry.matched_len};
            ++slot;
            cur = entry.remainder;
        }
        if (!cur.empty()) {
            res.segments[i][slot] = PrefixSegment{pool_offsets.at(cur), cur.size()};
        }
    }
    return res;
}

std::string reconstructFromSegments(std::string_view block_data,
                                    const std::vector<PrefixSegment>& segments) {
    size_t total = 0;
    for (const auto& seg : segments) {
        total += static_cast<size_t>(seg.length);
    }
    std::string out;
    out.reserve(total);
    for (const auto& seg : segments) {
        if (seg.length == 0) {
            continue;
        }
        out.append(
            block_data.substr(static_cast<size_t>(seg.offset), static_cast<size_t>(seg.length)));
    }
    return out;
}

int compareSegmentedBytes(std::string_view block_data,
                          const std::vector<PrefixSegment>& segments,
                          std::string_view target) {
    size_t target_pos = 0;
    for (const auto& seg : segments) {
        if (seg.length == 0) {
            continue;
        }
        const std::string_view chunk =
            block_data.substr(static_cast<size_t>(seg.offset), static_cast<size_t>(seg.length));
        const size_t rem_target = target.size() - target_pos;
        const size_t cmp_len = std::min(chunk.size(), rem_target);
        if (cmp_len > 0) {
            const int c = std::memcmp(chunk.data(), target.data() + target_pos, cmp_len);
            if (c != 0) {
                return c < 0 ? -1 : 1;
            }
        }
        target_pos += cmp_len;
        if (chunk.size() > rem_target) {
            // Segmented string has extra bytes beyond target.
            return 1;
        }
    }
    if (target_pos < target.size()) {
        return -1;
    }
    return 0;
}

} // namespace pl::sstv2
