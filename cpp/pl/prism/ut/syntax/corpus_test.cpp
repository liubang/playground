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
// Created: 2026/09/14 10:05

#include <fstream>
#include <functional>
#include <memory>
#include <sstream>
#include <string>
#include <vector>

#include "cpp/pl/prism/printer/sql_printer.h"
#include "cpp/pl/prism/syntax/ast_dump.h"
#include "cpp/pl/prism/syntax/parser.h"
#include "gtest/gtest.h"
#include "tools/cpp/runfiles/runfiles.h"

namespace pl::prism::syntax {
namespace {

std::string read_corpus_file(const char* basename) {
    std::string error;
    std::unique_ptr<bazel::tools::cpp::runfiles::Runfiles> runfiles(
        bazel::tools::cpp::runfiles::Runfiles::CreateForTest(&error));
    EXPECT_TRUE(runfiles != nullptr) << error;
    if (runfiles == nullptr) {
        return {};
    }
    const std::string path =
        runfiles->Rlocation(std::string("playground/cpp/pl/prism/testdata/") + basename);
    std::ifstream in(path);
    EXPECT_TRUE(in.good()) << "cannot open corpus file: " << path;
    std::ostringstream contents;
    contents << in.rdbuf();
    return contents.str();
}

// Reads a golden corpus file from the test runfiles. Lines starting with '#'
// are comments; blank lines are skipped.
std::vector<std::string> read_corpus(const char* basename) {
    std::istringstream in(read_corpus_file(basename));
    std::vector<std::string> lines;
    std::string line;
    while (std::getline(in, line)) {
        if (!line.empty() && line[0] != '#') {
            lines.push_back(line);
        }
    }
    return lines;
}

// Complex statements retain their original line breaks. A line containing only
// "---" separates entries, so SQL can be reviewed without C++ string escaping.
std::vector<std::string> read_complex_corpus(const char* basename) {
    std::istringstream in(read_corpus_file(basename));
    std::vector<std::string> statements;
    std::string current;
    std::string line;
    const auto flush = [&statements, &current] {
        if (!current.empty()) {
            statements.push_back(current);
            current.clear();
        }
    };
    while (std::getline(in, line)) {
        if (line == "---") {
            flush();
        } else if (!line.empty() && line[0] == '#') {
            continue;
        } else if (!line.empty() || !current.empty()) {
            current += line;
            current += '\n';
        }
    }
    flush();
    return statements;
}

std::string collect_failures(const std::vector<std::string>& lines,
                             const std::function<ParseResult(Parser&)>& parse) {
    std::string detail;
    size_t failed = 0;
    for (const std::string& sql : lines) {
        Parser parser(sql);
        ParseResult result = parse(parser);
        if (!result.ok()) {
            ++failed;
            if (failed <= 10) {
                detail += "  " + sql + "\n    -> " + result.errors[0].message + "\n";
            }
        }
    }
    if (failed == 0) {
        return {};
    }
    return std::to_string(failed) + " of " + std::to_string(lines.size()) + " entries failed:\n" +
           detail;
}

std::string collect_tree_failures(const std::vector<std::string>& lines,
                                  const std::function<ParseResult(Parser&)>& parse) {
    std::string detail;
    size_t failed = 0;
    for (const std::string& sql : lines) {
        Parser parser(sql);
        ParseResult result = parse(parser);
        if (!result.ok()) {
            ++failed;
            if (failed <= 10) {
                detail += "  " + sql + "\n    -> parse failed\n";
            }
            continue;
        }
        if (dump_tree(result.root).empty() ||
            dump_tree(result.root, {.show_locations = true}).empty()) {
            ++failed;
            if (failed <= 10) {
                detail += "  " + sql + "\n    -> empty tree dump\n";
            }
        }
    }
    if (failed == 0) {
        return {};
    }
    return std::to_string(failed) + " of " + std::to_string(lines.size()) +
           " entries failed tree dump:\n" + detail;
}

TEST(GoldenCorpus, StatementsParse) {
    const std::vector<std::string> lines = read_corpus("golden_statements.txt");
    ASSERT_FALSE(lines.empty());
    const std::string failures =
        collect_failures(lines, [](Parser& p) { return p.parse_statement(); });
    EXPECT_TRUE(failures.empty()) << failures;
}

TEST(GoldenCorpus, StatementTreeDumps) {
    const std::vector<std::string> lines = read_corpus("golden_statements.txt");
    ASSERT_FALSE(lines.empty());
    const std::string failures =
        collect_tree_failures(lines, [](Parser& p) { return p.parse_statement(); });
    EXPECT_TRUE(failures.empty()) << failures;
}

TEST(GoldenCorpus, ExpressionsParse) {
    const std::vector<std::string> lines = read_corpus("golden_expressions.txt");
    ASSERT_FALSE(lines.empty());
    const std::string failures =
        collect_failures(lines, [](Parser& p) { return p.parse_expression(); });
    EXPECT_TRUE(failures.empty()) << failures;
}

TEST(GoldenCorpus, ExpressionTreeDumps) {
    const std::vector<std::string> lines = read_corpus("golden_expressions.txt");
    ASSERT_FALSE(lines.empty());
    const std::string failures =
        collect_tree_failures(lines, [](Parser& p) { return p.parse_expression(); });
    EXPECT_TRUE(failures.empty()) << failures;
}

// Round-trip invariant for the trino dialect over the whole pass corpus:
// parse -> print -> re-parse must yield an identical AST (compared via
// dump()) and printing must be idempotent.
std::string collect_roundtrip_failures(const std::vector<std::string>& lines,
                                       const std::function<ParseResult(Parser&)>& parse) {
    std::string detail;
    size_t failed = 0;
    for (const std::string& sql : lines) {
        Parser parser(sql);
        ParseResult first = parse(parser);
        if (!first.ok()) {
            ++failed;
            if (failed <= 10) {
                detail += "  " + sql + "\n    -> parse failed\n";
            }
            continue;
        }
        const std::string printed = printer::print(first.root);
        Parser second(printed);
        ParseResult reparsed = parse(second);
        if (!reparsed.ok()) {
            ++failed;
            if (failed <= 10) {
                detail += "  " + sql + "\n    print -> " + printed +
                          "\n    -> re-parse failed: " + reparsed.errors[0].message + "\n";
            }
            continue;
        }
        if (dump(first.root) != dump(reparsed.root)) {
            ++failed;
            if (failed <= 10) {
                detail += "  " + sql + "\n    print -> " + printed + "\n    -> AST drift:\n      " +
                          dump(first.root) + "\n      " + dump(reparsed.root) + "\n";
            }
            continue;
        }
        const std::string reprinted = printer::print(reparsed.root);
        if (reprinted != printed) {
            ++failed;
            if (failed <= 10) {
                detail += "  " + sql + "\n    print not idempotent:\n      " + printed +
                          "\n      " + reprinted + "\n";
            }
        }
    }
    if (failed == 0) {
        return {};
    }
    return std::to_string(failed) + " of " + std::to_string(lines.size()) +
           " entries failed round-trip:\n" + detail;
}

TEST(GoldenCorpus, StatementRoundTrip) {
    const std::vector<std::string> lines = read_corpus("golden_statements.txt");
    ASSERT_FALSE(lines.empty());
    const std::string failures =
        collect_roundtrip_failures(lines, [](Parser& p) { return p.parse_statement(); });
    EXPECT_TRUE(failures.empty()) << failures;
}

TEST(ComplexCorpus, StatementsParse) {
    const std::vector<std::string> statements = read_complex_corpus("complex_statements.txt");
    ASSERT_EQ(6, statements.size());
    const std::string failures =
        collect_failures(statements, [](Parser& p) { return p.parse_statement(); });
    EXPECT_TRUE(failures.empty()) << failures;
}

TEST(ComplexCorpus, StatementTreeDumps) {
    const std::vector<std::string> statements = read_complex_corpus("complex_statements.txt");
    ASSERT_EQ(6, statements.size());
    const std::string failures =
        collect_tree_failures(statements, [](Parser& p) { return p.parse_statement(); });
    EXPECT_TRUE(failures.empty()) << failures;
}

TEST(ComplexCorpus, StatementRoundTrip) {
    const std::vector<std::string> statements = read_complex_corpus("complex_statements.txt");
    ASSERT_EQ(6, statements.size());
    const std::string failures =
        collect_roundtrip_failures(statements, [](Parser& p) { return p.parse_statement(); });
    EXPECT_TRUE(failures.empty()) << failures;
}

TEST(ComplexCorpus, ExercisesIntendedAstFeatures) {
    const std::vector<std::string> statements = read_complex_corpus("complex_statements.txt");
    ASSERT_EQ(6, statements.size());
    const std::vector<std::vector<std::string>> expected_fragments = {
        {"(wq raw_events", "(union all", "(tsub (query", "(frame ROWS"},
        {"(wq walk", "(ptf-ord analysis.expand", "(ptfarg config", "(qcmp > all"},
        {"(matchrec", "(lateral", "(jtable", "(unnest"},
        {"(listagg distinct", "(wdef w", "(wdef w2", "(grouping region bucket product_id"},
        {"(intersect", "(except", "(union all corresponding"},
        {"(session query_max_memory",
         "(function clamp_amount",
         "(lambda (item)",
         "(lambda (acc x)"},
    };
    for (size_t i = 0; i < statements.size(); ++i) {
        Parser parser(statements[i]);
        const ParseResult result = parser.parse_statement();
        ASSERT_TRUE(result.ok()) << "complex statement " << i + 1;
        const std::string dumped = dump(result.root);
        for (const std::string& fragment : expected_fragments[i]) {
            EXPECT_NE(std::string::npos, dumped.find(fragment))
                << "complex statement " << i + 1 << " missing " << fragment << "\n"
                << dumped;
        }
    }
}

TEST(GoldenCorpus, ExpressionRoundTrip) {
    const std::vector<std::string> lines = read_corpus("golden_expressions.txt");
    ASSERT_FALSE(lines.empty());
    const std::string failures =
        collect_roundtrip_failures(lines, [](Parser& p) { return p.parse_expression(); });
    EXPECT_TRUE(failures.empty()) << failures;
}

// Entries that require features scheduled for P1 and beyond. The test fails
// as soon as one of them starts parsing, which is the signal to move the
// newly passing entries into golden_statements.txt / golden_expressions.txt.
TEST(GoldenCorpus, FutureCorpusStillUnsupported) {
    const std::vector<std::string> lines = read_corpus("golden_future.txt");
    ASSERT_FALSE(lines.empty());
    std::string newly;
    size_t passing = 0;
    for (const std::string& sql : lines) {
        Parser as_statement(sql);
        Parser as_expression(sql);
        if (as_statement.parse_statement().ok() || as_expression.parse_expression().ok()) {
            ++passing;
            if (passing <= 10) {
                newly += "  " + sql + "\n";
            }
        }
    }
    EXPECT_EQ(0, passing) << passing << " future entries now parse; "
                          << "move them to the pass corpus:\n"
                          << newly;
}

} // namespace
} // namespace pl::prism::syntax
