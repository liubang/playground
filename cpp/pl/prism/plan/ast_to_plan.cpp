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

#include "cpp/pl/prism/plan/ast_to_plan.h"

#include <algorithm>
#include <array>
#include <utility>

namespace pl::prism::plan {

namespace syn = syntax;

namespace {

bool ascii_iequals(std::string_view a, std::string_view b) {
    if (a.size() != b.size()) {
        return false;
    }
    for (size_t i = 0; i < a.size(); ++i) {
        const char ac = a[i] >= 'A' && a[i] <= 'Z' ? static_cast<char>(a[i] - 'A' + 'a') : a[i];
        const char bc = b[i] >= 'A' && b[i] <= 'Z' ? static_cast<char>(b[i] - 'A' + 'a') : b[i];
        if (ac != bc) {
            return false;
        }
    }
    return true;
}

bool is_aggregate_call(const syn::FunctionCall* call) {
    if (call->distinct || call->filter != nullptr || !call->order_by.empty()) {
        return true;
    }
    if (call->name.size != 1 || call->name[0].quoted) {
        return false;
    }
    // Without a catalog, plain UDAFs cannot be distinguished from scalar
    // functions. Recognize Trino's built-in aggregates and the syntactic
    // aggregate decorations above; all other calls remain scalar.
    static constexpr auto names = std::to_array<std::string_view>({"any_value",
                                                                   "approx_distinct",
                                                                   "approx_most_frequent",
                                                                   "approx_percentile",
                                                                   "approx_set",
                                                                   "arbitrary",
                                                                   "array_agg",
                                                                   "avg",
                                                                   "bitwise_and_agg",
                                                                   "bitwise_or_agg",
                                                                   "bool_and",
                                                                   "bool_or",
                                                                   "checksum",
                                                                   "corr",
                                                                   "count",
                                                                   "count_if",
                                                                   "covar_pop",
                                                                   "covar_samp",
                                                                   "entropy",
                                                                   "every",
                                                                   "geometric_mean",
                                                                   "histogram",
                                                                   "kurtosis",
                                                                   "map_agg",
                                                                   "map_union",
                                                                   "max",
                                                                   "max_by",
                                                                   "merge",
                                                                   "min",
                                                                   "min_by",
                                                                   "multimap_agg",
                                                                   "numeric_histogram",
                                                                   "qdigest_agg",
                                                                   "reduce_agg",
                                                                   "regr_intercept",
                                                                   "regr_slope",
                                                                   "set_agg",
                                                                   "set_union",
                                                                   "skewness",
                                                                   "stddev",
                                                                   "stddev_pop",
                                                                   "stddev_samp",
                                                                   "sum",
                                                                   "tdigest_agg",
                                                                   "var_pop",
                                                                   "var_samp",
                                                                   "variance"});
    return std::any_of(names.begin(), names.end(), [&](std::string_view name) {
        return ascii_iequals(call->name[0].text, name);
    });
}

} // namespace

void AstToPlan::fail(syn::SourceLocation loc, std::string message) {
    errors_.push_back(PlanError{loc, std::move(message)});
}

PlanResult AstToPlan::translate(const syn::Node* statement) {
    PlanResult result;
    result.root = translate_statement(statement);
    result.errors = std::move(errors_);
    if (!result.ok()) {
        result.root = nullptr;
    }
    return result;
}

PlanNode* AstToPlan::translate_statement(const syn::Node* statement) {
    if (statement->kind == syn::NodeKind::kCreateTableAs) {
        const auto* create = statement->as<syn::CreateTableAs>();
        PlanNode* source = translate_query(create->query);
        if (source != nullptr) {
            return make<CreateTable>(create->location, create->name, source, create->if_not_exists);
        }
        return nullptr;
    }
    if (statement->kind == syn::NodeKind::kQuery) {
        return translate_query(statement->as<syn::Query>());
    }
    if (statement->kind == syn::NodeKind::kShow) {
        const auto* show = statement->as<syn::ShowStatement>();
        return make<Show>(show->location, show->show_kind, show->name);
    }
    if (statement->kind == syn::NodeKind::kScript) {
        const auto* script = statement->as<syn::Script>();
        std::vector<PlanNode*> statements;
        statements.reserve(script->statements.size);
        for (const syn::Node* child : script->statements) {
            PlanNode* translated = translate_statement(child);
            if (translated == nullptr) {
                return nullptr;
            }
            statements.push_back(translated);
        }
        return make<Script>(script->location, make_list(statements));
    }
    fail(statement->location, "plan transform expects a Query or CREATE TABLE AS node");
    return nullptr;
}

PlanNode* AstToPlan::translate_query(const syn::Query* query) {
    if (!query->extensions.empty()) {
        fail(query->extensions[0]->location,
             "WITH SESSION/FUNCTION is not supported by the plan transform yet");
        return nullptr;
    }
    std::vector<CteDefinition> definitions;
    if (query->with != nullptr) {
        definitions.reserve(query->with->queries.size);
        for (const syn::WithQuery* cte : query->with->queries) {
            PlanNode* cte_plan = translate_query(cte->query);
            if (cte_plan == nullptr) {
                return nullptr;
            }
            definitions.push_back(CteDefinition{cte->name, cte->column_aliases, cte_plan});
        }
    }
    PlanNode* source = translate_query_body(query->body);
    if (source == nullptr) {
        return nullptr;
    }
    if (!query->order_by.empty()) {
        source = make<Sort>(query->location, query->order_by, source);
    }
    // LIMIT ALL leaves limit == nullptr and is a no-op on its own.
    if (query->offset != nullptr || query->limit != nullptr || query->fetch_first != nullptr ||
        query->fetch_with_ties) {
        syn::Expression* count = query->limit != nullptr ? query->limit : query->fetch_first;
        source = make<Limit>(query->location, count, query->offset, query->fetch_with_ties, source);
    }
    if (query->with != nullptr) {
        source = make<With>(
            query->with->location, query->with->recursive, make_list(definitions), source);
    }
    return source;
}

PlanNode* AstToPlan::translate_query_body(const syn::Node* body) {
    switch (body->kind) {
        case syn::NodeKind::kQuerySpecification:
            return translate_query_specification(body->as<syn::QuerySpecification>());
        case syn::NodeKind::kSetOperation: {
            const auto* n = body->as<syn::SetOperation>();
            if (n->corresponding) {
                fail(n->location, "set-operation CORRESPONDING is not supported yet");
                return nullptr;
            }
            PlanNode* left = translate_query_body(n->left);
            PlanNode* right = translate_query_body(n->right);
            if (left == nullptr || right == nullptr) {
                return nullptr;
            }
            return make<SetOperation>(n->location, n->op, n->all, left, right);
        }
        case syn::NodeKind::kValues: {
            const auto* n = body->as<syn::Values>();
            return make<Values>(n->location, n->rows);
        }
        case syn::NodeKind::kTable: {
            // The TABLE command form: a bare scan of the named table.
            const auto* n = body->as<syn::Table>();
            return make<TableScan>(
                n->location, n->name, syn::NamePart{}, false, syn::AstList<syn::NamePart>{});
        }
        case syn::NodeKind::kQuery:
            // A parenthesized query used as a set-operation operand.
            return translate_query(body->as<syn::Query>());
        default:
            fail(body->location, "unsupported query body in plan transform");
            return nullptr;
    }
}

PlanNode* AstToPlan::translate_query_specification(const syn::QuerySpecification* spec) {
    PlanNode* source = nullptr;
    if (!spec->from.empty()) {
        source = translate_from(spec->from);
        if (source == nullptr) {
            return nullptr;
        }
    }
    if (spec->where != nullptr) {
        source = make<Filter>(spec->where->location, spec->where, source);
    }
    // Collect aggregate and window operations before placing Aggregation and
    // HAVING so that global aggregates also work without an explicit GROUP BY.
    std::vector<syn::Expression*> window_functions;
    bool has_aggregation = false;
    for (const syn::SelectItem* item : spec->select_items) {
        if (item->kind == syn::NodeKind::kSingleColumn) {
            collect_operations(
                item->as<syn::SingleColumn>()->expression, window_functions, has_aggregation);
        }
    }
    if (spec->having != nullptr) {
        std::vector<syn::Expression*> ignored_windows;
        collect_operations(spec->having, ignored_windows, has_aggregation);
    }
    if (!spec->group_by.empty() || has_aggregation) {
        source = make<Aggregation>(spec->location, spec->group_by, spec->group_by_distinct, source);
    }
    if (spec->having != nullptr) {
        source = make<Filter>(spec->having->location, spec->having, source);
    }
    // Windowed functions of the select list also stay inside the projections;
    // a real engine would replace them with symbols.
    if (!window_functions.empty() || !spec->window_definitions.empty()) {
        source = make<Window>(
            spec->location, make_list(window_functions), spec->window_definitions, source);
    }
    std::vector<Projection> projections;
    projections.reserve(spec->select_items.size);
    for (const syn::SelectItem* item : spec->select_items) {
        if (item->kind == syn::NodeKind::kSingleColumn) {
            const auto* n = item->as<syn::SingleColumn>();
            projections.push_back(
                Projection{n->expression, n->alias, n->has_alias, false, {}, n->column_aliases});
            continue;
        }
        const auto* n = item->as<syn::AllColumns>();
        if (n->target != nullptr) {
            fail(n->location, "the (expr).* select form is not supported in plans yet");
            return nullptr;
        }
        projections.push_back(Projection{nullptr, {}, false, true, n->prefix, {}});
    }
    return make<Project>(spec->location, make_list(projections), spec->distinct, source);
}

PlanNode* AstToPlan::translate_from(const syn::AstList<syn::Relation*>& from) {
    PlanNode* left = translate_relation(from[0]);
    for (uint32_t i = 1; i < from.size && left != nullptr; ++i) {
        PlanNode* right = translate_relation(from[i]);
        if (right == nullptr) {
            return nullptr;
        }
        // A multi-relation FROM list is a chain of cross joins.
        left = make<Join>(from[i]->location,
                          syn::JoinType::kCross,
                          false,
                          left,
                          right,
                          nullptr,
                          syn::AstList<syn::NamePart>{});
    }
    return left;
}

PlanNode* AstToPlan::translate_relation(const syn::Relation* relation) {
    switch (relation->kind) {
        case syn::NodeKind::kTable: {
            const auto* n = relation->as<syn::Table>();
            if (n->query_period != nullptr) {
                fail(n->location, "temporal tables are not supported by the plan transform yet");
                return nullptr;
            }
            return make<TableScan>(
                n->location, n->name, syn::NamePart{}, false, syn::AstList<syn::NamePart>{});
        }
        case syn::NodeKind::kAliasedRelation: {
            const auto* n = relation->as<syn::AliasedRelation>();
            PlanNode* child = translate_relation(n->relation);
            if (child == nullptr) {
                return nullptr;
            }
            if (child->kind == PlanKind::kTableScan) {
                auto* scan = child->as<TableScan>();
                scan->alias = n->alias;
                scan->has_alias = true;
                scan->column_aliases = n->column_aliases;
                return child;
            }
            if (!n->column_aliases.empty()) {
                return make<RelationAlias>(n->location, child, n->alias, n->column_aliases);
            }
            // Plain aliases on other relations are scoping information only.
            return child;
        }
        case syn::NodeKind::kJoin: {
            const auto* n = relation->as<syn::Join>();
            PlanNode* left = translate_relation(n->left);
            PlanNode* right = translate_relation(n->right);
            if (left == nullptr || right == nullptr) {
                return nullptr;
            }
            return make<Join>(
                n->location, n->join_type, n->natural, left, right, n->on, n->using_columns);
        }
        case syn::NodeKind::kTableSubquery: {
            return translate_query(relation->as<syn::TableSubquery>()->query);
        }
        case syn::NodeKind::kUnnest: {
            const auto* n = relation->as<syn::Unnest>();
            return make<Unnest>(n->location, n->expressions, n->with_ordinality);
        }
        case syn::NodeKind::kLateralView: {
            const auto* n = relation->as<syn::LateralView>();
            PlanNode* input = translate_relation(n->relation);
            if (input == nullptr) {
                return nullptr;
            }
            // Hive LATERAL VIEW is a correlated UNNEST joined with its input.
            // Table/column aliases are name-binding metadata, outside this plan.
            PlanNode* unnest = make<Unnest>(
                n->location, make_list(std::vector<syn::Expression*>{n->function}), false);
            return make<Join>(n->location,
                              n->outer ? syn::JoinType::kLeft : syn::JoinType::kCross,
                              false,
                              input,
                              unnest,
                              nullptr,
                              syn::AstList<syn::NamePart>{});
        }
        case syn::NodeKind::kNearest: {
            const auto* n = relation->as<syn::Nearest>();
            PlanNode* input = translate_relation(n->relation);
            if (input == nullptr) {
                return nullptr;
            }
            return make<Nearest>(n->location, input, n->where, n->match);
        }
        case syn::NodeKind::kLateral:
            fail(relation->location, "LATERAL is not supported by the plan transform yet");
            return nullptr;
        case syn::NodeKind::kTableSample: {
            const auto* n = relation->as<syn::TableSample>();
            PlanNode* input = translate_relation(n->relation);
            if (input == nullptr) {
                return nullptr;
            }
            return make<TableSample>(n->location, input, n->sample_type, n->percentage);
        }
        default:
            fail(relation->location, "unsupported relation in plan transform");
            return nullptr;
    }
}

// Recursively collects FunctionCall nodes that carry an OVER clause.
// Subqueries are not descended into: their windowed calls belong to the
// subquery's own plan.
void AstToPlan::collect_operations(syn::Expression* expr,
                                   std::vector<syn::Expression*>& out,
                                   bool& has_aggregation) {
    const auto visit = [&](syn::Expression* child) {
        collect_operations(child, out, has_aggregation);
    };
    const auto each = [&visit](syn::AstList<syn::Expression*> items) {
        for (syn::Expression* item : items) {
            visit(item);
        }
    };
    const auto each_sort_key = [&visit](syn::AstList<syn::SortItem*> items) {
        for (syn::SortItem* item : items) {
            visit(item->sort_key);
        }
    };
    const auto each_argument = [&visit](syn::AstList<syn::CallArgument*> arguments) {
        for (syn::CallArgument* argument : arguments) {
            visit(argument->value);
        }
    };
    switch (expr->kind) {
        case syn::NodeKind::kDereference:
            visit(expr->as<syn::DereferenceExpression>()->base);
            break;
        case syn::NodeKind::kArithmeticBinary: {
            const auto* n = expr->as<syn::ArithmeticBinaryExpression>();
            visit(n->left);
            visit(n->right);
            break;
        }
        case syn::NodeKind::kArithmeticUnary:
            visit(expr->as<syn::ArithmeticUnaryExpression>()->value);
            break;
        case syn::NodeKind::kComparison: {
            const auto* n = expr->as<syn::ComparisonExpression>();
            if (n->left != nullptr) {
                visit(n->left);
            }
            visit(n->right);
            break;
        }
        case syn::NodeKind::kIsNull: {
            const auto* n = expr->as<syn::IsNullPredicate>();
            if (n->value != nullptr) {
                visit(n->value);
            }
            break;
        }
        case syn::NodeKind::kBetween: {
            const auto* n = expr->as<syn::BetweenPredicate>();
            if (n->value != nullptr) {
                visit(n->value);
            }
            visit(n->min);
            visit(n->max);
            break;
        }
        case syn::NodeKind::kInList:
            each(expr->as<syn::InListExpression>()->items);
            break;
        case syn::NodeKind::kInPredicate: {
            const auto* n = expr->as<syn::InPredicate>();
            if (n->value != nullptr) {
                visit(n->value);
            }
            if (n->value_list->kind == syn::NodeKind::kInList) {
                visit(n->value_list);
            }
            break;
        }
        case syn::NodeKind::kLike: {
            const auto* n = expr->as<syn::LikePredicate>();
            if (n->value != nullptr) {
                visit(n->value);
            }
            visit(n->pattern);
            if (n->escape != nullptr) {
                visit(n->escape);
            }
            break;
        }
        case syn::NodeKind::kLogicalBinary: {
            const auto* n = expr->as<syn::LogicalBinaryExpression>();
            visit(n->left);
            visit(n->right);
            break;
        }
        case syn::NodeKind::kNot:
            visit(expr->as<syn::NotExpression>()->value);
            break;
        case syn::NodeKind::kSimpleCase: {
            const auto* n = expr->as<syn::SimpleCaseExpression>();
            visit(n->operand);
            for (const syn::WhenClause* w : n->when_clauses) {
                visit(w->when);
                visit(w->result);
            }
            if (n->else_result != nullptr) {
                visit(n->else_result);
            }
            break;
        }
        case syn::NodeKind::kSearchedCase: {
            const auto* n = expr->as<syn::SearchedCaseExpression>();
            for (const syn::WhenClause* w : n->when_clauses) {
                visit(w->when);
                visit(w->result);
            }
            if (n->else_result != nullptr) {
                visit(n->else_result);
            }
            break;
        }
        case syn::NodeKind::kCast:
            visit(expr->as<syn::Cast>()->expression);
            break;
        case syn::NodeKind::kExtract:
            visit(expr->as<syn::ExtractExpression>()->value);
            break;
        case syn::NodeKind::kNormalize:
            visit(expr->as<syn::NormalizeExpression>()->value);
            break;
        case syn::NodeKind::kJson: {
            const auto* n = expr->as<syn::JsonExpression>();
            const auto visit_json_value = [&visit](const syn::JsonValueExpression* value) {
                if (value != nullptr) {
                    visit(value->value);
                }
            };
            if (n->invocation != nullptr) {
                visit_json_value(n->invocation->input);
                for (const syn::JsonPathParameter* parameter : n->invocation->parameters) {
                    visit_json_value(parameter->value);
                }
            }
            visit_json_value(n->input);
            for (const syn::JsonMember* member : n->members) {
                if (member->key != nullptr) {
                    visit(member->key);
                }
                visit_json_value(member->value);
            }
            if (n->empty_default != nullptr) {
                visit(n->empty_default);
            }
            if (n->error_default != nullptr) {
                visit(n->error_default);
            }
            break;
        }
        case syn::NodeKind::kFunctionCall: {
            const auto* n = expr->as<syn::FunctionCall>();
            if (n->window != nullptr || n->has_window_ref) {
                out.push_back(expr);
            } else if (is_aggregate_call(n)) {
                has_aggregation = true;
            }
            each_argument(n->args);
            if (n->filter != nullptr) {
                visit(n->filter);
            }
            each_sort_key(n->order_by);
            break;
        }
        case syn::NodeKind::kMethodCall: {
            const auto* n = expr->as<syn::MethodCall>();
            visit(n->receiver);
            each_argument(n->args);
            break;
        }
        case syn::NodeKind::kStaticMethodCall:
            each_argument(expr->as<syn::StaticMethodCall>()->args);
            break;
        case syn::NodeKind::kSubscript: {
            const auto* n = expr->as<syn::SubscriptExpression>();
            visit(n->base);
            visit(n->index);
            break;
        }
        case syn::NodeKind::kLambda:
            visit(expr->as<syn::LambdaExpression>()->body);
            break;
        case syn::NodeKind::kRow:
            each(expr->as<syn::Row>()->items);
            break;
        case syn::NodeKind::kArrayConstructor:
            each(expr->as<syn::ArrayConstructor>()->items);
            break;
        case syn::NodeKind::kTrim: {
            const auto* n = expr->as<syn::TrimExpression>();
            visit(n->source);
            if (n->chars != nullptr) {
                visit(n->chars);
            }
            break;
        }
        case syn::NodeKind::kSubstring: {
            const auto* n = expr->as<syn::SubstringExpression>();
            visit(n->value);
            visit(n->start);
            if (n->length != nullptr) {
                visit(n->length);
            }
            break;
        }
        case syn::NodeKind::kPosition: {
            const auto* n = expr->as<syn::PositionExpression>();
            visit(n->needle);
            visit(n->haystack);
            break;
        }
        case syn::NodeKind::kOverlay: {
            const auto* n = expr->as<syn::OverlayExpression>();
            visit(n->value);
            visit(n->replacement);
            visit(n->start);
            if (n->length != nullptr) {
                visit(n->length);
            }
            break;
        }
        case syn::NodeKind::kAtTimeZone: {
            const auto* n = expr->as<syn::AtTimeZone>();
            visit(n->value);
            if (n->zone != nullptr) {
                visit(n->zone);
            }
            break;
        }
        case syn::NodeKind::kBooleanTest: {
            const auto* n = expr->as<syn::BooleanTestPredicate>();
            if (n->value != nullptr) {
                visit(n->value);
            }
            break;
        }
        case syn::NodeKind::kQuantifiedComparison: {
            const auto* n = expr->as<syn::QuantifiedComparisonExpression>();
            if (n->value != nullptr) {
                visit(n->value);
            }
            break;
        }
        case syn::NodeKind::kMatchPredicate: {
            const auto* n = expr->as<syn::MatchPredicate>();
            if (n->value != nullptr) {
                visit(n->value);
            }
            break;
        }
        case syn::NodeKind::kGroupingOperation:
            each(expr->as<syn::GroupingOperation>()->args);
            break;
        case syn::NodeKind::kListagg: {
            const auto* n = expr->as<syn::ListaggExpression>();
            if (n->window != nullptr || n->has_window_ref) {
                out.push_back(expr);
            } else {
                has_aggregation = true;
            }
            visit(n->value);
            if (n->separator != nullptr) {
                visit(n->separator);
            }
            if (n->filter != nullptr) {
                visit(n->filter);
            }
            each_sort_key(n->order_by);
            break;
        }
        case syn::NodeKind::kMeasure: {
            const auto* n = expr->as<syn::MeasureExpression>();
            if (n->window != nullptr || n->has_window_ref) {
                out.push_back(expr);
            }
            break;
        }
        // Leaves, and subqueries which form their own scope.
        default:
            break;
    }
}

} // namespace pl::prism::plan
