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

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

#include "cpp/pl/sstv2/compression.h"
#include "cpp/pl/sstv2/pattern.h"
#include "cpp/pl/sstv2/prefix_compress.h"
#include "cpp/pl/sstv2/schema.h"
#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

// Section 4.1.1: Block magic codes and fixed 52-byte header.
inline constexpr uint32_t kDataBlockMagic = 0x4B425444U;  // "DTBK"
inline constexpr uint32_t kIndexBlockMagic = 0x4B425849U; // "IXBK"
inline constexpr uint32_t kRootIndexMagic = 0x544F4F52U;  // "ROOT"
inline constexpr size_t kBlockHeaderSize = 52U;

enum class BlockKind : uint8_t {
    kData = 0,
    kIndex = 1,
    kRootIndex = 2,
};

struct BlockHeader {
    uint32_t magic{kDataBlockMagic};
    uint64_t flags{0};
    uint64_t row_count{0};
    uint64_t offset_table_pos{0};
    uint64_t uncompressed_length{0};
    uint64_t compressed_length{0}; // Must be 0 when compression == kNone
    uint64_t checksum{0};

    // Flag bit accessors (Figure 29):
    // bit 0     : PS (Pattern Storage)
    // bit 1     : RK (Duplicate RowKey Bitmap)
    // bits 4..7 : PC (Prefix Compression rounds 0..15)
    // bits 8..15: C  (Compression algorithm ID 0..255)
    [[nodiscard]] bool patternStorage() const { return (flags & 1ULL) != 0ULL; }
    [[nodiscard]] bool hasRowKeyBitmap() const { return (flags & (1ULL << 1)) != 0ULL; }
    [[nodiscard]] uint8_t prefixCompressRounds() const {
        return static_cast<uint8_t>((flags >> 4) & 0xFULL);
    }
    [[nodiscard]] CompressionType compression() const {
        return static_cast<CompressionType>((flags >> 8) & 0xFFULL);
    }

    static uint64_t makeFlags(bool pattern_storage,
                              bool rk_bitmap,
                              uint8_t prefix_rounds,
                              CompressionType comp) {
        uint64_t f = 0;
        if (pattern_storage) {
            f |= 1ULL;
        }
        if (rk_bitmap) {
            f |= (1ULL << 1);
        }
        f |= (static_cast<uint64_t>(prefix_rounds & 0xFU) << 4);
        f |= (static_cast<uint64_t>(static_cast<uint8_t>(comp)) << 8);
        return f;
    }

    [[nodiscard]] BlockKind kind() const {
        if (magic == kIndexBlockMagic) {
            return BlockKind::kIndex;
        }
        if (magic == kRootIndexMagic) {
            return BlockKind::kRootIndex;
        }
        return BlockKind::kData;
    }

    // Actual on-disk length of the entire block (header + payload).
    [[nodiscard]] uint64_t diskLength() const {
        return compression() == CompressionType::kNone ? uncompressed_length : compressed_length;
    }

    void encode(uint8_t* dst) const;
    static Result<BlockHeader> decode(std::string_view data);
};

struct BlockBuildOptions {
    bool enable_pattern_storage{true};
    bool enable_rk_bitmap{true};
    uint8_t max_prefix_compress_rounds{0}; // 0..15
    double prefix_converge_ratio{0.95};
    CompressionType compression{CompressionType::kNone};
    int zstd_level{3};
    size_t pfor_group_size{128};
};

// Pending row fed into BlockBuilder (either DataBlock row or IndexBlock row).
struct BlockInputRow {
    InternalRow internal;
    // When internal.filename == "@1", this holds the user Value to embed in DataTable.
    std::optional<Value> embedded_value;
};

// Fast estimated uncompressed byte contribution of a single BlockInputRow.
size_t estimateBlockRowSize(const BlockInputRow& row);

// Builds a DataBlock, IndexBlock, or RootIndexBlock per Section 4.1, 4.3, 4.5.
class BlockBuilder {
public:
    BlockBuilder(const InternalSchema* schema, BlockKind kind, BlockBuildOptions options);

    // Zero-copy static encoder operating directly over a span of pending rows.
    static Result<std::string> encode(const InternalSchema& schema,
                                      BlockKind kind,
                                      const BlockBuildOptions& options,
                                      std::span<const BlockInputRow> rows);

    void addRow(BlockInputRow row);
    [[nodiscard]] size_t rowCount() const { return rows_.size(); }
    [[nodiscard]] bool empty() const { return rows_.empty(); }

    // Fast estimated uncompressed byte size (used with SoftLimit before full encode).
    [[nodiscard]] size_t estimatedByteSize() const { return estimated_bytes_; }

    // Finalize and return the complete encoded block bytes (including 52-byte header).
    Result<std::string> finish();

    // Access last added row's all_key (for index propagation).
    [[nodiscard]] const std::vector<Value>& lastAllKey() const {
        return rows_.back().internal.all_key;
    }

    void reset();

private:
    const InternalSchema* schema_;
    BlockKind kind_;
    BlockBuildOptions options_;
    std::vector<BlockInputRow> rows_;
    size_t estimated_bytes_{kBlockHeaderSize};
};

// Zero-decompression random-access reader for DataBlock / IndexBlock / RootIndexBlock.
class BlockReader {
public:
    struct IndexTarget {
        DataType child_type{DataType::kNone};
        uint64_t offset{0};
        uint64_t length{0};
    };

    struct RowValueMeta {
        uint64_t flag{0};
        bool is_embedded{true};
        uint64_t offset{0};
        uint64_t length{0};
        uint64_t checksum{0};
        // Populated only when !is_embedded.
        std::string external_filename;
    };

    // Columnar batch representation of all rows in a DataBlock (O(N) sequential decode).
    struct DecodedDataBatch {
        size_t row_count{0};
        // key_cols[col_idx][row_idx] for col_idx in [0, allKeyCount()).
        std::vector<std::vector<Value>> key_cols;
        std::vector<uint64_t> flags;
        std::vector<uint64_t> offsets;
        std::vector<uint64_t> lengths;
        std::vector<uint64_t> checksums;
        std::vector<uint8_t> is_embedded;
        // Only populated at indices where is_embedded[r] == 0.
        std::vector<std::string> external_filenames;
    };

    BlockReader() = default;

    // Parse & verify block (decompresses payload if block-level compression is enabled,
    // verifies 64-bit CRC, opens per-column PatternReaders lazily).
    static Result<BlockReader> open(const InternalSchema* schema, std::string raw_block);

    // Zero-copy open over a memory-mapped or externally pinned byte slice (for uncompressed blocks,
    // holds `owner` alive without copying `raw_block`).
    static Result<BlockReader> openBorrowed(const InternalSchema* schema,
                                            std::shared_ptr<const void> owner,
                                            std::string_view raw_block);

    [[nodiscard]] const BlockHeader& header() const { return header_; }
    [[nodiscard]] size_t rowCount() const { return static_cast<size_t>(header_.row_count); }

    // Read a single cell at (col_idx, row_idx).
    [[nodiscard]] Result<Value> getCell(size_t col_idx, size_t row_idx) const;

    // Read full internal row at `row_idx`.
    [[nodiscard]] Result<InternalRow> getInternalRow(size_t row_idx) const;

    // Zero-allocation index target lookup (reads only flag, offset, length columns).
    [[nodiscard]] Result<IndexTarget> getIndexTarget(size_t row_idx) const;

    // Fast value metadata lookup for a DataBlock row (zero filename allocation for embedded rows).
    [[nodiscard]] Result<RowValueMeta> getRowValueMeta(size_t row_idx) const;

    // Decode all columns of a DataBlock in one O(N) sequential pass (eliminates per-row Mode 1
    // checkpoint rescanning and PFOR exception binary searches during full scans).
    [[nodiscard]] Result<DecodedDataBatch> decodeDataBatch() const;

    // Decode a single integral column directly into a contiguous uint64_t array (zero Variant/Value
    // overhead for analytical scans).
    [[nodiscard]] Result<std::vector<uint64_t>> decodeUInt64Column(size_t col_idx) const;

    // Access the PatternReader for an arithmetic column (for zero-copy aggregate pushdown).
    [[nodiscard]] Result<const PatternReader*> getPatternReader(size_t col_idx) const;

    // Zero-copy raw view into embedded DataTable payload bytes.
    [[nodiscard]] Result<std::string_view> getEmbeddedRawBytes(uint64_t offset,
                                                               uint64_t length) const;

    // Decode embedded user value stored in DataTable at (offset, length) with DataType `dt`.
    [[nodiscard]] Result<Value> getEmbeddedValue(DataType dt,
                                                 uint64_t offset,
                                                 uint64_t length) const;

    // Zero-copy comparison between row `row_idx`'s key prefix [0..num_cols) and `target`.
    [[nodiscard]] Result<int> compareKeyAt(size_t row_idx,
                                           const std::vector<Value>& target,
                                           size_t num_cols) const;

    // Binary search for the first row whose key prefix [0..num_cols) >= target.
    [[nodiscard]] Result<size_t> lowerBoundKeyPrefix(const std::vector<Value>& target,
                                                     size_t num_cols) const;

    // Binary search for the first row whose all_key >= target_all_key (returns rowCount() if none).
    [[nodiscard]] Result<size_t> lowerBoundAllKey(const std::vector<Value>& target_all_key) const;

    // Binary search for exact match of all_key.
    [[nodiscard]] Result<std::optional<size_t>> findExactAllKey(
        const std::vector<Value>& target_all_key) const;

    // Binary search for the first row whose row_key >= target_row_key.
    [[nodiscard]] Result<size_t> lowerBoundRowKey(const std::vector<Value>& target_row_key) const;

    // Duplicate RowKey bitmap helper (Section 4.1.4): returns index of next row with a
    // different row_key (or rowCount() if none).
    [[nodiscard]] size_t nextDistinctRowKey(size_t row_idx) const;

    // Offset table access and approximate in-memory footprint (for BlockCache accounting).
    [[nodiscard]] const std::vector<uint64_t>& unitOffsets() const { return unit_offsets_; }
    [[nodiscard]] uint64_t rkBitmapOffset() const { return rk_bitmap_offset_; }
    [[nodiscard]] size_t memoryUsageBytes() const {
        const size_t data_mem =
            borrowed_owner_ ? borrowed_view_.size() : uncompressed_block_.capacity();
        return sizeof(BlockReader) + data_mem + unit_offsets_.capacity() * sizeof(uint64_t) +
               column_count_ * sizeof(LazyColumn);
    }

    // Decode only a single column unit directly from raw offset table + column slice + data table
    // (used by ColumnScanner for uncompressed blocks, Section 4.1.5).
    static Result<std::vector<uint64_t>> decodeOffsetTable(std::string_view offset_table_bytes,
                                                           size_t expected_entries);
    static Result<std::vector<Value>> decodeSingleColumn(DataType col_type,
                                                         uint64_t row_count,
                                                         std::string_view unit_bytes,
                                                         std::string_view data_table_with_header);

private:
    using ColumnReaderVariant = std::variant<PatternReader, CompoundPatternReader>;

    struct LazyColumn {
        // 0 = uninitialized, 1 = initializing, 2 = ready
        mutable std::atomic<uint8_t> state{0};
        mutable Status error{Status::OK};
        mutable ColumnReaderVariant reader;
    };

    [[nodiscard]] Result<const ColumnReaderVariant*> ensureColumn(size_t col_idx) const;
    [[nodiscard]] Result<int> compareKeyAtRange(size_t row_idx,
                                                const std::vector<Value>& target,
                                                size_t start_col,
                                                size_t end_col) const;

    [[nodiscard]] std::string_view blockView() const noexcept {
        return borrowed_owner_ ? borrowed_view_ : std::string_view(uncompressed_block_);
    }

    static Result<BlockReader> finishOpen(BlockReader reader);

    const InternalSchema* schema_{nullptr};
    BlockHeader header_;
    // Owns the uncompressed block bytes (empty when borrowing an uncompressed mmap slice).
    std::string uncompressed_block_;
    std::shared_ptr<const void> borrowed_owner_;
    std::string_view borrowed_view_;
    std::vector<uint64_t> unit_offsets_;
    uint64_t rk_bitmap_offset_{0};
    uint64_t col_area_end_{0};
    size_t column_count_{0};
    std::unique_ptr<LazyColumn[]> lazy_columns_;
};

} // namespace pl::sstv2
