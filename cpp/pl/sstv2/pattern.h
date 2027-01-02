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
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "cpp/pl/sstv2/types.h"
#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

// Section 4.4: Pattern Storage types (with spec bug fix: PFOR = 2, Dictionary = 3).
enum class PatternType : uint8_t {
    kNone = 0,           // Mode 0: raw fixed-width elements
    kStreamVByte = 1,    // Mode 1: Stream VByte (+ small-int optimization)
    kPfor = 2,           // Mode 2: PFOR (Base + Data + Exception streams)
    kDictionary = 3,     // Mode 3: Dictionary + bit-packed indices
    kArithmeticAsc = 4,  // Mode 4: Equal-step ascending subsequences
    kArithmeticDesc = 5, // Mode 5: Equal-step descending subsequences
    kCompound = 100,     // Compound pattern: collection of sub-patterns
};

// Raw arithmetic column buffer (stores fixed-width values of a single arithmetic DataType).
struct ArithmeticColumnData {
    DataType type{DataType::kUInt64};
    size_t count{0};
    // Raw little-endian bytes of length count * fixedTypeByteSize(type).
    std::string raw_bytes;

    static ArithmeticColumnData create(DataType type, size_t reserve_count = 0);
    void appendBool(bool v);
    void appendInt8(int8_t v);
    void appendUInt8(uint8_t v);
    void appendInt16(int16_t v);
    void appendUInt16(uint16_t v);
    void appendInt32(int32_t v);
    void appendUInt32(uint32_t v);
    void appendInt64(int64_t v);
    void appendUInt64(uint64_t v);
    void appendFloat(float v);
    void appendDouble(double v);
    void appendLongDouble(long double v);

    // Read element as Variant.
    [[nodiscard]] Variant getVariant(size_t index) const;
    // Read integral element as unsigned uint64 (raw bit-preserving for unsigned, sign-extended for
    // signed).
    [[nodiscard]] uint64_t getUInt64(size_t index) const;
    [[nodiscard]] int64_t getInt64(size_t index) const;
};

// Encode an arithmetic column with a specific pattern type.
Result<std::string> encodePattern(const ArithmeticColumnData& col,
                                  PatternType mode,
                                  size_t pfor_group_size = 128);

// Automatically select the most compact pattern (Mode 0..5) for `col`.
// When `enable_pattern_storage` is false, always uses Mode 0 (kNone).
Result<std::string> encodeBestPattern(const ArithmeticColumnData& col,
                                      bool enable_pattern_storage,
                                      size_t pfor_group_size = 128);

// Encode a Compound Pattern (Mode 100) from sub-column data.
Result<std::string> encodeCompoundPattern(const std::vector<ArithmeticColumnData>& sub_columns,
                                          bool enable_pattern_storage,
                                          size_t pfor_group_size = 128);

// Zero-decompression random-access reader for a single arithmetic pattern (Mode 0..5).
class PatternReader {
public:
    PatternReader() = default;

    static Result<PatternReader> open(DataType type, std::string_view encoded);

    [[nodiscard]] PatternType patternType() const { return pattern_type_; }
    [[nodiscard]] DataType dataType() const { return data_type_; }
    [[nodiscard]] size_t count() const { return count_; }

    // O(1) or near-O(1) random access without decompressing the entire sequence.
    [[nodiscard]] Result<Variant> get(size_t index) const;
    [[nodiscard]] Result<uint64_t> getUInt64(size_t index) const;
    [[nodiscard]] Result<int64_t> getInt64(size_t index) const;

    // Hot-path noexcept accessors avoiding Result<T> wrapper overhead during binary search.
    [[nodiscard]] bool getUInt64Fast(size_t index, uint64_t* out) const noexcept;
    [[nodiscard]] bool getInt64Fast(size_t index, int64_t* out) const noexcept;

    // For Mode 4/5 with subseq_len == 1, O(1) exact search (returns nullopt if not applicable).
    [[nodiscard]] std::optional<std::optional<size_t>> tryDirectFind(const Variant& target) const;

    struct IntegralAggregate {
        uint64_t count{0};
        uint64_t min_u{0};
        uint64_t max_u{0};
        unsigned __int128 sum_u{0};
    };

    // Bulk decode all elements (for full/column scan).
    [[nodiscard]] Result<std::vector<Variant>> decodeAll() const;
    [[nodiscard]] Result<std::vector<uint64_t>> decodeAllUInt64() const;
    [[nodiscard]] Result<std::vector<int64_t>> decodeAllInt64() const;

    // Pattern-aware aggregate pushdown (O(1) closed-form for Mode 4/5, vectorized otherwise).
    [[nodiscard]] Result<IntegralAggregate> aggregateUInt64() const;

private:
    PatternType pattern_type_{PatternType::kNone};
    DataType data_type_{DataType::kNone};
    size_t count_{0};
    std::string_view raw_; // Entire encoded view (must outlive reader)

    // Mode 0: direct data pointer
    const uint8_t* mode0_data_{nullptr};

    // Mode 1: Stream VByte
    bool svb_small_int_{false};
    uint8_t svb_ctrl_bit_width_{0}; // 1 (16-bit), 2 (32-bit), 3 (64-bit)
    const uint8_t* svb_ctrl_{nullptr};
    size_t svb_ctrl_bytes_{0};
    const uint8_t* svb_data_{nullptr};
    size_t svb_data_bytes_{0};
    // Checkpoint offset into svb_data_ every 128 elements (Section 4.4.2).
    // Inline storage covers up to 2,176 elements with zero heap allocation.
    static constexpr size_t kInlineCheckpoints = 18;
    std::array<uint64_t, kInlineCheckpoints> svb_cp_inline_{};
    std::vector<uint64_t> svb_cp_overflow_;

    [[nodiscard]] uint64_t svbCheckpoint(size_t idx) const noexcept {
        return (idx < kInlineCheckpoints) ? svb_cp_inline_[idx]
                                          : svb_cp_overflow_[idx - kInlineCheckpoints];
    }

    // Mode 2: PFOR
    size_t pfor_group_size_{128};
    size_t pfor_exc_count_{0};
    uint8_t pfor_base_bw_{0};
    uint8_t pfor_data_bw_{0};
    uint8_t pfor_exc_idx_bw_{0};
    uint8_t pfor_exc_val_bw_{0};
    const uint8_t* pfor_base_stream_{nullptr};
    size_t pfor_base_bytes_{0};
    const uint8_t* pfor_data_stream_{nullptr};
    size_t pfor_data_bytes_{0};
    const uint8_t* pfor_exc_idx_stream_{nullptr};
    size_t pfor_exc_idx_bytes_{0};
    const uint8_t* pfor_exc_val_stream_{nullptr};
    size_t pfor_exc_val_bytes_{0};

    // Mode 3: Dictionary
    size_t dict_size_{0};
    uint8_t dict_idx_bw_{0};
    const uint8_t* dict_values_{nullptr};
    const uint8_t* dict_indices_{nullptr};
    size_t dict_indices_bytes_{0};

    // Mode 4 & 5: Arithmetic progression
    size_t arith_subseq_len_{0};
    const uint8_t* arith_first_subseq_{nullptr};
    uint64_t arith_step_{0};
};

// Zero-decompression reader for Mode 100 Compound Pattern (Section 4.4.6).
class CompoundPatternReader {
public:
    CompoundPatternReader() = default;

    static Result<CompoundPatternReader> open(std::string_view encoded);

    [[nodiscard]] size_t subPatternCount() const { return sub_readers_.size(); }
    [[nodiscard]] const PatternReader& subReader(size_t idx) const { return sub_readers_[idx]; }

private:
    std::vector<PatternReader> sub_readers_;
};

} // namespace pl::sstv2
