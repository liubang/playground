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

#include "cpp/pl/sstv2/types.h"

#include <algorithm>
#include <cmath>
#include <cstring>

#include "cpp/pl/sstv2/encoding.h"

namespace pl::sstv2 {

namespace {

int compareBytes(std::string_view a, std::string_view b) {
    const size_t min_len = std::min(a.size(), b.size());
    if (min_len > 0) {
        const int cmp = std::memcmp(a.data(), b.data(), min_len);
        if (cmp != 0) {
            return cmp < 0 ? -1 : 1;
        }
    }
    if (a.size() < b.size()) {
        return -1;
    }
    if (a.size() > b.size()) {
        return 1;
    }
    return 0;
}

template <typename T> int compareScalar(T a, T b) {
    if (a < b) {
        return -1;
    }
    if (a > b) {
        return 1;
    }
    return 0;
}

template <typename T> int compareFloat(T a, T b) {
    const bool a_nan = std::isnan(a);
    const bool b_nan = std::isnan(b);
    if (a_nan && b_nan) {
        return 0;
    }
    if (a_nan) {
        return 1;
    }
    if (b_nan) {
        return -1;
    }
    if (a < b) {
        return -1;
    }
    if (a > b) {
        return 1;
    }
    return 0;
}

} // namespace

size_t fixedTypeByteSize(DataType t) {
    switch (t) {
        case DataType::kBool:
        case DataType::kInt8:
        case DataType::kUInt8:
            return 1;
        case DataType::kInt16:
        case DataType::kUInt16:
            return 2;
        case DataType::kInt32:
        case DataType::kUInt32:
        case DataType::kFloat:
            return 4;
        case DataType::kInt64:
        case DataType::kUInt64:
        case DataType::kDouble:
            return 8;
        case DataType::kLongDouble:
            return sizeof(long double);
        case DataType::kTime:
            return sizeof(int64_t) + sizeof(uint32_t);
        case DataType::kVersion:
            return sizeof(uint64_t) * 2;
        default:
            return 0;
    }
}

std::string_view dataTypeName(DataType t) {
    switch (t) {
        case DataType::kNone:
            return "None";
        case DataType::kBool:
            return "Bool";
        case DataType::kInt8:
            return "Int8";
        case DataType::kUInt8:
            return "UInt8";
        case DataType::kInt16:
            return "Int16";
        case DataType::kUInt16:
            return "UInt16";
        case DataType::kInt32:
            return "Int32";
        case DataType::kUInt32:
            return "UInt32";
        case DataType::kInt64:
            return "Int64";
        case DataType::kUInt64:
            return "UInt64";
        case DataType::kFloat:
            return "Float";
        case DataType::kDouble:
            return "Double";
        case DataType::kLongDouble:
            return "LongDouble";
        case DataType::kTime:
            return "Time";
        case DataType::kVersion:
            return "Version";
        case DataType::kString:
            return "String";
        case DataType::kU16String:
            return "U16String";
        case DataType::kU32String:
            return "U32String";
        case DataType::kBinary:
            return "Binary";
        case DataType::kArray:
            return "Array";
        case DataType::kMap:
            return "Map";
        case DataType::kDataBlock:
            return "DataBlock";
        case DataType::kIndexBlock:
            return "IndexBlock";
    }
    return "Unknown";
}

Variant Variant::fromBool(bool v) {
    Variant out;
    out.type_ = DataType::kBool;
    out.storage_ = v;
    return out;
}
Variant Variant::fromInt8(int8_t v) {
    Variant out;
    out.type_ = DataType::kInt8;
    out.storage_ = v;
    return out;
}
Variant Variant::fromUInt8(uint8_t v) {
    Variant out;
    out.type_ = DataType::kUInt8;
    out.storage_ = v;
    return out;
}
Variant Variant::fromInt16(int16_t v) {
    Variant out;
    out.type_ = DataType::kInt16;
    out.storage_ = v;
    return out;
}
Variant Variant::fromUInt16(uint16_t v) {
    Variant out;
    out.type_ = DataType::kUInt16;
    out.storage_ = v;
    return out;
}
Variant Variant::fromInt32(int32_t v) {
    Variant out;
    out.type_ = DataType::kInt32;
    out.storage_ = v;
    return out;
}
Variant Variant::fromUInt32(uint32_t v) {
    Variant out;
    out.type_ = DataType::kUInt32;
    out.storage_ = v;
    return out;
}
Variant Variant::fromInt64(int64_t v) {
    Variant out;
    out.type_ = DataType::kInt64;
    out.storage_ = v;
    return out;
}
Variant Variant::fromUInt64(uint64_t v) {
    Variant out;
    out.type_ = DataType::kUInt64;
    out.storage_ = v;
    return out;
}
Variant Variant::fromFloat(float v) {
    Variant out;
    out.type_ = DataType::kFloat;
    out.storage_ = v;
    return out;
}
Variant Variant::fromDouble(double v) {
    Variant out;
    out.type_ = DataType::kDouble;
    out.storage_ = v;
    return out;
}
Variant Variant::fromLongDouble(long double v) {
    Variant out;
    out.type_ = DataType::kLongDouble;
    out.storage_ = v;
    return out;
}
Variant Variant::fromTime(Time v) {
    Variant out;
    out.type_ = DataType::kTime;
    out.storage_ = v;
    return out;
}
Variant Variant::fromVersion(Version v) {
    Variant out;
    out.type_ = DataType::kVersion;
    out.storage_ = v;
    return out;
}
Variant Variant::fromString(std::string v) {
    Variant out;
    out.type_ = DataType::kString;
    out.storage_ = std::move(v);
    return out;
}
Variant Variant::fromU16String(std::u16string_view v) {
    std::string bytes(reinterpret_cast<const char*>(v.data()), v.size() * sizeof(char16_t));
    return fromU16Bytes(std::move(bytes));
}
Variant Variant::fromU16Bytes(std::string raw_bytes) {
    Variant out;
    out.type_ = DataType::kU16String;
    out.storage_ = std::move(raw_bytes);
    return out;
}
Variant Variant::fromU32String(std::u32string_view v) {
    std::string bytes(reinterpret_cast<const char*>(v.data()), v.size() * sizeof(char32_t));
    return fromU32Bytes(std::move(bytes));
}
Variant Variant::fromU32Bytes(std::string raw_bytes) {
    Variant out;
    out.type_ = DataType::kU32String;
    out.storage_ = std::move(raw_bytes);
    return out;
}
Variant Variant::fromBinary(std::string v) {
    Variant out;
    out.type_ = DataType::kBinary;
    out.storage_ = std::move(v);
    return out;
}

size_t Variant::userVisibleSize() const {
    if (type_ == DataType::kNone) {
        return 0;
    }
    if (isFixedSizeType(type_)) {
        return fixedTypeByteSize(type_);
    }
    if (isVariableSizeType(type_)) {
        return asBytes().size();
    }
    return 0;
}

void Variant::encodePayload(std::string* dst) const {
    switch (type_) {
        case DataType::kNone:
            break;
        case DataType::kBool: {
            const uint8_t b = asBool() ? 1U : 0U;
            dst->push_back(static_cast<char>(b));
            break;
        }
        case DataType::kInt8:
            appendFixed(dst, asInt8());
            break;
        case DataType::kUInt8:
            appendFixed(dst, asUInt8());
            break;
        case DataType::kInt16:
            appendVarint64(dst, zigzagEncode16(asInt16()));
            break;
        case DataType::kUInt16:
            appendVarint64(dst, asUInt16());
            break;
        case DataType::kInt32:
            appendVarint64(dst, zigzagEncode32(asInt32()));
            break;
        case DataType::kUInt32:
            appendVarint64(dst, asUInt32());
            break;
        case DataType::kInt64:
            appendVarint64(dst, zigzagEncode64(asInt64()));
            break;
        case DataType::kUInt64:
            appendVarint64(dst, asUInt64());
            break;
        case DataType::kFloat:
            appendFixed(dst, asFloat());
            break;
        case DataType::kDouble:
            appendFixed(dst, asDouble());
            break;
        case DataType::kLongDouble:
            appendFixed(dst, asLongDouble());
            break;
        case DataType::kTime: {
            const auto t = asTime();
            appendVarint64(dst, zigzagEncode64(t.seconds));
            appendVarint64(dst, t.nanoseconds);
            break;
        }
        case DataType::kVersion: {
            const auto v = asVersion();
            appendVarint64(dst, v.major);
            appendVarint64(dst, v.minor);
            break;
        }
        case DataType::kString:
        case DataType::kU16String:
        case DataType::kU32String:
        case DataType::kBinary:
            dst->append(asBytes());
            break;
        default:
            break;
    }
}

void Variant::encode(std::string* dst) const {
    dst->push_back(static_cast<char>(static_cast<uint8_t>(type_)));
    if (isVariableSizeType(type_)) {
        const auto& bytes = asBytes();
        appendVarint64(dst, bytes.size());
        dst->append(bytes);
    } else {
        encodePayload(dst);
    }
}

// Shared decoder for None and all FixedSize fundamental types (advances *input).
Result<Variant> decodeFixedVariantFromStream(DataType type, std::string_view* input) {
    switch (type) {
        case DataType::kNone:
            return Variant::none();
        case DataType::kBool: {
            auto r = readFixed<uint8_t>(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            if (r.value() != 0U && r.value() != 1U) {
                return makeError(StatusCode::kDataCorruption, "invalid Bool byte value");
            }
            return Variant::fromBool(r.value() == 1U);
        }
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
        case DataType::kFloat: {
            auto r = readFixed<float>(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            return Variant::fromFloat(r.value());
        }
        case DataType::kDouble: {
            auto r = readFixed<double>(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            return Variant::fromDouble(r.value());
        }
        case DataType::kLongDouble: {
            auto r = readFixed<long double>(input);
            if (r.hasError()) {
                return makeError(std::move(r.error()));
            }
            return Variant::fromLongDouble(r.value());
        }
        case DataType::kTime: {
            auto sec = decodeVarint64(input);
            if (sec.hasError()) {
                return makeError(std::move(sec.error()));
            }
            auto ns = decodeVarint64(input);
            if (ns.hasError()) {
                return makeError(std::move(ns.error()));
            }
            return Variant::fromTime(
                Time{zigzagDecode64(sec.value()), static_cast<uint32_t>(ns.value())});
        }
        case DataType::kVersion: {
            auto maj = decodeVarint64(input);
            if (maj.hasError()) {
                return makeError(std::move(maj.error()));
            }
            auto min = decodeVarint64(input);
            if (min.hasError()) {
                return makeError(std::move(min.error()));
            }
            return Variant::fromVersion(Version{maj.value(), min.value()});
        }
        default:
            return makeError(StatusCode::kInvalidFormat, "unsupported Variant data type");
    }
}

Result<Variant> Variant::decodePayload(DataType type, std::string_view payload) {
    if (isVariableSizeType(type)) {
        switch (type) {
            case DataType::kString:
                return Variant::fromString(std::string(payload));
            case DataType::kU16String:
                return Variant::fromU16Bytes(std::string(payload));
            case DataType::kU32String:
                return Variant::fromU32Bytes(std::string(payload));
            case DataType::kBinary:
                return Variant::fromBinary(std::string(payload));
            default:
                break;
        }
    }
    std::string_view view = payload;
    auto res = decodeFixedVariantFromStream(type, &view);
    if (res.hasError()) {
        return res;
    }
    if (!view.empty()) {
        return makeError(StatusCode::kDataCorruption, "trailing bytes in Variant payload");
    }
    return res;
}

Result<Variant> Variant::decode(std::string_view* input) {
    auto type_byte = readFixed<uint8_t>(input);
    if (type_byte.hasError()) {
        return makeError(std::move(type_byte.error()));
    }
    if (!isValidDataType(type_byte.value())) {
        return makeError(StatusCode::kDataCorruption, "invalid DataType code in Variant");
    }
    const auto type = static_cast<DataType>(type_byte.value());
    if (isVariableSizeType(type)) {
        auto len = decodeVarint64(input);
        if (len.hasError()) {
            return makeError(std::move(len.error()));
        }
        if (input->size() < len.value()) {
            return makeError(StatusCode::kDataCorruption, "truncated variable-length Variant");
        }
        const std::string_view payload = input->substr(0, len.value());
        input->remove_prefix(len.value());
        return decodePayload(type, payload);
    }
    return decodeFixedVariantFromStream(type, input);
}

uint64_t Variant::updateCrc(uint64_t crc) const {
    switch (type_) {
        case DataType::kNone:
            return crc;
        case DataType::kBool: {
            const uint8_t b = asBool() ? 1U : 0U;
            return crc64Update(crc, &b, sizeof(b));
        }
        case DataType::kInt8: {
            const auto v = asInt8();
            return crc64Update(crc, &v, sizeof(v));
        }
        case DataType::kUInt8: {
            const auto v = asUInt8();
            return crc64Update(crc, &v, sizeof(v));
        }
        case DataType::kInt16: {
            const auto v = asInt16();
            return crc64Update(crc, &v, sizeof(v));
        }
        case DataType::kUInt16: {
            const auto v = asUInt16();
            return crc64Update(crc, &v, sizeof(v));
        }
        case DataType::kInt32: {
            const auto v = asInt32();
            return crc64Update(crc, &v, sizeof(v));
        }
        case DataType::kUInt32: {
            const auto v = asUInt32();
            return crc64Update(crc, &v, sizeof(v));
        }
        case DataType::kInt64: {
            const auto v = asInt64();
            return crc64Update(crc, &v, sizeof(v));
        }
        case DataType::kUInt64: {
            const auto v = asUInt64();
            return crc64Update(crc, &v, sizeof(v));
        }
        case DataType::kFloat: {
            const auto v = asFloat();
            return crc64Update(crc, &v, sizeof(v));
        }
        case DataType::kDouble: {
            const auto v = asDouble();
            return crc64Update(crc, &v, sizeof(v));
        }
        case DataType::kLongDouble: {
            const auto v = asLongDouble();
            return crc64Update(crc, &v, sizeof(v));
        }
        case DataType::kTime: {
            const auto t = asTime();
            crc = crc64Update(crc, &t.seconds, sizeof(t.seconds));
            return crc64Update(crc, &t.nanoseconds, sizeof(t.nanoseconds));
        }
        case DataType::kVersion: {
            const auto v = asVersion();
            crc = crc64Update(crc, &v.major, sizeof(v.major));
            return crc64Update(crc, &v.minor, sizeof(v.minor));
        }
        case DataType::kString:
        case DataType::kU16String:
        case DataType::kU32String:
        case DataType::kBinary: {
            const auto& s = asBytes();
            return crc64Update(crc, s.data(), s.size());
        }
        default:
            return crc;
    }
}

int Variant::compareSameType(const Variant& lhs, const Variant& rhs) {
    switch (lhs.type_) {
        case DataType::kNone:
            return 0;
        case DataType::kBool:
            return compareScalar(lhs.asBool() ? 1 : 0, rhs.asBool() ? 1 : 0);
        case DataType::kInt8:
            return compareScalar(lhs.asInt8(), rhs.asInt8());
        case DataType::kUInt8:
            return compareScalar(lhs.asUInt8(), rhs.asUInt8());
        case DataType::kInt16:
            return compareScalar(lhs.asInt16(), rhs.asInt16());
        case DataType::kUInt16:
            return compareScalar(lhs.asUInt16(), rhs.asUInt16());
        case DataType::kInt32:
            return compareScalar(lhs.asInt32(), rhs.asInt32());
        case DataType::kUInt32:
            return compareScalar(lhs.asUInt32(), rhs.asUInt32());
        case DataType::kInt64:
            return compareScalar(lhs.asInt64(), rhs.asInt64());
        case DataType::kUInt64:
            return compareScalar(lhs.asUInt64(), rhs.asUInt64());
        case DataType::kFloat:
            return compareFloat(lhs.asFloat(), rhs.asFloat());
        case DataType::kDouble:
            return compareFloat(lhs.asDouble(), rhs.asDouble());
        case DataType::kLongDouble:
            return compareFloat(lhs.asLongDouble(), rhs.asLongDouble());
        case DataType::kTime: {
            const auto& a = lhs.asTime();
            const auto& b = rhs.asTime();
            if (a.seconds != b.seconds) {
                return a.seconds < b.seconds ? -1 : 1;
            }
            return compareScalar(a.nanoseconds, b.nanoseconds);
        }
        case DataType::kVersion: {
            const auto& a = lhs.asVersion();
            const auto& b = rhs.asVersion();
            if (a.major != b.major) {
                return a.major < b.major ? -1 : 1;
            }
            return compareScalar(a.minor, b.minor);
        }
        case DataType::kString:
        case DataType::kBinary:
            return compareBytes(lhs.asBytes(), rhs.asBytes());
        case DataType::kU16String: {
            const auto& a = lhs.asBytes();
            const auto& b = rhs.asBytes();
            const size_t min_chars = std::min(a.size(), b.size()) / sizeof(char16_t);
            for (size_t i = 0; i < min_chars; ++i) {
                char16_t ca = 0;
                char16_t cb = 0;
                std::memcpy(&ca, a.data() + i * sizeof(char16_t), sizeof(char16_t));
                std::memcpy(&cb, b.data() + i * sizeof(char16_t), sizeof(char16_t));
                if (ca != cb) {
                    return ca < cb ? -1 : 1;
                }
            }
            return compareScalar(a.size(), b.size());
        }
        case DataType::kU32String: {
            const auto& a = lhs.asBytes();
            const auto& b = rhs.asBytes();
            const size_t min_chars = std::min(a.size(), b.size()) / sizeof(char32_t);
            for (size_t i = 0; i < min_chars; ++i) {
                char32_t ca = 0;
                char32_t cb = 0;
                std::memcpy(&ca, a.data() + i * sizeof(char32_t), sizeof(char32_t));
                std::memcpy(&cb, b.data() + i * sizeof(char32_t), sizeof(char32_t));
                if (ca != cb) {
                    return ca < cb ? -1 : 1;
                }
            }
            return compareScalar(a.size(), b.size());
        }
        default:
            return 0;
    }
}

int Variant::compare(const Variant& lhs, const Variant& rhs) {
    if (lhs.type_ != rhs.type_) {
        return static_cast<uint8_t>(lhs.type_) < static_cast<uint8_t>(rhs.type_) ? -1 : 1;
    }
    return compareSameType(lhs, rhs);
}

void encodeArray(std::string* dst, const Array& arr) {
    appendVarint64(dst, arr.size());
    for (const auto& elem : arr) {
        elem.encode(dst);
    }
}

Result<Array> decodeArray(std::string_view* input) {
    auto count = decodeVarint64(input);
    if (count.hasError()) {
        return makeError(std::move(count.error()));
    }
    Array out;
    out.reserve(static_cast<size_t>(std::min<uint64_t>(count.value(), 4096U)));
    for (uint64_t i = 0; i < count.value(); ++i) {
        auto v = Variant::decode(input);
        if (v.hasError()) {
            return makeError(std::move(v.error()));
        }
        out.push_back(std::move(v.value()));
    }
    return out;
}

void encodeMap(std::string* dst, const Map& m) {
    appendVarint64(dst, m.size());
    for (const auto& [k, v] : m) {
        k.encode(dst);
        v.encode(dst);
    }
}

Result<Map> decodeMap(std::string_view* input) {
    auto count = decodeVarint64(input);
    if (count.hasError()) {
        return makeError(std::move(count.error()));
    }
    Map out;
    for (uint64_t i = 0; i < count.value(); ++i) {
        auto k = Variant::decode(input);
        if (k.hasError()) {
            return makeError(std::move(k.error()));
        }
        auto v = Variant::decode(input);
        if (v.hasError()) {
            return makeError(std::move(v.error()));
        }
        out.emplace(std::move(k.value()), std::move(v.value()));
    }
    return out;
}

int compareArray(const Array& lhs, const Array& rhs) {
    const size_t min_len = std::min(lhs.size(), rhs.size());
    for (size_t i = 0; i < min_len; ++i) {
        const int c = Variant::compare(lhs[i], rhs[i]);
        if (c != 0) {
            return c;
        }
    }
    return compareScalar(lhs.size(), rhs.size());
}

int compareMap(const Map& lhs, const Map& rhs) {
    auto lhs_it = lhs.cbegin();
    auto rhs_it = rhs.cbegin();
    while (lhs_it != lhs.cend() && rhs_it != rhs.cend()) {
        const int kc = Variant::compare(lhs_it->first, rhs_it->first);
        if (kc != 0) {
            return kc;
        }
        const int vc = Variant::compare(lhs_it->second, rhs_it->second);
        if (vc != 0) {
            return vc;
        }
        ++lhs_it;
        ++rhs_it;
    }
    if (lhs_it != lhs.cend()) {
        return 1;
    }
    if (rhs_it != rhs.cend()) {
        return -1;
    }
    return 0;
}

Value Value::fromVariant(Variant v) {
    Value out;
    out.type_ = v.type();
    out.data_ = std::move(v);
    return out;
}

Value Value::fromArray(Array a) {
    Value out;
    out.type_ = DataType::kArray;
    out.data_ = std::move(a);
    return out;
}

Value Value::fromMap(Map m) {
    Value out;
    out.type_ = DataType::kMap;
    out.data_ = std::move(m);
    return out;
}

size_t Value::userVisibleSize() const {
    if (type_ == DataType::kArray) {
        size_t total = 0;
        for (const auto& elem : asArray()) {
            total += elem.userVisibleSize();
        }
        return total;
    }
    if (type_ == DataType::kMap) {
        size_t total = 0;
        for (const auto& [k, v] : asMap()) {
            total += k.userVisibleSize() + v.userVisibleSize();
        }
        return total;
    }
    return asVariant().userVisibleSize();
}

void Value::encodePayload(std::string* dst) const {
    if (type_ == DataType::kArray) {
        encodeArray(dst, asArray());
    } else if (type_ == DataType::kMap) {
        encodeMap(dst, asMap());
    } else {
        asVariant().encodePayload(dst);
    }
}

Result<Value> Value::decodePayload(DataType type, std::string_view payload) {
    if (type == DataType::kArray) {
        std::string_view view = payload;
        auto r = decodeArray(&view);
        if (r.hasError()) {
            return makeError(std::move(r.error()));
        }
        if (!view.empty()) {
            return makeError(StatusCode::kDataCorruption, "trailing bytes in Array payload");
        }
        return Value::fromArray(std::move(r.value()));
    }
    if (type == DataType::kMap) {
        std::string_view view = payload;
        auto r = decodeMap(&view);
        if (r.hasError()) {
            return makeError(std::move(r.error()));
        }
        if (!view.empty()) {
            return makeError(StatusCode::kDataCorruption, "trailing bytes in Map payload");
        }
        return Value::fromMap(std::move(r.value()));
    }
    auto r = Variant::decodePayload(type, payload);
    if (r.hasError()) {
        return makeError(std::move(r.error()));
    }
    return Value::fromVariant(std::move(r.value()));
}

void Value::encodeTagged(std::string* dst) const {
    dst->push_back(static_cast<char>(static_cast<uint8_t>(type_)));
    if (isVariableSizeType(type_)) {
        const auto& bytes = asVariant().asBytes();
        appendVarint64(dst, bytes.size());
        dst->append(bytes);
    } else if (type_ == DataType::kArray) {
        encodeArray(dst, asArray());
    } else if (type_ == DataType::kMap) {
        encodeMap(dst, asMap());
    } else {
        asVariant().encodePayload(dst);
    }
}

Result<Value> Value::decodeTagged(std::string_view* input) {
    if (input->empty()) {
        return makeError(StatusCode::kDataCorruption, "unexpected EOF decoding tagged Value");
    }
    const auto raw_type = static_cast<uint8_t>((*input)[0]);
    if (!isValidDataType(raw_type)) {
        return makeError(StatusCode::kDataCorruption, "invalid DataType in tagged Value");
    }
    const auto type = static_cast<DataType>(raw_type);
    if (type == DataType::kArray) {
        input->remove_prefix(1);
        auto r = decodeArray(input);
        if (r.hasError()) {
            return makeError(std::move(r.error()));
        }
        return Value::fromArray(std::move(r.value()));
    }
    if (type == DataType::kMap) {
        input->remove_prefix(1);
        auto r = decodeMap(input);
        if (r.hasError()) {
            return makeError(std::move(r.error()));
        }
        return Value::fromMap(std::move(r.value()));
    }
    auto r = Variant::decode(input);
    if (r.hasError()) {
        return makeError(std::move(r.error()));
    }
    return Value::fromVariant(std::move(r.value()));
}

uint64_t Value::updateCrc(uint64_t crc) const {
    if (type_ == DataType::kArray) {
        for (const auto& elem : asArray()) {
            crc = elem.updateCrc(crc);
        }
        return crc;
    }
    if (type_ == DataType::kMap) {
        for (const auto& [k, v] : asMap()) {
            crc = k.updateCrc(crc);
            crc = v.updateCrc(crc);
        }
        return crc;
    }
    return asVariant().updateCrc(crc);
}

int Value::compare(const Value& lhs, const Value& rhs) {
    if (lhs.type_ != rhs.type_) {
        return static_cast<uint8_t>(lhs.type_) < static_cast<uint8_t>(rhs.type_) ? -1 : 1;
    }
    if (lhs.type_ == DataType::kArray) {
        return compareArray(lhs.asArray(), rhs.asArray());
    }
    if (lhs.type_ == DataType::kMap) {
        return compareMap(lhs.asMap(), rhs.asMap());
    }
    return Variant::compareSameType(lhs.asVariant(), rhs.asVariant());
}

} // namespace pl::sstv2
