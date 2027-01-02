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

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>
#include <string_view>
#include <vector>

#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

// Standard 7-bit little-endian varints (Protobuf compatible, up to 10 bytes for uint64_t).
inline constexpr size_t kMaxVarint64Length = 10;

void appendVarint64(std::string* dst, uint64_t value);
size_t encodeVarint64(uint8_t* dst, uint64_t value);
size_t varint64Length(uint64_t value);

Result<uint64_t> decodeVarint64(std::string_view* input);
Result<uint64_t> decodeVarint64At(const uint8_t* data, size_t size, size_t* pos);

// ZigZag encoding for signed integers (Section 2.4).
constexpr uint16_t zigzagEncode16(int16_t v) {
    return static_cast<uint16_t>((static_cast<uint16_t>(v) << 1) ^ static_cast<uint16_t>(v >> 15));
}

constexpr int16_t zigzagDecode16(uint16_t v) {
    return static_cast<int16_t>((v >> 1) ^ static_cast<uint16_t>(-static_cast<int16_t>(v & 1U)));
}

constexpr uint32_t zigzagEncode32(int32_t v) {
    return (static_cast<uint32_t>(v) << 1) ^ static_cast<uint32_t>(v >> 31);
}

constexpr int32_t zigzagDecode32(uint32_t v) {
    return static_cast<int32_t>((v >> 1) ^ static_cast<uint32_t>(-static_cast<int32_t>(v & 1U)));
}

constexpr uint64_t zigzagEncode64(int64_t v) {
    return (static_cast<uint64_t>(v) << 1) ^ static_cast<uint64_t>(v >> 63);
}

constexpr int64_t zigzagDecode64(uint64_t v) {
    return static_cast<int64_t>((v >> 1) ^ static_cast<uint64_t>(-static_cast<int64_t>(v & 1ULL)));
}

// Fixed-width little-endian serialization helpers.
inline void encodeFixed32(uint8_t* dst, uint32_t value) {
    std::memcpy(dst, &value, sizeof(value));
}

inline void encodeFixed64(uint8_t* dst, uint64_t value) {
    std::memcpy(dst, &value, sizeof(value));
}

inline uint32_t decodeFixed32(const uint8_t* src) {
    uint32_t value = 0;
    std::memcpy(&value, src, sizeof(value));
    return value;
}

inline uint64_t decodeFixed64(const uint8_t* src) {
    uint64_t value = 0;
    std::memcpy(&value, src, sizeof(value));
    return value;
}

template <typename T> inline void appendFixed(std::string* dst, T value) {
    const auto* bytes = reinterpret_cast<const char*>(&value);
    dst->append(bytes, sizeof(T));
}

template <typename T> inline Result<T> readFixed(std::string_view* input) {
    if (input->size() < sizeof(T)) {
        return makeError(StatusCode::kDataCorruption, "unexpected EOF while reading fixed value");
    }
    T value{};
    std::memcpy(&value, input->data(), sizeof(T));
    input->remove_prefix(sizeof(T));
    return value;
}

// Standard CRC-64-ECMA (polynomial 0xC96C5795D7870F42 reversed) for 64-bit checksums.
uint64_t crc64Update(uint64_t crc, const void* data, size_t len);
uint64_t crc64(const void* data, size_t len);
inline uint64_t crc64(std::string_view data) {
    return crc64(data.data(), data.size());
}

// Bit-packing helpers (Section 4.4): earlier elements occupy lower bits of the bitstream.
uint8_t bitWidthForMax(uint64_t max_value);

class BitPackWriter {
public:
    explicit BitPackWriter(uint8_t bit_width, size_t expected_count = 0);

    void append(uint64_t value);
    [[nodiscard]] const std::vector<uint8_t>& bytes() const { return buffer_; }
    [[nodiscard]] std::string toString() const {
        return std::string(reinterpret_cast<const char*>(buffer_.data()), buffer_.size());
    }
    [[nodiscard]] size_t count() const { return count_; }
    [[nodiscard]] uint8_t bitWidth() const { return bit_width_; }

private:
    uint8_t bit_width_{0};
    size_t count_{0};
    std::vector<uint8_t> buffer_;
};

// Direct O(1) random access reader over bit-packed stream (bit_width in [0, 64]).
uint64_t readBitPacked(const uint8_t* data, size_t data_len, uint8_t bit_width, size_t index);

// Bulk sequential unpack of `count` bit-packed integers into `out` (auto-vectorizable fast paths).
void readBitPackedBatch(
    const uint8_t* data, size_t data_len, uint8_t bit_width, size_t count, uint64_t* out);

// Exact byte size required for `count` items of `bit_width` bits.
inline size_t bitPackedByteSize(size_t count, uint8_t bit_width) {
    if (count == 0 || bit_width == 0) {
        return 0;
    }
    // Use 128-bit arithmetic to avoid overflow.
    const unsigned __int128 total_bits =
        static_cast<unsigned __int128>(count) * static_cast<unsigned __int128>(bit_width);
    return static_cast<size_t>((total_bits + 7U) / 8U);
}

} // namespace pl::sstv2
