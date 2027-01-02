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

#include "cpp/pl/sstv2/bloom_filter.h"

#include <algorithm>
#include <cmath>
#include <cstring>

#define XXH_STATIC_LINKING_ONLY
#include <xxhash.h>

#include "cpp/pl/sstv2/encoding.h"

namespace pl::sstv2 {

namespace {

constexpr uint64_t kBloomSeed = 0x9E3779B97F4A7C15ULL;

// Small stack-buffered accumulator: feeds XXH3_128bits_withSeed in one shot for keys <= 256B
// (avoiding streaming state initialization overhead), falling back to XXH3_state_t for larger keys.
class FastKeyHasher {
public:
    explicit FastKeyHasher(uint64_t seed) : seed_(seed) {}

    void update(const void* data, size_t len) {
        if (streaming_) {
            XXH3_128bits_update(&st_, data, len);
            return;
        }
        if (len <= kInlineBufSize - inline_len_) {
            if (len > 0) {
                std::memcpy(inline_buf_ + inline_len_, data, len);
                inline_len_ += len;
            }
            return;
        }
        streaming_ = true;
        XXH3_128bits_reset_withSeed(&st_, seed_);
        if (inline_len_ > 0) {
            XXH3_128bits_update(&st_, inline_buf_, inline_len_);
        }
        XXH3_128bits_update(&st_, data, len);
    }

    [[nodiscard]] XXH128_hash_t digest128() {
        if (!streaming_) {
            return XXH3_128bits_withSeed(inline_buf_, inline_len_, seed_);
        }
        return XXH3_128bits_digest(&st_);
    }

    [[nodiscard]] uint64_t digest64() {
        if (!streaming_) {
            return XXH3_64bits_withSeed(inline_buf_, inline_len_, seed_);
        }
        return XXH3_128bits_digest(&st_).low64;
    }

private:
    static constexpr size_t kInlineBufSize = 256;
    uint64_t seed_{0};
    bool streaming_{false};
    size_t inline_len_{0};
    uint8_t inline_buf_[kInlineBufSize];
    XXH3_state_t st_;
};

void hashVariantStream(FastKeyHasher* h, const Variant& v) {
    const uint8_t tag = static_cast<uint8_t>(v.type());
    h->update(&tag, sizeof(tag));
    switch (v.type()) {
        case DataType::kNone:
            break;
        case DataType::kBool: {
            const uint8_t b = v.asBool() ? 1U : 0U;
            h->update(&b, sizeof(b));
            break;
        }
        case DataType::kInt8: {
            const auto x = v.asInt8();
            h->update(&x, sizeof(x));
            break;
        }
        case DataType::kUInt8: {
            const auto x = v.asUInt8();
            h->update(&x, sizeof(x));
            break;
        }
        case DataType::kInt16: {
            const auto x = v.asInt16();
            h->update(&x, sizeof(x));
            break;
        }
        case DataType::kUInt16: {
            const auto x = v.asUInt16();
            h->update(&x, sizeof(x));
            break;
        }
        case DataType::kInt32: {
            const auto x = v.asInt32();
            h->update(&x, sizeof(x));
            break;
        }
        case DataType::kUInt32: {
            const auto x = v.asUInt32();
            h->update(&x, sizeof(x));
            break;
        }
        case DataType::kInt64: {
            const auto x = v.asInt64();
            h->update(&x, sizeof(x));
            break;
        }
        case DataType::kUInt64: {
            const auto x = v.asUInt64();
            h->update(&x, sizeof(x));
            break;
        }
        case DataType::kFloat: {
            const auto x = v.asFloat();
            h->update(&x, sizeof(x));
            break;
        }
        case DataType::kDouble: {
            const auto x = v.asDouble();
            h->update(&x, sizeof(x));
            break;
        }
        case DataType::kLongDouble: {
            const auto x = v.asLongDouble();
            h->update(&x, sizeof(x));
            break;
        }
        case DataType::kTime: {
            const auto t = v.asTime();
            h->update(&t.seconds, sizeof(t.seconds));
            h->update(&t.nanoseconds, sizeof(t.nanoseconds));
            break;
        }
        case DataType::kVersion: {
            const auto ver = v.asVersion();
            h->update(&ver.major, sizeof(ver.major));
            h->update(&ver.minor, sizeof(ver.minor));
            break;
        }
        case DataType::kString:
        case DataType::kU16String:
        case DataType::kU32String:
        case DataType::kBinary: {
            const auto& bytes = v.asBytes();
            const uint64_t len = bytes.size();
            h->update(&len, sizeof(len));
            if (!bytes.empty()) {
                h->update(bytes.data(), bytes.size());
            }
            break;
        }
        default:
            break;
    }
}

void hashValueStream(FastKeyHasher* h, const Value& val) {
    if (val.isArray()) {
        const uint8_t tag = static_cast<uint8_t>(DataType::kArray);
        h->update(&tag, sizeof(tag));
        const uint64_t n = val.asArray().size();
        h->update(&n, sizeof(n));
        for (const auto& elem : val.asArray()) {
            hashVariantStream(h, elem);
        }
    } else if (val.isMap()) {
        const uint8_t tag = static_cast<uint8_t>(DataType::kMap);
        h->update(&tag, sizeof(tag));
        const uint64_t n = val.asMap().size();
        h->update(&n, sizeof(n));
        for (const auto& [k, v] : val.asMap()) {
            hashVariantStream(h, k);
            hashVariantStream(h, v);
        }
    } else {
        hashVariantStream(h, val.asVariant());
    }
}

} // namespace

uint64_t hashKeyValues(const std::vector<Value>& key_values, uint64_t seed) {
    FastKeyHasher h(seed);
    for (const auto& v : key_values) {
        hashValueStream(&h, v);
    }
    return h.digest64();
}

std::pair<uint64_t, uint64_t> BloomFilter::computeHashPair(const std::vector<Value>& key_values) {
    FastKeyHasher h(kBloomSeed);
    for (const auto& v : key_values) {
        hashValueStream(&h, v);
    }
    const XXH128_hash_t d = h.digest128();
    return {d.low64, d.high64 | 1ULL};
}

std::pair<uint64_t, uint64_t> BloomFilter::computeHashPairSubset(
    const std::vector<Value>& all_key, const std::vector<uint64_t>& indices) {
    FastKeyHasher h(kBloomSeed);
    for (uint64_t idx : indices) {
        hashValueStream(&h, all_key[idx]);
    }
    const XXH128_hash_t d = h.digest128();
    return {d.low64, d.high64 | 1ULL};
}

BloomFilter BloomFilter::create(size_t expected_items, double fp_rate) {
    BloomFilter bf;
    bf.version_ = kBloomFilterVersion;
    const size_t n = std::max<size_t>(expected_items, 1);
    const double p = std::clamp(fp_rate, 1e-7, 0.5);
    const double ln2 = std::log(2.0);
    const double m_double = -static_cast<double>(n) * std::log(p) / (ln2 * ln2);
    const uint64_t num_bits = std::max<uint64_t>(64ULL, static_cast<uint64_t>(std::ceil(m_double)));
    const double k_double = (static_cast<double>(num_bits) / static_cast<double>(n)) * ln2;
    const uint32_t num_hashes = static_cast<uint32_t>(std::clamp(std::round(k_double), 1.0, 30.0));

    bf.num_bits_ = num_bits;
    bf.num_hashes_ = num_hashes;
    bf.row_count_ = 0;
    bf.bits_.assign(static_cast<size_t>((num_bits + 7ULL) / 8ULL), 0);
    return bf;
}

BloomFilter BloomFilter::buildFromHashes(const std::vector<std::pair<uint64_t, uint64_t>>& hashes,
                                         double fp_rate) {
    BloomFilter bf = create(hashes.size(), fp_rate);
    for (const auto& [h1, h2] : hashes) {
        bf.addHashPair(h1, h2);
    }
    return bf;
}

void BloomFilter::addHashPair(uint64_t h1, uint64_t h2) {
    if (num_bits_ == 0) {
        return;
    }
    for (uint32_t i = 0; i < num_hashes_; ++i) {
        const uint64_t bit = (h1 + static_cast<uint64_t>(i) * h2) % num_bits_;
        bits_[bit / 8ULL] |= static_cast<uint8_t>(1U << (bit % 8ULL));
    }
    ++row_count_;
}

void BloomFilter::add(const std::vector<Value>& key_values) {
    const auto [h1, h2] = computeHashPair(key_values);
    addHashPair(h1, h2);
}

bool BloomFilter::mayContainHashPair(uint64_t h1, uint64_t h2) const {
    if (num_bits_ == 0 || row_count_ == 0) {
        return false;
    }
    for (uint32_t i = 0; i < num_hashes_; ++i) {
        const uint64_t bit = (h1 + static_cast<uint64_t>(i) * h2) % num_bits_;
        if ((bits_[bit / 8ULL] & static_cast<uint8_t>(1U << (bit % 8ULL))) == 0U) {
            return false;
        }
    }
    return true;
}

bool BloomFilter::mayContain(const std::vector<Value>& key_values) const {
    const auto [h1, h2] = computeHashPair(key_values);
    return mayContainHashPair(h1, h2);
}

bool BloomFilter::mayContainSubset(const std::vector<Value>& all_key,
                                   const std::vector<uint64_t>& indices) const {
    const auto [h1, h2] = computeHashPairSubset(all_key, indices);
    return mayContainHashPair(h1, h2);
}

std::string BloomFilter::encode() const {
    const size_t byte_len = static_cast<size_t>((num_bits_ + 7ULL) / 8ULL);
    std::string out;
    out.resize(kBloomFilterHeaderSize + byte_len, '\0');

    auto* dst = reinterpret_cast<uint8_t*>(out.data());
    encodeFixed32(dst + 0, kBloomFilterMagic);
    encodeFixed32(dst + 4, version_);
    encodeFixed32(dst + 8, num_hashes_);
    encodeFixed64(dst + 12, num_bits_);
    encodeFixed64(dst + 20, row_count_);
    encodeFixed64(dst + 28, 0ULL);
    if (byte_len > 0) {
        std::memcpy(dst + kBloomFilterHeaderSize, bits_.data(), byte_len);
    }
    const uint64_t checksum = crc64(dst, out.size());
    encodeFixed64(dst + 28, checksum);
    return out;
}

Result<BloomFilter> BloomFilter::decode(std::string_view data) {
    if (data.size() < kBloomFilterHeaderSize) {
        return makeError(StatusCode::kDataCorruption, "bloom filter shorter than header");
    }
    const auto* src = reinterpret_cast<const uint8_t*>(data.data());
    const uint32_t magic = decodeFixed32(src + 0);
    if (magic != kBloomFilterMagic) {
        return makeError(StatusCode::kDataCorruption, "invalid bloom filter magic code");
    }
    const uint32_t version = decodeFixed32(src + 4);
    if (version != kBloomFilterVersion) {
        return makeError(StatusCode::kInvalidFormat, "unsupported bloom filter version");
    }
    const uint32_t num_hashes = decodeFixed32(src + 8);
    const uint64_t num_bits = decodeFixed64(src + 12);
    const uint64_t row_count = decodeFixed64(src + 20);
    const uint64_t stored_crc = decodeFixed64(src + 28);

    const size_t expected_bit_bytes = static_cast<size_t>((num_bits + 7ULL) / 8ULL);
    if (data.size() != kBloomFilterHeaderSize + expected_bit_bytes) {
        return makeError(StatusCode::kDataCorruption, "bloom filter size mismatch");
    }

    uint64_t crc = crc64Update(0, src, 28);
    const uint64_t zero = 0;
    crc = crc64Update(crc, &zero, sizeof(zero));
    crc = crc64Update(crc, src + kBloomFilterHeaderSize, expected_bit_bytes);
    if (crc != stored_crc) {
        return makeError(StatusCode::kDataCorruption, "bloom filter checksum mismatch");
    }

    BloomFilter bf;
    bf.version_ = version;
    bf.num_hashes_ = num_hashes;
    bf.num_bits_ = num_bits;
    bf.row_count_ = row_count;
    bf.bits_.assign(src + kBloomFilterHeaderSize, src + data.size());
    return bf;
}

} // namespace pl::sstv2
