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

#include "cpp/pl/sstv2/encoding.h"

#include <algorithm>
#include <bit>
#include <isa-l/crc64.h>

namespace pl::sstv2 {

size_t encodeVarint64(uint8_t* dst, uint64_t value) {
    size_t n = 0;
    while (value >= 0x80ULL) {
        dst[n++] = static_cast<uint8_t>((value & 0x7FULL) | 0x80ULL);
        value >>= 7;
    }
    dst[n++] = static_cast<uint8_t>(value);
    return n;
}

void appendVarint64(std::string* dst, uint64_t value) {
    uint8_t buf[kMaxVarint64Length];
    const size_t n = encodeVarint64(buf, value);
    dst->append(reinterpret_cast<const char*>(buf), n);
}

size_t varint64Length(uint64_t value) {
    if (value == 0) {
        return 1;
    }
    return static_cast<size_t>((static_cast<unsigned>(std::bit_width(value)) + 6U) / 7U);
}

Result<uint64_t> decodeVarint64At(const uint8_t* data, size_t size, size_t* pos) {
    size_t i = *pos;
    if (i < size && (data[i] & 0x80U) == 0U) {
        *pos = i + 1;
        return data[i];
    }
    uint64_t result = 0;
    unsigned shift = 0;
    while (i < size && shift < 64U) {
        const uint8_t byte = data[i++];
        if (shift == 63U && byte > 1U) {
            return makeError(StatusCode::kDataCorruption, "varint64 overflow");
        }
        result |= static_cast<uint64_t>(byte & 0x7FU) << shift;
        if ((byte & 0x80U) == 0U) {
            *pos = i;
            return result;
        }
        shift += 7U;
    }
    return makeError(StatusCode::kDataCorruption, "truncated or invalid varint64");
}

Result<uint64_t> decodeVarint64(std::string_view* input) {
    size_t pos = 0;
    auto res =
        decodeVarint64At(reinterpret_cast<const uint8_t*>(input->data()), input->size(), &pos);
    if (res.hasError()) {
        return res;
    }
    input->remove_prefix(pos);
    return res;
}

uint64_t crc64Update(uint64_t crc, const void* data, size_t len) {
    if (len == 0) {
        return crc;
    }
    return crc64_ecma_refl(crc, static_cast<const unsigned char*>(data), len);
}

uint64_t crc64(const void* data, size_t len) {
    return crc64Update(0, data, len);
}

uint8_t bitWidthForMax(uint64_t max_value) {
    if (max_value == 0) {
        return 0;
    }
    return static_cast<uint8_t>(std::bit_width(max_value));
}

BitPackWriter::BitPackWriter(uint8_t bit_width, size_t expected_count) : bit_width_(bit_width) {
    if (expected_count > 0 && bit_width > 0) {
        buffer_.reserve(bitPackedByteSize(expected_count, bit_width));
    }
}

void BitPackWriter::append(uint64_t value) {
    if (bit_width_ == 0) {
        ++count_;
        return;
    }
    const size_t bit_offset = count_ * bit_width_;
    const size_t byte_idx = bit_offset >> 3U;
    const unsigned bit_in_byte = static_cast<unsigned>(bit_offset & 7U);
    const size_t required_bytes = (bit_offset + bit_width_ + 7U) >> 3U;
    if (buffer_.size() < required_bytes) {
        buffer_.resize(required_bytes, 0);
    }

    const uint64_t masked = (bit_width_ == 64U) ? value : (value & ((1ULL << bit_width_) - 1ULL));

    // Fast 64-bit unaligned word path when bit_in_byte + bit_width <= 64 and buffer has 8 bytes.
    if (bit_in_byte + bit_width_ <= 64U && byte_idx + sizeof(uint64_t) <= buffer_.size()) {
        uint64_t word = 0;
        std::memcpy(&word, buffer_.data() + byte_idx, sizeof(word));
        word |= (masked << bit_in_byte);
        std::memcpy(buffer_.data() + byte_idx, &word, sizeof(word));
        ++count_;
        return;
    }

    // General byte-wise fallback (also handles tail bytes and bit_in_byte + bit_width > 64).
    size_t remaining = bit_width_;
    size_t cur_bit = bit_offset;
    uint64_t cur_val = masked;
    while (remaining > 0) {
        const size_t bi = cur_bit >> 3U;
        const unsigned bib = static_cast<unsigned>(cur_bit & 7U);
        const size_t chunk = std::min<size_t>(remaining, 8U - bib);
        const uint8_t mask = static_cast<uint8_t>((1U << chunk) - 1U);
        buffer_[bi] |= static_cast<uint8_t>((cur_val & mask) << bib);
        cur_val >>= chunk;
        cur_bit += chunk;
        remaining -= chunk;
    }
    ++count_;
}

uint64_t readBitPacked(const uint8_t* data, size_t data_len, uint8_t bit_width, size_t index) {
    if (bit_width == 0) {
        return 0;
    }
    const size_t bit_offset = index * bit_width;
    const size_t byte_idx = bit_offset >> 3U;
    const unsigned bit_in_byte = static_cast<unsigned>(bit_offset & 7U);

    // Fast 64-bit single-load path (covers virtually all interior elements when bit_width <= 57).
    if (bit_in_byte + bit_width <= 64U && byte_idx + sizeof(uint64_t) <= data_len) {
        uint64_t word = 0;
        std::memcpy(&word, data + byte_idx, sizeof(word));
        const uint64_t shifted = word >> bit_in_byte;
        return (bit_width == 64U) ? shifted : (shifted & ((1ULL << bit_width) - 1ULL));
    }

    size_t remaining = bit_width;
    size_t cur_bit = bit_offset;
    uint64_t result = 0;
    unsigned shift = 0;
    while (remaining > 0) {
        const size_t bi = cur_bit >> 3U;
        if (bi >= data_len) {
            break;
        }
        const unsigned bib = static_cast<unsigned>(cur_bit & 7U);
        const size_t chunk = std::min<size_t>(remaining, 8U - bib);
        const uint8_t mask = static_cast<uint8_t>((1U << chunk) - 1U);
        const uint64_t bits = static_cast<uint64_t>((data[bi] >> bib) & mask);
        result |= (bits << shift);
        cur_bit += chunk;
        shift += static_cast<unsigned>(chunk);
        remaining -= chunk;
    }
    return result;
}

void readBitPackedBatch(
    const uint8_t* data, size_t data_len, uint8_t bit_width, size_t count, uint64_t* out) {
    if (count == 0) {
        return;
    }
    if (bit_width == 0) {
        std::memset(out, 0, count * sizeof(uint64_t));
        return;
    }
    switch (bit_width) {
        case 1: {
            size_t i = 0;
            const size_t full_bytes = std::min(count >> 3U, data_len);
            for (size_t b = 0; b < full_bytes; ++b) {
                const uint8_t v = data[b];
                out[i + 0] = (v >> 0) & 1U;
                out[i + 1] = (v >> 1) & 1U;
                out[i + 2] = (v >> 2) & 1U;
                out[i + 3] = (v >> 3) & 1U;
                out[i + 4] = (v >> 4) & 1U;
                out[i + 5] = (v >> 5) & 1U;
                out[i + 6] = (v >> 6) & 1U;
                out[i + 7] = (v >> 7) & 1U;
                i += 8;
            }
            for (; i < count; ++i) {
                out[i] = readBitPacked(data, data_len, 1, i);
            }
            return;
        }
        case 2: {
            size_t i = 0;
            const size_t full_bytes = std::min(count >> 2U, data_len);
            for (size_t b = 0; b < full_bytes; ++b) {
                const uint8_t v = data[b];
                out[i + 0] = (v >> 0) & 3U;
                out[i + 1] = (v >> 2) & 3U;
                out[i + 2] = (v >> 4) & 3U;
                out[i + 3] = (v >> 6) & 3U;
                i += 4;
            }
            for (; i < count; ++i) {
                out[i] = readBitPacked(data, data_len, 2, i);
            }
            return;
        }
        case 4: {
            size_t i = 0;
            const size_t full_bytes = std::min(count >> 1U, data_len);
            for (size_t b = 0; b < full_bytes; ++b) {
                const uint8_t v = data[b];
                out[i + 0] = v & 0xFU;
                out[i + 1] = v >> 4U;
                i += 2;
            }
            for (; i < count; ++i) {
                out[i] = readBitPacked(data, data_len, 4, i);
            }
            return;
        }
        case 8: {
            const size_t n = std::min(count, data_len);
            for (size_t i = 0; i < n; ++i) {
                out[i] = data[i];
            }
            for (size_t i = n; i < count; ++i) {
                out[i] = 0;
            }
            return;
        }
        case 16: {
            const size_t n = std::min(count, data_len / 2U);
            for (size_t i = 0; i < n; ++i) {
                uint16_t v = 0;
                std::memcpy(&v, data + i * 2U, sizeof(v));
                out[i] = v;
            }
            for (size_t i = n; i < count; ++i) {
                out[i] = readBitPacked(data, data_len, 16, i);
            }
            return;
        }
        case 32: {
            const size_t n = std::min(count, data_len / 4U);
            for (size_t i = 0; i < n; ++i) {
                uint32_t v = 0;
                std::memcpy(&v, data + i * 4U, sizeof(v));
                out[i] = v;
            }
            for (size_t i = n; i < count; ++i) {
                out[i] = readBitPacked(data, data_len, 32, i);
            }
            return;
        }
        case 64: {
            const size_t n = std::min(count, data_len / 8U);
            if (n > 0) {
                std::memcpy(out, data, n * sizeof(uint64_t));
            }
            for (size_t i = n; i < count; ++i) {
                out[i] = readBitPacked(data, data_len, 64, i);
            }
            return;
        }
        default:
            break;
    }

    // General fast path: bit_width <= 57 guarantees single 64-bit load covers any interior item.
    if (bit_width <= 57U && data_len >= sizeof(uint64_t)) {
        const uint64_t mask = (1ULL << bit_width) - 1ULL;
        const size_t safe_bit_limit = (data_len - sizeof(uint64_t)) * 8U;
        size_t i = 0;
        size_t bit_off = 0;
        for (; i < count && bit_off <= safe_bit_limit; ++i, bit_off += bit_width) {
            uint64_t w = 0;
            std::memcpy(&w, data + (bit_off >> 3U), sizeof(w));
            out[i] = (w >> (bit_off & 7U)) & mask;
        }
        for (; i < count; ++i) {
            out[i] = readBitPacked(data, data_len, bit_width, i);
        }
        return;
    }

    for (size_t i = 0; i < count; ++i) {
        out[i] = readBitPacked(data, data_len, bit_width, i);
    }
}

} // namespace pl::sstv2
