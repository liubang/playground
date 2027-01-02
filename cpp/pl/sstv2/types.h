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

#include <compare>
#include <cstddef>
#include <cstdint>
#include <map>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

// Section 2.3 Table 1: All 23 data types supported by SSTableV2.
enum class DataType : uint8_t {
    kNone = 0,
    kBool = 1,
    kInt8 = 2,
    kUInt8 = 3,
    kInt16 = 4,
    kUInt16 = 5,
    kInt32 = 6,
    kUInt32 = 7,
    kInt64 = 8,
    kUInt64 = 9,
    kFloat = 10,
    kDouble = 11,
    kLongDouble = 12,
    kTime = 13,
    kVersion = 14,
    kString = 15,
    kU16String = 16,
    kU32String = 17,
    kBinary = 18,
    kArray = 19,
    kMap = 20,
    kDataBlock = 21,
    kIndexBlock = 22,
};

constexpr bool isValidDataType(uint8_t raw) {
    return raw <= static_cast<uint8_t>(DataType::kIndexBlock);
}

constexpr bool isIntegralType(DataType t) {
    return t >= DataType::kBool && t <= DataType::kUInt64;
}

constexpr bool isSignedIntegralType(DataType t) {
    return t == DataType::kInt8 || t == DataType::kInt16 || t == DataType::kInt32 ||
           t == DataType::kInt64;
}

constexpr bool isUnsignedIntegralType(DataType t) {
    return t == DataType::kUInt8 || t == DataType::kUInt16 || t == DataType::kUInt32 ||
           t == DataType::kUInt64;
}

constexpr bool isFloatingType(DataType t) {
    return t == DataType::kFloat || t == DataType::kDouble || t == DataType::kLongDouble;
}

constexpr bool isArithmeticType(DataType t) {
    return isIntegralType(t) || isFloatingType(t);
}

constexpr bool isFixedSizeType(DataType t) {
    return isArithmeticType(t) || t == DataType::kTime || t == DataType::kVersion;
}

constexpr bool isStringType(DataType t) {
    return t == DataType::kString || t == DataType::kU16String || t == DataType::kU32String;
}

constexpr bool isVariableSizeType(DataType t) {
    return isStringType(t) || t == DataType::kBinary;
}

constexpr bool isFundamentalType(DataType t) {
    return isFixedSizeType(t) || isVariableSizeType(t);
}

constexpr bool isCompoundType(DataType t) {
    return t == DataType::kArray || t == DataType::kMap;
}

constexpr bool isPublicType(DataType t) {
    return t == DataType::kNone || isFundamentalType(t) || isCompoundType(t);
}

constexpr bool isPrivateType(DataType t) {
    return t == DataType::kDataBlock || t == DataType::kIndexBlock;
}

size_t fixedTypeByteSize(DataType t);
std::string_view dataTypeName(DataType t);

// Section 2.3.2: Nanosecond precision timestamp.
struct Time {
    int64_t seconds{0};
    uint32_t nanoseconds{0};

    auto operator<=>(const Time&) const = default;
};

// Section 2.3.2: 128-bit major/minor version.
struct Version {
    uint64_t major{0};
    uint64_t minor{0};

    auto operator<=>(const Version&) const = default;
};

// Section 2.3.2: Variant holds None or any fundamental type.
// String, U16String, U32String, and Binary store raw byte payload (no trailing null).
class Variant {
public:
    Variant() = default;

    static Variant none() { return Variant{}; }
    static Variant fromBool(bool v);
    static Variant fromInt8(int8_t v);
    static Variant fromUInt8(uint8_t v);
    static Variant fromInt16(int16_t v);
    static Variant fromUInt16(uint16_t v);
    static Variant fromInt32(int32_t v);
    static Variant fromUInt32(uint32_t v);
    static Variant fromInt64(int64_t v);
    static Variant fromUInt64(uint64_t v);
    static Variant fromFloat(float v);
    static Variant fromDouble(double v);
    static Variant fromLongDouble(long double v);
    static Variant fromTime(Time v);
    static Variant fromVersion(Version v);
    static Variant fromString(std::string v);
    static Variant fromU16String(std::u16string_view v);
    static Variant fromU16Bytes(std::string raw_bytes);
    static Variant fromU32String(std::u32string_view v);
    static Variant fromU32Bytes(std::string raw_bytes);
    static Variant fromBinary(std::string v);

    [[nodiscard]] DataType type() const { return type_; }
    [[nodiscard]] bool isNone() const { return type_ == DataType::kNone; }

    [[nodiscard]] bool asBool() const { return std::get<bool>(storage_); }
    [[nodiscard]] int8_t asInt8() const { return std::get<int8_t>(storage_); }
    [[nodiscard]] uint8_t asUInt8() const { return std::get<uint8_t>(storage_); }
    [[nodiscard]] int16_t asInt16() const { return std::get<int16_t>(storage_); }
    [[nodiscard]] uint16_t asUInt16() const { return std::get<uint16_t>(storage_); }
    [[nodiscard]] int32_t asInt32() const { return std::get<int32_t>(storage_); }
    [[nodiscard]] uint32_t asUInt32() const { return std::get<uint32_t>(storage_); }
    [[nodiscard]] int64_t asInt64() const { return std::get<int64_t>(storage_); }
    [[nodiscard]] uint64_t asUInt64() const { return std::get<uint64_t>(storage_); }
    [[nodiscard]] float asFloat() const { return std::get<float>(storage_); }
    [[nodiscard]] double asDouble() const { return std::get<double>(storage_); }
    [[nodiscard]] long double asLongDouble() const { return std::get<long double>(storage_); }
    [[nodiscard]] Time asTime() const { return std::get<Time>(storage_); }
    [[nodiscard]] Version asVersion() const { return std::get<Version>(storage_); }
    [[nodiscard]] const std::string& asBytes() const { return std::get<std::string>(storage_); }

    // User-visible logical byte size (for embedded threshold and RowSize stats).
    [[nodiscard]] size_t userVisibleSize() const;

    // Encode/decode with 1-byte DataType prefix (Section 2.3.2 Figures 11-13).
    void encode(std::string* dst) const;
    static Result<Variant> decode(std::string_view* input);

    // Encode/decode payload ONLY without leading type byte (for Value file / embedded data).
    void encodePayload(std::string* dst) const;
    static Result<Variant> decodePayload(DataType type, std::string_view payload);

    // Update running CRC-64 (Section 2.5).
    uint64_t updateCrc(uint64_t crc) const;

    // Section 2.3.5: compare two Variants (first by DataType, then by value).
    static int compare(const Variant& lhs, const Variant& rhs);
    // Compare values of identical DataType.
    static int compareSameType(const Variant& lhs, const Variant& rhs);

    bool operator==(const Variant& rhs) const { return compare(*this, rhs) == 0; }
    bool operator!=(const Variant& rhs) const { return compare(*this, rhs) != 0; }
    bool operator<(const Variant& rhs) const { return compare(*this, rhs) < 0; }
    bool operator<=(const Variant& rhs) const { return compare(*this, rhs) <= 0; }
    bool operator>(const Variant& rhs) const { return compare(*this, rhs) > 0; }
    bool operator>=(const Variant& rhs) const { return compare(*this, rhs) >= 0; }

private:
    using Storage = std::variant<std::monostate,
                                 bool,
                                 int8_t,
                                 uint8_t,
                                 int16_t,
                                 uint16_t,
                                 int32_t,
                                 uint32_t,
                                 int64_t,
                                 uint64_t,
                                 float,
                                 double,
                                 long double,
                                 Time,
                                 Version,
                                 std::string>;

    DataType type_{DataType::kNone};
    Storage storage_{std::monostate{}};
};

// Section 2.3.3: Compound types (non-nested, dynamic Variant members).
using Array = std::vector<Variant>;
struct VariantLess {
    bool operator()(const Variant& a, const Variant& b) const { return Variant::compare(a, b) < 0; }
};
using Map = std::map<Variant, Variant, VariantLess>;

// Encode/decode Array and Map payloads (Figures 14 & 15).
void encodeArray(std::string* dst, const Array& arr);
Result<Array> decodeArray(std::string_view* input);

void encodeMap(std::string* dst, const Map& m);
Result<Map> decodeMap(std::string_view* input);

int compareArray(const Array& lhs, const Array& rhs);
int compareMap(const Map& lhs, const Map& rhs);

// Value represents any cell value in a user table (None, Fundamental via Variant, Array, or Map).
class Value {
public:
    Value() = default;
    static Value none() { return Value{}; }
    static Value fromVariant(Variant v);
    static Value fromArray(Array a);
    static Value fromMap(Map m);

    // Convenience factories forwarding to Variant.
    static Value fromBool(bool v) { return fromVariant(Variant::fromBool(v)); }
    static Value fromInt8(int8_t v) { return fromVariant(Variant::fromInt8(v)); }
    static Value fromUInt8(uint8_t v) { return fromVariant(Variant::fromUInt8(v)); }
    static Value fromInt16(int16_t v) { return fromVariant(Variant::fromInt16(v)); }
    static Value fromUInt16(uint16_t v) { return fromVariant(Variant::fromUInt16(v)); }
    static Value fromInt32(int32_t v) { return fromVariant(Variant::fromInt32(v)); }
    static Value fromUInt32(uint32_t v) { return fromVariant(Variant::fromUInt32(v)); }
    static Value fromInt64(int64_t v) { return fromVariant(Variant::fromInt64(v)); }
    static Value fromUInt64(uint64_t v) { return fromVariant(Variant::fromUInt64(v)); }
    static Value fromFloat(float v) { return fromVariant(Variant::fromFloat(v)); }
    static Value fromDouble(double v) { return fromVariant(Variant::fromDouble(v)); }
    static Value fromLongDouble(long double v) { return fromVariant(Variant::fromLongDouble(v)); }
    static Value fromTime(Time v) { return fromVariant(Variant::fromTime(v)); }
    static Value fromVersion(Version v) { return fromVariant(Variant::fromVersion(v)); }
    static Value fromString(std::string v) {
        return fromVariant(Variant::fromString(std::move(v)));
    }
    static Value fromU16String(std::u16string_view v) {
        return fromVariant(Variant::fromU16String(v));
    }
    static Value fromU32String(std::u32string_view v) {
        return fromVariant(Variant::fromU32String(v));
    }
    static Value fromBinary(std::string v) {
        return fromVariant(Variant::fromBinary(std::move(v)));
    }

    [[nodiscard]] DataType type() const { return type_; }
    [[nodiscard]] bool isNone() const { return type_ == DataType::kNone; }
    [[nodiscard]] bool isVariant() const { return !isCompoundType(type_); }
    [[nodiscard]] bool isArray() const { return type_ == DataType::kArray; }
    [[nodiscard]] bool isMap() const { return type_ == DataType::kMap; }

    [[nodiscard]] const Variant& asVariant() const { return std::get<Variant>(data_); }
    [[nodiscard]] const Array& asArray() const { return std::get<Array>(data_); }
    [[nodiscard]] const Map& asMap() const { return std::get<Map>(data_); }

    [[nodiscard]] size_t userVisibleSize() const;

    // Encode/decode payload without leading type byte (used for DataTable / Embedded / ValueFile).
    void encodePayload(std::string* dst) const;
    static Result<Value> decodePayload(DataType type, std::string_view payload);

    // Encode/decode self-describing (1-byte type + payload).
    void encodeTagged(std::string* dst) const;
    static Result<Value> decodeTagged(std::string_view* input);

    uint64_t updateCrc(uint64_t crc) const;

    static int compare(const Value& lhs, const Value& rhs);
    bool operator==(const Value& rhs) const { return compare(*this, rhs) == 0; }
    bool operator!=(const Value& rhs) const { return compare(*this, rhs) != 0; }
    bool operator<(const Value& rhs) const { return compare(*this, rhs) < 0; }

private:
    DataType type_{DataType::kNone};
    std::variant<Variant, Array, Map> data_{Variant::none()};
};

} // namespace pl::sstv2
