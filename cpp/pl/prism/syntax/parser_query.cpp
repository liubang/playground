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

// Query structure: SELECT core, WITH, set operations, VALUES, EXPLAIN and
// sort items. Joins and table primaries live in parser_relation.cpp.

#include "cpp/pl/prism/syntax/parser.h"

namespace pl::prism::syntax {

Node* Parser::parse_create_table() {
    const SourceLocation loc = loc_of(advance()); // CREATE
    expect(TokenType::kKwTable, "TABLE after CREATE");
    bool if_not_exists = false;
    if (match_soft("if")) {
        expect(TokenType::kKwNot, "NOT after CREATE TABLE IF");
        expect(TokenType::kKwExists, "EXISTS after CREATE TABLE IF NOT");
        if_not_exists = true;
    }
    AstList<NamePart> name = parse_qualified_name();
    expect(TokenType::kKwAs, "AS in CREATE TABLE AS");
    Query* query = parse_query();
    return make<CreateTableAs>(loc, name, query, if_not_exists);
}

Node* Parser::parse_show() {
    const SourceLocation loc = loc_of(advance()); // SHOW
    ShowKind kind;
    if (match_soft("partitions")) {
        kind = ShowKind::kPartitions;
    } else if (match(TokenType::kKwCreate)) {
        expect(TokenType::kKwTable, "TABLE after SHOW CREATE");
        kind = ShowKind::kCreateTable;
    } else {
        fail(cur(), "expected PARTITIONS or CREATE TABLE after SHOW");
    }
    return make<ShowStatement>(loc, kind, parse_qualified_name());
}

Query* Parser::parse_query() {
    const SourceLocation loc = loc_of(cur());
    std::vector<QueryExtension*> extensions;
    // Trino's rootQueryWithSession and rootQuery productions are nested:
    //   WITH SESSION ... (WITH FUNCTION ...)? query
    // Keeping the blocks separate avoids accepting SESSION after FUNCTION or
    // mixing both extension kinds in one comma-separated list.
    if (at(TokenType::kKwWith) && iequals(peek(1).text(source_), "session")) {
        advance(); // WITH
        advance(); // SESSION
        do {
            const SourceLocation property_loc = loc_of(cur());
            AstList<NamePart> name = parse_qualified_name();
            expect(TokenType::kEq, "'=' in WITH SESSION property");
            extensions.push_back(make<SessionProperty>(property_loc, name, parse_expr()));
        } while (match(TokenType::kComma));
    }
    if (at(TokenType::kKwWith) && iequals(peek(1).text(source_), "function")) {
        advance(); // WITH
        do {
            extensions.push_back(parse_inline_function());
        } while (match(TokenType::kComma));
    }
    With* with = nullptr;
    if (at(TokenType::kKwWith)) {
        with = parse_with();
    }
    Node* body = parse_set_operation();

    std::vector<SortItem*> order_by;
    if (match(TokenType::kKwOrder)) {
        expect(TokenType::kKwBy, "BY after ORDER");
        order_by = parse_sort_list();
    }
    Expression* offset = nullptr;
    if (match_soft("offset")) {
        offset = parse_expr();
        match_soft("row");
        match_soft("rows");
    }
    Expression* limit = nullptr;
    Expression* fetch_first = nullptr;
    bool fetch_with_ties = false;
    if (match(TokenType::kKwLimit)) {
        if (!match_soft("all")) {
            limit = parse_expr();
            // Hive/MySQL accept LIMIT offset, count. Normalize it to the same
            // AST fields as OFFSET offset LIMIT count.
            if (at(TokenType::kComma)) {
                const Token comma = advance();
                if (offset != nullptr) {
                    fail(comma, "OFFSET clause specified twice");
                }
                offset = limit;
                limit = parse_expr();
            }
        }
        // MySQL/Presto also accept LIMIT count OFFSET offset. Store it in the
        // same AST fields as the standard OFFSET ... LIMIT ... spelling.
        if (at_soft("offset")) {
            const Token offset_token = advance();
            if (offset != nullptr) {
                fail(offset_token, "OFFSET clause specified twice");
            }
            offset = parse_expr();
            match_soft("row");
            match_soft("rows");
        }
    } else if (at_soft("fetch")) {
        advance();
        if (!match_soft("first") && !match_soft("next")) {
            fail(cur(), "expected FIRST or NEXT after FETCH");
        }
        if (at(TokenType::kNumber)) {
            fetch_first = parse_expr();
        }
        if (!match_soft("row") && !match_soft("rows")) {
            fail(cur(), "expected ROW or ROWS in FETCH clause");
        }
        if (match_soft("only")) {
            fetch_with_ties = false;
        } else if (match(TokenType::kKwWith)) {
            if (!match_soft("ties")) {
                fail(cur(), "expected TIES after WITH");
            }
            fetch_with_ties = true;
        } else {
            fail(cur(), "expected ONLY or WITH TIES in FETCH clause");
        }
    }
    auto* query = make<Query>(
        loc, with, body, make_list(order_by), offset, limit, fetch_first, fetch_with_ties);
    query->extensions = make_list(extensions);
    return query;
}

InlineFunction* Parser::parse_inline_function() {
    const SourceLocation loc = loc_of(cur());
    advance(); // FUNCTION
    auto* function = make<InlineFunction>(loc, parse_qualified_name());
    expect(TokenType::kLParen, "'(' after inline function name");
    std::vector<InlineFunctionParameter> parameters;
    if (!at(TokenType::kRParen)) {
        do {
            InlineFunctionParameter parameter;
            const bool multiword_type =
                at_soft("double") && iequals(peek(1).text(source_), "precision");
            const bool next_name = is_name_token(peek(1).type);
            if (at_name() && next_name && !multiword_type) {
                parameter.name = parse_name_part();
                parameter.has_name = true;
            }
            parameter.type = parse_type();
            parameters.push_back(parameter);
        } while (match(TokenType::kComma));
    }
    function->parameters = make_list(parameters);
    expect(TokenType::kRParen, "')' after inline function parameters");
    if (!match_soft("returns")) {
        fail(cur(), "expected RETURNS in inline function");
    }
    function->return_type = parse_type();

    std::vector<InlineFunctionProperty> properties;
    while (!at_soft("return")) {
        if (match_soft("language")) {
            function->language = parse_name_part();
            function->has_language = true;
        } else if (at_soft("deterministic") || at(TokenType::kKwNot)) {
            const bool negated = match(TokenType::kKwNot);
            if (!match_soft("deterministic")) {
                fail(cur(), "expected DETERMINISTIC");
            }
            function->deterministic = negated ? 0 : 1;
        } else if (match_soft("returns")) {
            if (!match(TokenType::kKwNull) || !match(TokenType::kKwOn) ||
                !match(TokenType::kKwNull) || !match_soft("input")) {
                fail(cur(), "expected RETURNS NULL ON NULL INPUT");
            }
            function->null_input = NullInputBehavior::kReturnsNull;
        } else if (match_soft("called")) {
            if (!match(TokenType::kKwOn) || !match(TokenType::kKwNull) || !match_soft("input")) {
                fail(cur(), "expected CALLED ON NULL INPUT");
            }
            function->null_input = NullInputBehavior::kCalled;
        } else if (match_soft("security")) {
            if (match_soft("definer")) {
                function->security = FunctionSecurity::kDefiner;
            } else if (match_soft("invoker")) {
                function->security = FunctionSecurity::kInvoker;
            } else {
                fail(cur(), "expected DEFINER or INVOKER");
            }
        } else if (match_soft("comment")) {
            function->comment = expect(TokenType::kString, "function comment string").text(source_);
            function->has_comment = true;
        } else if (match(TokenType::kKwWith)) {
            expect(TokenType::kLParen, "'(' after inline function WITH");
            do {
                AstList<NamePart> name = parse_qualified_name();
                expect(TokenType::kEq, "'=' in inline function property");
                properties.push_back(InlineFunctionProperty{name, parse_expr()});
            } while (match(TokenType::kComma));
            expect(TokenType::kRParen, "')' after inline function properties");
        } else {
            fail(cur(), "expected routine characteristic or RETURN in inline function");
        }
    }
    function->properties = make_list(properties);
    advance(); // RETURN
    function->return_expression = parse_expr();
    return function;
}

With* Parser::parse_with() {
    const SourceLocation loc = loc_of(advance()); // WITH
    const bool recursive = match(TokenType::kKwRecursive);
    std::vector<WithQuery*> queries;
    do {
        const SourceLocation query_loc = loc_of(cur());
        const NamePart name = parse_name_part();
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
        expect(TokenType::kKwAs, "AS in WITH query");
        expect(TokenType::kLParen, "'(' after AS in WITH query");
        Query* query = parse_query();
        expect(TokenType::kRParen, "')' after WITH query");
        queries.push_back(make<WithQuery>(query_loc, name, make_list(columns), query));
    } while (match(TokenType::kComma));
    return make<With>(loc, recursive, make_list(queries));
}

Node* Parser::parse_explain() {
    const SourceLocation loc = loc_of(advance()); // EXPLAIN
    const bool analyze = match(TokenType::kKwAnalyze);
    const bool verbose = match_soft("verbose");
    std::vector<ExplainOption> options;
    if (match(TokenType::kLParen)) {
        do {
            const NamePart name = parse_name_part();
            const NamePart value = parse_name_part();
            options.push_back(ExplainOption{name, value});
        } while (match(TokenType::kComma));
        expect(TokenType::kRParen, "')' after EXPLAIN options");
    }
    // P0 scope: the explained statement is a query; DDL statements land in P1.
    Node* statement = parse_query();
    return make<Explain>(loc, analyze, verbose, make_list(options), statement);
}

Node* Parser::parse_set_operation() {
    Node* left = parse_intersect();
    while (at(TokenType::kKwUnion) || at(TokenType::kKwExcept)) {
        const SetOp op = at(TokenType::kKwUnion) ? SetOp::kUnion : SetOp::kExcept;
        const SourceLocation loc = loc_of(advance());
        const bool all = match_soft("all");
        if (!all) {
            match(TokenType::kKwDistinct);
        }
        bool corresponding = false;
        std::vector<NamePart> corresponding_by;
        parse_corresponding(corresponding, corresponding_by);
        left = make<SetOperation>(
            loc, op, left, parse_intersect(), all, corresponding, make_list(corresponding_by));
    }
    return left;
}

void Parser::parse_corresponding(bool& corresponding, std::vector<NamePart>& corresponding_by) {
    if (!at_soft("corresponding")) {
        return;
    }
    advance();
    corresponding = true;
    if (match(TokenType::kKwBy)) {
        expect(TokenType::kLParen, "'(' after BY");
        corresponding_by.push_back(parse_name_part());
        while (match(TokenType::kComma)) {
            corresponding_by.push_back(parse_name_part());
        }
        expect(TokenType::kRParen, "')' after BY");
    }
}

Node* Parser::parse_intersect() {
    Node* left = parse_query_term();
    while (at(TokenType::kKwIntersect)) {
        const SourceLocation loc = loc_of(advance());
        const bool all = match_soft("all");
        if (!all) {
            match(TokenType::kKwDistinct);
        }
        bool corresponding = false;
        std::vector<NamePart> corresponding_by;
        parse_corresponding(corresponding, corresponding_by);
        left = make<SetOperation>(loc,
                                  SetOp::kIntersect,
                                  left,
                                  parse_query_term(),
                                  all,
                                  corresponding,
                                  make_list(corresponding_by));
    }
    return left;
}

Node* Parser::parse_query_term() {
    if (at(TokenType::kLParen) && is_query_start(1)) {
        advance();
        Node* query = parse_query();
        expect(TokenType::kRParen, "')' after parenthesized query");
        return query;
    }
    if (at(TokenType::kKwSelect)) {
        return parse_query_specification();
    }
    if (at(TokenType::kKwValues)) {
        return parse_values();
    }
    if (at(TokenType::kKwTable)) {
        const SourceLocation loc = loc_of(advance());
        return make<Table>(loc, parse_qualified_name());
    }
    fail(cur(), "expected SELECT, VALUES or TABLE");
}

Node* Parser::parse_query_specification() {
    const SourceLocation loc = loc_of(advance()); // SELECT
    bool distinct = false;
    // ALL is a soft keyword: a set quantifier only when a select item
    // follows, otherwise an identifier (SELECT ALL, SOME, ANY FROM t).
    if (at_soft("all") && peek(1).type != TokenType::kComma && peek(1).type != TokenType::kKwFrom &&
        peek(1).type != TokenType::kEof && peek(1).type != TokenType::kSemicolon) {
        advance();
    } else {
        distinct = match(TokenType::kKwDistinct);
    }

    std::vector<SelectItem*> items;
    items.push_back(parse_select_item());
    while (match(TokenType::kComma)) {
        items.push_back(parse_select_item());
    }

    std::vector<Relation*> from;
    if (match(TokenType::kKwFrom)) {
        from.push_back(parse_relation());
        while (match(TokenType::kComma)) {
            from.push_back(parse_relation());
        }
    }
    Expression* where = nullptr;
    if (match(TokenType::kKwWhere)) {
        where = parse_expr();
    }
    std::vector<Expression*> group_by;
    bool group_by_distinct = false;
    if (match(TokenType::kKwGroup)) {
        expect(TokenType::kKwBy, "BY after GROUP");
        if (match(TokenType::kKwDistinct)) {
            group_by_distinct = true;
        } else if (at_soft("all")) {
            // ALL quantifies the grouping sets only when a grouping element
            // follows; otherwise it is an ordinary column name.
            const Token& next = peek(1);
            const std::string_view text =
                next.type == TokenType::kIdentifier ? next.text(source_) : std::string_view{};
            const bool element_follows =
                next.type != TokenType::kComma && next.type != TokenType::kEof &&
                next.type != TokenType::kSemicolon && next.type != TokenType::kRParen &&
                next.type != TokenType::kKwHaving && next.type != TokenType::kKwOrder &&
                next.type != TokenType::kKwLimit && next.type != TokenType::kKwUnion &&
                next.type != TokenType::kKwIntersect && next.type != TokenType::kKwExcept &&
                !iequals(text, "offset") && !iequals(text, "fetch") && !iequals(text, "window");
            if (element_follows) {
                advance();
            }
        }
        group_by.push_back(parse_group_by_item());
        while (match(TokenType::kComma)) {
            group_by.push_back(parse_group_by_item());
        }
        // Hive allows GROUPING SETS after the ordinary grouping keys without
        // a separating comma: GROUP BY a, b GROUPING SETS ((a, b), (a)).
        if (at(TokenType::kKwGrouping) && peek(1).type == TokenType::kIdentifier &&
            iequals(peek(1).text(source_), "sets")) {
            group_by.push_back(parse_group_by_item());
        }
        if (match(TokenType::kKwWith)) {
            // Hive's suffix form applies ROLLUP/CUBE to the complete grouping
            // list. WITH ROLLUP is not ROLLUP(a, b): it generates the prefixes
            // (a, b), (a), (), whereas ROLLUP(a, b) also generates (b).
            const Token modifier = advance();
            if (modifier.type != TokenType::kKwRollup && modifier.type != TokenType::kKwCube) {
                fail(modifier, "expected ROLLUP or CUBE after GROUP BY ... WITH");
            }
            const SourceLocation modifier_loc = loc_of(modifier);
            if (modifier.type == TokenType::kKwCube) {
                Expression* cube = make<FunctionCall>(modifier_loc,
                                                      single_name("CUBE"),
                                                      false,
                                                      false,
                                                      make_positional_arguments(group_by),
                                                      nullptr,
                                                      AstList<SortItem*>{},
                                                      nullptr,
                                                      NamePart{},
                                                      false);
                group_by = {cube};
            } else {
                std::vector<Expression*> sets;
                for (size_t size = group_by.size();; --size) {
                    const std::vector<Expression*> prefix(
                        group_by.begin(),
                        group_by.begin() +
                            static_cast<std::vector<Expression*>::difference_type>(size));
                    sets.push_back(make<Row>(modifier_loc, make_list(prefix)));
                    if (size == 0) {
                        break;
                    }
                }
                Expression* grouping_sets = make<FunctionCall>(modifier_loc,
                                                               single_name("GROUPING SETS"),
                                                               false,
                                                               false,
                                                               make_positional_arguments(sets),
                                                               nullptr,
                                                               AstList<SortItem*>{},
                                                               nullptr,
                                                               NamePart{},
                                                               false);
                group_by = {grouping_sets};
            }
        }
    }
    Expression* having = nullptr;
    if (match(TokenType::kKwHaving)) {
        having = parse_expr();
    }
    std::vector<WindowDefinition*> window_definitions;
    if (at_soft("window")) {
        advance();
        do {
            const SourceLocation window_loc = loc_of(cur());
            const NamePart name = parse_name_part();
            expect(TokenType::kKwAs, "AS in WINDOW clause");
            Window* window = parse_window();
            window_definitions.push_back(make<WindowDefinition>(window_loc, name, window));
        } while (match(TokenType::kComma));
    }
    return make<QuerySpecification>(loc,
                                    distinct,
                                    make_list(items),
                                    make_list(from),
                                    where,
                                    having,
                                    make_list(group_by),
                                    group_by_distinct,
                                    make_list(window_definitions));
}

Node* Parser::parse_values() {
    const SourceLocation loc = loc_of(advance()); // VALUES
    std::vector<Expression*> rows;
    do {
        if (at(TokenType::kLParen)) {
            const SourceLocation row_loc = loc_of(advance());
            std::vector<Expression*> items;
            if (!at(TokenType::kRParen)) {
                items.push_back(parse_expr());
                while (match(TokenType::kComma)) {
                    items.push_back(parse_expr());
                }
            }
            expect(TokenType::kRParen, "')' after VALUES row");
            rows.push_back(make<Row>(row_loc, make_list(items)));
        } else {
            rows.push_back(parse_expr());
        }
    } while (match(TokenType::kComma));
    return make<Values>(loc, make_list(rows));
}

SelectItem* Parser::parse_select_item() {
    const SourceLocation loc = loc_of(cur());
    if (match(TokenType::kStar)) {
        return make<AllColumns>(loc, AstList<NamePart>{}, nullptr, AstList<NamePart>{});
    }
    // prefix.* — only when a name chain is directly followed by '.' '*'
    if (at_name()) {
        const uint32_t saved = pos_;
        std::vector<NamePart> parts;
        parts.push_back(parse_name_part());
        bool prefixed_star = false;
        while (at(TokenType::kDot)) {
            if (peek(1).type == TokenType::kStar) {
                advance(); // '.'
                advance(); // '*'
                prefixed_star = true;
                break;
            }
            advance(); // '.'
            if (!at_name()) {
                break;
            }
            parts.push_back(parse_name_part());
        }
        if (prefixed_star) {
            return make<AllColumns>(loc, make_list(parts), nullptr, AstList<NamePart>{});
        }
        pos_ = saved;
    }

    Expression* expr = parse_expr();
    // (expression).* — the target must be a primary-level expression so that
    // `SELECT 1 + A.*` stays a syntax error, matching Trino.
    if (at(TokenType::kDot) && peek(1).type == TokenType::kStar &&
        (expr->kind == NodeKind::kRow || expr->kind == NodeKind::kIdentifier ||
         expr->kind == NodeKind::kDereference || expr->kind == NodeKind::kSubqueryExpression)) {
        advance(); // '.'
        advance(); // '*'
        std::vector<NamePart> aliases;
        if (match(TokenType::kKwAs)) {
            expect(TokenType::kLParen, "'(' after AS");
            aliases.push_back(parse_name_part());
            while (match(TokenType::kComma)) {
                aliases.push_back(parse_name_part());
            }
            expect(TokenType::kRParen, "')' after column aliases");
        }
        return make<AllColumns>(loc, AstList<NamePart>{}, expr, make_list(aliases));
    }

    NamePart alias{};
    bool has_alias = false;
    if (match(TokenType::kKwAs)) {
        if (at(TokenType::kLParen) && expr->kind == NodeKind::kFunctionCall) {
            advance();
            std::vector<NamePart> aliases;
            aliases.push_back(parse_name_part());
            while (match(TokenType::kComma)) {
                aliases.push_back(parse_name_part());
            }
            expect(TokenType::kRParen, "')' after UDTF column aliases");
            return make<SingleColumn>(loc, expr, NamePart{}, false, make_list(aliases));
        }
        alias = parse_name_part();
        has_alias = true;
    } else if ((at_name() || at_numeric_leading_name()) && !at_soft("offset") &&
               !at_soft("fetch") && !at_soft("limit") &&
               !(at_soft("window") && peek(2).type == TokenType::kKwAs)) {
        alias = parse_name_part();
        has_alias = true;
    }
    return make<SingleColumn>(loc, expr, alias, has_alias);
}

Expression* Parser::parse_group_by_item() {
    // GROUP BY AUTO derives the grouping sets from the select items.
    if (at_soft("auto")) {
        const SourceLocation loc = loc_of(advance());
        return make<GroupingAuto>(loc);
    }
    // GROUP BY () is a single empty grouping set.
    if (at(TokenType::kLParen) && peek(1).type == TokenType::kRParen) {
        const SourceLocation loc = loc_of(advance());
        advance();
        return make<Row>(loc, AstList<Expression*>{});
    }
    if (at(TokenType::kKwGrouping) && peek(1).type == TokenType::kIdentifier &&
        iequals(peek(1).text(source_), "sets")) {
        const SourceLocation loc = loc_of(advance());
        advance(); // sets
        expect(TokenType::kLParen, "'(' after GROUPING SETS");
        std::vector<Expression*> sets;
        do {
            if (at(TokenType::kLParen)) {
                const SourceLocation set_loc = loc_of(advance());
                std::vector<Expression*> items;
                if (!at(TokenType::kRParen)) {
                    items.push_back(parse_expr());
                    while (match(TokenType::kComma)) {
                        items.push_back(parse_expr());
                    }
                }
                expect(TokenType::kRParen, "')' in GROUPING SETS");
                sets.push_back(make<Row>(set_loc, make_list(items)));
            } else {
                sets.push_back(parse_expr());
            }
        } while (match(TokenType::kComma));
        expect(TokenType::kRParen, "')' after GROUPING SETS");
        return make<FunctionCall>(loc,
                                  single_name("GROUPING SETS"),
                                  false,
                                  false,
                                  make_positional_arguments(sets),
                                  nullptr,
                                  AstList<SortItem*>{},
                                  nullptr,
                                  NamePart{},
                                  false);
    }
    if (at(TokenType::kKwCube) || at(TokenType::kKwRollup)) {
        const Token& token = advance();
        const SourceLocation loc = loc_of(token);
        expect(TokenType::kLParen, "'(' after CUBE/ROLLUP");
        std::vector<Expression*> args;
        if (!at(TokenType::kRParen)) {
            args.push_back(parse_expr());
            while (match(TokenType::kComma)) {
                args.push_back(parse_expr());
            }
        }
        expect(TokenType::kRParen, "')' after CUBE/ROLLUP");
        return make<FunctionCall>(loc,
                                  single_name(token.text(source_)),
                                  false,
                                  false,
                                  make_positional_arguments(args),
                                  nullptr,
                                  AstList<SortItem*>{},
                                  nullptr,
                                  NamePart{},
                                  false);
    }
    return parse_expr();
}

SortItem* Parser::parse_sort_item() {
    const SourceLocation loc = loc_of(cur());
    Expression* key = parse_expr();
    Ordering ordering = Ordering::kUnspecified;
    if (match_soft("asc")) {
        ordering = Ordering::kAsc;
    } else if (match_soft("desc")) {
        ordering = Ordering::kDesc;
    }
    NullOrdering null_ordering = NullOrdering::kUnspecified;
    if (at_soft("nulls")) {
        advance();
        if (match_soft("first")) {
            null_ordering = NullOrdering::kFirst;
        } else if (match_soft("last")) {
            null_ordering = NullOrdering::kLast;
        } else {
            fail(cur(), "expected FIRST or LAST after NULLS");
        }
    }
    return make<SortItem>(loc, key, ordering, null_ordering);
}

std::vector<SortItem*> Parser::parse_sort_list() {
    std::vector<SortItem*> items;
    do {
        items.push_back(parse_sort_item());
    } while (match(TokenType::kComma));
    return items;
}

} // namespace pl::prism::syntax
