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
// Created: 2026/09/14 10:16

// Relation parsing: joins with their criteria, and table primaries (table
// references, table subqueries, parenthesized joins, UNNEST, LATERAL,
// TABLESAMPLE) with aliasing. P2 additions such as JSON_TABLE and pattern
// recognition (MATCH_RECOGNIZE) are further table primaries and land here.

#include "cpp/pl/prism/syntax/parser.h"

namespace pl::prism::syntax {

Relation* Parser::parse_relation() {
    Relation* left = parse_relation_primary();
    for (;;) {
        // Hive places LATERAL VIEW after the whole input relation, which may
        // itself be a join. Keeping the suffix here also permits further JOINs.
        while (at_soft("lateral") && iequals(peek(1).text(source_), "view")) {
            left = parse_lateral_view(loc_of(cur()), left);
        }
        const SourceLocation loc = loc_of(cur());
        const bool natural = match(TokenType::kKwNatural);

        JoinType join_type = JoinType::kInner;
        if (match(TokenType::kKwCross)) {
            expect(TokenType::kKwJoin, "JOIN after CROSS");
            join_type = JoinType::kCross;
        } else if (match(TokenType::kKwInner)) {
            expect(TokenType::kKwJoin, "JOIN after INNER");
            join_type = JoinType::kInner;
        } else if (match(TokenType::kKwLeft)) {
            match(TokenType::kKwOuter);
            expect(TokenType::kKwJoin, "JOIN after LEFT");
            join_type = JoinType::kLeft;
        } else if (match(TokenType::kKwRight)) {
            match(TokenType::kKwOuter);
            expect(TokenType::kKwJoin, "JOIN after RIGHT");
            join_type = JoinType::kRight;
        } else if (match(TokenType::kKwFull)) {
            match(TokenType::kKwOuter);
            expect(TokenType::kKwJoin, "JOIN after FULL");
            join_type = JoinType::kFull;
        } else if (match(TokenType::kKwJoin)) {
            join_type = JoinType::kInner;
        } else {
            if (natural) {
                fail(cur(), "expected JOIN after NATURAL");
            }
            return left;
        }

        Relation* right = parse_relation_primary();
        Expression* on = nullptr;
        std::vector<NamePart> using_columns;
        if (join_type != JoinType::kCross) {
            if (match(TokenType::kKwOn)) {
                on = parse_expr();
            } else if (match(TokenType::kKwUsing)) {
                expect(TokenType::kLParen, "'(' after USING");
                using_columns.push_back(parse_name_part());
                while (match(TokenType::kComma)) {
                    using_columns.push_back(parse_name_part());
                }
                expect(TokenType::kRParen, "')' after USING columns");
            } else if (!natural) {
                fail(cur(), "expected ON or USING join criteria");
            }
        }
        left = make<Join>(loc, join_type, natural, left, right, on, make_list(using_columns));
    }
}

Relation* Parser::parse_relation_primary() {
    const SourceLocation loc = loc_of(cur());
    Relation* relation = nullptr;
    if (at(TokenType::kLParen)) {
        if (is_query_start(1)) {
            advance();
            Query* query = parse_query();
            expect(TokenType::kRParen, "')' after table subquery");
            relation = make<TableSubquery>(loc, query);
        } else {
            advance();
            relation = parse_relation();
            expect(TokenType::kRParen, "')' after parenthesized relation");
        }
    } else if (at(TokenType::kKwTable) && peek(1).type == TokenType::kLParen) {
        advance();
        relation = parse_table_function(loc);
    } else if (at(TokenType::kKwJsonTable)) {
        relation = parse_json_table(loc);
    } else if (at(TokenType::kKwUnnest)) {
        advance();
        expect(TokenType::kLParen, "'(' after UNNEST");
        std::vector<Expression*> expressions;
        expressions.push_back(parse_expr());
        while (match(TokenType::kComma)) {
            expressions.push_back(parse_expr());
        }
        expect(TokenType::kRParen, "')' after UNNEST");
        bool with_ordinality = false;
        if (match(TokenType::kKwWith)) {
            if (!match_soft("ordinality")) {
                fail(cur(), "expected ORDINALITY after WITH");
            }
            with_ordinality = true;
        }
        relation = make<Unnest>(loc, make_list(expressions), with_ordinality);
    } else if (at_soft("nearest") && peek(1).type == TokenType::kLParen) {
        relation = parse_nearest(loc);
    } else if (at_soft("lateral")) {
        advance();
        expect(TokenType::kLParen, "'(' after LATERAL");
        Query* query = parse_query();
        expect(TokenType::kRParen, "')' after LATERAL subquery");
        relation = make<Lateral>(loc, query);
    } else {
        relation = make<Table>(loc, parse_qualified_name());
        if (match(TokenType::kKwFor)) {
            QueryRangeType range_type = QueryRangeType::kTimestamp;
            if (match_soft("timestamp")) {
                range_type = QueryRangeType::kTimestamp;
            } else if (match_soft("version")) {
                range_type = QueryRangeType::kVersion;
            } else {
                fail(cur(), "expected TIMESTAMP or VERSION after FOR");
            }
            expect(TokenType::kKwAs, "AS in temporal table clause");
            if (!match_soft("of")) {
                fail(cur(), "expected OF after AS");
            }
            auto* table = relation->as<Table>();
            table->query_period = make<QueryPeriod>(loc, range_type, parse_expr());
        }
    }
    relation = maybe_alias(relation);
    if (at_soft("match_recognize")) {
        relation = parse_match_recognize(loc, relation);
        relation = maybe_alias(relation);
    }
    if (at_soft("tablesample")) {
        advance();
        SampleType sample_type = SampleType::kBernoulli;
        if (match_soft("bernoulli")) {
            sample_type = SampleType::kBernoulli;
        } else if (match_soft("system")) {
            sample_type = SampleType::kSystem;
        } else {
            fail(cur(), "expected BERNOULLI or SYSTEM after TABLESAMPLE");
        }
        expect(TokenType::kLParen, "'(' after TABLESAMPLE type");
        Expression* percentage = parse_expr();
        expect(TokenType::kRParen, "')' after TABLESAMPLE percentage");
        relation = make<TableSample>(loc, relation, sample_type, percentage);
        relation = maybe_alias(relation);
    }
    return relation;
}

Relation* Parser::parse_lateral_view(SourceLocation loc, Relation* input) {
    advance(); // LATERAL
    if (!match_soft("view")) {
        fail(cur(), "expected VIEW after LATERAL");
    }
    const bool outer = match(TokenType::kKwOuter);
    Expression* function = parse_expr();
    if (function->kind != NodeKind::kFunctionCall) {
        fail(cur(), "expected function call in LATERAL VIEW");
    }
    NamePart table_alias{};
    bool has_table_alias = false;
    if (!at(TokenType::kKwAs)) {
        table_alias = parse_name_part();
        has_table_alias = true;
    }
    expect(TokenType::kKwAs, "AS in LATERAL VIEW");
    std::vector<NamePart> column_aliases;
    const bool parenthesized_aliases = match(TokenType::kLParen);
    do {
        column_aliases.push_back(parse_name_part());
    } while (match(TokenType::kComma));
    if (parenthesized_aliases) {
        expect(TokenType::kRParen, "')' after LATERAL VIEW column aliases");
    }
    return make<LateralView>(
        loc, input, function, table_alias, has_table_alias, make_list(column_aliases), outer);
}

Relation* Parser::parse_nearest(SourceLocation loc) {
    advance(); // NEAREST
    expect(TokenType::kLParen, "'(' after NEAREST");
    expect(TokenType::kKwFrom, "FROM after NEAREST");

    const uint32_t input_start = pos_;
    const size_t initial_error_count = errors_.size();
    uint32_t end = static_cast<uint32_t>(tokens_.size() - 1);
    uint32_t depth = 0;
    std::vector<uint32_t> match_candidates;
    for (uint32_t i = pos_; i < tokens_.size(); ++i) {
        const Token& token = tokens_[i];
        if (token.type == TokenType::kLParen) {
            ++depth;
            continue;
        }
        if (token.type == TokenType::kRParen) {
            if (depth == 0) {
                end = i;
                break;
            }
            --depth;
            continue;
        }
        const bool soft_match =
            (token.type == TokenType::kIdentifier || is_non_reserved_keyword(token.type)) &&
            iequals(token.text(source_), "match");
        if (depth == 0 && soft_match) {
            match_candidates.push_back(i);
        }
    }

    if (match_candidates.empty()) {
        parse_relation();
        if (match(TokenType::kKwWhere)) {
            parse_expr();
        }
        fail(cur(), "expected MATCH in NEAREST");
    }

    // MATCH is a soft keyword shared by aliases, row-match predicates and the
    // NEAREST delimiter. First parse greedily so a relation alias named MATCH
    // wins over an earlier possible delimiter. If that leaves no delimiter,
    // backtrack over candidates at this parenthesis level and suppress only
    // the candidate token in maybe_alias/parse_predicate_tail.
    for (size_t attempt = 0; attempt <= match_candidates.size(); ++attempt) {
        const bool greedy = attempt == 0;
        const uint32_t candidate =
            greedy ? std::numeric_limits<uint32_t>::max() : match_candidates[attempt - 1];
        pos_ = input_start;
        errors_.resize(initial_error_count);
        const uint32_t previous_delimiter = nearest_match_delimiter_;
        nearest_match_delimiter_ = greedy ? previous_delimiter : candidate;
        try {
            Relation* input = parse_relation();
            Expression* where = nullptr;
            if (match(TokenType::kKwWhere)) {
                where = parse_expr();
            }
            const bool at_delimiter =
                greedy ? at_soft("match") &&
                             std::find(match_candidates.begin(), match_candidates.end(), pos_) !=
                                 match_candidates.end()
                       : pos_ == candidate;
            if (!at_delimiter) {
                nearest_match_delimiter_ = previous_delimiter;
                continue;
            }
            advance(); // MATCH delimiter
            Expression* match_expression = parse_expr();
            if (pos_ != end) {
                nearest_match_delimiter_ = previous_delimiter;
                continue;
            }
            expect(TokenType::kRParen, "')' after NEAREST");
            nearest_match_delimiter_ = previous_delimiter;
            return make<Nearest>(loc, input, where, match_expression);
        } catch (const ParseAbort&) {
            nearest_match_delimiter_ = previous_delimiter;
        }
    }

    pos_ = end;
    errors_.resize(initial_error_count);
    fail(cur(), "expected valid relation, WHERE expression and MATCH expression in NEAREST");
}

Relation* Parser::maybe_alias(Relation* relation) {
    NamePart alias{};
    bool has_alias = false;
    if (match(TokenType::kKwAs)) {
        alias = parse_name_part();
        has_alias = true;
    } else if ((at_name() || at_numeric_leading_name()) && !at_soft("offset") &&
               !at_soft("fetch") && !at_soft("limit") && !at_soft("window") &&
               !at_soft("partition") && !at_soft("order") && !at_soft("prune") &&
               !at_soft("error") && !at_soft("match_recognize") && !at_soft("tablesample") &&
               !(at_soft("lateral") && iequals(peek(1).text(source_), "view")) &&
               pos_ != nearest_match_delimiter_) {
        alias = parse_name_part();
        has_alias = true;
    }
    if (!has_alias) {
        return relation;
    }
    std::vector<NamePart> columns;
    if (match(TokenType::kLParen)) {
        if (!at(TokenType::kRParen)) {
            columns.push_back(parse_name_part());
            while (match(TokenType::kComma)) {
                columns.push_back(parse_name_part());
            }
        }
        expect(TokenType::kRParen, "')' after column aliases");
    }
    return make<AliasedRelation>(relation->location, relation, alias, make_list(columns));
}

} // namespace pl::prism::syntax
