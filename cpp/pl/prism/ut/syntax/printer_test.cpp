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
// Created: 2026/09/14 13:44

#include <stdexcept>
#include <string>

#include "cpp/pl/prism/dialect/dialect.h"
#include "cpp/pl/prism/printer/sql_printer.h"
#include "cpp/pl/prism/syntax/ast_dump.h"
#include "cpp/pl/prism/syntax/parser.h"
#include "gtest/gtest.h"

namespace pl::prism::printer {
namespace {

// Parses an expression and prints it back with the given dialect.
std::string print_expr(std::string_view sql, const dialect::Dialect& d = dialect::trino()) {
    syntax::Parser parser(sql);
    const syntax::ParseResult result = parser.parse_expression();
    EXPECT_TRUE(result.ok()) << sql;
    return print(result.root, d);
}

// Parses a statement and prints it back with the given dialect.
std::string print_stmt(std::string_view sql, const dialect::Dialect& d = dialect::trino()) {
    syntax::Parser parser(sql);
    const syntax::ParseResult result = parser.parse_statement();
    EXPECT_TRUE(result.ok()) << sql;
    return print(result.root, d);
}

std::string print_script(std::string_view sql, const dialect::Dialect& d = dialect::trino()) {
    syntax::Parser parser(sql);
    const syntax::ParseResult result = parser.parse_script();
    EXPECT_TRUE(result.ok()) << sql;
    return print(result.root, d);
}

void expect_statement_round_trip(std::string_view sql) {
    syntax::Parser first_parser(sql);
    const syntax::ParseResult first = first_parser.parse_statement();
    ASSERT_TRUE(first.ok()) << sql;
    const std::string printed = print(first.root);
    syntax::Parser second_parser(printed);
    const syntax::ParseResult second = second_parser.parse_statement();
    ASSERT_TRUE(second.ok()) << printed;
    EXPECT_EQ(syntax::dump(first.root), syntax::dump(second.root)) << printed;
}

void expect_script_round_trip(std::string_view sql) {
    syntax::Parser first_parser(sql);
    const syntax::ParseResult first = first_parser.parse_script();
    ASSERT_TRUE(first.ok()) << sql;
    const std::string printed = print(first.root);
    syntax::Parser second_parser(printed);
    const syntax::ParseResult second = second_parser.parse_script();
    ASSERT_TRUE(second.ok()) << printed;
    EXPECT_EQ(syntax::dump(first.root), syntax::dump(second.root)) << printed;
}

void expect_expression_round_trip(std::string_view sql) {
    syntax::Parser first_parser(sql);
    const syntax::ParseResult first = first_parser.parse_expression();
    ASSERT_TRUE(first.ok()) << sql;
    const std::string printed = print(first.root);
    syntax::Parser second_parser(printed);
    const syntax::ParseResult second = second_parser.parse_expression();
    ASSERT_TRUE(second.ok()) << printed;
    EXPECT_EQ(syntax::dump(first.root), syntax::dump(second.root)) << printed;
}

TEST(SqlPrinter, MinimalParens) {
    EXPECT_EQ("a * (b + c)", print_expr("a * (b + c)"));
    EXPECT_EQ("(a + b) * c", print_expr("(a + b) * c"));
    EXPECT_EQ("a * b + c", print_expr("(a * b) + c"));
    EXPECT_EQ("a + b * c", print_expr("a + (b * c)"));
    EXPECT_EQ("a - (b - c)", print_expr("a - (b - c)"));
    EXPECT_EQ("- -9", print_expr("- - 9"));
    EXPECT_EQ("a - b - c", print_expr("a - b - c"));
    EXPECT_EQ("a - (b + c)", print_expr("a - (b + c)"));
    EXPECT_EQ("a || (b || c)", print_expr("a || (b || c)"));
    EXPECT_EQ("a || b || c", print_expr("a || b || c"));
    EXPECT_EQ("a OR b AND c", print_expr("a OR (b AND c)"));
    EXPECT_EQ("(a OR b) AND c", print_expr("(a OR b) AND c"));
    EXPECT_EQ("NOT (a AND b)", print_expr("NOT (a AND b)"));
    EXPECT_EQ("NOT a = b", print_expr("NOT (a = b)"));
    EXPECT_EQ("-(a + b)", print_expr("-(a + b)"));
    EXPECT_EQ("(a = b) IS NULL", print_expr("(a = b) IS NULL"));
}

TEST(SqlPrinter, WindowAsSelectAlias) {
    EXPECT_EQ("SELECT a AS window FROM t", print_stmt("SELECT a window FROM t"));
    EXPECT_EQ("SELECT MAX(x) AS at, SUM(x) AS over FROM t",
              print_stmt("SELECT MAX(x) at, SUM(x) over FROM t"));
    expect_statement_round_trip("SELECT a window FROM t");
    expect_statement_round_trip("SELECT MAX(x) at, SUM(x) over FROM t");
    expect_statement_round_trip("SELECT SUM(x) OVER w AS s FROM t WINDOW w AS ()");
}

TEST(SqlPrinter, HiveNumericLeadingAlias) {
    EXPECT_EQ("SELECT amount AS 20_metric_value FROM t",
              print_stmt("SELECT amount AS 20_metric_value FROM t"));
    EXPECT_EQ("SELECT amount AS 20_adjusted_amount FROM t",
              print_stmt("SELECT amount 20_adjusted_amount FROM t"));
    expect_statement_round_trip("SELECT amount AS 20_metric_value FROM t");
    expect_statement_round_trip("SELECT COALESCE(3p_input_value, 0), 90_result FROM t");
    expect_statement_round_trip("SELECT 36_window.base_item_id FROM 36_window");
    expect_statement_round_trip("SELECT 36_window.x FROM (SELECT 1 AS x) 36_window");
    expect_statement_round_trip("SELECT 1d_metric_value FROM t");
}

TEST(SqlPrinter, HiveEqualityNormalizesToEquals) {
    EXPECT_EQ("status = 2", print_expr("status == 2"));
    expect_expression_round_trip("a.x == b.x AND c != 0");
}

TEST(SqlPrinter, HiveBitwiseOperators) {
    EXPECT_EQ("a | b ^ c & d + e", print_expr("a | b ^ c & d + e"));
    EXPECT_EQ("(a | b) ^ c", print_expr("(a | b) ^ c"));
    EXPECT_EQ("a & b + c", print_expr("a & (b + c)"));
    EXPECT_EQ("(a & b) + c", print_expr("(a & b) + c"));
    expect_expression_round_trip("flags & 256 <> 0");
}

TEST(SqlPrinter, CreateTableAs) {
    EXPECT_EQ("CREATE TABLE target AS SELECT a FROM source",
              print_stmt("create table target as select a from source"));
    EXPECT_EQ("CREATE TABLE IF NOT EXISTS target AS SELECT a FROM source",
              print_stmt("create table if not exists target as select a from source"));
    expect_statement_round_trip("CREATE TABLE IF NOT EXISTS target AS SELECT a FROM source");
    expect_statement_round_trip(
        "CREATE TABLE target AS WITH item AS (SELECT 1 AS value) SELECT value FROM item");
}

TEST(SqlPrinter, ShowMetadataStatements) {
    EXPECT_EQ("SHOW PARTITIONS app.table_name", print_stmt("show partitions app.table_name"));
    EXPECT_EQ("SHOW CREATE TABLE app.table_name", print_stmt("show create table app.table_name"));
    expect_statement_round_trip("SHOW PARTITIONS app.table_name");
    expect_statement_round_trip("SHOW CREATE TABLE \"app\".\"table\"");
}

TEST(SqlPrinter, ScriptStatements) {
    EXPECT_EQ("SELECT 1;\nSELECT 2", print_script("SELECT 1; SELECT 2;"));
    EXPECT_EQ("SELECT 1;\nSELECT 2", print_script("SELECT 1 SELECT 2"));
    EXPECT_EQ("SHOW PARTITIONS catalog.schema.table_name;\n"
              "SHOW CREATE TABLE catalog.schema.table_name",
              print_script("SHOW PARTITIONS catalog.schema.table_name; "
                           "SHOW CREATE TABLE catalog.schema.table_name"));
    expect_script_round_trip("SELECT ';' AS value; SELECT 'second;value' AS value");
    expect_script_round_trip("CREATE TABLE target AS SELECT a FROM source SELECT a FROM source");
}

TEST(SqlPrinter, ParenthesizedRelationStartingWithNestedQuery) {
    expect_expression_round_trip("((SELECT city_filter FROM P0) = '')");
    expect_statement_round_trip("SELECT * FROM (((SELECT 1 AS id) UNION ALL (SELECT 2 AS id)) a1 "
                                "LEFT JOIN (SELECT 1 AS id) a2 ON a1.id = a2.id)");
}

TEST(SqlPrinter, HiveAngleBracketTypesNormalize) {
    EXPECT_EQ("CAST(x AS ARRAY(BIGINT))", print_expr("CAST(x AS ARRAY<BIGINT>)"));
    EXPECT_EQ("CAST(x AS MAP(VARCHAR, ARRAY(BIGINT)))",
              print_expr("CAST(x AS MAP<VARCHAR, ARRAY<BIGINT>>)"));
    expect_expression_round_trip("CAST(x AS ARRAY<ROW(tag VARCHAR)>)");
}

TEST(SqlPrinter, RowsNormalizeToKeywordForm) {
    EXPECT_EQ("ROW(1, 2)", print_expr("(1, 2)"));
    EXPECT_EQ("ROW()", print_expr("ROW()"));
    EXPECT_EQ("ROW(1)", print_expr("ROW(1)"));
    EXPECT_EQ("ROW(1, (2 + 3) * 4)", print_expr("(1, (2 + 3) * 4)"));
    EXPECT_EQ("VALUES ROW(1, 2), ROW(3, 4)", print_stmt("VALUES (1, 2), (3, 4)"));
}

TEST(SqlPrinter, PartialPredicatesInCaseWhen) {
    EXPECT_EQ("CASE x WHEN > 5 THEN 1 ELSE 0 END", print_expr("CASE x WHEN > 5 THEN 1 ELSE 0 END"));
    EXPECT_EQ("CASE x WHEN BETWEEN 1 AND 4 THEN 1 END",
              print_expr("CASE x WHEN BETWEEN 1 AND 4 THEN 1 END"));
    EXPECT_EQ("CASE x WHEN IS NULL THEN 1 END", print_expr("CASE x WHEN IS NULL THEN 1 END"));
    EXPECT_EQ("CASE x WHEN IN (1, 2) THEN 1 END", print_expr("CASE x WHEN IN (1, 2) THEN 1 END"));
    EXPECT_EQ("CASE x WHEN LIKE 'a%' THEN 1 END", print_expr("CASE x WHEN LIKE 'a%' THEN 1 END"));
    EXPECT_EQ("CASE x WHEN IS TRUE THEN 1 END", print_expr("CASE x WHEN IS TRUE THEN 1 END"));
}

TEST(SqlPrinter, BetweenSymmetry) {
    EXPECT_EQ("a BETWEEN 1 AND 2", print_expr("a BETWEEN ASYMMETRIC 1 AND 2"));
    EXPECT_EQ("a BETWEEN SYMMETRIC 2 AND 1", print_expr("a BETWEEN SYMMETRIC 2 AND 1"));
    EXPECT_EQ("a NOT BETWEEN 1 AND 2", print_expr("a NOT BETWEEN 1 AND 2"));
}

TEST(SqlPrinter, NamedAndMethodCalls) {
    EXPECT_EQ("substr(string => 'hello', \"from\" => 2)",
              print_expr("substr(string => 'hello', \"from\" => 2)"));
    EXPECT_EQ("bigint::parse(value => '42')", print_expr("bigint::parse(value => '42')"));
    EXPECT_EQ("('hello').length()", print_expr("('hello').length()"));
    EXPECT_EQ("(upper('a')).length()", print_expr("upper('a').length()"));
    EXPECT_EQ("(x).contains(element => 1)", print_expr("(x).contains(element => 1)"));
    EXPECT_EQ("(SELECT 1).length()", print_expr("(SELECT 1).length()"));
    EXPECT_EQ("(SELECT 1).a().b()", print_expr("(SELECT 1).a().b()"));
    EXPECT_EQ("(SELECT 1)[1].m()", print_expr("(SELECT 1)[1].m()"));
    EXPECT_EQ("(SELECT 1).x.m()", print_expr("(SELECT 1).x.m()"));
    for (std::string_view sql : {"f(1, 2, x => 3)",
                                 "substr(string => 'hello', \"from\" => 2)",
                                 "cat.sch.t::method()",
                                 "t::from()",
                                 "bigint::parse(value => '42')",
                                 "('hello').length()",
                                 "upper('a').length()",
                                 "(x).contains(element => 1)",
                                 "(1).select()",
                                 "(SELECT 1).length()",
                                 "(SELECT 1).a().b()",
                                 "(SELECT 1)[1].m()",
                                 "(SELECT 1).x.m()",
                                 "unique(x)",
                                 "UNIQUE((SELECT 1))",
                                 "unique((SELECT 1), 2)",
                                 "unique((SELECT 1) + 1)",
                                 "() -> x",
                                 "UNIQUE (SELECT a, b FROM t)",
                                 "NOT UNIQUE (SELECT a FROM t)"}) {
        expect_expression_round_trip(sql);
    }
}

TEST(SqlPrinter, NumericIntervals) {
    EXPECT_EQ("0L", print_expr("0L"));
    EXPECT_EQ("0D", print_expr("0D"));
    EXPECT_EQ("ARRAY[-3.5D, 0.0d]", print_expr("ARRAY[-3.5D, 0.0d]"));
    expect_expression_round_trip("42l");
    expect_expression_round_trip("42d");
    EXPECT_EQ("INTERVAL 1 MINUTE", print_expr("INTERVAL 1 MINUTE"));
    EXPECT_EQ("date_sub(event_time, INTERVAL 1 MINUTE)",
              print_expr("date_sub(event_time, INTERVAL 1 MINUTE)"));
    EXPECT_EQ("INTERVAL '1' MINUTE", print_expr("INTERVAL '1' MINUTE"));
    expect_expression_round_trip("INTERVAL -1 HOUR");
    expect_expression_round_trip("INTERVAL 2 HOURS");
    expect_expression_round_trip("CURRENT_TIMESTAMP - INTERVAL 2 HOURS");
    EXPECT_EQ("INTERVAL 2 hours", print_expr("INTERVAL 2 hours"));
}

TEST(SqlPrinter, Utf8Identifiers) {
    EXPECT_EQ("SELECT 城市, 日期 FROM 示例表", print_stmt("SELECT 城市, 日期 FROM 示例表"));
    expect_statement_round_trip("SELECT 城市 AS 城市_ndv FROM 示例表");
}

TEST(SqlPrinter, LimitOffset) {
    EXPECT_EQ("SELECT * FROM t OFFSET 5 ROWS LIMIT 10",
              print_stmt("SELECT * FROM t LIMIT 10 OFFSET 5"));
    EXPECT_EQ("SELECT * FROM t OFFSET 5 ROWS LIMIT 10", print_stmt("SELECT * FROM t LIMIT 5, 10"));
    expect_statement_round_trip("SELECT * FROM t LIMIT 10 OFFSET 5");
    expect_statement_round_trip("SELECT * FROM t LIMIT 5, 10");
}

TEST(SqlPrinter, HiveUdtfColumnAliases) {
    EXPECT_EQ("SELECT posexplode(items) AS (pos, item) FROM t",
              print_stmt("SELECT posexplode(items) AS (pos, item) FROM t"));
    expect_statement_round_trip("SELECT posexplode(items) AS (pos, item) FROM t");
}

TEST(SqlPrinter, LateralView) {
    expect_statement_round_trip(
        "SELECT pos, item FROM t LATERAL VIEW POSEXPLODE(items) p AS (pos, item)");
    EXPECT_EQ("SELECT item FROM t LATERAL VIEW EXPLODE(items) AS item",
              print_stmt("SELECT item FROM t LATERAL VIEW EXPLODE(items) AS item"));
    EXPECT_EQ(
        "SELECT pos, item FROM t LATERAL VIEW OUTER POSEXPLODE(items) p AS pos, item",
        print_stmt("SELECT pos, item FROM t LATERAL VIEW OUTER POSEXPLODE(items) p AS pos, item"));
    expect_statement_round_trip("SELECT a, b FROM t LATERAL VIEW EXPLODE(xs) x AS a "
                                "LATERAL VIEW EXPLODE(ys) y AS b");
    expect_statement_round_trip("SELECT item FROM a JOIN b ON a.id = b.id "
                                "LATERAL VIEW EXPLODE(a.items) AS item");
}

TEST(SqlPrinter, RegexPredicates) {
    EXPECT_EQ("a RLIKE 'x.*'", print_expr("a RLIKE 'x.*'"));
    EXPECT_EQ("a NOT REGEXP 'x.*'", print_expr("a NOT REGEXP 'x.*'"));
    expect_expression_round_trip("CASE WHEN a RLIKE 'x.*' THEN 1 ELSE 0 END");
}

TEST(SqlPrinter, WindowFunctions) {
    EXPECT_EQ("row_number() OVER (PARTITION BY a ORDER BY b DESC NULLS LAST ROWS BETWEEN "
              "UNBOUNDED PRECEDING AND CURRENT ROW)",
              print_expr("row_number() OVER (PARTITION BY a ORDER BY b DESC NULLS LAST "
                         "ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)"));
    EXPECT_EQ("sum(x) OVER (w ORDER BY y RANGE 1 PRECEDING)",
              print_expr("sum(x) OVER (w ORDER BY y RANGE 1 PRECEDING)"));
    EXPECT_EQ("sum(x) FILTER (WHERE x > 0) OVER w",
              print_expr("sum(x) FILTER (WHERE x > 0) OVER w"));
    EXPECT_EQ("array_agg(x ORDER BY y) OVER ()", print_expr("array_agg(x ORDER BY y) OVER ()"));
}

TEST(SqlPrinter, Listagg) {
    EXPECT_EQ("LISTAGG(x) WITHIN GROUP (ORDER BY y)",
              print_expr("LISTAGG(x) WITHIN GROUP (ORDER BY y)"));
    EXPECT_EQ("LISTAGG(DISTINCT x, ',' ON OVERFLOW TRUNCATE '...' WITH COUNT) "
              "WITHIN GROUP (ORDER BY y)",
              print_expr("LISTAGG(DISTINCT x, ',' ON OVERFLOW TRUNCATE '...' WITH COUNT) "
                         "WITHIN GROUP (ORDER BY y)"));
    EXPECT_EQ("LISTAGG(x, ',' ON OVERFLOW ERROR) WITHIN GROUP (ORDER BY y)",
              print_expr("LISTAGG(x, ',' ON OVERFLOW ERROR) WITHIN GROUP (ORDER BY y)"));
}

TEST(SqlPrinter, GroupingSetsAsFunctionCallShape) {
    EXPECT_EQ("SELECT a FROM t GROUP BY GROUPING SETS(ROW(a), ROW())",
              print_stmt("SELECT a FROM t GROUP BY GROUPING SETS ((a), ())"));
    EXPECT_EQ("SELECT a FROM t GROUP BY a, b, GROUPING SETS(ROW(a, b), ROW(a), ROW())",
              print_stmt("SELECT a FROM t GROUP BY a, b GROUPING SETS ((a, b), (a), ())"));
    EXPECT_EQ("SELECT a FROM t GROUP BY CUBE(a, b), ROLLUP(c)",
              print_stmt("SELECT a FROM t GROUP BY CUBE(a, b), ROLLUP(c)"));
    EXPECT_EQ("SELECT a FROM t GROUP BY ROW()", print_stmt("SELECT a FROM t GROUP BY ()"));
    EXPECT_EQ("SELECT a FROM t GROUP BY AUTO", print_stmt("SELECT a FROM t GROUP BY AUTO"));
    EXPECT_EQ("SELECT a FROM t GROUP BY DISTINCT a",
              print_stmt("SELECT a FROM t GROUP BY DISTINCT a"));
}

TEST(SqlPrinter, HiveGroupByWithRollupAndCube) {
    EXPECT_EQ("SELECT a FROM t GROUP BY GROUPING SETS(ROW(a, b, c), ROW(a, b), ROW(a), ROW())",
              print_stmt("SELECT a FROM t GROUP BY a, b, c WITH ROLLUP"));
    EXPECT_EQ("SELECT a FROM t GROUP BY CUBE(a, b, c)",
              print_stmt("SELECT a FROM t GROUP BY a, b, c WITH CUBE"));
    expect_statement_round_trip("SELECT a FROM t GROUP BY a, b, c WITH ROLLUP");
    expect_statement_round_trip("SELECT a FROM t GROUP BY a, b, c WITH CUBE");
}

TEST(SqlPrinter, DefaultQuantifiersDropped) {
    // SELECT ALL, GROUP BY ALL and LIMIT ALL leave no trace in the AST.
    EXPECT_EQ("SELECT a FROM t", print_stmt("SELECT ALL a FROM t"));
    EXPECT_EQ("SELECT a FROM t GROUP BY a", print_stmt("SELECT a FROM t GROUP BY ALL a"));
    EXPECT_EQ("SELECT * FROM t", print_stmt("SELECT * FROM t LIMIT ALL"));
    EXPECT_EQ("SELECT NULL FROM t", print_stmt("SELECT NULL FROM t"));
}

TEST(SqlPrinter, RelationParens) {
    // An aliased join keeps its parens.
    EXPECT_EQ("SELECT * FROM (t1 INNER JOIN t2 ON t1.a = t2.a) AS j",
              print_stmt("SELECT * FROM (t1 JOIN t2 ON t1.a = t2.a) j"));
    // A right-side join keeps its parens; left chains stay flat.
    EXPECT_EQ("SELECT * FROM a INNER JOIN (b INNER JOIN c ON b.x = c.x) ON a.x = c.x",
              print_stmt("SELECT * FROM a JOIN (b JOIN c ON b.x = c.x) ON a.x = c.x"));
    EXPECT_EQ("SELECT * FROM a INNER JOIN b ON a.x = b.x INNER JOIN c ON b.y = c.y",
              print_stmt("SELECT * FROM a JOIN b ON a.x = b.x JOIN c ON b.y = c.y"));
    // Aliases always print with AS.
    EXPECT_EQ("SELECT * FROM t AS u (x, y)", print_stmt("SELECT * FROM t u(x, y)"));
    EXPECT_EQ("SELECT * FROM UNNEST(a) WITH ORDINALITY AS u (x, ord)",
              print_stmt("SELECT * FROM UNNEST(a) WITH ORDINALITY u(x, ord)"));
}

TEST(SqlPrinter, NearestRoundTrip) {
    const std::string sql = "SELECT * FROM trades CROSS JOIN NEAREST (FROM quotes "
                            "WHERE quotes.symbol = trades.symbol MATCH quotes.ts <= trades.ts)";
    EXPECT_EQ(sql, print_stmt(sql));
    expect_statement_round_trip(sql);
    expect_statement_round_trip(
        "SELECT * FROM NEAREST (FROM quotes MATCH quotes.ts <= trades.ts) n");
    expect_statement_round_trip("SELECT * FROM NEAREST (FROM quotes WHERE true "
                                "MATCH UNIQUE (SELECT a FROM t))");
    expect_statement_round_trip("SELECT * FROM NEAREST (FROM quotes "
                                "WHERE ROW(quotes.symbol) MATCH (SELECT symbol FROM quotes) "
                                "MATCH true)");
    expect_statement_round_trip("SELECT * FROM NEAREST (FROM (quotes match) MATCH true)");
    expect_statement_round_trip("SELECT * FROM NEAREST (FROM q match MATCH + true)");
}

TEST(SqlPrinter, TableFunctionArgumentRoundTrip) {
    const std::string sql = "SELECT * FROM TABLE(f(input => TABLE(t) PARTITION BY (x, y) "
                            "PRUNE WHEN EMPTY ORDER BY (x, y)))";
    EXPECT_EQ("SELECT * FROM TABLE(f(input => TABLE(t) PARTITION BY (x, y) "
              "PRUNE WHEN EMPTY ORDER BY (x, y)))",
              print_stmt(sql));
    expect_statement_round_trip(sql);
    expect_statement_round_trip(
        "SELECT * FROM TABLE(f(input => TABLE(t) PARTITION BY () ORDER BY x))");
}

TEST(SqlPrinter, CompoundRelationRoundTrip) {
    const std::string match_recognize = "SELECT * FROM (a JOIN b ON a.id = b.id) "
                                        "MATCH_RECOGNIZE (PATTERN (A) DEFINE A AS true)";
    EXPECT_EQ("SELECT * FROM (a INNER JOIN b ON a.id = b.id) "
              "MATCH_RECOGNIZE (PATTERN (A) DEFINE A AS TRUE)",
              print_stmt(match_recognize));
    expect_statement_round_trip(match_recognize);
    expect_statement_round_trip("SELECT * FROM (a JOIN b ON a.id = b.id) TABLESAMPLE SYSTEM (10)");
}

TEST(SqlPrinter, MultipleSessionPropertiesSharePrefix) {
    EXPECT_EQ("WITH SESSION a = 1, b = 2 SELECT 1",
              print_stmt("WITH SESSION a = 1, b = 2 SELECT 1"));
    expect_statement_round_trip("WITH SESSION a = 1, b = 2 SELECT 1");
}

TEST(SqlPrinter, SetOperationParens) {
    EXPECT_EQ("(SELECT 1 UNION SELECT 2) INTERSECT SELECT 3",
              print_stmt("(SELECT 1 UNION SELECT 2) INTERSECT SELECT 3"));
    EXPECT_EQ("SELECT 1 UNION SELECT 2 INTERSECT SELECT 3",
              print_stmt("SELECT 1 UNION SELECT 2 INTERSECT SELECT 3"));
    EXPECT_EQ("SELECT 1 UNION (SELECT 2 UNION SELECT 3)",
              print_stmt("SELECT 1 UNION (SELECT 2 UNION SELECT 3)"));
    EXPECT_EQ("SELECT 1 UNION ALL SELECT 2 EXCEPT SELECT 3",
              print_stmt("SELECT 1 UNION ALL SELECT 2 EXCEPT SELECT 3"));
    // UNION DISTINCT is the default and leaves no trace in the AST.
    EXPECT_EQ("SELECT 1 UNION SELECT 2", print_stmt("SELECT 1 UNION DISTINCT SELECT 2"));
    EXPECT_EQ("VALUES ROW(1) UNION SELECT 2", print_stmt("VALUES (1) UNION SELECT 2"));
    EXPECT_EQ("TABLE t UNION SELECT a FROM t", print_stmt("TABLE t UNION SELECT a FROM t"));
}

TEST(SqlPrinter, QuerySuffixes) {
    EXPECT_EQ("SELECT * FROM t ORDER BY a ASC NULLS FIRST OFFSET 5 ROWS LIMIT 10",
              print_stmt("SELECT * FROM t ORDER BY a ASC NULLS FIRST OFFSET 5 LIMIT 10"));
    EXPECT_EQ("SELECT * FROM t FETCH FIRST 5 ROWS WITH TIES",
              print_stmt("SELECT * FROM t FETCH FIRST 5 ROWS WITH TIES"));
    EXPECT_EQ("SELECT * FROM t FETCH FIRST ROWS WITH TIES",
              print_stmt("SELECT * FROM t FETCH FIRST ROWS WITH TIES"));
    EXPECT_EQ("SELECT * FROM t ORDER BY a LIMIT 10",
              print_stmt("SELECT * FROM t ORDER BY a LIMIT 10"));
}

TEST(SqlPrinter, WithAndExplain) {
    EXPECT_EQ("WITH RECURSIVE t (x) AS (SELECT 1) SELECT x FROM t",
              print_stmt("WITH RECURSIVE t(x) AS (SELECT 1) SELECT x FROM t"));
    EXPECT_EQ("EXPLAIN ANALYZE SELECT 1", print_stmt("EXPLAIN ANALYZE SELECT 1"));
    EXPECT_EQ("EXPLAIN (FORMAT JSON) SELECT 1", print_stmt("EXPLAIN (FORMAT JSON) SELECT 1"));
}

TEST(SqlPrinter, SparkIdentifierQuoting) {
    EXPECT_EQ("SELECT `a b` FROM `my table`",
              print_stmt("SELECT \"a b\" FROM \"my table\"", dialect::spark()));
    EXPECT_EQ("SELECT `a\"b` FROM t", print_stmt("SELECT \"a\"\"b\" FROM t", dialect::spark()));
    EXPECT_EQ("SELECT `a``b` FROM t", print_stmt("SELECT \"a`b\" FROM t", dialect::spark()));
    // Trino keeps the raw quoted text.
    EXPECT_EQ("SELECT \"a b\" FROM t", print_stmt("SELECT \"a b\" FROM t"));
}

TEST(SqlPrinter, BacktickAndUtf8Identifiers) {
    EXPECT_EQ("SELECT \"a`b\" FROM t", print_stmt("SELECT `a``b` FROM t"));
    EXPECT_EQ("SELECT \"商品名称\" FROM \"订单 表\"",
              print_stmt("SELECT `商品名称` FROM `订单 表`"));
    EXPECT_EQ("SELECT `商品名称` FROM `订单 表`",
              print_stmt("SELECT \"商品名称\" FROM \"订单 表\"", dialect::spark()));
}

TEST(SqlPrinter, SparkIlikeRewrite) {
    EXPECT_EQ("SELECT LOWER(a) LIKE LOWER('x%') FROM t",
              print_stmt("SELECT a ILIKE 'x%' FROM t", dialect::spark()));
    EXPECT_EQ("SELECT * FROM t WHERE LOWER(a) NOT LIKE LOWER('x%') ESCAPE '!'",
              print_stmt("SELECT * FROM t WHERE a NOT ILIKE 'x%' ESCAPE '!'", dialect::spark()));
    EXPECT_EQ("SELECT a ILIKE 'x%' FROM t", print_stmt("SELECT a ILIKE 'x%' FROM t"));
}

TEST(SqlPrinter, SparkTryCastPreservesSemantics) {
    EXPECT_EQ("SELECT TRY_CAST(x AS DECIMAL(10, 2)) FROM t",
              print_stmt("SELECT TRY_CAST(x AS DECIMAL(10,2)) FROM t", dialect::spark()));
    EXPECT_EQ("SELECT TRY_CAST(x AS INT) FROM t", print_stmt("SELECT TRY_CAST(x AS INT) FROM t"));
    const dialect::Dialect without_try_cast{
        .name = "without-try-cast", .identifier_quote = '"', .ilike = true, .try_cast = false};
    EXPECT_THROW(print_expr("TRY_CAST(x AS INTEGER)", without_try_cast), std::invalid_argument);
}

TEST(SqlPrinter, Trino476ScalarAndTemporalForms) {
    EXPECT_EQ("CURRENT_DATE", print_expr("current_date()"));
    EXPECT_EQ("CURRENT_TIMESTAMP", print_expr("current_timestamp()"));
    EXPECT_EQ("CURRENT_TIMESTAMP(6)", print_expr("current_timestamp(6)"));
    expect_expression_round_trip("date_sub(CURRENT_DATE(), 1)");
    EXPECT_EQ("CURRENT_ROLE", print_expr("current_role"));
    EXPECT_EQ("EXTRACT(DAY_OF_MONTH FROM x)", print_expr("extract(day_of_month from x)"));
    EXPECT_EQ("NORMALIZE(x)", print_expr("normalize(x)"));
    EXPECT_EQ("NORMALIZE(x, NFKC)", print_expr("normalize(x, nfkc)"));
    EXPECT_EQ("DOUBLE PRECISION 'abc'", print_expr("double precision 'abc'"));
    EXPECT_EQ("lead(x, 1) IGNORE NULLS OVER ()", print_expr("lead(x, 1) ignore nulls over ()"));
    EXPECT_EQ("RUNNING last(x, 1)", print_expr("running last(x, 1)"));
    EXPECT_EQ("SELECT * FROM t FOR VERSION AS OF 'v1'",
              print_stmt("select * from t for version as of 'v1'"));
}

} // namespace
} // namespace pl::prism::printer
