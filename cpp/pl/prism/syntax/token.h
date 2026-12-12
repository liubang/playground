// Copyright (c) 2026 The Authors. All rights reserved.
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

// Authors: liubang (it.liubang@gmail.com)
// Created: 2026/09/13 13:24

#pragma once

#include <cstdint>
#include <string>
#include <string_view>

namespace pl::prism::syntax {

struct LexError {
    uint32_t offset;
    uint32_t line;
    uint32_t column;
    std::string message;
};

enum class TokenType : uint16_t {
    kEof = 0,
    kIllegal,

    // Identifiers and literals.
    kIdentifier,
    kQuotedIdentifier,
    kString,
    kUnicodeString,
    kBinaryString,
    kNumber,

    // Punctuation and operators.
    kLParen,
    kRParen,
    kLBracket,
    kRBracket,
    kLBrace,
    kRBrace,
    kComma,
    kSemicolon,
    kDot,
    kColon,
    kDoubleColon,
    kPlus,
    kMinus,
    kStar,
    kSlash,
    kPercent,
    kEq,
    kNeq,
    kLt,
    kGt,
    kLte,
    kGte,
    kConcat,
    kPipe,
    kAmpersand,
    kArrow,
    kFatArrow,
    kQuestion,
    kCaret,
    kDollar,

    // Keyword tokens of Trino 476. Contextual keywords retain their token
    // type for parser convenience, but are also accepted as names through
    // is_non_reserved_keyword()/is_name_token(). ALL is deliberately
    // non-reserved in Trino (SELECT ALL, SOME, ANY FROM t is legal).
    kKwAlter,
    kKwAnalyze,
    kKwAnd,
    kKwArray,
    kKwAs,
    kKwAt,
    kKwBetween,
    kKwBy,
    kKwCase,
    kKwCast,
    kKwConstraint,
    kKwCreate,
    kKwCross,
    kKwCube,
    kKwCurrent,
    kKwCurrentCatalog,
    kKwCurrentDate,
    kKwCurrentPath,
    kKwCurrentRole,
    kKwCurrentSchema,
    kKwCurrentTime,
    kKwCurrentTimestamp,
    kKwCurrentUser,
    kKwDeallocate,
    kKwDelete,
    kKwDescribe,
    kKwDistinct,
    kKwDrop,
    kKwElse,
    kKwEnd,
    kKwEscape,
    kKwExcept,
    kKwExecute,
    kKwExists,
    kKwExplain,
    kKwExtract,
    kKwFalse,
    kKwFor,
    kKwFrom,
    kKwFull,
    kKwGroup,
    kKwGrouping,
    kKwHaving,
    kKwIn,
    kKwInner,
    kKwInsert,
    kKwIntersect,
    kKwInterval,
    kKwInto,
    kKwIs,
    kKwJoin,
    kKwJsonArray,
    kKwJsonExists,
    kKwJsonObject,
    kKwJsonQuery,
    kKwJsonTable,
    kKwJsonValue,
    kKwLeft,
    kKwLike,
    kKwLimit,
    kKwListagg,
    kKwLocaltime,
    kKwLocaltimestamp,
    kKwNatural,
    kKwNormalize,
    kKwNot,
    kKwNull,
    kKwOn,
    kKwOr,
    kKwOrder,
    kKwOuter,
    kKwPrepare,
    kKwRecursive,
    kKwRight,
    kKwRollup,
    kKwSelect,
    kKwTable,
    kKwThen,
    kKwTo,
    kKwTrue,
    kKwUescape,
    kKwUnion,
    kKwUnnest,
    kKwUsing,
    kKwValues,
    kKwWhen,
    kKwWhere,
    kKwWith,
};

[[nodiscard]] constexpr bool is_non_reserved_keyword(TokenType type) {
    switch (type) {
        case TokenType::kKwAnalyze:
        case TokenType::kKwArray:
        case TokenType::kKwAt:
        case TokenType::kKwCurrent:
        case TokenType::kKwExecute:
        case TokenType::kKwExplain:
        case TokenType::kKwInterval:
        case TokenType::kKwLimit:
        case TokenType::kKwTo:
            return true;
        default:
            return false;
    }
}

[[nodiscard]] constexpr bool is_name_token(TokenType type) {
    return type == TokenType::kIdentifier || type == TokenType::kQuotedIdentifier ||
           is_non_reserved_keyword(type);
}

// A zero-copy token: it only references [offset, offset + length) of the
// source text. The source must outlive any token produced from it.
struct Token {
    TokenType type = TokenType::kIllegal;
    uint32_t offset = 0;
    uint32_t length = 0;
    uint32_t line = 1;   // 1-based
    uint32_t column = 1; // 1-based

    [[nodiscard]] std::string_view text(std::string_view source) const {
        return source.substr(offset, length);
    }
};

} // namespace pl::prism::syntax
