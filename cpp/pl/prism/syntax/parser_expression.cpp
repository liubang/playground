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

// The expression precedence chain, from OR down to primary expressions, plus
// parenthesized forms (row constructors, subqueries, lambdas) and the
// identifier-led primary dispatch. Special forms live in
// parser_special_form.cpp, function calls in parser_function.cpp.

#include <utility>

#include "cpp/pl/prism/syntax/parser.h"

namespace pl::prism::syntax {

Expression* Parser::parse_expr() {
    return parse_or();
}

Expression* Parser::parse_or() {
    Expression* left = parse_and();
    while (at(TokenType::kKwOr)) {
        const SourceLocation loc = loc_of(advance());
        left = make<LogicalBinaryExpression>(loc, LogicalOp::kOr, left, parse_and());
    }
    return left;
}

Expression* Parser::parse_and() {
    Expression* left = parse_not();
    while (at(TokenType::kKwAnd)) {
        const SourceLocation loc = loc_of(advance());
        left = make<LogicalBinaryExpression>(loc, LogicalOp::kAnd, left, parse_not());
    }
    return left;
}

Expression* Parser::parse_not() {
    if (at(TokenType::kKwNot)) {
        const SourceLocation loc = loc_of(advance());
        return make<NotExpression>(loc, parse_not());
    }
    return parse_predicate();
}

Expression* Parser::parse_predicate() {
    Expression* left = parse_concat();
    // Trino's predicate is a single suffix on a value expression, not an
    // associative chain. Parentheses are required for (a = b) IS NULL, etc.
    if (Expression* next = parse_predicate_tail(left)) {
        return next;
    }
    return left;
}

Expression* Parser::parse_predicate_tail(Expression* left) {
    const SourceLocation loc = loc_of(cur());

    switch (cur().type) {
        case TokenType::kEq:
        case TokenType::kNeq:
        case TokenType::kLt:
        case TokenType::kGt:
        case TokenType::kLte:
        case TokenType::kGte: {
            ComparisonOp op = ComparisonOp::kEqual;
            switch (cur().type) {
                case TokenType::kEq:
                    op = ComparisonOp::kEqual;
                    break;
                case TokenType::kNeq:
                    op = ComparisonOp::kNotEqual;
                    break;
                case TokenType::kLt:
                    op = ComparisonOp::kLessThan;
                    break;
                case TokenType::kGt:
                    op = ComparisonOp::kGreaterThan;
                    break;
                case TokenType::kLte:
                    op = ComparisonOp::kLessThanOrEqual;
                    break;
                default:
                    op = ComparisonOp::kGreaterThanOrEqual;
                    break;
            }
            advance();
            // Quantified comparison: value op ANY | SOME | ALL (subquery). The
            // parenthesis guard keeps `x = any` (column named any) parseable.
            if ((at_soft("any") || at_soft("some") || at_soft("all")) &&
                peek(1).type == TokenType::kLParen) {
                Quantifier quantifier = Quantifier::kAny;
                if (at_soft("some")) {
                    quantifier = Quantifier::kSome;
                } else if (at_soft("all")) {
                    quantifier = Quantifier::kAll;
                }
                advance();
                expect(TokenType::kLParen, "'(' after quantifier");
                Query* subquery = parse_query();
                expect(TokenType::kRParen, "')' after quantified subquery");
                return make<QuantifiedComparisonExpression>(loc, op, left, quantifier, subquery);
            }
            return make<ComparisonExpression>(loc, op, left, parse_concat(), false);
        }
        case TokenType::kKwIs: {
            advance();
            const bool negated = match(TokenType::kKwNot);
            if (match(TokenType::kKwNull)) {
                return make<IsNullPredicate>(loc, left, negated);
            }
            if (match(TokenType::kKwDistinct)) {
                expect(TokenType::kKwFrom, "FROM after DISTINCT");
                return make<ComparisonExpression>(
                    loc, ComparisonOp::kIsDistinctFrom, left, parse_concat(), negated);
            }
            if (at(TokenType::kKwTrue) || at(TokenType::kKwFalse) || at_soft("unknown")) {
                BooleanTestType test = BooleanTestType::kTrue;
                if (match(TokenType::kKwTrue)) {
                    test = BooleanTestType::kTrue;
                } else if (match(TokenType::kKwFalse)) {
                    test = BooleanTestType::kFalse;
                } else {
                    advance();
                    test = BooleanTestType::kUnknown;
                }
                return make<BooleanTestPredicate>(loc, left, test, negated);
            }
            fail(cur(), "expected NULL, DISTINCT, TRUE, FALSE or UNKNOWN after IS");
        }
        default:
            break;
    }

    // [NOT] BETWEEN / IN / LIKE / ILIKE / RLIKE / REGEXP
    bool negated = false;
    if (at(TokenType::kKwNot)) {
        const Token& next = peek(1);
        const bool soft_predicate =
            next.type == TokenType::kIdentifier &&
            (iequals(next.text(source_), "ilike") || iequals(next.text(source_), "rlike") ||
             iequals(next.text(source_), "regexp"));
        const bool starts_predicate = next.type == TokenType::kKwBetween ||
                                      next.type == TokenType::kKwIn ||
                                      next.type == TokenType::kKwLike || soft_predicate;
        if (!starts_predicate) {
            return nullptr;
        }
        advance();
        negated = true;
    }

    if (match(TokenType::kKwBetween)) {
        BetweenSymmetry symmetry = BetweenSymmetry::kAsymmetric;
        if (match_soft("symmetric")) {
            symmetry = BetweenSymmetry::kSymmetric;
        } else {
            match_soft("asymmetric");
        }
        Expression* lo = parse_concat();
        expect(TokenType::kKwAnd, "AND in BETWEEN predicate");
        Expression* hi = parse_concat();
        return make<BetweenPredicate>(loc, left, lo, hi, negated, symmetry);
    }
    if (match(TokenType::kKwIn)) {
        expect(TokenType::kLParen, "'(' after IN");
        Expression* value_list = nullptr;
        if (is_query_start(0)) {
            const SourceLocation sub_loc = loc_of(cur());
            value_list = make<SubqueryExpression>(sub_loc, parse_query());
        } else {
            const SourceLocation list_loc = loc_of(cur());
            std::vector<Expression*> items;
            items.push_back(parse_expr());
            while (match(TokenType::kComma)) {
                items.push_back(parse_expr());
            }
            value_list = make<InListExpression>(list_loc, make_list(items));
        }
        expect(TokenType::kRParen, "')' after IN list");
        return make<InPredicate>(loc, left, value_list, negated);
    }
    if (at(TokenType::kKwLike) || at_soft("ilike") || at_soft("rlike") || at_soft("regexp")) {
        LikeOp op = LikeOp::kLike;
        if (match_soft("ilike")) {
            op = LikeOp::kILike;
        } else if (match_soft("rlike")) {
            op = LikeOp::kRLike;
        } else if (match_soft("regexp")) {
            op = LikeOp::kRegexp;
        } else {
            advance(); // LIKE
        }
        Expression* pattern = parse_concat();
        Expression* escape = nullptr;
        if ((op == LikeOp::kLike || op == LikeOp::kILike) && match(TokenType::kKwEscape)) {
            escape = parse_concat();
        }
        return make<LikePredicate>(loc, left, pattern, escape, op, negated);
    }
    // Row match predicate: value MATCH [UNIQUE] [SIMPLE | PARTIAL | FULL] (q).
    if (!negated && pos_ != nearest_match_delimiter_ && at_soft("match")) {
        const Token& next = peek(1);
        const std::string_view text =
            next.type == TokenType::kIdentifier ? next.text(source_) : std::string_view{};
        const bool starts_match = next.type == TokenType::kLParen ||
                                  next.type == TokenType::kKwFull || iequals(text, "unique") ||
                                  iequals(text, "simple") || iequals(text, "partial");
        if (starts_match) {
            advance();
            const bool unique = match_soft("unique");
            MatchType match_type = MatchType::kUnspecified;
            if (match_soft("simple")) {
                match_type = MatchType::kSimple;
            } else if (match_soft("partial")) {
                match_type = MatchType::kPartial;
            } else if (match(TokenType::kKwFull)) {
                match_type = MatchType::kFull;
            }
            expect(TokenType::kLParen, "'(' after MATCH");
            Query* subquery = parse_query();
            expect(TokenType::kRParen, "')' after MATCH subquery");
            return make<MatchPredicate>(loc, left, unique, match_type, subquery);
        }
    }
    if (negated) {
        fail(cur(), "expected BETWEEN, IN, LIKE, RLIKE or REGEXP after NOT");
    }
    return nullptr;
}

Expression* Parser::parse_concat() {
    Expression* left = parse_bitwise_or();
    while (at(TokenType::kConcat)) {
        const SourceLocation loc = loc_of(advance());
        left = make<ArithmeticBinaryExpression>(
            loc, ArithmeticOp::kConcatenate, left, parse_bitwise_or());
    }
    return left;
}

Expression* Parser::parse_bitwise_or() {
    Expression* left = parse_bitwise_xor();
    while (at(TokenType::kPipe)) {
        const SourceLocation loc = loc_of(advance());
        left = make<ArithmeticBinaryExpression>(
            loc, ArithmeticOp::kBitwiseOr, left, parse_bitwise_xor());
    }
    return left;
}

Expression* Parser::parse_bitwise_xor() {
    Expression* left = parse_bitwise_and();
    while (at(TokenType::kCaret)) {
        const SourceLocation loc = loc_of(advance());
        left = make<ArithmeticBinaryExpression>(
            loc, ArithmeticOp::kBitwiseXor, left, parse_bitwise_and());
    }
    return left;
}

Expression* Parser::parse_bitwise_and() {
    Expression* left = parse_additive();
    while (at(TokenType::kAmpersand)) {
        const SourceLocation loc = loc_of(advance());
        left = make<ArithmeticBinaryExpression>(
            loc, ArithmeticOp::kBitwiseAnd, left, parse_additive());
    }
    return left;
}

Expression* Parser::parse_additive() {
    Expression* left = parse_multiplicative();
    while (at(TokenType::kPlus) || at(TokenType::kMinus)) {
        const ArithmeticOp op = at(TokenType::kPlus) ? ArithmeticOp::kAdd : ArithmeticOp::kSubtract;
        const SourceLocation loc = loc_of(advance());
        left = make<ArithmeticBinaryExpression>(loc, op, left, parse_multiplicative());
    }
    return left;
}

Expression* Parser::parse_multiplicative() {
    Expression* left = parse_unary();
    for (;;) {
        ArithmeticOp op;
        if (at(TokenType::kStar)) {
            op = ArithmeticOp::kMultiply;
        } else if (at(TokenType::kSlash)) {
            op = ArithmeticOp::kDivide;
        } else if (at(TokenType::kPercent)) {
            op = ArithmeticOp::kModulus;
        } else {
            break;
        }
        const SourceLocation loc = loc_of(advance());
        left = make<ArithmeticBinaryExpression>(loc, op, left, parse_unary());
    }
    return left;
}

Expression* Parser::parse_unary() {
    if (at(TokenType::kMinus)) {
        const SourceLocation loc = loc_of(advance());
        return make<ArithmeticUnaryExpression>(loc, true, parse_unary());
    }
    if (at(TokenType::kPlus)) {
        const SourceLocation loc = loc_of(advance());
        return make<ArithmeticUnaryExpression>(loc, false, parse_unary());
    }
    return parse_postfix();
}

Expression* Parser::parse_postfix() {
    Expression* expr = parse_primary();
    for (;;) {
        if (at(TokenType::kLBracket)) {
            const SourceLocation loc = loc_of(advance());
            Expression* index = parse_expr();
            expect(TokenType::kRBracket, "']' after subscript");
            expr = make<SubscriptExpression>(loc, expr, index);
            continue;
        }
        if (at(TokenType::kDot) && peek(1).type == TokenType::kStar) {
            // Leave '.*' unconsumed: it terminates a select item (expr).* and
            // is handled by parse_select_item.
            break;
        }
        if (match(TokenType::kDot)) {
            const SourceLocation loc = loc_of(cur());
            const NamePart field =
                peek(1).type == TokenType::kLParen ? parse_method_name() : parse_name_part();
            if (at(TokenType::kLParen)) {
                expr = make<MethodCall>(expr->location, expr, field, parse_call_argument_list());
            } else {
                expr = make<DereferenceExpression>(loc, expr, field.text, field.quoted);
            }
            continue;
        }
        if (at(TokenType::kKwAt) &&
            (iequals(peek(1).text(source_), "local") ||
             (iequals(peek(1).text(source_), "time") && iequals(peek(2).text(source_), "zone")))) {
            const SourceLocation at_loc = loc_of(advance());
            if (match_soft("local")) {
                expr = make<AtTimeZone>(at_loc, expr, nullptr, true);
                continue;
            }
            if (!match_soft("time") || !match_soft("zone")) {
                fail(cur(), "expected TIME ZONE or LOCAL after AT");
            }
            expr = make<AtTimeZone>(at_loc, expr, parse_primary(), false);
            continue;
        }
        break;
    }
    return expr;
}

Expression* Parser::parse_primary() {
    const Token& token = cur();
    const SourceLocation loc = loc_of(token);
    switch (token.type) {
        case TokenType::kNumber:
            if (at_numeric_leading_name()) {
                return parse_named_primary(loc);
            }
            advance();
            return make<NumberLiteral>(loc, token.text(source_));
        case TokenType::kString:
        case TokenType::kUnicodeString:
        case TokenType::kBinaryString: {
            advance();
            char escape = '\0';
            if (at(TokenType::kKwUescape)) {
                if (token.type != TokenType::kUnicodeString) {
                    fail(cur(), "UESCAPE is only valid after a U& string literal");
                }
                advance();
                escape = parse_uescape_char();
            }
            return make<StringLiteral>(loc, token.text(source_), escape);
        }
        case TokenType::kKwTrue:
            advance();
            return make<BooleanLiteral>(loc, true);
        case TokenType::kKwFalse:
            advance();
            return make<BooleanLiteral>(loc, false);
        case TokenType::kKwNull:
            advance();
            return make<NullLiteral>(loc);
        case TokenType::kKwCase:
            return parse_case(loc);
        case TokenType::kKwCast:
            advance();
            return parse_cast(loc, false);
        case TokenType::kKwExists: {
            advance();
            expect(TokenType::kLParen, "'(' after EXISTS");
            Query* query = parse_query();
            expect(TokenType::kRParen, "')' after EXISTS subquery");
            return make<ExistsPredicate>(loc, query);
        }
        case TokenType::kKwInterval:
            if (peek(1).type != TokenType::kString && peek(1).type != TokenType::kNumber &&
                peek(1).type != TokenType::kPlus && peek(1).type != TokenType::kMinus) {
                return parse_named_primary(loc);
            }
            advance();
            return parse_interval(loc);
        case TokenType::kKwArray: {
            if (peek(1).type != TokenType::kLBracket) {
                return parse_named_primary(loc);
            }
            advance();
            expect(TokenType::kLBracket, "'[' after ARRAY");
            std::vector<Expression*> items;
            if (!at(TokenType::kRBracket)) {
                items.push_back(parse_expr());
                while (match(TokenType::kComma)) {
                    items.push_back(parse_expr());
                }
            }
            expect(TokenType::kRBracket, "']' after array constructor");
            return make<ArrayConstructor>(loc, make_list(items));
        }
        case TokenType::kLParen:
            return parse_paren(loc);
        case TokenType::kQuestion:
            advance();
            return make<ParameterExpression>(loc);
        case TokenType::kKwListagg:
            return parse_listagg(loc);
        case TokenType::kKwGrouping: {
            advance();
            expect(TokenType::kLParen, "'(' after GROUPING");
            std::vector<Expression*> args;
            args.push_back(parse_expr());
            while (match(TokenType::kComma)) {
                args.push_back(parse_expr());
            }
            expect(TokenType::kRParen, "')' after GROUPING arguments");
            return make<GroupingOperation>(loc, make_list(args));
        }
        case TokenType::kKwCurrentDate:
        case TokenType::kKwCurrentTime:
        case TokenType::kKwCurrentTimestamp:
        case TokenType::kKwLocaltime:
        case TokenType::kKwLocaltimestamp:
        case TokenType::kKwCurrentUser:
        case TokenType::kKwCurrentRole:
        case TokenType::kKwCurrentCatalog:
        case TokenType::kKwCurrentSchema:
        case TokenType::kKwCurrentPath:
            return parse_current_date_time(loc);
        case TokenType::kKwExtract:
            return parse_extract(loc);
        case TokenType::kKwNormalize:
            return parse_normalize(loc);
        case TokenType::kKwJsonExists:
            return parse_json(loc, JsonFunctionKind::kExists);
        case TokenType::kKwJsonValue:
            return parse_json(loc, JsonFunctionKind::kValue);
        case TokenType::kKwJsonQuery:
            return parse_json(loc, JsonFunctionKind::kQuery);
        case TokenType::kKwJsonObject:
            return parse_json(loc, JsonFunctionKind::kObject);
        case TokenType::kKwJsonArray:
            return parse_json(loc, JsonFunctionKind::kArray);
        case TokenType::kIdentifier: {
            const TokenType query_start = peek(2).type;
            const bool direct_query =
                query_start == TokenType::kKwSelect || query_start == TokenType::kKwWith ||
                query_start == TokenType::kKwValues ||
                (query_start == TokenType::kKwTable && peek(3).type != TokenType::kLParen);
            if (at_soft("unique") && peek(1).type == TokenType::kLParen && direct_query) {
                advance();
                expect(TokenType::kLParen, "'(' after UNIQUE");
                Query* query = parse_query();
                expect(TokenType::kRParen, "')' after UNIQUE subquery");
                return make<UniquePredicate>(loc, query);
            }
            return parse_named_primary(loc);
        }
        case TokenType::kQuotedIdentifier:
            return parse_named_primary(loc);
        default:
            if (at_name()) {
                return parse_named_primary(loc);
            }
            fail(token, "expected expression");
    }
}

bool Parser::looks_like_lambda() const {
    // At '(': checks for '(' name (',' name)* ')' '->'.
    uint32_t idx = pos_ + 1;
    if (tokens_[idx].type == TokenType::kRParen) {
        return tokens_[idx + 1].type == TokenType::kArrow;
    }
    const auto is_name = [&](uint32_t i) {
        return is_name_token(tokens_[i].type);
    };
    if (!is_name(idx)) {
        return false;
    }
    ++idx;
    while (tokens_[idx].type == TokenType::kComma) {
        if (!is_name(idx + 1)) {
            return false;
        }
        idx += 2;
    }
    return tokens_[idx].type == TokenType::kRParen && tokens_[idx + 1].type == TokenType::kArrow;
}

Expression* Parser::parse_paren(SourceLocation loc) {
    if (looks_like_lambda()) {
        advance(); // '('
        std::vector<NamePart> params;
        if (!at(TokenType::kRParen)) {
            params.push_back(parse_name_part());
            while (match(TokenType::kComma)) {
                params.push_back(parse_name_part());
            }
        }
        expect(TokenType::kRParen, "')' after lambda parameters");
        expect(TokenType::kArrow, "'->' after lambda parameters");
        return make<LambdaExpression>(loc, make_list(params), parse_expr());
    }
    if (is_query_start(1)) {
        advance();
        Query* query = parse_query();
        expect(TokenType::kRParen, "')' after subquery");
        return make<SubqueryExpression>(loc, query);
    }
    advance();
    Expression* expr = parse_expr();
    if (match(TokenType::kComma)) {
        std::vector<Expression*> items;
        items.push_back(expr);
        do {
            items.push_back(parse_expr());
        } while (match(TokenType::kComma));
        expect(TokenType::kRParen, "')' after row");
        return make<Row>(loc, make_list(items));
    }
    expect(TokenType::kRParen, "')' after expression");
    return expr;
}

Expression* Parser::parse_named_primary(SourceLocation loc) {
    // single-parameter lambda: x -> body
    if (at_name() && peek(1).type == TokenType::kArrow) {
        const NamePart param = parse_name_part();
        advance(); // '->'
        return make<LambdaExpression>(loc, make_list(std::vector<NamePart>{param}), parse_expr());
    }

    if (at(TokenType::kIdentifier) && (at_soft("running") || at_soft("final")) &&
        is_name_token(peek(1).type)) {
        const uint32_t saved = pos_;
        const ProcessingMode mode =
            at_soft("running") ? ProcessingMode::kRunning : ProcessingMode::kFinal;
        advance();
        const AstList<NamePart> name = parse_qualified_name();
        if (at(TokenType::kLParen)) {
            return parse_function_call(loc, name, mode);
        }
        pos_ = saved;
    }

    if (at(TokenType::kIdentifier)) {
        const std::string_view word = cur_text();
        if (iequals(word, "json") && peek(1).type == TokenType::kLParen) {
            const uint32_t saved = pos_;
            const size_t error_count = errors_.size();
            try {
                return parse_json_constructor(loc);
            } catch (const ParseAbort&) {
                pos_ = saved;
                errors_.resize(error_count);
            }
        }
        // TRY_CAST(x AS t)
        if (iequals(word, "try_cast") && peek(1).type == TokenType::kLParen) {
            advance();
            return parse_cast(loc, true);
        }
        // DOUBLE PRECISION 'x' is the two-word typed-literal spelling.
        if (iequals(word, "double") && peek(1).type == TokenType::kIdentifier &&
            iequals(peek(1).text(source_), "precision") && peek(2).type == TokenType::kString) {
            advance();
            advance();
            const Token& value_token = advance();
            return make<TypedLiteral>(loc, "DOUBLE PRECISION", value_token.text(source_));
        }
        // Any type name directly followed by a string literal is a typed
        // literal in Trino: DATE 'x', TIMESTAMP 'x', DECIMAL '1.0'.
        if (peek(1).type == TokenType::kString) {
            const Token& type_token = advance();
            const Token& value_token = advance();
            return make<TypedLiteral>(loc, type_token.text(source_), value_token.text(source_));
        }
        // ROW(a, b)
        if (iequals(word, "row") && peek(1).type == TokenType::kLParen) {
            advance();
            advance();
            std::vector<Expression*> items;
            if (!at(TokenType::kRParen)) {
                items.push_back(parse_expr());
                while (match(TokenType::kComma)) {
                    items.push_back(parse_expr());
                }
            }
            expect(TokenType::kRParen, "')' after ROW");
            return make<Row>(loc, make_list(items));
        }
        // Special forms that share the function-call shape but have their own
        // AST nodes. All are soft keywords in Trino.
        if (peek(1).type == TokenType::kLParen) {
            if (iequals(word, "trim")) {
                advance();
                return parse_trim(loc);
            }
            if (iequals(word, "substring")) {
                return parse_substring_special(loc, word);
            }
            if (iequals(word, "position")) {
                return parse_position_special(loc);
            }
            if (iequals(word, "overlay")) {
                return parse_overlay_special(loc);
            }
        }
    }

    const AstList<NamePart> parts = parse_qualified_name();
    if (match(TokenType::kDoubleColon)) {
        const NamePart method = parse_method_name();
        return make<StaticMethodCall>(loc, parts, method, parse_call_argument_list());
    }
    if (at(TokenType::kLParen)) {
        return parse_function_call(loc, parts);
    }
    if (parts.size == 1 && match_soft("over")) {
        auto* measure = make<MeasureExpression>(loc, parts[0]);
        if (at(TokenType::kLParen)) {
            measure->window = parse_window();
        } else {
            measure->window_ref = parse_name_part();
            measure->has_window_ref = true;
        }
        return measure;
    }
    Expression* expr = make<Identifier>(loc, parts[0].text, parts[0].quoted);
    for (uint32_t i = 1; i < parts.size; ++i) {
        expr = make<DereferenceExpression>(loc, expr, parts[i].text, parts[i].quoted);
    }
    return expr;
}

} // namespace pl::prism::syntax
