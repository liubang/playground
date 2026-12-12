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

// Function calls including aggregate decorations (DISTINCT, wildcard,
// aggregate-internal ORDER BY, FILTER) and window specifications (OVER clause,
// named window references and inheritance, frames). Window specifications are
// shared with the WINDOW clause parsed in parser_query.cpp.

#include <utility>

#include "cpp/pl/prism/syntax/parser.h"

namespace pl::prism::syntax {

Expression* Parser::parse_listagg(SourceLocation loc) {
    advance(); // LISTAGG
    expect(TokenType::kLParen, "'(' after LISTAGG");
    const bool distinct = match(TokenType::kKwDistinct);
    Expression* value = parse_expr();
    Expression* separator = nullptr;
    OverflowBehavior overflow = OverflowBehavior::kUnspecified;
    std::string_view overflow_filler;
    OverflowCount overflow_count = OverflowCount::kUnspecified;
    if (match(TokenType::kComma)) {
        separator = parse_expr();
        if (match(TokenType::kKwOn)) {
            if (!match_soft("overflow")) {
                fail(cur(), "expected OVERFLOW after ON");
            }
            if (match_soft("error")) {
                overflow = OverflowBehavior::kError;
            } else if (match_soft("truncate")) {
                overflow = OverflowBehavior::kTruncate;
                if (at(TokenType::kString)) {
                    overflow_filler = cur_text();
                    advance();
                }
                if (match(TokenType::kKwWith)) {
                    if (!match_soft("count")) {
                        fail(cur(), "expected COUNT after WITH");
                    }
                    overflow_count = OverflowCount::kWith;
                } else if (match_soft("without")) {
                    if (!match_soft("count")) {
                        fail(cur(), "expected COUNT after WITHOUT");
                    }
                    overflow_count = OverflowCount::kWithout;
                }
            } else {
                fail(cur(), "expected ERROR or TRUNCATE after ON OVERFLOW");
            }
        }
    }
    expect(TokenType::kRParen, "')' after LISTAGG arguments");
    if (!match_soft("within")) {
        fail(cur(), "expected WITHIN GROUP after LISTAGG");
    }
    expect(TokenType::kKwGroup, "GROUP after WITHIN");
    expect(TokenType::kLParen, "'(' after WITHIN GROUP");
    expect(TokenType::kKwOrder, "ORDER in WITHIN GROUP");
    expect(TokenType::kKwBy, "BY after ORDER");
    std::vector<SortItem*> order_by = parse_sort_list();
    expect(TokenType::kRParen, "')' after WITHIN GROUP");
    auto* result = make<ListaggExpression>(loc,
                                           distinct,
                                           value,
                                           separator,
                                           overflow,
                                           overflow_filler,
                                           overflow_count,
                                           make_list(order_by));
    if (match_soft("filter")) {
        expect(TokenType::kLParen, "'(' after FILTER");
        expect(TokenType::kKwWhere, "WHERE in FILTER");
        result->filter = parse_expr();
        expect(TokenType::kRParen, "')' after FILTER");
    }
    if (match_soft("over")) {
        if (at(TokenType::kLParen)) {
            result->window = parse_window();
        } else {
            result->window_ref = parse_name_part();
            result->has_window_ref = true;
        }
    }
    return result;
}

CallArgument* Parser::parse_call_argument() {
    const SourceLocation loc = loc_of(cur());
    if (at_name() && peek(1).type == TokenType::kFatArrow) {
        const NamePart name = parse_name_part();
        advance(); // =>
        return make<CallArgument>(loc, name, true, parse_expr());
    }
    return make<CallArgument>(loc, NamePart{}, false, parse_expr());
}

AstList<CallArgument*> Parser::parse_call_argument_list() {
    expect(TokenType::kLParen, "'(' after method name");
    std::vector<CallArgument*> args;
    if (!at(TokenType::kRParen)) {
        args.push_back(parse_call_argument());
        while (match(TokenType::kComma)) {
            args.push_back(parse_call_argument());
        }
    }
    expect(TokenType::kRParen, "')' after method arguments");
    return make_list(args);
}

Expression* Parser::parse_function_call(SourceLocation loc,
                                        AstList<NamePart> name,
                                        ProcessingMode processing_mode) {
    expect(TokenType::kLParen, "'(' after function name");
    bool distinct = false;
    bool wildcard = false;
    std::vector<CallArgument*> args;
    std::vector<SortItem*> order_by;
    if (match(TokenType::kStar)) {
        wildcard = true;
        expect(TokenType::kRParen, "')' after '*'");
    } else if (match(TokenType::kRParen)) {
        // no arguments
    } else {
        distinct = match(TokenType::kKwDistinct);
        args.push_back(parse_call_argument());
        while (match(TokenType::kComma)) {
            args.push_back(parse_call_argument());
        }
        // Aggregate-internal ORDER BY, e.g. array_agg(x ORDER BY y).
        if (match(TokenType::kKwOrder)) {
            expect(TokenType::kKwBy, "BY after ORDER");
            order_by = parse_sort_list();
        }
        expect(TokenType::kRParen, "')' after function arguments");
    }
    return finish_function_call(
        loc, name, distinct, wildcard, make_list(args), std::move(order_by), processing_mode);
}

Expression* Parser::finish_function_call(SourceLocation loc,
                                         AstList<NamePart> name,
                                         bool distinct,
                                         bool wildcard,
                                         AstList<CallArgument*> args,
                                         std::vector<SortItem*> order_by,
                                         ProcessingMode processing_mode) {
    const bool rejects_named_arguments =
        name.size == 1 && !name[0].quoted &&
        (iequals(name[0].text, "if") || iequals(name[0].text, "coalesce") ||
         iequals(name[0].text, "nullif") || iequals(name[0].text, "try") ||
         iequals(name[0].text, "format"));
    if (rejects_named_arguments) {
        for (const CallArgument* argument : args) {
            if (argument->has_name) {
                std::string message = "named arguments are not supported for ";
                message += name[0].text;
                fail(cur(), std::move(message));
            }
        }
    }

    // FILTER (WHERE ...) on aggregates.
    Expression* filter = nullptr;
    if (at_soft("filter")) {
        advance();
        expect(TokenType::kLParen, "'(' after FILTER");
        expect(TokenType::kKwWhere, "WHERE in FILTER");
        filter = parse_expr();
        expect(TokenType::kRParen, "')' after FILTER");
    }

    // IGNORE/RESPECT NULLS is only legal together with an OVER clause.
    NullTreatment null_treatment = NullTreatment::kNone;
    if (match_soft("ignore")) {
        null_treatment = NullTreatment::kIgnore;
    } else if (match_soft("respect")) {
        null_treatment = NullTreatment::kRespect;
    }
    if (null_treatment != NullTreatment::kNone) {
        if (!match_soft("nulls")) {
            fail(cur(), "expected NULLS after IGNORE or RESPECT");
        }
        if (!at_soft("over")) {
            fail(cur(), "IGNORE/RESPECT NULLS must be followed by OVER");
        }
    }

    // OVER (...) or OVER window_name.
    Window* window = nullptr;
    NamePart window_ref{};
    bool has_window_ref = false;
    if (at_soft("over") && (peek(1).type == TokenType::kLParen || is_name_token(peek(1).type))) {
        advance();
        if (at(TokenType::kLParen)) {
            window = parse_window();
        } else if (at_name()) {
            window_ref = parse_name_part();
            has_window_ref = true;
        } else {
            fail(cur(), "expected window specification or window name after OVER");
        }
    }
    auto* call = make<FunctionCall>(loc,
                                    name,
                                    distinct,
                                    wildcard,
                                    args,
                                    filter,
                                    make_list(order_by),
                                    window,
                                    window_ref,
                                    has_window_ref);
    call->processing_mode = processing_mode;
    call->null_treatment = null_treatment;
    return call;
}

Window* Parser::parse_window() {
    const SourceLocation loc = loc_of(cur());
    expect(TokenType::kLParen, "'(' after OVER");
    // A window specification may derive from a named window defined in the
    // WINDOW clause: (someWindow ORDER BY b).
    NamePart existing_window{};
    bool has_existing_window = false;
    if (at_name() && !at_soft("partition") && !at_soft("rows") && !at_soft("range") &&
        !at_soft("groups") && !at_soft("measures") && !at_soft("one") && !at_soft("all") &&
        !at_soft("after") && !at_soft("pattern")) {
        existing_window = parse_name_part();
        has_existing_window = true;
    }
    std::vector<Expression*> partition_by;
    if (match_soft("partition")) {
        expect(TokenType::kKwBy, "BY after PARTITION");
        partition_by.push_back(parse_expr());
        while (match(TokenType::kComma)) {
            partition_by.push_back(parse_expr());
        }
    }
    std::vector<SortItem*> order_by;
    if (match(TokenType::kKwOrder)) {
        expect(TokenType::kKwBy, "BY after ORDER");
        order_by = parse_sort_list();
    }
    Window* window = make<Window>(loc,
                                  existing_window,
                                  has_existing_window,
                                  make_list(partition_by),
                                  make_list(order_by),
                                  nullptr);
    if (at_soft("measures") || at_soft("rows") || at_soft("range") || at_soft("groups")) {
        parse_pattern_recognition(window);
    }
    expect(TokenType::kRParen, "')' after window specification");
    return window;
}

WindowFrame* Parser::parse_frame() {
    const SourceLocation loc = loc_of(cur());
    FrameType frame_type = FrameType::kRows;
    if (match_soft("range")) {
        frame_type = FrameType::kRange;
    } else if (match_soft("groups")) {
        frame_type = FrameType::kGroups;
    } else {
        advance(); // "rows"
    }
    if (match(TokenType::kKwBetween)) {
        const FrameBound start = parse_frame_bound();
        expect(TokenType::kKwAnd, "AND in window frame");
        const FrameBound end = parse_frame_bound();
        return make<WindowFrame>(loc, frame_type, start, end, true);
    }
    const FrameBound start = parse_frame_bound();
    return make<WindowFrame>(loc, frame_type, start, FrameBound{}, false);
}

FrameBound Parser::parse_frame_bound() {
    if (match_soft("unbounded")) {
        if (match_soft("preceding")) {
            return FrameBound{FrameBoundType::kUnboundedPreceding, nullptr};
        }
        if (!match_soft("following")) {
            fail(cur(), "expected PRECEDING or FOLLOWING after UNBOUNDED");
        }
        return FrameBound{FrameBoundType::kUnboundedFollowing, nullptr};
    }
    if (at(TokenType::kKwCurrent) || at_soft("current")) {
        advance();
        if (!match_soft("row")) {
            fail(cur(), "expected ROW after CURRENT");
        }
        return FrameBound{FrameBoundType::kCurrentRow, nullptr};
    }
    Expression* value = parse_expr();
    if (match_soft("preceding")) {
        return FrameBound{FrameBoundType::kPreceding, value};
    }
    if (!match_soft("following")) {
        fail(cur(), "expected PRECEDING or FOLLOWING in window frame bound");
    }
    return FrameBound{FrameBoundType::kFollowing, value};
}

} // namespace pl::prism::syntax
