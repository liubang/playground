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

#include "cpp/pl/sstv2/writer.h"

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <ctime>
#include <deque>
#include <mutex>
#include <thread>
#include <unistd.h>

namespace pl::sstv2 {

namespace {

std::string currentTimestampString() {
    const auto now = std::chrono::system_clock::now();
    const std::time_t t = std::chrono::system_clock::to_time_t(now);
    std::tm tm_buf{};
    localtime_r(&t, &tm_buf);
    char buf[32];
    std::snprintf(buf,
                  sizeof(buf),
                  "%04d/%02d/%02d-%02d:%02d:%02d",
                  tm_buf.tm_year + 1900,
                  tm_buf.tm_mon + 1,
                  tm_buf.tm_mday,
                  tm_buf.tm_hour,
                  tm_buf.tm_min,
                  tm_buf.tm_sec);
    return std::string(buf);
}

std::string currentMachineName() {
    char buf[256];
    if (gethostname(buf, sizeof(buf)) == 0) {
        buf[sizeof(buf) - 1] = '\0';
        return std::string(buf);
    }
    return "unknown";
}

std::vector<Value> extractSubset(const std::vector<Value>& all_key,
                                 const std::vector<uint64_t>& indices) {
    std::vector<Value> out;
    out.reserve(indices.size());
    for (uint64_t idx : indices) {
        out.push_back(all_key[idx]);
    }
    return out;
}

// Encode the largest prefix [min_rows .. max_rows] of `rows` whose encoded size fits within
// `hard_limit` (using binary search on overflow; `min_rows` is the sole HardLimit exception).
Result<std::pair<size_t, std::string>> encodeFittingBatch(const InternalSchema& schema,
                                                          BlockKind kind,
                                                          const BlockBuildOptions& opts,
                                                          const std::vector<BlockInputRow>& rows,
                                                          size_t min_rows,
                                                          size_t max_rows,
                                                          uint64_t hard_limit) {
    auto full = BlockBuilder::encode(
        schema, kind, opts, std::span<const BlockInputRow>(rows.data(), max_rows));
    if (full.hasError()) {
        return makeError(std::move(full.error()));
    }
    if (full.value().size() <= hard_limit || max_rows <= min_rows) {
        return std::make_pair(max_rows, std::move(full.value()));
    }

    size_t lo = min_rows;
    size_t hi = max_rows - 1;
    size_t best_count = min_rows;
    std::string best_encoded;

    while (lo <= hi) {
        const size_t mid = lo + (hi - lo) / 2;
        auto cand = BlockBuilder::encode(
            schema, kind, opts, std::span<const BlockInputRow>(rows.data(), mid));
        if (cand.hasError()) {
            return makeError(std::move(cand.error()));
        }
        if (cand.value().size() <= hard_limit) {
            best_count = mid;
            best_encoded = std::move(cand.value());
            lo = mid + 1;
        } else {
            if (mid == min_rows) {
                return std::make_pair(min_rows, std::move(cand.value()));
            }
            hi = mid - 1;
        }
    }

    if (best_encoded.empty()) {
        auto fallback = BlockBuilder::encode(
            schema, kind, opts, std::span<const BlockInputRow>(rows.data(), min_rows));
        if (fallback.hasError()) {
            return makeError(std::move(fallback.error()));
        }
        return std::make_pair(min_rows, std::move(fallback.value()));
    }
    return std::make_pair(best_count, std::move(best_encoded));
}

} // namespace

class SSTableV2Writer::AsyncBlockEncoder {
public:
    struct EncodedBlock {
        std::string bytes;
        size_t row_count{0};
        std::vector<Value> last_all_key;
    };

    struct CompletedBatch {
        uint64_t seq{0};
        Result<std::vector<EncodedBlock>> blocks;
    };

    AsyncBlockEncoder(const InternalSchema* schema,
                      BlockBuildOptions opts,
                      uint64_t hard_limit,
                      size_t num_threads)
        : schema_(schema),
          opts_(std::move(opts)),
          hard_limit_(hard_limit),
          max_in_flight_(std::max<size_t>(num_threads * 2U, 4U)) {
        workers_.reserve(num_threads);
        for (size_t i = 0; i < num_threads; ++i) {
            workers_.emplace_back([this]() { workerLoop(); });
        }
    }

    ~AsyncBlockEncoder() { stop(); }

    void stop() {
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (stopped_) {
                return;
            }
            stopped_ = true;
        }
        cv_work_.notify_all();
        cv_done_.notify_all();
        for (auto& th : workers_) {
            if (th.joinable()) {
                th.join();
            }
        }
    }

    // Pop all contiguously completed batches starting at `next_commit_seq_`.
    // When `wait_all` is true, blocks until every submitted batch has completed.
    // When `wait_for_slot` is true and in_flight_ >= max_in_flight_, blocks until the next
    // in-order batch is ready so the foreground thread can drain it without deadlocking.
    std::vector<CompletedBatch> takeReady(bool wait_all, bool wait_for_slot = false) {
        std::vector<CompletedBatch> out;
        std::unique_lock<std::mutex> lock(mu_);
        if (wait_all) {
            cv_done_.wait(
                lock, [this]() { return ready_.size() == (next_submit_seq_ - next_commit_seq_); });
        } else if (wait_for_slot && in_flight_ >= max_in_flight_) {
            cv_done_.wait(lock, [this]() {
                return stopped_ || ready_.find(next_commit_seq_) != ready_.end();
            });
        }
        while (true) {
            auto it = ready_.find(next_commit_seq_);
            if (it == ready_.end()) {
                break;
            }
            out.push_back(CompletedBatch{it->first, std::move(it->second)});
            ready_.erase(it);
            ++next_commit_seq_;
            --in_flight_;
        }
        return out;
    }

    void submit(std::vector<BlockInputRow> rows) {
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (stopped_) {
                return;
            }
            const uint64_t seq = next_submit_seq_++;
            ++in_flight_;
            pending_.push_back(Task{seq, std::move(rows)});
        }
        cv_work_.notify_one();
    }

private:
    struct Task {
        uint64_t seq{0};
        std::vector<BlockInputRow> rows;
    };

    void workerLoop() {
        while (true) {
            Task task;
            {
                std::unique_lock<std::mutex> lock(mu_);
                cv_work_.wait(lock, [this]() { return stopped_ || !pending_.empty(); });
                if (stopped_ && pending_.empty()) {
                    return;
                }
                task = std::move(pending_.front());
                pending_.pop_front();
            }

            Result<std::vector<EncodedBlock>> result = encodeAll(task.rows);
            {
                std::lock_guard<std::mutex> lock(mu_);
                ready_.emplace(task.seq, std::move(result));
            }
            cv_done_.notify_all();
        }
    }

    Result<std::vector<EncodedBlock>> encodeAll(std::vector<BlockInputRow>& rows) const {
        std::vector<EncodedBlock> blocks;
        size_t offset = 0;
        while (offset < rows.size()) {
            const size_t remaining = rows.size() - offset;
            auto full = BlockBuilder::encode(
                *schema_,
                BlockKind::kData,
                opts_,
                std::span<const BlockInputRow>(rows.data() + offset, remaining));
            if (full.hasError()) {
                return makeError(std::move(full.error()));
            }
            if (full.value().size() <= hard_limit_ || remaining == 1U) {
                blocks.push_back(
                    EncodedBlock{std::move(full.value()),
                                 remaining,
                                 std::move(rows[offset + remaining - 1U].internal.all_key)});
                offset += remaining;
                continue;
            }
            size_t lo = 1;
            size_t hi = remaining - 1U;
            size_t best_cnt = 1;
            std::string best_bytes;
            while (lo <= hi) {
                const size_t mid = lo + (hi - lo) / 2U;
                auto cand =
                    BlockBuilder::encode(*schema_,
                                         BlockKind::kData,
                                         opts_,
                                         std::span<const BlockInputRow>(rows.data() + offset, mid));
                if (cand.hasError()) {
                    return makeError(std::move(cand.error()));
                }
                if (cand.value().size() <= hard_limit_) {
                    best_cnt = mid;
                    best_bytes = std::move(cand.value());
                    lo = mid + 1U;
                } else {
                    if (mid == 1U) {
                        best_cnt = 1U;
                        best_bytes = std::move(cand.value());
                        break;
                    }
                    hi = mid - 1U;
                }
            }
            if (best_bytes.empty()) {
                auto fb =
                    BlockBuilder::encode(*schema_,
                                         BlockKind::kData,
                                         opts_,
                                         std::span<const BlockInputRow>(rows.data() + offset, 1U));
                if (fb.hasError()) {
                    return makeError(std::move(fb.error()));
                }
                best_bytes = std::move(fb.value());
                best_cnt = 1U;
            }
            blocks.push_back(
                EncodedBlock{std::move(best_bytes),
                             best_cnt,
                             std::move(rows[offset + best_cnt - 1U].internal.all_key)});
            offset += best_cnt;
        }
        return blocks;
    }

    const InternalSchema* schema_{nullptr};
    BlockBuildOptions opts_;
    uint64_t hard_limit_{0};
    size_t max_in_flight_{4};

    std::mutex mu_;
    std::condition_variable cv_work_;
    std::condition_variable cv_done_;
    bool stopped_{false};
    uint64_t next_submit_seq_{0};
    uint64_t next_commit_seq_{0};
    size_t in_flight_{0};
    std::deque<Task> pending_;
    std::map<uint64_t, Result<std::vector<EncodedBlock>>> ready_;
    std::vector<std::thread> workers_;
};

SSTableV2Writer::~SSTableV2Writer() {
    if (async_encoder_ != nullptr) {
        async_encoder_->stop();
    }
}

SSTableV2Writer::SSTableV2Writer(InternalSchema schema, WriterOptions options)
    : schema_(std::move(schema)), options_(std::move(options)) {
    stats_.file_creation_start_time = currentTimestampString();
    stats_.file_creator_name = options_.creator_name;
    stats_.file_creator_machine_name = currentMachineName();

    stats_.row_count_by_key.assign(options_.config.row_count_keys.size(), 0);
    stats_.key_min_by_key.resize(options_.config.min_max_keys.size());
    stats_.key_max_by_key.resize(options_.config.min_max_keys.size());
    stats_.row_size_by_key.resize(options_.config.row_size_keys.size());

    bf_hashes_.resize(options_.config.bloom_filter_keys.size());
    if (options_.encode_threads > 0) {
        async_encoder_ =
            std::make_unique<AsyncBlockEncoder>(&schema_,
                                                options_.data_block_options,
                                                options_.config.max_data_block_size_hard_limit,
                                                options_.encode_threads);
    }
}

Result<std::unique_ptr<SSTableV2Writer>> SSTableV2Writer::create(
    std::string_view key_file_path,
    const ExternalSchema& external_schema,
    const WriterOptions& options) {
    auto schema_res = InternalSchema::fromExternal(external_schema);
    if (schema_res.hasError()) {
        return makeError(std::move(schema_res.error()));
    }
    if (auto cfg_valid = options.config.validate(schema_res.value()); cfg_valid.hasError()) {
        return makeError(std::move(cfg_valid.error()));
    }

    FileSystemPtr fs = options.fs ? options.fs : defaultLocalFileSystem();
    auto key_file = fs->createWritable(key_file_path);
    if (key_file.hasError()) {
        return makeError(std::move(key_file.error()));
    }

    auto writer = std::unique_ptr<SSTableV2Writer>(
        new SSTableV2Writer(std::move(schema_res.value()), options));
    writer->fs_ = fs;
    writer->key_file_ = std::move(key_file.value());

    if (options.external_value_writer != nullptr) {
        writer->value_writer_ = options.external_value_writer;
    } else {
        std::string val_dir = fs->parentPath(key_file_path);
        std::string val_prefix = fs->fileStem(key_file_path) + ".val";
        writer->owned_value_writer_ =
            std::make_unique<ValueFileWriter>(std::move(val_dir),
                                              std::move(val_prefix),
                                              options.auto_value_file_max_size,
                                              fs,
                                              options.sync_on_close);
        writer->value_writer_ = writer->owned_value_writer_.get();
    }
    return writer;
}

Result<RegionHandle> SSTableV2Writer::writeKeyBytes(std::string_view data) {
    const uint64_t off = key_file_->offset();
    if (auto r = key_file_->append(data); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    return RegionHandle{off, data.size()};
}

Result<std::string> SSTableV2Writer::encodeBlockFromRows(BlockKind kind,
                                                         const BlockBuildOptions& opts,
                                                         const std::vector<BlockInputRow>& rows,
                                                         size_t count) const {
    return BlockBuilder::encode(
        schema_, kind, opts, std::span<const BlockInputRow>(rows.data(), count));
}

void SSTableV2Writer::updateStatisticsAndFilters(const UserRow& row, uint64_t logical_row_bytes) {
    ++stats_.row_count;

    // RowCountKey statistics (Section 6.1 & 6.3).
    for (size_t i = 0; i < options_.config.row_count_keys.size(); ++i) {
        const size_t prefix_len = static_cast<size_t>(options_.config.row_count_keys[i]) + 1U;
        if (!has_prev_key_ || compareKeys(schema_, prev_all_key_, row.all_key, prefix_len) != 0) {
            ++stats_.row_count_by_key[i];
        }
    }

    // VersionMin / VersionMax (Section 6.2 & 6.3).
    const Version ver = row.all_key[schema_.version_key].asVariant().asVersion();
    if (!stats_.has_version_range) {
        stats_.has_version_range = true;
        stats_.version_min = ver;
        stats_.version_max = ver;
    } else {
        stats_.version_min = std::min(stats_.version_min, ver);
        stats_.version_max = std::max(stats_.version_max, ver);
    }

    // KeyMin / KeyMax (key_max is finalized once in finish() from prev_all_key_).
    if (!stats_.has_key_range) {
        stats_.has_key_range = true;
        stats_.key_min = row.all_key;
    }

    // MinMaxKey statistics.
    for (size_t i = 0; i < options_.config.min_max_keys.size(); ++i) {
        const auto& cols = options_.config.min_max_keys[i];
        auto cur = extractSubset(row.all_key, cols);
        if (stats_.key_min_by_key[i].empty()) {
            stats_.key_min_by_key[i] = cur;
            stats_.key_max_by_key[i] = std::move(cur);
        } else {
            auto compareSub = [&](const std::vector<Value>& a, const std::vector<Value>& b) {
                for (size_t k = 0; k < cols.size(); ++k) {
                    const int c = Value::compare(a[k], b[k]);
                    if (c != 0) {
                        return schema_.columns[cols[k]].ascend ? c : -c;
                    }
                }
                return 0;
            };
            if (compareSub(cur, stats_.key_min_by_key[i]) < 0) {
                stats_.key_min_by_key[i] = cur;
            }
            if (compareSub(cur, stats_.key_max_by_key[i]) > 0) {
                stats_.key_max_by_key[i] = std::move(cur);
            }
        }
    }

    // RowSizeKey statistics (Section 6.1 & 6.3).
    for (size_t i = 0; i < options_.config.row_size_keys.size(); ++i) {
        auto sub = extractSubset(row.all_key, options_.config.row_size_keys[i]);
        stats_.row_size_by_key[i][encodeKeyTuple(sub)] += logical_row_bytes;
    }

    // BloomFilterKey hash collection (Footnote 11: insert once per adjacent distinct key).
    for (size_t i = 0; i < options_.config.bloom_filter_keys.size(); ++i) {
        const auto& cols = options_.config.bloom_filter_keys[i];
        bool same_as_prev = has_prev_key_;
        if (same_as_prev) {
            for (uint64_t col_idx : cols) {
                if (prev_all_key_[col_idx] != row.all_key[col_idx]) {
                    same_as_prev = false;
                    break;
                }
            }
        }
        if (!same_as_prev) {
            bf_hashes_[i].push_back(BloomFilter::computeHashPairSubset(row.all_key, cols));
        }
    }
}

Result<Void> SSTableV2Writer::add(const UserRow& row) {
    UserRow copy = row;
    return add(std::move(copy));
}

Result<Void> SSTableV2Writer::add(UserRow&& row) {
    if (finished_) {
        return makeError(StatusCode::kSSTableBuilderClosed, "SSTableV2Writer already finished");
    }
    if (auto v = validateAllKey(schema_, row.all_key); v.hasError()) {
        return v;
    }
    if (!isPublicType(row.value.type())) {
        return makeError(StatusCode::kInvalidArg, "value must use a public DataType");
    }
    if (has_prev_key_ && compareAllKeys(schema_, prev_all_key_, row.all_key) >= 0) {
        return makeError(StatusCode::kInvalidArg,
                         "rows must be added in strictly ascending all_key order");
    }

    BlockInputRow input;
    const DataType val_type = row.value.type();
    const bool has_csum = options_.enable_row_checksum;
    const bool bool_val = (val_type == DataType::kBool) ? row.value.asVariant().asBool() : false;
    input.internal.flag = RowFlag::encode(val_type, has_csum, bool_val);
    if (has_csum) {
        input.internal.checksum = computeRowChecksum(schema_, row.all_key, row.value);
    }

    uint64_t logical_bytes = row.value.userVisibleSize();
    for (const auto& k : row.all_key) {
        logical_bytes += k.userVisibleSize();
    }

    updateStatisticsAndFilters(row, logical_bytes);
    has_prev_key_ = true;
    prev_all_key_ = row.all_key;
    input.internal.all_key = std::move(row.all_key);

    if (val_type == DataType::kNone || val_type == DataType::kBool) {
        // Section 2.5: None and Bool do not write to DataTable or ValueFile.
    } else if (row.value.userVisibleSize() <= options_.config.max_embedded_value_size_in_byte) {
        // Section 4.3: Embed value into DataBlock's DataTable ("@1").
        input.internal.filename = std::string(kEmbeddedFilename);
        input.embedded_value = std::move(row.value);
    } else {
        // Chapter 9: Spill value to external ValueFile.
        auto ptr = value_writer_->append(row.value);
        if (ptr.hasError()) {
            return makeError(std::move(ptr.error()));
        }
        input.internal.filename = ptr.value().filename;
        input.internal.offset = ptr.value().offset;
        input.internal.length = ptr.value().length;
        value_file_sizes_[ptr.value().filename] += ptr.value().length;
    }

    pending_data_est_bytes_ += estimateBlockRowSize(input);
    pending_data_rows_.push_back(std::move(input));

    const auto& cfg = options_.config;
    while (!pending_data_rows_.empty() &&
           (pending_data_rows_.size() >= cfg.max_data_block_row_count ||
            pending_data_est_bytes_ >= cfg.max_data_block_size_soft_limit)) {
        if (auto r = flushOneDataBatch(); r.hasError()) {
            return r;
        }
    }
    RETURN_VOID;
}

Result<Void> SSTableV2Writer::commitEncodedDataBlock(std::string_view encoded,
                                                     size_t row_count,
                                                     std::vector<Value> last_all_key) {
    auto h = writeKeyBytes(encoded);
    if (h.hasError()) {
        return makeError(std::move(h.error()));
    }
    stats_.data_block_count++;
    stats_.data_block_size_in_byte += h.value().length;

    BlockInputRow idx_entry;
    idx_entry.internal.all_key = std::move(last_all_key);
    idx_entry.internal.flag = RowFlag::encode(DataType::kDataBlock, false);
    idx_entry.internal.filename = std::string(kCurrentKeyFilename);
    idx_entry.internal.offset = h.value().offset;
    idx_entry.internal.length = h.value().length;
    idx_entry.internal.checksum = row_count;
    return pushIndexEntry(0, std::move(idx_entry), 0);
}

Result<Void> SSTableV2Writer::drainCompletedEncodes(bool wait_all) {
    if (async_encoder_ == nullptr) {
        RETURN_VOID;
    }
    auto ready = async_encoder_->takeReady(wait_all, /*wait_for_slot=*/!wait_all);
    for (auto& batch : ready) {
        if (batch.blocks.hasError()) {
            return makeError(std::move(batch.blocks.error()));
        }
        for (auto& blk : batch.blocks.value()) {
            if (auto r =
                    commitEncodedDataBlock(blk.bytes, blk.row_count, std::move(blk.last_all_key));
                r.hasError()) {
                return r;
            }
        }
    }
    RETURN_VOID;
}

Result<Void> SSTableV2Writer::flushOneDataBatch() {
    if (pending_data_rows_.empty()) {
        RETURN_VOID;
    }
    const auto& cfg = options_.config;

    if (async_encoder_ != nullptr) {
        // Drain completed batches (and wait if in_flight_ hit backpressure limit).
        if (auto r = drainCompletedEncodes(/*wait_all=*/false); r.hasError()) {
            return r;
        }
        const size_t max_count =
            std::min(pending_data_rows_.size(), static_cast<size_t>(cfg.max_data_block_row_count));
        std::vector<BlockInputRow> slice;
        if (max_count == pending_data_rows_.size()) {
            slice = std::move(pending_data_rows_);
            pending_data_rows_.clear();
            pending_data_est_bytes_ = kBlockHeaderSize;
        } else {
            slice.reserve(max_count);
            for (size_t i = 0; i < max_count; ++i) {
                slice.push_back(std::move(pending_data_rows_[i]));
            }
            pending_data_rows_.erase(pending_data_rows_.begin(),
                                     pending_data_rows_.begin() +
                                         static_cast<std::ptrdiff_t>(max_count));
            pending_data_est_bytes_ = kBlockHeaderSize;
            for (const auto& r : pending_data_rows_) {
                pending_data_est_bytes_ += estimateBlockRowSize(r);
            }
        }
        async_encoder_->submit(std::move(slice));
        RETURN_VOID;
    }

    const size_t max_count =
        std::min(pending_data_rows_.size(), static_cast<size_t>(cfg.max_data_block_row_count));

    auto batch = encodeFittingBatch(schema_,
                                    BlockKind::kData,
                                    options_.data_block_options,
                                    pending_data_rows_,
                                    /*min_rows=*/1,
                                    max_count,
                                    cfg.max_data_block_size_hard_limit);
    if (batch.hasError()) {
        return makeError(std::move(batch.error()));
    }
    const size_t count = batch.value().first;
    std::string encoded = std::move(batch.value().second);
    std::vector<Value> last_key = std::move(pending_data_rows_[count - 1].internal.all_key);

    pending_data_rows_.erase(pending_data_rows_.begin(),
                             pending_data_rows_.begin() + static_cast<std::ptrdiff_t>(count));
    pending_data_est_bytes_ = kBlockHeaderSize;
    for (const auto& r : pending_data_rows_) {
        pending_data_est_bytes_ += estimateBlockRowSize(r);
    }

    return commitEncodedDataBlock(encoded, count, std::move(last_key));
}

Result<Void> SSTableV2Writer::pushIndexEntry(size_t level,
                                             BlockInputRow entry,
                                             uint64_t child_height) {
    if (level >= index_levels_.size()) {
        index_levels_.resize(level + 1);
    }
    index_levels_[level].push(std::move(entry), child_height);

    const auto& cfg = options_.config;
    while (index_levels_[level].pending_rows.size() >= 2 &&
           (index_levels_[level].pending_rows.size() >= cfg.max_index_block_row_count ||
            index_levels_[level].estimated_bytes >= cfg.max_index_block_size_soft_limit)) {
        if (auto r = flushOneIndexBatch(level, BlockKind::kIndex); r.hasError()) {
            return r;
        }
    }
    RETURN_VOID;
}

Result<Void> SSTableV2Writer::flushOneIndexBatch(size_t level, BlockKind kind) {
    auto& st = index_levels_[level];
    const auto& cfg = options_.config;

    size_t max_count = st.pending_rows.size();
    if (kind == BlockKind::kIndex) {
        max_count = std::min(max_count, static_cast<size_t>(cfg.max_index_block_row_count));
    }
    const size_t min_rows = (kind == BlockKind::kRootIndex) ? max_count : 2U;

    auto batch = encodeFittingBatch(schema_,
                                    kind,
                                    options_.index_block_options,
                                    st.pending_rows,
                                    min_rows,
                                    max_count,
                                    cfg.max_index_block_size_hard_limit);
    if (batch.hasError()) {
        return makeError(std::move(batch.error()));
    }
    const size_t count = batch.value().first;
    const std::string& encoded = batch.value().second;

    auto h = writeKeyBytes(encoded);
    if (h.hasError()) {
        return makeError(std::move(h.error()));
    }
    stats_.index_block_count++;
    stats_.index_block_size_in_byte += h.value().length;

    uint64_t total_rows = 0;
    uint64_t max_child_height = 0;
    for (size_t i = 0; i < count; ++i) {
        total_rows += st.pending_rows[i].internal.checksum;
        max_child_height = std::max(max_child_height, st.pending_heights[i]);
    }
    const uint64_t this_height = max_child_height + 1;

    if (kind == BlockKind::kRootIndex) {
        root_index_handle_ = h.value();
        stats_.index_tree_height = this_height;
        st.clear();
        RETURN_VOID;
    }

    BlockInputRow parent_entry;
    parent_entry.internal.all_key = st.pending_rows[count - 1].internal.all_key;
    parent_entry.internal.flag = RowFlag::encode(DataType::kIndexBlock, false);
    parent_entry.internal.filename = std::string(kCurrentKeyFilename);
    parent_entry.internal.offset = h.value().offset;
    parent_entry.internal.length = h.value().length;
    parent_entry.internal.checksum = total_rows;

    st.pending_rows.erase(st.pending_rows.begin(),
                          st.pending_rows.begin() + static_cast<std::ptrdiff_t>(count));
    st.pending_heights.erase(st.pending_heights.begin(),
                             st.pending_heights.begin() + static_cast<std::ptrdiff_t>(count));
    st.estimated_bytes = kBlockHeaderSize;
    for (const auto& r : st.pending_rows) {
        st.estimated_bytes += estimateBlockRowSize(r);
    }

    // Note: pushIndexEntry may resize `index_levels_`, so do not reference `st` afterward.
    return pushIndexEntry(level + 1, std::move(parent_entry), this_height);
}

Result<Statistics> SSTableV2Writer::finish() {
    if (finished_) {
        return makeError(StatusCode::kSSTableBuilderClosed, "SSTableV2Writer already finished");
    }

    // 1. Flush all remaining DataBlock rows and drain async encoder workers.
    while (!pending_data_rows_.empty()) {
        if (auto r = flushOneDataBatch(); r.hasError()) {
            return makeError(std::move(r.error()));
        }
    }
    if (auto r = drainCompletedEncodes(/*wait_all=*/true); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (async_encoder_ != nullptr) {
        async_encoder_->stop();
    }

    // 2. Finalize post-order index tree bottom-up, ending with a single RootIndex block.
    if (index_levels_.empty()) {
        // Footnote 6 Exception 1: empty key file has a single 0-row RootIndex block.
        index_levels_.resize(1);
        if (auto r = flushOneIndexBatch(0, BlockKind::kRootIndex); r.hasError()) {
            return makeError(std::move(r.error()));
        }
    } else {
        const auto& cfg = options_.config;
        for (size_t lvl = 0;; ++lvl) {
            size_t highest = 0;
            for (size_t i = 0; i < index_levels_.size(); ++i) {
                if (!index_levels_[i].pending_rows.empty()) {
                    highest = i;
                }
            }
            if (index_levels_[lvl].pending_rows.empty()) {
                continue;
            }

            if (lvl == highest) {
                // Only emit RootIndex when the top level fits inside a single index block
                // (or has <= 2 entries, which is the minimum index block size).
                const size_t n = index_levels_[lvl].pending_rows.size();
                bool fits_root = (n <= 2);
                if (!fits_root && n <= cfg.max_index_block_row_count) {
                    auto probe = encodeBlockFromRows(BlockKind::kRootIndex,
                                                     options_.index_block_options,
                                                     index_levels_[lvl].pending_rows,
                                                     n);
                    if (probe.hasError()) {
                        return makeError(std::move(probe.error()));
                    }
                    fits_root = (probe.value().size() <= cfg.max_index_block_size_hard_limit);
                }
                if (fits_root) {
                    if (auto r = flushOneIndexBatch(lvl, BlockKind::kRootIndex); r.hasError()) {
                        return makeError(std::move(r.error()));
                    }
                    break;
                }
            }

            // Flush all >= 2-row batches on this level obeying HardLimit, then promote any orphan.
            while (index_levels_[lvl].pending_rows.size() >= 2) {
                if (auto r = flushOneIndexBatch(lvl, BlockKind::kIndex); r.hasError()) {
                    return makeError(std::move(r.error()));
                }
            }
            if (index_levels_[lvl].pending_rows.size() == 1) {
                // Promote single orphan child directly to level + 1 (unbalanced tree, Figure 25).
                BlockInputRow orphan = std::move(index_levels_[lvl].pending_rows[0]);
                const uint64_t h = index_levels_[lvl].pending_heights[0];
                index_levels_[lvl].clear();
                if (auto r = pushIndexEntry(lvl + 1, std::move(orphan), h); r.hasError()) {
                    return makeError(std::move(r.error()));
                }
            }
        }
    }

    // 3. Flush owned ValueFileWriter if any.
    if (owned_value_writer_ != nullptr) {
        if (auto r = owned_value_writer_->finish(); r.hasError()) {
            return makeError(std::move(r.error()));
        }
    }

    if (has_prev_key_) {
        stats_.key_max = prev_all_key_;
    }

    stats_.value_files.clear();
    stats_.per_value_file_data_size.clear();
    for (const auto& [fname, sz] : value_file_sizes_) {
        stats_.value_files.push_back(fname);
        stats_.per_value_file_data_size.push_back(sz);
    }
    stats_.file_creation_end_time = currentTimestampString();

    // 4. Write Bloom Filters (Chapter 5).
    Locator locator;
    locator.root_index = root_index_handle_;
    for (size_t i = 0; i < bf_hashes_.size(); ++i) {
        BloomFilter bf = BloomFilter::buildFromHashes(bf_hashes_[i], options_.bloom_filter_fp_rate);
        auto h = writeKeyBytes(bf.encode());
        if (h.hasError()) {
            return makeError(std::move(h.error()));
        }
        locator.bloom_filters.push_back(h.value());
    }

    // 5. Write 5 Metadata sections (Chapter 6).
    auto writeSection = [&](std::string_view data, RegionHandle* out_handle) -> Result<Void> {
        auto h = writeKeyBytes(data);
        if (h.hasError()) {
            return makeError(std::move(h.error()));
        }
        *out_handle = h.value();
        RETURN_VOID;
    };

    if (auto r = writeSection(options_.config.encode(), &locator.configuration); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = writeSection(encodeSchemaSection(schema_), &locator.schema); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = writeSection(stats_.encode(), &locator.statistics); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r =
            writeSection(Compatibility::captureCurrentPlatform().encode(), &locator.compatibility);
        r.hasError()) {
        return makeError(std::move(r.error()));
    }
    if (auto r = writeSection(encodeUserDefinedSection(options_.user_defined_data),
                              &locator.user_defined_data);
        r.hasError()) {
        return makeError(std::move(r.error()));
    }

    // 6. Write Locator (Chapter 7).
    RegionHandle loc_handle;
    if (auto r = writeSection(locator.encode(), &loc_handle); r.hasError()) {
        return makeError(std::move(r.error()));
    }

    // 7. Write 32-byte Tail (Chapter 8).
    Tail tail;
    tail.locator_offset = loc_handle.offset;
    tail.locator_length = loc_handle.length;
    tail.version = kFormatVersion;
    tail.magic = kTailMagic;
    if (auto h = writeKeyBytes(tail.encode()); h.hasError()) {
        return makeError(std::move(h.error()));
    }

    if (options_.sync_on_close) {
        if (auto r = key_file_->sync(); r.hasError()) {
            (void)key_file_->close();
            return makeError(std::move(r.error()));
        }
    }
    if (auto r = key_file_->close(); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    finished_ = true;
    return stats_;
}

// Encode the largest prefix [min_rows .. max_rows] of `rows` whose encoded size fits within
// `hard_limit` (using binary search on overflow; `min_rows` is the sole HardLimit exception).
Result<std::pair<size_t, std::string>> encodeFittingBatch(const InternalSchema& schema,
                                                          BlockKind kind,
                                                          const BlockBuildOptions& opts,
                                                          const std::vector<BlockInputRow>& rows,
                                                          size_t min_rows,
                                                          size_t max_rows,
                                                          uint64_t hard_limit) {
    auto full = BlockBuilder::encode(
        schema, kind, opts, std::span<const BlockInputRow>(rows.data(), max_rows));
    if (full.hasError()) {
        return makeError(std::move(full.error()));
    }
    if (full.value().size() <= hard_limit || max_rows <= min_rows) {
        return std::make_pair(max_rows, std::move(full.value()));
    }

    size_t lo = min_rows;
    size_t hi = max_rows - 1;
    size_t best_count = min_rows;
    std::string best_encoded;

    while (lo <= hi) {
        const size_t mid = lo + (hi - lo) / 2;
        auto cand = BlockBuilder::encode(
            schema, kind, opts, std::span<const BlockInputRow>(rows.data(), mid));
        if (cand.hasError()) {
            return makeError(std::move(cand.error()));
        }
        if (cand.value().size() <= hard_limit) {
            best_count = mid;
            best_encoded = std::move(cand.value());
            lo = mid + 1;
        } else {
            if (mid == min_rows) {
                return std::make_pair(min_rows, std::move(cand.value()));
            }
            hi = mid - 1;
        }
    }

    if (best_encoded.empty()) {
        auto fallback = BlockBuilder::encode(
            schema, kind, opts, std::span<const BlockInputRow>(rows.data(), min_rows));
        if (fallback.hasError()) {
            return makeError(std::move(fallback.error()));
        }
        return std::make_pair(min_rows, std::move(fallback.value()));
    }
    return std::make_pair(best_count, std::move(best_encoded));
}

} // namespace pl::sstv2
