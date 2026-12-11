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
// Created: 2026/12/11

#include "cpp/pl/prism/syntax/keywords.h"

#include <algorithm>
#include <array>

namespace pl::prism::syntax {
namespace {

constexpr char ascii_upper(char c) {
    return (c >= 'a' && c <= 'z') ? static_cast<char>(c - 'a' + 'A') : c;
}

struct KeywordEntry {
    std::string_view text;
    TokenType type;
};

// Reserved keywords of the Trino 476 grammar, sorted by text. Non-reserved
// keywords are intentionally absent: they lex as kIdentifier and are
// disambiguated contextually by the parser.
// The longest entry, CURRENT_TIMESTAMP, is 17 characters.
constexpr std::array kKeywords = std::to_array<KeywordEntry>({
    {"ALTER", TokenType::kKwAlter},
    {"ANALYZE", TokenType::kKwAnalyze},
    {"AND", TokenType::kKwAnd},
    {"ARRAY", TokenType::kKwArray},
    {"AS", TokenType::kKwAs},
    {"AT", TokenType::kKwAt},
    {"BETWEEN", TokenType::kKwBetween},
    {"BY", TokenType::kKwBy},
    {"CASE", TokenType::kKwCase},
    {"CAST", TokenType::kKwCast},
    {"CONSTRAINT", TokenType::kKwConstraint},
    {"CREATE", TokenType::kKwCreate},
    {"CROSS", TokenType::kKwCross},
    {"CUBE", TokenType::kKwCube},
    {"CURRENT", TokenType::kKwCurrent},
    {"CURRENT_CATALOG", TokenType::kKwCurrentCatalog},
    {"CURRENT_DATE", TokenType::kKwCurrentDate},
    {"CURRENT_PATH", TokenType::kKwCurrentPath},
    {"CURRENT_ROLE", TokenType::kKwCurrentRole},
    {"CURRENT_SCHEMA", TokenType::kKwCurrentSchema},
    {"CURRENT_TIME", TokenType::kKwCurrentTime},
    {"CURRENT_TIMESTAMP", TokenType::kKwCurrentTimestamp},
    {"CURRENT_USER", TokenType::kKwCurrentUser},
    {"DEALLOCATE", TokenType::kKwDeallocate},
    {"DELETE", TokenType::kKwDelete},
    {"DESCRIBE", TokenType::kKwDescribe},
    {"DISTINCT", TokenType::kKwDistinct},
    {"DROP", TokenType::kKwDrop},
    {"ELSE", TokenType::kKwElse},
    {"END", TokenType::kKwEnd},
    {"ESCAPE", TokenType::kKwEscape},
    {"EXCEPT", TokenType::kKwExcept},
    {"EXECUTE", TokenType::kKwExecute},
    {"EXISTS", TokenType::kKwExists},
    {"EXPLAIN", TokenType::kKwExplain},
    {"EXTRACT", TokenType::kKwExtract},
    {"FALSE", TokenType::kKwFalse},
    {"FOR", TokenType::kKwFor},
    {"FROM", TokenType::kKwFrom},
    {"FULL", TokenType::kKwFull},
    {"GROUP", TokenType::kKwGroup},
    {"GROUPING", TokenType::kKwGrouping},
    {"HAVING", TokenType::kKwHaving},
    {"IN", TokenType::kKwIn},
    {"INNER", TokenType::kKwInner},
    {"INSERT", TokenType::kKwInsert},
    {"INTERSECT", TokenType::kKwIntersect},
    {"INTERVAL", TokenType::kKwInterval},
    {"INTO", TokenType::kKwInto},
    {"IS", TokenType::kKwIs},
    {"JOIN", TokenType::kKwJoin},
    {"JSON_ARRAY", TokenType::kKwJsonArray},
    {"JSON_EXISTS", TokenType::kKwJsonExists},
    {"JSON_OBJECT", TokenType::kKwJsonObject},
    {"JSON_QUERY", TokenType::kKwJsonQuery},
    {"JSON_TABLE", TokenType::kKwJsonTable},
    {"JSON_VALUE", TokenType::kKwJsonValue},
    {"LEFT", TokenType::kKwLeft},
    {"LIKE", TokenType::kKwLike},
    {"LIMIT", TokenType::kKwLimit},
    {"LISTAGG", TokenType::kKwListagg},
    {"LOCALTIME", TokenType::kKwLocaltime},
    {"LOCALTIMESTAMP", TokenType::kKwLocaltimestamp},
    {"NATURAL", TokenType::kKwNatural},
    {"NORMALIZE", TokenType::kKwNormalize},
    {"NOT", TokenType::kKwNot},
    {"NULL", TokenType::kKwNull},
    {"ON", TokenType::kKwOn},
    {"OR", TokenType::kKwOr},
    {"ORDER", TokenType::kKwOrder},
    {"OUTER", TokenType::kKwOuter},
    {"PREPARE", TokenType::kKwPrepare},
    {"RECURSIVE", TokenType::kKwRecursive},
    {"RIGHT", TokenType::kKwRight},
    {"ROLLUP", TokenType::kKwRollup},
    {"SELECT", TokenType::kKwSelect},
    {"TABLE", TokenType::kKwTable},
    {"THEN", TokenType::kKwThen},
    {"TO", TokenType::kKwTo},
    {"TRUE", TokenType::kKwTrue},
    {"UESCAPE", TokenType::kKwUescape},
    {"UNION", TokenType::kKwUnion},
    {"UNNEST", TokenType::kKwUnnest},
    {"USING", TokenType::kKwUsing},
    {"VALUES", TokenType::kKwValues},
    {"WHEN", TokenType::kKwWhen},
    {"WHERE", TokenType::kKwWhere},
    {"WITH", TokenType::kKwWith},
});

static_assert(std::is_sorted(kKeywords.begin(),
                             kKeywords.end(),
                             [](const KeywordEntry& a, const KeywordEntry& b) {
                                 return a.text < b.text;
                             }));

constexpr size_t kMaxKeywordLength = 17; // CURRENT_TIMESTAMP

} // namespace

TokenType lookup_keyword(std::string_view ident) {
    if (ident.size() > kMaxKeywordLength) {
        return TokenType::kIdentifier;
    }
    std::array<char, kMaxKeywordLength> buf{};
    for (size_t i = 0; i < ident.size(); ++i) {
        buf[i] = ascii_upper(ident[i]);
    }
    const std::string_view key(buf.data(), ident.size());
    const auto* it = std::lower_bound(
        kKeywords.begin(), kKeywords.end(), key, [](const KeywordEntry& e, std::string_view v) {
            return e.text < v;
        });
    if (it != kKeywords.end() && it->text == key) {
        return it->type;
    }
    return TokenType::kIdentifier;
}

} // namespace pl::prism::syntax
