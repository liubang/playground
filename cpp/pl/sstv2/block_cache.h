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

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <mutex>
#include <utility>
#include <vector>

#include "cpp/pl/sstv2/block.h"

namespace pl::sstv2 {

struct BlockCacheKey {
    uint64_t file_id{0};
    uint64_t block_offset{0};

    bool operator==(const BlockCacheKey&) const = default;
};

struct BlockCacheKeyHash {
    size_t operator()(const BlockCacheKey& k) const noexcept {
        uint64_t h = k.file_id * 0x9E3779B97F4A7C15ULL;
        h ^= k.block_offset + 0x9E3779B97F4A7C15ULL + (h << 6) + (h >> 2);
        return static_cast<size_t>(h);
    }
};

// Sharded lock-free-read Epoch-RCU CLOCK cache holding decoded BlockReader instances.
// Lookups never acquire a mutex and avoid shared_ptr refcount contention via lookupWith().
class BlockCache {
public:
    explicit BlockCache(size_t capacity_bytes, size_t num_shards = 64);
    ~BlockCache();

    BlockCache(const BlockCache&) = delete;
    BlockCache& operator=(const BlockCache&) = delete;

    [[nodiscard]] uint64_t allocateFileId() {
        return next_file_id_.fetch_add(1, std::memory_order_relaxed);
    }

    [[nodiscard]] std::shared_ptr<const BlockReader> lookup(uint64_t file_id,
                                                            uint64_t block_offset);

    // Zero-lock, zero-shared_ptr-refcount lookup executing `fn(const BlockReader&)` while the
    // Epoch-RCU guard pins the shard snapshot in memory. Returns true on cache hit.
    template <typename Fn> bool lookupWith(uint64_t file_id, uint64_t block_offset, Fn&& fn) {
        if (capacity_bytes_ == 0) {
            zero_cap_misses_.fetch_add(1, std::memory_order_relaxed);
            return false;
        }
        const BlockCacheKey key{file_id, block_offset};
        Shard& shard = shardFor(key);
        ReaderSlot* rslot = acquireReaderSlot();
        if (rslot != nullptr) {
            EpochGuard guard(rslot, global_epoch_.load(std::memory_order_relaxed));
            const Snapshot* snap = shard.active_snap.load(std::memory_order_acquire);
            const Slot* found = probeSnapshot(snap, key);
            if (found != nullptr) {
                if (!found->referenced.load(std::memory_order_relaxed)) {
                    found->referenced.store(true, std::memory_order_relaxed);
                }
                rslot->hits.store(rslot->hits.load(std::memory_order_relaxed) + 1U,
                                  std::memory_order_relaxed);
                fn(*found->block);
                return true;
            }
            rslot->misses.store(rslot->misses.load(std::memory_order_relaxed) + 1U,
                                std::memory_order_relaxed);
            return false;
        }

        // Fallback when concurrent reader threads exceed kMaxReaderSlots.
        std::lock_guard<std::mutex> lock(shard.write_mu);
        const Snapshot* snap = shard.active_snap.load(std::memory_order_relaxed);
        const Slot* found = probeSnapshot(snap, key);
        if (found != nullptr) {
            found->referenced.store(true, std::memory_order_relaxed);
            fallback_hits_.fetch_add(1, std::memory_order_relaxed);
            fn(*found->block);
            return true;
        }
        fallback_misses_.fetch_add(1, std::memory_order_relaxed);
        return false;
    }

    void insert(uint64_t file_id, uint64_t block_offset, std::shared_ptr<const BlockReader> block);

    void clear();

    [[nodiscard]] size_t capacityBytes() const { return capacity_bytes_; }
    [[nodiscard]] size_t usageBytes() const;
    [[nodiscard]] uint64_t hits() const;
    [[nodiscard]] uint64_t misses() const;

private:
    static constexpr uint8_t kSlotEmpty = 0;
    static constexpr uint8_t kSlotOccupied = 1;
    static constexpr size_t kMaxReaderSlots = 128;
    static constexpr uint64_t kInactiveEpoch = std::numeric_limits<uint64_t>::max();

    struct Slot {
        uint8_t state{kSlotEmpty};
        BlockCacheKey key{};
        std::shared_ptr<const BlockReader> block;
        size_t charge{0};
        mutable std::atomic<bool> referenced{false};

        Slot() = default;
        Slot(const Slot& o)
            : state(o.state),
              key(o.key),
              block(o.block),
              charge(o.charge),
              referenced(o.referenced.load(std::memory_order_relaxed)) {}
        Slot& operator=(const Slot& o) {
            if (this != &o) {
                state = o.state;
                key = o.key;
                block = o.block;
                charge = o.charge;
                referenced.store(o.referenced.load(std::memory_order_relaxed),
                                 std::memory_order_relaxed);
            }
            return *this;
        }
    };

    struct Snapshot {
        size_t usage{0};
        size_t occupied{0};
        size_t clock_hand{0};
        std::vector<Slot> table;
    };

    struct alignas(64) ReaderSlot {
        std::atomic<bool> in_use{false};
        std::atomic<uint64_t> epoch{kInactiveEpoch};
        std::atomic<uint64_t> hits{0};
        std::atomic<uint64_t> misses{0};
    };

    struct ReaderRegistry {
        std::array<ReaderSlot, kMaxReaderSlots> slots;
        std::atomic<size_t> allocated_high_water{0};
        std::atomic<uint64_t> retired_hits{0};
        std::atomic<uint64_t> retired_misses{0};
    };

    struct EpochGuard {
        ReaderSlot* slot;
        EpochGuard(ReaderSlot* s, uint64_t ep) noexcept : slot(s) {
            slot->epoch.store(ep, std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_seq_cst);
        }
        ~EpochGuard() noexcept { slot->epoch.store(kInactiveEpoch, std::memory_order_release); }
        EpochGuard(const EpochGuard&) = delete;
        EpochGuard& operator=(const EpochGuard&) = delete;
    };

    struct alignas(64) Shard {
        std::atomic<const Snapshot*> active_snap{nullptr};
        mutable std::mutex write_mu;
        size_t capacity{0};
        std::vector<std::pair<uint64_t, Snapshot*>> retired;
    };

    static const Slot* probeSnapshot(const Snapshot* snap, const BlockCacheKey& key) noexcept {
        if (snap == nullptr || snap->table.empty()) {
            return nullptr;
        }
        const size_t mask = snap->table.size() - 1U;
        size_t idx = BlockCacheKeyHash{}(key)&mask;
        for (size_t probe = 0; probe <= mask; ++probe) {
            const Slot& s = snap->table[idx];
            if (s.state == kSlotEmpty) {
                return nullptr;
            }
            if (s.key == key) {
                return &s;
            }
            idx = (idx + 1U) & mask;
        }
        return nullptr;
    }

    Shard& shardFor(const BlockCacheKey& key);
    ReaderSlot* acquireReaderSlot() const noexcept;
    [[nodiscard]] uint64_t minActiveReaderEpoch() const noexcept;
    void reclaimRetiredLocked(Shard& shard);

    uint64_t cache_uid_{0};
    size_t capacity_bytes_{0};
    std::vector<std::unique_ptr<Shard>> shards_;
    std::shared_ptr<ReaderRegistry> registry_;
    std::atomic<uint64_t> global_epoch_{0};
    std::atomic<uint64_t> next_file_id_{1};
    std::atomic<uint64_t> zero_cap_misses_{0};
    std::atomic<uint64_t> fallback_hits_{0};
    std::atomic<uint64_t> fallback_misses_{0};
};

inline std::shared_ptr<BlockCache> createBlockCache(size_t capacity_bytes, size_t num_shards = 64) {
    return std::make_shared<BlockCache>(capacity_bytes, num_shards);
}

} // namespace pl::sstv2
