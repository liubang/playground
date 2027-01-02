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

#include "cpp/pl/sstv2/block_cache.h"

#include <algorithm>

namespace pl::sstv2 {

namespace {

constexpr size_t kInitialShardTableSize = 32;
std::atomic<uint64_t> gNextCacheUid{1};

} // namespace

BlockCache::BlockCache(size_t capacity_bytes, size_t num_shards)
    : cache_uid_(gNextCacheUid.fetch_add(1, std::memory_order_relaxed)),
      capacity_bytes_(capacity_bytes),
      registry_(std::make_shared<ReaderRegistry>()) {
    const size_t n = std::max<size_t>(1, num_shards);
    shards_.reserve(n);
    const size_t per_shard = (capacity_bytes + n - 1) / n;
    for (size_t i = 0; i < n; ++i) {
        auto s = std::make_unique<Shard>();
        s->capacity = per_shard;
        auto* init_snap = new Snapshot();
        init_snap->table.resize(kInitialShardTableSize);
        s->active_snap.store(init_snap, std::memory_order_release);
        shards_.push_back(std::move(s));
    }
}

BlockCache::~BlockCache() {
    for (auto& shard : shards_) {
        std::lock_guard<std::mutex> lock(shard->write_mu);
        delete shard->active_snap.exchange(nullptr, std::memory_order_relaxed);
        for (auto& [_, ptr] : shard->retired) {
            delete ptr;
        }
        shard->retired.clear();
    }
}

BlockCache::Shard& BlockCache::shardFor(const BlockCacheKey& key) {
    const size_t h = BlockCacheKeyHash{}(key);
    return *shards_[h % shards_.size()];
}

BlockCache::ReaderSlot* BlockCache::acquireReaderSlot() const noexcept {
    struct ThreadSlotCache {
        uint64_t uid{0};
        std::shared_ptr<ReaderRegistry> reg;
        ReaderSlot* slot{nullptr};

        void releaseCurrent() noexcept {
            if (slot != nullptr && reg != nullptr) {
                reg->retired_hits.fetch_add(slot->hits.exchange(0, std::memory_order_relaxed),
                                            std::memory_order_relaxed);
                reg->retired_misses.fetch_add(slot->misses.exchange(0, std::memory_order_relaxed),
                                              std::memory_order_relaxed);
                slot->epoch.store(kInactiveEpoch, std::memory_order_release);
                slot->in_use.store(false, std::memory_order_release);
            }
            uid = 0;
            slot = nullptr;
            reg.reset();
        }

        ~ThreadSlotCache() noexcept { releaseCurrent(); }
    };

    thread_local ThreadSlotCache tl;
    if (tl.uid == cache_uid_ && tl.slot != nullptr) {
        return tl.slot;
    }

    tl.releaseCurrent();
    for (size_t i = 0; i < kMaxReaderSlots; ++i) {
        bool expected = false;
        if (registry_->slots[i].in_use.compare_exchange_strong(
                expected, true, std::memory_order_acq_rel, std::memory_order_relaxed)) {
            size_t hw = registry_->allocated_high_water.load(std::memory_order_relaxed);
            while (hw <= i &&
                   !registry_->allocated_high_water.compare_exchange_weak(
                       hw, i + 1U, std::memory_order_release, std::memory_order_relaxed)) {
            }
            tl.uid = cache_uid_;
            tl.reg = registry_;
            tl.slot = &registry_->slots[i];
            return tl.slot;
        }
    }
    return nullptr;
}

uint64_t BlockCache::minActiveReaderEpoch() const noexcept {
    uint64_t min_ep = kInactiveEpoch;
    const size_t n = registry_->allocated_high_water.load(std::memory_order_acquire);
    for (size_t i = 0; i < n; ++i) {
        const uint64_t ep = registry_->slots[i].epoch.load(std::memory_order_acquire);
        if (ep < min_ep) {
            min_ep = ep;
        }
    }
    return min_ep;
}

void BlockCache::reclaimRetiredLocked(Shard& shard) {
    if (shard.retired.empty()) {
        return;
    }
    const uint64_t min_ep = minActiveReaderEpoch();
    size_t keep = 0;
    for (size_t i = 0; i < shard.retired.size(); ++i) {
        if (shard.retired[i].first < min_ep) {
            delete shard.retired[i].second;
        } else {
            shard.retired[keep++] = shard.retired[i];
        }
    }
    shard.retired.resize(keep);
}

std::shared_ptr<const BlockReader> BlockCache::lookup(uint64_t file_id, uint64_t block_offset) {
    if (capacity_bytes_ == 0) {
        zero_cap_misses_.fetch_add(1, std::memory_order_relaxed);
        return nullptr;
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
            return found->block;
        }
        rslot->misses.store(rslot->misses.load(std::memory_order_relaxed) + 1U,
                            std::memory_order_relaxed);
        return nullptr;
    }

    std::lock_guard<std::mutex> lock(shard.write_mu);
    const Snapshot* snap = shard.active_snap.load(std::memory_order_relaxed);
    const Slot* found = probeSnapshot(snap, key);
    if (found != nullptr) {
        found->referenced.store(true, std::memory_order_relaxed);
        fallback_hits_.fetch_add(1, std::memory_order_relaxed);
        return found->block;
    }
    fallback_misses_.fetch_add(1, std::memory_order_relaxed);
    return nullptr;
}

void BlockCache::insert(uint64_t file_id,
                        uint64_t block_offset,
                        std::shared_ptr<const BlockReader> block) {
    if (capacity_bytes_ == 0 || !block) {
        return;
    }
    const size_t charge = std::max<size_t>(1, block->memoryUsageBytes());
    const BlockCacheKey key{file_id, block_offset};
    Shard& shard = shardFor(key);
    if (charge > shard.capacity) {
        return;
    }

    std::lock_guard<std::mutex> lock(shard.write_mu);
    const Snapshot* old_snap = shard.active_snap.load(std::memory_order_relaxed);

    // Collect live entries from old_snap (excluding any old version of `key`).
    std::vector<Slot> entries;
    entries.reserve(old_snap->occupied + 1U);
    size_t new_usage = 0;
    size_t old_clock_pos = 0;
    for (size_t i = 0; i < old_snap->table.size(); ++i) {
        const size_t idx = (old_snap->clock_hand + i) & (old_snap->table.size() - 1U);
        const Slot& s = old_snap->table[idx];
        if (s.state != kSlotOccupied || s.key == key) {
            continue;
        }
        entries.push_back(s);
        new_usage += s.charge;
    }

    // Add new entry.
    Slot fresh;
    fresh.state = kSlotOccupied;
    fresh.key = key;
    fresh.block = std::move(block);
    fresh.charge = charge;
    fresh.referenced.store(true, std::memory_order_relaxed);
    entries.push_back(std::move(fresh));
    new_usage += charge;

    // CLOCK eviction over `entries` (starting at old_clock_pos) until usage <= shard.capacity.
    size_t live_count = entries.size();
    while (new_usage > shard.capacity && live_count > 0) {
        Slot& cand = entries[old_clock_pos % entries.size()];
        old_clock_pos = (old_clock_pos + 1U) % entries.size();
        if (cand.state != kSlotOccupied) {
            continue;
        }
        if (cand.referenced.load(std::memory_order_relaxed)) {
            cand.referenced.store(false, std::memory_order_relaxed);
        } else {
            new_usage -= cand.charge;
            cand.state = kSlotEmpty;
            cand.block.reset();
            --live_count;
        }
    }

    // Build clean tombstone-free flat open-addressing Snapshot (load factor <= 0.5).
    size_t new_cap = kInitialShardTableSize;
    while (live_count * 2U >= new_cap) {
        new_cap *= 2U;
    }
    auto* next_snap = new Snapshot();
    next_snap->usage = new_usage;
    next_snap->occupied = live_count;
    next_snap->clock_hand = 0;
    next_snap->table.resize(new_cap);
    const size_t mask = new_cap - 1U;
    for (auto& e : entries) {
        if (e.state != kSlotOccupied) {
            continue;
        }
        size_t idx = BlockCacheKeyHash{}(e.key) & mask;
        while (next_snap->table[idx].state == kSlotOccupied) {
            idx = (idx + 1U) & mask;
        }
        next_snap->table[idx] = std::move(e);
    }

    // Publish new snapshot, advance epoch, fence before reader-epoch scan, and reclaim retired.
    shard.active_snap.store(next_snap, std::memory_order_release);
    const uint64_t retire_ep = global_epoch_.fetch_add(1, std::memory_order_seq_cst);
    std::atomic_thread_fence(std::memory_order_seq_cst);
    shard.retired.emplace_back(retire_ep, const_cast<Snapshot*>(old_snap));
    reclaimRetiredLocked(shard);
}

void BlockCache::clear() {
    for (auto& shard : shards_) {
        std::lock_guard<std::mutex> lock(shard->write_mu);
        const Snapshot* old_snap = shard->active_snap.load(std::memory_order_relaxed);
        auto* empty_snap = new Snapshot();
        empty_snap->table.resize(kInitialShardTableSize);
        shard->active_snap.store(empty_snap, std::memory_order_release);
        const uint64_t retire_ep = global_epoch_.fetch_add(1, std::memory_order_seq_cst);
        std::atomic_thread_fence(std::memory_order_seq_cst);
        shard->retired.emplace_back(retire_ep, const_cast<Snapshot*>(old_snap));
        reclaimRetiredLocked(*shard);
    }
}

size_t BlockCache::usageBytes() const {
    size_t total = 0;
    for (const auto& shard : shards_) {
        std::lock_guard<std::mutex> lock(shard->write_mu);
        const Snapshot* snap = shard->active_snap.load(std::memory_order_relaxed);
        if (snap != nullptr) {
            total += snap->usage;
        }
    }
    return total;
}

uint64_t BlockCache::hits() const {
    uint64_t total = registry_->retired_hits.load(std::memory_order_relaxed) +
                     fallback_hits_.load(std::memory_order_relaxed);
    for (size_t i = 0; i < kMaxReaderSlots; ++i) {
        total += registry_->slots[i].hits.load(std::memory_order_relaxed);
    }
    return total;
}

uint64_t BlockCache::misses() const {
    uint64_t total = zero_cap_misses_.load(std::memory_order_relaxed) +
                     registry_->retired_misses.load(std::memory_order_relaxed) +
                     fallback_misses_.load(std::memory_order_relaxed);
    for (size_t i = 0; i < kMaxReaderSlots; ++i) {
        total += registry_->slots[i].misses.load(std::memory_order_relaxed);
    }
    return total;
}

} // namespace pl::sstv2
