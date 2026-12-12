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
// Created: 2026/09/14 15:20

#include <fstream>
#include <memory>
#include <sstream>
#include <string>
#include <string_view>

#include "cpp/pl/prism/plan/ast_to_plan.h"
#include "cpp/pl/prism/plan/plan_dump.h"
#include "cpp/pl/prism/syntax/parser.h"
#include "gtest/gtest.h"
#include "tools/cpp/runfiles/runfiles.h"

namespace pl::prism::plan {
namespace {

std::string read_plan_testdata(const char* basename) {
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
    EXPECT_TRUE(in.good()) << "cannot open plan testdata: " << path;
    std::ostringstream contents;
    contents << in.rdbuf();
    return contents.str();
}

// Parses a statement, translates it to a logical plan and dumps the plan.
std::string plan_of(std::string_view sql) {
    syntax::Parser parser(sql);
    const syntax::ParseResult parsed = parser.parse_statement();
    EXPECT_TRUE(parsed.ok()) << sql;
    AstToPlan planner;
    const PlanResult result = planner.translate(parsed.root);
    EXPECT_TRUE(result.ok()) << sql << " -> "
                             << (result.errors.empty() ? "" : result.errors[0].message);
    return dump(result.root);
}

std::string script_plan_of(std::string_view sql) {
    syntax::Parser parser(sql);
    const syntax::ParseResult parsed = parser.parse_script();
    EXPECT_TRUE(parsed.ok()) << sql;
    AstToPlan planner;
    const PlanResult result = planner.translate(parsed.root);
    EXPECT_TRUE(result.ok()) << sql << " -> "
                             << (result.errors.empty() ? "" : result.errors[0].message);
    return dump(result.root);
}

std::string plan_tree_of(std::string_view sql, const PlanTreeDumpOptions& options = {}) {
    syntax::Parser parser(sql);
    const syntax::ParseResult parsed = parser.parse_statement();
    EXPECT_TRUE(parsed.ok()) << sql;
    AstToPlan planner;
    const PlanResult result = planner.translate(parsed.root);
    EXPECT_TRUE(result.ok()) << sql;
    return dump_tree(result.root, options);
}

// Translates and returns the first plan error; the translation must fail.
std::string plan_error(std::string_view sql) {
    syntax::Parser parser(sql);
    const syntax::ParseResult parsed = parser.parse_statement();
    EXPECT_TRUE(parsed.ok()) << sql;
    AstToPlan planner;
    const PlanResult result = planner.translate(parsed.root);
    EXPECT_FALSE(result.ok()) << sql;
    return result.errors.empty() ? "" : result.errors[0].message;
}

TEST(AstToPlan, FullQuerySpecificationChain) {
    EXPECT_EQ("(limit (count 10) (offset 5) "
              "(sort (items (item c desc)) "
              "(project (col a) (col (+ b 1) c) "
              "(filter (> (call count *) 1) "
              "(agg (keys a) "
              "(filter (> a 0) (scan t)))))))",
              plan_of("SELECT a, b + 1 AS c FROM t WHERE a > 0 GROUP BY a "
                      "HAVING count(*) > 1 ORDER BY c DESC OFFSET 5 LIMIT 10"));
}

TEST(AstToPlan, HiveAngleBracketTypes) {
    EXPECT_EQ("(project (col (cast x ARRAY(BIGINT))) (scan t))",
              plan_of("SELECT CAST(x AS ARRAY<BIGINT>) FROM t"));
}

TEST(AstToPlan, HiveBitwiseOperators) {
    EXPECT_EQ("(project * (filter (<> (& flags 256) 0) (scan t)))",
              plan_of("SELECT * FROM t WHERE flags & 256 <> 0"));
}

TEST(AstToPlan, HiveUdtfColumnAliases) {
    EXPECT_EQ("(project (col (call posexplode items) (as (pos item))) (scan t))",
              plan_of("SELECT posexplode(items) AS (pos, item) FROM t"));
    const std::string tree = plan_tree_of("SELECT posexplode(items) AS (pos, item) FROM t");
    EXPECT_NE(tree.find("(pos, item)"), std::string::npos) << tree;
}

TEST(AstToPlan, HiveNumericLeadingAlias) {
    EXPECT_EQ("(project (col amount 20_metric_value) (scan t))",
              plan_of("SELECT amount AS 20_metric_value FROM t"));
    EXPECT_EQ("(project (col amount 20_adjusted_amount) "
              "(col (call COALESCE 3p_input_value 0)) (col 90_result) (scan t))",
              plan_of("SELECT amount 20_adjusted_amount, COALESCE(3p_input_value, 0), "
                      "90_result FROM t"));
    EXPECT_EQ("(project (col 36_window.base_item_id) (scan 36_window))",
              plan_of("SELECT 36_window.base_item_id FROM 36_window"));
    EXPECT_EQ("(project (col 36_window.x) (project (col 1 x) _))",
              plan_of("SELECT 36_window.x FROM (SELECT 1 AS x) 36_window"));
}

TEST(AstToPlan, HiveEquality) {
    EXPECT_EQ("(project (col 0L) _)", plan_of("SELECT 0L"));
    EXPECT_EQ("(project (col 0D) _)", plan_of("SELECT 0D"));
    EXPECT_EQ("(project (col (call MAX x) at) (col (call SUM x) over) (agg (keys) (scan t)))",
              plan_of("SELECT MAX(x) at, SUM(x) over FROM t"));
    EXPECT_EQ("(project * (filter (= status 2) (scan t)))",
              plan_of("SELECT * FROM t WHERE status == 2"));
}

TEST(AstToPlan, DeepLogicalChain) {
    std::string sql = "SELECT * FROM t WHERE x0 = 0";
    for (int i = 1; i <= 504; ++i) {
        sql += " OR x" + std::to_string(i) + " = " + std::to_string(i);
    }
    const std::string plan = plan_of(sql);
    EXPECT_NE(plan.find("(= x504 504)"), std::string::npos);
}

TEST(AstToPlan, CreateTableAs) {
    EXPECT_EQ("(create-table target (project (col a) (scan source)))",
              plan_of("CREATE TABLE target AS SELECT a FROM source"));
    EXPECT_EQ("(create-table target if-not-exists (project (col a) (scan source)))",
              plan_of("CREATE TABLE IF NOT EXISTS target AS SELECT a FROM source"));
    EXPECT_NE(plan_tree_of("CREATE TABLE IF NOT EXISTS target AS SELECT a FROM source")
                  .find("CreateTable(target, if not exists)"),
              std::string::npos);
    const std::string tree = plan_tree_of("CREATE TABLE target AS SELECT a FROM source");
    EXPECT_NE(tree.find("CreateTable(target)"), std::string::npos) << tree;
}

TEST(AstToPlan, ShowMetadataStatements) {
    EXPECT_EQ("(show partitions app.table_name)", plan_of("SHOW PARTITIONS app.table_name"));
    EXPECT_EQ("(show create-table app.table_name)", plan_of("SHOW CREATE TABLE app.table_name"));
    EXPECT_EQ("ShowPartitions(app.table_name)", plan_tree_of("SHOW PARTITIONS app.table_name"));
    EXPECT_EQ("ShowCreateTable(app.table_name)", plan_tree_of("SHOW CREATE TABLE app.table_name"));
}

TEST(AstToPlan, ScriptStatements) {
    EXPECT_EQ("(script (project (col 1) _) (project (col 2) _))",
              script_plan_of("SELECT 1; SELECT 2"));
    EXPECT_EQ("(script (project (col 1) _) (project (col 2) _))",
              script_plan_of("SELECT 1 SELECT 2"));
    EXPECT_EQ("(script (create-table target (project (col a) (scan source))) "
              "(project (col a) (scan source)))",
              script_plan_of("CREATE TABLE target AS SELECT a FROM source SELECT a FROM source"));

    syntax::Parser parser("SHOW PARTITIONS catalog.schema.table_name; "
                          "SHOW CREATE TABLE catalog.schema.table_name");
    const syntax::ParseResult parsed = parser.parse_script();
    ASSERT_TRUE(parsed.ok());
    AstToPlan planner;
    const PlanResult result = planner.translate(parsed.root);
    ASSERT_TRUE(result.ok());
    const std::string tree = dump_tree(result.root);
    EXPECT_NE(tree.find("Script"), std::string::npos) << tree;
    EXPECT_NE(tree.find("statement[0]: ShowPartitions"), std::string::npos) << tree;
    EXPECT_NE(tree.find("statement[1]: ShowCreateTable"), std::string::npos) << tree;
}

TEST(AstToPlan, Utf8Identifiers) {
    EXPECT_EQ("(project (col 城市) (scan 示例表))", plan_of("SELECT 城市 FROM 示例表"));
}

TEST(AstToPlan, JoinTree) {
    EXPECT_EQ("(project * (join LEFT (join INNER (scan a) (scan b) (on (= a.x b.x))) "
              "(scan c) (using (y))))",
              plan_of("SELECT * FROM a JOIN b ON a.x = b.x LEFT JOIN c USING (y)"));
    // A multi-relation FROM list is a chain of cross joins.
    EXPECT_EQ("(project * (join CROSS (scan a) (scan b)))", plan_of("SELECT * FROM a, b"));
    EXPECT_EQ("(project * (join CROSS (scan t) (unnest arr)))",
              plan_of("SELECT * FROM t, UNNEST(arr) AS u"));
    EXPECT_EQ("(project * (join LEFT "
              "(union all (project (col 1 id) _) (project (col 2 id) _)) "
              "(project (col 1 id) _) (on (= a1.id a2.id))))",
              plan_of("SELECT * FROM (((SELECT 1 AS id) UNION ALL (SELECT 2 AS id)) a1 "
                      "LEFT JOIN (SELECT 1 AS id) a2 ON a1.id = a2.id)"));
}

TEST(AstToPlan, NearestRelation) {
    EXPECT_EQ("(project * (nearest (scan quotes) (where (= quotes.symbol trades.symbol)) "
              "(match (<= quotes.ts trades.ts))))",
              plan_of("SELECT * FROM NEAREST (FROM quotes WHERE quotes.symbol = trades.symbol "
                      "MATCH quotes.ts <= trades.ts)"));
}

TEST(AstToPlan, TableScanAlias) {
    EXPECT_EQ("(project * (scan t AS u))", plan_of("SELECT * FROM t AS u"));
    EXPECT_EQ("(project * (scan t AS u (x y)))", plan_of("SELECT * FROM t u(x, y)"));
}

TEST(AstToPlan, SetOperations) {
    EXPECT_EQ("(limit (count 3) (sort (items (item 1)) "
              "(union all (project (col 1) _) (project (col 2) _))))",
              plan_of("SELECT 1 UNION ALL SELECT 2 ORDER BY 1 LIMIT 3"));
    EXPECT_EQ("(intersect (union (project * (scan b)) (project * (scan c))) (project * (scan a)))",
              plan_of("(SELECT * FROM b UNION SELECT * FROM c) INTERSECT SELECT * FROM a"));
}

TEST(AstToPlan, ValuesAndTableCommand) {
    EXPECT_EQ("(values (row 1 2) (row 3 4))", plan_of("VALUES (1, 2), (3, 4)"));
    EXPECT_EQ("(scan t)", plan_of("TABLE t"));
    EXPECT_EQ("(scan catalog.schema.t)", plan_of("TABLE catalog.schema.t"));
}

TEST(AstToPlan, WithClause) {
    EXPECT_EQ("(with (cte x (project (col 1) _)) "
              "(cte y (a b) (project (col 2) (col 3) _)) (project * (scan x)))",
              plan_of("WITH x AS (SELECT 1), y(a, b) AS (SELECT 2, 3) SELECT * FROM x"));
    EXPECT_EQ("(with recursive (cte r (project (col 1) _)) (project * (scan r)))",
              plan_of("WITH RECURSIVE r AS (SELECT 1) SELECT * FROM r"));
    EXPECT_EQ("(with (cte x (with (cte y (project (col 1) _)) (project * (scan y)))) "
              "(project * (scan x)))",
              plan_of("WITH x AS (WITH y AS (SELECT 1) SELECT * FROM y) SELECT * FROM x"));
}

TEST(AstToPlan, WindowExtraction) {
    EXPECT_EQ("(project (col (call sum x (over (part y) (order (item z)))) s) "
              "(col (call count * (over w))) "
              "(window (fns (call sum x (over (part y) (order (item z)))) "
              "(call count * (over w))) (defs w) (scan t)))",
              plan_of("SELECT sum(x) OVER (PARTITION BY y ORDER BY z) AS s, count(*) OVER w "
                      "FROM t WINDOW w AS (PARTITION BY q)"));
    // Windowed calls nested inside scalar expressions are collected too.
    EXPECT_EQ("(project (col (+ (call rank (over (order (item x)))) 1)) "
              "(window (fns (call rank (over (order (item x))))) (scan t)))",
              plan_of("SELECT rank() OVER (ORDER BY x) + 1 FROM t"));
}

TEST(AstToPlan, GlobalAggregationWithoutGroupBy) {
    EXPECT_EQ("(project (col (call count *)) (col (call sum x)) (agg (keys) (scan t)))",
              plan_of("SELECT count(*), sum(x) FROM t"));
    // Aggregates nested inside scalar and JSON expressions must still place an
    // Aggregation node even when there is no explicit GROUP BY.
    EXPECT_EQ("(project (col (call coalesce (call sum x) 0)) (agg (keys) (scan t)))",
              plan_of("SELECT coalesce(sum(x), 0) FROM t"));
    const std::string json = plan_of("SELECT JSON_OBJECT(KEY 'total' VALUE sum(x)) FROM t");
    EXPECT_NE(json.find("(agg (keys) (scan t))"), std::string::npos) << json;
    EXPECT_EQ("(project (col (call sum x)) (filter (> (call count *) 0) (agg (keys) (scan t))))",
              plan_of("SELECT sum(x) FROM t HAVING count(*) > 0"));
}

TEST(AstToPlan, OperationsInsideCallArgumentsAreCollected) {
    EXPECT_EQ("(project (col (call f (arg x (call sum y)))) (agg (keys) (scan t)))",
              plan_of("SELECT f(x => sum(y)) FROM t"));
    const std::string method = plan_of("SELECT (x).contains(element => rank() OVER ()) FROM t");
    EXPECT_NE(method.find("(window (fns (call rank (over))) (scan t))"), std::string::npos)
        << method;
    const std::string static_method = plan_of("SELECT bigint::parse(value => sum(x)) FROM t");
    EXPECT_NE(static_method.find("(agg (keys) (scan t))"), std::string::npos) << static_method;
}

TEST(AstToPlan, SpecialWindowExpressionsAreCollected) {
    const std::string json =
        plan_of("SELECT coalesce(JSON_OBJECT(KEY 'position' VALUE rank() OVER ()), '{}') FROM t");
    EXPECT_NE(json.find("(window (fns (call rank (over))) (scan t))"), std::string::npos) << json;

    const std::string listagg =
        plan_of("SELECT coalesce(LISTAGG(x) WITHIN GROUP (ORDER BY x) OVER (), '') FROM t");
    EXPECT_NE(listagg.find("(window (fns (listagg x"), std::string::npos) << listagg;

    const std::string measure = plan_of("SELECT last_z OVER (MEASURES z AS last_z ROWS CURRENT ROW "
                                        "PATTERN (A) DEFINE a AS true) FROM t");
    EXPECT_NE(measure.find("(window (fns (measure-ref last_z (over"), std::string::npos) << measure;
}

TEST(AstToPlan, NoFromClause) {
    EXPECT_EQ("(project (col 1) _)", plan_of("SELECT 1"));
    EXPECT_EQ("(project (col 1) (filter true _))", plan_of("SELECT 1 WHERE true"));
}

TEST(AstToPlan, DistinctAndGrouping) {
    EXPECT_EQ("(project distinct (col a) (scan t))", plan_of("SELECT DISTINCT a FROM t"));
    EXPECT_EQ("(project (col a) (agg distinct (keys a) (scan t)))",
              plan_of("SELECT a FROM t GROUP BY DISTINCT a"));
    EXPECT_EQ("(project (col (call count *)) (agg (keys (call ROLLUP a b)) (scan t)))",
              plan_of("SELECT count(*) FROM t GROUP BY ROLLUP(a, b)"));
    EXPECT_EQ("(project (col a) (agg (keys a b "
              "(call GROUPING SETS (row a b) (row a) (row))) (scan t)))",
              plan_of("SELECT a FROM t GROUP BY a, b GROUPING SETS ((a, b), (a), ())"));
    EXPECT_EQ("(project (col a) (agg (keys (call GROUPING SETS "
              "(row a b c) (row a b) (row a) (row))) (scan t)))",
              plan_of("SELECT a FROM t GROUP BY a, b, c WITH ROLLUP"));
    EXPECT_EQ("(project (col a) (agg (keys (call CUBE a b c)) (scan t)))",
              plan_of("SELECT a FROM t GROUP BY a, b, c WITH CUBE"));
}

TEST(AstToPlan, AliasedSubqueryPassesThrough) {
    EXPECT_NE(plan_of("SELECT ((SELECT city_filter FROM P0) = '')").find("(subquery"),
              std::string::npos);
    // The plain alias of a non-table relation is scoping information: dropped.
    EXPECT_EQ("(project * (filter (> a 0) (project (col a) (scan t))))",
              plan_of("SELECT * FROM (SELECT a FROM t) AS u WHERE a > 0"));
}

TEST(AstToPlan, NonTableColumnAliases) {
    EXPECT_EQ("(project * (alias (project (col a) (scan t)) u (x)))",
              plan_of("SELECT * FROM (SELECT a FROM t) AS u(x)"));
    EXPECT_EQ("(project * (alias (values (row 1 2)) v (x y)))",
              plan_of("SELECT * FROM (VALUES (1, 2)) AS v(x, y)"));
    EXPECT_EQ("(project * (alias (unnest-ord arr) u (x n)))",
              plan_of("SELECT * FROM UNNEST(arr) WITH ORDINALITY AS u(x, n)"));
}

TEST(AstToPlan, TableSample) {
    EXPECT_EQ("(project * (sample BERNOULLI (scan t) 50))",
              plan_of("SELECT * FROM t TABLESAMPLE BERNOULLI (50)"));
    EXPECT_EQ("(project * (sample SYSTEM (scan t) 25))",
              plan_of("SELECT * FROM t TABLESAMPLE SYSTEM (25)"));
}

TEST(AstToPlan, LateralView) {
    EXPECT_EQ("(project (col item) (join CROSS (scan t) (unnest (call EXPLODE items))))",
              plan_of("SELECT item FROM t LATERAL VIEW EXPLODE(items) AS item"));
    EXPECT_EQ(
        "(project (col pos) (col item) "
        "(join LEFT (scan t) (unnest (call POSEXPLODE items))))",
        plan_of("SELECT pos, item FROM t LATERAL VIEW OUTER POSEXPLODE(items) p AS pos, item"));
    EXPECT_EQ("(project (col item) (join CROSS (project (col items) (scan t)) "
              "(unnest (call EXPLODE items))))",
              plan_of("SELECT item FROM (SELECT items FROM t) plan "
                      "LATERAL VIEW EXPLODE(items) sales AS item"));
    EXPECT_EQ("(project (col item) (join CROSS "
              "(join INNER (scan a) (scan b) (on (= a.id b.id))) "
              "(unnest (call EXPLODE a.items))))",
              plan_of("SELECT item FROM a JOIN b ON a.id = b.id "
                      "LATERAL VIEW EXPLODE(a.items) AS item"));
}

TEST(AstToPlan, CurrentDateTimeEmptyParens) {
    EXPECT_EQ("(project (col (current CURRENT_DATE) dt) _)",
              plan_of("SELECT CURRENT_DATE() AS dt"));
    EXPECT_EQ("(project (col (current CURRENT_TIMESTAMP) ts) _)",
              plan_of("SELECT CURRENT_TIMESTAMP() AS ts"));
}

TEST(AstToPlan, RegexPredicates) {
    EXPECT_EQ("(project (col a) (filter (rlike a 'x.*') (scan t)))",
              plan_of("SELECT a FROM t WHERE a RLIKE 'x.*'"));
    EXPECT_EQ("(project (col a) (filter (notregexp a 'x.*') (scan t)))",
              plan_of("SELECT a FROM t WHERE a NOT REGEXP 'x.*'"));
}

TEST(AstToPlan, LimitForms) {
    EXPECT_EQ("(project * (scan t))",
              plan_of("SELECT * FROM t LIMIT ALL")); // LIMIT ALL is a no-op
    EXPECT_EQ("(limit (offset 5) (project * (scan t)))", plan_of("SELECT * FROM t OFFSET 5"));
    EXPECT_EQ("(limit (count 10) (offset 5) (project * (scan t)))",
              plan_of("SELECT * FROM t LIMIT 10 OFFSET 5"));
    EXPECT_EQ("(limit (count 10) (offset 5) (project * (scan t)))",
              plan_of("SELECT * FROM t LIMIT 5, 10"));
    EXPECT_EQ("(limit (count 3) ties (project * (scan t)))",
              plan_of("SELECT * FROM t FETCH FIRST 3 ROWS WITH TIES"));
}

TEST(AstToPlan, UnsupportedConstructs) {
    EXPECT_EQ("WITH SESSION/FUNCTION is not supported by the plan transform yet",
              plan_error("WITH SESSION key = 'value' SELECT 1"));
    EXPECT_EQ("WITH SESSION/FUNCTION is not supported by the plan transform yet",
              plan_error("WITH FUNCTION f() RETURNS bigint RETURN 42 SELECT f()"));
    EXPECT_EQ("LATERAL is not supported by the plan transform yet",
              plan_error("SELECT * FROM LATERAL (SELECT 1) AS l"));
    EXPECT_EQ("set-operation CORRESPONDING is not supported yet",
              plan_error("SELECT 1 UNION CORRESPONDING SELECT 1"));
    EXPECT_EQ("the (expr).* select form is not supported in plans yet",
              plan_error("SELECT (ROW(1, 2)).* FROM t"));
}

TEST(AstToPlan, RejectsNonQuery) {
    EXPECT_EQ("plan transform expects a Query or CREATE TABLE AS node",
              plan_error("EXPLAIN SELECT 1"));
}

TEST(PlanCorpus, ComplexSyntheticStatement) {
    const std::string sql = read_plan_testdata("complex_plan_statement.txt");
    ASSERT_FALSE(sql.empty());

    syntax::Parser parser(sql);
    const syntax::ParseResult parsed = parser.parse_statement();
    ASSERT_TRUE(parsed.ok()) << (parsed.errors.empty() ? "" : parsed.errors[0].message);

    AstToPlan planner;
    const PlanResult result = planner.translate(parsed.root);
    ASSERT_TRUE(result.ok()) << (result.errors.empty() ? "" : result.errors[0].message);
    ASSERT_NE(result.root, nullptr);

    const std::string plan = dump(result.root);
    for (const std::string_view cte :
         {"latest_flags", "totals", "station_windows", "baseline", "incoming", "adjustments"}) {
        EXPECT_NE(std::string::npos, plan.find("(cte " + std::string(cte) + " ")) << plan;
    }
    EXPECT_NE(std::string::npos, plan.find("(window (fns")) << plan;

    const std::string tree = dump_tree(result.root);
    EXPECT_NE(std::string::npos, tree.find("With")) << tree;
    EXPECT_NE(std::string::npos, tree.find("\"样本名称\"")) << tree;
    EXPECT_NE(std::string::npos, tree.find("TableScan(synthetic.sample_snapshot AS info)")) << tree;

    const std::string spark_tree = dump_tree(result.root, {.dialect = dialect::spark()});
    EXPECT_NE(std::string::npos, spark_tree.find("`样本名称`")) << spark_tree;
}

TEST(PlanTreeDumpTest, SqlExpressions) {
    EXPECT_EQ(R"(Project
├─ output: a
├─ output: b + 1 AS c
└─ source: Filter
   ├─ predicate: a > 0
   └─ source: TableScan(t))",
              plan_tree_of("SELECT a, b + 1 AS c FROM t WHERE a > 0"));
}

TEST(PlanTreeDumpTest, AstExpressions) {
    EXPECT_EQ(R"(Project
├─ output (alias c):
│  +
│  ├─ a
│  └─ 1
└─ source: Filter
   ├─ predicate:
   │  >
   │  ├─ a
   │  └─ 0
   └─ source: TableScan(t))",
              plan_tree_of("SELECT a + 1 AS c FROM t WHERE a > 0",
                           {.expressions = PlanExpressionFormat::kAst}));
}

TEST(PlanTreeDumpTest, AstTypedLiteralExpression) {
    EXPECT_EQ(
        R"(Project
├─ output:
│  DATE '2024-01-01'
└─ source: _)",
        plan_tree_of("SELECT DATE '2024-01-01'", {.expressions = PlanExpressionFormat::kAst}));
}

TEST(PlanTreeDumpTest, Locations) {
    const std::string tree = plan_tree_of("SELECT a FROM t", {.show_locations = true});
    EXPECT_NE(std::string::npos, tree.find("Project [1:1]")) << tree;
    EXPECT_NE(std::string::npos, tree.find("source: TableScan(t) [1:15]")) << tree;
}

TEST(PlanTreeDumpTest, SqlExpressionsUseDialect) {
    const std::string tree =
        plan_tree_of("SELECT a ILIKE 'x' FROM t", {.dialect = dialect::spark()});
    EXPECT_NE(std::string::npos, tree.find("output: LOWER(a) LIKE LOWER('x')")) << tree;
}

TEST(PlanTreeDumpTest, SqlIdentifiersUseDialect) {
    EXPECT_EQ(R"(Project
├─ output: `a b` AS `x y`
└─ source: TableScan(`t t` AS `u u`))",
              plan_tree_of("SELECT \"a b\" AS \"x y\" FROM \"t t\" AS \"u u\"",
                           {.dialect = dialect::spark()}));
}

TEST(PlanTreeDumpTest, WithClause) {
    EXPECT_EQ(R"(With
├─ cte[0]: x(a) -> Project
│  ├─ output: 1
│  └─ source: _
└─ source: Project
   ├─ output: *
   └─ source: TableScan(x))",
              plan_tree_of("WITH x(a) AS (SELECT 1) SELECT * FROM x"));
    EXPECT_NE(
        std::string::npos,
        plan_tree_of("WITH RECURSIVE r AS (SELECT 1) SELECT * FROM r").find("With [recursive]"));
}

TEST(PlanTreeDumpTest, BacktickUtf8Identifiers) {
    EXPECT_EQ(R"(Project
├─ output: "t"."商品名称" AS "商品名称"
└─ source: TableScan("订单 表" AS "t"))",
              plan_tree_of("SELECT `t`.`商品名称` AS `商品名称` FROM `订单 表` AS `t`"));
}

} // namespace
} // namespace pl::prism::plan
