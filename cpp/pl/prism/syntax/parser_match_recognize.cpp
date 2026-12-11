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

#include <algorithm>

#include "cpp/pl/prism/syntax/parser.h"

namespace pl::prism::syntax {

void Parser::parse_pattern_recognition(Window* window, bool window_mode) {
    if (match_soft("measures")) {
        std::vector<MeasureDefinition*> measures;
        do {
            const SourceLocation loc = loc_of(cur());
            Expression* expression = parse_expr();
            expect(TokenType::kKwAs, "AS in MEASURES definition");
            measures.push_back(make<MeasureDefinition>(loc, expression, parse_name_part()));
        } while (match(TokenType::kComma));
        window->measures = make_list(measures);
    }

    if (window_mode) {
        if (!at_soft("rows") && !at_soft("range") && !at_soft("groups")) {
            fail(cur(), "expected ROWS, RANGE or GROUPS frame in pattern recognition window");
        }
        window->frame = parse_frame();
    } else if (match_soft("one")) {
        if (!match_soft("row") || !match_soft("per") || !match_soft("match")) {
            fail(cur(), "expected ROW PER MATCH after ONE");
        }
        window->rows_per_match = RowsPerMatch::kOne;
    } else if (match_soft("all")) {
        if (!match_soft("rows") || !match_soft("per") || !match_soft("match")) {
            fail(cur(), "expected ROWS PER MATCH after ALL");
        }
        window->rows_per_match = RowsPerMatch::kAll;
        if (match_soft("show")) {
            window->empty_match_behavior = EmptyMatchBehavior::kShow;
        } else if (match_soft("omit")) {
            window->empty_match_behavior = EmptyMatchBehavior::kOmit;
        } else if (match(TokenType::kKwWith)) {
            window->empty_match_behavior = EmptyMatchBehavior::kWithUnmatched;
            if (!match_soft("unmatched")) {
                fail(cur(), "expected UNMATCHED after WITH");
            }
        }
        if (window->empty_match_behavior == EmptyMatchBehavior::kShow ||
            window->empty_match_behavior == EmptyMatchBehavior::kOmit) {
            if (!match_soft("empty") || !match_soft("matches")) {
                fail(cur(), "expected EMPTY MATCHES");
            }
        } else if (window->empty_match_behavior == EmptyMatchBehavior::kWithUnmatched &&
                   !match_soft("rows")) {
            fail(cur(), "expected ROWS after UNMATCHED");
        }
    }

    if (match_soft("after")) {
        if (!match_soft("match") || !match_soft("skip")) {
            fail(cur(), "expected MATCH SKIP after AFTER");
        }
        if (match(TokenType::kKwTo)) {
            if (match_soft("next")) {
                if (!match_soft("row"))
                    fail(cur(), "expected ROW after NEXT");
                window->after_match.skip_to = SkipTo::kNextRow;
            } else if (match_soft("first")) {
                window->after_match.skip_to = SkipTo::kFirst;
                window->after_match.variable = parse_name_part();
            } else if (match_soft("last")) {
                window->after_match.skip_to = SkipTo::kLast;
                window->after_match.variable = parse_name_part();
            } else {
                window->after_match.skip_to = SkipTo::kVariable;
                window->after_match.variable = parse_name_part();
            }
        } else if (match_soft("past")) {
            if (!match_soft("last") || !match_soft("row")) {
                fail(cur(), "expected LAST ROW after PAST");
            }
            window->after_match.skip_to = SkipTo::kPastLastRow;
        } else {
            fail(cur(), "expected TO or PAST in AFTER MATCH SKIP");
        }
    }

    if (!match_soft("initial")) {
        window->seek = match_soft("seek");
    }
    const bool has_pattern = match_soft("pattern");
    if (!has_pattern && !window_mode) {
        fail(cur(), "expected PATTERN in pattern recognition clause");
    }
    if (has_pattern) {
        expect(TokenType::kLParen, "'(' after PATTERN");
        const uint32_t start = pos_;
        parse_row_pattern();
        const uint32_t end = pos_;
        pos_ = start;
        window->pattern = capture_canonical_tokens(end);
        pos_ = end;
        window->has_pattern = true;
        expect(TokenType::kRParen, "')' after PATTERN");
    }

    if (match_soft("subset")) {
        std::vector<SubsetDefinition*> subsets;
        do {
            const SourceLocation loc = loc_of(cur());
            const NamePart name = parse_name_part();
            expect(TokenType::kEq, "'=' after SUBSET name");
            expect(TokenType::kLParen, "'(' after SUBSET '='");
            std::vector<NamePart> variables;
            variables.push_back(parse_name_part());
            while (match(TokenType::kComma)) {
                variables.push_back(parse_name_part());
            }
            expect(TokenType::kRParen, "')' after SUBSET variables");
            subsets.push_back(make<SubsetDefinition>(loc, name, make_list(variables)));
        } while (match(TokenType::kComma));
        window->subsets = make_list(subsets);
    }

    if (match_soft("define")) {
        std::vector<VariableDefinition*> variables;
        do {
            const SourceLocation loc = loc_of(cur());
            const NamePart name = parse_name_part();
            expect(TokenType::kKwAs, "AS in DEFINE clause");
            variables.push_back(make<VariableDefinition>(loc, name, parse_expr()));
        } while (match(TokenType::kComma));
        window->variables = make_list(variables);
    } else if (!window_mode) {
        fail(cur(), "expected DEFINE in pattern recognition clause");
    }
}

bool Parser::at_row_pattern_primary() const {
    return at_name() || at(TokenType::kLParen) || at(TokenType::kCaret) || at(TokenType::kDollar) ||
           (at(TokenType::kLBrace) && peek(1).type == TokenType::kMinus);
}

void Parser::parse_row_pattern() {
    parse_row_pattern_concatenation();
    while (match(TokenType::kPipe)) {
        parse_row_pattern_concatenation();
    }
}

void Parser::parse_row_pattern_concatenation() {
    if (!at_row_pattern_primary()) {
        fail(cur(), "expected row pattern primary");
    }
    parse_row_pattern_primary();
    parse_row_pattern_quantifier();
    while (at_row_pattern_primary()) {
        parse_row_pattern_primary();
        parse_row_pattern_quantifier();
    }
}

void Parser::parse_row_pattern_primary() {
    if (match(TokenType::kLParen)) {
        if (match(TokenType::kRParen)) {
            return; // empty pattern
        }
        parse_row_pattern();
        expect(TokenType::kRParen, "')' in grouped row pattern");
        return;
    }
    if (match(TokenType::kCaret) || match(TokenType::kDollar)) {
        return;
    }
    if (match(TokenType::kLBrace)) {
        expect(TokenType::kMinus, "'-' after '{' in excluded row pattern");
        parse_row_pattern();
        expect(TokenType::kMinus, "'-' before '}' in excluded row pattern");
        expect(TokenType::kRBrace, "'}' after excluded row pattern");
        return;
    }
    if (at_soft("permute") && peek(1).type == TokenType::kLParen) {
        advance();
        advance();
        parse_row_pattern();
        while (match(TokenType::kComma)) {
            parse_row_pattern();
        }
        expect(TokenType::kRParen, "')' after PERMUTE row patterns");
        return;
    }
    if (!at_name()) {
        fail(cur(), "expected row pattern variable");
    }
    parse_name_part();
}

void Parser::parse_row_pattern_quantifier() {
    if (match(TokenType::kStar) || match(TokenType::kPlus) || match(TokenType::kQuestion)) {
        match(TokenType::kQuestion); // reluctant quantifier
        return;
    }
    if (!at(TokenType::kLBrace) || peek(1).type == TokenType::kMinus) {
        return;
    }
    advance();
    const auto consume_integer = [&] {
        const Token& token = cur();
        const std::string_view text = token.text(source_);
        const bool digits =
            token.type == TokenType::kNumber && !text.empty() &&
            std::all_of(text.begin(), text.end(), [](char c) { return c >= '0' && c <= '9'; });
        if (!digits) {
            fail(token, "expected unsigned integer in row pattern quantifier");
        }
        advance();
    };
    if (match(TokenType::kComma)) {
        if (!at(TokenType::kRBrace)) {
            consume_integer();
        }
    } else {
        consume_integer();
        if (match(TokenType::kComma)) {
            if (!at(TokenType::kRBrace)) {
                consume_integer();
            }
        }
    }
    expect(TokenType::kRBrace, "'}' after row pattern quantifier");
    match(TokenType::kQuestion); // reluctant quantifier
}

Relation* Parser::parse_match_recognize(SourceLocation loc, Relation* input) {
    advance(); // MATCH_RECOGNIZE
    expect(TokenType::kLParen, "'(' after MATCH_RECOGNIZE");
    auto* result = make<MatchRecognize>(loc, input);
    if (match_soft("partition")) {
        expect(TokenType::kKwBy, "BY after PARTITION");
        std::vector<Expression*> partition;
        partition.push_back(parse_expr());
        while (match(TokenType::kComma)) {
            partition.push_back(parse_expr());
        }
        result->partition_by = make_list(partition);
    }
    if (match(TokenType::kKwOrder)) {
        expect(TokenType::kKwBy, "BY after ORDER");
        result->order_by = make_list(parse_sort_list());
    }
    Window* clauses =
        make<Window>(loc, NamePart{}, false, AstList<Expression*>{}, AstList<SortItem*>{}, nullptr);
    parse_pattern_recognition(clauses, false);
    expect(TokenType::kRParen, "')' after MATCH_RECOGNIZE");
    result->measures = clauses->measures;
    result->rows_per_match = clauses->rows_per_match;
    result->empty_match_behavior = clauses->empty_match_behavior;
    result->after_match = clauses->after_match;
    result->pattern = clauses->pattern;
    result->has_pattern = clauses->has_pattern;
    result->seek = clauses->seek;
    result->subsets = clauses->subsets;
    result->variables = clauses->variables;
    return result;
}

} // namespace pl::prism::syntax
