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

#include <map>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "cpp/pl/sstv2/block.h"
#include "cpp/pl/sstv2/bloom_filter.h"
#include "cpp/pl/sstv2/file_system.h"
#include "cpp/pl/sstv2/metadata.h"
#include "cpp/pl/sstv2/schema.h"
#include "cpp/pl/sstv2/value_file.h"
#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

struct WriterOptions {
    Configuration config;
    BlockBuildOptions data_block_options;
    BlockBuildOptions index_block_options;

    bool enable_row_checksum{false};
    double bloom_filter_fp_rate{0.01};

    // Pluggable FileSystem backend (nullptr defaults to defaultLocalFileSystem()).
    FileSystemPtr fs;
    bool sync_on_close{false};

    // Background worker threads for parallel DataBlock encoding/compression (0 = synchronous).
    size_t encode_threads{0};

    // Optional external ValueFileWriter (for many-to-many Key-to-Value file sharing).
    // If null, SSTableV2Writer auto-creates a ValueFileWriter next to the key file.
    ValueFileWriter* external_value_writer{nullptr};
    uint64_t auto_value_file_max_size{0}; // 0 = single value file

    std::string creator_name{"sstv2_writer"};
    UserDefinedData user_defined_data;
};

class SSTableV2Writer {
public:
    ~SSTableV2Writer();

    SSTableV2Writer(const SSTableV2Writer&) = delete;
    SSTableV2Writer& operator=(const SSTableV2Writer&) = delete;

    // Create a new SSTableV2 writer writing key data to `key_file_path` (local path or DFS URI).
    static Result<std::unique_ptr<SSTableV2Writer>> create(std::string_view key_file_path,
                                                           const ExternalSchema& external_schema,
                                                           const WriterOptions& options = {});

    // Add a row in strictly ascending `all_key` order (no duplicate all_key allowed).
    Result<Void> add(const UserRow& row);
    Result<Void> add(UserRow&& row);

    // Finalize blocks, post-order index tree, bloom filters, metadata, locator, and 32-byte tail.
    Result<Statistics> finish();

    [[nodiscard]] const InternalSchema& internalSchema() const { return schema_; }
    [[nodiscard]] const Statistics& statistics() const { return stats_; }

private:
    struct IndexLevelState {
        std::vector<BlockInputRow> pending_rows;
        std::vector<uint64_t> pending_heights; // Subtree height of each pending child
        size_t estimated_bytes{kBlockHeaderSize};

        void push(BlockInputRow row, uint64_t height) {
            estimated_bytes += estimateBlockRowSize(row);
            pending_rows.push_back(std::move(row));
            pending_heights.push_back(height);
        }

        void clear() {
            pending_rows.clear();
            pending_heights.clear();
            estimated_bytes = kBlockHeaderSize;
        }
    };

    SSTableV2Writer(InternalSchema schema, WriterOptions options);

    Result<RegionHandle> writeKeyBytes(std::string_view data);

    // Flush one prefix batch of `pending_data_rows_` obeying HardLimit & MaxRowCount.
    Result<Void> flushOneDataBatch();
    Result<Void> commitEncodedDataBlock(std::string_view encoded,
                                        size_t row_count,
                                        std::vector<Value> last_all_key);
    Result<Void> drainCompletedEncodes(bool wait_all);
    Result<Void> pushIndexEntry(size_t level, BlockInputRow entry, uint64_t child_height);
    // Flush one prefix batch of `index_levels_[level]` obeying HardLimit & MaxRowCount.
    Result<Void> flushOneIndexBatch(size_t level, BlockKind kind);

    Result<std::string> encodeBlockFromRows(BlockKind kind,
                                            const BlockBuildOptions& opts,
                                            const std::vector<BlockInputRow>& rows,
                                            size_t count) const;

    void updateStatisticsAndFilters(const UserRow& row, uint64_t logical_row_bytes);

    InternalSchema schema_;
    WriterOptions options_;
    FileSystemPtr fs_;
    std::unique_ptr<WritableFile> key_file_;
    bool finished_{false};

    std::unique_ptr<ValueFileWriter> owned_value_writer_;
    ValueFileWriter* value_writer_{nullptr};

    class AsyncBlockEncoder;
    std::unique_ptr<AsyncBlockEncoder> async_encoder_;

    // Pending DataBlock rows.
    std::vector<BlockInputRow> pending_data_rows_;
    size_t pending_data_est_bytes_{kBlockHeaderSize};

    // Multi-level post-order index state.
    std::vector<IndexLevelState> index_levels_;
    RegionHandle root_index_handle_;

    // Key ordering & deduplication state.
    bool has_prev_key_{false};
    std::vector<Value> prev_all_key_;

    // Per-BloomFilter collected distinct hash pairs (footnote 11: deduplicate adjacent keys).
    std::vector<std::vector<std::pair<uint64_t, uint64_t>>> bf_hashes_;

    // Value file byte accumulator (sorted by filename on finish).
    std::map<std::string, uint64_t> value_file_sizes_;

    Statistics stats_;
};

} // namespace pl::sstv2
