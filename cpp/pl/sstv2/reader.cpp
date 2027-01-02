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

#include "cpp/pl/sstv2/reader.h"

#include <algorithm>
#include <unordered_map>

namespace pl::sstv2 {

namespace {

// Buffered sequential reader over [start, end) that avoids double-reading block headers and
// collapses many small block reads into large contiguous pread calls.
class SequentialRegionBuffer {
public:
    SequentialRegionBuffer(const RandomAccessFile* file,
                           uint64_t start,
                           uint64_t end,
                           size_t readahead_bytes)
        : file_(file),
          pos_(start),
          end_(end),
          readahead_(std::max<size_t>(readahead_bytes, kBlockHeaderSize * 4)) {}

    [[nodiscard]] uint64_t position() const { return pos_; }
    [[nodiscard]] bool eof() const { return pos_ >= end_; }
    [[nodiscard]] uint64_t remaining() const { return (pos_ < end_) ? (end_ - pos_) : 0ULL; }

    Result<BlockHeader> peekHeader() {
        if (remaining() < kBlockHeaderSize) {
            return makeError(StatusCode::kDataCorruption, "truncated block header");
        }
        if (auto r = ensureBuffered(kBlockHeaderSize); r.hasError()) {
            return makeError(std::move(r.error()));
        }
        const size_t off = static_cast<size_t>(pos_ - buf_file_offset_);
        return BlockHeader::decode(std::string_view(buf_.data() + off, kBlockHeaderSize));
    }

    Result<std::string> consume(uint64_t length) {
        if (length > remaining()) {
            return makeError(StatusCode::kDataCorruption, "block extends beyond scan boundary");
        }
        std::string out;
        if (pos_ >= buf_file_offset_ &&
            pos_ + length <= buf_file_offset_ + static_cast<uint64_t>(buf_.size())) {
            const size_t off = static_cast<size_t>(pos_ - buf_file_offset_);
            out.assign(buf_.data() + off, static_cast<size_t>(length));
            pos_ += length;
            return out;
        }
        if (length > readahead_) {
            auto direct = file_->readExact(pos_, length);
            if (direct.hasError()) {
                return direct;
            }
            pos_ += length;
            return direct;
        }
        if (auto r = ensureBuffered(static_cast<size_t>(length)); r.hasError()) {
            return makeError(std::move(r.error()));
        }
        const size_t off = static_cast<size_t>(pos_ - buf_file_offset_);
        out.assign(buf_.data() + off, static_cast<size_t>(length));
        pos_ += length;
        return out;
    }

    Result<Void> skip(uint64_t length) {
        if (length > remaining()) {
            return makeError(StatusCode::kDataCorruption, "skip extends beyond scan boundary");
        }
        pos_ += length;
        RETURN_VOID;
    }

private:
    Result<Void> ensureBuffered(size_t need) {
        if (pos_ >= buf_file_offset_ &&
            pos_ + need <= buf_file_offset_ + static_cast<uint64_t>(buf_.size())) {
            RETURN_VOID;
        }
        const uint64_t to_read =
            std::min<uint64_t>(end_ - pos_, std::max<size_t>(readahead_, need));
        auto chunk = file_->readExact(pos_, to_read);
        if (chunk.hasError()) {
            return makeError(std::move(chunk.error()));
        }
        buf_file_offset_ = pos_;
        buf_ = std::move(chunk.value());
        RETURN_VOID;
    }

    const RandomAccessFile* file_{nullptr};
    uint64_t pos_{0};
    uint64_t end_{0};
    size_t readahead_{0};
    uint64_t buf_file_offset_{0};
    std::string buf_;
};

} // namespace

SSTableV2Reader::Iterator::Iterator(const SSTableV2Reader* reader) : reader_(reader) {}

void SSTableV2Reader::Iterator::resetError(Status err) {
    valid_ = false;
    current_block_.reset();
    current_batch_.reset();
    status_ = std::move(err);
}

void SSTableV2Reader::Iterator::advanceToNextDataBlock() {
    valid_ = false;
    current_block_.reset();
    current_batch_.reset();
    const uint64_t end_pos = reader_->locator_.root_index.offset;
    while (next_block_offset_ < end_pos) {
        if (end_pos - next_block_offset_ < kBlockHeaderSize) {
            resetError(Status(StatusCode::kDataCorruption, "truncated block header"));
            return;
        }
        auto hdr_bytes = reader_->readRegion(next_block_offset_, kBlockHeaderSize);
        if (hdr_bytes.hasError()) {
            resetError(std::move(hdr_bytes.error()));
            return;
        }
        auto hdr = BlockHeader::decode(hdr_bytes.value());
        if (hdr.hasError()) {
            resetError(std::move(hdr.error()));
            return;
        }
        const uint64_t blen = hdr.value().diskLength();
        if (blen < kBlockHeaderSize || blen > end_pos - next_block_offset_) {
            resetError(Status(StatusCode::kDataCorruption, "block extends beyond data region"));
            return;
        }
        const uint64_t cur_off = next_block_offset_;
        next_block_offset_ += blen;
        if (hdr.value().kind() != BlockKind::kData) {
            continue;
        }
        auto blk = reader_->readBlock(cur_off, blen, /*use_cache=*/true);
        if (blk.hasError()) {
            resetError(std::move(blk.error()));
            return;
        }
        if (blk.value()->rowCount() == 0) {
            continue;
        }
        current_block_ = std::move(blk.value());
        row_idx_ = 0;
        if (current_block_->rowCount() > 4U) {
            auto batch = current_block_->decodeDataBatch();
            if (batch.hasError()) {
                resetError(std::move(batch.error()));
                return;
            }
            current_batch_ = std::move(batch.value());
            loadCurrentRowFromBatch();
        } else {
            loadCurrentRow();
        }
        return;
    }
}

void SSTableV2Reader::Iterator::loadCurrentRow() {
    auto res = reader_->resolveUserRow(*current_block_, row_idx_);
    if (res.hasError()) {
        resetError(std::move(res.error()));
        return;
    }
    current_row_ = std::move(res.value());
    valid_ = true;
}

void SSTableV2Reader::Iterator::loadCurrentRowFromBatch() {
    auto& batch = *current_batch_;
    const size_t nkeys = batch.key_cols.size();
    current_row_.all_key.clear();
    current_row_.all_key.reserve(nkeys);
    for (size_t c = 0; c < nkeys; ++c) {
        current_row_.all_key.push_back(std::move(batch.key_cols[c][row_idx_]));
    }
    const uint64_t flag = batch.flags[row_idx_];
    const bool is_emb = batch.is_embedded[row_idx_] != 0U;
    static const std::string kEmptyStr;
    const std::string& ext_fn = is_emb ? kEmptyStr : batch.external_filenames[row_idx_];
    auto val = reader_->resolveValueFromMeta(
        *current_block_, flag, is_emb, ext_fn, batch.offsets[row_idx_], batch.lengths[row_idx_]);
    if (val.hasError()) {
        resetError(std::move(val.error()));
        return;
    }
    current_row_.value = std::move(val.value());
    if (reader_->options_.verify_row_checksums && RowFlag::hasChecksum(flag)) {
        const uint64_t expected =
            computeRowChecksum(reader_->schema_, current_row_.all_key, current_row_.value);
        if (expected != batch.checksums[row_idx_]) {
            resetError(Status(StatusCode::kDataCorruption, "row checksum verification failed"));
            return;
        }
    }
    valid_ = true;
}

void SSTableV2Reader::Iterator::seekToFirst() {
    if (reader_ == nullptr) {
        return;
    }
    status_ = Status::OK;
    next_block_offset_ = 0;
    advanceToNextDataBlock();
}

void SSTableV2Reader::Iterator::seek(const std::vector<Value>& all_key) {
    if (reader_ == nullptr) {
        return;
    }
    status_ = Status::OK;
    valid_ = false;
    current_block_.reset();
    current_batch_.reset();
    if (auto v = validateAllKey(reader_->schema_, all_key); v.hasError()) {
        resetError(std::move(v.error()));
        return;
    }
    auto leaf = reader_->locateLeafBlock(all_key, reader_->schema_.allKeyCount());
    if (leaf.hasError()) {
        resetError(std::move(leaf.error()));
        return;
    }
    if (!leaf.value().has_value()) {
        return;
    }
    auto blk = reader_->readBlock(leaf.value()->offset, leaf.value()->length, /*use_cache=*/true);
    if (blk.hasError()) {
        resetError(std::move(blk.error()));
        return;
    }
    auto lb = blk.value()->lowerBoundAllKey(all_key);
    if (lb.hasError()) {
        resetError(std::move(lb.error()));
        return;
    }
    next_block_offset_ = leaf.value()->offset + leaf.value()->length;
    if (lb.value() < blk.value()->rowCount()) {
        current_block_ = std::move(blk.value());
        row_idx_ = lb.value();
        loadCurrentRow();
    } else {
        advanceToNextDataBlock();
    }
}

void SSTableV2Reader::Iterator::seekRowKey(const std::vector<Value>& row_key) {
    if (reader_ == nullptr) {
        return;
    }
    status_ = Status::OK;
    valid_ = false;
    current_block_.reset();
    current_batch_.reset();
    if (row_key.size() != reader_->schema_.rowKeyCount()) {
        resetError(Status(StatusCode::kInvalidArg, "row_key column count mismatch"));
        return;
    }
    for (size_t i = 0; i < reader_->schema_.rowKeyCount(); ++i) {
        if (row_key[i].type() != reader_->schema_.columns[i].type) {
            resetError(Status(StatusCode::kInvalidArg, "row_key column type mismatch"));
            return;
        }
    }
    auto leaf = reader_->locateLeafBlock(row_key, reader_->schema_.rowKeyCount());
    if (leaf.hasError()) {
        resetError(std::move(leaf.error()));
        return;
    }
    if (!leaf.value().has_value()) {
        return;
    }
    auto blk = reader_->readBlock(leaf.value()->offset, leaf.value()->length, /*use_cache=*/true);
    if (blk.hasError()) {
        resetError(std::move(blk.error()));
        return;
    }
    auto lb = blk.value()->lowerBoundRowKey(row_key);
    if (lb.hasError()) {
        resetError(std::move(lb.error()));
        return;
    }
    next_block_offset_ = leaf.value()->offset + leaf.value()->length;
    if (lb.value() < blk.value()->rowCount()) {
        current_block_ = std::move(blk.value());
        row_idx_ = lb.value();
        loadCurrentRow();
    } else {
        advanceToNextDataBlock();
    }
}

void SSTableV2Reader::Iterator::next() {
    if (!valid_) {
        return;
    }
    ++row_idx_;
    if (row_idx_ < current_block_->rowCount()) {
        if (current_batch_.has_value()) {
            loadCurrentRowFromBatch();
        } else {
            loadCurrentRow();
        }
    } else {
        advanceToNextDataBlock();
    }
}

void SSTableV2Reader::Iterator::skipCurrentRowKey() {
    if (!valid_) {
        return;
    }
    // Capture current row_key in case the same row_key spans across block boundaries.
    const size_t nrk = reader_->schema_.rowKeyCount();
    std::vector<Value> target_rk(current_row_.all_key.begin(),
                                 current_row_.all_key.begin() + static_cast<std::ptrdiff_t>(nrk));

    // First use duplicate RowKey bitmap within the current block for O(1) bit scan.
    const size_t next_idx = current_block_->nextDistinctRowKey(row_idx_);
    if (next_idx < current_block_->rowCount()) {
        row_idx_ = next_idx;
        if (current_batch_.has_value()) {
            loadCurrentRowFromBatch();
        } else {
            loadCurrentRow();
        }
        return;
    }

    // Reached end of block: advance to subsequent DataBlocks while row_key still matches.
    while (true) {
        advanceToNextDataBlock();
        if (!valid_) {
            return;
        }
        auto cmp = current_block_->compareKeyAt(0, target_rk, nrk);
        if (cmp.hasError()) {
            resetError(std::move(cmp.error()));
            return;
        }
        if (cmp.value() != 0) {
            return;
        }
        const size_t idx_in_blk = current_block_->nextDistinctRowKey(0);
        if (idx_in_blk < current_block_->rowCount()) {
            row_idx_ = idx_in_blk;
            if (current_batch_.has_value()) {
                loadCurrentRowFromBatch();
            } else {
                loadCurrentRow();
            }
            return;
        }
    }
}

SSTableV2Reader::SSTableV2Reader(std::string key_path, std::string value_dir, ReaderOptions options)
    : key_path_(std::move(key_path)),
      options_(std::move(options)),
      fs_(options_.fs ? options_.fs : defaultLocalFileSystem()),
      value_reader_(std::move(value_dir), fs_) {
    if (options_.block_cache != nullptr) {
        cache_file_id_ = options_.block_cache->allocateFileId();
    }
}

Result<std::unique_ptr<SSTableV2Reader>> SSTableV2Reader::open(std::string_view key_file_path,
                                                               const ReaderOptions& options) {
    ReaderOptions resolved = options;
    if (!resolved.fs) {
        resolved.fs = defaultLocalFileSystem();
    }
    std::string vdir =
        resolved.value_dir.empty() ? resolved.fs->parentPath(key_file_path) : resolved.value_dir;
    auto reader = std::unique_ptr<SSTableV2Reader>(
        new SSTableV2Reader(std::string(key_file_path), std::move(vdir), std::move(resolved)));
    if (auto r = reader->load(); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    return reader;
}

Result<std::unique_ptr<SSTableV2Reader>> SSTableV2Reader::open(std::string_view key_file_path,
                                                               std::string_view value_dir,
                                                               FileSystemPtr fs) {
    ReaderOptions opts;
    opts.fs = std::move(fs);
    opts.value_dir = std::string(value_dir);
    return open(key_file_path, opts);
}

Result<std::string> SSTableV2Reader::readRegion(uint64_t offset, uint64_t length) const {
    return key_file_->readExact(offset, length);
}

Result<std::shared_ptr<const BlockReader>> SSTableV2Reader::readBlock(uint64_t offset,
                                                                      uint64_t length,
                                                                      bool use_cache) const {
    if (root_index_block_ && offset == locator_.root_index.offset &&
        length == locator_.root_index.length) {
        return root_index_block_;
    }
    if (use_cache && options_.block_cache != nullptr) {
        if (auto cached = options_.block_cache->lookup(cache_file_id_, offset)) {
            return cached;
        }
    }
    Result<BlockReader> blk = makeError(StatusCode::kIOError, "uninitialized");
    const std::string_view mv = key_file_->mmapView();
    if (!mv.empty()) {
        if (offset > mv.size() || length > mv.size() - offset) {
            return makeError(StatusCode::kIOError, "block read past mmap EOF");
        }
        blk = BlockReader::openBorrowed(&schema_, key_file_, mv.substr(offset, length));
    } else {
        auto bytes = readRegion(offset, length);
        if (bytes.hasError()) {
            return makeError(std::move(bytes.error()));
        }
        blk = BlockReader::open(&schema_, std::move(bytes.value()));
    }
    if (blk.hasError()) {
        return makeError(std::move(blk.error()));
    }
    auto ptr = std::make_shared<const BlockReader>(std::move(blk.value()));
    if (use_cache && options_.block_cache != nullptr) {
        options_.block_cache->insert(cache_file_id_, offset, ptr);
    }
    return ptr;
}

Result<Void> SSTableV2Reader::load() {
    auto opened = fs_->openRandomAccess(key_path_);
    if (opened.hasError()) {
        return makeError(std::move(opened.error()));
    }
    key_file_ = std::move(opened.value());
    if (key_file_->size() < kTailSize) {
        return makeError(StatusCode::kDataCorruption, "key file smaller than 32-byte Tail");
    }

    // 1. Read and decode 32-byte Tail.
    auto tail_bytes = readRegion(key_file_->size() - kTailSize, kTailSize);
    if (tail_bytes.hasError()) {
        return makeError(std::move(tail_bytes.error()));
    }
    auto tail_res = Tail::decode(tail_bytes.value());
    if (tail_res.hasError()) {
        return makeError(std::move(tail_res.error()));
    }
    tail_ = tail_res.value();

    // 2. Read and decode Locator.
    auto loc_bytes = readRegion(tail_.locator_offset, tail_.locator_length);
    if (loc_bytes.hasError()) {
        return makeError(std::move(loc_bytes.error()));
    }
    auto loc_res = Locator::decode(loc_bytes.value());
    if (loc_res.hasError()) {
        return makeError(std::move(loc_res.error()));
    }
    locator_ = std::move(loc_res.value());

    auto loadSection = [&]<typename DecodeFn, typename OutT>(
                           const RegionHandle& h, DecodeFn&& fn, OutT* dst) -> Result<Void> {
        auto bytes = readRegion(h.offset, h.length);
        if (bytes.hasError()) {
            return makeError(std::move(bytes.error()));
        }
        auto parsed = fn(bytes.value());
        if (parsed.hasError()) {
            return makeError(std::move(parsed.error()));
        }
        *dst = std::move(parsed.value());
        RETURN_VOID;
    };

    // 3. Compatibility check first (Section 6.4).
    if (auto r = loadSection(locator_.compatibility, Compatibility::decode, &compat_);
        r.hasError()) {
        return r;
    }
    if (auto v = compat_.verifyMatchesCurrentPlatform(); v.hasError()) {
        return v;
    }

    // 4. Load Schema, Configuration, Statistics, UserDefinedData.
    if (auto r = loadSection(locator_.schema, decodeSchemaSection, &schema_); r.hasError()) {
        return r;
    }
    if (auto r = loadSection(locator_.configuration, Configuration::decode, &config_);
        r.hasError()) {
        return r;
    }
    if (auto r = loadSection(locator_.statistics, Statistics::decode, &stats_); r.hasError()) {
        return r;
    }
    if (auto r = loadSection(locator_.user_defined_data, decodeUserDefinedSection, &user_data_);
        r.hasError()) {
        return r;
    }

    // 5. Load all Bloom filters.
    bloom_filters_.reserve(locator_.bloom_filters.size());
    for (const auto& h : locator_.bloom_filters) {
        BloomFilter bf;
        if (auto r = loadSection(h, BloomFilter::decode, &bf); r.hasError()) {
            return r;
        }
        bloom_filters_.push_back(std::move(bf));
    }

    // 6. Keep RootIndex resident in memory to eliminate root I/O on every lookup.
    auto root_blk = readBlock(locator_.root_index.offset,
                              locator_.root_index.length,
                              /*use_cache=*/false);
    if (root_blk.hasError()) {
        return makeError(std::move(root_blk.error()));
    }
    if (root_blk.value()->header().kind() != BlockKind::kRootIndex) {
        return makeError(StatusCode::kDataCorruption, "RootIndex block has wrong magic");
    }
    root_index_block_ = std::move(root_blk.value());

    // 7. Optionally pin all non-leaf IndexBlocks in read-only memory for lock-free traversal.
    if (options_.pin_index_blocks) {
        pinIndexSubtree(*root_index_block_, locator_.root_index.offset);
        std::sort(pinned_index_blocks_.begin(),
                  pinned_index_blocks_.end(),
                  [](const auto& a, const auto& b) { return a.first < b.first; });
    }
    RETURN_VOID;
}

void SSTableV2Reader::pinIndexSubtree(const BlockReader& parent_blk, uint64_t parent_offset) {
    const size_t nrows = parent_blk.rowCount();
    for (size_t r = 0; r < nrows; ++r) {
        auto target = parent_blk.getIndexTarget(r);
        if (target.hasError() || target.value().child_type != DataType::kIndexBlock) {
            continue;
        }
        const uint64_t off = target.value().offset;
        const uint64_t len = target.value().length;
        // Guard against cyclic or out-of-order corruption (leave for locateLeafBlock to report).
        if (off >= parent_offset || len == 0 || len > parent_offset - off) {
            continue;
        }
        const std::string_view mv = key_file_->mmapView();
        Result<BlockReader> child_blk = makeError(StatusCode::kIOError, "uninitialized");
        if (!mv.empty()) {
            if (off > mv.size() || len > mv.size() - off) {
                continue;
            }
            child_blk = BlockReader::openBorrowed(&schema_, key_file_, mv.substr(off, len));
        } else {
            auto raw = readRegion(off, len);
            if (raw.hasError()) {
                continue;
            }
            child_blk = BlockReader::open(&schema_, std::move(raw.value()));
        }
        if (child_blk.hasError() || child_blk.value().header().kind() != BlockKind::kIndex) {
            continue;
        }
        auto ptr = std::make_unique<BlockReader>(std::move(child_blk.value()));
        const BlockReader* raw_ptr = ptr.get();
        pinned_index_blocks_.emplace_back(off, std::move(ptr));
        pinIndexSubtree(*raw_ptr, off);
    }
}

const BlockReader* SSTableV2Reader::findPinnedIndex(uint64_t offset) const noexcept {
    if (pinned_index_blocks_.empty()) {
        return nullptr;
    }
    auto it = std::lower_bound(pinned_index_blocks_.begin(),
                               pinned_index_blocks_.end(),
                               offset,
                               [](const auto& entry, uint64_t key) { return entry.first < key; });
    if (it != pinned_index_blocks_.end() && it->first == offset) {
        return it->second.get();
    }
    return nullptr;
}

Result<Value> SSTableV2Reader::resolveValueFromMeta(const BlockReader& block,
                                                    uint64_t flag,
                                                    bool is_embedded,
                                                    const std::string& external_filename,
                                                    uint64_t offset,
                                                    uint64_t length) const {
    const DataType val_type = RowFlag::dataType(flag);
    if (val_type == DataType::kNone) {
        return Value::none();
    }
    if (val_type == DataType::kBool) {
        return Value::fromBool(RowFlag::boolValue(flag));
    }
    if (is_embedded) {
        return block.getEmbeddedValue(val_type, offset, length);
    }
    return value_reader_.read(val_type, external_filename, offset, length);
}

Result<UserRow> SSTableV2Reader::resolveUserRowWithKey(
    const BlockReader& block, size_t row_idx, const std::vector<Value>& known_all_key) const {
    auto meta_res = block.getRowValueMeta(row_idx);
    if (meta_res.hasError()) {
        return makeError(std::move(meta_res.error()));
    }
    const auto& meta = meta_res.value();

    auto val = resolveValueFromMeta(
        block, meta.flag, meta.is_embedded, meta.external_filename, meta.offset, meta.length);
    if (val.hasError()) {
        return makeError(std::move(val.error()));
    }

    UserRow urow;
    urow.all_key = known_all_key;
    urow.value = std::move(val.value());

    if (options_.verify_row_checksums && RowFlag::hasChecksum(meta.flag)) {
        const uint64_t expected = computeRowChecksum(schema_, urow.all_key, urow.value);
        if (expected != meta.checksum) {
            return makeError(StatusCode::kDataCorruption, "row checksum verification failed");
        }
    }
    return urow;
}

Result<UserRow> SSTableV2Reader::resolveUserRow(const BlockReader& block, size_t row_idx) const {
    auto meta_res = block.getRowValueMeta(row_idx);
    if (meta_res.hasError()) {
        return makeError(std::move(meta_res.error()));
    }
    const auto& meta = meta_res.value();

    UserRow urow;
    const size_t nkeys = schema_.allKeyCount();
    urow.all_key.reserve(nkeys);
    for (size_t c = 0; c < nkeys; ++c) {
        auto cell = block.getCell(c, row_idx);
        if (cell.hasError()) {
            return makeError(std::move(cell.error()));
        }
        urow.all_key.push_back(std::move(cell.value()));
    }

    auto val = resolveValueFromMeta(
        block, meta.flag, meta.is_embedded, meta.external_filename, meta.offset, meta.length);
    if (val.hasError()) {
        return makeError(std::move(val.error()));
    }
    urow.value = std::move(val.value());

    if (options_.verify_row_checksums && RowFlag::hasChecksum(meta.flag)) {
        const uint64_t expected = computeRowChecksum(schema_, urow.all_key, urow.value);
        if (expected != meta.checksum) {
            return makeError(StatusCode::kDataCorruption, "row checksum verification failed");
        }
    }
    return urow;
}

Result<Void> SSTableV2Reader::visitDataBlocks(
    uint64_t start_offset,
    uint64_t end_offset,
    const std::function<Result<bool>(const BlockReader&)>& visitor) const {
    const std::string_view mv = key_file_->mmapView();
    if (!mv.empty() && end_offset <= mv.size()) {
        uint64_t pos = start_offset;
        while (pos < end_offset) {
            if (end_offset - pos < kBlockHeaderSize) {
                return makeError(StatusCode::kDataCorruption, "truncated block header");
            }
            auto hdr = BlockHeader::decode(mv.substr(pos, kBlockHeaderSize));
            if (hdr.hasError()) {
                return makeError(std::move(hdr.error()));
            }
            const uint64_t blen = hdr.value().diskLength();
            if (blen < kBlockHeaderSize || blen > end_offset - pos) {
                return makeError(StatusCode::kDataCorruption, "block extends beyond scan boundary");
            }
            if (hdr.value().kind() != BlockKind::kData) {
                pos += blen;
                continue;
            }
            auto blk = BlockReader::openBorrowed(&schema_, key_file_, mv.substr(pos, blen));
            if (blk.hasError()) {
                return makeError(std::move(blk.error()));
            }
            auto cont = visitor(blk.value());
            if (cont.hasError()) {
                return makeError(std::move(cont.error()));
            }
            if (!cont.value()) {
                RETURN_VOID;
            }
            pos += blen;
        }
        RETURN_VOID;
    }

    SequentialRegionBuffer seq(
        key_file_.get(), start_offset, end_offset, options_.scan_readahead_bytes);
    while (!seq.eof()) {
        auto hdr = seq.peekHeader();
        if (hdr.hasError()) {
            return makeError(std::move(hdr.error()));
        }
        const uint64_t blen = hdr.value().diskLength();
        if (blen < kBlockHeaderSize || blen > seq.remaining()) {
            return makeError(StatusCode::kDataCorruption, "block extends beyond scan boundary");
        }
        if (hdr.value().kind() != BlockKind::kData) {
            if (auto r = seq.skip(blen); r.hasError()) {
                return r;
            }
            continue;
        }
        auto raw = seq.consume(blen);
        if (raw.hasError()) {
            return makeError(std::move(raw.error()));
        }
        auto blk = BlockReader::open(&schema_, std::move(raw.value()));
        if (blk.hasError()) {
            return makeError(std::move(blk.error()));
        }
        auto cont = visitor(blk.value());
        if (cont.hasError()) {
            return makeError(std::move(cont.error()));
        }
        if (!cont.value()) {
            RETURN_VOID;
        }
    }
    RETURN_VOID;
}

Result<std::optional<RegionHandle>> SSTableV2Reader::locateLeafBlock(
    const std::vector<Value>& target_key, size_t num_cols) const {
    RegionHandle cur = locator_.root_index;
    const BlockReader* cur_blk = root_index_block_.get();
    std::shared_ptr<const BlockReader> held_blk;

    while (true) {
        if (cur_blk == nullptr) {
            auto block_res = readBlock(cur.offset, cur.length, /*use_cache=*/true);
            if (block_res.hasError()) {
                return makeError(std::move(block_res.error()));
            }
            held_blk = std::move(block_res.value());
            cur_blk = held_blk.get();
        }

        const size_t nrows = cur_blk->rowCount();
        if (nrows == 0) {
            return std::optional<RegionHandle>(std::nullopt);
        }

        auto lb_res = cur_blk->lowerBoundKeyPrefix(target_key, num_cols);
        if (lb_res.hasError()) {
            return makeError(std::move(lb_res.error()));
        }
        const size_t lo = lb_res.value();
        if (lo >= nrows) {
            return std::optional<RegionHandle>(std::nullopt);
        }

        auto target_res = cur_blk->getIndexTarget(lo);
        if (target_res.hasError()) {
            return makeError(std::move(target_res.error()));
        }
        const auto& target = target_res.value();
        const RegionHandle next{target.offset, target.length};

        // Post-order invariant: every child block strictly precedes its parent index.
        if (next.offset >= cur.offset || next.length > cur.offset - next.offset) {
            return makeError(StatusCode::kDataCorruption,
                             "index child violates post-order offset invariant");
        }
        if (target.child_type == DataType::kDataBlock) {
            return std::optional<RegionHandle>(next);
        }
        if (target.child_type == DataType::kIndexBlock) {
            cur = next;
            cur_blk = findPinnedIndex(next.offset);
            continue;
        }
        return makeError(StatusCode::kDataCorruption, "unexpected child type in index block");
    }
}

Result<bool> SSTableV2Reader::mayContainByBloomFilter(size_t bf_index,
                                                      const std::vector<Value>& key_subset) const {
    if (bf_index >= bloom_filters_.size()) {
        return makeError(StatusCode::kInvalidArg, "bloom filter index out of range");
    }
    return bloom_filters_[bf_index].mayContain(key_subset);
}

Result<std::optional<UserRow>> SSTableV2Reader::get(const std::vector<Value>& all_key) const {
    if (auto v = validateAllKey(schema_, all_key); v.hasError()) {
        return makeError(std::move(v.error()));
    }

    // Zero-allocation Bloom filter pruning over configured column subsets.
    for (size_t i = 0; i < bloom_filters_.size() && i < config_.bloom_filter_keys.size(); ++i) {
        if (!bloom_filters_[i].mayContainSubset(all_key, config_.bloom_filter_keys[i])) {
            return std::optional<UserRow>(std::nullopt);
        }
    }

    auto leaf = locateLeafBlock(all_key, schema_.allKeyCount());
    if (leaf.hasError()) {
        return makeError(std::move(leaf.error()));
    }
    if (!leaf.value().has_value()) {
        return std::optional<UserRow>(std::nullopt);
    }

    auto resolveFromBlock = [&](const BlockReader& blk) -> Result<std::optional<UserRow>> {
        auto row_idx = blk.findExactAllKey(all_key);
        if (row_idx.hasError()) {
            return makeError(std::move(row_idx.error()));
        }
        if (!row_idx.value().has_value()) {
            return std::optional<UserRow>(std::nullopt);
        }
        auto row = resolveUserRowWithKey(blk, *row_idx.value(), all_key);
        if (row.hasError()) {
            return makeError(std::move(row.error()));
        }
        return std::optional<UserRow>(std::move(row.value()));
    };

    if (options_.block_cache != nullptr) {
        Result<std::optional<UserRow>> cached_res = std::optional<UserRow>(std::nullopt);
        if (options_.block_cache->lookupWith(
                cache_file_id_, leaf.value()->offset, [&](const BlockReader& blk) {
                    cached_res = resolveFromBlock(blk);
                })) {
            return cached_res;
        }
    }

    auto blk_res = readBlock(leaf.value()->offset, leaf.value()->length, /*use_cache=*/true);
    if (blk_res.hasError()) {
        return makeError(std::move(blk_res.error()));
    }
    return resolveFromBlock(*blk_res.value());
}

Result<std::optional<Value>> SSTableV2Reader::getValue(const std::vector<Value>& all_key) const {
    if (auto v = validateAllKey(schema_, all_key); v.hasError()) {
        return makeError(std::move(v.error()));
    }

    for (size_t i = 0; i < bloom_filters_.size() && i < config_.bloom_filter_keys.size(); ++i) {
        if (!bloom_filters_[i].mayContainSubset(all_key, config_.bloom_filter_keys[i])) {
            return std::optional<Value>(std::nullopt);
        }
    }

    auto leaf = locateLeafBlock(all_key, schema_.allKeyCount());
    if (leaf.hasError()) {
        return makeError(std::move(leaf.error()));
    }
    if (!leaf.value().has_value()) {
        return std::optional<Value>(std::nullopt);
    }

    auto resolveFromBlock = [&](const BlockReader& blk) -> Result<std::optional<Value>> {
        auto row_idx = blk.findExactAllKey(all_key);
        if (row_idx.hasError()) {
            return makeError(std::move(row_idx.error()));
        }
        if (!row_idx.value().has_value()) {
            return std::optional<Value>(std::nullopt);
        }

        auto meta_res = blk.getRowValueMeta(*row_idx.value());
        if (meta_res.hasError()) {
            return makeError(std::move(meta_res.error()));
        }
        const auto& meta = meta_res.value();
        auto val = resolveValueFromMeta(
            blk, meta.flag, meta.is_embedded, meta.external_filename, meta.offset, meta.length);
        if (val.hasError()) {
            return makeError(std::move(val.error()));
        }
        if (options_.verify_row_checksums && RowFlag::hasChecksum(meta.flag)) {
            const uint64_t expected = computeRowChecksum(schema_, all_key, val.value());
            if (expected != meta.checksum) {
                return makeError(StatusCode::kDataCorruption, "row checksum verification failed");
            }
        }
        return std::optional<Value>(std::move(val.value()));
    };

    if (options_.block_cache != nullptr) {
        Result<std::optional<Value>> cached_res = std::optional<Value>(std::nullopt);
        if (options_.block_cache->lookupWith(
                cache_file_id_, leaf.value()->offset, [&](const BlockReader& blk) {
                    cached_res = resolveFromBlock(blk);
                })) {
            return cached_res;
        }
    }

    auto blk_res = readBlock(leaf.value()->offset, leaf.value()->length, /*use_cache=*/true);
    if (blk_res.hasError()) {
        return makeError(std::move(blk_res.error()));
    }
    return resolveFromBlock(*blk_res.value());
}

Result<Value> PinnableValue::toValue() const {
    if (type_ == DataType::kNone) {
        return Value::none();
    }
    if (type_ == DataType::kBool) {
        return Value::fromBool(bool_val_);
    }
    return Value::decodePayload(type_, view_);
}

Result<bool> SSTableV2Reader::getPinnable(const std::vector<Value>& all_key,
                                          PinnableValue* out) const {
    out->reset();
    if (auto v = validateAllKey(schema_, all_key); v.hasError()) {
        return makeError(std::move(v.error()));
    }

    for (size_t i = 0; i < bloom_filters_.size() && i < config_.bloom_filter_keys.size(); ++i) {
        if (!bloom_filters_[i].mayContainSubset(all_key, config_.bloom_filter_keys[i])) {
            return false;
        }
    }

    auto leaf = locateLeafBlock(all_key, schema_.allKeyCount());
    if (leaf.hasError()) {
        return makeError(std::move(leaf.error()));
    }
    if (!leaf.value().has_value()) {
        return false;
    }

    auto blk_res = readBlock(leaf.value()->offset, leaf.value()->length, /*use_cache=*/true);
    if (blk_res.hasError()) {
        return makeError(std::move(blk_res.error()));
    }
    auto row_idx = blk_res.value()->findExactAllKey(all_key);
    if (row_idx.hasError()) {
        return makeError(std::move(row_idx.error()));
    }
    if (!row_idx.value().has_value()) {
        return false;
    }

    auto meta_res = blk_res.value()->getRowValueMeta(*row_idx.value());
    if (meta_res.hasError()) {
        return makeError(std::move(meta_res.error()));
    }
    const auto& meta = meta_res.value();
    const DataType val_type = RowFlag::dataType(meta.flag);
    out->type_ = val_type;

    if (val_type == DataType::kNone) {
        // Nothing to pin or read.
    } else if (val_type == DataType::kBool) {
        out->bool_val_ = RowFlag::boolValue(meta.flag);
    } else if (meta.is_embedded) {
        auto raw = blk_res.value()->getEmbeddedRawBytes(meta.offset, meta.length);
        if (raw.hasError()) {
            return makeError(std::move(raw.error()));
        }
        out->view_ = raw.value();
        out->pinned_block_ = std::move(blk_res.value());
    } else {
        if (auto r = value_reader_.readRaw(
                meta.external_filename, meta.offset, meta.length, &out->owned_bytes_);
            r.hasError()) {
            return makeError(std::move(r.error()));
        }
        out->view_ = out->owned_bytes_;
    }

    if (options_.verify_row_checksums && RowFlag::hasChecksum(meta.flag)) {
        auto v = out->toValue();
        if (v.hasError()) {
            out->reset();
            return makeError(std::move(v.error()));
        }
        if (computeRowChecksum(schema_, all_key, v.value()) != meta.checksum) {
            out->reset();
            return makeError(StatusCode::kDataCorruption, "row checksum verification failed");
        }
    }
    return true;
}

Result<Void> SSTableV2Reader::scanDataBlocks(
    const std::function<Result<bool>(const BlockReader&)>& visitor) const {
    return visitDataBlocks(0, locator_.root_index.offset, visitor);
}

Result<Void> SSTableV2Reader::visitIntegralColumnUnits(
    size_t col_idx, const std::function<Result<bool>(const PatternReader&)>& visitor) const {
    if (col_idx >= schema_.columnCount()) {
        return makeError(StatusCode::kInvalidArg, "column index out of range");
    }
    const DataType dt = schema_.columns[col_idx].type;
    if (!isIntegralType(dt)) {
        return makeError(StatusCode::kInvalidArg, "column is not an integral type");
    }

    const uint64_t data_end = locator_.root_index.offset;
    const size_t ncols = schema_.columnCount();

    // Zero-copy mmap fast path: zero pread syscalls, zero intermediate copies.
    const std::string_view mv = key_file_->mmapView();
    if (!mv.empty() && data_end <= mv.size()) {
        uint64_t pos = 0;
        while (pos < data_end) {
            if (data_end - pos < kBlockHeaderSize) {
                return makeError(StatusCode::kDataCorruption, "truncated block header");
            }
            auto h = BlockHeader::decode(mv.substr(pos, kBlockHeaderSize));
            if (h.hasError()) {
                return makeError(std::move(h.error()));
            }
            const BlockHeader& hdr = h.value();
            const uint64_t blen = hdr.diskLength();
            if (blen < kBlockHeaderSize || blen > data_end - pos) {
                return makeError(StatusCode::kDataCorruption, "block extends beyond data region");
            }
            if (hdr.kind() != BlockKind::kData) {
                pos += blen;
                continue;
            }
            if (hdr.compression() != CompressionType::kNone) {
                auto blk_res = BlockReader::openBorrowed(&schema_, key_file_, mv.substr(pos, blen));
                if (blk_res.hasError()) {
                    return makeError(std::move(blk_res.error()));
                }
                auto pr = blk_res.value().getPatternReader(col_idx);
                if (pr.hasError()) {
                    return makeError(std::move(pr.error()));
                }
                auto cont = visitor(*pr.value());
                if (cont.hasError()) {
                    return makeError(std::move(cont.error()));
                }
                if (!cont.value()) {
                    RETURN_VOID;
                }
                pos += blen;
                continue;
            }
            if (hdr.offset_table_pos < kBlockHeaderSize ||
                hdr.offset_table_pos > hdr.uncompressed_length) {
                return makeError(StatusCode::kDataCorruption, "invalid offset_table_pos");
            }
            const uint64_t ot_len = hdr.uncompressed_length - hdr.offset_table_pos;
            const size_t expected_entries = ncols + (hdr.hasRowKeyBitmap() ? 1U : 0U);
            auto offsets = BlockReader::decodeOffsetTable(
                mv.substr(pos + hdr.offset_table_pos, ot_len), expected_entries);
            if (offsets.hasError()) {
                return makeError(std::move(offsets.error()));
            }
            const uint64_t col_area_end =
                hdr.hasRowKeyBitmap() ? offsets.value()[ncols] : hdr.offset_table_pos;
            const uint64_t u_start = offsets.value()[col_idx];
            const uint64_t u_end =
                (col_idx + 1U < ncols) ? offsets.value()[col_idx + 1U] : col_area_end;
            if (u_start > u_end || u_end > hdr.offset_table_pos) {
                return makeError(StatusCode::kDataCorruption, "column unit offset out of bounds");
            }
            auto pr = PatternReader::open(dt, mv.substr(pos + u_start, u_end - u_start));
            if (pr.hasError()) {
                return makeError(std::move(pr.error()));
            }
            if (pr.value().count() != hdr.row_count) {
                return makeError(StatusCode::kDataCorruption,
                                 "column pattern row count mismatches block header");
            }
            auto cont = visitor(pr.value());
            if (cont.hasError()) {
                return makeError(std::move(cont.error()));
            }
            if (!cont.value()) {
                RETURN_VOID;
            }
            pos += blen;
        }
        RETURN_VOID;
    }

    uint64_t pos = 0;
    std::optional<BlockHeader> prefetched_hdr;
    std::string scratch_hdr(kBlockHeaderSize, '\0');
    std::string scratch_ot;
    std::string scratch_unit;

    while (pos < data_end) {
        BlockHeader hdr;
        if (prefetched_hdr.has_value()) {
            hdr = *prefetched_hdr;
            prefetched_hdr.reset();
        } else {
            if (data_end - pos < kBlockHeaderSize) {
                return makeError(StatusCode::kDataCorruption, "truncated block header");
            }
            if (auto r = key_file_->readInto(pos, scratch_hdr.data(), kBlockHeaderSize);
                r.hasError()) {
                return r;
            }
            auto h = BlockHeader::decode(scratch_hdr);
            if (h.hasError()) {
                return makeError(std::move(h.error()));
            }
            hdr = h.value();
        }

        const uint64_t blen = hdr.diskLength();
        if (blen < kBlockHeaderSize || blen > data_end - pos) {
            return makeError(StatusCode::kDataCorruption, "block extends beyond data region");
        }
        if (hdr.kind() != BlockKind::kData) {
            pos += blen;
            continue;
        }

        if (hdr.compression() != CompressionType::kNone) {
            auto blk_res = readBlock(pos, blen, /*use_cache=*/false);
            if (blk_res.hasError()) {
                return makeError(std::move(blk_res.error()));
            }
            auto pr = blk_res.value()->getPatternReader(col_idx);
            if (pr.hasError()) {
                return makeError(std::move(pr.error()));
            }
            auto cont = visitor(*pr.value());
            if (cont.hasError()) {
                return makeError(std::move(cont.error()));
            }
            if (!cont.value()) {
                RETURN_VOID;
            }
            pos += blen;
            continue;
        }

        if (hdr.offset_table_pos < kBlockHeaderSize ||
            hdr.offset_table_pos > hdr.uncompressed_length) {
            return makeError(StatusCode::kDataCorruption, "invalid offset_table_pos");
        }
        const uint64_t ot_len = hdr.uncompressed_length - hdr.offset_table_pos;
        const bool can_prefetch_next = (pos + blen + kBlockHeaderSize <= data_end);
        const uint64_t read_len = ot_len + (can_prefetch_next ? kBlockHeaderSize : 0ULL);
        scratch_ot.resize(static_cast<size_t>(read_len));
        if (auto r = key_file_->readInto(
                pos + hdr.offset_table_pos, scratch_ot.data(), static_cast<size_t>(read_len));
            r.hasError()) {
            return r;
        }

        if (can_prefetch_next) {
            auto next_h =
                BlockHeader::decode(std::string_view(scratch_ot.data() + ot_len, kBlockHeaderSize));
            if (!next_h.hasError()) {
                prefetched_hdr = next_h.value();
            }
        }

        const size_t expected_entries = ncols + (hdr.hasRowKeyBitmap() ? 1U : 0U);
        auto offsets = BlockReader::decodeOffsetTable(
            std::string_view(scratch_ot.data(), static_cast<size_t>(ot_len)), expected_entries);
        if (offsets.hasError()) {
            return makeError(std::move(offsets.error()));
        }

        const uint64_t col_area_end =
            hdr.hasRowKeyBitmap() ? offsets.value()[ncols] : hdr.offset_table_pos;
        const uint64_t u_start = offsets.value()[col_idx];
        const uint64_t u_end =
            (col_idx + 1U < ncols) ? offsets.value()[col_idx + 1U] : col_area_end;
        if (u_start > u_end || u_end > hdr.offset_table_pos) {
            return makeError(StatusCode::kDataCorruption, "column unit offset out of bounds");
        }

        const size_t u_len = static_cast<size_t>(u_end - u_start);
        scratch_unit.resize(u_len);
        if (u_len > 0) {
            if (auto r = key_file_->readInto(pos + u_start, scratch_unit.data(), u_len);
                r.hasError()) {
                return r;
            }
        }
        auto pr = PatternReader::open(dt, scratch_unit);
        if (pr.hasError()) {
            return makeError(std::move(pr.error()));
        }
        if (pr.value().count() != hdr.row_count) {
            return makeError(StatusCode::kDataCorruption,
                             "column pattern row count mismatches block header");
        }
        auto cont = visitor(pr.value());
        if (cont.hasError()) {
            return makeError(std::move(cont.error()));
        }
        if (!cont.value()) {
            RETURN_VOID;
        }
        pos += blen;
    }
    RETURN_VOID;
}

Result<Void> SSTableV2Reader::scanUInt64Column(
    size_t col_idx, const std::function<bool(std::span<const uint64_t>)>& callback) const {
    return visitIntegralColumnUnits(col_idx, [&](const PatternReader& pr) -> Result<bool> {
        auto vals = pr.decodeAllUInt64();
        if (vals.hasError()) {
            return makeError(std::move(vals.error()));
        }
        return callback(std::span<const uint64_t>(vals.value()));
    });
}

Result<PatternReader::IntegralAggregate> SSTableV2Reader::aggregateUInt64Column(
    size_t col_idx) const {
    PatternReader::IntegralAggregate total;
    bool first = true;
    auto st = visitIntegralColumnUnits(col_idx, [&](const PatternReader& pr) -> Result<bool> {
        auto part = pr.aggregateUInt64();
        if (part.hasError()) {
            return makeError(std::move(part.error()));
        }
        const auto& a = part.value();
        if (a.count == 0) {
            return true;
        }
        if (first) {
            total = a;
            first = false;
        } else {
            total.count += a.count;
            total.min_u = std::min(total.min_u, a.min_u);
            total.max_u = std::max(total.max_u, a.max_u);
            total.sum_u += a.sum_u;
        }
        return true;
    });
    if (st.hasError()) {
        return makeError(std::move(st.error()));
    }
    return total;
}

Result<std::vector<UserRow>> SSTableV2Reader::getByRowKey(const std::vector<Value>& row_key) const {
    if (row_key.size() != schema_.rowKeyCount()) {
        return makeError(StatusCode::kInvalidArg, "row_key column count mismatch");
    }
    for (size_t i = 0; i < schema_.rowKeyCount(); ++i) {
        if (row_key[i].type() != schema_.columns[i].type) {
            return makeError(StatusCode::kInvalidArg, "row_key column type mismatch");
        }
    }

    for (size_t i = 0; i < bloom_filters_.size() && i < config_.bloom_filter_keys.size(); ++i) {
        bool within_rk = true;
        for (uint64_t idx : config_.bloom_filter_keys[i]) {
            if (idx >= schema_.rowKeyCount()) {
                within_rk = false;
                break;
            }
        }
        if (within_rk &&
            !bloom_filters_[i].mayContainSubset(row_key, config_.bloom_filter_keys[i])) {
            return std::vector<UserRow>{};
        }
    }

    auto leaf = locateLeafBlock(row_key, schema_.rowKeyCount());
    if (leaf.hasError()) {
        return makeError(std::move(leaf.error()));
    }
    if (!leaf.value().has_value()) {
        return std::vector<UserRow>{};
    }

    std::vector<UserRow> results;
    bool first_block = true;
    auto scan = visitDataBlocks(leaf.value()->offset,
                                locator_.root_index.offset,
                                [&](const BlockReader& blk) -> Result<bool> {
                                    size_t start_row = 0;
                                    if (first_block) {
                                        first_block = false;
                                        auto lb = blk.lowerBoundRowKey(row_key);
                                        if (lb.hasError()) {
                                            return makeError(std::move(lb.error()));
                                        }
                                        start_row = lb.value();
                                    }
                                    for (size_t r = start_row; r < blk.rowCount(); ++r) {
                                        auto cmp =
                                            blk.compareKeyAt(r, row_key, schema_.rowKeyCount());
                                        if (cmp.hasError()) {
                                            return makeError(std::move(cmp.error()));
                                        }
                                        if (cmp.value() != 0) {
                                            return false;
                                        }
                                        auto urow = resolveUserRow(blk, r);
                                        if (urow.hasError()) {
                                            return makeError(std::move(urow.error()));
                                        }
                                        results.push_back(std::move(urow.value()));
                                    }
                                    return true;
                                });
    if (scan.hasError()) {
        return makeError(std::move(scan.error()));
    }
    return results;
}

Result<Void> SSTableV2Reader::fullScan(const std::function<bool(const UserRow&)>& callback) const {
    return visitDataBlocks(
        0, locator_.root_index.offset, [&](const BlockReader& blk) -> Result<bool> {
            auto batch_res = blk.decodeDataBatch();
            if (batch_res.hasError()) {
                return makeError(std::move(batch_res.error()));
            }
            auto& batch = batch_res.value();
            const size_t nkeys = batch.key_cols.size();
            UserRow urow;
            urow.all_key.resize(nkeys);
            for (size_t r = 0; r < batch.row_count; ++r) {
                for (size_t c = 0; c < nkeys; ++c) {
                    urow.all_key[c] = std::move(batch.key_cols[c][r]);
                }
                const uint64_t flag = batch.flags[r];
                const bool is_emb = batch.is_embedded[r] != 0U;
                static const std::string kEmptyStr;
                const std::string& ext_fn = is_emb ? kEmptyStr : batch.external_filenames[r];
                auto val = resolveValueFromMeta(
                    blk, flag, is_emb, ext_fn, batch.offsets[r], batch.lengths[r]);
                if (val.hasError()) {
                    return makeError(std::move(val.error()));
                }
                urow.value = std::move(val.value());
                if (options_.verify_row_checksums && RowFlag::hasChecksum(flag)) {
                    const uint64_t expected = computeRowChecksum(schema_, urow.all_key, urow.value);
                    if (expected != batch.checksums[r]) {
                        return makeError(StatusCode::kDataCorruption,
                                         "row checksum verification failed");
                    }
                }
                if (!callback(urow)) {
                    return false;
                }
            }
            return true;
        });
}

Result<std::vector<UserRow>> SSTableV2Reader::fullScanAll() const {
    std::vector<UserRow> rows;
    rows.reserve(static_cast<size_t>(stats_.row_count));
    auto res = fullScan([&rows](const UserRow& r) {
        rows.push_back(r);
        return true;
    });
    if (res.hasError()) {
        return makeError(std::move(res.error()));
    }
    return rows;
}

Result<std::vector<UserRow>> SSTableV2Reader::scanRange(
    const std::vector<Value>& start_all_key, const std::vector<Value>& end_all_key) const {
    if (auto v = validateAllKey(schema_, start_all_key); v.hasError()) {
        return makeError(std::move(v.error()));
    }
    if (auto v = validateAllKey(schema_, end_all_key); v.hasError()) {
        return makeError(std::move(v.error()));
    }
    if (compareAllKeys(schema_, start_all_key, end_all_key) > 0) {
        return std::vector<UserRow>{};
    }

    auto start_leaf = locateLeafBlock(start_all_key, schema_.allKeyCount());
    if (start_leaf.hasError()) {
        return makeError(std::move(start_leaf.error()));
    }
    if (!start_leaf.value().has_value()) {
        return std::vector<UserRow>{};
    }

    auto end_leaf = locateLeafBlock(end_all_key, schema_.allKeyCount());
    if (end_leaf.hasError()) {
        return makeError(std::move(end_leaf.error()));
    }
    const uint64_t stop_offset = end_leaf.value().has_value()
                                     ? (end_leaf.value()->offset + end_leaf.value()->length)
                                     : locator_.root_index.offset;

    std::vector<UserRow> results;
    bool first_block = true;
    auto scan = visitDataBlocks(
        start_leaf.value()->offset, stop_offset, [&](const BlockReader& blk) -> Result<bool> {
            size_t start_row = 0;
            if (first_block) {
                first_block = false;
                auto lb = blk.lowerBoundAllKey(start_all_key);
                if (lb.hasError()) {
                    return makeError(std::move(lb.error()));
                }
                start_row = lb.value();
            }
            for (size_t r = start_row; r < blk.rowCount(); ++r) {
                auto cmp = blk.compareKeyAt(r, end_all_key, schema_.allKeyCount());
                if (cmp.hasError()) {
                    return makeError(std::move(cmp.error()));
                }
                if (cmp.value() > 0) {
                    return false;
                }
                auto urow = resolveUserRow(blk, r);
                if (urow.hasError()) {
                    return makeError(std::move(urow.error()));
                }
                results.push_back(std::move(urow.value()));
            }
            return true;
        });
    if (scan.hasError()) {
        return makeError(std::move(scan.error()));
    }
    return results;
}

Result<std::vector<std::vector<Value>>> SSTableV2Reader::scanColumns(
    const std::vector<size_t>& col_indices) const {
    for (size_t col_idx : col_indices) {
        if (col_idx >= schema_.columnCount()) {
            return makeError(StatusCode::kInvalidArg, "column index out of range in scanColumns");
        }
    }

    std::vector<std::vector<Value>> columns(col_indices.size());
    for (auto& c : columns) {
        c.reserve(static_cast<size_t>(stats_.row_count));
    }

    bool need_data_table = false;
    for (size_t col_idx : col_indices) {
        const DataType dt = schema_.columns[col_idx].type;
        if (isVariableSizeType(dt) || isCompoundType(dt)) {
            need_data_table = true;
            break;
        }
    }

    const uint64_t data_end = locator_.root_index.offset;
    uint64_t pos = 0;
    std::optional<BlockHeader> prefetched_hdr;

    while (pos < data_end) {
        BlockHeader hdr;
        if (prefetched_hdr.has_value()) {
            hdr = *prefetched_hdr;
            prefetched_hdr.reset();
        } else {
            auto hdr_bytes = readRegion(pos, kBlockHeaderSize);
            if (hdr_bytes.hasError()) {
                return makeError(std::move(hdr_bytes.error()));
            }
            auto h = BlockHeader::decode(hdr_bytes.value());
            if (h.hasError()) {
                return makeError(std::move(h.error()));
            }
            hdr = h.value();
        }

        const uint64_t blen = hdr.diskLength();
        if (blen < kBlockHeaderSize || blen > data_end - pos) {
            return makeError(StatusCode::kDataCorruption, "block extends beyond data region");
        }
        if (hdr.kind() != BlockKind::kData) {
            pos += blen;
            continue;
        }

        if (hdr.compression() != CompressionType::kNone) {
            auto blk_res = readBlock(pos, blen, /*use_cache=*/false);
            if (blk_res.hasError()) {
                return makeError(std::move(blk_res.error()));
            }
            const BlockReader& blk = *blk_res.value();
            for (size_t ci = 0; ci < col_indices.size(); ++ci) {
                for (size_t r = 0; r < blk.rowCount(); ++r) {
                    auto cell = blk.getCell(col_indices[ci], r);
                    if (cell.hasError()) {
                        return makeError(std::move(cell.error()));
                    }
                    columns[ci].push_back(std::move(cell.value()));
                }
            }
            pos += blen;
            continue;
        }

        if (hdr.offset_table_pos < kBlockHeaderSize ||
            hdr.offset_table_pos > hdr.uncompressed_length) {
            return makeError(StatusCode::kDataCorruption, "invalid offset_table_pos");
        }
        const uint64_t ot_len = hdr.uncompressed_length - hdr.offset_table_pos;
        const bool can_prefetch_next = (pos + blen + kBlockHeaderSize <= data_end);
        const uint64_t read_len = ot_len + (can_prefetch_next ? kBlockHeaderSize : 0ULL);
        auto ot_and_next = readRegion(pos + hdr.offset_table_pos, read_len);
        if (ot_and_next.hasError()) {
            return makeError(std::move(ot_and_next.error()));
        }

        if (can_prefetch_next) {
            auto next_h = BlockHeader::decode(
                std::string_view(ot_and_next.value().data() + ot_len, kBlockHeaderSize));
            if (!next_h.hasError()) {
                prefetched_hdr = next_h.value();
            }
        }

        const size_t ncols = schema_.columnCount();
        const size_t expected_entries = ncols + (hdr.hasRowKeyBitmap() ? 1U : 0U);
        auto offsets = BlockReader::decodeOffsetTable(
            std::string_view(ot_and_next.value().data(), static_cast<size_t>(ot_len)),
            expected_entries);
        if (offsets.hasError()) {
            return makeError(std::move(offsets.error()));
        }

        std::string data_table_prefix;
        if (need_data_table) {
            const uint64_t dt_end = offsets.value()[0];
            if (dt_end < kBlockHeaderSize || dt_end > hdr.offset_table_pos) {
                return makeError(StatusCode::kDataCorruption, "invalid DataTable boundary");
            }
            auto dt_res = readRegion(pos, dt_end);
            if (dt_res.hasError()) {
                return makeError(std::move(dt_res.error()));
            }
            data_table_prefix = std::move(dt_res.value());
        }

        const uint64_t col_area_end =
            hdr.hasRowKeyBitmap() ? offsets.value()[ncols] : hdr.offset_table_pos;

        for (size_t ci = 0; ci < col_indices.size(); ++ci) {
            const size_t c = col_indices[ci];
            const uint64_t u_start = offsets.value()[c];
            const uint64_t u_end = (c + 1 < ncols) ? offsets.value()[c + 1] : col_area_end;
            if (u_start > u_end || u_end > hdr.offset_table_pos) {
                return makeError(StatusCode::kDataCorruption, "column unit offset out of bounds");
            }
            auto unit_bytes = readRegion(pos + u_start, u_end - u_start);
            if (unit_bytes.hasError()) {
                return makeError(std::move(unit_bytes.error()));
            }
            auto col_vals = BlockReader::decodeSingleColumn(
                schema_.columns[c].type, hdr.row_count, unit_bytes.value(), data_table_prefix);
            if (col_vals.hasError()) {
                return makeError(std::move(col_vals.error()));
            }
            for (auto& v : col_vals.value()) {
                columns[ci].push_back(std::move(v));
            }
        }
        pos += blen;
    }
    return columns;
}

Result<VerifyReport> SSTableV2Reader::verify() const {
    VerifyReport report;
    struct SeenBlock {
        BlockKind kind;
        uint64_t length;
        uint64_t total_rows;
        std::vector<Value> last_all_key;
    };
    std::unordered_map<uint64_t, SeenBlock> seen;

    const uint64_t end_of_root = locator_.root_index.offset + locator_.root_index.length;
    const std::string_view mv = key_file_->mmapView();
    const bool use_mmap = !mv.empty() && end_of_root <= mv.size();
    std::optional<SequentialRegionBuffer> seq;
    if (!use_mmap) {
        seq.emplace(key_file_.get(), 0, end_of_root, options_.scan_readahead_bytes);
    }
    uint64_t mmap_pos = 0;
    bool has_prev_row = false;
    std::vector<Value> prev_key;

    while (use_mmap ? (mmap_pos < end_of_root) : !seq->eof()) {
        const uint64_t pos = use_mmap ? mmap_pos : seq->position();
        BlockHeader hdr_val;
        uint64_t blen = 0;
        Result<BlockReader> blk_res = makeError(StatusCode::kIOError, "uninitialized");
        if (use_mmap) {
            if (end_of_root - mmap_pos < kBlockHeaderSize) {
                return makeError(StatusCode::kDataCorruption, "truncated block header");
            }
            auto hdr = BlockHeader::decode(mv.substr(mmap_pos, kBlockHeaderSize));
            if (hdr.hasError()) {
                return makeError(std::move(hdr.error()));
            }
            hdr_val = hdr.value();
            blen = hdr_val.diskLength();
            if (blen < kBlockHeaderSize || blen > end_of_root - mmap_pos) {
                return makeError(StatusCode::kDataCorruption, "block extends beyond RootIndex end");
            }
            blk_res = BlockReader::openBorrowed(&schema_, key_file_, mv.substr(mmap_pos, blen));
            mmap_pos += blen;
        } else {
            auto hdr = seq->peekHeader();
            if (hdr.hasError()) {
                return makeError(std::move(hdr.error()));
            }
            hdr_val = hdr.value();
            blen = hdr_val.diskLength();
            if (blen < kBlockHeaderSize || blen > seq->remaining()) {
                return makeError(StatusCode::kDataCorruption, "block extends beyond RootIndex end");
            }
            auto raw = seq->consume(blen);
            if (raw.hasError()) {
                return makeError(std::move(raw.error()));
            }
            blk_res = BlockReader::open(&schema_, std::move(raw.value()));
        }
        if (blk_res.hasError()) {
            return makeError(std::move(blk_res.error()));
        }
        const BlockReader& blk = blk_res.value();
        const BlockKind kind = hdr_val.kind();

        if (kind == BlockKind::kData) {
            if (blk.rowCount() == 0) {
                return makeError(StatusCode::kDataCorruption, "empty DataBlock encountered");
            }
            auto batch_res = blk.decodeDataBatch();
            if (batch_res.hasError()) {
                return makeError(std::move(batch_res.error()));
            }
            auto& batch = batch_res.value();
            const size_t nkeys = batch.key_cols.size();
            const size_t nrows = batch.row_count;

            // Compare boundary with previous block's last key.
            if (has_prev_row) {
                int boundary_cmp = 0;
                for (size_t c = 0; c < nkeys; ++c) {
                    const int vc = Value::compare(prev_key[c], batch.key_cols[c][0]);
                    if (vc != 0) {
                        boundary_cmp = schema_.columns[c].ascend ? vc : -vc;
                        break;
                    }
                }
                if (boundary_cmp >= 0) {
                    return makeError(StatusCode::kDataCorruption,
                                     "non-monotonic all_key order detected");
                }
            }

            // Verify intra-block key monotonicity and value readability without copying keys.
            for (size_t r = 0; r < nrows; ++r) {
                if (r > 0) {
                    int cmp = 0;
                    for (size_t c = 0; c < nkeys; ++c) {
                        const int vc =
                            Value::compare(batch.key_cols[c][r - 1], batch.key_cols[c][r]);
                        if (vc != 0) {
                            cmp = schema_.columns[c].ascend ? vc : -vc;
                            break;
                        }
                    }
                    if (cmp >= 0) {
                        return makeError(StatusCode::kDataCorruption,
                                         "non-monotonic all_key order detected");
                    }
                }
                const uint64_t flag = batch.flags[r];
                const bool is_emb = batch.is_embedded[r] != 0U;
                static const std::string kEmptyStr;
                const std::string& ext_fn = is_emb ? kEmptyStr : batch.external_filenames[r];
                auto val = resolveValueFromMeta(
                    blk, flag, is_emb, ext_fn, batch.offsets[r], batch.lengths[r]);
                if (val.hasError()) {
                    return makeError(std::move(val.error()));
                }
                if (options_.verify_row_checksums && RowFlag::hasChecksum(flag)) {
                    std::vector<Value> row_key(nkeys);
                    for (size_t c = 0; c < nkeys; ++c) {
                        row_key[c] = batch.key_cols[c][r];
                    }
                    const uint64_t expected = computeRowChecksum(schema_, row_key, val.value());
                    if (expected != batch.checksums[r]) {
                        return makeError(StatusCode::kDataCorruption,
                                         "row checksum verification failed");
                    }
                }
            }

            std::vector<Value> last_key;
            last_key.reserve(nkeys);
            for (size_t c = 0; c < nkeys; ++c) {
                last_key.push_back(std::move(batch.key_cols[c][nrows - 1]));
            }
            has_prev_row = true;
            prev_key = last_key;
            seen.emplace(pos, SeenBlock{kind, blen, nrows, std::move(last_key)});
            report.data_blocks_verified++;
            report.total_rows_verified += nrows;
        } else {
            uint64_t sum_rows = 0;
            std::vector<Value> last_key;
            for (size_t r = 0; r < blk.rowCount(); ++r) {
                auto entry_res = blk.getInternalRow(r);
                if (entry_res.hasError()) {
                    return makeError(std::move(entry_res.error()));
                }
                const InternalRow& entry = entry_res.value();
                if (RowFlag::hasChecksum(entry.flag) || RowFlag::boolValue(entry.flag)) {
                    return makeError(StatusCode::kDataCorruption,
                                     "IndexBlock Flag C and B bits must be 0");
                }
                if (entry.filename != kCurrentKeyFilename) {
                    return makeError(StatusCode::kDataCorruption,
                                     "IndexBlock entry filename must be @2");
                }
                const DataType dt = RowFlag::dataType(entry.flag);
                if (dt != DataType::kDataBlock && dt != DataType::kIndexBlock) {
                    return makeError(StatusCode::kDataCorruption,
                                     "IndexBlock entry must point to DataBlock or IndexBlock");
                }
                auto it = seen.find(entry.offset);
                if (it == seen.end()) {
                    return makeError(StatusCode::kDataCorruption,
                                     "IndexBlock points to unseen or out-of-order child block");
                }
                const SeenBlock& child = it->second;
                if (child.length != entry.length) {
                    return makeError(StatusCode::kDataCorruption,
                                     "IndexBlock child length mismatch");
                }
                const BlockKind expected_kind =
                    (dt == DataType::kDataBlock) ? BlockKind::kData : BlockKind::kIndex;
                if (child.kind != expected_kind) {
                    return makeError(StatusCode::kDataCorruption, "IndexBlock child kind mismatch");
                }
                if (child.total_rows != entry.checksum) {
                    return makeError(StatusCode::kDataCorruption,
                                     "IndexBlock subtree row count mismatch");
                }
                if (compareAllKeys(schema_, child.last_all_key, entry.all_key) != 0) {
                    return makeError(StatusCode::kDataCorruption,
                                     "IndexBlock key does not match child block last key");
                }
                sum_rows += entry.checksum;
                last_key = entry.all_key;
            }
            seen.emplace(pos, SeenBlock{kind, blen, sum_rows, std::move(last_key)});
            report.index_blocks_verified++;

            if (kind == BlockKind::kRootIndex) {
                if (pos != locator_.root_index.offset || blen != locator_.root_index.length) {
                    return makeError(StatusCode::kDataCorruption,
                                     "RootIndex position does not match Locator");
                }
                if (sum_rows != report.total_rows_verified) {
                    return makeError(StatusCode::kDataCorruption,
                                     "RootIndex total row count mismatch");
                }
            }
        }
    }

    const uint64_t final_pos = use_mmap ? mmap_pos : seq->position();
    if (final_pos != end_of_root) {
        return makeError(StatusCode::kDataCorruption, "blocks do not align with RootIndex end");
    }
    if (report.total_rows_verified != stats_.row_count) {
        return makeError(StatusCode::kDataCorruption, "Statistics RowCount mismatch");
    }
    report.bloom_filters_verified = bloom_filters_.size();
    return report;
}

Result<Void> SSTableV2Reader::appendMetadataUpdate(
    std::string_view key_file_path,
    const std::optional<UserDefinedData>& new_user_data,
    const std::optional<std::vector<BloomFilter>>& new_bloom_filters,
    FileSystemPtr fs,
    bool sync_on_close) {
    FileSystemPtr resolved_fs = fs ? std::move(fs) : defaultLocalFileSystem();
    auto existing = open(key_file_path, {}, resolved_fs);
    if (existing.hasError()) {
        return makeError(std::move(existing.error()));
    }
    Locator new_loc = existing.value()->locator();
    existing.value().reset();

    auto file_res = resolved_fs->openAppendable(key_file_path);
    if (file_res.hasError()) {
        return makeError(std::move(file_res.error()));
    }
    WritableFile& file = *file_res.value();

    auto writeChunk = [&](std::string_view data) -> Result<RegionHandle> {
        const uint64_t off = file.offset();
        if (auto r = file.append(data); r.hasError()) {
            return makeError(std::move(r.error()));
        }
        return RegionHandle{off, data.size()};
    };

    if (new_bloom_filters.has_value()) {
        new_loc.bloom_filters.clear();
        for (const auto& bf : *new_bloom_filters) {
            auto h = writeChunk(bf.encode());
            if (h.hasError()) {
                return makeError(std::move(h.error()));
            }
            new_loc.bloom_filters.push_back(h.value());
        }
    }

    if (new_user_data.has_value()) {
        auto h = writeChunk(encodeUserDefinedSection(*new_user_data));
        if (h.hasError()) {
            return makeError(std::move(h.error()));
        }
        new_loc.user_defined_data = h.value();
    }

    auto loc_h = writeChunk(new_loc.encode());
    if (loc_h.hasError()) {
        return makeError(std::move(loc_h.error()));
    }

    Tail new_tail;
    new_tail.locator_offset = loc_h.value().offset;
    new_tail.locator_length = loc_h.value().length;
    new_tail.version = kFormatVersion;
    new_tail.magic = kTailMagic;
    if (auto h = writeChunk(new_tail.encode()); h.hasError()) {
        return makeError(std::move(h.error()));
    }

    if (sync_on_close) {
        if (auto r = file.sync(); r.hasError()) {
            (void)file.close();
            return r;
        }
    }
    return file.close();
}

} // namespace pl::sstv2
