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

#include <vector>

#include "cpp/pl/prism/syntax/parser.h"

namespace pl::prism::syntax {

JsonFormat Parser::parse_json_representation() {
    if (!match_soft("json")) {
        fail(cur(), "expected JSON in JSON representation");
    }
    if (!match_soft("encoding")) {
        return JsonFormat::kJson;
    }
    if (match_soft("utf8")) {
        return JsonFormat::kUtf8;
    }
    if (match_soft("utf16")) {
        return JsonFormat::kUtf16;
    }
    if (match_soft("utf32")) {
        return JsonFormat::kUtf32;
    }
    fail(cur(), "expected UTF8, UTF16 or UTF32 after ENCODING");
}

JsonValueExpression* Parser::parse_json_value_expression() {
    const SourceLocation loc = loc_of(cur());
    auto* value = make<JsonValueExpression>(loc, parse_expr());
    if (match_soft("format")) {
        value->explicit_format = true;
        value->format = parse_json_representation();
    }
    return value;
}

JsonPathInvocation* Parser::parse_json_path_invocation() {
    const SourceLocation loc = loc_of(cur());
    JsonValueExpression* input = parse_json_value_expression();
    expect(TokenType::kComma, "',' before JSON path");
    if (!at(TokenType::kString)) {
        fail(cur(), "expected JSON path string literal");
    }
    const std::string_view path = advance().text(source_);
    auto* invocation = make<JsonPathInvocation>(loc, input, path);
    if (match(TokenType::kKwAs)) {
        invocation->path_name = parse_name_part();
        invocation->has_path_name = true;
    }
    std::vector<JsonPathParameter*> parameters;
    if (match_soft("passing")) {
        do {
            const SourceLocation parameter_loc = loc_of(cur());
            JsonValueExpression* value = parse_json_value_expression();
            expect(TokenType::kKwAs, "AS in JSON PASSING argument");
            const NamePart name = parse_name_part();
            parameters.push_back(make<JsonPathParameter>(parameter_loc, value, name));
            if (at(TokenType::kComma) && peek(1).type == TokenType::kIdentifier &&
                iequals(peek(1).text(source_), "columns")) {
                break;
            }
        } while (match(TokenType::kComma));
    }
    invocation->parameters = make_list(parameters);
    return invocation;
}

JsonValueBehavior Parser::parse_json_value_behavior(Expression*& default_value) {
    default_value = nullptr;
    if (match_soft("error")) {
        return JsonValueBehavior::kError;
    }
    if (match(TokenType::kKwNull)) {
        return JsonValueBehavior::kNull;
    }
    if (match_soft("default")) {
        default_value = parse_expr();
        return JsonValueBehavior::kDefault;
    }
    fail(cur(), "expected ERROR, NULL or DEFAULT in JSON behavior");
}

JsonQueryBehavior Parser::parse_json_query_behavior() {
    if (match_soft("error")) {
        return JsonQueryBehavior::kError;
    }
    if (match(TokenType::kKwNull)) {
        return JsonQueryBehavior::kNull;
    }
    if (match_soft("empty")) {
        if (match(TokenType::kKwArray)) {
            return JsonQueryBehavior::kEmptyArray;
        }
        if (match_soft("object")) {
            return JsonQueryBehavior::kEmptyObject;
        }
        fail(cur(), "expected ARRAY or OBJECT after EMPTY");
    }
    fail(cur(), "expected ERROR, NULL, EMPTY ARRAY or EMPTY OBJECT");
}

Expression* Parser::parse_json_constructor(SourceLocation loc) {
    advance(); // JSON
    expect(TokenType::kLParen, "'(' after JSON");
    auto* result = make<JsonExpression>(loc, JsonFunctionKind::kConstructor);
    result->input = parse_json_value_expression();
    expect(TokenType::kRParen, "')' after JSON constructor");
    // These suffixes belong to an ordinary function call named json, not to
    // the SQL/JSON constructor. The caller backtracks and reparses it.
    if (at_soft("filter") || at_soft("over") || at_soft("ignore") || at_soft("respect")) {
        fail(cur(), "JSON constructor cannot have function-call suffixes");
    }
    return result;
}

Expression* Parser::parse_json(SourceLocation loc, JsonFunctionKind kind) {
    advance(); // JSON_EXISTS / JSON_VALUE / JSON_QUERY / JSON_OBJECT / JSON_ARRAY
    expect(TokenType::kLParen, "'(' after JSON function");
    auto* result = make<JsonExpression>(loc, kind);

    if (kind == JsonFunctionKind::kExists || kind == JsonFunctionKind::kValue ||
        kind == JsonFunctionKind::kQuery) {
        result->invocation = parse_json_path_invocation();
    }

    switch (kind) {
        case JsonFunctionKind::kExists:
            if (!at(TokenType::kRParen)) {
                if (match(TokenType::kKwTrue)) {
                    result->exists_error = JsonExistsBehavior::kTrue;
                } else if (match(TokenType::kKwFalse)) {
                    result->exists_error = JsonExistsBehavior::kFalse;
                } else if (match_soft("unknown")) {
                    result->exists_error = JsonExistsBehavior::kUnknown;
                } else if (match_soft("error")) {
                    result->exists_error = JsonExistsBehavior::kError;
                } else {
                    fail(cur(), "expected TRUE, FALSE, UNKNOWN or ERROR ON ERROR");
                }
                expect(TokenType::kKwOn, "ON before ERROR");
                if (!match_soft("error")) {
                    fail(cur(), "expected ERROR after ON");
                }
            }
            break;
        case JsonFunctionKind::kValue:
            if (match_soft("returning")) {
                result->returning = parse_type();
            }
            if (!at(TokenType::kRParen)) {
                result->empty_value_behavior = parse_json_value_behavior(result->empty_default);
                expect(TokenType::kKwOn, "ON before EMPTY");
                if (!match_soft("empty")) {
                    fail(cur(), "expected EMPTY after ON");
                }
            }
            if (!at(TokenType::kRParen)) {
                result->error_value_behavior = parse_json_value_behavior(result->error_default);
                expect(TokenType::kKwOn, "ON before ERROR");
                if (!match_soft("error")) {
                    fail(cur(), "expected ERROR after ON");
                }
            }
            break;
        case JsonFunctionKind::kQuery:
            if (match_soft("returning")) {
                result->returning = parse_type();
                if (match_soft("format")) {
                    result->has_output_format = true;
                    result->output_format = parse_json_representation();
                }
            }
            if (at(TokenType::kKwWith) || at_soft("without")) {
                result->explicit_wrapper = true;
                if (match(TokenType::kKwWith)) {
                    if (match_soft("conditional")) {
                        result->wrapper = JsonWrapperBehavior::kConditional;
                    } else {
                        match_soft("unconditional");
                        result->wrapper = JsonWrapperBehavior::kUnconditional;
                    }
                } else {
                    advance(); // WITHOUT
                    result->wrapper = JsonWrapperBehavior::kWithout;
                }
                match(TokenType::kKwArray);
                if (!match_soft("wrapper")) {
                    fail(cur(), "expected WRAPPER");
                }
            }
            if (match_soft("keep")) {
                result->has_quotes = true;
                result->quotes = JsonQuotesBehavior::kKeep;
            } else if (match_soft("omit")) {
                result->has_quotes = true;
                result->quotes = JsonQuotesBehavior::kOmit;
            }
            if (result->has_quotes) {
                if (!match_soft("quotes")) {
                    fail(cur(), "expected QUOTES");
                }
                if (match(TokenType::kKwOn)) {
                    if (!match_soft("scalar") || !match_soft("string")) {
                        fail(cur(), "expected SCALAR STRING after ON");
                    }
                }
            }
            if (!at(TokenType::kRParen)) {
                result->empty_query_behavior = parse_json_query_behavior();
                expect(TokenType::kKwOn, "ON before EMPTY");
                if (!match_soft("empty")) {
                    fail(cur(), "expected EMPTY after ON");
                }
            }
            if (!at(TokenType::kRParen)) {
                result->error_query_behavior = parse_json_query_behavior();
                expect(TokenType::kKwOn, "ON before ERROR");
                if (!match_soft("error")) {
                    fail(cur(), "expected ERROR after ON");
                }
            }
            break;
        case JsonFunctionKind::kObject:
        case JsonFunctionKind::kArray: {
            result->null_on_null = kind == JsonFunctionKind::kObject;
            std::vector<JsonMember*> members;
            if (!at(TokenType::kRParen) && !at_soft("returning")) {
                do {
                    const SourceLocation member_loc = loc_of(cur());
                    if (kind == JsonFunctionKind::kArray) {
                        members.push_back(
                            make<JsonMember>(member_loc, nullptr, parse_json_value_expression()));
                        continue;
                    }
                    Expression* key = nullptr;
                    if (at_soft("key") && peek(1).type != TokenType::kColon) {
                        advance();
                        key = parse_expr();
                    } else {
                        key = parse_expr();
                        if (match(TokenType::kColon)) {
                            members.push_back(
                                make<JsonMember>(member_loc, key, parse_json_value_expression()));
                            continue;
                        }
                    }
                    if (!match_soft("value")) {
                        fail(cur(), "expected VALUE or ':' in JSON_OBJECT member");
                    }
                    members.push_back(
                        make<JsonMember>(member_loc, key, parse_json_value_expression()));
                } while (match(TokenType::kComma));
            }
            result->members = make_list(members);
            if (match(TokenType::kKwNull)) {
                expect(TokenType::kKwOn, "ON after NULL");
                expect(TokenType::kKwNull, "NULL after ON");
                result->null_on_null = true;
                result->explicit_null_clause = true;
            } else if (match_soft("absent")) {
                expect(TokenType::kKwOn, "ON after ABSENT");
                expect(TokenType::kKwNull, "NULL after ON");
                result->null_on_null = false;
                result->explicit_null_clause = true;
            }
            if (kind == JsonFunctionKind::kObject &&
                (at(TokenType::kKwWith) || at_soft("without"))) {
                result->unique_keys = match(TokenType::kKwWith);
                if (!result->unique_keys) {
                    advance(); // WITHOUT
                }
                if (!match_soft("unique")) {
                    fail(cur(), "expected UNIQUE after WITH or WITHOUT");
                }
                match_soft("keys");
                result->explicit_unique_clause = true;
            }
            if (match_soft("returning")) {
                result->returning = parse_type();
                if (match_soft("format")) {
                    result->has_output_format = true;
                    result->output_format = parse_json_representation();
                }
            }
            break;
        }
        case JsonFunctionKind::kConstructor:
            break;
    }
    expect(TokenType::kRParen, "')' after JSON function");
    return result;
}

} // namespace pl::prism::syntax
