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

#include "cpp/pl/sstv2/pattern.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstring>
#include <limits>

#include "cpp/pl/sstv2/encoding.h"

namespace pl::sstv2 {

namespace {

inline uint8_t zigzagEncode8(int8_t v) {
    return static_cast<uint8_t>((static_cast<uint8_t>(v) << 1) ^ static_cast<uint8_t>(v >> 7));
}

inline int8_t zigzagDecode8(uint8_t v) {
    return static_cast<int8_t>((v >> 1) ^ static_cast<uint8_t>(-static_cast<int8_t>(v & 1U)));
}

inline uint64_t sumSvbCtrlRange(
    const uint8_t* ctrl, size_t ctrl_bytes, uint8_t ctrl_bw, size_t start, size_t end) {
    uint64_t total = 0;
    size_t i = start;
    if (ctrl_bw == 1U) {
        while (i < end && (i & 7U) != 0U) {
            total += readBitPacked(ctrl, ctrl_bytes, 1U, i) + 1ULL;
            ++i;
        }
        while (i + 64U <= end) {
            uint64_t w = 0;
            std::memcpy(&w, ctrl + (i >> 3), sizeof(w));
            total += static_cast<uint64_t>(std::popcount(w)) + 64ULL;
            i += 64U;
        }
        while (i + 8U <= end) {
            total += static_cast<uint64_t>(std::popcount(ctrl[i >> 3])) + 8ULL;
            i += 8U;
        }
        while (i < end) {
            total += readBitPacked(ctrl, ctrl_bytes, 1U, i) + 1ULL;
            ++i;
        }
        return total;
    }
    if (ctrl_bw == 2U) {
        while (i < end && (i & 3U) != 0U) {
            total += readBitPacked(ctrl, ctrl_bytes, 2U, i) + 1ULL;
            ++i;
        }
        while (i + 32U <= end) {
            uint64_t w = 0;
            std::memcpy(&w, ctrl + (i >> 2), sizeof(w));
            uint64_t s = (w & 0x3333333333333333ULL) + ((w >> 2) & 0x3333333333333333ULL);
            s = (s & 0x0F0F0F0F0F0F0F0FULL) + ((s >> 4) & 0x0F0F0F0F0F0F0F0FULL);
            total += ((s * 0x0101010101010101ULL) >> 56) + 32ULL;
            i += 32U;
        }
        while (i + 4U <= end) {
            const uint8_t b = ctrl[i >> 2];
            total += static_cast<uint64_t>((b & 3U) + ((b >> 2) & 3U) + ((b >> 4) & 3U) +
                                           ((b >> 6) & 3U)) +
                     4ULL;
            i += 4U;
        }
        while (i < end) {
            total += readBitPacked(ctrl, ctrl_bytes, 2U, i) + 1ULL;
            ++i;
        }
        return total;
    }
    if (ctrl_bw == 3U) {
        while (i < end && (i & 7U) != 0U) {
            total += readBitPacked(ctrl, ctrl_bytes, 3U, i) + 1ULL;
            ++i;
        }
        while (i + 8U <= end) {
            const uint8_t* p = ctrl + (i >> 3) * 3U;
            const uint32_t v = static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
                               (static_cast<uint32_t>(p[2]) << 16);
            total += static_cast<uint64_t>(((v >> 0) & 7U) + ((v >> 3) & 7U) + ((v >> 6) & 7U) +
                                           ((v >> 9) & 7U) + ((v >> 12) & 7U) + ((v >> 15) & 7U) +
                                           ((v >> 18) & 7U) + ((v >> 21) & 7U)) +
                     8ULL;
            i += 8U;
        }
        while (i < end) {
            total += readBitPacked(ctrl, ctrl_bytes, 3U, i) + 1ULL;
            ++i;
        }
        return total;
    }
    for (; i < end; ++i) {
        total += readBitPacked(ctrl, ctrl_bytes, ctrl_bw, i) + 1ULL;
    }
    return total;
}

inline uint64_t readFixedElementAsUInt64(DataType type, const uint8_t* ptr) {
    switch (type) {
        case DataType::kBool:
            return ptr[0] != 0 ? 1ULL : 0ULL;
        case DataType::kUInt8:
            return ptr[0];
        case DataType::kInt8: {
            int8_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return static_cast<uint64_t>(static_cast<int64_t>(v));
        }
        case DataType::kUInt16: {
            uint16_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return v;
        }
        case DataType::kInt16: {
            int16_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return static_cast<uint64_t>(static_cast<int64_t>(v));
        }
        case DataType::kUInt32: {
            uint32_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return v;
        }
        case DataType::kInt32: {
            int32_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return static_cast<uint64_t>(static_cast<int64_t>(v));
        }
        case DataType::kUInt64: {
            uint64_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return v;
        }
        case DataType::kInt64: {
            int64_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return static_cast<uint64_t>(v);
        }
        default:
            return 0;
    }
}

inline uint64_t zigzagUnsignedToUInt64(DataType type, uint64_t u) {
    switch (type) {
        case DataType::kBool:
            return u != 0ULL ? 1ULL : 0ULL;
        case DataType::kUInt8:
            return static_cast<uint8_t>(u);
        case DataType::kInt8:
            return static_cast<uint64_t>(
                static_cast<int64_t>(zigzagDecode8(static_cast<uint8_t>(u))));
        case DataType::kUInt16:
            return static_cast<uint16_t>(u);
        case DataType::kInt16:
            return static_cast<uint64_t>(
                static_cast<int64_t>(zigzagDecode16(static_cast<uint16_t>(u))));
        case DataType::kUInt32:
            return static_cast<uint32_t>(u);
        case DataType::kInt32:
            return static_cast<uint64_t>(
                static_cast<int64_t>(zigzagDecode32(static_cast<uint32_t>(u))));
        case DataType::kUInt64:
            return u;
        case DataType::kInt64:
            return static_cast<uint64_t>(zigzagDecode64(u));
        default:
            return u;
    }
}

inline Variant uint64ToIntegralVariant(DataType type, uint64_t u) {
    switch (type) {
        case DataType::kBool:
            return Variant::fromBool(u != 0ULL);
        case DataType::kInt8:
            return Variant::fromInt8(static_cast<int8_t>(u));
        case DataType::kUInt8:
            return Variant::fromUInt8(static_cast<uint8_t>(u));
        case DataType::kInt16:
            return Variant::fromInt16(static_cast<int16_t>(u));
        case DataType::kUInt16:
            return Variant::fromUInt16(static_cast<uint16_t>(u));
        case DataType::kInt32:
            return Variant::fromInt32(static_cast<int32_t>(u));
        case DataType::kUInt32:
            return Variant::fromUInt32(static_cast<uint32_t>(u));
        case DataType::kInt64:
            return Variant::fromInt64(static_cast<int64_t>(u));
        case DataType::kUInt64:
            return Variant::fromUInt64(u);
        default:
            return Variant{};
    }
}

// Convert signed/unsigned integral element at `index` into a non-negative uint64 via zigzag (for
// signed) or direct zero-extension (for unsigned).
uint64_t integralToZigzagUnsigned(const ArithmeticColumnData& col, size_t index) {
    switch (col.type) {
        case DataType::kBool:
        case DataType::kUInt8:
            return static_cast<uint8_t>(col.raw_bytes[index]);
        case DataType::kInt8: {
            int8_t v = 0;
            std::memcpy(&v, col.raw_bytes.data() + index, sizeof(v));
            return zigzagEncode8(v);
        }
        case DataType::kInt16: {
            int16_t v = 0;
            std::memcpy(&v, col.raw_bytes.data() + index * 2, sizeof(v));
            return zigzagEncode16(v);
        }
        case DataType::kUInt16: {
            uint16_t v = 0;
            std::memcpy(&v, col.raw_bytes.data() + index * 2, sizeof(v));
            return v;
        }
        case DataType::kInt32: {
            int32_t v = 0;
            std::memcpy(&v, col.raw_bytes.data() + index * 4, sizeof(v));
            return zigzagEncode32(v);
        }
        case DataType::kUInt32: {
            uint32_t v = 0;
            std::memcpy(&v, col.raw_bytes.data() + index * 4, sizeof(v));
            return v;
        }
        case DataType::kInt64: {
            int64_t v = 0;
            std::memcpy(&v, col.raw_bytes.data() + index * 8, sizeof(v));
            return zigzagEncode64(v);
        }
        case DataType::kUInt64: {
            uint64_t v = 0;
            std::memcpy(&v, col.raw_bytes.data() + index * 8, sizeof(v));
            return v;
        }
        default:
            return 0;
    }
}

Variant zigzagUnsignedToVariant(DataType type, uint64_t uval) {
    switch (type) {
        case DataType::kBool:
            return Variant::fromBool(uval != 0);
        case DataType::kUInt8:
            return Variant::fromUInt8(static_cast<uint8_t>(uval));
        case DataType::kInt8:
            return Variant::fromInt8(zigzagDecode8(static_cast<uint8_t>(uval)));
        case DataType::kInt16:
            return Variant::fromInt16(zigzagDecode16(static_cast<uint16_t>(uval)));
        case DataType::kUInt16:
            return Variant::fromUInt16(static_cast<uint16_t>(uval));
        case DataType::kInt32:
            return Variant::fromInt32(zigzagDecode32(static_cast<uint32_t>(uval)));
        case DataType::kUInt32:
            return Variant::fromUInt32(static_cast<uint32_t>(uval));
        case DataType::kInt64:
            return Variant::fromInt64(zigzagDecode64(uval));
        case DataType::kUInt64:
            return Variant::fromUInt64(uval);
        default:
            return Variant::none();
    }
}

Variant readFixedElementAsVariant(DataType type, const uint8_t* ptr) {
    switch (type) {
        case DataType::kBool:
            return Variant::fromBool(*ptr != 0);
        case DataType::kInt8: {
            int8_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return Variant::fromInt8(v);
        }
        case DataType::kUInt8:
            return Variant::fromUInt8(*ptr);
        case DataType::kInt16: {
            int16_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return Variant::fromInt16(v);
        }
        case DataType::kUInt16: {
            uint16_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return Variant::fromUInt16(v);
        }
        case DataType::kInt32: {
            int32_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return Variant::fromInt32(v);
        }
        case DataType::kUInt32: {
            uint32_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return Variant::fromUInt32(v);
        }
        case DataType::kInt64: {
            int64_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return Variant::fromInt64(v);
        }
        case DataType::kUInt64: {
            uint64_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return Variant::fromUInt64(v);
        }
        case DataType::kFloat: {
            float v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return Variant::fromFloat(v);
        }
        case DataType::kDouble: {
            double v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return Variant::fromDouble(v);
        }
        case DataType::kLongDouble: {
            long double v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return Variant::fromLongDouble(v);
        }
        default:
            return Variant::none();
    }
}

void encodeMinMaxValue(std::string* dst, const Variant& v) {
    v.encodePayload(dst);
}

Result<Variant> decodeMinMaxValue(DataType type, std::string_view* input) {
    switch (type) {
        case DataType::kInt8: {
            auto r = readFixed<int8_t>(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            return Variant::fromInt8(r.value());
        }
        case DataType::kUInt8: {
            auto r = readFixed<uint8_t>(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            return Variant::fromUInt8(r.value());
        }
        case DataType::kInt16: {
            auto r = decodeVarint64(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            return Variant::fromInt16(zigzagDecode16(static_cast<uint16_t>(r.value())));
        }
        case DataType::kUInt16: {
            auto r = decodeVarint64(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            return Variant::fromUInt16(static_cast<uint16_t>(r.value()));
        }
        case DataType::kInt32: {
            auto r = decodeVarint64(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            return Variant::fromInt32(zigzagDecode32(static_cast<uint32_t>(r.value())));
        }
        case DataType::kUInt32: {
            auto r = decodeVarint64(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            return Variant::fromUInt32(static_cast<uint32_t>(r.value()));
        }
        case DataType::kInt64: {
            auto r = decodeVarint64(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            return Variant::fromInt64(zigzagDecode64(r.value()));
        }
        case DataType::kUInt64: {
            auto r = decodeVarint64(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            return Variant::fromUInt64(r.value());
        }
        default:
            return makeError(StatusCode::kInvalidFormat, "unsupported integral type for min/max");
    }
}

uint8_t streamVByteCtrlWidth(DataType type) {
    switch (type) {
        case DataType::kInt16:
        case DataType::kUInt16:
            return 1; // length 1..2 -> 0..1 (1 bit)
        case DataType::kInt32:
        case DataType::kUInt32:
            return 2; // length 1..4 -> 0..3 (2 bits)
        case DataType::kInt64:
        case DataType::kUInt64:
            return 3; // length 1..8 -> 0..7 (3 bits)
        default:
            return 0;
    }
}

uint8_t minBytesForUInt64(uint64_t v) {
    if (v == 0) {
        return 1;
    }
    return static_cast<uint8_t>((static_cast<unsigned>(std::bit_width(v)) + 7U) / 8U);
}

// Mode 0: raw elements.
Result<std::string> encodeMode0(const ArithmeticColumnData& col) {
    if (!isArithmeticType(col.type)) {
        return makeError(StatusCode::kInvalidArg, "Mode 0 requires arithmetic DataType");
    }
    std::string out;
    out.reserve(1 + kMaxVarint64Length + col.raw_bytes.size());
    out.push_back(static_cast<char>(PatternType::kNone));
    appendVarint64(&out, col.count);
    out.append(col.raw_bytes);
    return out;
}

// Mode 1: Stream VByte (Section 4.4.2).
Result<std::string> encodeMode1(const ArithmeticColumnData& col) {
    const uint8_t ctrl_bw = streamVByteCtrlWidth(col.type);
    if (ctrl_bw == 0) {
        return makeError(StatusCode::kInvalidArg, "Mode 1 requires 16/32/64-bit integer type");
    }
    std::string out;
    out.push_back(static_cast<char>(PatternType::kStreamVByte));
    appendVarint64(&out, col.count);

    if (col.count == 0) {
        return out;
    }

    Variant min_v = col.getVariant(0);
    Variant max_v = min_v;
    std::vector<uint64_t> uvals(col.count);
    uint64_t max_uval = 0;
    for (size_t i = 0; i < col.count; ++i) {
        Variant cur = col.getVariant(i);
        if (Variant::compareSameType(cur, min_v) < 0) {
            min_v = cur;
        }
        if (Variant::compareSameType(cur, max_v) > 0) {
            max_v = cur;
        }
        uvals[i] = integralToZigzagUnsigned(col, i);
        max_uval = std::max(max_uval, uvals[i]);
    }

    encodeMinMaxValue(&out, min_v);
    encodeMinMaxValue(&out, max_v);

    // Small-integer optimization (Figure 37): omit control stream when every encoded integer fits
    // in 1 byte.
    if (max_uval <= 255ULL) {
        out.reserve(out.size() + col.count);
        for (uint64_t u : uvals) {
            out.push_back(static_cast<char>(static_cast<uint8_t>(u)));
        }
        return out;
    }

    BitPackWriter ctrl(ctrl_bw, col.count);
    std::string data_stream;
    data_stream.reserve(col.count * 2);
    for (uint64_t u : uvals) {
        const uint8_t nbytes = minBytesForUInt64(u);
        ctrl.append(static_cast<uint64_t>(nbytes - 1U));
        const uint8_t* raw = reinterpret_cast<const uint8_t*>(&u);
        data_stream.append(reinterpret_cast<const char*>(raw), nbytes);
    }

    const auto& ctrl_bytes = ctrl.bytes();
    out.append(reinterpret_cast<const char*>(ctrl_bytes.data()), ctrl_bytes.size());
    out.append(data_stream);
    return out;
}

// Mode 2: PFOR (Section 4.4.3).
Result<std::string> encodeMode2(const ArithmeticColumnData& col, size_t group_size) {
    if (!isIntegralType(col.type) || col.type == DataType::kBool) {
        return makeError(StatusCode::kInvalidArg, "Mode 2 (PFOR) requires non-Bool integer type");
    }
    if (group_size == 0) {
        group_size = 128;
    }

    std::string out;
    out.push_back(static_cast<char>(PatternType::kPfor));
    appendVarint64(&out, col.count);

    if (col.count == 0) {
        return out;
    }

    Variant min_v = col.getVariant(0);
    Variant max_v = min_v;
    std::vector<uint64_t> uvals(col.count);
    for (size_t i = 0; i < col.count; ++i) {
        Variant cur = col.getVariant(i);
        if (Variant::compareSameType(cur, min_v) < 0) {
            min_v = cur;
        }
        if (Variant::compareSameType(cur, max_v) > 0) {
            max_v = cur;
        }
        uvals[i] = integralToZigzagUnsigned(col, i);
    }

    const size_t num_groups = (col.count + group_size - 1) / group_size;
    std::vector<uint64_t> bases(num_groups, 0);
    std::vector<uint64_t> deltas(col.count, 0);
    uint64_t max_base = 0;
    uint64_t max_delta = 0;

    for (size_t g = 0; g < num_groups; ++g) {
        const size_t start = g * group_size;
        const size_t end = std::min(start + group_size, col.count);
        uint64_t gmin = uvals[start];
        for (size_t i = start + 1; i < end; ++i) {
            gmin = std::min(gmin, uvals[i]);
        }
        bases[g] = gmin;
        max_base = std::max(max_base, gmin);
        for (size_t i = start; i < end; ++i) {
            deltas[i] = uvals[i] - gmin;
            max_delta = std::max(max_delta, deltas[i]);
        }
    }

    const uint8_t base_bw = bitWidthForMax(max_base);
    const uint8_t full_bw = bitWidthForMax(max_delta);

    // Search for the best data_bw minimizing total encoded size (possibly using exceptions)
    // in a single O(N) histogram pass instead of O(64 * N).
    uint8_t best_data_bw = full_bw;
    size_t best_exc_count = 0;
    uint8_t best_exc_idx_bw = 0;
    uint8_t best_exc_val_bw = 0;
    const size_t base_stream_bytes = bitPackedByteSize(num_groups, base_bw);
    size_t best_stream_bytes = base_stream_bytes + bitPackedByteSize(col.count, full_bw);

    if (full_bw >= 2) {
        const uint8_t idx_bw_upper = bitWidthForMax(col.count - 1);
        std::array<size_t, 66> bucket_cnt{};
        std::array<uint64_t, 66> bucket_max_idx{};
        std::array<uint64_t, 66> bucket_max_val{};

        for (size_t i = 0; i < col.count; ++i) {
            const uint64_t d = deltas[i];
            const size_t b = (d == std::numeric_limits<uint64_t>::max())
                                 ? 65U
                                 : static_cast<size_t>(bitWidthForMax(d + 1ULL));
            ++bucket_cnt[b];
            bucket_max_idx[b] = i;
            if (uvals[i] > bucket_max_val[b]) {
                bucket_max_val[b] = uvals[i];
            }
        }

        size_t running_cnt = 0;
        uint64_t running_max_idx = 0;
        uint64_t running_max_val = 0;
        for (size_t b = 65; b > full_bw; --b) {
            if (bucket_cnt[b] > 0) {
                running_cnt += bucket_cnt[b];
                running_max_idx = std::max(running_max_idx, bucket_max_idx[b]);
                running_max_val = std::max(running_max_val, bucket_max_val[b]);
            }
        }

        // Element i is an exception for cand_bw iff bucket(deltas[i]) > cand_bw.
        for (uint8_t cand_bw = full_bw - 1; cand_bw >= 1; --cand_bw) {
            const size_t b = static_cast<size_t>(cand_bw) + 1U;
            if (bucket_cnt[b] > 0) {
                running_cnt += bucket_cnt[b];
                running_max_idx = std::max(running_max_idx, bucket_max_idx[b]);
                running_max_val = std::max(running_max_val, bucket_max_val[b]);
            }
            if (running_cnt == 0) {
                continue;
            }
            const uint8_t exc_idx_bw = std::min(idx_bw_upper, bitWidthForMax(running_max_idx));
            const uint8_t exc_val_bw = bitWidthForMax(running_max_val);
            const size_t total = base_stream_bytes + bitPackedByteSize(col.count, cand_bw) +
                                 bitPackedByteSize(running_cnt, exc_idx_bw) +
                                 bitPackedByteSize(running_cnt, exc_val_bw) +
                                 varint64Length(running_cnt);
            if (total < best_stream_bytes) {
                best_stream_bytes = total;
                best_data_bw = cand_bw;
                best_exc_count = running_cnt;
                best_exc_idx_bw = exc_idx_bw;
                best_exc_val_bw = exc_val_bw;
            }
        }
    }

    encodeMinMaxValue(&out, min_v);
    encodeMinMaxValue(&out, max_v);
    appendVarint64(&out, group_size);
    appendVarint64(&out, best_exc_count);
    out.push_back(static_cast<char>(base_bw));
    out.push_back(static_cast<char>(best_data_bw));
    out.push_back(static_cast<char>(best_exc_idx_bw));
    out.push_back(static_cast<char>(best_exc_val_bw));

    BitPackWriter base_writer(base_bw, num_groups);
    for (uint64_t b : bases) {
        base_writer.append(b);
    }

    BitPackWriter data_writer(best_data_bw, col.count);
    BitPackWriter exc_idx_writer(best_exc_idx_bw, best_exc_count);
    BitPackWriter exc_val_writer(best_exc_val_bw, best_exc_count);

    const uint64_t sentinel =
        (best_exc_count > 0 && best_data_bw < 64) ? ((1ULL << best_data_bw) - 1ULL) : 0ULL;

    for (size_t i = 0; i < col.count; ++i) {
        if (best_exc_count > 0 && deltas[i] >= sentinel) {
            data_writer.append(sentinel);
            exc_idx_writer.append(i);
            exc_val_writer.append(uvals[i]);
        } else {
            data_writer.append(deltas[i]);
        }
    }

    out.append(reinterpret_cast<const char*>(base_writer.bytes().data()),
               base_writer.bytes().size());
    out.append(reinterpret_cast<const char*>(data_writer.bytes().data()),
               data_writer.bytes().size());
    out.append(reinterpret_cast<const char*>(exc_idx_writer.bytes().data()),
               exc_idx_writer.bytes().size());
    out.append(reinterpret_cast<const char*>(exc_val_writer.bytes().data()),
               exc_val_writer.bytes().size());
    return out;
}

// Mode 3: Dictionary encoding (Section 4.4.4).
// Uses contiguous sort + unique on raw integers instead of std::map<Variant> to avoid
// red-black tree node allocations.
Result<std::string> encodeMode3(const ArithmeticColumnData& col) {
    if (!isIntegralType(col.type)) {
        return makeError(StatusCode::kInvalidArg, "Mode 3 (Dictionary) requires integer type");
    }

    std::string out;
    out.push_back(static_cast<char>(PatternType::kDictionary));
    appendVarint64(&out, col.count);

    if (col.count == 0) {
        appendVarint64(&out, 0);
        return out;
    }

    auto encodeTyped = [&]<typename T>() {
        const auto* src = reinterpret_cast<const T*>(col.raw_bytes.data());
        std::vector<T> dict(src, src + col.count);
        std::sort(dict.begin(), dict.end());
        dict.erase(std::unique(dict.begin(), dict.end()), dict.end());

        const size_t dict_size = dict.size();
        appendVarint64(&out, dict_size);
        out.append(reinterpret_cast<const char*>(dict.data()), dict_size * sizeof(T));

        const uint8_t idx_bw = bitWidthForMax(dict_size - 1);
        BitPackWriter writer(idx_bw, col.count);
        if (dict_size == 1) {
            for (size_t i = 0; i < col.count; ++i) {
                writer.append(0);
            }
        } else {
            for (size_t i = 0; i < col.count; ++i) {
                const auto it = std::lower_bound(dict.begin(), dict.end(), src[i]);
                writer.append(static_cast<uint64_t>(it - dict.begin()));
            }
        }
        out.append(reinterpret_cast<const char*>(writer.bytes().data()), writer.bytes().size());
    };

    switch (col.type) {
        case DataType::kBool:
        case DataType::kUInt8:
            encodeTyped.template operator()<uint8_t>();
            break;
        case DataType::kInt8:
            encodeTyped.template operator()<int8_t>();
            break;
        case DataType::kInt16:
            encodeTyped.template operator()<int16_t>();
            break;
        case DataType::kUInt16:
            encodeTyped.template operator()<uint16_t>();
            break;
        case DataType::kInt32:
            encodeTyped.template operator()<int32_t>();
            break;
        case DataType::kUInt32:
            encodeTyped.template operator()<uint32_t>();
            break;
        case DataType::kInt64:
            encodeTyped.template operator()<int64_t>();
            break;
        case DataType::kUInt64:
            encodeTyped.template operator()<uint64_t>();
            break;
        default:
            return makeError(StatusCode::kInvalidArg, "Mode 3 requires integer type");
    }
    return out;
}

// Helper: check if column matches arithmetic progression with given direction and subseq_len.
bool detectArithmetic(const ArithmeticColumnData& col,
                      bool ascending,
                      size_t* out_subseq_len,
                      uint64_t* out_step) {
    if (!isIntegralType(col.type) || col.type == DataType::kBool || col.count < 2) {
        return false;
    }
    const bool is_signed = isSignedIntegralType(col.type);
    const size_t max_subseq = std::min<size_t>(col.count / 2, 8);

    for (size_t sub_len = 1; sub_len <= max_subseq; ++sub_len) {
        if (col.count <= sub_len) {
            continue;
        }
        uint64_t step = 0;
        if (is_signed) {
            const __int128 a = col.getInt64(0);
            const __int128 b = col.getInt64(sub_len);
            const __int128 diff = ascending ? (b - a) : (a - b);
            if (diff < 0 || diff > std::numeric_limits<int64_t>::max()) {
                continue;
            }
            // Check step fits in signed type X (Section 4.4.5: step has type X and >= 0).
            if (col.type == DataType::kInt8 && diff > std::numeric_limits<int8_t>::max()) {
                continue;
            }
            if (col.type == DataType::kInt16 && diff > std::numeric_limits<int16_t>::max()) {
                continue;
            }
            if (col.type == DataType::kInt32 && diff > std::numeric_limits<int32_t>::max()) {
                continue;
            }
            step = static_cast<uint64_t>(diff);
        } else {
            const uint64_t a = col.getUInt64(0);
            const uint64_t b = col.getUInt64(sub_len);
            if (ascending ? (b < a) : (a < b)) {
                continue;
            }
            step = ascending ? (b - a) : (a - b);
        }

        bool ok = true;
        for (size_t i = sub_len; i < col.count; ++i) {
            if (is_signed) {
                const __int128 prev = col.getInt64(i - sub_len);
                const __int128 cur = col.getInt64(i);
                const __int128 expected = ascending ? (prev + static_cast<__int128>(step))
                                                    : (prev - static_cast<__int128>(step));
                if (cur != expected) {
                    ok = false;
                    break;
                }
            } else {
                const uint64_t prev = col.getUInt64(i - sub_len);
                const uint64_t cur = col.getUInt64(i);
                if (ascending) {
                    if (cur < prev || (cur - prev) != step) {
                        ok = false;
                        break;
                    }
                } else {
                    if (prev < cur || (prev - cur) != step) {
                        ok = false;
                        break;
                    }
                }
            }
        }
        if (ok) {
            *out_subseq_len = sub_len;
            *out_step = step;
            return true;
        }
    }
    return false;
}

// Mode 4 & 5: Equal-step ascending / descending (Section 4.4.5).
Result<std::string> encodeMode4Or5(const ArithmeticColumnData& col, bool ascending) {
    size_t sub_len = 0;
    uint64_t step = 0;
    if (!detectArithmetic(col, ascending, &sub_len, &step)) {
        return makeError(StatusCode::kInvalidArg,
                         "column does not satisfy equal-step arithmetic progression");
    }

    const size_t elem_size = fixedTypeByteSize(col.type);
    std::string out;
    out.push_back(
        static_cast<char>(ascending ? PatternType::kArithmeticAsc : PatternType::kArithmeticDesc));
    appendVarint64(&out, col.count);
    appendVarint64(&out, sub_len);
    out.append(col.raw_bytes.data(), sub_len * elem_size);

    // Encode step with DataType X (Section 4.4.5).
    switch (col.type) {
        case DataType::kInt8:
            appendFixed(&out, static_cast<int8_t>(step));
            break;
        case DataType::kUInt8:
            appendFixed(&out, static_cast<uint8_t>(step));
            break;
        case DataType::kInt16:
            appendVarint64(&out, zigzagEncode16(static_cast<int16_t>(step)));
            break;
        case DataType::kUInt16:
            appendVarint64(&out, static_cast<uint16_t>(step));
            break;
        case DataType::kInt32:
            appendVarint64(&out, zigzagEncode32(static_cast<int32_t>(step)));
            break;
        case DataType::kUInt32:
            appendVarint64(&out, static_cast<uint32_t>(step));
            break;
        case DataType::kInt64:
            appendVarint64(&out, zigzagEncode64(static_cast<int64_t>(step)));
            break;
        case DataType::kUInt64:
            appendVarint64(&out, step);
            break;
        default:
            return makeError(StatusCode::kInvalidArg, "unsupported type for Mode 4/5");
    }
    return out;
}

} // namespace

ArithmeticColumnData ArithmeticColumnData::create(DataType type, size_t reserve_count) {
    ArithmeticColumnData col;
    col.type = type;
    col.raw_bytes.reserve(reserve_count * fixedTypeByteSize(type));
    return col;
}

void ArithmeticColumnData::appendBool(bool v) {
    const uint8_t b = v ? 1U : 0U;
    raw_bytes.push_back(static_cast<char>(b));
    ++count;
}
void ArithmeticColumnData::appendInt8(int8_t v) {
    appendFixed(&raw_bytes, v);
    ++count;
}
void ArithmeticColumnData::appendUInt8(uint8_t v) {
    appendFixed(&raw_bytes, v);
    ++count;
}
void ArithmeticColumnData::appendInt16(int16_t v) {
    appendFixed(&raw_bytes, v);
    ++count;
}
void ArithmeticColumnData::appendUInt16(uint16_t v) {
    appendFixed(&raw_bytes, v);
    ++count;
}
void ArithmeticColumnData::appendInt32(int32_t v) {
    appendFixed(&raw_bytes, v);
    ++count;
}
void ArithmeticColumnData::appendUInt32(uint32_t v) {
    appendFixed(&raw_bytes, v);
    ++count;
}
void ArithmeticColumnData::appendInt64(int64_t v) {
    appendFixed(&raw_bytes, v);
    ++count;
}
void ArithmeticColumnData::appendUInt64(uint64_t v) {
    appendFixed(&raw_bytes, v);
    ++count;
}
void ArithmeticColumnData::appendFloat(float v) {
    appendFixed(&raw_bytes, v);
    ++count;
}
void ArithmeticColumnData::appendDouble(double v) {
    appendFixed(&raw_bytes, v);
    ++count;
}
void ArithmeticColumnData::appendLongDouble(long double v) {
    appendFixed(&raw_bytes, v);
    ++count;
}

Variant ArithmeticColumnData::getVariant(size_t index) const {
    const size_t elem_size = fixedTypeByteSize(type);
    const auto* ptr = reinterpret_cast<const uint8_t*>(raw_bytes.data()) + index * elem_size;
    return readFixedElementAsVariant(type, ptr);
}

uint64_t ArithmeticColumnData::getUInt64(size_t index) const {
    const size_t elem_size = fixedTypeByteSize(type);
    const auto* ptr = reinterpret_cast<const uint8_t*>(raw_bytes.data()) + index * elem_size;
    switch (type) {
        case DataType::kBool:
        case DataType::kUInt8:
            return *ptr;
        case DataType::kUInt16: {
            uint16_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return v;
        }
        case DataType::kUInt32: {
            uint32_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return v;
        }
        case DataType::kUInt64: {
            uint64_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return v;
        }
        default:
            return static_cast<uint64_t>(getInt64(index));
    }
}

int64_t ArithmeticColumnData::getInt64(size_t index) const {
    const size_t elem_size = fixedTypeByteSize(type);
    const auto* ptr = reinterpret_cast<const uint8_t*>(raw_bytes.data()) + index * elem_size;
    switch (type) {
        case DataType::kInt8: {
            int8_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return v;
        }
        case DataType::kInt16: {
            int16_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return v;
        }
        case DataType::kInt32: {
            int32_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return v;
        }
        case DataType::kInt64: {
            int64_t v = 0;
            std::memcpy(&v, ptr, sizeof(v));
            return v;
        }
        default:
            return static_cast<int64_t>(getUInt64(index));
    }
}

Result<std::string> encodePattern(const ArithmeticColumnData& col,
                                  PatternType mode,
                                  size_t pfor_group_size) {
    switch (mode) {
        case PatternType::kNone:
            return encodeMode0(col);
        case PatternType::kStreamVByte:
            return encodeMode1(col);
        case PatternType::kPfor:
            return encodeMode2(col, pfor_group_size);
        case PatternType::kDictionary:
            return encodeMode3(col);
        case PatternType::kArithmeticAsc:
            return encodeMode4Or5(col, true);
        case PatternType::kArithmeticDesc:
            return encodeMode4Or5(col, false);
        default:
            return makeError(StatusCode::kInvalidArg, "invalid pattern type");
    }
}

Result<std::string> encodeBestPattern(const ArithmeticColumnData& col,
                                      bool enable_pattern_storage,
                                      size_t pfor_group_size) {
    auto best = encodeMode0(col);
    if (best.hasError() || !enable_pattern_storage || col.count == 0 || !isIntegralType(col.type)) {
        return best;
    }

    auto consider = [&best](Result<std::string> cand) {
        if (!cand.hasError() && cand.value().size() < best.value().size()) {
            best = std::move(cand);
        }
    };

    // Mode 4 & 5: O(1) lookup and constant size; short-circuit immediately on pure progression.
    if (col.type != DataType::kBool) {
        consider(encodeMode4Or5(col, true));
        if (best.value().size() <= 32U && col.count >= 8U) {
            return best;
        }
        consider(encodeMode4Or5(col, false));
        if (best.value().size() <= 32U && col.count >= 8U) {
            return best;
        }
    }

    // Fast strided 64-element sample to skip guaranteed-losing codecs (e.g. random 64-bit hashes).
    bool try_dict = true;
    bool try_svb = (streamVByteCtrlWidth(col.type) > 0);
    bool try_pfor = (col.type != DataType::kBool);
    if (col.count >= 64U && col.type != DataType::kBool) {
        constexpr size_t kSampleN = 64U;
        const size_t stride = col.count / kSampleN;
        std::array<uint64_t, 128> hkeys{};
        std::array<uint8_t, 128> hused{};
        size_t distinct = 0;
        size_t svb_sample_bytes = 0;
        uint64_t sample_min = std::numeric_limits<uint64_t>::max();
        uint64_t sample_max = 0;
        for (size_t s = 0; s < kSampleN; ++s) {
            const uint64_t u = integralToZigzagUnsigned(col, s * stride);
            sample_min = std::min(sample_min, u);
            sample_max = std::max(sample_max, u);
            const uint8_t bw = bitWidthForMax(u);
            svb_sample_bytes += (bw == 0) ? 1U : static_cast<size_t>((bw + 7U) / 8U);
            size_t slot = static_cast<size_t>((u * 0x9E3779B97F4A7C15ULL) >> 57) & 127U;
            while (hused[slot] != 0U) {
                if (hkeys[slot] == u) {
                    break;
                }
                slot = (slot + 1U) & 127U;
            }
            if (hused[slot] == 0U) {
                hused[slot] = 1U;
                hkeys[slot] = u;
                ++distinct;
            }
        }
        // High cardinality sample: Dictionary table + bit-packed indices cannot beat PFOR/Mode 0.
        if (distinct >= 56U) {
            try_dict = false;
        }
        if (try_svb) {
            const size_t ctrl_bytes = bitPackedByteSize(col.count, streamVByteCtrlWidth(col.type));
            const size_t est_svb = (svb_sample_bytes * col.count) / kSampleN + ctrl_bytes;
            if (est_svb >= best.value().size() + (best.value().size() >> 4)) {
                try_svb = false;
            }
        }
        // Nearly uniform full-width 64-bit random values (e.g., CRC-64 checksums): skip PFOR too.
        if (try_pfor && fixedTypeByteSize(col.type) == 8U && distinct == kSampleN &&
            svb_sample_bytes >= kSampleN * 7U && bitWidthForMax(sample_max - sample_min) >= 62U) {
            try_pfor = false;
        }
    }

    if (try_dict) {
        consider(encodeMode3(col));
    }
    if (try_pfor) {
        consider(encodeMode2(col, pfor_group_size));
    }
    if (try_svb) {
        consider(encodeMode1(col));
    }

    return best;
}

Result<std::string> encodeCompoundPattern(const std::vector<ArithmeticColumnData>& sub_columns,
                                          bool enable_pattern_storage,
                                          size_t pfor_group_size) {
    std::vector<std::string> encoded_subs;
    encoded_subs.reserve(sub_columns.size());
    for (const auto& sc : sub_columns) {
        auto enc = encodeBestPattern(sc, enable_pattern_storage, pfor_group_size);
        if (enc.hasError()) {
            return makeError(std::move(enc.error()));
        }
        encoded_subs.push_back(std::move(enc.value()));
    }

    // Build header + meta using fixed-point iteration for varint offsets (Section 4.4.6).
    const size_t n = sub_columns.size();
    std::string header;
    header.push_back(static_cast<char>(PatternType::kCompound));
    appendVarint64(&header, n);

    // Compute exact offset of each sub-pattern from start of CompoundPattern header.
    size_t meta_size = n * 2; // Initial guess: 1B type + 1B varint offset per sub-pattern
    std::vector<uint64_t> offsets(n, 0);
    for (int iter = 0; iter < 8; ++iter) {
        uint64_t cur = header.size() + meta_size;
        size_t new_meta_size = 0;
        for (size_t i = 0; i < n; ++i) {
            offsets[i] = cur;
            new_meta_size += 1 + varint64Length(cur);
            cur += encoded_subs[i].size();
        }
        if (new_meta_size == meta_size) {
            break;
        }
        meta_size = new_meta_size;
    }

    std::string out;
    size_t total_data = 0;
    for (const auto& s : encoded_subs) {
        total_data += s.size();
    }
    out.reserve(header.size() + meta_size + total_data);
    out.append(header);
    for (size_t i = 0; i < n; ++i) {
        out.push_back(static_cast<char>(static_cast<uint8_t>(sub_columns[i].type)));
        appendVarint64(&out, offsets[i]);
    }
    for (const auto& s : encoded_subs) {
        out.append(s);
    }
    return out;
}

Result<PatternReader> PatternReader::open(DataType type, std::string_view encoded) {
    if (encoded.empty()) {
        return makeError(StatusCode::kDataCorruption, "empty pattern buffer");
    }
    PatternReader reader;
    reader.data_type_ = type;
    reader.raw_ = encoded;

    std::string_view view = encoded;
    auto mode_byte = readFixed<uint8_t>(&view);
    if (mode_byte.hasError()) {
        return makeError(std::move(mode_byte.error()));
    }
    reader.pattern_type_ = static_cast<PatternType>(mode_byte.value());

    auto len = decodeVarint64(&view);
    if (len.hasError()) {
        return makeError(std::move(len.error()));
    }
    reader.count_ = static_cast<size_t>(len.value());
    const size_t elem_size = fixedTypeByteSize(type);

    switch (reader.pattern_type_) {
        case PatternType::kNone: {
            const size_t needed = reader.count_ * elem_size;
            if (view.size() < needed) {
                return makeError(StatusCode::kDataCorruption, "truncated Mode 0 pattern");
            }
            reader.mode0_data_ = reinterpret_cast<const uint8_t*>(view.data());
            return reader;
        }
        case PatternType::kStreamVByte: {
            reader.svb_ctrl_bit_width_ = streamVByteCtrlWidth(type);
            if (reader.svb_ctrl_bit_width_ == 0) {
                return makeError(StatusCode::kDataCorruption, "invalid DataType for Mode 1");
            }
            if (reader.count_ == 0) {
                return reader;
            }
            auto min_v = decodeMinMaxValue(type, &view);
            if (min_v.hasError()) {
                return makeError(std::move(min_v.error()));
            }
            auto max_v = decodeMinMaxValue(type, &view);
            if (max_v.hasError()) {
                return makeError(std::move(max_v.error()));
            }

            // Detect small-integer optimization (Figure 37).
            auto toUnsigned = [type](const Variant& v) -> uint64_t {
                switch (type) {
                    case DataType::kInt16:
                        return zigzagEncode16(v.asInt16());
                    case DataType::kUInt16:
                        return v.asUInt16();
                    case DataType::kInt32:
                        return zigzagEncode32(v.asInt32());
                    case DataType::kUInt32:
                        return v.asUInt32();
                    case DataType::kInt64:
                        return zigzagEncode64(v.asInt64());
                    case DataType::kUInt64:
                        return v.asUInt64();
                    default:
                        return 0;
                }
            };
            const uint64_t max_u = std::max(toUnsigned(min_v.value()), toUnsigned(max_v.value()));
            if (max_u <= 255ULL) {
                reader.svb_small_int_ = true;
                if (view.size() < reader.count_) {
                    return makeError(StatusCode::kDataCorruption,
                                     "truncated Mode 1 small-int stream");
                }
                reader.svb_data_ = reinterpret_cast<const uint8_t*>(view.data());
                reader.svb_data_bytes_ = view.size();
                return reader;
            }

            reader.svb_ctrl_bytes_ = bitPackedByteSize(reader.count_, reader.svb_ctrl_bit_width_);
            if (view.size() < reader.svb_ctrl_bytes_) {
                return makeError(StatusCode::kDataCorruption, "truncated Mode 1 control stream");
            }
            reader.svb_ctrl_ = reinterpret_cast<const uint8_t*>(view.data());
            view.remove_prefix(reader.svb_ctrl_bytes_);
            reader.svb_data_ = reinterpret_cast<const uint8_t*>(view.data());
            reader.svb_data_bytes_ = view.size();

            // Build 128-element checkpoint offset table using word-level SWAR summing.
            const size_t num_cp = (reader.count_ + 127U) / 128U;
            if (num_cp + 1U > kInlineCheckpoints) {
                reader.svb_cp_overflow_.reserve(num_cp + 1U - kInlineCheckpoints);
            }
            auto pushCp = [&reader](size_t idx, uint64_t val) {
                if (idx < kInlineCheckpoints) {
                    reader.svb_cp_inline_[idx] = val;
                } else {
                    reader.svb_cp_overflow_.push_back(val);
                }
            };
            uint64_t offset = 0;
            for (size_t cp = 0; cp < num_cp; ++cp) {
                pushCp(cp, offset);
                const size_t start = cp * 128U;
                const size_t end = std::min(start + 128U, reader.count_);
                offset += sumSvbCtrlRange(reader.svb_ctrl_,
                                          reader.svb_ctrl_bytes_,
                                          reader.svb_ctrl_bit_width_,
                                          start,
                                          end);
            }
            pushCp(num_cp, offset);
            if (offset > reader.svb_data_bytes_) {
                return makeError(StatusCode::kDataCorruption, "truncated Mode 1 data stream");
            }
            return reader;
        }
        case PatternType::kPfor: {
            if (reader.count_ == 0) {
                return reader;
            }
            auto min_v = decodeMinMaxValue(type, &view);
            if (min_v.hasError()) {
                return makeError(std::move(min_v.error()));
            }
            auto max_v = decodeMinMaxValue(type, &view);
            if (max_v.hasError()) {
                return makeError(std::move(max_v.error()));
            }
            auto gsize = decodeVarint64(&view);
            if (gsize.hasError() || gsize.value() == 0) {
                return makeError(StatusCode::kDataCorruption, "invalid PFOR group size");
            }
            auto exc_cnt = decodeVarint64(&view);
            if (exc_cnt.hasError()) {
                return makeError(std::move(exc_cnt.error()));
            }
            auto bbw = readFixed<uint8_t>(&view);
            auto dbw = readFixed<uint8_t>(&view);
            auto eibw = readFixed<uint8_t>(&view);
            auto evbw = readFixed<uint8_t>(&view);
            if (bbw.hasError() || dbw.hasError() || eibw.hasError() || evbw.hasError()) {
                return makeError(StatusCode::kDataCorruption, "truncated PFOR bit widths");
            }
            if (bbw.value() > 64U || dbw.value() > 64U || eibw.value() > 64U ||
                evbw.value() > 64U) {
                return makeError(StatusCode::kDataCorruption, "PFOR bit width exceeds 64");
            }
            if (exc_cnt.value() > reader.count_) {
                return makeError(StatusCode::kDataCorruption,
                                 "PFOR exception count exceeds sequence length");
            }

            reader.pfor_group_size_ = static_cast<size_t>(gsize.value());
            reader.pfor_exc_count_ = static_cast<size_t>(exc_cnt.value());
            reader.pfor_base_bw_ = bbw.value();
            reader.pfor_data_bw_ = dbw.value();
            reader.pfor_exc_idx_bw_ = eibw.value();
            reader.pfor_exc_val_bw_ = evbw.value();

            const size_t num_groups =
                (reader.count_ + reader.pfor_group_size_ - 1) / reader.pfor_group_size_;
            reader.pfor_base_bytes_ = bitPackedByteSize(num_groups, reader.pfor_base_bw_);
            reader.pfor_data_bytes_ = bitPackedByteSize(reader.count_, reader.pfor_data_bw_);
            reader.pfor_exc_idx_bytes_ =
                bitPackedByteSize(reader.pfor_exc_count_, reader.pfor_exc_idx_bw_);
            reader.pfor_exc_val_bytes_ =
                bitPackedByteSize(reader.pfor_exc_count_, reader.pfor_exc_val_bw_);

            const size_t needed = reader.pfor_base_bytes_ + reader.pfor_data_bytes_ +
                                  reader.pfor_exc_idx_bytes_ + reader.pfor_exc_val_bytes_;
            if (view.size() < needed) {
                return makeError(StatusCode::kDataCorruption, "truncated PFOR streams");
            }
            const auto* ptr = reinterpret_cast<const uint8_t*>(view.data());
            reader.pfor_base_stream_ = ptr;
            ptr += reader.pfor_base_bytes_;
            reader.pfor_data_stream_ = ptr;
            ptr += reader.pfor_data_bytes_;
            reader.pfor_exc_idx_stream_ = ptr;
            ptr += reader.pfor_exc_idx_bytes_;
            reader.pfor_exc_val_stream_ = ptr;
            return reader;
        }
        case PatternType::kDictionary: {
            auto dsize = decodeVarint64(&view);
            if (dsize.hasError()) {
                return makeError(std::move(dsize.error()));
            }
            reader.dict_size_ = static_cast<size_t>(dsize.value());
            if (reader.count_ == 0) {
                return reader;
            }
            if (reader.dict_size_ == 0) {
                return makeError(StatusCode::kDataCorruption, "non-empty dict pattern has 0 dict");
            }
            const size_t dict_bytes = reader.dict_size_ * elem_size;
            reader.dict_idx_bw_ = bitWidthForMax(reader.dict_size_ - 1);
            reader.dict_indices_bytes_ = bitPackedByteSize(reader.count_, reader.dict_idx_bw_);
            if (view.size() < dict_bytes + reader.dict_indices_bytes_) {
                return makeError(StatusCode::kDataCorruption, "truncated Mode 3 dictionary");
            }
            reader.dict_values_ = reinterpret_cast<const uint8_t*>(view.data());
            reader.dict_indices_ = reader.dict_values_ + dict_bytes;
            return reader;
        }
        case PatternType::kArithmeticAsc:
        case PatternType::kArithmeticDesc: {
            auto sub_len = decodeVarint64(&view);
            if (sub_len.hasError() || sub_len.value() == 0) {
                return makeError(StatusCode::kDataCorruption, "invalid Mode 4/5 subseq length");
            }
            reader.arith_subseq_len_ = static_cast<size_t>(sub_len.value());
            const size_t first_bytes = reader.arith_subseq_len_ * elem_size;
            if (view.size() < first_bytes) {
                return makeError(StatusCode::kDataCorruption, "truncated Mode 4/5 subsequence");
            }
            reader.arith_first_subseq_ = reinterpret_cast<const uint8_t*>(view.data());
            view.remove_prefix(first_bytes);
            auto step_v = decodeMinMaxValue(type, &view);
            if (step_v.hasError()) {
                return makeError(std::move(step_v.error()));
            }
            switch (type) {
                case DataType::kInt8:
                    if (step_v.value().asInt8() < 0) {
                        return makeError(StatusCode::kDataCorruption, "negative Mode 4/5 step");
                    }
                    reader.arith_step_ = static_cast<uint64_t>(step_v.value().asInt8());
                    break;
                case DataType::kUInt8:
                    reader.arith_step_ = step_v.value().asUInt8();
                    break;
                case DataType::kInt16:
                    if (step_v.value().asInt16() < 0) {
                        return makeError(StatusCode::kDataCorruption, "negative Mode 4/5 step");
                    }
                    reader.arith_step_ = static_cast<uint64_t>(step_v.value().asInt16());
                    break;
                case DataType::kUInt16:
                    reader.arith_step_ = step_v.value().asUInt16();
                    break;
                case DataType::kInt32:
                    if (step_v.value().asInt32() < 0) {
                        return makeError(StatusCode::kDataCorruption, "negative Mode 4/5 step");
                    }
                    reader.arith_step_ = static_cast<uint64_t>(step_v.value().asInt32());
                    break;
                case DataType::kUInt32:
                    reader.arith_step_ = step_v.value().asUInt32();
                    break;
                case DataType::kInt64:
                    if (step_v.value().asInt64() < 0) {
                        return makeError(StatusCode::kDataCorruption, "negative Mode 4/5 step");
                    }
                    reader.arith_step_ = static_cast<uint64_t>(step_v.value().asInt64());
                    break;
                case DataType::kUInt64:
                    reader.arith_step_ = step_v.value().asUInt64();
                    break;
                default:
                    return makeError(StatusCode::kDataCorruption, "invalid type for Mode 4/5");
            }
            return reader;
        }
        default:
            return makeError(StatusCode::kDataCorruption, "unknown pattern type");
    }
}

Result<Variant> PatternReader::get(size_t index) const {
    if (index >= count_) {
        return makeError(StatusCode::kInvalidArg, "pattern index out of bounds");
    }
    const size_t elem_size = fixedTypeByteSize(data_type_);

    switch (pattern_type_) {
        case PatternType::kNone:
            return readFixedElementAsVariant(data_type_, mode0_data_ + index * elem_size);

        case PatternType::kStreamVByte: {
            if (svb_small_int_) {
                return zigzagUnsignedToVariant(data_type_, svb_data_[index]);
            }
            // Start from closest 128-element checkpoint using fast SWAR control-stream sum.
            const size_t cp_idx = index / 128U;
            const size_t rem = index % 128U;
            uint64_t byte_off = 0;
            if (rem <= 64U || (cp_idx + 1U) * 128U > count_) {
                const size_t start = cp_idx * 128U;
                byte_off =
                    svbCheckpoint(cp_idx) +
                    sumSvbCtrlRange(svb_ctrl_, svb_ctrl_bytes_, svb_ctrl_bit_width_, start, index);
            } else {
                const size_t next_start = (cp_idx + 1U) * 128U;
                byte_off = svbCheckpoint(cp_idx + 1U) -
                           sumSvbCtrlRange(
                               svb_ctrl_, svb_ctrl_bytes_, svb_ctrl_bit_width_, index, next_start);
            }
            const size_t nbytes = static_cast<size_t>(
                readBitPacked(svb_ctrl_, svb_ctrl_bytes_, svb_ctrl_bit_width_, index) + 1U);
            if (byte_off + nbytes > svb_data_bytes_) {
                return makeError(StatusCode::kDataCorruption, "Mode 1 data offset out of range");
            }
            uint64_t uval = 0;
            std::memcpy(&uval, svb_data_ + byte_off, nbytes);
            return zigzagUnsignedToVariant(data_type_, uval);
        }

        case PatternType::kPfor: {
            const uint64_t delta =
                readBitPacked(pfor_data_stream_, pfor_data_bytes_, pfor_data_bw_, index);
            const uint64_t sentinel = (pfor_exc_count_ > 0 && pfor_data_bw_ < 64)
                                          ? ((1ULL << pfor_data_bw_) - 1ULL)
                                          : 0ULL;
            if (pfor_exc_count_ > 0 && delta == sentinel) {
                // Binary search sorted exception index stream.
                size_t lo = 0;
                size_t hi = pfor_exc_count_;
                while (lo < hi) {
                    const size_t mid = lo + (hi - lo) / 2;
                    const uint64_t eidx = readBitPacked(
                        pfor_exc_idx_stream_, pfor_exc_idx_bytes_, pfor_exc_idx_bw_, mid);
                    if (eidx < index) {
                        lo = mid + 1;
                    } else if (eidx > index) {
                        hi = mid;
                    } else {
                        const uint64_t eval = readBitPacked(
                            pfor_exc_val_stream_, pfor_exc_val_bytes_, pfor_exc_val_bw_, mid);
                        return zigzagUnsignedToVariant(data_type_, eval);
                    }
                }
                return makeError(StatusCode::kDataCorruption, "missing PFOR exception entry");
            }
            const size_t group = index / pfor_group_size_;
            const uint64_t base =
                readBitPacked(pfor_base_stream_, pfor_base_bytes_, pfor_base_bw_, group);
            return zigzagUnsignedToVariant(data_type_, base + delta);
        }

        case PatternType::kDictionary: {
            const uint64_t didx =
                readBitPacked(dict_indices_, dict_indices_bytes_, dict_idx_bw_, index);
            if (didx >= dict_size_) {
                return makeError(StatusCode::kDataCorruption, "dictionary index out of range");
            }
            return readFixedElementAsVariant(data_type_, dict_values_ + didx * elem_size);
        }

        case PatternType::kArithmeticAsc:
        case PatternType::kArithmeticDesc: {
            const size_t group = index / arith_subseq_len_;
            const size_t off = index % arith_subseq_len_;
            const Variant base =
                readFixedElementAsVariant(data_type_, arith_first_subseq_ + off * elem_size);
            const bool asc = (pattern_type_ == PatternType::kArithmeticAsc);
            const __int128 delta =
                static_cast<__int128>(group) * static_cast<__int128>(arith_step_);
            switch (data_type_) {
                case DataType::kInt8:
                    return Variant::fromInt8(static_cast<int8_t>(asc ? (base.asInt8() + delta)
                                                                     : (base.asInt8() - delta)));
                case DataType::kUInt8:
                    return Variant::fromUInt8(static_cast<uint8_t>(asc ? (base.asUInt8() + delta)
                                                                       : (base.asUInt8() - delta)));
                case DataType::kInt16:
                    return Variant::fromInt16(static_cast<int16_t>(asc ? (base.asInt16() + delta)
                                                                       : (base.asInt16() - delta)));
                case DataType::kUInt16:
                    return Variant::fromUInt16(static_cast<uint16_t>(
                        asc ? (base.asUInt16() + delta) : (base.asUInt16() - delta)));
                case DataType::kInt32:
                    return Variant::fromInt32(static_cast<int32_t>(asc ? (base.asInt32() + delta)
                                                                       : (base.asInt32() - delta)));
                case DataType::kUInt32:
                    return Variant::fromUInt32(static_cast<uint32_t>(
                        asc ? (base.asUInt32() + delta) : (base.asUInt32() - delta)));
                case DataType::kInt64:
                    return Variant::fromInt64(static_cast<int64_t>(asc ? (base.asInt64() + delta)
                                                                       : (base.asInt64() - delta)));
                case DataType::kUInt64: {
                    const uint64_t b = base.asUInt64();
                    const uint64_t d = static_cast<uint64_t>(group) * arith_step_;
                    return Variant::fromUInt64(asc ? (b + d) : (b - d));
                }
                default:
                    return makeError(StatusCode::kDataCorruption, "invalid Mode 4/5 type");
            }
        }
        default:
            return makeError(StatusCode::kDataCorruption, "unsupported pattern type");
    }
}

bool PatternReader::getUInt64Fast(size_t index, uint64_t* out) const noexcept {
    if (index >= count_ || !isIntegralType(data_type_)) {
        return false;
    }
    const size_t elem_size = fixedTypeByteSize(data_type_);

    switch (pattern_type_) {
        case PatternType::kNone:
            *out = readFixedElementAsUInt64(data_type_, mode0_data_ + index * elem_size);
            return true;

        case PatternType::kStreamVByte: {
            if (svb_small_int_) {
                *out = zigzagUnsignedToUInt64(data_type_, svb_data_[index]);
                return true;
            }
            const size_t cp_idx = index / 128U;
            const size_t rem = index % 128U;
            uint64_t byte_off = 0;
            if (rem <= 64U || (cp_idx + 1U) * 128U > count_) {
                const size_t start = cp_idx * 128U;
                byte_off =
                    svbCheckpoint(cp_idx) +
                    sumSvbCtrlRange(svb_ctrl_, svb_ctrl_bytes_, svb_ctrl_bit_width_, start, index);
            } else {
                const size_t next_start = (cp_idx + 1U) * 128U;
                byte_off = svbCheckpoint(cp_idx + 1U) -
                           sumSvbCtrlRange(
                               svb_ctrl_, svb_ctrl_bytes_, svb_ctrl_bit_width_, index, next_start);
            }
            const size_t nbytes = static_cast<size_t>(
                readBitPacked(svb_ctrl_, svb_ctrl_bytes_, svb_ctrl_bit_width_, index) + 1U);
            if (byte_off + nbytes > svb_data_bytes_) {
                return false;
            }
            uint64_t uval = 0;
            std::memcpy(&uval, svb_data_ + byte_off, nbytes);
            *out = zigzagUnsignedToUInt64(data_type_, uval);
            return true;
        }

        case PatternType::kPfor: {
            const uint64_t delta =
                readBitPacked(pfor_data_stream_, pfor_data_bytes_, pfor_data_bw_, index);
            const uint64_t sentinel = (pfor_exc_count_ > 0 && pfor_data_bw_ < 64)
                                          ? ((1ULL << pfor_data_bw_) - 1ULL)
                                          : 0ULL;
            if (pfor_exc_count_ > 0 && delta == sentinel) {
                size_t lo = 0;
                size_t hi = pfor_exc_count_;
                while (lo < hi) {
                    const size_t mid = lo + (hi - lo) / 2;
                    const uint64_t eidx = readBitPacked(
                        pfor_exc_idx_stream_, pfor_exc_idx_bytes_, pfor_exc_idx_bw_, mid);
                    if (eidx < index) {
                        lo = mid + 1;
                    } else if (eidx > index) {
                        hi = mid;
                    } else {
                        const uint64_t eval = readBitPacked(
                            pfor_exc_val_stream_, pfor_exc_val_bytes_, pfor_exc_val_bw_, mid);
                        *out = zigzagUnsignedToUInt64(data_type_, eval);
                        return true;
                    }
                }
                return false;
            }
            const size_t group = index / pfor_group_size_;
            const uint64_t base =
                readBitPacked(pfor_base_stream_, pfor_base_bytes_, pfor_base_bw_, group);
            *out = zigzagUnsignedToUInt64(data_type_, base + delta);
            return true;
        }

        case PatternType::kDictionary: {
            const uint64_t didx =
                readBitPacked(dict_indices_, dict_indices_bytes_, dict_idx_bw_, index);
            if (didx >= dict_size_) {
                return false;
            }
            *out = readFixedElementAsUInt64(data_type_, dict_values_ + didx * elem_size);
            return true;
        }

        case PatternType::kArithmeticAsc:
        case PatternType::kArithmeticDesc: {
            const size_t group = index / arith_subseq_len_;
            const size_t off = index % arith_subseq_len_;
            const uint64_t base =
                readFixedElementAsUInt64(data_type_, arith_first_subseq_ + off * elem_size);
            const uint64_t d = static_cast<uint64_t>(group) * arith_step_;
            const uint64_t res =
                (pattern_type_ == PatternType::kArithmeticAsc) ? (base + d) : (base - d);
            switch (data_type_) {
                case DataType::kInt8:
                    *out = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(res)));
                    return true;
                case DataType::kUInt8:
                    *out = static_cast<uint8_t>(res);
                    return true;
                case DataType::kInt16:
                    *out = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(res)));
                    return true;
                case DataType::kUInt16:
                    *out = static_cast<uint16_t>(res);
                    return true;
                case DataType::kInt32:
                    *out = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(res)));
                    return true;
                case DataType::kUInt32:
                    *out = static_cast<uint32_t>(res);
                    return true;
                default:
                    *out = res;
                    return true;
            }
        }
        default:
            return false;
    }
}

bool PatternReader::getInt64Fast(size_t index, int64_t* out) const noexcept {
    switch (data_type_) {
        case DataType::kInt8:
        case DataType::kInt16:
        case DataType::kInt32:
        case DataType::kInt64: {
            uint64_t u = 0;
            if (!getUInt64Fast(index, &u)) {
                return false;
            }
            *out = static_cast<int64_t>(u);
            return true;
        }
        default:
            return false;
    }
}

Result<uint64_t> PatternReader::getUInt64(size_t index) const {
    if (index >= count_) {
        return makeError(StatusCode::kInvalidArg, "pattern index out of bounds");
    }
    if (!isIntegralType(data_type_)) {
        return makeError(StatusCode::kInvalidArg, "non-integral pattern");
    }
    uint64_t v = 0;
    if (!getUInt64Fast(index, &v)) {
        return makeError(StatusCode::kDataCorruption, "failed decoding integral pattern element");
    }
    return v;
}

Result<int64_t> PatternReader::getInt64(size_t index) const {
    if (index >= count_) {
        return makeError(StatusCode::kInvalidArg, "pattern index out of bounds");
    }
    int64_t v = 0;
    if (!getInt64Fast(index, &v)) {
        return makeError(StatusCode::kInvalidArg, "non-signed-integral or corrupted pattern");
    }
    return v;
}

std::optional<std::optional<size_t>> PatternReader::tryDirectFind(const Variant& target) const {
    if ((pattern_type_ != PatternType::kArithmeticAsc &&
         pattern_type_ != PatternType::kArithmeticDesc) ||
        arith_subseq_len_ != 1 || count_ == 0 || target.type() != data_type_) {
        return std::nullopt;
    }
    auto first_res = get(0);
    if (first_res.hasError()) {
        return std::nullopt;
    }
    const bool asc = (pattern_type_ == PatternType::kArithmeticAsc);
    auto extractSigned = [](const Variant& v) -> __int128 {
        switch (v.type()) {
            case DataType::kInt8:
                return v.asInt8();
            case DataType::kInt16:
                return v.asInt16();
            case DataType::kInt32:
                return v.asInt32();
            case DataType::kInt64:
                return v.asInt64();
            case DataType::kUInt8:
                return v.asUInt8();
            case DataType::kUInt16:
                return v.asUInt16();
            case DataType::kUInt32:
                return v.asUInt32();
            case DataType::kUInt64:
                return v.asUInt64();
            default:
                return 0;
        }
    };

    const __int128 base = extractSigned(first_res.value());
    const __int128 val = extractSigned(target);
    if (arith_step_ == 0) {
        if (val == base) {
            return std::optional<size_t>(0);
        }
        return std::optional<size_t>(std::nullopt);
    }
    const __int128 diff = asc ? (val - base) : (base - val);
    if (diff < 0) {
        return std::optional<size_t>(std::nullopt);
    }
    const __int128 step = static_cast<__int128>(arith_step_);
    if ((diff % step) != 0) {
        return std::optional<size_t>(std::nullopt);
    }
    const __int128 idx = diff / step;
    if (idx >= static_cast<__int128>(count_)) {
        return std::optional<size_t>(std::nullopt);
    }
    return std::optional<size_t>(static_cast<size_t>(idx));
}

Result<std::vector<Variant>> PatternReader::decodeAll() const {
    std::vector<Variant> out;
    out.reserve(count_);
    if (count_ == 0) {
        return out;
    }

    const size_t elem_size = fixedTypeByteSize(data_type_);
    switch (pattern_type_) {
        case PatternType::kNone: {
            for (size_t i = 0; i < count_; ++i) {
                out.push_back(readFixedElementAsVariant(data_type_, mode0_data_ + i * elem_size));
            }
            return out;
        }
        case PatternType::kStreamVByte: {
            if (svb_small_int_) {
                for (size_t i = 0; i < count_; ++i) {
                    out.push_back(zigzagUnsignedToVariant(data_type_, svb_data_[i]));
                }
                return out;
            }
            // Sequential cursor scan: O(1) per element without checkpoint scanning.
            uint64_t byte_off = 0;
            for (size_t i = 0; i < count_; ++i) {
                const size_t nbytes = static_cast<size_t>(
                    readBitPacked(svb_ctrl_, svb_ctrl_bytes_, svb_ctrl_bit_width_, i) + 1U);
                if (byte_off + nbytes > svb_data_bytes_) {
                    return makeError(StatusCode::kDataCorruption,
                                     "Mode 1 data offset out of range");
                }
                uint64_t uval = 0;
                std::memcpy(&uval, svb_data_ + byte_off, nbytes);
                byte_off += nbytes;
                out.push_back(zigzagUnsignedToVariant(data_type_, uval));
            }
            return out;
        }
        case PatternType::kPfor: {
            // Sequential group scan with linear exception cursor (O(1) per element, no bsearch).
            const uint64_t sentinel = (pfor_exc_count_ > 0 && pfor_data_bw_ < 64)
                                          ? ((1ULL << pfor_data_bw_) - 1ULL)
                                          : 0ULL;
            size_t exc_cursor = 0;
            uint64_t next_exc_idx =
                (pfor_exc_count_ > 0)
                    ? readBitPacked(pfor_exc_idx_stream_, pfor_exc_idx_bytes_, pfor_exc_idx_bw_, 0)
                    : std::numeric_limits<uint64_t>::max();
            const size_t num_groups = (count_ + pfor_group_size_ - 1) / pfor_group_size_;
            for (size_t g = 0; g < num_groups; ++g) {
                const uint64_t base =
                    readBitPacked(pfor_base_stream_, pfor_base_bytes_, pfor_base_bw_, g);
                const size_t start = g * pfor_group_size_;
                const size_t end = std::min(start + pfor_group_size_, count_);
                for (size_t i = start; i < end; ++i) {
                    const uint64_t delta =
                        readBitPacked(pfor_data_stream_, pfor_data_bytes_, pfor_data_bw_, i);
                    if (pfor_exc_count_ > 0 && delta == sentinel) {
                        if (exc_cursor >= pfor_exc_count_ || next_exc_idx != i) {
                            return makeError(StatusCode::kDataCorruption,
                                             "missing PFOR exception entry");
                        }
                        const uint64_t eval = readBitPacked(pfor_exc_val_stream_,
                                                            pfor_exc_val_bytes_,
                                                            pfor_exc_val_bw_,
                                                            exc_cursor);
                        ++exc_cursor;
                        next_exc_idx = (exc_cursor < pfor_exc_count_)
                                           ? readBitPacked(pfor_exc_idx_stream_,
                                                           pfor_exc_idx_bytes_,
                                                           pfor_exc_idx_bw_,
                                                           exc_cursor)
                                           : std::numeric_limits<uint64_t>::max();
                        out.push_back(zigzagUnsignedToVariant(data_type_, eval));
                    } else {
                        out.push_back(zigzagUnsignedToVariant(data_type_, base + delta));
                    }
                }
            }
            return out;
        }
        case PatternType::kDictionary: {
            for (size_t i = 0; i < count_; ++i) {
                const uint64_t didx =
                    readBitPacked(dict_indices_, dict_indices_bytes_, dict_idx_bw_, i);
                if (didx >= dict_size_) {
                    return makeError(StatusCode::kDataCorruption, "dictionary index out of range");
                }
                out.push_back(
                    readFixedElementAsVariant(data_type_, dict_values_ + didx * elem_size));
            }
            return out;
        }
        case PatternType::kArithmeticAsc:
        case PatternType::kArithmeticDesc: {
            const bool asc = (pattern_type_ == PatternType::kArithmeticAsc);
            const size_t sub = arith_subseq_len_;
            if (sub == 1U) {
                uint64_t cur = readFixedElementAsUInt64(data_type_, arith_first_subseq_);
                const uint64_t step = arith_step_;
                for (size_t i = 0; i < count_; ++i) {
                    out.push_back(uint64ToIntegralVariant(data_type_, cur));
                    cur = asc ? (cur + step) : (cur - step);
                }
                return out;
            }
            std::vector<uint64_t> bases(sub);
            for (size_t j = 0; j < sub; ++j) {
                bases[j] =
                    readFixedElementAsUInt64(data_type_, arith_first_subseq_ + j * elem_size);
            }
            const uint64_t step = arith_step_;
            uint64_t delta = 0;
            size_t off = 0;
            for (size_t i = 0; i < count_; ++i) {
                const uint64_t val = asc ? (bases[off] + delta) : (bases[off] - delta);
                out.push_back(uint64ToIntegralVariant(data_type_, val));
                if (++off == sub) {
                    off = 0;
                    delta += step;
                }
            }
            return out;
        }
        default:
            return makeError(StatusCode::kDataCorruption, "unsupported pattern type");
    }
}

Result<std::vector<uint64_t>> PatternReader::decodeAllUInt64() const {
    if (!isIntegralType(data_type_)) {
        return makeError(StatusCode::kInvalidArg, "non-integral pattern");
    }
    std::vector<uint64_t> out(count_);
    if (count_ == 0) {
        return out;
    }

    const size_t elem_size = fixedTypeByteSize(data_type_);
    switch (pattern_type_) {
        case PatternType::kNone: {
            if (data_type_ == DataType::kUInt64 || data_type_ == DataType::kInt64) {
                std::memcpy(out.data(), mode0_data_, count_ * sizeof(uint64_t));
            } else {
                for (size_t i = 0; i < count_; ++i) {
                    out[i] = readFixedElementAsUInt64(data_type_, mode0_data_ + i * elem_size);
                }
            }
            return out;
        }
        case PatternType::kStreamVByte: {
            if (svb_small_int_) {
                for (size_t i = 0; i < count_; ++i) {
                    out[i] = zigzagUnsignedToUInt64(data_type_, svb_data_[i]);
                }
                return out;
            }
            // Bulk-unpack control lengths into `out`, then read packed bytes sequentially.
            readBitPackedBatch(svb_ctrl_, svb_ctrl_bytes_, svb_ctrl_bit_width_, count_, out.data());
            uint64_t byte_off = 0;
            const bool is_unsigned =
                (data_type_ == DataType::kUInt16 || data_type_ == DataType::kUInt32 ||
                 data_type_ == DataType::kUInt64);
            for (size_t i = 0; i < count_; ++i) {
                const size_t nbytes = static_cast<size_t>(out[i]) + 1U;
                if (byte_off + nbytes > svb_data_bytes_) {
                    return makeError(StatusCode::kDataCorruption,
                                     "Mode 1 data offset out of range");
                }
                uint64_t uval = 0;
                std::memcpy(&uval, svb_data_ + byte_off, nbytes);
                byte_off += nbytes;
                out[i] = is_unsigned ? uval : zigzagUnsignedToUInt64(data_type_, uval);
            }
            return out;
        }
        case PatternType::kPfor: {
            // Vectorized bulk delta unpack into `out`, followed by group-base addition and
            // sparse exception patching.
            readBitPackedBatch(
                pfor_data_stream_, pfor_data_bytes_, pfor_data_bw_, count_, out.data());

            const size_t num_groups = (count_ + pfor_group_size_ - 1U) / pfor_group_size_;
            const bool is_unsigned =
                (data_type_ == DataType::kUInt8 || data_type_ == DataType::kUInt16 ||
                 data_type_ == DataType::kUInt32 || data_type_ == DataType::kUInt64);

            if (pfor_exc_count_ == 0) {
                for (size_t g = 0; g < num_groups; ++g) {
                    const uint64_t base =
                        readBitPacked(pfor_base_stream_, pfor_base_bytes_, pfor_base_bw_, g);
                    const size_t start = g * pfor_group_size_;
                    const size_t end = std::min(start + pfor_group_size_, count_);
                    if (is_unsigned) {
                        for (size_t i = start; i < end; ++i) {
                            out[i] += base;
                        }
                    } else {
                        for (size_t i = start; i < end; ++i) {
                            out[i] = zigzagUnsignedToUInt64(data_type_, out[i] + base);
                        }
                    }
                }
                return out;
            }

            const uint64_t sentinel =
                (pfor_data_bw_ < 64U) ? ((1ULL << pfor_data_bw_) - 1ULL) : 0ULL;
            std::vector<uint64_t> exc_idxs(pfor_exc_count_);
            std::vector<uint64_t> exc_vals(pfor_exc_count_);
            readBitPackedBatch(pfor_exc_idx_stream_,
                               pfor_exc_idx_bytes_,
                               pfor_exc_idx_bw_,
                               pfor_exc_count_,
                               exc_idxs.data());
            readBitPackedBatch(pfor_exc_val_stream_,
                               pfor_exc_val_bytes_,
                               pfor_exc_val_bw_,
                               pfor_exc_count_,
                               exc_vals.data());

            // Verify sentinel alignment and add bases.
            size_t sentinel_hits = 0;
            for (size_t g = 0; g < num_groups; ++g) {
                const uint64_t base =
                    readBitPacked(pfor_base_stream_, pfor_base_bytes_, pfor_base_bw_, g);
                const size_t start = g * pfor_group_size_;
                const size_t end = std::min(start + pfor_group_size_, count_);
                for (size_t i = start; i < end; ++i) {
                    if (out[i] == sentinel) {
                        ++sentinel_hits;
                    } else {
                        out[i] = is_unsigned ? (out[i] + base)
                                             : zigzagUnsignedToUInt64(data_type_, out[i] + base);
                    }
                }
            }
            if (sentinel_hits != pfor_exc_count_) {
                return makeError(StatusCode::kDataCorruption, "missing PFOR exception entry");
            }
            for (size_t e = 0; e < pfor_exc_count_; ++e) {
                const uint64_t idx = exc_idxs[e];
                if (idx >= count_ || (e > 0 && idx <= exc_idxs[e - 1]) || out[idx] != sentinel) {
                    return makeError(StatusCode::kDataCorruption, "invalid PFOR exception index");
                }
                out[idx] =
                    is_unsigned ? exc_vals[e] : zigzagUnsignedToUInt64(data_type_, exc_vals[e]);
            }
            return out;
        }
        case PatternType::kDictionary: {
            readBitPackedBatch(
                dict_indices_, dict_indices_bytes_, dict_idx_bw_, count_, out.data());
            if (data_type_ == DataType::kUInt64) {
                for (size_t i = 0; i < count_; ++i) {
                    const uint64_t didx = out[i];
                    if (didx >= dict_size_) {
                        return makeError(StatusCode::kDataCorruption,
                                         "dictionary index out of range");
                    }
                    uint64_t val = 0;
                    std::memcpy(&val, dict_values_ + didx * sizeof(uint64_t), sizeof(val));
                    out[i] = val;
                }
                return out;
            }
            for (size_t i = 0; i < count_; ++i) {
                const uint64_t didx = out[i];
                if (didx >= dict_size_) {
                    return makeError(StatusCode::kDataCorruption, "dictionary index out of range");
                }
                out[i] = readFixedElementAsUInt64(data_type_, dict_values_ + didx * elem_size);
            }
            return out;
        }
        case PatternType::kArithmeticAsc:
        case PatternType::kArithmeticDesc: {
            const bool asc = (pattern_type_ == PatternType::kArithmeticAsc);
            const size_t sub = arith_subseq_len_;
            auto narrow = [dt = data_type_](uint64_t res) -> uint64_t {
                switch (dt) {
                    case DataType::kInt8:
                        return static_cast<uint64_t>(
                            static_cast<int64_t>(static_cast<int8_t>(res)));
                    case DataType::kUInt8:
                        return static_cast<uint8_t>(res);
                    case DataType::kInt16:
                        return static_cast<uint64_t>(
                            static_cast<int64_t>(static_cast<int16_t>(res)));
                    case DataType::kUInt16:
                        return static_cast<uint16_t>(res);
                    case DataType::kInt32:
                        return static_cast<uint64_t>(
                            static_cast<int64_t>(static_cast<int32_t>(res)));
                    case DataType::kUInt32:
                        return static_cast<uint32_t>(res);
                    default:
                        return res;
                }
            };
            if (sub == 1U) {
                uint64_t cur = readFixedElementAsUInt64(data_type_, arith_first_subseq_);
                const uint64_t step = arith_step_;
                for (size_t i = 0; i < count_; ++i) {
                    out[i] = narrow(cur);
                    cur = asc ? (cur + step) : (cur - step);
                }
                return out;
            }
            std::vector<uint64_t> bases(sub);
            for (size_t j = 0; j < sub; ++j) {
                bases[j] =
                    readFixedElementAsUInt64(data_type_, arith_first_subseq_ + j * elem_size);
            }
            const uint64_t step = arith_step_;
            uint64_t delta = 0;
            size_t off = 0;
            for (size_t i = 0; i < count_; ++i) {
                out[i] = narrow(asc ? (bases[off] + delta) : (bases[off] - delta));
                if (++off == sub) {
                    off = 0;
                    delta += step;
                }
            }
            return out;
        }
        default:
            return makeError(StatusCode::kDataCorruption, "unsupported pattern type");
    }
}

Result<std::vector<int64_t>> PatternReader::decodeAllInt64() const {
    switch (data_type_) {
        case DataType::kInt8:
        case DataType::kInt16:
        case DataType::kInt32:
        case DataType::kInt64: {
            auto u = decodeAllUInt64();
            if (u.hasError()) {
                return makeError(std::move(u.error()));
            }
            std::vector<int64_t> out(u.value().size());
            std::memcpy(out.data(), u.value().data(), out.size() * sizeof(int64_t));
            return out;
        }
        default:
            return makeError(StatusCode::kInvalidArg, "non-signed-integral pattern");
    }
}

Result<PatternReader::IntegralAggregate> PatternReader::aggregateUInt64() const {
    if (!isIntegralType(data_type_)) {
        return makeError(StatusCode::kInvalidArg, "non-integral pattern");
    }
    IntegralAggregate agg;
    agg.count = count_;
    if (count_ == 0) {
        return agg;
    }

    const bool is_unsigned = (data_type_ == DataType::kBool || data_type_ == DataType::kUInt8 ||
                              data_type_ == DataType::kUInt16 || data_type_ == DataType::kUInt32 ||
                              data_type_ == DataType::kUInt64);

    // O(1) closed-form pushdown for Mode 4 & Mode 5 single-element arithmetic progressions.
    if (is_unsigned &&
        (pattern_type_ == PatternType::kArithmeticAsc ||
         pattern_type_ == PatternType::kArithmeticDesc) &&
        arith_subseq_len_ == 1U) {
        const uint64_t first = readFixedElementAsUInt64(data_type_, arith_first_subseq_);
        const uint64_t span = static_cast<uint64_t>(count_ - 1U) * arith_step_;
        const uint64_t last =
            (pattern_type_ == PatternType::kArithmeticAsc) ? (first + span) : (first - span);
        agg.min_u = std::min(first, last);
        agg.max_u = std::max(first, last);
        const unsigned __int128 endpoints =
            static_cast<unsigned __int128>(first) + static_cast<unsigned __int128>(last);
        agg.sum_u = (endpoints * static_cast<unsigned __int128>(count_)) / 2U;
        return agg;
    }

    auto vals = decodeAllUInt64();
    if (vals.hasError()) {
        return makeError(std::move(vals.error()));
    }
    const auto& v = vals.value();
    uint64_t mn = v[0];
    uint64_t mx = v[0];
    unsigned __int128 sum = 0;
    for (uint64_t x : v) {
        if (x < mn) {
            mn = x;
        }
        if (x > mx) {
            mx = x;
        }
        sum += x;
    }
    agg.min_u = mn;
    agg.max_u = mx;
    agg.sum_u = sum;
    return agg;
}

Result<CompoundPatternReader> CompoundPatternReader::open(std::string_view encoded) {
    if (encoded.empty()) {
        return makeError(StatusCode::kDataCorruption, "empty compound pattern");
    }
    std::string_view view = encoded;
    auto type_byte = readFixed<uint8_t>(&view);
    if (type_byte.hasError() ||
        static_cast<PatternType>(type_byte.value()) != PatternType::kCompound) {
        return makeError(StatusCode::kDataCorruption, "invalid compound pattern tag");
    }
    auto sub_count = decodeVarint64(&view);
    if (sub_count.hasError()) {
        return makeError(std::move(sub_count.error()));
    }

    struct SubMeta {
        DataType type;
        uint64_t offset;
    };
    std::vector<SubMeta> metas;
    metas.reserve(static_cast<size_t>(sub_count.value()));
    for (uint64_t i = 0; i < sub_count.value(); ++i) {
        auto dt = readFixed<uint8_t>(&view);
        if (dt.hasError() || !isValidDataType(dt.value())) {
            return makeError(StatusCode::kDataCorruption, "invalid sub-pattern DataType");
        }
        auto off = decodeVarint64(&view);
        if (off.hasError()) {
            return makeError(std::move(off.error()));
        }
        metas.push_back(SubMeta{static_cast<DataType>(dt.value()), off.value()});
    }

    CompoundPatternReader reader;
    reader.sub_readers_.reserve(metas.size());
    for (size_t i = 0; i < metas.size(); ++i) {
        const uint64_t start = metas[i].offset;
        const uint64_t end = (i + 1 < metas.size()) ? metas[i + 1].offset : encoded.size();
        if (start > end || end > encoded.size()) {
            return makeError(StatusCode::kDataCorruption, "invalid sub-pattern offset bounds");
        }
        auto sub = PatternReader::open(metas[i].type, encoded.substr(start, end - start));
        if (sub.hasError()) {
            return makeError(std::move(sub.error()));
        }
        reader.sub_readers_.push_back(std::move(sub.value()));
    }
    return reader;
}

} // namespace pl::sstv2
