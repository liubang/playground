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

#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "cpp/pl/sstv2/block.h"
#include "cpp/pl/sstv2/block_cache.h"
#include "cpp/pl/sstv2/bloom_filter.h"
#include "cpp/pl/sstv2/file_system.h"
#include "cpp/pl/sstv2/metadata.h"
#include "cpp/pl/sstv2/schema.h"
#include "cpp/pl/sstv2/value_file.h"
#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

struct ReaderOptions {
    // Pluggable FileSystem backend (nullptr defaults to defaultLocalFileSystem()).
    FileSystemPtr fs;
    // Directory/URI prefix for external Value files (empty defaults to parentPath(key_file_path)).
    std::string value_dir;
    // Optional shared sharded LRU BlockCache (reduces disk I/O and decompression on hot lookups).
    std::shared_ptr<BlockCache> block_cache;
    // Verify per-row CRC-64 when Flag.C == 1 (block-level CRC-64 is always verified).
    bool verify_row_checksums{false};
    // Pin all non-leaf IndexBlocks in read-only memory at open() time (eliminates lock and
    // shared_ptr contention on intermediate index blocks under high concurrency).
    bool pin_index_blocks{true};
    // Read-ahead buffer size for sequential scans (fullScan, Iterator, verify).
    size_t scan_readahead_bytes{256 * 1024};
};

struct VerifyReport {
    uint64_t data_blocks_verified{0};
    uint64_t index_blocks_verified{0};
    uint64_t total_rows_verified{0};
    uint64_t bloom_filters_verified{0};
};

// Zero-copy value handle returned by SSTableV2Reader::getPinnable().
// For embedded values, pins the owning BlockReader and exposes a std::string_view directly into
// the block's DataTable without heap allocation or memcpy. Can be reused across calls.
class PinnableValue {
public:
    PinnableValue() = default;

    void reset() noexcept {
        type_ = DataType::kNone;
        bool_val_ = false;
        view_ = {};
        owned_bytes_.clear();
        pinned_block_.reset();
    }

    [[nodiscard]] DataType type() const noexcept { return type_; }
    [[nodiscard]] bool isNone() const noexcept { return type_ == DataType::kNone; }
    [[nodiscard]] bool asBool() const noexcept { return bool_val_; }
    // Zero-copy byte payload view (raw bytes for String/Binary, serialized payload otherwise).
    [[nodiscard]] std::string_view rawBytes() const noexcept { return view_; }
    [[nodiscard]] Result<Value> toValue() const;

private:
    friend class SSTableV2Reader;
    DataType type_{DataType::kNone};
    bool bool_val_{false};
    std::string_view view_;
    std::string owned_bytes_;
    std::shared_ptr<const BlockReader> pinned_block_;
};

// Thread-safe SSTableV2 reader supporting:
// 1. Random lookup (exact all_key / row_key versions) using resident RootIndex + BlockCache +
//    BloomFilter.
// 2. Pull-based streaming Iterator (seekToFirst, seek, seekRowKey, next, skipCurrentRowKey).
// 3. Full sequential scan with buffered read-ahead (offset 0 -> RootIndex, skipping index blocks).
// 4. Index-bounded range scan.
// 5. Column scan (reads only requested columns; 52B next-header prefetch on uncompressed blocks).
// 6. Append-only metadata/bloom-filter updates.
// 7. Single-pass structural and index integrity verification.
class SSTableV2Reader {
public:
    class Iterator {
    public:
        Iterator() = default;

        void seekToFirst();
        void seek(const std::vector<Value>& all_key);
        void seekRowKey(const std::vector<Value>& row_key);
        void next();
        // Skip all remaining versions sharing the current row_key (uses duplicate RowKey bitmap).
        void skipCurrentRowKey();

        [[nodiscard]] bool valid() const { return valid_; }
        [[nodiscard]] const Status& status() const { return status_; }
        [[nodiscard]] const UserRow& row() const { return current_row_; }

    private:
        friend class SSTableV2Reader;
        explicit Iterator(const SSTableV2Reader* reader);

        void resetError(Status err);
        void advanceToNextDataBlock();
        void loadCurrentRow();
        void loadCurrentRowFromBatch();

        const SSTableV2Reader* reader_{nullptr};
        std::shared_ptr<const BlockReader> current_block_;
        std::optional<BlockReader::DecodedDataBatch> current_batch_;
        uint64_t next_block_offset_{0};
        size_t row_idx_{0};
        bool valid_{false};
        UserRow current_row_;
        Status status_{Status::OK};
    };

    ~SSTableV2Reader() = default;

    SSTableV2Reader(const SSTableV2Reader&) = delete;
    SSTableV2Reader& operator=(const SSTableV2Reader&) = delete;

    // Open a key file with structured ReaderOptions.
    static Result<std::unique_ptr<SSTableV2Reader>> open(std::string_view key_file_path,
                                                         const ReaderOptions& options);

    // Convenience overload (local path or DFS URI; empty value_dir defaults to parent path).
    static Result<std::unique_ptr<SSTableV2Reader>> open(std::string_view key_file_path,
                                                         std::string_view value_dir = {},
                                                         FileSystemPtr fs = nullptr);

    // Create a pull-based streaming Iterator (must not outlive this reader).
    [[nodiscard]] Iterator newIterator() const { return Iterator(this); }

    // Random lookup: exact match on full all_key (returns nullopt if not found).
    Result<std::optional<UserRow>> get(const std::vector<Value>& all_key) const;

    // Fast random lookup returning only Value (avoids copying caller's all_key).
    Result<std::optional<Value>> getValue(const std::vector<Value>& all_key) const;

    // Zero-copy random lookup pinning the owning DataBlock (returns true if found).
    Result<bool> getPinnable(const std::vector<Value>& all_key, PinnableValue* out) const;

    // Random lookup: return all rows matching `row_key` (in file order, e.g. latest version first).
    Result<std::vector<UserRow>> getByRowKey(const std::vector<Value>& row_key) const;

    // Probe a specific Bloom filter by index with key subset values.
    Result<bool> mayContainByBloomFilter(size_t bf_index,
                                         const std::vector<Value>& key_subset) const;

    // Full scan: sequential read from offset 0 to RootIndex without using index.
    // Callback returns false to stop early.
    Result<Void> fullScan(const std::function<bool(const UserRow&)>& callback) const;
    Result<std::vector<UserRow>> fullScanAll() const;

    // Range scan: locate [start_all_key, end_all_key] inclusive via index,
    // then stream contiguous blocks sequentially without index lookups.
    Result<std::vector<UserRow>> scanRange(const std::vector<Value>& start_all_key,
                                           const std::vector<Value>& end_all_key) const;

    // Column scan: read only selected internal column indices across all DataBlocks.
    Result<std::vector<std::vector<Value>>> scanColumns(
        const std::vector<size_t>& col_indices) const;

    // Zero-copy block-level sequential scan exposing each DataBlock directly for vectorized /
    // columnar processing without per-row UserRow materialization.
    Result<Void> scanDataBlocks(
        const std::function<Result<bool>(const BlockReader&)>& visitor) const;

    // Precision column-I/O scan for a single integral column: skips DataTable and unrelated
    // columns on uncompressed blocks and streams contiguous uint64_t chunks without Value boxing.
    Result<Void> scanUInt64Column(
        size_t col_idx, const std::function<bool(std::span<const uint64_t>)>& callback) const;

    // Pattern-aware aggregate pushdown over a single integral column (precision column I/O on
    // uncompressed blocks + O(1) closed-form pushdown on Mode 4/5 arithmetic progressions).
    Result<PatternReader::IntegralAggregate> aggregateUInt64Column(size_t col_idx) const;

    // Single-pass verification: verifies every block's CRC, post-order index links,
    // child counts, key monotonicity, bloom filters, and metadata sections.
    Result<VerifyReport> verify() const;

    // Append updated UserDefinedData and/or BloomFilters to an existing key file.
    static Result<Void> appendMetadataUpdate(
        std::string_view key_file_path,
        const std::optional<UserDefinedData>& new_user_data,
        const std::optional<std::vector<BloomFilter>>& new_bloom_filters = std::nullopt,
        FileSystemPtr fs = nullptr,
        bool sync_on_close = false);

    [[nodiscard]] const Configuration& config() const { return config_; }
    [[nodiscard]] const InternalSchema& schema() const { return schema_; }
    [[nodiscard]] const Statistics& statistics() const { return stats_; }
    [[nodiscard]] const Compatibility& compatibility() const { return compat_; }
    [[nodiscard]] const UserDefinedData& userDefinedData() const { return user_data_; }
    [[nodiscard]] const Locator& locator() const { return locator_; }
    [[nodiscard]] const Tail& tail() const { return tail_; }
    [[nodiscard]] size_t bloomFilterCount() const { return bloom_filters_.size(); }

private:
    SSTableV2Reader(std::string key_path, std::string value_dir, ReaderOptions options);

    Result<Void> load();
    void pinIndexSubtree(const BlockReader& parent_blk, uint64_t parent_offset);
    [[nodiscard]] const BlockReader* findPinnedIndex(uint64_t offset) const noexcept;
    Result<std::string> readRegion(uint64_t offset, uint64_t length) const;
    Result<std::shared_ptr<const BlockReader>> readBlock(uint64_t offset,
                                                         uint64_t length,
                                                         bool use_cache = true) const;
    Result<UserRow> resolveUserRow(const BlockReader& block, size_t row_idx) const;
    Result<UserRow> resolveUserRowWithKey(const BlockReader& block,
                                          size_t row_idx,
                                          const std::vector<Value>& known_all_key) const;
    Result<Value> resolveValueFromMeta(const BlockReader& block,
                                       uint64_t flag,
                                       bool is_embedded,
                                       const std::string& external_filename,
                                       uint64_t offset,
                                       uint64_t length) const;

    // Buffered sequential DataBlock visitor across [start_offset, end_offset), skipping
    // IndexBlocks.
    Result<Void> visitDataBlocks(
        uint64_t start_offset,
        uint64_t end_offset,
        const std::function<Result<bool>(const BlockReader&)>& visitor) const;

    // Precision column-I/O visitor over a single integral column's PatternReader per DataBlock.
    Result<Void> visitIntegralColumnUnits(
        size_t col_idx, const std::function<Result<bool>(const PatternReader&)>& visitor) const;

    // Traverse index tree down to the leaf DataBlock handle that may contain `target_key`.
    Result<std::optional<RegionHandle>> locateLeafBlock(const std::vector<Value>& target_key,
                                                        size_t num_cols) const;

    std::string key_path_;
    ReaderOptions options_;
    FileSystemPtr fs_;
    std::shared_ptr<RandomAccessFile> key_file_;
    ValueFileReader value_reader_;
    uint64_t cache_file_id_{0};

    Tail tail_;
    Locator locator_;
    Configuration config_;
    InternalSchema schema_;
    Statistics stats_;
    Compatibility compat_;
    UserDefinedData user_data_;
    std::vector<BloomFilter> bloom_filters_;
    std::shared_ptr<const BlockReader> root_index_block_;
    // Sorted by block offset for lock-free O(log M) binary search during index traversal.
    std::vector<std::pair<uint64_t, std::unique_ptr<BlockReader>>> pinned_index_blocks_;
};

} // namespace pl::sstv2
