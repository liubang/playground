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

TEST(AstToPlan, JoinTree) {
    EXPECT_EQ("(project * (join LEFT (join INNER (scan a) (scan b) (on (= a.x b.x))) "
              "(scan c) (using (y))))",
              plan_of("SELECT * FROM a JOIN b ON a.x = b.x LEFT JOIN c USING (y)"));
    // A multi-relation FROM list is a chain of cross joins.
    EXPECT_EQ("(project * (join CROSS (scan a) (scan b)))", plan_of("SELECT * FROM a, b"));
    EXPECT_EQ("(project * (join CROSS (scan t) (unnest arr)))",
              plan_of("SELECT * FROM t, UNNEST(arr) AS u"));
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
}

TEST(AstToPlan, AliasedSubqueryPassesThrough) {
    // The alias of a non-table relation is scoping information: dropped.
    EXPECT_EQ("(project * (filter (> a 0) (project (col a) (scan t))))",
              plan_of("SELECT * FROM (SELECT a FROM t) AS u WHERE a > 0"));
}

TEST(AstToPlan, LimitForms) {
    EXPECT_EQ("(project * (scan t))",
              plan_of("SELECT * FROM t LIMIT ALL")); // LIMIT ALL is a no-op
    EXPECT_EQ("(limit (offset 5) (project * (scan t)))", plan_of("SELECT * FROM t OFFSET 5"));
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
    EXPECT_EQ("TABLESAMPLE is not supported by the plan transform yet",
              plan_error("SELECT * FROM t TABLESAMPLE BERNOULLI (50)"));
    EXPECT_EQ("set-operation CORRESPONDING is not supported yet",
              plan_error("SELECT 1 UNION CORRESPONDING SELECT 1"));
    EXPECT_EQ("the (expr).* select form is not supported in plans yet",
              plan_error("SELECT (ROW(1, 2)).* FROM t"));
    EXPECT_EQ("column aliases on a non-table relation are not supported yet",
              plan_error("SELECT * FROM (SELECT 1) AS u(x)"));
}

TEST(AstToPlan, RejectsNonQuery) {
    EXPECT_EQ("plan transform expects a Query node", plan_error("EXPLAIN SELECT 1"));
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
