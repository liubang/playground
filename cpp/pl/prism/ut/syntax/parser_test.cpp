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

#include <algorithm>
#include <string>
#include <string_view>

#include "cpp/pl/prism/syntax/ast_dump.h"
#include "cpp/pl/prism/syntax/parser.h"
#include "gtest/gtest.h"

namespace pl::prism::syntax {
namespace {

std::string dump_statement(std::string_view sql) {
    Parser parser(sql);
    ParseResult result = parser.parse_statement();
    if (!result.ok()) {
        ADD_FAILURE() << "parse failed for: " << sql << "\n  error: " << result.errors[0].message
                      << " at line " << result.errors[0].line << ", column "
                      << result.errors[0].column;
        return {};
    }
    return dump(result.root);
}

std::string dump_script(std::string_view sql) {
    Parser parser(sql);
    ParseResult result = parser.parse_script();
    if (!result.ok()) {
        ADD_FAILURE() << "script parse failed for: " << sql
                      << "\n  error: " << result.errors[0].message;
        return {};
    }
    return dump(result.root);
}

std::string dump_statement_tree(std::string_view sql, const AstTreeDumpOptions& options = {}) {
    Parser parser(sql);
    ParseResult result = parser.parse_statement();
    if (!result.ok()) {
        ADD_FAILURE() << "parse failed for: " << sql;
        return {};
    }
    return dump_tree(result.root, options);
}

std::string dump_expression(std::string_view sql) {
    Parser parser(sql);
    ParseResult result = parser.parse_expression();
    if (!result.ok()) {
        ADD_FAILURE() << "parse failed for: " << sql << "\n  error: " << result.errors[0].message
                      << " at line " << result.errors[0].line << ", column "
                      << result.errors[0].column;
        return {};
    }
    return dump(result.root);
}

std::string dump_expression_tree(std::string_view sql, const AstTreeDumpOptions& options = {}) {
    Parser parser(sql);
    ParseResult result = parser.parse_expression();
    if (!result.ok()) {
        ADD_FAILURE() << "parse failed for: " << sql;
        return {};
    }
    return dump_tree(result.root, options);
}

bool has_error(std::string_view sql) {
    Parser parser(sql);
    return !parser.parse_statement().ok();
}

bool has_script_error(std::string_view sql) {
    Parser parser(sql);
    return !parser.parse_script().ok();
}

bool has_expression_error(std::string_view sql) {
    Parser parser(sql);
    return !parser.parse_expression().ok();
}

TEST(ParserTest, SelectLiteral) {
    EXPECT_EQ("(query (spec (select (col 1))))", dump_statement("SELECT 1"));
    EXPECT_EQ("(query (spec (select (col 0L) (col 42l) (col 0D) (col 42d))))",
              dump_statement("SELECT 0L, 42l, 0D, 42d"));
}

TEST(ParserTest, CreateTableAs) {
    EXPECT_EQ("(create-table-as target (query (spec (select (col a)) (from (table source)))))",
              dump_statement("CREATE TABLE target AS SELECT a FROM source"));
    EXPECT_EQ("(create-table-as target if-not-exists "
              "(query (spec (select (col a)) (from (table source)))))",
              dump_statement("CREATE TABLE IF NOT EXISTS target AS SELECT a FROM source"));
    EXPECT_TRUE(has_error("CREATE TABLE IF EXISTS target AS SELECT 1"));
    const std::string dumped = dump_statement(
        "CREATE TABLE target AS WITH item AS (SELECT 1 AS value) SELECT value FROM item");
    EXPECT_NE(dumped.find("(create-table-as target (query (with"), std::string::npos) << dumped;
    EXPECT_TRUE(has_error("CREATE TABLE target SELECT 1"));
}

TEST(ParserTest, ShowMetadataStatements) {
    EXPECT_EQ("(show partitions app.table_name)", dump_statement("SHOW PARTITIONS app.table_name"));
    EXPECT_EQ("(show create-table app.table_name)",
              dump_statement("show create table app.table_name"));
    EXPECT_EQ("(show partitions \"app\".\"table\")",
              dump_statement("SHOW PARTITIONS \"app\".\"table\""));
    EXPECT_NE(dump_statement_tree("SHOW CREATE TABLE app.table_name").find("show"),
              std::string::npos);

    EXPECT_TRUE(has_error("SHOW"));
    EXPECT_TRUE(has_error("SHOW TABLES app"));
    EXPECT_TRUE(has_error("SHOW CREATE app.table_name"));
    EXPECT_TRUE(has_error("SHOW CREATE VIEW app.view_name"));
    EXPECT_TRUE(has_error("SHOW CREATE TABLE"));
    EXPECT_TRUE(has_error("SHOW PARTITIONS"));
    EXPECT_TRUE(has_error("SHOW PARTITIONS app.table_name unexpected"));
}

TEST(ParserTest, ScriptStatements) {
    EXPECT_EQ("(script (query (spec (select (col 1)))) (query (spec (select (col 2)))))",
              dump_script("SELECT 1; SELECT 2;"));
    EXPECT_EQ("(script (query (spec (select (col 1)))) (query (spec (select (col 2)))))",
              dump_script("SELECT 1 SELECT 2"));
    EXPECT_EQ("(query (spec (select (col 1))))", dump_script("SELECT 1;"));
    EXPECT_EQ("(script (show partitions catalog.schema.table_name) "
              "(show create-table catalog.schema.table_name))",
              dump_script("SHOW PARTITIONS catalog.schema.table_name; "
                          "SHOW CREATE TABLE catalog.schema.table_name"));

    Parser parser("CREATE TABLE target AS SELECT a FROM source SELECT a FROM source");
    const ParseResult result = parser.parse_script();
    ASSERT_TRUE(result.ok()) << (result.errors.empty() ? "" : result.errors[0].message);
    ASSERT_EQ(NodeKind::kScript, result.root->kind);
    const auto* script = result.root->as<Script>();
    ASSERT_EQ(2, script->statements.size);
    EXPECT_EQ(NodeKind::kCreateTableAs, script->statements[0]->kind);
    EXPECT_EQ(NodeKind::kQuery, script->statements[1]->kind);
}

TEST(ParserTest, ScriptBoundariesAreTokenAware) {
    Parser parser("SELECT ';' AS value; -- comment with ;\n"
                  "/* another ; comment */ SELECT 'second;value' AS value");
    const ParseResult result = parser.parse_script();
    ASSERT_TRUE(result.ok()) << (result.errors.empty() ? "" : result.errors[0].message);
    ASSERT_EQ(NodeKind::kScript, result.root->kind);
    EXPECT_EQ(2, result.root->as<Script>()->statements.size);

    EXPECT_FALSE(has_script_error("WITH item AS (SELECT 1 AS value) "
                                  "SELECT value FROM item; SELECT 2"));
    EXPECT_FALSE(has_script_error("SELECT 1;;; SELECT 2;;"));
    EXPECT_TRUE(has_error("SELECT 1; SELECT 2"));
    EXPECT_TRUE(has_error("SELECT 1 SELECT 2"));
    EXPECT_TRUE(has_script_error("SELECT 1 unexpected unexpected"));
    EXPECT_TRUE(has_script_error("SELECT 1; unexpected"));
    EXPECT_TRUE(has_script_error("SELECT 1; SET example = 'value'"));
}

TEST(ParserTest, SelectStarFromTable) {
    EXPECT_EQ("(query (spec (select *) (from (table t))))", dump_statement("SELECT * FROM t"));
}

TEST(ParserTest, QualifiedNames) {
    EXPECT_EQ("(query (spec (select (col a.b.c)) (from (table s.t))))",
              dump_statement("SELECT a.b.c FROM s.t"));
}

TEST(ParserTest, PrefixedStar) {
    EXPECT_EQ("(query (spec (select t.*) (from (table t))))", dump_statement("SELECT t.* FROM t"));
}

TEST(ParserTest, SelectAliases) {
    EXPECT_EQ("(query (spec (select (col a) (col b c) (col d e))))",
              dump_statement("SELECT a, b AS c, d e"));
    EXPECT_EQ("(query (spec (select (col (call MAX x) at) (col (call SUM x) over)) "
              "(from (table t))))",
              dump_statement("SELECT MAX(x) at, SUM(x) over FROM t"));
    EXPECT_EQ("(query (spec (select (col (call SUM x (over w)) s)) (from (table t)) "
              "(win (wdef w (over)))))",
              dump_statement("SELECT SUM(x) OVER w AS s FROM t WINDOW w AS ()"));
    EXPECT_EQ("(query (spec (select (col a window)) (from (table t))))",
              dump_statement("SELECT a window FROM t"));
}

TEST(ParserTest, HiveNumericLeadingNames) {
    EXPECT_EQ("(query (spec (select (col amount 20_metric_value) (col id 1v1_result_count))))",
              dump_statement("SELECT amount AS 20_metric_value, id AS 1v1_result_count"));
    EXPECT_FALSE(has_error("WITH 36_window AS (SELECT 1 AS x) SELECT x FROM 36_window"));
    EXPECT_FALSE(has_error("SELECT 36_window.x FROM (SELECT 1 AS x) 36_window"));
    EXPECT_EQ("(query (spec (select (col 1d_metric_value)) (from (table t))))",
              dump_statement("SELECT 1d_metric_value FROM t"));
    EXPECT_EQ("(query (spec (select (col amount 20_adjusted_amount) "
              "(col (call COALESCE 3p_input_value 0)) (col 90_result)) (from (table t))))",
              dump_statement("SELECT amount 20_adjusted_amount, COALESCE(3p_input_value, 0), "
                             "90_result FROM t"));
    EXPECT_EQ("(query (spec (select (col 36_window.base_item_id)) (from (table 36_window))))",
              dump_statement("SELECT 36_window.base_item_id FROM 36_window"));
    EXPECT_TRUE(has_error("SELECT 1 AS 1.2x"));
}

TEST(ParserTest, DeepLogicalExpressionDump) {
    std::string sql = "x0";
    for (int i = 1; i <= 600; ++i) {
        sql += " OR x" + std::to_string(i);
    }
    const std::string dumped = dump_expression(sql);
    EXPECT_EQ(600, std::count(dumped.begin(), dumped.end(), ')'));
    EXPECT_NE(dumped.find("(or (or x0 x1) x2)"), std::string::npos);
    const std::string tree = dump_expression_tree(sql);
    EXPECT_NE(tree.find("x600"), std::string::npos);
}

TEST(ParserTest, ArithmeticPrecedence) {
    EXPECT_EQ("(+ 1 (* 2 3))", dump_expression("1 + 2 * 3"));
    EXPECT_EQ("(* (+ 1 2) 3)", dump_expression("(1 + 2) * 3"));
}

TEST(ParserTest, HiveBitwiseOperators) {
    EXPECT_EQ("(| a (^ b (& c (+ d e))))", dump_expression("a | b ^ c & d + e"));
    EXPECT_EQ("(<> (& flags 256) 0)", dump_expression("flags & 256 <> 0"));
    EXPECT_EQ("(^ (| a b) c)", dump_expression("(a | b) ^ c"));
}

TEST(ParserTest, ConcatBindsLooserThanAdditive) {
    EXPECT_EQ("(|| (+ a b) (- c d))", dump_expression("a + b || c - d"));
}

TEST(ParserTest, UnarySign) {
    EXPECT_EQ("(+ (neg x) (pos y))", dump_expression("-x + +y"));
}

TEST(ParserTest, LogicalPrecedence) {
    EXPECT_EQ("(or (and (= a 1) (<> b 2)) (not (isnull c)))",
              dump_expression("a = 1 AND b <> 2 OR NOT c IS NULL"));
}

TEST(ParserTest, BetweenAndAnd) {
    EXPECT_EQ("(and (between x 1 2) (= y 3))", dump_expression("x BETWEEN 1 AND 2 AND y = 3"));
    EXPECT_EQ("(notbetween x 1 2)", dump_expression("x NOT BETWEEN 1 AND 2"));
}

TEST(ParserTest, InPredicates) {
    EXPECT_EQ("(in x (list 1 2 3))", dump_expression("x IN (1, 2, 3)"));
    EXPECT_EQ("(notin x (subquery (query (spec (select (col y)) (from (table t))))))",
              dump_expression("x NOT IN (SELECT y FROM t)"));
}

TEST(ParserTest, LikePredicates) {
    EXPECT_EQ("(like a 'x%' (esc '!'))", dump_expression("a LIKE 'x%' ESCAPE '!'"));
    EXPECT_EQ("(notilike a 'x%')", dump_expression("a NOT ILIKE 'x%'"));
    EXPECT_EQ("(rlike a 'x.*')", dump_expression("a RLIKE 'x.*'"));
    EXPECT_EQ("(notregexp a 'x.*')", dump_expression("a NOT REGEXP 'x.*'"));
    EXPECT_EQ("(case (when (rlike a 'x.*') 1) (else 0))",
              dump_expression("CASE WHEN a RLIKE 'x.*' THEN 1 ELSE 0 END"));
}

TEST(ParserTest, DistinctFrom) {
    EXPECT_EQ("(isdistinct a b)", dump_expression("a IS DISTINCT FROM b"));
    EXPECT_EQ("(isnotdistinct a b)", dump_expression("a IS NOT DISTINCT FROM b"));
}

TEST(ParserTest, CaseExpressions) {
    EXPECT_EQ("(case x (when 1 'a') (when 2 'b') (else 'c'))",
              dump_expression("CASE x WHEN 1 THEN 'a' WHEN 2 THEN 'b' ELSE 'c' END"));
    EXPECT_EQ("(case (when (> x 1) 2))", dump_expression("CASE WHEN x > 1 THEN 2 END"));
}

TEST(ParserTest, NumericIntervals) {
    EXPECT_EQ("(interval 1 MINUTE)", dump_expression("INTERVAL 1 MINUTE"));
    EXPECT_EQ("(interval 2 HOURS)", dump_expression("INTERVAL 2 HOURS"));
    EXPECT_EQ("(interval 2 hours)", dump_expression("INTERVAL 2 hours"));
    EXPECT_EQ("(interval '1' YEARS TO MONTHS)", dump_expression("INTERVAL '1' YEARS TO MONTHS"));
    EXPECT_EQ("(interval '3' DAYS)", dump_expression("INTERVAL '3' DAYS"));
    EXPECT_EQ("(interval '4' MINUTES)", dump_expression("INTERVAL '4' MINUTES"));
    EXPECT_EQ("(interval '5' SECONDS)", dump_expression("INTERVAL '5' SECONDS"));
    EXPECT_EQ("(interval -1 HOUR)", dump_expression("INTERVAL -1 HOUR"));
    EXPECT_EQ("(call date_sub event_time (interval 1 MINUTE))",
              dump_expression("date_sub(event_time, INTERVAL 1 MINUTE)"));
    EXPECT_TRUE(has_expression_error("INTERVAL 1 FOO"));
}

TEST(ParserTest, Utf8Identifiers) {
    EXPECT_EQ("(query (spec (select (col 城市) (col 日期)) (from (table 示例表))))",
              dump_statement("SELECT 城市, 日期 FROM 示例表"));
    EXPECT_EQ("城市_ndv", dump_expression("城市_ndv"));
    EXPECT_EQ("café", dump_expression("café"));
}

TEST(ParserTest, Casts) {
    EXPECT_EQ("(cast x DECIMAL(10,2))", dump_expression("CAST(x AS DECIMAL(10,2))"));
    EXPECT_EQ("(trycast x VARCHAR)", dump_expression("TRY_CAST(x AS VARCHAR)"));
    EXPECT_EQ("(cast x ARRAY(BIGINT))", dump_expression("CAST(x AS ARRAY(BIGINT))"));
    EXPECT_EQ("(cast x ARRAY(BIGINT))", dump_expression("CAST(x AS ARRAY<BIGINT>)"));
    EXPECT_EQ("(cast x MAP(VARCHAR, ARRAY(BIGINT)))",
              dump_expression("CAST(x AS MAP<VARCHAR, ARRAY<BIGINT>>)"));
    EXPECT_EQ("(cast x ROW(sids ARRAY(VARCHAR)))",
              dump_expression("CAST(x AS ROW(sids ARRAY(VARCHAR)))"));
    EXPECT_EQ("(cast x ROW(a INT, b VARCHAR(3)))",
              dump_expression("CAST(x AS ROW(a INT, b VARCHAR(3)))"));
    EXPECT_EQ("(cast x DOUBLE PRECISION)", dump_expression("CAST(x AS DOUBLE PRECISION)"));
    EXPECT_EQ("(cast x TIMESTAMP WITH TIME ZONE)",
              dump_expression("CAST(x AS TIMESTAMP WITH TIME ZONE)"));
}

TEST(ParserTest, FunctionCalls) {
    EXPECT_EQ("(call count *)", dump_expression("count(*)"));
    EXPECT_EQ("(call count distinct x)", dump_expression("count(distinct x)"));
    EXPECT_EQ("(call sys.fn a b)", dump_expression("sys.fn(a, b)"));
    EXPECT_EQ("(call now)", dump_expression("now()"));
}

TEST(ParserTest, NamedAndMethodCalls) {
    EXPECT_EQ("(call f 1 2 (arg x 3))", dump_expression("f(1, 2, x => 3)"));
    EXPECT_EQ("(call substr (arg string 'hello') (arg \"from\" 2))",
              dump_expression("substr(string => 'hello', \"from\" => 2)"));
    EXPECT_EQ("(static-method bigint parse '42')", dump_expression("bigint::parse('42')"));
    EXPECT_EQ("(static-method cat.sch.t method)", dump_expression("cat.sch.t::method()"));
    EXPECT_EQ("(static-method bigint parse (arg value '42'))",
              dump_expression("bigint::parse(value => '42')"));
    EXPECT_EQ("(static-method t values)", dump_expression("t::values()"));
    EXPECT_EQ("(static-method t from)", dump_expression("t::from()"));
    EXPECT_EQ("(method 'hello' length)", dump_expression("('hello').length()"));
    EXPECT_EQ("(method (call upper 'a') length)", dump_expression("upper('a').length()"));
    EXPECT_EQ("(method x contains (arg element 1))", dump_expression("(x).contains(element => 1)"));
    EXPECT_EQ("(method 1 select)", dump_expression("(1).select()"));
    EXPECT_EQ("(call \"if\" (arg cond true) 1 2)", dump_expression("\"if\"(cond => true, 1, 2)"));
}

TEST(ParserTest, WindowFunction) {
    EXPECT_EQ("(call sum x (over (part k) (order (item v desc nulls last)) "
              "(frame ROWS (start (preceding 1)) (end (current row)))))",
              dump_expression("sum(x) OVER (PARTITION BY k ORDER BY v DESC NULLS LAST "
                              "ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)"));
    EXPECT_EQ("(call rank (over (order (item x)) "
              "(frame RANGE (start (unbounded preceding)) (end (unbounded following)))))",
              dump_expression("rank() OVER (ORDER BY x RANGE BETWEEN UNBOUNDED PRECEDING "
                              "AND UNBOUNDED FOLLOWING)"));
    EXPECT_EQ("(call sum x (over (frame ROWS (start (preceding 2)))))",
              dump_expression("sum(x) OVER (ROWS 2 PRECEDING)"));
    EXPECT_EQ("(call row_number (over))", dump_expression("row_number() OVER ()"));
}

TEST(ParserTest, SubscriptAndDereference) {
    EXPECT_EQ("(subscript arr 1)", dump_expression("arr[1]"));
    EXPECT_EQ("(subscript (subscript arr 1) 2)", dump_expression("arr[1][2]"));
    EXPECT_EQ("(subscript a 1).b", dump_expression("a[1].b"));
}

TEST(ParserTest, Lambda) {
    EXPECT_EQ("(lambda () x)", dump_expression("() -> x"));
    EXPECT_EQ("(lambda (x) (+ x 1))", dump_expression("x -> x + 1"));
    EXPECT_EQ("(lambda (a b) (+ a b))", dump_expression("(a, b) -> a + b"));
    EXPECT_EQ("(call map_filter m (lambda (k v) (> v 0)))",
              dump_expression("map_filter(m, (k, v) -> v > 0)"));
}

TEST(ParserTest, UniquePredicate) {
    EXPECT_EQ("(unique (query (spec (select (col a)) (from (table t)))))",
              dump_expression("UNIQUE (SELECT a FROM t)"));
    EXPECT_EQ("(not (unique (query (spec (select (col a)) (from (table t))))))",
              dump_expression("NOT UNIQUE (SELECT a FROM t)"));
    EXPECT_NE(std::string::npos,
              dump_expression("UNIQUE ((SELECT a FROM t))").find("(call UNIQUE (subquery"));
    EXPECT_NE(std::string::npos,
              dump_expression("unique((SELECT 1), 2)").find("(call unique (subquery"));
    EXPECT_NE(std::string::npos,
              dump_expression("unique((SELECT 1) + 1)").find("(call unique (+ (subquery"));
    EXPECT_EQ("(call unique)", dump_expression("unique()"));
    EXPECT_EQ("(call unique x)", dump_expression("unique(x)"));
    EXPECT_EQ("(call UNIQUE 1)", dump_expression("UNIQUE(1)"));
}

TEST(ParserTest, RowAndArray) {
    EXPECT_EQ("(row 1 'a' true)", dump_expression("(1, 'a', true)"));
    EXPECT_EQ("(row 1 2)", dump_expression("ROW(1, 2)"));
    EXPECT_EQ("(array 1 2)", dump_expression("ARRAY[1, 2]"));
    EXPECT_EQ("(array)", dump_expression("ARRAY[]"));
}

TEST(ParserTest, Literals) {
    EXPECT_EQ("null", dump_expression("NULL"));
    EXPECT_EQ("true", dump_expression("TRUE"));
    EXPECT_EQ("(interval '1' DAY)", dump_expression("INTERVAL '1' DAY"));
    EXPECT_EQ("(interval -'1-2' YEAR TO MONTH)", dump_expression("INTERVAL -'1-2' YEAR TO MONTH"));
    EXPECT_EQ("DATE '2024-01-01'", dump_expression("DATE '2024-01-01'"));
    EXPECT_EQ("TIMESTAMP '2024-01-01 00:00:00'",
              dump_expression("TIMESTAMP '2024-01-01 00:00:00'"));
}

TEST(ParserTest, ScalarSubqueryAndExists) {
    EXPECT_EQ("(= (subquery (query (spec (select (col city_filter)) (from (table P0))))) '')",
              dump_expression("((SELECT city_filter FROM P0) = '')"));
    EXPECT_EQ("(subquery (query (spec (select (col (call max x))) (from (table t)))))",
              dump_expression("(SELECT max(x) FROM t)"));
    EXPECT_EQ("(exists (query (spec (select (col 1)) (from (table t)) (where (= a b)))))",
              dump_expression("EXISTS (SELECT 1 FROM t WHERE a = b)"));
}

TEST(ParserTest, TableAliases) {
    EXPECT_EQ("(query (spec (select *) (from (table t1) (alias (table t2) u (x y)))))",
              dump_statement("SELECT * FROM t1, t2 AS u (x, y)"));
}

TEST(ParserTest, Joins) {
    EXPECT_EQ("(query (spec (select *) (from (join CROSS (join LEFT (join INNER (table a) "
              "(table b) (on (= a.x b.x))) (table c) (using (id))) (table d)))))",
              dump_statement("SELECT * FROM a JOIN b ON a.x = b.x LEFT JOIN c USING (id) "
                             "CROSS JOIN d"));
    EXPECT_EQ("(query (spec (select *) (from (join NATURAL INNER (table a) (table b)))))",
              dump_statement("SELECT * FROM a NATURAL JOIN b"));
    EXPECT_EQ("(query (spec (select *) (from (join FULL (table a) (table b) (on true)))))",
              dump_statement("SELECT * FROM a FULL OUTER JOIN b ON true"));
}

TEST(ParserTest, NearestRelation) {
    EXPECT_EQ("(query (spec (select *) (from (join CROSS (table trades) "
              "(nearest (table quotes) (where (= quotes.symbol trades.symbol)) "
              "(match (<= quotes.ts trades.ts)))))))",
              dump_statement("SELECT * FROM trades CROSS JOIN NEAREST (FROM quotes "
                             "WHERE quotes.symbol = trades.symbol MATCH quotes.ts <= trades.ts)"));
    EXPECT_NE(std::string::npos,
              dump_statement("SELECT * FROM NEAREST (FROM quotes MATCH quotes.ts <= trades.ts) n")
                  .find("(alias (nearest (table quotes) (match (<= quotes.ts trades.ts))) n)"));
    EXPECT_NE(std::string::npos,
              dump_statement("SELECT * FROM NEAREST (FROM quotes WHERE true "
                             "MATCH UNIQUE (SELECT a FROM t))")
                  .find("(nearest (table quotes) (where true) (match (unique"));
    EXPECT_NE(
        std::string::npos,
        dump_statement("SELECT * FROM NEAREST (FROM quotes "
                       "WHERE ROW(quotes.symbol) MATCH (SELECT symbol FROM quotes) MATCH true)")
            .find("(where (match (row quotes.symbol)"));
    EXPECT_NE(std::string::npos,
              dump_statement("SELECT * FROM NEAREST (FROM (quotes match) MATCH true)")
                  .find("(nearest (alias (table quotes) match) (match true))"));
    EXPECT_NE(std::string::npos,
              dump_statement("SELECT * FROM NEAREST "
                             "(FROM (SELECT * FROM quotes match) MATCH true)")
                  .find("(from (alias (table quotes) match))"));
    EXPECT_NE(std::string::npos,
              dump_statement("SELECT * FROM NEAREST "
                             "(FROM a JOIN b match ON a.id = b.id MATCH true)")
                  .find("(join INNER (table a) (alias (table b) match)"));
    EXPECT_NE(std::string::npos,
              dump_statement("SELECT * FROM NEAREST (FROM quotes "
                             "WHERE EXISTS (SELECT 1 FROM quotes match) MATCH true)")
                  .find("(where (exists"));
    EXPECT_NE(std::string::npos,
              dump_statement("SELECT * FROM NEAREST (FROM q match MATCH + true)")
                  .find("(nearest (alias (table q) match) (match (pos true)))"));
}

TEST(ParserTest, HiveTableFunctionKeywordsAsRelationAliases) {
    EXPECT_FALSE(has_error("SELECT item FROM (SELECT items FROM t) plan "
                           "LATERAL VIEW EXPLODE(items) sales AS item"));
    EXPECT_FALSE(has_error("SELECT * FROM a JOIN (SELECT 1 AS id) keep ON keep.id = a.id"));
}

TEST(ParserTest, TableSubquery) {
    EXPECT_EQ("(query (spec (select *) (from (alias (tsub (query (spec (select (col 1))))) "
              "t))))",
              dump_statement("SELECT * FROM (SELECT 1) t"));
}

TEST(ParserTest, ParenthesizedRelationStartingWithNestedQuery) {
    EXPECT_FALSE(has_error("SELECT * FROM (((SELECT 1 AS id) UNION ALL (SELECT 2 AS id)) a1 "
                           "LEFT JOIN (SELECT 1 AS id) a2 ON a1.id = a2.id)"));
    EXPECT_FALSE(has_error("SELECT * FROM ((SELECT 1) UNION ALL (SELECT 2)) AS u"));
}

TEST(ParserTest, Unnest) {
    EXPECT_EQ("(query (spec (select *) (from (alias (unnest-ord arr) u (x n)))))",
              dump_statement("SELECT * FROM UNNEST(arr) WITH ORDINALITY AS u (x, n)"));
    EXPECT_EQ("(query (spec (select *) (from (unnest a b))))",
              dump_statement("SELECT * FROM UNNEST(a, b)"));
}

TEST(ParserTest, FullQueryPipeline) {
    EXPECT_EQ("(query (spec (select (col k) (col (call count *) c)) (from (table t)) "
              "(where (> x 1)) (group k) (having (> (call count *) 2))) "
              "(order (item c desc)) (offset 5) (limit 10))",
              dump_statement("SELECT k, count(*) c FROM t WHERE x > 1 GROUP BY k "
                             "HAVING count(*) > 2 ORDER BY c DESC OFFSET 5 LIMIT 10"));
}

TEST(ParserTest, SelectDistinct) {
    EXPECT_EQ("(query (spec (select distinct (col a)) (from (table t))))",
              dump_statement("SELECT DISTINCT a FROM t"));
    EXPECT_EQ("(query (spec (select (col a)) (from (table t))))",
              dump_statement("SELECT ALL a FROM t"));
}

TEST(ParserTest, SetOperations) {
    EXPECT_EQ("(query (except (union all (spec (select (col 1))) (spec (select (col 2)))) "
              "(spec (select (col 3)))))",
              dump_statement("SELECT 1 UNION ALL SELECT 2 EXCEPT SELECT 3"));
    // INTERSECT binds tighter than UNION
    EXPECT_EQ("(query (union (spec (select (col 1))) "
              "(intersect (spec (select (col 2))) (spec (select (col 3))))))",
              dump_statement("SELECT 1 UNION SELECT 2 INTERSECT SELECT 3"));
    EXPECT_EQ("(query (query (union (spec (select (col 1))) (spec (select (col 2))))) "
              "(order (item 1)) (limit 1))",
              dump_statement("(SELECT 1 UNION SELECT 2) ORDER BY 1 LIMIT 1"));
}

TEST(ParserTest, WithClause) {
    EXPECT_EQ("(query (with (wq x (query (spec (select (col 1))))) "
              "(wq y (a b) (query (spec (select (col 2) (col 3)))))) "
              "(spec (select *) (from (table x))))",
              dump_statement("WITH x AS (SELECT 1), y (a, b) AS (SELECT 2, 3) "
                             "SELECT * FROM x"));
    EXPECT_EQ("(query (with recursive (wq r (query (spec (select (col 1)))))) "
              "(spec (select *) (from (table r))))",
              dump_statement("WITH RECURSIVE r AS (SELECT 1) SELECT * FROM r"));
}

TEST(ParserTest, Values) {
    EXPECT_EQ("(query (values (row 1 'a') (row 2 'b')))",
              dump_statement("VALUES (1, 'a'), (2, 'b')"));
    EXPECT_EQ("(query (spec (select *) (from (alias (tsub (query (values (row 1 2)))) v "
              "(x y)))))",
              dump_statement("SELECT * FROM (VALUES (1, 2)) AS v (x, y)"));
}

TEST(ParserTest, GroupByRollupAndCube) {
    EXPECT_EQ("(query (spec (select (col k)) (from (table t)) (group (call ROLLUP a b))))",
              dump_statement("SELECT k FROM t GROUP BY ROLLUP (a, b)"));
    EXPECT_EQ("(query (spec (select (col k)) (from (table t)) (group a (call CUBE b c))))",
              dump_statement("SELECT k FROM t GROUP BY a, CUBE (b, c)"));
}

TEST(ParserTest, HiveGroupByWithRollupAndCube) {
    EXPECT_EQ("(query (spec (select (col a)) (from (table t)) "
              "(group (call GROUPING SETS (row a b c) (row a b) (row a) (row)))))",
              dump_statement("SELECT a FROM t GROUP BY a, b, c WITH ROLLUP"));
    EXPECT_EQ("(query (spec (select (col a)) (from (table t)) "
              "(group (call CUBE a b c))))",
              dump_statement("SELECT a FROM t GROUP BY a, b, c WITH CUBE"));
    EXPECT_TRUE(has_error("SELECT a FROM t GROUP BY a WITH UNKNOWN"));
}

TEST(ParserTest, LimitAll) {
    EXPECT_EQ("(query (spec (select (col x)) (from (table t))))",
              dump_statement("SELECT x FROM t LIMIT ALL"));
}

TEST(ParserTest, TrailingSemicolon) {
    EXPECT_EQ("(query (spec (select (col 1))))", dump_statement("SELECT 1;"));
    EXPECT_EQ("(query (spec (select (col 1))))", dump_statement("SELECT 1;;"));
    EXPECT_EQ("(query (spec (select (col 1))))", dump_statement("SELECT 1; ;"));
    EXPECT_TRUE(has_error("SELECT 1; SELECT 2"));
}

TEST(ParserTest, StringLiteralVariants) {
    EXPECT_EQ("(query (spec (select (col 'it''s') (col X'ff') (col U&'d6'))))",
              dump_statement("SELECT 'it''s', X'ff', U&'d6'"));
}

TEST(ParserTest, Errors) {
    EXPECT_TRUE(has_error("SELECT FROM"));
    EXPECT_TRUE(has_error("SELECT 1 +"));
    EXPECT_TRUE(has_error("SELECT * FORM t"));
    EXPECT_TRUE(has_error("SELECT * FROM t WHERE"));
    EXPECT_TRUE(has_error("SELECT CASE WHEN x THEN 1 FROM t"));
    EXPECT_FALSE(has_error("SELECT 1"));
}

TEST(ParserTest, ErrorPosition) {
    Parser parser("SELECT 1 +");
    ParseResult result = parser.parse_statement();
    ASSERT_FALSE(result.ok());
    EXPECT_EQ(1, result.errors[0].line);
    EXPECT_EQ(11, result.errors[0].column); // EOF after "SELECT 1 +"
}

TEST(ParserTest, TableStatement) {
    EXPECT_EQ("(query (table s.t))", dump_statement("TABLE s.t"));
    EXPECT_EQ("(query (union all (table t) (table u)))",
              dump_statement("TABLE t UNION ALL TABLE u"));
}

TEST(ParserTest, Lateral) {
    EXPECT_EQ("(query (spec (select *) (from (table t) (alias (lateral "
              "(query (spec (select (col a)) (from (table u)) (where (= u.id t.id))))) l))))",
              dump_statement("SELECT * FROM t, LATERAL (SELECT a FROM u WHERE u.id = t.id) l"));
}

TEST(ParserTest, LateralView) {
    EXPECT_EQ("(query (spec (select (col item)) (from (lateral-view (table t) "
              "(call EXPLODE items) (as (item))))))",
              dump_statement("SELECT item FROM t LATERAL VIEW EXPLODE(items) AS item"));
    EXPECT_EQ("(query (spec (select (col pos) (col item)) (from (lateral-view outer (table t) "
              "(call POSEXPLODE items) p (as (pos item))))))",
              dump_statement(
                  "SELECT pos, item FROM t LATERAL VIEW OUTER POSEXPLODE(items) p AS pos, item"));
    EXPECT_FALSE(has_error("SELECT a, b FROM t LATERAL VIEW EXPLODE(xs) x AS a "
                           "LATERAL VIEW EXPLODE(ys) y AS b"));
    EXPECT_FALSE(has_error("SELECT item FROM a JOIN b ON a.id = b.id "
                           "LATERAL VIEW EXPLODE(a.items) AS item"));
    EXPECT_EQ(
        dump_statement("SELECT pos, item FROM t LATERAL VIEW POSEXPLODE(items) p AS pos, item"),
        dump_statement("SELECT pos, item FROM t LATERAL VIEW POSEXPLODE(items) p AS (pos, item)"));
}

TEST(ParserTest, HiveUdtfColumnAliases) {
    EXPECT_EQ("(query (spec (select (col (call posexplode items) (as (pos item)))) "
              "(from (table t))))",
              dump_statement("SELECT posexplode(items) AS (pos, item) FROM t"));
    EXPECT_TRUE(has_error("SELECT a AS (x) FROM t"));
}

TEST(ParserTest, TableSample) {
    EXPECT_EQ("(query (spec (select *) (from (sample BERNOULLI (table t) 50))))",
              dump_statement("SELECT * FROM t TABLESAMPLE BERNOULLI (50)"));
    EXPECT_EQ("(query (spec (select *) (from (alias (sample SYSTEM (table t) 25) s))))",
              dump_statement("SELECT * FROM t TABLESAMPLE SYSTEM (25) s"));
}

TEST(ParserTest, Explain) {
    EXPECT_EQ("(explain (query (spec (select (col 1)))))", dump_statement("EXPLAIN SELECT 1"));
    EXPECT_EQ("(explain analyze (query (spec (select (col 1)))))",
              dump_statement("EXPLAIN ANALYZE SELECT 1"));
    EXPECT_EQ("(explain analyze verbose (query (spec (select *) (from (table t)))))",
              dump_statement("EXPLAIN ANALYZE VERBOSE SELECT * FROM t"));
    EXPECT_EQ("(explain (opt TYPE LOGICAL) (opt FORMAT JSON) (query (spec (select (col 1)))))",
              dump_statement("EXPLAIN (TYPE LOGICAL, FORMAT JSON) SELECT 1"));
}

TEST(ParserTest, BooleanTest) {
    EXPECT_EQ("(istrue x)", dump_expression("x IS TRUE"));
    EXPECT_EQ("(notistrue x)", dump_expression("x IS NOT TRUE"));
    EXPECT_EQ("(isfalse x)", dump_expression("x IS FALSE"));
    EXPECT_EQ("(notisunknown x)", dump_expression("x IS NOT UNKNOWN"));
}

TEST(ParserTest, Trim) {
    EXPECT_EQ("(trim both ' abc ')", dump_expression("TRIM(' abc ')"));
    EXPECT_EQ("(trim both ' abc ')", dump_expression("TRIM(FROM ' abc ')"));
    EXPECT_EQ("(trim leading ' abc ')", dump_expression("TRIM(LEADING FROM ' abc ')"));
    EXPECT_EQ("(trim trailing ' ' ' abc ')", dump_expression("TRIM(TRAILING ' ' FROM ' abc ')"));
    EXPECT_EQ("(trim both 'x' col)", dump_expression("TRIM(BOTH 'x' FROM col)"));
}

TEST(ParserTest, SubstringSpecialForm) {
    EXPECT_EQ("(substr 'abc' 2)", dump_expression("SUBSTRING('abc' FROM 2)"));
    EXPECT_EQ("(substr 'abc' 2 1)", dump_expression("SUBSTRING('abc' FROM 2 FOR 1)"));
    EXPECT_EQ("(substr col a (+ b 1))", dump_expression("SUBSTRING(col FROM a FOR b + 1)"));
    EXPECT_EQ("(call SUBSTRING 'abc' 2 1)", dump_expression("SUBSTRING('abc', 2, 1)"));
}

TEST(ParserTest, PositionSpecialForm) {
    EXPECT_EQ("(position 'a' 'abc')", dump_expression("POSITION('a' IN 'abc')"));
    EXPECT_EQ("(position x y)", dump_expression("position(x in y)"));
}

TEST(ParserTest, OverlaySpecialForm) {
    EXPECT_EQ("(overlay 'abc' 'X' 2)", dump_expression("OVERLAY('abc' PLACING 'X' FROM 2)"));
    EXPECT_EQ("(overlay 'abc' 'XY' 2 1)",
              dump_expression("OVERLAY('abc' PLACING 'XY' FROM 2 FOR 1)"));
}

TEST(ParserTest, AtTimeZone) {
    EXPECT_EQ(
        "(attz TIMESTAMP '2012-10-31 01:00 UTC' 'America/Los_Angeles')",
        dump_expression("TIMESTAMP '2012-10-31 01:00 UTC' AT TIME ZONE 'America/Los_Angeles'"));
    EXPECT_EQ("(+ (attz x (interval '1' HOUR)) y)",
              dump_expression("x AT TIME ZONE INTERVAL '1' HOUR + y"));
}

TEST(ParserTest, HiveEquality) {
    EXPECT_EQ("(= status 2)", dump_expression("status == 2"));
    EXPECT_EQ("(and (= a.x b.x) (<> c 0))", dump_expression("a.x == b.x AND c != 0"));
}

TEST(ParserTest, QuantifiedComparison) {
    EXPECT_EQ("(qcmp = any x (query (spec (select (col y)) (from (table t)))))",
              dump_expression("x = ANY (SELECT y FROM t)"));
    EXPECT_EQ("(qcmp < some x (query (spec (select (col y)))))",
              dump_expression("x < SOME (SELECT y)"));
    EXPECT_EQ("(qcmp <> all x (query (spec (select (col y)))))",
              dump_expression("x <> ALL (SELECT y)"));
}

TEST(ParserTest, Parameter) {
    EXPECT_EQ("(query (spec (select (col ?) (col ?)) (from (table foo))))",
              dump_statement("SELECT ?, ? FROM foo"));
}

TEST(ParserTest, FilterClause) {
    EXPECT_EQ("(call array_agg x (filter (= x 1)))",
              dump_expression("array_agg(x) FILTER (WHERE x = 1)"));
}

TEST(ParserTest, AggregateOrderBy) {
    EXPECT_EQ("(call array_agg x (ord (item t.y)))", dump_expression("array_agg(x ORDER BY t.y)"));
}

TEST(ParserTest, NamedWindow) {
    EXPECT_FALSE(has_error("SELECT rank() OVER w WINDOW w AS (PARTITION BY x)"));
    EXPECT_EQ(
        "(query (spec (select (col (call rank (over w)))) (from (table t)) "
        "(win (wdef w (over (part x) (order (item y)))))))",
        dump_statement("SELECT rank() OVER w FROM t WINDOW w AS (PARTITION BY x ORDER BY y)"));
    EXPECT_EQ("(query (spec (select (col (call sum x (over (part a))))) (from (table t)) "
              "(win (wdef w (over (part a))) (wdef w2 (over (part b))))))",
              dump_statement("SELECT sum(x) OVER (PARTITION BY a) FROM t "
                             "WINDOW w AS (PARTITION BY a), w2 AS (PARTITION BY b)"));
}

TEST(ParserTest, FetchClause) {
    EXPECT_EQ("(query (spec (select *) (from (table t))) (fetch 2))",
              dump_statement("SELECT * FROM t FETCH FIRST 2 ROWS ONLY"));
    EXPECT_EQ("(query (spec (select *) (from (table t))) (fetch 3 ties))",
              dump_statement("SELECT * FROM t FETCH NEXT 3 ROWS WITH TIES"));
    EXPECT_EQ("(query (spec (select *) (from (table t))) (offset 2) (fetch 1))",
              dump_statement("SELECT * FROM t OFFSET 2 ROWS FETCH FIRST 1 ROW ONLY"));
}

TEST(ParserTest, LimitOffset) {
    EXPECT_EQ("(query (spec (select *) (from (table t))) (offset 5) (limit 10))",
              dump_statement("SELECT * FROM t LIMIT 10 OFFSET 5"));
    EXPECT_EQ("(query (spec (select *) (from (table t))) (offset 5) (limit 10))",
              dump_statement("SELECT * FROM t LIMIT 5, 10"));
    EXPECT_TRUE(has_error("SELECT * FROM t OFFSET 1 LIMIT 2 OFFSET 3"));
    EXPECT_TRUE(has_error("SELECT * FROM t OFFSET 1 LIMIT 2, 3"));
}

TEST(ParserTest, GroupingSets) {
    EXPECT_EQ("(query (spec (select (col a)) (from (table t)) "
              "(group (call GROUPING SETS (row a b) (row) (row c)))))",
              dump_statement("SELECT a FROM t GROUP BY GROUPING SETS ((a, b), (), (c))"));
    EXPECT_EQ("(query (spec (select (col a)) (from (table t)) "
              "(group a b (call GROUPING SETS (row a b) (row a) (row)))))",
              dump_statement("SELECT a FROM t GROUP BY a, b GROUPING SETS ((a, b), (a), ())"));
    EXPECT_EQ("(query (spec (select (col a)) (from (table t)) (group (row))))",
              dump_statement("SELECT a FROM t GROUP BY ()"));
}

TEST(ParserTest, Corresponding) {
    EXPECT_EQ("(query (union corresponding (spec (select (col a))) (spec (select (col a)))))",
              dump_statement("SELECT a UNION CORRESPONDING SELECT a"));
    EXPECT_EQ("(query (intersect corresponding (x y) (spec (select (col a))) "
              "(spec (select (col a)))))",
              dump_statement("SELECT a INTERSECT CORRESPONDING BY (x, y) SELECT a"));
}

TEST(ParserTest, GroupingOperation) {
    EXPECT_EQ("(grouping a b)", dump_expression("GROUPING(a, b)"));
    EXPECT_EQ("(query (spec (select (col (grouping a b))) (from (table t)) "
              "(group (call GROUPING SETS (row a) (row b)))))",
              dump_statement("SELECT GROUPING(a, b) FROM t GROUP BY GROUPING SETS ((a), (b))"));
}

TEST(ParserTest, NullifAsFunction) {
    EXPECT_EQ("(call nullif 42 87)", dump_expression("nullif(42, 87)"));
}

TEST(ParserTest, WindowInheritance) {
    EXPECT_EQ("(query (spec (select (col (call rank (over w)))) (from (table t)) "
              "(win (wdef w (over (part a))) (wdef w2 (over w (order (item b)))))))",
              dump_statement("SELECT rank() OVER w FROM t "
                             "WINDOW w AS (PARTITION BY a), w2 AS (w ORDER BY b)"));
}

TEST(ParserTest, OffsetNotSwallowedAsAlias) {
    EXPECT_EQ("(query (spec (select *) (from (table table1))) (offset 2))",
              dump_statement("SELECT * FROM table1 OFFSET 2 ROWS"));
    EXPECT_EQ("(query (spec (select *) (from (table table1))) (fetch 2))",
              dump_statement("SELECT * FROM table1 FETCH FIRST 2 ROWS ONLY"));
}

TEST(ParserTest, IntervalFieldPrecision) {
    EXPECT_EQ("(interval '1' YEAR(1))", dump_expression("INTERVAL '1' YEAR(1)"));
    EXPECT_EQ("(interval '1' YEAR(1) TO MONTH)", dump_expression("INTERVAL '1' YEAR(1) TO MONTH"));
    EXPECT_EQ("(interval '1' DAY(1) TO SECOND(2))",
              dump_expression("INTERVAL '1' DAY(1) TO SECOND(2)"));
    EXPECT_EQ("(interval '1' SECOND(1, 2))", dump_expression("INTERVAL '1' SECOND(1, 2)"));
}

TEST(ParserTest, DecimalTypedLiteral) {
    EXPECT_EQ("DECIMAL '12.34'", dump_expression("DECIMAL '12.34'"));
    EXPECT_EQ("DECIMAL '+.34'", dump_expression("DECIMAL '+.34'"));
    EXPECT_EQ("DECIMAL '-12'", dump_expression("DECIMAL '-12'"));
}

TEST(ParserTest, UnicodeStringWithUescape) {
    EXPECT_EQ("U&'hello!6d4B' UESCAPE '!'", dump_expression("U&'hello!6d4B' UESCAPE '!'"));
    EXPECT_EQ("U&'' UESCAPE ')'", dump_expression("U&'' UESCAPE ')'"));
    EXPECT_EQ("U&'hello\\8Bd5'", dump_expression("U&'hello\\8Bd5'"));
    for (std::string_view invalid : {"U&'hello\\8Bd5' UESCAPE ''",
                                     "U&'hello\\8Bd5' UESCAPE '%%'",
                                     "U&'hello\\8Bd5' UESCAPE ' '",
                                     "U&'hello\\8Bd5' UESCAPE '1'",
                                     "U&'hello\\8Bd5' UESCAPE '+'",
                                     "U&'hello\\8Bd5' UESCAPE ''''",
                                     "'abc' UESCAPE 'x'"}) {
        Parser parser(invalid);
        EXPECT_FALSE(parser.parse_expression().ok()) << invalid;
    }
}

TEST(ParserTest, BetweenSymmetry) {
    EXPECT_EQ("(between 1 2 3)", dump_expression("1 BETWEEN ASYMMETRIC 2 AND 3"));
    EXPECT_EQ("(between sym 1 2 3)", dump_expression("1 BETWEEN SYMMETRIC 2 AND 3"));
    EXPECT_EQ("(notbetween sym 1 2 3)", dump_expression("1 NOT BETWEEN SYMMETRIC 2 AND 3"));
}

TEST(ParserTest, AtLocal) {
    EXPECT_EQ("(atlocal TIMESTAMP '2012-10-31 01:00 UTC')",
              dump_expression("TIMESTAMP '2012-10-31 01:00 UTC' AT LOCAL"));
}

TEST(ParserTest, Listagg) {
    EXPECT_EQ("(listagg x (ord (item x)))",
              dump_expression("LISTAGG(x) WITHIN GROUP (ORDER BY x)"));
    EXPECT_EQ("(listagg distinct x (ord (item x)))",
              dump_expression("LISTAGG( DISTINCT x) WITHIN GROUP (ORDER BY x)"));
    EXPECT_EQ("(listagg x ',' (ord (item y)))",
              dump_expression("LISTAGG(x, ',') WITHIN GROUP (ORDER BY y)"));
    EXPECT_EQ("(listagg x ',' (overflow error) (ord (item x)))",
              dump_expression("LISTAGG(x, ',' ON OVERFLOW ERROR) WITHIN GROUP (ORDER BY x)"));
    EXPECT_EQ("(listagg x ',' (overflow truncate with) (ord (item x)))",
              dump_expression(
                  "LISTAGG(x, ',' ON OVERFLOW TRUNCATE WITH COUNT) WITHIN GROUP (ORDER BY x)"));
    EXPECT_EQ("(listagg x ',' (overflow truncate 'HIDDEN' without) (ord (item x)))",
              dump_expression("LISTAGG(x, ',' ON OVERFLOW TRUNCATE 'HIDDEN' WITHOUT COUNT) "
                              "WITHIN GROUP (ORDER BY x)"));
}

TEST(ParserTest, GroupByQuantifier) {
    EXPECT_EQ("(query (spec (select *) (from (table table1)) (group (auto))))",
              dump_statement("SELECT * FROM table1 GROUP BY ALL AUTO"));
    EXPECT_EQ("(query (spec (select *) (from (table table1)) (group distinct (auto))))",
              dump_statement("SELECT * FROM table1 GROUP BY DISTINCT AUTO"));
    EXPECT_EQ(
        "(query (spec (select *) (from (table table1)) "
        "(group (call GROUPING SETS (row a b) (row a) (row)) (call CUBE c) (call ROLLUP d))))",
        dump_statement("SELECT * FROM table1 GROUP BY ALL GROUPING SETS ((a, b), (a), ()), "
                       "CUBE (c), ROLLUP (d)"));
    EXPECT_EQ("(query (spec (select (col all)) (from (table t)) (group all)))",
              dump_statement("SELECT all FROM t GROUP BY all"));
}

TEST(ParserTest, AllSomeAnyAsIdentifiers) {
    EXPECT_EQ("(query (spec (select (col ALL) (col SOME) (col ANY)) (from (table t))))",
              dump_statement("SELECT ALL, SOME, ANY FROM t"));
    EXPECT_EQ("(query (spec (select (col x)) (from (table t))))",
              dump_statement("SELECT ALL x FROM t"));
    EXPECT_EQ("(query (spec (select (col all)) (from (table t))))",
              dump_statement("SELECT all FROM t"));
    EXPECT_EQ("(qcmp = all x (query (spec (select (col y)) (from (table t)))))",
              dump_expression("x = ALL (SELECT y FROM t)"));
}

TEST(ParserTest, MatchPredicate) {
    EXPECT_EQ("(match (row a b) (query (spec (select (col x) (col y)) (from (table t)))))",
              dump_expression("ROW(a, b) MATCH (SELECT x, y FROM t)"));
    EXPECT_EQ("(match simple (row a) (query (spec (select (col x)) (from (table t)))))",
              dump_expression("ROW(a) MATCH SIMPLE (SELECT x FROM t)"));
    EXPECT_EQ("(match partial (row a) (query (spec (select (col x)) (from (table t)))))",
              dump_expression("ROW(a) MATCH PARTIAL (SELECT x FROM t)"));
    EXPECT_EQ("(match unique (row a) (query (spec (select (col x)) (from (table t)))))",
              dump_expression("ROW(a) MATCH UNIQUE (SELECT x FROM t)"));
    EXPECT_EQ(
        "(match unique full (row a b) (query (spec (select (col x) (col y)) (from (table t)))))",
        dump_expression("ROW(a, b) MATCH UNIQUE FULL (SELECT x, y FROM t)"));
}

TEST(ParserTest, PartialWhenClause) {
    EXPECT_EQ("(case x (when (> _ 5) 'big') (when 0 'zero'))",
              dump_expression("CASE x WHEN > 5 THEN 'big' WHEN 0 THEN 'zero' END"));
    EXPECT_EQ("(case x (when (notbetween _ 1 4) 'a') (when (notin _ (list 0)) 'b') "
              "(when (notlike _ 'p') 'c') (when (notnull _) 'd') "
              "(when (isnotdistinct _ 1) 'e') (else 'f'))",
              dump_expression("CASE x WHEN NOT BETWEEN 1 AND 4 THEN 'a' WHEN NOT IN (0) THEN 'b' "
                              "WHEN NOT LIKE 'p' THEN 'c' WHEN IS NOT NULL THEN 'd' "
                              "WHEN IS NOT DISTINCT FROM 1 THEN 'e' ELSE 'f' END"));
    EXPECT_EQ("(case x (when (isnull _) 'unk') (when (like _ 'a%') 'a') (else 'other'))",
              dump_expression("CASE x WHEN IS NULL THEN 'unk' WHEN LIKE 'a%' THEN 'a' "
                              "ELSE 'other' END"));
}

TEST(ParserTest, RowDereferenceStar) {
    EXPECT_EQ("(query (spec (select (row 1 'a' true).*)))",
              dump_statement("SELECT ROW (1, 'a', true).*"));
    EXPECT_EQ("(query (spec (select (row 1 'a' true).* (as (f1 f2 f3)))))",
              dump_statement("SELECT ROW (1, 'a', true).* AS (f1, f2, f3)"));
    {
        Parser parser("SELECT 1 + A.*");
        EXPECT_FALSE(parser.parse_statement().ok());
    }
}

TEST(ParserTest, Trino476ScalarExpressions) {
    EXPECT_EQ("(current CURRENT_DATE)", dump_expression("CURRENT_DATE()"));
    EXPECT_EQ("(current CURRENT_TIMESTAMP)", dump_expression("CURRENT_TIMESTAMP()"));
    EXPECT_EQ("(current CURRENT_TIMESTAMP 6)", dump_expression("CURRENT_TIMESTAMP(6)"));
    EXPECT_EQ("(current LOCALTIME)", dump_expression("LOCALTIME"));
    EXPECT_EQ("(current CURRENT_USER)", dump_expression("CURRENT_USER"));
    EXPECT_EQ("(current CURRENT_ROLE)", dump_expression("CURRENT_ROLE"));
    EXPECT_EQ("(extract DAY_OF_MONTH x)", dump_expression("EXTRACT(DAY_OF_MONTH FROM x)"));
    EXPECT_EQ("(normalize 'abc' NFC)", dump_expression("NORMALIZE('abc')"));
    EXPECT_EQ("(normalize 'abc' NFKD explicit)", dump_expression("NORMALIZE('abc', NFKD)"));
    EXPECT_EQ("DOUBLE PRECISION 'abc'", dump_expression("DOUBLE PRECISION 'abc'"));
    EXPECT_EQ("(call lead x 1 ignore-nulls (over))",
              dump_expression("lead(x, 1) IGNORE NULLS OVER ()"));
    EXPECT_EQ("(call LAST running x 1)", dump_expression("RUNNING LAST(x, 1)"));
    EXPECT_TRUE(has_expression_error("CURRENT_DATE(3)"));
    EXPECT_TRUE(has_expression_error("EXTRACT(not_a_field FROM x)"));
    EXPECT_TRUE(has_expression_error("lead(x) IGNORE NULLS"));
}

TEST(ParserTest, ContextualKeywordsCanBeIdentifiers) {
    EXPECT_EQ("(query (spec (select (col array)) (from (table t))))",
              dump_statement("SELECT array FROM t"));
    const std::string dumped = dump_statement(
        "SELECT analyze, array, at, current, execute, explain, interval, limit, to FROM t");
    EXPECT_NE(std::string::npos, dumped.find("(col analyze)"));
    EXPECT_NE(std::string::npos, dumped.find("(col limit)"));
    EXPECT_EQ("(array 1 2)", dump_expression("ARRAY[1, 2]"));
    EXPECT_EQ("(interval '1' DAY(2) TO SECOND(3))",
              dump_expression("INTERVAL '1' DAY(2) TO SECOND(3)"));
    EXPECT_TRUE(has_expression_error("INTERVAL '1' FOO"));
    EXPECT_TRUE(has_expression_error("INTERVAL '1' DAY(1.5)"));
}

TEST(ParserTest, PredicateAndTableQueryGrammar) {
    EXPECT_TRUE(has_expression_error("a = b = c"));
    EXPECT_EQ("(subquery (query (table t)))", dump_expression("(TABLE t)"));
    EXPECT_EQ("(in x (subquery (query (table t))))", dump_expression("x IN (TABLE t)"));
    EXPECT_EQ("(query (spec (select (col 1))) (offset 1))", dump_statement("SELECT 1 OFFSET 1"));
}

TEST(ParserTest, TemporalTable) {
    EXPECT_EQ("(query (spec (select *) (from (table t (asof TIMESTAMP TIMESTAMP '2021-03-01')))))",
              dump_statement("SELECT * FROM t FOR TIMESTAMP AS OF TIMESTAMP '2021-03-01'"));
    EXPECT_EQ("(query (spec (select *) (from (table t (asof VERSION 'v1')))))",
              dump_statement("SELECT * FROM t FOR VERSION AS OF 'v1'"));
}

TEST(ParserTest, TableFunctionInvocation) {
    EXPECT_EQ("(query (spec (select *) (from (ptf-ord system.sequence (ptfarg start 1) (ptfarg "
              "stop 10)))))",
              dump_statement(
                  "SELECT * FROM TABLE(system.sequence(start => 1, stop => 10)) WITH ORDINALITY"));
    EXPECT_TRUE(has_error("SELECT * FROM TABLE(f(x => TABLE(t) PARTITION BY x)"));
}

TEST(ParserTest, TableFunctionTableAndDescriptorArguments) {
    EXPECT_TRUE(
        dump_statement(
            "SELECT * FROM TABLE(f(input => TABLE(orders) PARTITION BY custkey "
            "ORDER BY orderdate PRUNE WHEN EMPTY, cols => DESCRIPTOR(a INTEGER, b VARCHAR)))")
            .starts_with(
                "(query (spec (select *) (from (ptf f (ptfarg input (input (table orders))"));
}

TEST(ParserTest, JsonTable) {
    const std::string sql =
        "SELECT * FROM JSON_TABLE(doc, 'lax $.items' AS root PASSING 1 AS flag, "
        "COLUMNS (ord FOR ORDINALITY, id INTEGER PATH '$.id' DEFAULT 0 ON EMPTY ERROR ON ERROR, "
        "present BOOLEAN EXISTS PATH '$.id' FALSE ON ERROR, "
        "NESTED PATH '$.children' AS child COLUMNS (name VARCHAR PATH '$.name')) "
        "PLAN (root OUTER child) ERROR ON ERROR)";
    const std::string dumped = dump_statement(sql);
    EXPECT_NE(std::string::npos, dumped.find("(jtable (jpath (jvalue doc) 'lax $.items' AS root"));
    EXPECT_NE(std::string::npos, dumped.find("(jordinality ord "));
    EXPECT_NE(std::string::npos, dumped.find("(jnested '$.children' AS child"));
}

TEST(ParserTest, MatchRecognizeRelation) {
    const std::string dumped = dump_statement(
        "SELECT * FROM orders MATCH_RECOGNIZE (PARTITION BY custkey ORDER BY orderdate "
        "MEASURES RUNNING LAST(A.totalprice) AS last_price, MATCH_NUMBER() AS match_no "
        "ALL ROWS PER MATCH WITH UNMATCHED ROWS AFTER MATCH SKIP TO LAST B "
        "PATTERN (^ A+ B{2,4}? $) SUBSET U = (A, B) "
        "DEFINE A AS totalprice > 0, B AS CLASSIFIER(U) = 'B') AS matched");
    EXPECT_NE(std::string::npos, dumped.find("(matchrec (table orders)"));
    EXPECT_NE(std::string::npos, dumped.find("(skip last B)"));
    EXPECT_NE(std::string::npos, dumped.find("(pattern ^ A + B { 2 , 4 } ? $)"));
    EXPECT_NE(std::string::npos, dumped.find("(subset U A B)"));
}

TEST(ParserTest, MatchRecognizeClauseVariants) {
    EXPECT_NE(
        std::string::npos,
        dump_statement("SELECT * FROM orders o MATCH_RECOGNIZE (ONE ROW PER MATCH "
                       "AFTER MATCH SKIP PAST LAST ROW INITIAL PATTERN (() | PERMUTE(A, B)) "
                       "DEFINE A AS true) m TABLESAMPLE SYSTEM (10)")
            .find("(sample SYSTEM (alias (matchrec (alias (table orders) o) one-row "
                  "(skip past-last) (pattern ( ) | PERMUTE ( A , B )) (define A true)) m) 10)"));
    EXPECT_NE(std::string::npos,
              dump_statement("SELECT * FROM orders MATCH_RECOGNIZE ("
                             "ALL ROWS PER MATCH OMIT EMPTY MATCHES AFTER MATCH SKIP TO A "
                             "PATTERN (A*) DEFINE A AS false)")
                  .find("all-rows omit (skip to A) (pattern A *)"));
    EXPECT_TRUE(has_error("SELECT * FROM orders MATCH_RECOGNIZE (PATTERN (A))"));
    EXPECT_TRUE(has_error("SELECT * FROM orders MATCH_RECOGNIZE (PATTERN (A) DEFINE A AS true"));
    EXPECT_TRUE(has_error("SELECT * FROM orders MATCH_RECOGNIZE (PATTERN (123) DEFINE A AS true)"));
    EXPECT_TRUE(
        has_error("SELECT * FROM orders MATCH_RECOGNIZE (PATTERN (A{1.2}) DEFINE A AS true)"));
    EXPECT_NE(std::string::npos,
              dump_statement("SELECT * FROM orders MATCH_RECOGNIZE ("
                             "PATTERN ({- A -} | PERMUTE(B, C){2,3}?) DEFINE A AS true)")
                  .find("(pattern { - A - } | PERMUTE ( B , C ) { 2 , 3 } ?)"));
}

TEST(ParserTest, PatternRecognitionWindow) {
    const std::string dumped = dump_expression(
        "rank() OVER (PARTITION BY x ORDER BY y MEASURES MATCH_NUMBER() AS match_no "
        "ROWS BETWEEN CURRENT ROW AND 5 FOLLOWING AFTER MATCH SKIP TO NEXT ROW SEEK "
        "PATTERN (A B C) SUBSET U = (A, B) DEFINE B AS false, C AS CLASSIFIER(U) = 'B')");
    EXPECT_NE(std::string::npos, dumped.find("(frame ROWS"));
    EXPECT_NE(std::string::npos, dumped.find("(skip next)"));
    EXPECT_NE(std::string::npos, dumped.find("(seek-pattern A B C)"));
    EXPECT_NE(std::string::npos,
              dump_expression("LAST(z) OVER (MEASURES z AS last_z ROWS CURRENT ROW "
                              "PATTERN (A) DEFINE a AS true)")
                  .find("(frame ROWS (start (current row))) (measure z last_z) "
                        "(pattern A) (define a true)"));
}

TEST(ParserTest, TableFunctionCopartitionAndArgumentAliases) {
    const std::string dumped = dump_statement(
        "SELECT * FROM TABLE(some_ptf("
        "input1 => TABLE(customers) AS c(id, name) PARTITION BY (nationkey, region), "
        "input2 => TABLE(nation) KEEP WHEN EMPTY ORDER BY (nationkey DESC), "
        "input3 => TABLE(SELECT * FROM lineitem) AS l "
        "COPARTITION (c, nation), (catalog.s.l, l))) WITH ORDINALITY");
    EXPECT_NE(std::string::npos, dumped.find("(copartition c nation)"));
    EXPECT_NE(std::string::npos, dumped.find("(copartition catalog.s.l l)"));
    EXPECT_NE(std::string::npos, dumped.find("as c id name"));
    EXPECT_NE(std::string::npos, dumped.find("(tsub (query"));
    EXPECT_TRUE(has_error("SELECT * FROM TABLE(f(input => TABLE(t) COPARTITION(t))"));
    EXPECT_TRUE(has_error("SELECT * FROM TABLE(f(input => TABLE(t) COPARTITION(t, u)))"));
    EXPECT_TRUE(has_error("SELECT * FROM TABLE(f(a => TABLE(t) PARTITION BY x, b => TABLE(u) "
                          "COPARTITION(t, u)))"));

    const std::string official =
        dump_statement("SELECT * FROM TABLE(some_ptf("
                       "arg1 => TABLE(orders) AS ord(a, b, c) PARTITION BY a PRUNE WHEN EMPTY "
                       "ORDER BY b ASC NULLS LAST, arg2 => CAST(NULL AS DESCRIPTOR), "
                       "arg3 => DESCRIPTOR(x integer, y varchar), arg4 => 5, "
                       "'not-named argument' COPARTITION (ord, nation)))");
    EXPECT_NE(std::string::npos, official.find("(ptfarg arg2"));
    EXPECT_NE(std::string::npos, official.find("(ptfarg arg3"));
    EXPECT_NE(std::string::npos, official.find("(ptfarg arg4"));
    EXPECT_NE(std::string::npos, official.find("(copartition ord nation)"));
}

TEST(ParserTest, JsonTableOfficialPlansAndBehaviors) {
    const std::string dumped = dump_statement(
        "SELECT * FROM JSON_TABLE(doc, 'lax $' AS root COLUMNS ("
        "payload VARCHAR FORMAT JSON PATH '$.payload' WITH WRAPPER "
        "KEEP QUOTES ON SCALAR TEXT_STRING EMPTY ARRAY ON EMPTY EMPTY OBJECT ON ERROR) "
        "PLAN DEFAULT (OUTER, CROSS) EMPTY ON ERROR)");
    EXPECT_NE(std::string::npos, dumped.find("(plan-default OUTER , CROSS)"));
    EXPECT_NE(std::string::npos, dumped.find("scalar-text"));
    EXPECT_NE(std::string::npos, dumped.find(" empty)"));
    EXPECT_NE(std::string::npos,
              dump_statement("SELECT * FROM JSON_TABLE(doc, 'lax $' COLUMNS (x INTEGER) "
                             "PLAN (root OUTER (a CROSS b)) ERROR ON ERROR)")
                  .find("(plan root OUTER ( a CROSS b )) error"));
    EXPECT_TRUE(has_error("SELECT * FROM JSON_TABLE(doc, '$' COLUMNS(x INTEGER) PLAN (123))"));
    EXPECT_TRUE(has_error(
        "SELECT * FROM JSON_TABLE(doc, '$' COLUMNS(x INTEGER) PLAN (a UNION b CROSS c))"));
    EXPECT_TRUE(has_error(
        "SELECT * FROM JSON_TABLE(doc, '$' COLUMNS(x INTEGER) PLAN DEFAULT (OUTER, OUTER))"));
}

TEST(ParserTest, JsonTableDumpPreservesWrapperAndQuotes) {
    const std::string with_wrapper = dump_statement(
        "SELECT * FROM JSON_TABLE(doc, '$' COLUMNS(x VARCHAR FORMAT JSON WITH WRAPPER "
        "KEEP QUOTES ON SCALAR TEXT_STRING))");
    const std::string without_wrapper =
        dump_statement("SELECT * FROM JSON_TABLE(doc, '$' COLUMNS(x VARCHAR FORMAT JSON "
                       "WITHOUT ARRAY WRAPPER OMIT QUOTES ON SCALAR TEXT_STRING))");
    EXPECT_NE(with_wrapper, without_wrapper);
    EXPECT_NE(std::string::npos, with_wrapper.find("wrapper-UNCONDITIONAL keep-quotes"));
    EXPECT_NE(std::string::npos, without_wrapper.find("wrapper-WITHOUT omit-quotes"));
}

TEST(ParserTest, PatternRecognitionWindowRequiresFrame) {
    EXPECT_TRUE(has_error("SELECT rank() OVER (PATTERN (A) DEFINE A AS true)"));
    EXPECT_TRUE(has_error("SELECT rank() OVER (ONE ROW PER MATCH PATTERN (A) DEFINE A AS true)"));
    EXPECT_NE(
        std::string::npos,
        dump_expression("rank() OVER (ROWS CURRENT ROW DEFINE A AS true)").find("(define A true)"));
}

TEST(ParserTest, CallAndNearestSyntaxErrors) {
    EXPECT_TRUE(has_expression_error("varchar(5)::parse('42')"));
    EXPECT_TRUE(has_expression_error("f(x =>)"));
    EXPECT_TRUE(has_expression_error("bigint::parse("));
    for (const char* sql : {"if(cond => true, 1, 2)",
                            "coalesce(a => 1, 2)",
                            "nullif(a => 1, b => 2)",
                            "try(a => 1)",
                            "format(fmt => '%s', 1)"}) {
        EXPECT_TRUE(has_expression_error(sql)) << sql;
    }
    EXPECT_TRUE(has_error("SELECT * FROM NEAREST (FROM quotes WHERE true)"));
    EXPECT_TRUE(has_error("SELECT * FROM NEAREST (quotes MATCH true)"));
}

TEST(ParserTest, WithSessionAndFunctionPreludes) {
    const std::string dumped =
        dump_statement("WITH SESSION key = 'value', catalog.key2 = DECIMAL '10.0' "
                       "WITH FUNCTION abc(x INTEGER, BIGINT) RETURNS BIGINT "
                       "LANGUAGE SQL NOT DETERMINISTIC CALLED ON NULL INPUT SECURITY INVOKER "
                       "COMMENT 'adds one' WITH (owner = 'analytics') RETURN x + 1 "
                       "SELECT abc(1, 2)");
    EXPECT_NE(std::string::npos, dumped.find("(session key 'value')"));
    EXPECT_NE(std::string::npos, dumped.find("(session catalog.key2 DECIMAL '10.0')"));
    EXPECT_NE(std::string::npos, dumped.find("(function abc (params (x INTEGER) (BIGINT))"));
    EXPECT_NE(std::string::npos, dumped.find("non-deterministic called invoker 'adds one'"));
    EXPECT_NE(std::string::npos, dumped.find("(property owner 'analytics')"));
    EXPECT_NE(std::string::npos, dumped.find("(return (+ x 1))"));
}

TEST(ParserTest, WithPreludeCanPrecedeNamedQueries) {
    EXPECT_NE(
        std::string::npos,
        dump_statement("WITH SESSION key = 'value' WITH FUNCTION f() RETURNS INTEGER RETURN 42 "
                       "WITH t(x) AS (VALUES 1) SELECT f() FROM t")
            .find("(with (wq t"));
    EXPECT_TRUE(has_error("WITH WITH SESSION query_max_memory = '1GB' SELECT 1"));
    EXPECT_TRUE(has_error("WITH SESSION a = 1, WITH SESSION b = 2 SELECT 1"));
    EXPECT_TRUE(has_error("WITH SESSION a = 1, SESSION b = 2 SELECT 1"));
    EXPECT_TRUE(has_error(
        "WITH FUNCTION abc() RETURNS int RETURN 42, SESSION query_max_memory = '1GB' SELECT 1"));
    EXPECT_TRUE(
        has_error("WITH SESSION query_max_memory = '1GB', FUNCTION abc() RETURNS int RETURN 42, "
                  "SESSION query_max_total_memory = '1GB' SELECT 1"));
    EXPECT_TRUE(has_error("WITH FUNCTION f() RETURNS INTEGER SELECT 1"));
}

TEST(AstTreeDumpTest, FieldTree) {
    EXPECT_EQ(R"(query
└─ spec
   ├─ select
   │  └─ col a
   └─ from
      └─ table t)",
              dump_statement_tree("SELECT a FROM t"));
}

TEST(AstTreeDumpTest, Locations) {
    EXPECT_EQ(R"(query [1:1]
└─ spec [1:1]
   ├─ select
   │  └─ col [1:8]
   │     └─ a [1:8]
   └─ from
      └─ table [2:6] t)",
              dump_statement_tree("SELECT a\nFROM t", {.show_locations = true}));
}

TEST(AstTreeDumpTest, QuotedAtomsStayIntact) {
    const std::string tree = dump_statement_tree("SELECT 'a (b) c' AS \"x y\"");
    EXPECT_NE(std::string::npos, tree.find("col 'a (b) c' \"x y\"")) << tree;
}

TEST(AstTreeDumpTest, MultilineAtomsKeepTreeIndentation) {
    EXPECT_EQ(R"(query
└─ spec
   └─ select
      └─ col 'first
         second')",
              dump_statement_tree("SELECT 'first\nsecond'"));
}

TEST(AstTreeDumpTest, NonListNodesPreserveTheirCompleteContents) {
    EXPECT_EQ("DATE '2024-01-01'", dump_expression_tree("DATE '2024-01-01'"));
    EXPECT_EQ("U&'' UESCAPE ')'", dump_expression_tree("U&'' UESCAPE ')'"));
    EXPECT_EQ(R"(+
├─ DATE '2024-01-01'
└─ 1)",
              dump_expression_tree("DATE '2024-01-01' + 1"));
    EXPECT_EQ("cast x DECIMAL(10,2)", dump_expression_tree("CAST(x AS DECIMAL(10,2))"));
}

TEST(AstTreeDumpTest, TransparentArgumentsPreserveExpressionTrees) {
    EXPECT_EQ(R"(call
├─ f
└─ +
   ├─ a
   └─ b)",
              dump_expression_tree("f(a + b)"));
}

TEST(AstTreeDumpTest, ComplexDereferenceBasesRemainTrees) {
    EXPECT_EQ(R"(+
├─ dereference .b
│  └─ subscript a 1
└─ 2)",
              dump_expression_tree("a[1].b + 2"));
    EXPECT_EQ(R"(query
└─ spec
   └─ select
      └─ row-dereference .*
         └─ row 1 2)",
              dump_statement_tree("SELECT ROW(1, 2).*"));
}

TEST(AstTreeDumpTest, NonListNodeLocationsDoNotChangeStructure) {
    EXPECT_EQ("a.b [1:1]", dump_expression_tree("a.b", {.show_locations = true}));
    EXPECT_EQ(R"(call [1:1]
├─ f
└─ x [1:3])",
              dump_expression_tree("f(x)", {.show_locations = true}));
    EXPECT_NE(std::string::npos,
              dump_expression_tree("CAST(x AS DECIMAL(10,2))", {.show_locations = true})
                  .find("DECIMAL(10,2) [1:11]"));
}

TEST(AstTreeDumpTest, IntervalFieldPrecisionStaysAtomic) {
    EXPECT_EQ("interval '1' SECOND(1, 2)", dump_expression_tree("INTERVAL '1' SECOND(1, 2)"));
    EXPECT_EQ("interval '1' DAY(1) TO SECOND(2)",
              dump_expression_tree("INTERVAL '1' DAY(1) TO SECOND(2)"));
    EXPECT_EQ("interval [1:1] '1' SECOND(1, 2)",
              dump_expression_tree("INTERVAL '1' SECOND(1, 2)", {.show_locations = true}));
}

TEST(AstTreeDumpTest, NestedTypeLocationsRemainVisible) {
    EXPECT_EQ(R"(cast [1:1]
├─ x [1:6]
└─ ARRAY(BIGINT) [1:11]
   └─ BIGINT [1:17])",
              dump_expression_tree("CAST(x AS ARRAY(BIGINT))", {.show_locations = true}));
    EXPECT_EQ("cast x ARRAY(BIGINT)", dump_expression_tree("CAST(x AS ARRAY(BIGINT))"));
}

TEST(AstTreeDumpTest, PatternDefinitionsHaveLocations) {
    const std::string tree = dump_expression_tree(
        "LAST(z) OVER (MEASURES z AS last_z ROWS CURRENT ROW PATTERN (A) DEFINE a AS true)",
        {.show_locations = true});
    EXPECT_NE(std::string::npos, tree.find("measure [")) << tree;
    EXPECT_NE(std::string::npos, tree.find("define [")) << tree;
    EXPECT_EQ(std::string::npos, tree.find('@')) << tree;
}

TEST(AstTreeDumpTest, NestedPatternGroupsKeepAllBranches) {
    const std::string tree = dump_expression_tree(
        "rank() OVER (ROWS CURRENT ROW PATTERN ((((A) | (B)))) DEFINE A AS true, B AS true)");
    const size_t pattern = tree.find("pattern");
    const size_t define = tree.find("define");
    ASSERT_NE(std::string::npos, pattern) << tree;
    ASSERT_NE(std::string::npos, define) << tree;
    ASSERT_LT(pattern, define) << tree;
    const std::string pattern_tree = tree.substr(pattern, define - pattern);
    EXPECT_NE(std::string::npos, pattern_tree.find('A')) << tree;
    EXPECT_NE(std::string::npos, pattern_tree.find('B')) << tree;
    EXPECT_NE(std::string::npos, pattern_tree.find('|')) << tree;
}

} // namespace
} // namespace pl::prism::syntax
