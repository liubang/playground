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

// Parser core: token navigation, error handling, AST construction helpers,
// name parsing and the statement/expression entry points. Member functions
// are spread across translation units by grammar domain; parser.h lists the
// file layout and the P1/P2 extension seams.

#include "cpp/pl/prism/syntax/parser.h"

#include <utility>

#include "cpp/pl/prism/syntax/lexer.h"

namespace pl::prism::syntax {

Parser::Parser(std::string_view source) : source_(source) {
    Lexer lexer(source);
    for (;;) {
        Token token = lexer.next_token();
        const bool done = token.type == TokenType::kEof;
        tokens_.push_back(token);
        if (done) {
            break;
        }
    }
    for (const LexError& error : lexer.errors()) {
        errors_.push_back(ParseError{error.offset, error.line, error.column, error.message});
    }
}

ParseResult Parser::parse_statement() {
    if (!errors_.empty()) {
        return ParseResult{nullptr, std::move(errors_)};
    }
    try {
        Node* root = parse_statement_node();
        while (match(TokenType::kSemicolon)) {
        }
        if (!at(TokenType::kEof)) {
            fail(cur(), "unexpected token after end of statement");
        }
        return ParseResult{root, {}};
    } catch (const ParseAbort&) {
        return ParseResult{nullptr, std::move(errors_)};
    }
}

ParseResult Parser::parse_script() {
    if (!errors_.empty()) {
        return ParseResult{nullptr, std::move(errors_)};
    }
    try {
        std::vector<Node*> statements{parse_statement_node()};
        for (;;) {
            bool separated = false;
            while (match(TokenType::kSemicolon)) {
                separated = true;
            }
            if (at(TokenType::kEof)) {
                break;
            }
            if (!separated && !at_statement_start()) {
                fail(cur(), "unexpected token after end of statement");
            }
            statements.push_back(parse_statement_node());
        }
        Node* root = statements.front();
        if (statements.size() > 1) {
            root = make<Script>(root->location, make_list(statements));
        }
        return ParseResult{root, {}};
    } catch (const ParseAbort&) {
        return ParseResult{nullptr, std::move(errors_)};
    }
}

Node* Parser::parse_statement_node() {
    if (at(TokenType::kKwExplain)) {
        return parse_explain();
    }
    if (at(TokenType::kKwCreate) && peek(1).type == TokenType::kKwTable) {
        return parse_create_table();
    }
    if (at_soft("show")) {
        return parse_show();
    }
    return parse_query();
}

ParseResult Parser::parse_expression() {
    if (!errors_.empty()) {
        return ParseResult{nullptr, std::move(errors_)};
    }
    try {
        Expression* root = parse_expr();
        if (!at(TokenType::kEof)) {
            fail(cur(), "unexpected token after end of expression");
        }
        return ParseResult{root, {}};
    } catch (const ParseAbort&) {
        return ParseResult{nullptr, std::move(errors_)};
    }
}

// Token navigation.

const Token& Parser::peek(uint32_t n) const {
    size_t idx = static_cast<size_t>(pos_) + n;
    if (idx >= tokens_.size()) {
        idx = tokens_.size() - 1;
    }
    return tokens_[idx];
}

const Token& Parser::advance() {
    const Token& token = tokens_[pos_];
    if (pos_ + 1 < tokens_.size()) {
        ++pos_;
    }
    return token;
}

bool Parser::match(TokenType type) {
    if (at(type)) {
        advance();
        return true;
    }
    return false;
}

const Token& Parser::expect(TokenType type, const char* what) {
    if (!at(type)) {
        std::string message = "expected ";
        message += what;
        message += ", found '";
        message += cur().type == TokenType::kEof ? "end of input" : cur_text();
        message += "'";
        fail(cur(), std::move(message));
    }
    return advance();
}

bool Parser::at_soft(std::string_view word) const {
    return (cur().type == TokenType::kIdentifier || is_non_reserved_keyword(cur().type)) &&
           iequals(cur_text(), word);
}

bool Parser::match_soft(std::string_view word) {
    if (at_soft(word)) {
        advance();
        return true;
    }
    return false;
}

bool Parser::at_name() const {
    return is_name_token(cur().type);
}

std::string_view Parser::cur_text() const {
    return cur().text(source_);
}

SourceLocation Parser::loc_of(const Token& token) const {
    return SourceLocation{token.offset, token.line, token.column};
}

bool Parser::at_statement_start() const {
    if (at(TokenType::kKwExplain) || at_soft("show") ||
        (at(TokenType::kKwCreate) && peek(1).type == TokenType::kKwTable)) {
        return true;
    }
    return is_query_start(0);
}

bool Parser::is_query_start(uint32_t n) const {
    const size_t first = static_cast<size_t>(pos_) + n;
    size_t idx = first;
    while (idx < tokens_.size() && tokens_[idx].type == TokenType::kLParen) {
        ++idx;
    }
    if (idx >= tokens_.size()) {
        return false;
    }
    const TokenType type = tokens_[idx].type;
    const bool table_query =
        type == TokenType::kKwTable &&
        (idx + 1 >= tokens_.size() || tokens_[idx + 1].type != TokenType::kLParen);
    if (type != TokenType::kKwSelect && type != TokenType::kKwWith &&
        type != TokenType::kKwValues && !table_query) {
        return false;
    }
    if (tokens_[first].type != TokenType::kLParen) {
        return true;
    }

    // Distinguish a nested query from an expression/relation that starts with
    // a subquery. For example, ((SELECT ...) = 1) is an expression and
    // ((SELECT ...) a JOIN t ON ...) is a relation, while
    // ((SELECT ...) UNION ALL (SELECT ...)) is still a query.
    uint32_t depth = 0;
    for (size_t i = first; i < tokens_.size(); ++i) {
        if (tokens_[i].type == TokenType::kLParen) {
            ++depth;
        } else if (tokens_[i].type == TokenType::kRParen && --depth == 0) {
            if (i + 1 >= tokens_.size()) {
                return false;
            }
            const Token& next = tokens_[i + 1];
            return next.type == TokenType::kRParen || next.type == TokenType::kKwUnion ||
                   next.type == TokenType::kKwIntersect || next.type == TokenType::kKwExcept ||
                   next.type == TokenType::kKwOrder || next.type == TokenType::kKwLimit ||
                   iequals(next.text(source_), "offset") || iequals(next.text(source_), "fetch");
        }
    }
    // Keep malformed nested input on the query path so the parser reports the
    // missing parenthesis at the query boundary.
    return true;
}

void Parser::fail(const Token& token, std::string message) {
    errors_.push_back(ParseError{token.offset, token.line, token.column, std::move(message)});
    throw ParseAbort{};
}

AstList<NamePart> Parser::single_name(std::string_view text) {
    NamePart part{text, false};
    AstList<NamePart> out;
    out.size = 1;
    out.data = static_cast<NamePart*>(arena_.allocate(sizeof(NamePart), alignof(NamePart)));
    out.data[0] = part;
    return out;
}

AstList<CallArgument*> Parser::make_positional_arguments(
    const std::vector<Expression*>& expressions) {
    std::vector<CallArgument*> arguments;
    arguments.reserve(expressions.size());
    for (Expression* expression : expressions) {
        arguments.push_back(
            make<CallArgument>(expression->location, NamePart{}, false, expression));
    }
    return make_list(arguments);
}

// Names.

bool Parser::at_numeric_leading_name() const {
    const Token& token = cur();
    if (token.type != TokenType::kNumber || peek(1).type != TokenType::kIdentifier ||
        token.offset + token.length != peek(1).offset ||
        peek(1).text(source_).find_first_not_of('_') == std::string_view::npos) {
        return false;
    }
    std::string_view number = token.text(source_);
    if (!number.empty() && (number.back() == 'l' || number.back() == 'L' || number.back() == 'd' ||
                            number.back() == 'D')) {
        number.remove_suffix(1);
    }
    return number.find_first_not_of("0123456789_") == std::string_view::npos;
}

NamePart Parser::parse_name_part() {
    const Token& token = cur();
    if (at_name()) {
        advance();
        return NamePart{token.text(source_), token.type == TokenType::kQuotedIdentifier};
    }
    // Hive permits identifiers such as 1d_metric_value and 36_window in name
    // positions. The lexer quite correctly sees a number followed by an
    // identifier, so combine only adjacent tokens and only in name positions.
    if (at_numeric_leading_name()) {
        const uint32_t start = token.offset;
        advance();
        const Token suffix = advance();
        return NamePart{source_.substr(start, suffix.offset + suffix.length - start), false};
    }
    fail(token, "expected identifier");
}

NamePart Parser::parse_method_name() {
    const Token& token = cur();
    // Trino permits every keyword, not only non-reserved identifiers, in the
    // method-name position of receiver.method(...) and type::method(...).
    const bool keyword = token.type >= TokenType::kKwAlter && token.type <= TokenType::kKwWith;
    if (at_name() || keyword) {
        advance();
        return NamePart{token.text(source_), token.type == TokenType::kQuotedIdentifier};
    }
    fail(token, "expected method name");
}

AstList<NamePart> Parser::parse_qualified_name() {
    std::vector<NamePart> parts;
    parts.push_back(parse_name_part());
    while (match(TokenType::kDot)) {
        parts.push_back(parse_name_part());
    }
    return make_list(parts);
}

} // namespace pl::prism::syntax
