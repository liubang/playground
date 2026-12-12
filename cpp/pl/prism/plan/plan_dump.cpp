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

#include "cpp/pl/prism/plan/plan_dump.h"

#include <vector>

#include "cpp/pl/prism/printer/sql_printer.h"
#include "cpp/pl/prism/syntax/ast_dump.h"

namespace pl::prism::plan {

namespace {

class Dumper {
public:
    std::string run(const PlanNode* node) {
        visit(node);
        return std::move(out_);
    }

private:
    void append(std::string_view s) { out_.append(s); }
    void space() { out_.push_back(' '); }

    void name_parts(const syntax::AstList<syntax::NamePart>& parts) {
        for (uint32_t i = 0; i < parts.size; ++i) {
            if (i > 0) {
                out_.push_back('.');
            }
            append(parts[i].text);
        }
    }

    void name_list(const syntax::AstList<syntax::NamePart>& parts) {
        out_.push_back('(');
        for (uint32_t i = 0; i < parts.size; ++i) {
            if (i > 0) {
                space();
            }
            append(parts[i].text);
        }
        out_.push_back(')');
    }

    void expr(const syntax::Expression* e) { append(syntax::dump(e)); }

    // A nullable source is printed as '_' (SELECT/WHERE without FROM).
    void source(const PlanNode* node) {
        space();
        if (node == nullptr) {
            out_.push_back('_');
        } else {
            visit(node);
        }
    }

    void visit(const PlanNode* node) {
        switch (node->kind) {
            case PlanKind::kTableScan: {
                const auto* n = node->as<TableScan>();
                append("(scan ");
                name_parts(n->name);
                if (n->has_alias) {
                    append(" AS ");
                    append(n->alias.text);
                    if (!n->column_aliases.empty()) {
                        space();
                        name_list(n->column_aliases);
                    }
                }
                out_.push_back(')');
                break;
            }
            case PlanKind::kRelationAlias: {
                const auto* n = node->as<RelationAlias>();
                append("(alias");
                source(n->source);
                space();
                append(n->alias.text);
                space();
                name_list(n->column_aliases);
                out_.push_back(')');
                break;
            }
            case PlanKind::kTableSample: {
                const auto* n = node->as<TableSample>();
                append(n->sample_type == syntax::SampleType::kBernoulli ? "(sample BERNOULLI"
                                                                        : "(sample SYSTEM");
                source(n->source);
                space();
                expr(n->percentage);
                out_.push_back(')');
                break;
            }
            case PlanKind::kValues: {
                const auto* n = node->as<Values>();
                append("(values");
                for (syntax::Expression* row : n->rows) {
                    space();
                    expr(row);
                }
                out_.push_back(')');
                break;
            }
            case PlanKind::kUnnest: {
                const auto* n = node->as<Unnest>();
                append(n->with_ordinality ? "(unnest-ord" : "(unnest");
                for (syntax::Expression* e : n->expressions) {
                    space();
                    expr(e);
                }
                out_.push_back(')');
                break;
            }
            case PlanKind::kNearest: {
                const auto* n = node->as<Nearest>();
                append("(nearest");
                source(n->source);
                if (n->where != nullptr) {
                    append(" (where ");
                    expr(n->where);
                    out_.push_back(')');
                }
                append(" (match ");
                expr(n->match);
                append("))");
                break;
            }
            case PlanKind::kProject: {
                const auto* n = node->as<Project>();
                append("(project");
                if (n->distinct) {
                    append(" distinct");
                }
                for (const Projection& p : n->projections) {
                    space();
                    if (p.star) {
                        if (p.star_prefix.empty()) {
                            out_.push_back('*');
                        } else {
                            name_parts(p.star_prefix);
                            append(".*");
                        }
                    } else {
                        append("(col ");
                        expr(p.expression);
                        if (p.has_alias) {
                            space();
                            append(p.alias.text);
                        }
                        if (!p.column_aliases.empty()) {
                            append(" (as ");
                            name_list(p.column_aliases);
                            out_.push_back(')');
                        }
                        out_.push_back(')');
                    }
                }
                source(n->source);
                out_.push_back(')');
                break;
            }
            case PlanKind::kFilter: {
                const auto* n = node->as<Filter>();
                append("(filter ");
                expr(n->predicate);
                source(n->source);
                out_.push_back(')');
                break;
            }
            case PlanKind::kAggregation: {
                const auto* n = node->as<Aggregation>();
                append(n->distinct ? "(agg distinct (keys" : "(agg (keys");
                for (syntax::Expression* key : n->grouping_keys) {
                    space();
                    expr(key);
                }
                out_.push_back(')');
                source(n->source);
                out_.push_back(')');
                break;
            }
            case PlanKind::kWindow: {
                const auto* n = node->as<Window>();
                append("(window (fns");
                for (syntax::Expression* fn : n->functions) {
                    space();
                    expr(fn);
                }
                out_.push_back(')');
                if (!n->definitions.empty()) {
                    append(" (defs");
                    for (const syntax::WindowDefinition* def : n->definitions) {
                        space();
                        append(def->name.text);
                    }
                    out_.push_back(')');
                }
                source(n->source);
                out_.push_back(')');
                break;
            }
            case PlanKind::kSort: {
                const auto* n = node->as<Sort>();
                append("(sort (items");
                for (syntax::SortItem* item : n->items) {
                    space();
                    append(syntax::dump(item));
                }
                out_.push_back(')');
                source(n->source);
                out_.push_back(')');
                break;
            }
            case PlanKind::kLimit: {
                const auto* n = node->as<Limit>();
                append("(limit");
                if (n->count != nullptr) {
                    append(" (count ");
                    expr(n->count);
                    out_.push_back(')');
                }
                if (n->offset != nullptr) {
                    append(" (offset ");
                    expr(n->offset);
                    out_.push_back(')');
                }
                if (n->with_ties) {
                    append(" ties");
                }
                source(n->source);
                out_.push_back(')');
                break;
            }
            case PlanKind::kJoin: {
                const auto* n = node->as<Join>();
                append("(join ");
                if (n->natural) {
                    append("NATURAL ");
                }
                switch (n->join_type) {
                    case syntax::JoinType::kInner:
                        append("INNER");
                        break;
                    case syntax::JoinType::kLeft:
                        append("LEFT");
                        break;
                    case syntax::JoinType::kRight:
                        append("RIGHT");
                        break;
                    case syntax::JoinType::kFull:
                        append("FULL");
                        break;
                    case syntax::JoinType::kCross:
                        append("CROSS");
                        break;
                }
                space();
                visit(n->left);
                space();
                visit(n->right);
                if (n->on != nullptr) {
                    append(" (on ");
                    expr(n->on);
                    out_.push_back(')');
                }
                if (!n->using_columns.empty()) {
                    append(" (using ");
                    name_list(n->using_columns);
                    out_.push_back(')');
                }
                out_.push_back(')');
                break;
            }
            case PlanKind::kWith: {
                const auto* n = node->as<With>();
                append(n->recursive ? "(with recursive" : "(with");
                for (const CteDefinition& cte : n->definitions) {
                    append(" (cte ");
                    append(cte.name.text);
                    if (!cte.column_aliases.empty()) {
                        space();
                        name_list(cte.column_aliases);
                    }
                    source(cte.query);
                    out_.push_back(')');
                }
                source(n->source);
                out_.push_back(')');
                break;
            }
            case PlanKind::kScript: {
                const auto* n = node->as<Script>();
                append("(script");
                for (const PlanNode* statement : n->statements) {
                    space();
                    visit(statement);
                }
                out_.push_back(')');
                break;
            }
            case PlanKind::kCreateTable: {
                const auto* n = node->as<CreateTable>();
                append("(create-table ");
                name_parts(n->name);
                if (n->if_not_exists) {
                    append(" if-not-exists");
                }
                source(n->source);
                out_.push_back(')');
                break;
            }
            case PlanKind::kShow: {
                const auto* n = node->as<Show>();
                append(n->show_kind == syntax::ShowKind::kPartitions ? "(show partitions "
                                                                     : "(show create-table ");
                name_parts(n->name);
                out_.push_back(')');
                break;
            }
            case PlanKind::kSetOperation: {
                const auto* n = node->as<SetOperation>();
                switch (n->op) {
                    case syntax::SetOp::kUnion:
                        append("(union");
                        break;
                    case syntax::SetOp::kIntersect:
                        append("(intersect");
                        break;
                    case syntax::SetOp::kExcept:
                        append("(except");
                        break;
                }
                if (n->all) {
                    append(" all");
                }
                space();
                visit(n->left);
                space();
                visit(n->right);
                out_.push_back(')');
                break;
            }
        }
    }

    std::string out_;
};

struct DisplayNode {
    std::string label;
    std::vector<DisplayNode> children;
};

class TreeDumper {
public:
    explicit TreeDumper(PlanTreeDumpOptions options) : options_(options) {}

    std::string run(const PlanNode* node) {
        render(build(node), "", true, true);
        return std::move(out_);
    }

private:
    std::string name_parts(const syntax::AstList<syntax::NamePart>& parts) const {
        std::string result;
        for (uint32_t i = 0; i < parts.size; ++i) {
            if (i > 0) {
                result.push_back('.');
            }
            result.append(printer::print_name(parts[i], options_.dialect));
        }
        return result;
    }

    std::string name_list(const syntax::AstList<syntax::NamePart>& parts) const {
        std::string result = "(";
        for (uint32_t i = 0; i < parts.size; ++i) {
            if (i > 0) {
                result.append(", ");
            }
            result.append(printer::print_name(parts[i], options_.dialect));
        }
        result.push_back(')');
        return result;
    }

    std::string node_label(const PlanNode* node, std::string label) const {
        if (options_.show_locations) {
            label.append(" [");
            label.append(std::to_string(node->location.line));
            label.push_back(':');
            label.append(std::to_string(node->location.column));
            label.push_back(']');
        }
        return label;
    }

    DisplayNode expression(std::string label, const syntax::Node* node) const {
        DisplayNode result;
        if (node == nullptr) {
            result.label = std::move(label) + ": _";
            return result;
        }
        if (options_.expressions == PlanExpressionFormat::kSql) {
            result.label = std::move(label) + ": " + printer::print(node, options_.dialect);
        } else {
            result.label = std::move(label) + ":\n" +
                           syntax::dump_tree(node, {.show_locations = options_.show_locations});
        }
        return result;
    }

    static DisplayNode text(std::string label) {
        DisplayNode result;
        result.label = std::move(label);
        return result;
    }

    void source(DisplayNode& parent, const PlanNode* node) const {
        if (node == nullptr) {
            parent.children.push_back(text("source: _"));
        } else {
            DisplayNode child = build(node);
            child.label = "source: " + child.label;
            parent.children.push_back(std::move(child));
        }
    }

    static const char* join_name(syntax::JoinType type) {
        switch (type) {
            case syntax::JoinType::kInner:
                return "INNER";
            case syntax::JoinType::kLeft:
                return "LEFT";
            case syntax::JoinType::kRight:
                return "RIGHT";
            case syntax::JoinType::kFull:
                return "FULL";
            case syntax::JoinType::kCross:
                return "CROSS";
        }
        return "?";
    }

    DisplayNode build(const PlanNode* node) const {
        DisplayNode result;
        switch (node->kind) {
            case PlanKind::kTableScan: {
                const auto* n = node->as<TableScan>();
                std::string label = "TableScan(" + name_parts(n->name);
                if (n->has_alias) {
                    label.append(" AS ");
                    label.append(printer::print_name(n->alias, options_.dialect));
                    if (!n->column_aliases.empty()) {
                        label.push_back(' ');
                        label.append(name_list(n->column_aliases));
                    }
                }
                label.push_back(')');
                result.label = node_label(node, std::move(label));
                break;
            }
            case PlanKind::kRelationAlias: {
                const auto* n = node->as<RelationAlias>();
                std::string label = "RelationAlias AS ";
                label.append(printer::print_name(n->alias, options_.dialect));
                label.push_back(' ');
                label.append(name_list(n->column_aliases));
                result.label = node_label(node, std::move(label));
                source(result, n->source);
                break;
            }
            case PlanKind::kTableSample: {
                const auto* n = node->as<TableSample>();
                result.label = node_label(node,
                                          n->sample_type == syntax::SampleType::kBernoulli
                                              ? "TableSample [BERNOULLI]"
                                              : "TableSample [SYSTEM]");
                result.children.push_back(expression("percentage", n->percentage));
                source(result, n->source);
                break;
            }
            case PlanKind::kValues: {
                const auto* n = node->as<Values>();
                result.label = node_label(node, "Values");
                for (uint32_t i = 0; i < n->rows.size; ++i) {
                    result.children.push_back(
                        expression("row[" + std::to_string(i) + "]", n->rows[i]));
                }
                break;
            }
            case PlanKind::kUnnest: {
                const auto* n = node->as<Unnest>();
                result.label =
                    node_label(node, n->with_ordinality ? "Unnest [with ordinality]" : "Unnest");
                for (uint32_t i = 0; i < n->expressions.size; ++i) {
                    result.children.push_back(
                        expression("expression[" + std::to_string(i) + "]", n->expressions[i]));
                }
                break;
            }
            case PlanKind::kNearest: {
                const auto* n = node->as<Nearest>();
                result.label = node_label(node, "Nearest");
                if (n->where != nullptr) {
                    result.children.push_back(expression("where", n->where));
                }
                result.children.push_back(expression("match", n->match));
                source(result, n->source);
                break;
            }
            case PlanKind::kProject: {
                const auto* n = node->as<Project>();
                result.label = node_label(node, n->distinct ? "Project [distinct]" : "Project");
                for (const Projection& p : n->projections) {
                    if (p.star) {
                        result.children.push_back(
                            text("output: " +
                                 (p.star_prefix.empty() ? "*" : name_parts(p.star_prefix) + ".*")));
                        continue;
                    }
                    if (!p.column_aliases.empty()) {
                        DisplayNode output = expression("output", p.expression);
                        if (options_.expressions == PlanExpressionFormat::kSql) {
                            output.label.append(" AS ");
                        } else {
                            output.label.append(" (aliases ");
                        }
                        output.label.append(name_list(p.column_aliases));
                        if (options_.expressions != PlanExpressionFormat::kSql) {
                            output.label.push_back(')');
                        }
                        result.children.push_back(std::move(output));
                    } else if (options_.expressions == PlanExpressionFormat::kSql && p.has_alias) {
                        DisplayNode output = expression("output", p.expression);
                        output.label.append(" AS ");
                        output.label.append(printer::print_name(p.alias, options_.dialect));
                        result.children.push_back(std::move(output));
                    } else {
                        const std::string label =
                            p.has_alias ? "output (alias " + std::string(p.alias.text) + ")"
                                        : "output";
                        result.children.push_back(expression(label, p.expression));
                    }
                }
                source(result, n->source);
                break;
            }
            case PlanKind::kFilter: {
                const auto* n = node->as<Filter>();
                result.label = node_label(node, "Filter");
                result.children.push_back(expression("predicate", n->predicate));
                source(result, n->source);
                break;
            }
            case PlanKind::kAggregation: {
                const auto* n = node->as<Aggregation>();
                result.label =
                    node_label(node, n->distinct ? "Aggregation [distinct]" : "Aggregation");
                if (n->grouping_keys.empty()) {
                    result.children.push_back(text("keys: []"));
                }
                for (uint32_t i = 0; i < n->grouping_keys.size; ++i) {
                    result.children.push_back(
                        expression("key[" + std::to_string(i) + "]", n->grouping_keys[i]));
                }
                source(result, n->source);
                break;
            }
            case PlanKind::kWindow: {
                const auto* n = node->as<Window>();
                result.label = node_label(node, "Window");
                for (uint32_t i = 0; i < n->functions.size; ++i) {
                    result.children.push_back(
                        expression("function[" + std::to_string(i) + "]", n->functions[i]));
                }
                for (uint32_t i = 0; i < n->definitions.size; ++i) {
                    result.children.push_back(
                        expression("definition[" + std::to_string(i) + "]", n->definitions[i]));
                }
                source(result, n->source);
                break;
            }
            case PlanKind::kSort: {
                const auto* n = node->as<Sort>();
                result.label = node_label(node, "Sort");
                for (uint32_t i = 0; i < n->items.size; ++i) {
                    result.children.push_back(
                        expression("item[" + std::to_string(i) + "]", n->items[i]));
                }
                source(result, n->source);
                break;
            }
            case PlanKind::kLimit: {
                const auto* n = node->as<Limit>();
                result.label = node_label(node, n->with_ties ? "Limit [with ties]" : "Limit");
                if (n->count != nullptr) {
                    result.children.push_back(expression("count", n->count));
                }
                if (n->offset != nullptr) {
                    result.children.push_back(expression("offset", n->offset));
                }
                source(result, n->source);
                break;
            }
            case PlanKind::kJoin: {
                const auto* n = node->as<Join>();
                std::string label = "Join(";
                if (n->natural) {
                    label.append("NATURAL ");
                }
                label.append(join_name(n->join_type));
                label.push_back(')');
                result.label = node_label(node, std::move(label));
                DisplayNode left = build(n->left);
                left.label = "left: " + left.label;
                result.children.push_back(std::move(left));
                DisplayNode right = build(n->right);
                right.label = "right: " + right.label;
                result.children.push_back(std::move(right));
                if (n->on != nullptr) {
                    result.children.push_back(expression("on", n->on));
                }
                if (!n->using_columns.empty()) {
                    result.children.push_back(text("using: " + name_list(n->using_columns)));
                }
                break;
            }
            case PlanKind::kWith: {
                const auto* n = node->as<With>();
                result.label = node_label(node, n->recursive ? "With [recursive]" : "With");
                for (uint32_t i = 0; i < n->definitions.size; ++i) {
                    const CteDefinition& cte = n->definitions[i];
                    DisplayNode definition = build(cte.query);
                    std::string label = "cte[" + std::to_string(i) +
                                        "]: " + printer::print_name(cte.name, options_.dialect);
                    if (!cte.column_aliases.empty()) {
                        label.append(name_list(cte.column_aliases));
                    }
                    definition.label = label + " -> " + definition.label;
                    result.children.push_back(std::move(definition));
                }
                source(result, n->source);
                break;
            }
            case PlanKind::kScript: {
                const auto* n = node->as<Script>();
                result.label = node_label(node, "Script");
                for (uint32_t i = 0; i < n->statements.size; ++i) {
                    DisplayNode statement = build(n->statements[i]);
                    statement.label = "statement[" + std::to_string(i) + "]: " + statement.label;
                    result.children.push_back(std::move(statement));
                }
                break;
            }
            case PlanKind::kCreateTable: {
                const auto* n = node->as<CreateTable>();
                result.label = node_label(node,
                                          "CreateTable(" + name_parts(n->name) +
                                              (n->if_not_exists ? ", if not exists" : "") + ")");
                source(result, n->source);
                break;
            }
            case PlanKind::kShow: {
                const auto* n = node->as<Show>();
                const std::string operation = n->show_kind == syntax::ShowKind::kPartitions
                                                  ? "ShowPartitions("
                                                  : "ShowCreateTable(";
                result.label = node_label(node, operation + name_parts(n->name) + ")");
                break;
            }
            case PlanKind::kSetOperation: {
                const auto* n = node->as<SetOperation>();
                std::string label;
                switch (n->op) {
                    case syntax::SetOp::kUnion:
                        label = "Union";
                        break;
                    case syntax::SetOp::kIntersect:
                        label = "Intersect";
                        break;
                    case syntax::SetOp::kExcept:
                        label = "Except";
                        break;
                }
                if (n->all) {
                    label.append(" [all]");
                }
                result.label = node_label(node, std::move(label));
                DisplayNode left = build(n->left);
                left.label = "left: " + left.label;
                result.children.push_back(std::move(left));
                DisplayNode right = build(n->right);
                right.label = "right: " + right.label;
                result.children.push_back(std::move(right));
                break;
            }
        }
        return result;
    }

    void render(const DisplayNode& node, const std::string& prefix, bool last, bool root = false) {
        const std::string child_prefix = prefix + (root ? "" : (last ? "   " : "│  "));
        out_.append(prefix);
        if (!root) {
            out_.append(last ? "└─ " : "├─ ");
        }
        size_t line_start = 0;
        while (true) {
            const size_t line_end = node.label.find('\n', line_start);
            if (line_start != 0) {
                out_.push_back('\n');
                out_.append(child_prefix);
            }
            out_.append(node.label, line_start, line_end - line_start);
            if (line_end == std::string::npos) {
                break;
            }
            line_start = line_end + 1;
        }
        for (size_t i = 0; i < node.children.size(); ++i) {
            out_.push_back('\n');
            render(node.children[i], child_prefix, i + 1 == node.children.size());
        }
    }

    PlanTreeDumpOptions options_;
    std::string out_;
};

} // namespace

std::string dump(const PlanNode* node) {
    Dumper dumper;
    return dumper.run(node);
}

std::string dump_tree(const PlanNode* node, const PlanTreeDumpOptions& options) {
    TreeDumper dumper(options);
    return dumper.run(node);
}

} // namespace pl::prism::plan
