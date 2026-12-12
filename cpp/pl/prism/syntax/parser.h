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

#include <algorithm>
#include <limits>
#include <string>
#include <string_view>
#include <vector>

#include "cpp/pl/arena/arena.h"
#include "cpp/pl/prism/syntax/ast.h"
#include "cpp/pl/prism/syntax/token.h"

namespace pl::prism::syntax {

struct ParseError {
    uint32_t offset;
    uint32_t line;
    uint32_t column;
    std::string message;
};

struct ParseResult {
    Node* root = nullptr;
    std::vector<ParseError> errors;

    [[nodiscard]] bool ok() const { return errors.empty(); }
};

// ASCII case-insensitive comparison used for soft keywords and type names.
inline char ascii_lower(char c) {
    return (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : c;
}

inline bool iequals(std::string_view a, std::string_view b) {
    if (a.size() != b.size()) {
        return false;
    }
    for (size_t i = 0; i < a.size(); ++i) {
        if (ascii_lower(a[i]) != ascii_lower(b[i])) {
            return false;
        }
    }
    return true;
}

// Recursive-descent parser for Trino SQL (P0 scope: expressions + SELECT core
// including JOIN/CTE/window/UNNEST/subqueries/set operations).
//
// The AST is arena-allocated and stays valid as long as the Parser object and
// the source text are alive.
//
// A single Parser class parses the whole grammar because expressions and
// queries are mutually recursive (subqueries inside expressions, expressions
// inside queries). Member functions are spread across translation units by
// grammar domain, and the declaration sections below double as the index:
//
//   parser.cpp               token navigation, errors, helpers, names, entry
//   parser_expression.cpp    precedence chain and primary expressions
//   parser_special_form.cpp  TRIM/SUBSTRING/CASE/CAST/INTERVAL and type names
//   parser_function.cpp      function calls, FILTER/OVER, window specs
//   parser_query.cpp         query structure, set operations, sort items
//   parser_relation.cpp      joins and table primaries
//
// P1 extension seams (new files, no edits to existing ones):
//   parser_ddl.cpp, parser_dml.cpp, parser_session.cpp
// P2 extension seams:
//   parser_json.cpp, parser_match_recognize.cpp, parser_table_function.cpp
class Parser {
public:
    explicit Parser(std::string_view source);

    // Parses exactly one statement, optionally followed by semicolons.
    ParseResult parse_statement();

    // Parses a script into a Script node when it contains multiple statements.
    // Semicolons are recognized from lexer tokens, never from raw SQL text.
    // A missing semicolon is accepted only before an unambiguous statement
    // start; a single statement returns its original node type.
    ParseResult parse_script();

    // Parses a single expression; useful for tests and tooling.
    ParseResult parse_expression();

private:
    // Token navigation (parser.cpp).
    [[nodiscard]] const Token& cur() const { return tokens_[pos_]; }
    [[nodiscard]] const Token& peek(uint32_t n) const;
    const Token& advance();
    [[nodiscard]] bool at(TokenType type) const { return cur().type == type; }
    bool match(TokenType type);
    const Token& expect(TokenType type, const char* what);
    // Soft (non-reserved) keywords: matched as identifiers by text.
    [[nodiscard]] bool at_soft(std::string_view word) const;
    bool match_soft(std::string_view word);
    [[nodiscard]] bool at_name() const;
    [[nodiscard]] bool at_numeric_leading_name() const;
    [[nodiscard]] std::string_view cur_text() const;
    [[nodiscard]] SourceLocation loc_of(const Token& token) const;
    // True if a query follows after n tokens, including balanced nested query
    // parentheses but excluding expressions/relations that start with a subquery.
    [[nodiscard]] bool is_query_start(uint32_t n) const;
    [[nodiscard]] bool at_statement_start() const;
    Node* parse_statement_node();

    [[noreturn]] void fail(const Token& token, std::string message);

    // AST construction helpers (parser.cpp).
    template <typename T, typename... Args> T* make(SourceLocation loc, Args&&... args) {
        return arena_.template allocate_object<T>(loc, std::forward<Args>(args)...);
    }
    template <typename T> AstList<T> make_list(const std::vector<T>& items) {
        AstList<T> out;
        out.size = static_cast<uint32_t>(items.size());
        if (!items.empty()) {
            out.data = static_cast<T*>(arena_.allocate(sizeof(T) * items.size(), alignof(T)));
            std::copy(items.begin(), items.end(), out.data);
        }
        return out;
    }
    AstList<NamePart> single_name(std::string_view text);
    AstList<CallArgument*> make_positional_arguments(const std::vector<Expression*>& expressions);

    // Names (parser.cpp).
    NamePart parse_name_part();
    NamePart parse_method_name();
    AstList<NamePart> parse_qualified_name();

    // Expression precedence chain (parser_expression.cpp).
    Expression* parse_expr();
    Expression* parse_or();
    Expression* parse_and();
    Expression* parse_not();
    Expression* parse_predicate();
    // Parses one predicate suffix applied to `left` (comparison, quantified
    // comparison, IS ..., [NOT] BETWEEN/IN/LIKE/ILIKE, MATCH). `left` may be
    // nullptr when parsing a partial WHEN clause of a simple CASE; the
    // produced node then carries a null left operand. Returns nullptr when no
    // predicate follows.
    Expression* parse_predicate_tail(Expression* left);
    Expression* parse_concat();
    Expression* parse_bitwise_or();
    Expression* parse_bitwise_xor();
    Expression* parse_bitwise_and();
    Expression* parse_additive();
    Expression* parse_multiplicative();
    Expression* parse_unary();
    Expression* parse_postfix();
    Expression* parse_primary();
    Expression* parse_paren(SourceLocation loc);
    Expression* parse_named_primary(SourceLocation loc);
    [[nodiscard]] bool looks_like_lambda() const;

    // Special forms and type names (parser_special_form.cpp).
    Expression* parse_case(SourceLocation loc);
    Expression* parse_cast(SourceLocation loc, bool try_cast);
    Expression* parse_interval(SourceLocation loc);
    Expression* parse_trim(SourceLocation loc);
    Expression* parse_substring_special(SourceLocation loc, std::string_view word);
    Expression* parse_position_special(SourceLocation loc);
    Expression* parse_overlay_special(SourceLocation loc);
    Expression* parse_current_date_time(SourceLocation loc);
    Expression* parse_extract(SourceLocation loc);
    Expression* parse_normalize(SourceLocation loc);
    TypeName* parse_type();
    std::string_view parse_interval_unit();
    // Parses the UESCAPE 'c' suffix of a unicode string literal; validates
    // that the escape is exactly one allowed character and returns it.
    char parse_uescape_char();

    // SQL/JSON expressions (parser_json.cpp).
    Expression* parse_json(SourceLocation loc, JsonFunctionKind kind);
    Expression* parse_json_constructor(SourceLocation loc);
    JsonValueExpression* parse_json_value_expression();
    JsonPathInvocation* parse_json_path_invocation();
    JsonFormat parse_json_representation();
    JsonValueBehavior parse_json_value_behavior(Expression*& default_value);
    JsonQueryBehavior parse_json_query_behavior();
    std::string_view capture_canonical_tokens(uint32_t end);

    // Function calls and window specifications (parser_function.cpp).
    Expression* parse_function_call(SourceLocation loc,
                                    AstList<NamePart> name,
                                    ProcessingMode processing_mode = ProcessingMode::kNone);
    Expression* parse_listagg(SourceLocation loc);
    CallArgument* parse_call_argument();
    AstList<CallArgument*> parse_call_argument_list();
    Expression* finish_function_call(SourceLocation loc,
                                     AstList<NamePart> name,
                                     bool distinct,
                                     bool wildcard,
                                     AstList<CallArgument*> args,
                                     std::vector<SortItem*> order_by,
                                     ProcessingMode processing_mode = ProcessingMode::kNone);
    Window* parse_window();
    void parse_pattern_recognition(Window* window, bool window_mode = true);
    void parse_row_pattern();
    void parse_row_pattern_concatenation();
    void parse_row_pattern_primary();
    void parse_row_pattern_quantifier();
    [[nodiscard]] bool at_row_pattern_primary() const;
    Relation* parse_match_recognize(SourceLocation loc, Relation* input);
    WindowFrame* parse_frame();
    FrameBound parse_frame_bound();

    // Query structure (parser_query.cpp).
    Query* parse_query();
    Node* parse_explain();
    Node* parse_create_table();
    Node* parse_show();
    With* parse_with();
    InlineFunction* parse_inline_function();
    Node* parse_set_operation();
    Node* parse_intersect();
    Node* parse_query_term();
    Node* parse_query_specification();
    Node* parse_values();
    SelectItem* parse_select_item();
    Expression* parse_group_by_item();
    void parse_corresponding(bool& corresponding, std::vector<NamePart>& corresponding_by);
    SortItem* parse_sort_item();
    std::vector<SortItem*> parse_sort_list();

    // Relations (parser_relation.cpp).
    Relation* parse_relation();
    Relation* parse_relation_primary();
    Relation* parse_lateral_view(SourceLocation loc, Relation* input);
    Relation* parse_nearest(SourceLocation loc);
    Relation* maybe_alias(Relation* relation);
    Relation* parse_table_function(SourceLocation loc);
    Relation* parse_json_table(SourceLocation loc);
    TableFunctionArgument* parse_table_function_argument();
    JsonTableColumn* parse_json_table_column();
    void parse_json_table_specific_plan();
    void parse_json_table_default_plan();
    bool parse_json_table_plan_primary();

    struct ParseAbort {};

    std::string_view source_;
    std::vector<Token> tokens_;
    uint32_t pos_ = 0;
    Arena arena_;
    std::vector<ParseError> errors_;
    // Exact token position of the MATCH delimiter for the NEAREST parse
    // attempt in progress. Unlike a boolean scope, this cannot leak into
    // nested relations or subqueries and still permits MATCH predicates and
    // aliases elsewhere in the same statement.
    uint32_t nearest_match_delimiter_ = std::numeric_limits<uint32_t>::max();
};

} // namespace pl::prism::syntax
