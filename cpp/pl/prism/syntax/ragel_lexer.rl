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

#include "cpp/pl/prism/syntax/lexer.h"

#include "cpp/pl/prism/syntax/keywords.h"

%%{
    machine prism;

    alphtype unsigned char;

    action advance_line {
        ++line_;
        line_start_offset_ = static_cast<uint32_t>(fpc - data) + 1;
    }

    action mark_token {
        token_line = line_;
        token_line_start_offset = line_start_offset_;
    }

    newline = '\n' @advance_line;
    any_count_line = (any - '\n') | newline;
    whitespace = (space - '\n')+ | newline;

    # Valid non-ASCII UTF-8 scalar sequences. Hive/Spark identifiers are
    # deliberately permissive about Unicode categories, but malformed UTF-8,
    # overlong encodings, surrogates and values above U+10FFFF remain illegal.
    utf8_2 = 0xC2..0xDF 0x80..0xBF;
    utf8_3 =
        (0xE0 0xA0..0xBF 0x80..0xBF) |
        (0xE1..0xEC 0x80..0xBF 0x80..0xBF) |
        (0xED 0x80..0x9F 0x80..0xBF) |
        (0xEE..0xEF 0x80..0xBF 0x80..0xBF);
    utf8_4 =
        (0xF0 0x90..0xBF 0x80..0xBF 0x80..0xBF) |
        (0xF1..0xF3 0x80..0xBF 0x80..0xBF 0x80..0xBF) |
        (0xF4 0x80..0x8F 0x80..0xBF 0x80..0xBF);
    utf8_non_ascii = utf8_2 | utf8_3 | utf8_4;

    identifier =
        (alpha | "_" | utf8_non_ascii) (alnum | "_" | "$" | utf8_non_ascii)*;

    dec_digits = digit (digit | "_" digit)*;
    # The fractional scanner also accepts a leading underscore before a digit.
    fractional_digits = (digit | "_" digit)*;
    hex_digits = xdigit (xdigit | "_" xdigit)*;
    oct_digits = [0-7] ([0-7] | "_" [0-7])*;
    bin_digits = [01] ([01] | "_" [01])*;
    exponent = [eE] ("+" | "-")? dec_digits;
    decimal_number =
        (dec_digits ("." fractional_digits)? | "." dec_digits) exponent?;
    base_number =
        "0" [xX] hex_digits |
        "0" [oO] oct_digits |
        "0" [bB] bin_digits;
    number = (decimal_number [dD]) | ((dec_digits | base_number) [lL]) |
             decimal_number | base_number;

    sq = "'";
    dq = '"';
    bq = '`';
    unicode_string_start = [uU] "&" sq;
    binary_string_start = [xX] sq;

    line_comment = "--" (any - '\n')* newline?;
    stars = "*"+;
    block_comment =
        "/*"
        ((any_count_line - "*") | (stars (any_count_line - "/" - "*")))*
        stars "/";

    main := |*
        whitespace;
        line_comment;
        block_comment;

        identifier >mark_token => {
            emit(lookup_keyword(std::string_view(reinterpret_cast<const char*>(ts),
                                                 static_cast<size_t>(te - ts))));
            fbreak;
        };
        number >mark_token => { emit(TokenType::kNumber); fbreak; };
        unicode_string_start >mark_token => {
            emit_quoted(TokenType::kUnicodeString, 2, '\'', "unterminated string literal");
            fbreak;
        };
        binary_string_start >mark_token => {
            emit_quoted(TokenType::kBinaryString, 1, '\'', "unterminated string literal");
            fbreak;
        };
        sq >mark_token => {
            emit_quoted(TokenType::kString, 0, '\'', "unterminated string literal");
            fbreak;
        };
        dq >mark_token => {
            emit_quoted(TokenType::kQuotedIdentifier, 0, '"',
                        "unterminated quoted identifier");
            fbreak;
        };
        bq >mark_token => {
            emit_quoted(TokenType::kQuotedIdentifier, 0, '`',
                        "unterminated quoted identifier");
            fbreak;
        };

        "==" >mark_token => { emit(TokenType::kEq); fbreak; };
        "<>" >mark_token => { emit(TokenType::kNeq); fbreak; };
        "!=" >mark_token => { emit(TokenType::kNeq); fbreak; };
        "<=" >mark_token => { emit(TokenType::kLte); fbreak; };
        ">=" >mark_token => { emit(TokenType::kGte); fbreak; };
        "||" >mark_token => { emit(TokenType::kConcat); fbreak; };
        "::" >mark_token => { emit(TokenType::kDoubleColon); fbreak; };
        "->" >mark_token => { emit(TokenType::kArrow); fbreak; };
        "=>" >mark_token => { emit(TokenType::kFatArrow); fbreak; };
        "<"  >mark_token => { emit(TokenType::kLt); fbreak; };
        ">"  >mark_token => { emit(TokenType::kGt); fbreak; };
        "="  >mark_token => { emit(TokenType::kEq); fbreak; };
        "+"  >mark_token => { emit(TokenType::kPlus); fbreak; };
        "-"  >mark_token => { emit(TokenType::kMinus); fbreak; };
        "*"  >mark_token => { emit(TokenType::kStar); fbreak; };
        "/"  >mark_token => { emit(TokenType::kSlash); fbreak; };
        "%"  >mark_token => { emit(TokenType::kPercent); fbreak; };
        "?"  >mark_token => { emit(TokenType::kQuestion); fbreak; };
        "("  >mark_token => { emit(TokenType::kLParen); fbreak; };
        ")"  >mark_token => { emit(TokenType::kRParen); fbreak; };
        "["  >mark_token => { emit(TokenType::kLBracket); fbreak; };
        "]"  >mark_token => { emit(TokenType::kRBracket); fbreak; };
        "|" >mark_token => { emit(TokenType::kPipe); fbreak; };
        "&" >mark_token => { emit(TokenType::kAmpersand); fbreak; };
        "{"  >mark_token => { emit(TokenType::kLBrace); fbreak; };
        "}"  >mark_token => { emit(TokenType::kRBrace); fbreak; };
        "^"  >mark_token => { emit(TokenType::kCaret); fbreak; };
        "$"  >mark_token => { emit(TokenType::kDollar); fbreak; };
        ","  >mark_token => { emit(TokenType::kComma); fbreak; };
        ";"  >mark_token => { emit(TokenType::kSemicolon); fbreak; };
        "."  >mark_token => { emit(TokenType::kDot); fbreak; };
        ":"  >mark_token => { emit(TokenType::kColon); fbreak; };

        "0" [xX] >mark_token => {
            emit(TokenType::kIllegal);
            report(token.offset, token.line, token.column, "expected digits after base prefix");
            fbreak;
        };
        "0" [oO] >mark_token => {
            emit(TokenType::kIllegal);
            report(token.offset, token.line, token.column, "expected digits after base prefix");
            fbreak;
        };
        "0" [bB] >mark_token => {
            emit(TokenType::kIllegal);
            report(token.offset, token.line, token.column, "expected digits after base prefix");
            fbreak;
        };

        "/*" >mark_token => {
            report(static_cast<uint32_t>(ts - data), token_line,
                   static_cast<uint32_t>(ts - data) - token_line_start_offset + 1,
                   "unterminated block comment");
            p = pe - 1;
            fbreak;
        };
        "!" >mark_token => {
            emit(TokenType::kIllegal);
            report(token.offset, token.line, token.column,
                   "unexpected character '!', did you mean '!='?");
            fbreak;
        };
        any >mark_token => {
            emit(TokenType::kIllegal);
            report(token.offset, token.line, token.column,
                   std::string("unexpected character '") + static_cast<char>(*ts) + "'");
            fbreak;
        };
    *|;
}%%

namespace pl::prism::syntax {

%% write data nofinal;

void Lexer::report(uint32_t offset,
                   uint32_t line,
                   uint32_t column,
                   std::string message) {
    errors_.push_back(LexError{offset, line, column, std::move(message)});
}

Token Lexer::next_token() {
    // Ragel compares input bytes directly. Unsigned pointers are required for
    // the UTF-8 ranges above to work on platforms where plain char is signed.
    const auto* data = reinterpret_cast<const unsigned char*>(source_.data());
    const auto* p = data + pos_;
    const auto* pe = data + source_.size();
    const auto* eof = pe;
    const unsigned char* ts = nullptr;
    const unsigned char* te = nullptr;
    static_assert(prism_start == prism_en_main);
    int cs = prism_en_main;
    [[maybe_unused]] int act = 0;

    Token token{};
    bool has_token = false;
    uint32_t token_line = line_;
    uint32_t token_line_start_offset = line_start_offset_;

    auto emit = [&](TokenType type) {
        token = Token{type,
                      static_cast<uint32_t>(ts - data),
                      static_cast<uint32_t>(te - ts),
                      token_line,
                      static_cast<uint32_t>(ts - data) - token_line_start_offset + 1};
        has_token = true;
    };

    // SQL doubled quotes are greedy escapes. A plain regular expression can
    // incorrectly accept the first quote of a trailing pair as the terminator,
    // so quoted literals use one small shared scanner while Ragel handles the
    // regular token classes.
    auto emit_quoted = [&](TokenType type,
                           uint32_t prefix_length,
                           char quote,
                           const char* error_message) {
        const auto* cursor = ts + prefix_length + 1;
        bool closed = false;
        while (cursor < pe) {
            const char c = static_cast<char>(*cursor++);
            if (c == '\n') {
                ++line_;
                line_start_offset_ = static_cast<uint32_t>(cursor - data);
            }
            if (c == quote) {
                if (cursor < pe && *cursor == quote) {
                    ++cursor;
                    continue;
                }
                closed = true;
                break;
            }
        }
        te = cursor;
        emit(closed ? type : TokenType::kIllegal);
        if (!closed) {
            report(token.offset, token.line, token.column, error_message);
        }
        p = te - 1;
    };

    // Keep compiler diagnostics useful for handwritten code without emitting
    // known-benign warnings from Ragel's generated -G2 state machine.
#if defined(__clang__)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wsign-compare"
#pragma clang diagnostic ignored "-Wunreachable-code"
#elif defined(__GNUC__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wsign-compare"
#pragma GCC diagnostic ignored "-Wunreachable-code"
#endif
    %% write init nocs;
    %% write exec;
#if defined(__clang__)
#pragma clang diagnostic pop
#elif defined(__GNUC__)
#pragma GCC diagnostic pop
#endif

    pos_ = static_cast<uint32_t>(p - data);
    if (has_token) {
        return token;
    }
    if (cs == prism_error && p < pe) {
        const uint32_t start = pos_++;
        const uint32_t column = start - line_start_offset_ + 1;
        report(start, line_, column,
               std::string("unexpected character '") + static_cast<char>(*p) + "'");
        return Token{TokenType::kIllegal, start, 1, line_, column};
    }
    return Token{TokenType::kEof, pos_, 0, line_, pos_ - line_start_offset_ + 1};
}

} // namespace pl::prism::syntax
