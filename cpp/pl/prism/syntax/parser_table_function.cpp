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

#include "cpp/pl/prism/syntax/parser.h"

namespace pl::prism::syntax {

std::string_view Parser::capture_canonical_tokens(uint32_t end) {
    std::string result;
    for (uint32_t i = pos_; i < end; ++i) {
        if (i != pos_) {
            result.push_back(' ');
        }
        result.append(tokens_[i].text(source_));
    }
    if (result.empty()) {
        return {};
    }
    auto* data = static_cast<char*>(arena_.allocate(result.size(), 1));
    std::copy(result.begin(), result.end(), data);
    return {data, result.size()};
}

Relation* Parser::parse_table_function(SourceLocation loc) {
    expect(TokenType::kLParen, "'(' after TABLE");
    const AstList<NamePart> name = parse_qualified_name();
    expect(TokenType::kLParen, "'(' after table function name");
    std::vector<TableFunctionArgument*> arguments;
    if (!at(TokenType::kRParen)) {
        do {
            arguments.push_back(parse_table_function_argument());
        } while (match(TokenType::kComma) && !at_soft("copartition"));
    }
    std::vector<AstList<QualifiedName>> copartitions;
    if (match_soft("copartition")) {
        if (!arguments.empty()) {
            const TableFunctionArgument* last = arguments.back();
            if (last->argument_kind == TableFunctionArgumentKind::kTable && !last->has_alias &&
                !last->has_partition_by && !last->has_empty_option && last->order_by.empty()) {
                fail(cur(),
                     "COPARTITION after an aliasable table argument is ambiguous; "
                     "use AS for an alias or reorder partitioned arguments");
            }
        }
        do {
            expect(TokenType::kLParen, "'(' after COPARTITION");
            std::vector<QualifiedName> group;
            do {
                group.push_back(QualifiedName{parse_qualified_name()});
            } while (match(TokenType::kComma));
            if (group.size() < 2) {
                fail(cur(), "COPARTITION requires at least two tables");
            }
            copartitions.push_back(make_list(group));
            expect(TokenType::kRParen, "')' after COPARTITION tables");
        } while (match(TokenType::kComma));
    }
    auto* result = make<TableFunction>(loc, name, make_list(arguments), false);
    result->copartitions = make_list(copartitions);
    expect(TokenType::kRParen, "')' after table function arguments");
    expect(TokenType::kRParen, "')' after TABLE function invocation");
    bool ordinality = false;
    if (match(TokenType::kKwWith)) {
        if (!match_soft("ordinality")) {
            fail(cur(), "expected ORDINALITY after WITH");
        }
        ordinality = true;
    }
    result->with_ordinality = ordinality;
    return result;
}

TableFunctionArgument* Parser::parse_table_function_argument() {
    auto* argument = make<TableFunctionArgument>(loc_of(cur()));
    if (at_name() && peek(1).type == TokenType::kFatArrow) {
        argument->name = parse_name_part();
        argument->has_name = true;
        advance();
    }
    if (at_soft("descriptor")) {
        advance();
        argument->argument_kind = TableFunctionArgumentKind::kDescriptor;
        expect(TokenType::kLParen, "'(' after DESCRIPTOR");
        std::vector<NamePart> names;
        std::vector<TypeName*> types;
        if (!at(TokenType::kRParen)) {
            do {
                names.push_back(parse_name_part());
                types.push_back(at(TokenType::kComma) || at(TokenType::kRParen) ? nullptr
                                                                                : parse_type());
            } while (match(TokenType::kComma));
        }
        expect(TokenType::kRParen, "')' after DESCRIPTOR");
        argument->descriptor_names = make_list(names);
        argument->descriptor_types = make_list(types);
        return argument;
    }
    if (match(TokenType::kKwTable)) {
        argument->argument_kind = TableFunctionArgumentKind::kTable;
        expect(TokenType::kLParen, "'(' after TABLE argument");
        const SourceLocation table_loc = loc_of(cur());
        if (is_query_start(0)) {
            argument->table = make<TableSubquery>(table_loc, parse_query());
        } else {
            argument->table = make<Table>(table_loc, parse_qualified_name());
        }
        expect(TokenType::kRParen, "')' after TABLE argument");
        if (match(TokenType::kKwAs) || (at_name() && !at_soft("partition") && !at_soft("prune") &&
                                        !at_soft("keep") && !at_soft("copartition"))) {
            argument->alias = parse_name_part();
            argument->has_alias = true;
            if (match(TokenType::kLParen)) {
                std::vector<NamePart> aliases;
                aliases.push_back(parse_name_part());
                while (match(TokenType::kComma)) {
                    aliases.push_back(parse_name_part());
                }
                expect(TokenType::kRParen, "')' after table argument column aliases");
                argument->column_aliases = make_list(aliases);
            }
        }
        if (match_soft("partition")) {
            expect(TokenType::kKwBy, "BY after PARTITION");
            std::vector<Expression*> partition;
            if (match(TokenType::kLParen)) {
                if (!at(TokenType::kRParen)) {
                    do {
                        partition.push_back(parse_expr());
                    } while (match(TokenType::kComma));
                }
                expect(TokenType::kRParen, "')' after PARTITION BY expressions");
            } else {
                partition.push_back(parse_expr());
            }
            argument->partition_by = make_list(partition);
            argument->has_partition_by = true;
        }
        if (at_soft("prune") || at_soft("keep")) {
            argument->prune_when_empty = at_soft("prune");
            argument->has_empty_option = true;
            advance();
            expect(TokenType::kKwWhen, "WHEN in empty-input option");
            if (!match_soft("empty")) {
                fail(cur(), "expected EMPTY after WHEN");
            }
        }
        if (match(TokenType::kKwOrder)) {
            expect(TokenType::kKwBy, "BY after ORDER");
            std::vector<SortItem*> order;
            if (match(TokenType::kLParen)) {
                order = parse_sort_list();
                expect(TokenType::kRParen, "')' after ORDER BY items");
            } else {
                // The unparenthesized Trino production contains exactly one
                // sortItem; a following comma starts the next PTF argument.
                order.push_back(parse_sort_item());
            }
            argument->order_by = make_list(order);
        }
        if (!argument->has_empty_option && (at_soft("prune") || at_soft("keep"))) {
            argument->prune_when_empty = at_soft("prune");
            argument->has_empty_option = true;
            advance();
            expect(TokenType::kKwWhen, "WHEN in empty-input option");
            if (!match_soft("empty")) {
                fail(cur(), "expected EMPTY after WHEN");
            }
        }
        return argument;
    }
    argument->expression = parse_expr();
    return argument;
}

Relation* Parser::parse_json_table(SourceLocation loc) {
    advance(); // JSON_TABLE
    expect(TokenType::kLParen, "'(' after JSON_TABLE");
    JsonPathInvocation* invocation = parse_json_path_invocation();
    // Normally the path invocation consumes the comma before its path. With
    // PASSING, it deliberately leaves the comma before COLUMNS unconsumed.
    match(TokenType::kComma);
    if (!match_soft("columns")) {
        fail(cur(), "expected COLUMNS in JSON_TABLE");
    }
    expect(TokenType::kLParen, "'(' after COLUMNS");
    std::vector<JsonTableColumn*> columns;
    do {
        columns.push_back(parse_json_table_column());
    } while (match(TokenType::kComma));
    expect(TokenType::kRParen, "')' after JSON_TABLE columns");
    auto* result = make<JsonTable>(loc, invocation, make_list(columns));
    if (match_soft("plan")) {
        result->has_plan = true;
        if (match_soft("default")) {
            result->plan_default = true;
            if (match(TokenType::kLParen)) {
                const uint32_t start = pos_;
                parse_json_table_default_plan();
                const uint32_t end = pos_;
                pos_ = start;
                result->plan = capture_canonical_tokens(end);
                pos_ = end;
                expect(TokenType::kRParen, "')' after default PLAN");
            }
        } else {
            expect(TokenType::kLParen, "'(' after PLAN");
            const uint32_t start = pos_;
            parse_json_table_specific_plan();
            const uint32_t end = pos_;
            pos_ = start;
            result->plan = capture_canonical_tokens(end);
            pos_ = end;
            expect(TokenType::kRParen, "')' after PLAN");
        }
    }
    if (at_soft("error") || at_soft("empty")) {
        const bool empty = match_soft("empty");
        if (!empty)
            advance();
        if (!match(TokenType::kKwOn) || !match_soft("error")) {
            fail(cur(), "expected ERROR or EMPTY ON ERROR");
        }
        result->error_on_error = !empty;
        result->empty_on_error = empty;
    }
    expect(TokenType::kRParen, "')' after JSON_TABLE");
    return result;
}

bool Parser::parse_json_table_plan_primary() {
    if (at_name()) {
        parse_name_part();
        return true;
    }
    if (match(TokenType::kLParen)) {
        parse_json_table_specific_plan();
        expect(TokenType::kRParen, "')' in JSON_TABLE PLAN");
        return false;
    }
    fail(cur(), "expected JSON table path name or parenthesized PLAN");
}

void Parser::parse_json_table_specific_plan() {
    const bool first_is_leaf = parse_json_table_plan_primary();
    if (at(TokenType::kKwOuter) || at(TokenType::kKwInner)) {
        if (!first_is_leaf) {
            fail(cur(), "OUTER/INNER JSON_TABLE PLAN must start with a path name");
        }
        advance();
        parse_json_table_plan_primary();
        return;
    }
    if (match(TokenType::kKwUnion)) {
        do {
            parse_json_table_plan_primary();
        } while (match(TokenType::kKwUnion));
        return;
    }
    if (match(TokenType::kKwCross)) {
        do {
            parse_json_table_plan_primary();
        } while (match(TokenType::kKwCross));
        return;
    }
    if (!first_is_leaf) {
        fail(cur(), "a grouped JSON_TABLE PLAN must be an operand of UNION, CROSS, OUTER or INNER");
    }
}

void Parser::parse_json_table_default_plan() {
    if (at(TokenType::kKwOuter) || at(TokenType::kKwInner)) {
        advance();
        if (match(TokenType::kComma) && !match(TokenType::kKwUnion) &&
            !match(TokenType::kKwCross)) {
            fail(cur(), "expected UNION or CROSS in default JSON_TABLE PLAN");
        }
        return;
    }
    if (match(TokenType::kKwUnion) || match(TokenType::kKwCross)) {
        if (match(TokenType::kComma)) {
            if (!at(TokenType::kKwOuter) && !at(TokenType::kKwInner)) {
                fail(cur(), "expected OUTER or INNER in default JSON_TABLE PLAN");
            }
            advance();
        }
        return;
    }
    fail(cur(), "expected OUTER, INNER, UNION or CROSS in default JSON_TABLE PLAN");
}

JsonTableColumn* Parser::parse_json_table_column() {
    const SourceLocation loc = loc_of(cur());
    if (match_soft("nested")) {
        auto* column = make<JsonTableColumn>(loc, JsonTableColumnKind::kNested);
        match_soft("path");
        const Token& path = expect(TokenType::kString, "JSON path string after NESTED");
        column->path = path.text(source_);
        column->has_path = true;
        if (match(TokenType::kKwAs)) {
            column->path_name = parse_name_part();
            column->has_path_name = true;
        }
        if (!match_soft("columns")) {
            fail(cur(), "expected COLUMNS after NESTED path");
        }
        expect(TokenType::kLParen, "'(' after nested COLUMNS");
        std::vector<JsonTableColumn*> children;
        do {
            children.push_back(parse_json_table_column());
        } while (match(TokenType::kComma));
        expect(TokenType::kRParen, "')' after nested columns");
        column->columns = make_list(children);
        return column;
    }

    auto* column = make<JsonTableColumn>(loc, JsonTableColumnKind::kRegular);
    column->name = parse_name_part();
    if (match(TokenType::kKwFor)) {
        if (!match_soft("ordinality")) {
            fail(cur(), "expected ORDINALITY after FOR");
        }
        column->column_kind = JsonTableColumnKind::kOrdinality;
        return column;
    }
    column->type = parse_type();
    if (at_soft("format")) {
        advance(); // FORMAT
        column->format = parse_json_representation();
        column->explicit_format = true;
    }
    if (match(TokenType::kKwExists)) {
        column->column_kind = JsonTableColumnKind::kExists;
    }
    if (match_soft("path")) {
        column->path = expect(TokenType::kString, "JSON path string").text(source_);
        column->has_path = true;
    }
    if (column->column_kind == JsonTableColumnKind::kExists) {
        if (at(TokenType::kKwTrue) || at(TokenType::kKwFalse) || at_soft("unknown") ||
            at_soft("error")) {
            column->has_exists_error = true;
            if (match(TokenType::kKwTrue)) {
                column->exists_error = JsonExistsBehavior::kTrue;
            } else if (match(TokenType::kKwFalse)) {
                column->exists_error = JsonExistsBehavior::kFalse;
            } else if (match_soft("unknown")) {
                column->exists_error = JsonExistsBehavior::kUnknown;
            } else {
                advance();
                column->exists_error = JsonExistsBehavior::kError;
            }
            expect(TokenType::kKwOn, "ON after JSON_EXISTS behavior");
            if (!match_soft("error")) {
                fail(cur(), "expected ERROR after ON");
            }
        }
        return column;
    }

    if (match_soft("without")) {
        column->wrapper = JsonWrapperBehavior::kWithout;
        column->has_wrapper = true;
        if (!match(TokenType::kKwArray) || !match_soft("wrapper")) {
            fail(cur(), "expected ARRAY WRAPPER");
        }
    } else if (match(TokenType::kKwWith)) {
        column->wrapper = JsonWrapperBehavior::kUnconditional;
        column->has_wrapper = true;
        match(TokenType::kKwArray);
        if (!match_soft("wrapper")) {
            fail(cur(), "expected WRAPPER after WITH");
        }
    } else if (at_soft("conditional") || at_soft("unconditional")) {
        column->wrapper = at_soft("conditional") ? JsonWrapperBehavior::kConditional
                                                 : JsonWrapperBehavior::kUnconditional;
        column->has_wrapper = true;
        advance();
        match(TokenType::kKwArray);
        if (!match_soft("wrapper")) {
            fail(cur(), "expected WRAPPER");
        }
    }
    if (at_soft("keep") || at_soft("omit")) {
        column->quotes = at_soft("keep") ? JsonQuotesBehavior::kKeep : JsonQuotesBehavior::kOmit;
        column->has_quotes = true;
        advance();
        if (!match_soft("quotes")) {
            fail(cur(), "expected QUOTES");
        }
        if (match(TokenType::kKwOn)) {
            if (!match_soft("scalar") || !match_soft("text_string")) {
                fail(cur(), "expected SCALAR TEXT_STRING after QUOTES ON");
            }
            column->quotes_on_scalar_text = true;
        }
    }
    if (at(TokenType::kKwNull) || at_soft("error") || at_soft("default") || at_soft("empty")) {
        if (match_soft("empty")) {
            if (match(TokenType::kKwArray)) {
                column->empty_query_behavior = JsonQueryBehavior::kEmptyArray;
            } else if (match_soft("object")) {
                column->empty_query_behavior = JsonQueryBehavior::kEmptyObject;
            } else {
                fail(cur(), "expected ARRAY or OBJECT after EMPTY");
            }
            expect(TokenType::kKwOn, "ON after EMPTY");
            if (!match_soft("empty")) {
                fail(cur(), "expected EMPTY after ON");
            }
        } else {
            column->empty_behavior = parse_json_value_behavior(column->empty_default);
            expect(TokenType::kKwOn, "ON after JSON column behavior");
            if (match_soft("empty")) {
                // NULL/ERROR/DEFAULT ON EMPTY
            } else if (match_soft("error")) {
                column->error_behavior = column->empty_behavior;
                column->error_default = column->empty_default;
                column->empty_behavior = JsonValueBehavior::kNull;
                column->empty_default = nullptr;
            } else {
                fail(cur(), "expected EMPTY or ERROR after ON");
            }
        }
    }
    if (at(TokenType::kKwNull) || at_soft("error") || at_soft("default") || at_soft("empty")) {
        if (match_soft("empty")) {
            if (match(TokenType::kKwArray)) {
                column->error_query_behavior = JsonQueryBehavior::kEmptyArray;
            } else if (match_soft("object")) {
                column->error_query_behavior = JsonQueryBehavior::kEmptyObject;
            } else {
                fail(cur(), "expected ARRAY or OBJECT after EMPTY");
            }
            expect(TokenType::kKwOn, "ON after EMPTY");
            if (!match_soft("error")) {
                fail(cur(), "expected ERROR after ON");
            }
        } else {
            column->error_behavior = parse_json_value_behavior(column->error_default);
            expect(TokenType::kKwOn, "ON after JSON column behavior");
            if (!match_soft("error")) {
                fail(cur(), "expected ERROR after ON");
            }
        }
    }
    return column;
}

} // namespace pl::prism::syntax
