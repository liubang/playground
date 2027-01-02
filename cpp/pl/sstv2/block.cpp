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

#include "cpp/pl/sstv2/block.h"

#include <algorithm>
#include <array>
#include <cstring>
#include <deque>
#include <unordered_map>

#include "cpp/pl/sstv2/encoding.h"

namespace pl::sstv2 {

namespace {

uint32_t magicForKind(BlockKind kind) {
    switch (kind) {
        case BlockKind::kData:
            return kDataBlockMagic;
        case BlockKind::kIndex:
            return kIndexBlockMagic;
        case BlockKind::kRootIndex:
            return kRootIndexMagic;
    }
    return kDataBlockMagic;
}

bool isValidBlockMagic(uint32_t magic) {
    return magic == kDataBlockMagic || magic == kIndexBlockMagic || magic == kRootIndexMagic;
}

void appendArithmeticValue(ArithmeticColumnData* col, const Value& v) {
    const auto& var = v.asVariant();
    switch (col->type) {
        case DataType::kBool:
            col->appendBool(var.asBool());
            break;
        case DataType::kInt8:
            col->appendInt8(var.asInt8());
            break;
        case DataType::kUInt8:
            col->appendUInt8(var.asUInt8());
            break;
        case DataType::kInt16:
            col->appendInt16(var.asInt16());
            break;
        case DataType::kUInt16:
            col->appendUInt16(var.asUInt16());
            break;
        case DataType::kInt32:
            col->appendInt32(var.asInt32());
            break;
        case DataType::kUInt32:
            col->appendUInt32(var.asUInt32());
            break;
        case DataType::kInt64:
            col->appendInt64(var.asInt64());
            break;
        case DataType::kUInt64:
            col->appendUInt64(var.asUInt64());
            break;
        case DataType::kFloat:
            col->appendFloat(var.asFloat());
            break;
        case DataType::kDouble:
            col->appendDouble(var.asDouble());
            break;
        case DataType::kLongDouble:
            col->appendLongDouble(var.asLongDouble());
            break;
        default:
            break;
    }
}

std::string serializeVarOrCompoundCell(const Value& v) {
    std::string out;
    v.encodePayload(&out);
    return out;
}

inline constexpr size_t kMaxPrefixSlots = static_cast<size_t>(kMaxPrefixCompressRounds) + 1U;

// Stack-allocated segment list (zero heap allocation; at most 16 prefix slots).
struct FixedSegments {
    std::array<PrefixSegment, kMaxPrefixSlots> items{};
    size_t count{0};
};

Result<FixedSegments> readCellSegmentsFixed(const CompoundPatternReader& reader, size_t row_idx) {
    const size_t num_subs = reader.subPatternCount();
    if ((num_subs & 1U) != 0U || num_subs == 0 || (num_subs / 2U) > kMaxPrefixSlots) {
        return makeError(StatusCode::kDataCorruption, "invalid varlen compound sub-pattern count");
    }
    FixedSegments out;
    out.count = num_subs / 2U;
    for (size_t s = 0; s < out.count; ++s) {
        uint64_t off = 0;
        uint64_t len = 0;
        if (!reader.subReader(s * 2U).getUInt64Fast(row_idx, &off) ||
            !reader.subReader(s * 2U + 1U).getUInt64Fast(row_idx, &len)) {
            return makeError(StatusCode::kDataCorruption, "failed decoding varlen segment");
        }
        out.items[s] = PrefixSegment{off, len};
    }
    return out;
}

// Zero-allocation short-circuit comparison of a segmented byte string against `target`.
Result<int> compareCellSegmentsZeroAlloc(const CompoundPatternReader& reader,
                                         size_t row_idx,
                                         std::string_view block_data,
                                         std::string_view target) {
    const size_t num_subs = reader.subPatternCount();
    if ((num_subs & 1U) != 0U || num_subs == 0) {
        return makeError(StatusCode::kDataCorruption, "invalid varlen compound sub-pattern count");
    }
    const size_t num_slots = num_subs / 2U;
    size_t target_pos = 0;
    for (size_t s = 0; s < num_slots; ++s) {
        uint64_t seg_len = 0;
        if (!reader.subReader(s * 2U + 1U).getUInt64Fast(row_idx, &seg_len)) {
            return makeError(StatusCode::kDataCorruption, "failed reading segment length");
        }
        if (seg_len == 0) {
            continue;
        }
        uint64_t seg_off = 0;
        if (!reader.subReader(s * 2U).getUInt64Fast(row_idx, &seg_off)) {
            return makeError(StatusCode::kDataCorruption, "failed reading segment offset");
        }
        if (seg_off > block_data.size() || seg_len > block_data.size() - seg_off) {
            return makeError(StatusCode::kDataCorruption, "segment offset out of block bounds");
        }
        const std::string_view chunk =
            block_data.substr(static_cast<size_t>(seg_off), static_cast<size_t>(seg_len));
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
            return 1;
        }
    }
    return (target_pos < target.size()) ? -1 : 0;
}

Result<std::string> reconstructFixedSegments(std::string_view block_data,
                                             const FixedSegments& segs) {
    size_t total = 0;
    for (size_t s = 0; s < segs.count; ++s) {
        const auto& seg = segs.items[s];
        if (seg.length > 0 &&
            (seg.offset > block_data.size() || seg.length > block_data.size() - seg.offset)) {
            return makeError(StatusCode::kDataCorruption, "segment offset out of block bounds");
        }
        total += static_cast<size_t>(seg.length);
    }
    std::string out;
    out.reserve(total);
    for (size_t s = 0; s < segs.count; ++s) {
        const auto& seg = segs.items[s];
        if (seg.length > 0) {
            out.append(block_data.substr(static_cast<size_t>(seg.offset),
                                         static_cast<size_t>(seg.length)));
        }
    }
    return out;
}

uint64_t computeBlockCrc(std::string_view uncompressed_block) {
    // Checksum field is at bytes [44..52). Compute CRC with that 8-byte region zeroed.
    const auto* ptr = reinterpret_cast<const uint8_t*>(uncompressed_block.data());
    uint64_t crc = crc64Update(0, ptr, 44);
    const uint64_t zero = 0;
    crc = crc64Update(crc, &zero, sizeof(zero));
    crc = crc64Update(crc, ptr + kBlockHeaderSize, uncompressed_block.size() - kBlockHeaderSize);
    return crc;
}

} // namespace

void BlockHeader::encode(uint8_t* dst) const {
    encodeFixed32(dst + 0, magic);
    encodeFixed64(dst + 4, flags);
    encodeFixed64(dst + 12, row_count);
    encodeFixed64(dst + 20, offset_table_pos);
    encodeFixed64(dst + 28, uncompressed_length);
    encodeFixed64(dst + 36, compressed_length);
    encodeFixed64(dst + 44, checksum);
}

Result<BlockHeader> BlockHeader::decode(std::string_view data) {
    if (data.size() < kBlockHeaderSize) {
        return makeError(StatusCode::kDataCorruption, "block shorter than 52-byte header");
    }
    const auto* src = reinterpret_cast<const uint8_t*>(data.data());
    BlockHeader h;
    h.magic = decodeFixed32(src + 0);
    if (!isValidBlockMagic(h.magic)) {
        return makeError(StatusCode::kDataCorruption, "invalid block magic code");
    }
    h.flags = decodeFixed64(src + 4);
    h.row_count = decodeFixed64(src + 12);
    h.offset_table_pos = decodeFixed64(src + 20);
    h.uncompressed_length = decodeFixed64(src + 28);
    h.compressed_length = decodeFixed64(src + 36);
    h.checksum = decodeFixed64(src + 44);

    if (h.uncompressed_length < kBlockHeaderSize) {
        return makeError(StatusCode::kDataCorruption, "invalid uncompressed block length");
    }
    if (h.compression() == CompressionType::kNone && h.compressed_length != 0) {
        return makeError(StatusCode::kDataCorruption,
                         "compressed_length must be 0 when block is uncompressed");
    }
    if (h.compression() != CompressionType::kNone && h.compressed_length < kBlockHeaderSize) {
        return makeError(StatusCode::kDataCorruption, "invalid compressed block length");
    }
    return h;
}

BlockBuilder::BlockBuilder(const InternalSchema* schema, BlockKind kind, BlockBuildOptions options)
    : schema_(schema), kind_(kind), options_(options) {}

void BlockBuilder::reset() {
    rows_.clear();
    estimated_bytes_ = kBlockHeaderSize;
}

size_t estimateBlockRowSize(const BlockInputRow& row) {
    size_t est = 32; // Flag + Offset + Length + Checksum
    for (const auto& k : row.internal.all_key) {
        est += k.userVisibleSize() + 4;
    }
    est += row.internal.filename.size() + 4;
    if (row.embedded_value.has_value()) {
        est += row.embedded_value->userVisibleSize() + 4;
    }
    return est;
}

void BlockBuilder::addRow(BlockInputRow row) {
    estimated_bytes_ += estimateBlockRowSize(row);
    rows_.push_back(std::move(row));
}

Result<std::string> BlockBuilder::finish() {
    return encode(*schema_, kind_, options_, rows_);
}

Result<std::string> BlockBuilder::encode(const InternalSchema& schema,
                                         BlockKind kind,
                                         const BlockBuildOptions& options,
                                         std::span<const BlockInputRow> rows) {
    const size_t nrows = rows.size();
    const size_t ncols = schema.columnCount();

    // 1 & 2. Collect and prefix-compress variable-length & compound cells (deduplicated).
    std::string data_table;
    uint8_t actual_prefix_rounds = 0;
    std::vector<std::vector<size_t>> cell_to_var_idx(ncols);
    std::vector<PrefixSegment> flat_segments; // Used when max_prefix_compress_rounds == 0
    MultiPrefixCompressResult pfx;            // Used when max_prefix_compress_rounds > 0

    // Storage for serialized compound cells (String/U16String/U32String/Binary are viewed
    // zero-copy). Uses std::deque so string_views remain valid across push_back (even with SSO).
    std::deque<std::string> owned_var_storage;
    auto viewCellBytes = [&](size_t c, size_t r) -> std::string_view {
        if (c == schema.filenameColIndex()) {
            return rows[r].internal.filename;
        }
        const Value& v = rows[r].internal.all_key[c];
        if (isVariableSizeType(v.type())) {
            return v.asVariant().asBytes();
        }
        owned_var_storage.push_back(serializeVarOrCompoundCell(v));
        return owned_var_storage.back();
    };

    if (options.max_prefix_compress_rounds == 0) {
        std::unordered_map<std::string_view, size_t> dedup;
        dedup.reserve(nrows + 8U);
        flat_segments.reserve(nrows + 8U);
        for (size_t c = 0; c < ncols; ++c) {
            const DataType dt = schema.columns[c].type;
            if (!isVariableSizeType(dt) && !isCompoundType(dt)) {
                continue;
            }
            cell_to_var_idx[c].resize(nrows, 0);
            for (size_t r = 0; r < nrows; ++r) {
                const std::string_view sv = viewCellBytes(c, r);
                auto [it, inserted] = dedup.emplace(sv, flat_segments.size());
                if (inserted) {
                    const uint64_t off = data_table.size();
                    data_table.append(sv);
                    flat_segments.push_back(PrefixSegment{off, sv.size()});
                }
                cell_to_var_idx[c][r] = it->second;
            }
        }
    } else {
        std::vector<std::string> unique_var_items;
        std::unordered_map<std::string_view, size_t> dedup;
        dedup.reserve(nrows + 8U);
        unique_var_items.reserve(nrows + 8U);
        for (size_t c = 0; c < ncols; ++c) {
            const DataType dt = schema.columns[c].type;
            if (!isVariableSizeType(dt) && !isCompoundType(dt)) {
                continue;
            }
            cell_to_var_idx[c].resize(nrows, 0);
            for (size_t r = 0; r < nrows; ++r) {
                const std::string_view sv = viewCellBytes(c, r);
                auto [it, inserted] = dedup.emplace(sv, unique_var_items.size());
                if (inserted) {
                    unique_var_items.emplace_back(sv);
                }
                cell_to_var_idx[c][r] = it->second;
            }
        }
        MultiPrefixCompressOptions pfx_opts;
        pfx_opts.max_rounds = options.max_prefix_compress_rounds;
        pfx_opts.converge_ratio = options.prefix_converge_ratio;
        pfx = multiPrefixCompress(unique_var_items, pfx_opts);
        actual_prefix_rounds = pfx.rounds;
        data_table = std::move(pfx.pool);
    }

    // 3. Append embedded values to DataTable (DataBlock only, zero-copy for String/Binary).
    const uint64_t prefix_pool_base = kBlockHeaderSize;

    std::vector<uint64_t> resolved_offsets(nrows, 0);
    std::vector<uint64_t> resolved_lengths(nrows, 0);
    for (size_t r = 0; r < nrows; ++r) {
        resolved_offsets[r] = rows[r].internal.offset;
        resolved_lengths[r] = rows[r].internal.length;
    }

    if (kind == BlockKind::kData) {
        struct EmbeddedEntry {
            size_t row_idx;
            DataType type;
            std::string_view encoded;
            const Value* val_ptr;
        };
        std::deque<std::string> owned_embedded_payloads;
        std::vector<EmbeddedEntry> fixed_entries;
        std::vector<EmbeddedEntry> var_entries;
        var_entries.reserve(nrows);

        for (size_t r = 0; r < nrows; ++r) {
            if (rows[r].internal.filename == kEmbeddedFilename &&
                rows[r].embedded_value.has_value()) {
                const Value& v = *rows[r].embedded_value;
                const DataType vt = v.type();
                std::string_view payload_view;
                if (isVariableSizeType(vt)) {
                    payload_view = v.asVariant().asBytes();
                } else {
                    std::string payload;
                    v.encodePayload(&payload);
                    owned_embedded_payloads.push_back(std::move(payload));
                    payload_view = owned_embedded_payloads.back();
                }
                EmbeddedEntry entry{r, vt, payload_view, &v};
                if (isFixedSizeType(vt)) {
                    fixed_entries.push_back(entry);
                } else {
                    var_entries.push_back(entry);
                }
            }
        }

        if (!fixed_entries.empty()) {
            std::sort(fixed_entries.begin(),
                      fixed_entries.end(),
                      [](const EmbeddedEntry& a, const EmbeddedEntry& b) {
                          if (a.type != b.type) {
                              return static_cast<uint8_t>(a.type) < static_cast<uint8_t>(b.type);
                          }
                          return Value::compare(*a.val_ptr, *b.val_ptr) < 0;
                      });
            for (const auto& e : fixed_entries) {
                const uint64_t off = kBlockHeaderSize + data_table.size();
                data_table.append(e.encoded);
                resolved_offsets[e.row_idx] = off;
                resolved_lengths[e.row_idx] = e.encoded.size();
            }
        }

        if (!var_entries.empty()) {
            std::sort(var_entries.begin(),
                      var_entries.end(),
                      [](const EmbeddedEntry& a, const EmbeddedEntry& b) {
                          if (a.type != b.type) {
                              return static_cast<uint8_t>(a.type) < static_cast<uint8_t>(b.type);
                          }
                          return a.encoded < b.encoded;
                      });

            for (size_t i = 0; i < var_entries.size(); ++i) {
                const auto& e = var_entries[i];
                if (i > 0 && var_entries[i - 1].type == e.type &&
                    var_entries[i - 1].encoded == e.encoded) {
                    resolved_offsets[e.row_idx] = resolved_offsets[var_entries[i - 1].row_idx];
                    resolved_lengths[e.row_idx] = resolved_lengths[var_entries[i - 1].row_idx];
                } else {
                    const uint64_t off = kBlockHeaderSize + data_table.size();
                    data_table.append(e.encoded);
                    resolved_offsets[e.row_idx] = off;
                    resolved_lengths[e.row_idx] = e.encoded.size();
                }
            }
        }
    }

    // 4. Encode Column Storage Area (one unit per schema column, Section 4.1.3).
    std::string col_storage;
    std::vector<uint64_t> unit_offsets;
    unit_offsets.reserve(ncols + 1);
    const uint64_t col_storage_base = kBlockHeaderSize + data_table.size();

    for (size_t c = 0; c < ncols; ++c) {
        unit_offsets.push_back(col_storage_base + col_storage.size());
        const DataType dt = schema.columns[c].type;

        if (isArithmeticType(dt)) {
            ArithmeticColumnData col = ArithmeticColumnData::create(dt, nrows);
            for (size_t r = 0; r < nrows; ++r) {
                if (c < schema.allKeyCount()) {
                    appendArithmeticValue(&col, rows[r].internal.all_key[c]);
                } else if (c == schema.flagColIndex()) {
                    col.appendUInt64(rows[r].internal.flag);
                } else if (c == schema.offsetColIndex()) {
                    col.appendUInt64(resolved_offsets[r]);
                } else if (c == schema.lengthColIndex()) {
                    col.appendUInt64(resolved_lengths[r]);
                } else if (c == schema.checksumColIndex()) {
                    col.appendUInt64(rows[r].internal.checksum);
                }
            }
            auto enc =
                encodeBestPattern(col, options.enable_pattern_storage, options.pfor_group_size);
            if (enc.hasError()) {
                return makeError(std::move(enc.error()));
            }
            col_storage.append(enc.value());
        } else if (dt == DataType::kVersion) {
            ArithmeticColumnData major_col = ArithmeticColumnData::create(DataType::kUInt64, nrows);
            ArithmeticColumnData minor_col = ArithmeticColumnData::create(DataType::kUInt64, nrows);
            for (size_t r = 0; r < nrows; ++r) {
                const Version v = rows[r].internal.all_key[c].asVariant().asVersion();
                major_col.appendUInt64(v.major);
                minor_col.appendUInt64(v.minor);
            }
            auto enc = encodeCompoundPattern({std::move(major_col), std::move(minor_col)},
                                             options.enable_pattern_storage,
                                             options.pfor_group_size);
            if (enc.hasError()) {
                return makeError(std::move(enc.error()));
            }
            col_storage.append(enc.value());
        } else if (dt == DataType::kTime) {
            ArithmeticColumnData sec_col = ArithmeticColumnData::create(DataType::kInt64, nrows);
            ArithmeticColumnData ns_col = ArithmeticColumnData::create(DataType::kUInt32, nrows);
            for (size_t r = 0; r < nrows; ++r) {
                const Time t = rows[r].internal.all_key[c].asVariant().asTime();
                sec_col.appendInt64(t.seconds);
                ns_col.appendUInt32(t.nanoseconds);
            }
            auto enc = encodeCompoundPattern({std::move(sec_col), std::move(ns_col)},
                                             options.enable_pattern_storage,
                                             options.pfor_group_size);
            if (enc.hasError()) {
                return makeError(std::move(enc.error()));
            }
            col_storage.append(enc.value());
        } else if (isVariableSizeType(dt) || isCompoundType(dt)) {
            const size_t num_slots = static_cast<size_t>(actual_prefix_rounds) + 1U;
            std::vector<ArithmeticColumnData> subs;
            subs.reserve(num_slots * 2U);
            for (size_t s = 0; s < num_slots; ++s) {
                ArithmeticColumnData off_col =
                    ArithmeticColumnData::create(DataType::kUInt64, nrows);
                ArithmeticColumnData len_col =
                    ArithmeticColumnData::create(DataType::kUInt64, nrows);
                for (size_t r = 0; r < nrows; ++r) {
                    const size_t item_idx = cell_to_var_idx[c][r];
                    const PrefixSegment& seg = (options.max_prefix_compress_rounds == 0)
                                                   ? flat_segments[item_idx]
                                                   : pfx.segments[item_idx][s];
                    if (seg.length == 0) {
                        off_col.appendUInt64(0);
                        len_col.appendUInt64(0);
                    } else {
                        off_col.appendUInt64(prefix_pool_base + seg.offset);
                        len_col.appendUInt64(seg.length);
                    }
                }
                subs.push_back(std::move(off_col));
                subs.push_back(std::move(len_col));
            }
            auto enc = encodeCompoundPattern(
                subs, options.enable_pattern_storage, options.pfor_group_size);
            if (enc.hasError()) {
                return makeError(std::move(enc.error()));
            }
            col_storage.append(enc.value());
        } else {
            return makeError(StatusCode::kInvalidArg, "unsupported column type in block");
        }
    }

    // 5. Duplicate RowKey Bitmap (optional, Section 4.1.4).
    std::string rk_bitmap;
    const bool write_bitmap = options.enable_rk_bitmap;
    if (write_bitmap) {
        unit_offsets.push_back(col_storage_base + col_storage.size());
        const size_t bm_bytes = (nrows + 7U) / 8U;
        rk_bitmap.assign(bm_bytes, '\0');
        uint8_t cur_bit = 0;
        for (size_t r = 0; r < nrows; ++r) {
            if (r > 0 && compareRowKeys(
                             schema, rows[r - 1].internal.all_key, rows[r].internal.all_key) != 0) {
                cur_bit ^= 1U;
            }
            if (cur_bit != 0U) {
                rk_bitmap[r / 8U] =
                    static_cast<char>(static_cast<uint8_t>(rk_bitmap[r / 8U]) | (1U << (r % 8U)));
            }
        }
    }

    // 6. Offset table (varint64 array, Section 4.1.5).
    const uint64_t offset_table_pos = col_storage_base + col_storage.size() + rk_bitmap.size();
    std::string offset_table;
    offset_table.reserve(unit_offsets.size() * 3);
    for (uint64_t off : unit_offsets) {
        appendVarint64(&offset_table, off);
    }

    // 7. Assemble uncompressed block and compute CRC-64 before optional compression.
    const uint64_t uncompressed_len = offset_table_pos + offset_table.size();
    std::string uncompressed;
    uncompressed.reserve(static_cast<size_t>(uncompressed_len));
    uncompressed.resize(kBlockHeaderSize, '\0');
    uncompressed.append(data_table);
    uncompressed.append(col_storage);
    uncompressed.append(rk_bitmap);
    uncompressed.append(offset_table);

    BlockHeader hdr;
    hdr.magic = magicForKind(kind);
    hdr.flags = BlockHeader::makeFlags(
        options.enable_pattern_storage, write_bitmap, actual_prefix_rounds, options.compression);
    hdr.row_count = nrows;
    hdr.offset_table_pos = offset_table_pos;
    hdr.uncompressed_length = uncompressed_len;
    hdr.compressed_length = 0;
    hdr.checksum = 0;

    if (options.compression == CompressionType::kNone) {
        hdr.encode(reinterpret_cast<uint8_t*>(uncompressed.data()));
        hdr.checksum = computeBlockCrc(uncompressed);
        hdr.encode(reinterpret_cast<uint8_t*>(uncompressed.data()));
        return uncompressed;
    }

    const std::string_view payload(uncompressed.data() + kBlockHeaderSize,
                                   uncompressed.size() - kBlockHeaderSize);
    auto comp = compressPayload(options.compression, payload, options.zstd_level);
    if (comp.hasError()) {
        return makeError(std::move(comp.error()));
    }
    hdr.compressed_length = kBlockHeaderSize + comp.value().size();
    hdr.encode(reinterpret_cast<uint8_t*>(uncompressed.data()));
    hdr.checksum = computeBlockCrc(uncompressed);

    std::string final_block;
    final_block.reserve(static_cast<size_t>(hdr.compressed_length));
    final_block.resize(kBlockHeaderSize, '\0');
    hdr.encode(reinterpret_cast<uint8_t*>(final_block.data()));
    final_block.append(comp.value());
    return final_block;
}

Result<std::vector<uint64_t>> BlockReader::decodeOffsetTable(std::string_view offset_table_bytes,
                                                             size_t expected_entries) {
    std::string_view view = offset_table_bytes;
    std::vector<uint64_t> offsets;
    offsets.reserve(expected_entries);
    for (size_t i = 0; i < expected_entries; ++i) {
        auto v = decodeVarint64(&view);
        if (v.hasError()) {
            return makeError(std::move(v.error()));
        }
        offsets.push_back(v.value());
    }
    if (!view.empty()) {
        return makeError(StatusCode::kDataCorruption, "trailing bytes in block offset table");
    }
    return offsets;
}

Result<std::vector<Value>> BlockReader::decodeSingleColumn(
    DataType col_type,
    uint64_t row_count,
    std::string_view unit_bytes,
    std::string_view data_table_with_header) {
    std::vector<Value> out;
    out.reserve(static_cast<size_t>(row_count));

    if (isArithmeticType(col_type)) {
        auto pr = PatternReader::open(col_type, unit_bytes);
        if (pr.hasError()) {
            return makeError(std::move(pr.error()));
        }
        auto vals = pr.value().decodeAll();
        if (vals.hasError()) {
            return makeError(std::move(vals.error()));
        }
        for (auto& v : vals.value()) {
            out.push_back(Value::fromVariant(std::move(v)));
        }
        return out;
    }

    auto cpr = CompoundPatternReader::open(unit_bytes);
    if (cpr.hasError()) {
        return makeError(std::move(cpr.error()));
    }
    const auto& cr = cpr.value();

    if (col_type == DataType::kVersion) {
        if (cr.subPatternCount() != 2) {
            return makeError(StatusCode::kDataCorruption, "Version column needs 2 sub-patterns");
        }
        auto majs = cr.subReader(0).decodeAllUInt64();
        auto mins = cr.subReader(1).decodeAllUInt64();
        if (majs.hasError() || mins.hasError()) {
            return makeError(StatusCode::kDataCorruption, "failed reading Version column");
        }
        for (size_t r = 0; r < static_cast<size_t>(row_count); ++r) {
            out.push_back(Value::fromVersion(Version{majs.value()[r], mins.value()[r]}));
        }
        return out;
    }

    if (col_type == DataType::kTime) {
        if (cr.subPatternCount() != 2) {
            return makeError(StatusCode::kDataCorruption, "Time column needs 2 sub-patterns");
        }
        auto secs = cr.subReader(0).decodeAllInt64();
        auto nss = cr.subReader(1).decodeAllUInt64();
        if (secs.hasError() || nss.hasError()) {
            return makeError(StatusCode::kDataCorruption, "failed reading Time column");
        }
        for (size_t r = 0; r < static_cast<size_t>(row_count); ++r) {
            out.push_back(
                Value::fromTime(Time{secs.value()[r], static_cast<uint32_t>(nss.value()[r])}));
        }
        return out;
    }

    // Variable-size or compound type: decode all segment offset/length sub-patterns in O(N) once.
    const size_t num_subs = cr.subPatternCount();
    if ((num_subs & 1U) != 0U || num_subs == 0 || (num_subs / 2U) > kMaxPrefixSlots) {
        return makeError(StatusCode::kDataCorruption, "invalid varlen compound sub-pattern count");
    }
    const size_t num_slots = num_subs / 2U;
    std::array<std::vector<uint64_t>, kMaxPrefixSlots> seg_offs;
    std::array<std::vector<uint64_t>, kMaxPrefixSlots> seg_lens;
    for (size_t s = 0; s < num_slots; ++s) {
        auto offs = cr.subReader(s * 2U).decodeAllUInt64();
        auto lens = cr.subReader(s * 2U + 1U).decodeAllUInt64();
        if (offs.hasError() || lens.hasError()) {
            return makeError(StatusCode::kDataCorruption, "failed decoding varlen segment stream");
        }
        seg_offs[s] = std::move(offs.value());
        seg_lens[s] = std::move(lens.value());
    }

    for (size_t r = 0; r < static_cast<size_t>(row_count); ++r) {
        size_t total = 0;
        for (size_t s = 0; s < num_slots; ++s) {
            const uint64_t len = seg_lens[s][r];
            if (len == 0) {
                continue;
            }
            const uint64_t off = seg_offs[s][r];
            if (off > data_table_with_header.size() || len > data_table_with_header.size() - off) {
                return makeError(StatusCode::kDataCorruption, "prefix segment out of block bounds");
            }
            total += static_cast<size_t>(len);
        }
        std::string bytes;
        bytes.reserve(total);
        for (size_t s = 0; s < num_slots; ++s) {
            const uint64_t len = seg_lens[s][r];
            if (len > 0) {
                bytes.append(data_table_with_header.data() + seg_offs[s][r],
                             static_cast<size_t>(len));
            }
        }
        if (col_type == DataType::kString) {
            out.push_back(Value::fromString(std::move(bytes)));
        } else if (col_type == DataType::kBinary) {
            out.push_back(Value::fromBinary(std::move(bytes)));
        } else {
            auto val = Value::decodePayload(col_type, bytes);
            if (val.hasError()) {
                return makeError(std::move(val.error()));
            }
            out.push_back(std::move(val.value()));
        }
    }
    return out;
}

Result<BlockReader> BlockReader::open(const InternalSchema* schema, std::string raw_block) {
    auto hdr_res = BlockHeader::decode(raw_block);
    if (hdr_res.hasError()) {
        return makeError(std::move(hdr_res.error()));
    }

    BlockReader reader;
    reader.schema_ = schema;
    reader.header_ = hdr_res.value();

    if (reader.header_.compression() == CompressionType::kNone) {
        if (raw_block.size() != reader.header_.uncompressed_length) {
            return makeError(StatusCode::kDataCorruption, "uncompressed block length mismatch");
        }
        reader.uncompressed_block_ = std::move(raw_block);
    } else {
        if (raw_block.size() != reader.header_.compressed_length) {
            return makeError(StatusCode::kDataCorruption, "compressed block length mismatch");
        }
        const std::string_view comp_payload(raw_block.data() + kBlockHeaderSize,
                                            raw_block.size() - kBlockHeaderSize);
        const size_t expected_payload =
            static_cast<size_t>(reader.header_.uncompressed_length - kBlockHeaderSize);
        auto decomp =
            decompressPayload(reader.header_.compression(), comp_payload, expected_payload);
        if (decomp.hasError()) {
            return makeError(std::move(decomp.error()));
        }
        reader.uncompressed_block_.reserve(static_cast<size_t>(reader.header_.uncompressed_length));
        reader.uncompressed_block_.append(raw_block.data(), kBlockHeaderSize);
        reader.uncompressed_block_.append(decomp.value());
    }

    return finishOpen(std::move(reader));
}

Result<BlockReader> BlockReader::openBorrowed(const InternalSchema* schema,
                                              std::shared_ptr<const void> owner,
                                              std::string_view raw_block) {
    auto hdr_res = BlockHeader::decode(raw_block);
    if (hdr_res.hasError()) {
        return makeError(std::move(hdr_res.error()));
    }

    BlockReader reader;
    reader.schema_ = schema;
    reader.header_ = hdr_res.value();

    if (reader.header_.compression() == CompressionType::kNone) {
        if (raw_block.size() != reader.header_.uncompressed_length) {
            return makeError(StatusCode::kDataCorruption, "uncompressed block length mismatch");
        }
        reader.borrowed_owner_ = std::move(owner);
        reader.borrowed_view_ = raw_block;
    } else {
        if (raw_block.size() != reader.header_.compressed_length) {
            return makeError(StatusCode::kDataCorruption, "compressed block length mismatch");
        }
        const std::string_view comp_payload = raw_block.substr(kBlockHeaderSize);
        const size_t expected_payload =
            static_cast<size_t>(reader.header_.uncompressed_length - kBlockHeaderSize);
        auto decomp =
            decompressPayload(reader.header_.compression(), comp_payload, expected_payload);
        if (decomp.hasError()) {
            return makeError(std::move(decomp.error()));
        }
        reader.uncompressed_block_.reserve(static_cast<size_t>(reader.header_.uncompressed_length));
        reader.uncompressed_block_.append(raw_block.data(), kBlockHeaderSize);
        reader.uncompressed_block_.append(decomp.value());
    }

    return finishOpen(std::move(reader));
}

Result<BlockReader> BlockReader::finishOpen(BlockReader reader) {
    const std::string_view bv = reader.blockView();

    // Verify 64-bit CRC over the entire uncompressed block.
    const uint64_t actual_crc = computeBlockCrc(bv);
    if (actual_crc != reader.header_.checksum) {
        return makeError(StatusCode::kDataCorruption, "block checksum mismatch");
    }

    if (reader.header_.offset_table_pos < kBlockHeaderSize ||
        reader.header_.offset_table_pos > bv.size()) {
        return makeError(StatusCode::kDataCorruption, "invalid offset_table_pos");
    }

    const size_t ncols = reader.schema_->columnCount();
    const bool has_bm = reader.header_.hasRowKeyBitmap();
    const size_t expected_entries = ncols + (has_bm ? 1U : 0U);
    const std::string_view ot_view(bv.data() + reader.header_.offset_table_pos,
                                   bv.size() - reader.header_.offset_table_pos);

    auto offsets = decodeOffsetTable(ot_view, expected_entries);
    if (offsets.hasError()) {
        return makeError(std::move(offsets.error()));
    }

    reader.unit_offsets_.assign(offsets.value().begin(),
                                offsets.value().begin() + static_cast<std::ptrdiff_t>(ncols));
    if (has_bm) {
        reader.rk_bitmap_offset_ = offsets.value()[ncols];
        const size_t expected_bm_bytes = (reader.header_.row_count + 7ULL) / 8ULL;
        if (reader.rk_bitmap_offset_ + expected_bm_bytes > reader.header_.offset_table_pos) {
            return makeError(StatusCode::kDataCorruption, "invalid rk_bitmap_offset");
        }
    }

    const uint64_t col_end = has_bm ? reader.rk_bitmap_offset_ : reader.header_.offset_table_pos;
    for (size_t c = 0; c < ncols; ++c) {
        const uint64_t start = reader.unit_offsets_[c];
        const uint64_t end = (c + 1 < ncols) ? reader.unit_offsets_[c + 1] : col_end;
        if (start > end || end > reader.header_.offset_table_pos) {
            return makeError(StatusCode::kDataCorruption, "column unit offset out of bounds");
        }
    }
    reader.col_area_end_ = col_end;
    reader.column_count_ = ncols;
    reader.lazy_columns_ = std::make_unique<LazyColumn[]>(ncols);
    return reader;
}

Result<const BlockReader::ColumnReaderVariant*> BlockReader::ensureColumn(size_t col_idx) const {
    if (col_idx >= column_count_) {
        return makeError(StatusCode::kInvalidArg, "column index out of bounds");
    }
    const LazyColumn& slot = lazy_columns_[col_idx];
    if (slot.state.load(std::memory_order_acquire) == 2U) {
        if (!slot.error.isOk()) {
            return makeError(slot.error);
        }
        return &slot.reader;
    }

    uint8_t expected = 0U;
    if (slot.state.compare_exchange_strong(
            expected, 1U, std::memory_order_acq_rel, std::memory_order_acquire)) {
        const uint64_t start = unit_offsets_[col_idx];
        const uint64_t end =
            (col_idx + 1U < column_count_) ? unit_offsets_[col_idx + 1U] : col_area_end_;
        const std::string_view bv = blockView();
        const std::string_view unit_view(bv.data() + start, end - start);
        const DataType dt = schema_->columns[col_idx].type;
        if (isArithmeticType(dt)) {
            auto pr = PatternReader::open(dt, unit_view);
            if (pr.hasError()) {
                slot.error = std::move(pr.error());
            } else if (pr.value().count() != header_.row_count) {
                slot.error = Status(StatusCode::kDataCorruption,
                                    "column pattern row count mismatches block header");
            } else {
                slot.reader.emplace<PatternReader>(std::move(pr.value()));
            }
        } else {
            auto cpr = CompoundPatternReader::open(unit_view);
            if (cpr.hasError()) {
                slot.error = std::move(cpr.error());
            } else {
                const size_t expected_subs =
                    (dt == DataType::kVersion || dt == DataType::kTime)
                        ? 2U
                        : (static_cast<size_t>(header_.prefixCompressRounds()) + 1U) * 2U;
                if (cpr.value().subPatternCount() != expected_subs) {
                    slot.error = Status(StatusCode::kDataCorruption,
                                        "compound column sub-pattern count mismatch");
                } else {
                    bool ok = true;
                    for (size_t s = 0; s < expected_subs; ++s) {
                        if (cpr.value().subReader(s).count() != header_.row_count) {
                            slot.error = Status(StatusCode::kDataCorruption,
                                                "sub-pattern row count mismatches block header");
                            ok = false;
                            break;
                        }
                    }
                    if (ok) {
                        slot.reader.emplace<CompoundPatternReader>(std::move(cpr.value()));
                    }
                }
            }
        }
        slot.state.store(2U, std::memory_order_release);
    } else {
        while (slot.state.load(std::memory_order_acquire) != 2U) {
        }
    }

    if (!slot.error.isOk()) {
        return makeError(slot.error);
    }
    return &slot.reader;
}

Result<Value> BlockReader::getCell(size_t col_idx, size_t row_idx) const {
    if (col_idx >= schema_->columnCount() || row_idx >= rowCount()) {
        return makeError(StatusCode::kInvalidArg, "block cell coordinates out of bounds");
    }
    auto col_res = ensureColumn(col_idx);
    if (col_res.hasError()) {
        return makeError(std::move(col_res.error()));
    }
    const DataType dt = schema_->columns[col_idx].type;
    if (isArithmeticType(dt)) {
        const auto& pr = std::get<PatternReader>(*col_res.value());
        auto v = pr.get(row_idx);
        if (v.hasError()) {
            return makeError(std::move(v.error()));
        }
        return Value::fromVariant(std::move(v.value()));
    }

    const auto& cr = std::get<CompoundPatternReader>(*col_res.value());
    if (dt == DataType::kVersion) {
        uint64_t maj = 0;
        uint64_t min = 0;
        if (!cr.subReader(0).getUInt64Fast(row_idx, &maj) ||
            !cr.subReader(1).getUInt64Fast(row_idx, &min)) {
            return makeError(StatusCode::kDataCorruption, "failed reading Version cell");
        }
        return Value::fromVersion(Version{maj, min});
    }
    if (dt == DataType::kTime) {
        int64_t sec = 0;
        uint64_t ns = 0;
        if (!cr.subReader(0).getInt64Fast(row_idx, &sec) ||
            !cr.subReader(1).getUInt64Fast(row_idx, &ns)) {
            return makeError(StatusCode::kDataCorruption, "failed reading Time cell");
        }
        return Value::fromTime(Time{sec, static_cast<uint32_t>(ns)});
    }

    auto segs = readCellSegmentsFixed(cr, row_idx);
    if (segs.hasError()) {
        return makeError(std::move(segs.error()));
    }
    auto raw = reconstructFixedSegments(blockView(), segs.value());
    if (raw.hasError()) {
        return makeError(std::move(raw.error()));
    }
    if (dt == DataType::kString) {
        return Value::fromString(std::move(raw.value()));
    }
    if (dt == DataType::kBinary) {
        return Value::fromBinary(std::move(raw.value()));
    }
    return Value::decodePayload(dt, raw.value());
}

Result<BlockReader::IndexTarget> BlockReader::getIndexTarget(size_t row_idx) const {
    if (row_idx >= rowCount()) {
        return makeError(StatusCode::kInvalidArg, "row index out of bounds");
    }
    auto flag_c = ensureColumn(schema_->flagColIndex());
    auto off_c = ensureColumn(schema_->offsetColIndex());
    auto len_c = ensureColumn(schema_->lengthColIndex());
    if (flag_c.hasError() || off_c.hasError() || len_c.hasError()) {
        return makeError(StatusCode::kDataCorruption, "failed opening index target columns");
    }
    uint64_t flag = 0;
    uint64_t off = 0;
    uint64_t len = 0;
    if (!std::get<PatternReader>(*flag_c.value()).getUInt64Fast(row_idx, &flag) ||
        !std::get<PatternReader>(*off_c.value()).getUInt64Fast(row_idx, &off) ||
        !std::get<PatternReader>(*len_c.value()).getUInt64Fast(row_idx, &len)) {
        return makeError(StatusCode::kDataCorruption, "failed reading index target columns");
    }
    return IndexTarget{RowFlag::dataType(flag), off, len};
}

Result<BlockReader::RowValueMeta> BlockReader::getRowValueMeta(size_t row_idx) const {
    if (row_idx >= rowCount()) {
        return makeError(StatusCode::kInvalidArg, "row index out of bounds");
    }
    auto flag_c = ensureColumn(schema_->flagColIndex());
    auto off_c = ensureColumn(schema_->offsetColIndex());
    auto len_c = ensureColumn(schema_->lengthColIndex());
    if (flag_c.hasError() || off_c.hasError() || len_c.hasError()) {
        return makeError(StatusCode::kDataCorruption, "failed opening row metadata columns");
    }

    RowValueMeta meta;
    if (!std::get<PatternReader>(*flag_c.value()).getUInt64Fast(row_idx, &meta.flag) ||
        !std::get<PatternReader>(*off_c.value()).getUInt64Fast(row_idx, &meta.offset) ||
        !std::get<PatternReader>(*len_c.value()).getUInt64Fast(row_idx, &meta.length)) {
        return makeError(StatusCode::kDataCorruption, "failed reading row metadata columns");
    }

    // Only touch the Checksum column when Flag.C == 1 (avoids opening Checksum on ColdGet!).
    if (RowFlag::hasChecksum(meta.flag)) {
        auto csum_c = ensureColumn(schema_->checksumColIndex());
        if (csum_c.hasError() ||
            !std::get<PatternReader>(*csum_c.value()).getUInt64Fast(row_idx, &meta.checksum)) {
            return makeError(StatusCode::kDataCorruption, "failed reading row checksum column");
        }
    }

    const DataType val_type = RowFlag::dataType(meta.flag);
    if (val_type == DataType::kNone || val_type == DataType::kBool) {
        meta.is_embedded = true;
        return meta;
    }

    auto fn_c = ensureColumn(schema_->filenameColIndex());
    if (fn_c.hasError()) {
        return makeError(std::move(fn_c.error()));
    }
    const std::string_view bv = blockView();
    const auto& fname_cr = std::get<CompoundPatternReader>(*fn_c.value());
    auto is_emb = compareCellSegmentsZeroAlloc(fname_cr, row_idx, bv, kEmbeddedFilename);
    if (is_emb.hasError()) {
        return makeError(std::move(is_emb.error()));
    }
    meta.is_embedded = (is_emb.value() == 0);
    if (!meta.is_embedded) {
        auto segs = readCellSegmentsFixed(fname_cr, row_idx);
        if (segs.hasError()) {
            return makeError(std::move(segs.error()));
        }
        auto fn = reconstructFixedSegments(bv, segs.value());
        if (fn.hasError()) {
            return makeError(std::move(fn.error()));
        }
        meta.external_filename = std::move(fn.value());
    }
    return meta;
}

Result<std::vector<uint64_t>> BlockReader::decodeUInt64Column(size_t col_idx) const {
    auto pr = getPatternReader(col_idx);
    if (pr.hasError()) {
        return makeError(std::move(pr.error()));
    }
    return pr.value()->decodeAllUInt64();
}

Result<const PatternReader*> BlockReader::getPatternReader(size_t col_idx) const {
    auto col_res = ensureColumn(col_idx);
    if (col_res.hasError()) {
        return makeError(std::move(col_res.error()));
    }
    if (!std::holds_alternative<PatternReader>(*col_res.value())) {
        return makeError(StatusCode::kInvalidArg, "column is not an arithmetic pattern");
    }
    return &std::get<PatternReader>(*col_res.value());
}

Result<std::string_view> BlockReader::getEmbeddedRawBytes(uint64_t offset, uint64_t length) const {
    const std::string_view bv = blockView();
    if (offset > bv.size() || length > bv.size() - offset) {
        return makeError(StatusCode::kDataCorruption, "embedded value offset out of block bounds");
    }
    return std::string_view(bv.data() + offset, static_cast<size_t>(length));
}

Result<BlockReader::DecodedDataBatch> BlockReader::decodeDataBatch() const {
    DecodedDataBatch batch;
    const size_t nrows = rowCount();
    batch.row_count = nrows;
    if (nrows == 0) {
        return batch;
    }

    const size_t nkeys = schema_->allKeyCount();
    batch.key_cols.resize(nkeys);
    for (size_t c = 0; c < nkeys; ++c) {
        auto col_res = ensureColumn(c);
        if (col_res.hasError()) {
            return makeError(std::move(col_res.error()));
        }
        const DataType dt = schema_->columns[c].type;
        auto& col_out = batch.key_cols[c];
        col_out.reserve(nrows);

        if (isArithmeticType(dt)) {
            const auto& pr = std::get<PatternReader>(*col_res.value());
            auto vals = pr.decodeAll();
            if (vals.hasError()) {
                return makeError(std::move(vals.error()));
            }
            for (auto& v : vals.value()) {
                col_out.push_back(Value::fromVariant(std::move(v)));
            }
        } else {
            const auto& cr = std::get<CompoundPatternReader>(*col_res.value());
            if (dt == DataType::kVersion) {
                auto majs = cr.subReader(0).decodeAllUInt64();
                auto mins = cr.subReader(1).decodeAllUInt64();
                if (majs.hasError() || mins.hasError()) {
                    return makeError(StatusCode::kDataCorruption, "failed decoding Version column");
                }
                for (size_t r = 0; r < nrows; ++r) {
                    col_out.push_back(
                        Value::fromVersion(Version{majs.value()[r], mins.value()[r]}));
                }
            } else if (dt == DataType::kTime) {
                auto secs = cr.subReader(0).decodeAllInt64();
                auto nss = cr.subReader(1).decodeAllUInt64();
                if (secs.hasError() || nss.hasError()) {
                    return makeError(StatusCode::kDataCorruption, "failed decoding Time column");
                }
                for (size_t r = 0; r < nrows; ++r) {
                    col_out.push_back(Value::fromTime(
                        Time{secs.value()[r], static_cast<uint32_t>(nss.value()[r])}));
                }
            } else {
                const size_t num_slots = cr.subPatternCount() / 2U;
                std::array<std::vector<uint64_t>, kMaxPrefixSlots> seg_offs;
                std::array<std::vector<uint64_t>, kMaxPrefixSlots> seg_lens;
                for (size_t s = 0; s < num_slots; ++s) {
                    auto offs = cr.subReader(s * 2U).decodeAllUInt64();
                    auto lens = cr.subReader(s * 2U + 1U).decodeAllUInt64();
                    if (offs.hasError() || lens.hasError()) {
                        return makeError(StatusCode::kDataCorruption,
                                         "failed decoding varlen key column");
                    }
                    seg_offs[s] = std::move(offs.value());
                    seg_lens[s] = std::move(lens.value());
                }
                const std::string_view bv = blockView();
                for (size_t r = 0; r < nrows; ++r) {
                    size_t total = 0;
                    for (size_t s = 0; s < num_slots; ++s) {
                        const uint64_t len = seg_lens[s][r];
                        if (len == 0) {
                            continue;
                        }
                        const uint64_t off = seg_offs[s][r];
                        if (off > bv.size() || len > bv.size() - off) {
                            return makeError(StatusCode::kDataCorruption,
                                             "prefix segment out of block bounds");
                        }
                        total += static_cast<size_t>(len);
                    }
                    std::string bytes;
                    bytes.reserve(total);
                    for (size_t s = 0; s < num_slots; ++s) {
                        const uint64_t len = seg_lens[s][r];
                        if (len > 0) {
                            bytes.append(bv.data() + seg_offs[s][r], static_cast<size_t>(len));
                        }
                    }
                    if (dt == DataType::kString) {
                        col_out.push_back(Value::fromString(std::move(bytes)));
                    } else if (dt == DataType::kBinary) {
                        col_out.push_back(Value::fromBinary(std::move(bytes)));
                    } else {
                        auto val = Value::decodePayload(dt, bytes);
                        if (val.hasError()) {
                            return makeError(std::move(val.error()));
                        }
                        col_out.push_back(std::move(val.value()));
                    }
                }
            }
        }
    }

    auto flag_c = ensureColumn(schema_->flagColIndex());
    auto off_c = ensureColumn(schema_->offsetColIndex());
    auto len_c = ensureColumn(schema_->lengthColIndex());
    auto csum_c = ensureColumn(schema_->checksumColIndex());
    auto fn_c = ensureColumn(schema_->filenameColIndex());
    if (flag_c.hasError() || off_c.hasError() || len_c.hasError() || csum_c.hasError() ||
        fn_c.hasError()) {
        return makeError(StatusCode::kDataCorruption, "failed opening internal metadata columns");
    }

    auto flags = std::get<PatternReader>(*flag_c.value()).decodeAllUInt64();
    auto offs = std::get<PatternReader>(*off_c.value()).decodeAllUInt64();
    auto lens = std::get<PatternReader>(*len_c.value()).decodeAllUInt64();
    auto csums = std::get<PatternReader>(*csum_c.value()).decodeAllUInt64();
    if (flags.hasError() || offs.hasError() || lens.hasError() || csums.hasError()) {
        return makeError(StatusCode::kDataCorruption, "failed decoding internal metadata columns");
    }
    batch.flags = std::move(flags.value());
    batch.offsets = std::move(offs.value());
    batch.lengths = std::move(lens.value());
    batch.checksums = std::move(csums.value());

    // Decode filename segments in O(N) once; avoid std::string allocations for embedded "@1" rows.
    const auto& fname_cr = std::get<CompoundPatternReader>(*fn_c.value());
    const size_t fn_slots = fname_cr.subPatternCount() / 2U;
    std::array<std::vector<uint64_t>, kMaxPrefixSlots> fn_offs;
    std::array<std::vector<uint64_t>, kMaxPrefixSlots> fn_lens;
    for (size_t s = 0; s < fn_slots; ++s) {
        auto fo = fname_cr.subReader(s * 2U).decodeAllUInt64();
        auto fl = fname_cr.subReader(s * 2U + 1U).decodeAllUInt64();
        if (fo.hasError() || fl.hasError()) {
            return makeError(StatusCode::kDataCorruption, "failed decoding filename column");
        }
        fn_offs[s] = std::move(fo.value());
        fn_lens[s] = std::move(fl.value());
    }

    const std::string_view bv = blockView();
    batch.is_embedded.assign(nrows, 1U);
    for (size_t r = 0; r < nrows; ++r) {
        const DataType val_type = RowFlag::dataType(batch.flags[r]);
        if (val_type == DataType::kNone || val_type == DataType::kBool) {
            continue;
        }
        // Check if concatenated segments match "@1" without allocating.
        size_t pos = 0;
        bool matches_embedded = true;
        for (size_t s = 0; s < fn_slots; ++s) {
            const uint64_t len = fn_lens[s][r];
            if (len == 0) {
                continue;
            }
            const uint64_t off = fn_offs[s][r];
            if (off > bv.size() || len > bv.size() - off) {
                return makeError(StatusCode::kDataCorruption,
                                 "filename segment out of block bounds");
            }
            if (matches_embedded) {
                if (pos + len > kEmbeddedFilename.size() ||
                    std::memcmp(bv.data() + off,
                                kEmbeddedFilename.data() + pos,
                                static_cast<size_t>(len)) != 0) {
                    matches_embedded = false;
                } else {
                    pos += static_cast<size_t>(len);
                }
            }
        }
        if (matches_embedded && pos == kEmbeddedFilename.size()) {
            continue;
        }
        batch.is_embedded[r] = 0U;
        if (batch.external_filenames.empty()) {
            batch.external_filenames.resize(nrows);
        }
        std::string& fn = batch.external_filenames[r];
        for (size_t s = 0; s < fn_slots; ++s) {
            const uint64_t len = fn_lens[s][r];
            if (len > 0) {
                fn.append(bv.data() + fn_offs[s][r], static_cast<size_t>(len));
            }
        }
    }
    return batch;
}

Result<InternalRow> BlockReader::getInternalRow(size_t row_idx) const {
    if (row_idx >= rowCount()) {
        return makeError(StatusCode::kInvalidArg, "row index out of bounds");
    }
    InternalRow row;
    const size_t nkeys = schema_->allKeyCount();
    row.all_key.reserve(nkeys);
    for (size_t c = 0; c < nkeys; ++c) {
        auto cell = getCell(c, row_idx);
        if (cell.hasError()) {
            return makeError(std::move(cell.error()));
        }
        row.all_key.push_back(std::move(cell.value()));
    }

    auto flag_c = ensureColumn(schema_->flagColIndex());
    auto off_c = ensureColumn(schema_->offsetColIndex());
    auto len_c = ensureColumn(schema_->lengthColIndex());
    auto csum_c = ensureColumn(schema_->checksumColIndex());
    auto fname = getCell(schema_->filenameColIndex(), row_idx);
    if (flag_c.hasError() || off_c.hasError() || len_c.hasError() || csum_c.hasError() ||
        fname.hasError()) {
        return makeError(StatusCode::kDataCorruption, "failed reading internal metadata columns");
    }
    if (!std::get<PatternReader>(*flag_c.value()).getUInt64Fast(row_idx, &row.flag) ||
        !std::get<PatternReader>(*off_c.value()).getUInt64Fast(row_idx, &row.offset) ||
        !std::get<PatternReader>(*len_c.value()).getUInt64Fast(row_idx, &row.length) ||
        !std::get<PatternReader>(*csum_c.value()).getUInt64Fast(row_idx, &row.checksum)) {
        return makeError(StatusCode::kDataCorruption, "failed reading internal metadata columns");
    }
    row.filename = fname.value().asVariant().asBytes();
    return row;
}

Result<Value> BlockReader::getEmbeddedValue(DataType dt, uint64_t offset, uint64_t length) const {
    const std::string_view bv = blockView();
    if (offset > bv.size() || length > bv.size() - offset) {
        return makeError(StatusCode::kDataCorruption, "embedded value offset out of block bounds");
    }
    const std::string_view payload(bv.data() + offset, static_cast<size_t>(length));
    return Value::decodePayload(dt, payload);
}

Result<int> BlockReader::compareKeyAt(size_t row_idx,
                                      const std::vector<Value>& target,
                                      size_t num_cols) const {
    return compareKeyAtRange(row_idx, target, 0, num_cols);
}

Result<int> BlockReader::compareKeyAtRange(size_t row_idx,
                                           const std::vector<Value>& target,
                                           size_t start_col,
                                           size_t end_col) const {
    for (size_t c = start_col; c < end_col; ++c) {
        auto col_res = ensureColumn(c);
        if (col_res.hasError()) {
            return makeError(std::move(col_res.error()));
        }
        const DataType dt = schema_->columns[c].type;
        int cmp = 0;

        switch (dt) {
            case DataType::kUInt8:
            case DataType::kUInt16:
            case DataType::kUInt32:
            case DataType::kUInt64:
            case DataType::kBool: {
                const auto& pr = std::get<PatternReader>(*col_res.value());
                uint64_t cell_u = 0;
                if (!pr.getUInt64Fast(row_idx, &cell_u)) {
                    return makeError(StatusCode::kDataCorruption, "failed reading integral key");
                }
                const auto& tv = target[c].asVariant();
                uint64_t target_u = 0;
                if (dt == DataType::kUInt64) {
                    target_u = tv.asUInt64();
                } else if (dt == DataType::kUInt32) {
                    target_u = tv.asUInt32();
                } else if (dt == DataType::kUInt16) {
                    target_u = tv.asUInt16();
                } else if (dt == DataType::kUInt8) {
                    target_u = tv.asUInt8();
                } else {
                    target_u = tv.asBool() ? 1ULL : 0ULL;
                }
                cmp = (cell_u < target_u) ? -1 : (cell_u > target_u ? 1 : 0);
                break;
            }
            case DataType::kInt8:
            case DataType::kInt16:
            case DataType::kInt32:
            case DataType::kInt64: {
                const auto& pr = std::get<PatternReader>(*col_res.value());
                int64_t cell_i = 0;
                if (!pr.getInt64Fast(row_idx, &cell_i)) {
                    return makeError(StatusCode::kDataCorruption, "failed reading signed key");
                }
                const auto& tv = target[c].asVariant();
                int64_t target_i = 0;
                if (dt == DataType::kInt64) {
                    target_i = tv.asInt64();
                } else if (dt == DataType::kInt32) {
                    target_i = tv.asInt32();
                } else if (dt == DataType::kInt16) {
                    target_i = tv.asInt16();
                } else {
                    target_i = tv.asInt8();
                }
                cmp = (cell_i < target_i) ? -1 : (cell_i > target_i ? 1 : 0);
                break;
            }
            case DataType::kVersion: {
                const auto& cr = std::get<CompoundPatternReader>(*col_res.value());
                uint64_t maj = 0;
                if (!cr.subReader(0).getUInt64Fast(row_idx, &maj)) {
                    return makeError(StatusCode::kDataCorruption, "failed reading Version major");
                }
                const Version tv = target[c].asVariant().asVersion();
                if (maj != tv.major) {
                    cmp = (maj < tv.major) ? -1 : 1;
                } else {
                    uint64_t min = 0;
                    if (!cr.subReader(1).getUInt64Fast(row_idx, &min)) {
                        return makeError(StatusCode::kDataCorruption,
                                         "failed reading Version minor");
                    }
                    cmp = (min < tv.minor) ? -1 : (min > tv.minor ? 1 : 0);
                }
                break;
            }
            case DataType::kTime: {
                const auto& cr = std::get<CompoundPatternReader>(*col_res.value());
                int64_t sec = 0;
                if (!cr.subReader(0).getInt64Fast(row_idx, &sec)) {
                    return makeError(StatusCode::kDataCorruption, "failed reading Time seconds");
                }
                const Time tv = target[c].asVariant().asTime();
                if (sec != tv.seconds) {
                    cmp = (sec < tv.seconds) ? -1 : 1;
                } else {
                    uint64_t ns = 0;
                    if (!cr.subReader(1).getUInt64Fast(row_idx, &ns)) {
                        return makeError(StatusCode::kDataCorruption, "failed reading Time ns");
                    }
                    const uint32_t ns32 = static_cast<uint32_t>(ns);
                    cmp = (ns32 < tv.nanoseconds) ? -1 : (ns32 > tv.nanoseconds ? 1 : 0);
                }
                break;
            }
            case DataType::kString:
            case DataType::kBinary: {
                const auto& cr = std::get<CompoundPatternReader>(*col_res.value());
                auto res = compareCellSegmentsZeroAlloc(
                    cr, row_idx, blockView(), target[c].asVariant().asBytes());
                if (res.hasError()) {
                    return makeError(std::move(res.error()));
                }
                cmp = res.value();
                break;
            }
            default: {
                auto cell = getCell(c, row_idx);
                if (cell.hasError()) {
                    return makeError(std::move(cell.error()));
                }
                cmp = Value::compare(cell.value(), target[c]);
                break;
            }
        }

        if (cmp != 0) {
            return schema_->columns[c].ascend ? cmp : -cmp;
        }
    }
    return 0;
}

namespace {

struct FastIntegralProbe {
    const PatternReader* reader{nullptr};
    bool is_signed{false};
    bool ascend{true};
    uint64_t target_u{0};
    int64_t target_i{0};

    [[nodiscard]] bool compareAt(size_t row_idx, int* out_cmp) const noexcept {
        if (is_signed) {
            int64_t v = 0;
            if (!reader->getInt64Fast(row_idx, &v)) {
                return false;
            }
            if (v == target_i) {
                *out_cmp = 0;
            } else {
                const int c = (v < target_i) ? -1 : 1;
                *out_cmp = ascend ? c : -c;
            }
            return true;
        }
        uint64_t v = 0;
        if (!reader->getUInt64Fast(row_idx, &v)) {
            return false;
        }
        if (v == target_u) {
            *out_cmp = 0;
        } else {
            const int c = (v < target_u) ? -1 : 1;
            *out_cmp = ascend ? c : -c;
        }
        return true;
    }
};

} // namespace

Result<size_t> BlockReader::lowerBoundKeyPrefix(const std::vector<Value>& target,
                                                size_t num_cols) const {
    size_t lo = 0;
    size_t hi = rowCount();
    if (lo == hi) {
        return lo;
    }

    // Pre-resolve up to 4 leading integral columns once before the binary-search loop so
    // probes avoid per-iteration ensureColumn(), DataType switch, and variant dispatch.
    std::array<FastIntegralProbe, 4> probes{};
    size_t fast_cols = 0;
    const size_t max_fast = std::min<size_t>(num_cols, probes.size());
    for (size_t c = 0; c < max_fast; ++c) {
        const DataType dt = schema_->columns[c].type;
        if (!isIntegralType(dt)) {
            break;
        }
        auto col_res = ensureColumn(c);
        if (col_res.hasError()) {
            return makeError(std::move(col_res.error()));
        }
        FastIntegralProbe p;
        p.reader = &std::get<PatternReader>(*col_res.value());
        p.ascend = schema_->columns[c].ascend;
        const auto& tv = target[c].asVariant();
        switch (dt) {
            case DataType::kUInt64:
                p.target_u = tv.asUInt64();
                break;
            case DataType::kUInt32:
                p.target_u = tv.asUInt32();
                break;
            case DataType::kUInt16:
                p.target_u = tv.asUInt16();
                break;
            case DataType::kUInt8:
                p.target_u = tv.asUInt8();
                break;
            case DataType::kBool:
                p.target_u = tv.asBool() ? 1ULL : 0ULL;
                break;
            case DataType::kInt64:
                p.is_signed = true;
                p.target_i = tv.asInt64();
                break;
            case DataType::kInt32:
                p.is_signed = true;
                p.target_i = tv.asInt32();
                break;
            case DataType::kInt16:
                p.is_signed = true;
                p.target_i = tv.asInt16();
                break;
            case DataType::kInt8:
                p.is_signed = true;
                p.target_i = tv.asInt8();
                break;
            default:
                break;
        }
        probes[fast_cols++] = p;
    }

    while (lo < hi) {
        const size_t mid = lo + (hi - lo) / 2;
        int cmp = 0;
        for (size_t c = 0; c < fast_cols; ++c) {
            if (!probes[c].compareAt(mid, &cmp)) {
                return makeError(StatusCode::kDataCorruption, "failed reading integral key");
            }
            if (cmp != 0) {
                break;
            }
        }
        if (cmp == 0 && fast_cols < num_cols) {
            auto tail = compareKeyAtRange(mid, target, fast_cols, num_cols);
            if (tail.hasError()) {
                return makeError(std::move(tail.error()));
            }
            cmp = tail.value();
        }
        if (cmp < 0) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

Result<size_t> BlockReader::lowerBoundAllKey(const std::vector<Value>& target_all_key) const {
    return lowerBoundKeyPrefix(target_all_key, schema_->allKeyCount());
}

Result<std::optional<size_t>> BlockReader::findExactAllKey(
    const std::vector<Value>& target_all_key) const {
    // Fast O(1) path when single-column arithmetic key uses Mode 4/5.
    if (schema_->allKeyCount() == 1 && isArithmeticType(schema_->columns[0].type)) {
        auto col0 = ensureColumn(0);
        if (col0.hasError()) {
            return makeError(std::move(col0.error()));
        }
        auto direct =
            std::get<PatternReader>(*col0.value()).tryDirectFind(target_all_key[0].asVariant());
        if (direct.has_value()) {
            return direct.value();
        }
    }

    auto pos = lowerBoundKeyPrefix(target_all_key, schema_->allKeyCount());
    if (pos.hasError()) {
        return makeError(std::move(pos.error()));
    }
    if (pos.value() >= rowCount()) {
        return std::optional<size_t>(std::nullopt);
    }
    auto cmp = compareKeyAtRange(pos.value(), target_all_key, 0, schema_->allKeyCount());
    if (cmp.hasError()) {
        return makeError(std::move(cmp.error()));
    }
    if (cmp.value() == 0) {
        return std::optional<size_t>(pos.value());
    }
    return std::optional<size_t>(std::nullopt);
}

Result<size_t> BlockReader::lowerBoundRowKey(const std::vector<Value>& target_row_key) const {
    return lowerBoundKeyPrefix(target_row_key, schema_->rowKeyCount());
}

size_t BlockReader::nextDistinctRowKey(size_t row_idx) const {
    const size_t n = rowCount();
    if (row_idx >= n) {
        return n;
    }
    if (!header_.hasRowKeyBitmap()) {
        // Fallback: linear compare.
        auto base = getInternalRow(row_idx);
        if (base.hasError()) {
            return n;
        }
        for (size_t i = row_idx + 1; i < n; ++i) {
            auto cmp = compareKeyAt(i, base.value().all_key, schema_->rowKeyCount());
            if (cmp.hasError() || cmp.value() != 0) {
                return i;
            }
        }
        return n;
    }

    const auto* bm = reinterpret_cast<const uint8_t*>(blockView().data() + rk_bitmap_offset_);
    const uint8_t cur_bit = (bm[row_idx / 8U] >> (row_idx % 8U)) & 1U;
    for (size_t i = row_idx + 1; i < n; ++i) {
        const uint8_t bit = (bm[i / 8U] >> (i % 8U)) & 1U;
        if (bit != cur_bit) {
            return i;
        }
    }
    return n;
}

} // namespace pl::sstv2
