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

#include "cpp/pl/prism/syntax/ast_dump.h"

#include <memory>
#include <vector>

namespace pl::prism::syntax {

namespace {

const char* arithmetic_op_symbol(ArithmeticOp op) {
    switch (op) {
        case ArithmeticOp::kAdd:
            return "+";
        case ArithmeticOp::kSubtract:
            return "-";
        case ArithmeticOp::kMultiply:
            return "*";
        case ArithmeticOp::kDivide:
            return "/";
        case ArithmeticOp::kModulus:
            return "%";
        case ArithmeticOp::kConcatenate:
            return "||";
        case ArithmeticOp::kBitwiseOr:
            return "|";
        case ArithmeticOp::kBitwiseXor:
            return "^";
        case ArithmeticOp::kBitwiseAnd:
            return "&";
    }
    return "?";
}

const char* comparison_op_symbol(ComparisonOp op) {
    switch (op) {
        case ComparisonOp::kEqual:
            return "=";
        case ComparisonOp::kNotEqual:
            return "<>";
        case ComparisonOp::kLessThan:
            return "<";
        case ComparisonOp::kGreaterThan:
            return ">";
        case ComparisonOp::kLessThanOrEqual:
            return "<=";
        case ComparisonOp::kGreaterThanOrEqual:
            return ">=";
        case ComparisonOp::kIsDistinctFrom:
            return "isdistinct";
    }
    return "?";
}

const char* join_type_name(JoinType type) {
    switch (type) {
        case JoinType::kInner:
            return "INNER";
        case JoinType::kLeft:
            return "LEFT";
        case JoinType::kRight:
            return "RIGHT";
        case JoinType::kFull:
            return "FULL";
        case JoinType::kCross:
            return "CROSS";
    }
    return "?";
}

const char* set_op_name(SetOp op) {
    switch (op) {
        case SetOp::kUnion:
            return "union";
        case SetOp::kIntersect:
            return "intersect";
        case SetOp::kExcept:
            return "except";
    }
    return "?";
}

const char* frame_type_name(FrameType type) {
    switch (type) {
        case FrameType::kRows:
            return "ROWS";
        case FrameType::kRange:
            return "RANGE";
        case FrameType::kGroups:
            return "GROUPS";
    }
    return "?";
}

struct DumpEvent {
    enum class Type {
        kBegin,
        kEnd,
        kText,
        kAtom,
    };

    Type type;
    const Node* node = nullptr;
    std::string text;
};

class Dumper {
public:
    explicit Dumper(bool structured = false) : structured_(structured) {}

    std::string run(const Node* node) {
        visit(node);
        return std::move(out_);
    }

    const std::vector<DumpEvent>& run_tree(const Node* node) {
        visit(node);
        return events_;
    }

private:
    void append(std::string_view s) {
        if (structured_) {
            events_.push_back({.type = DumpEvent::Type::kText, .text = std::string(s)});
        } else {
            out_.append(s);
        }
    }
    void push(char c) {
        if (structured_) {
            events_.push_back({.type = DumpEvent::Type::kText, .text = std::string(1, c)});
        } else {
            out_.push_back(c);
        }
    }
    // Emits an opaque field value. Unlike regular text, its whitespace and
    // parentheses must not be interpreted as s-expression structure.
    void atom(std::string_view s) {
        if (structured_) {
            events_.push_back({.type = DumpEvent::Type::kAtom, .text = std::string(s)});
        } else {
            out_.append(s);
        }
    }
    void space() { push(' '); }

    // Partial predicates (a WHEN of a simple CASE) have a null left operand,
    // printed as '_'.
    void visit_opt(const Node* node) {
        if (node == nullptr) {
            push('_');
        } else {
            visit(node);
        }
    }

    void name_parts(const AstList<NamePart>& parts) {
        for (uint32_t i = 0; i < parts.size; ++i) {
            if (i > 0) {
                push('.');
            }
            append(parts[i].text);
        }
    }

    template <typename T> void each(const AstList<T>& items, void (Dumper::*fn)(T)) {
        for (T item : items) {
            space();
            (this->*fn)(item);
        }
    }

    void type(const TypeName* t) { visit(t); }

    void type_impl(const TypeName* t) {
        append(t->name);
        if (!t->num_args.empty()) {
            push('(');
            for (uint32_t i = 0; i < t->num_args.size; ++i) {
                if (i > 0) {
                    push(',');
                }
                append(t->num_args[i]);
            }
            push(')');
        }
        if (!t->type_args.empty()) {
            push('(');
            for (uint32_t i = 0; i < t->type_args.size; ++i) {
                if (i > 0) {
                    append(", ");
                }
                if (!t->field_names.empty() && !t->field_names[i].text.empty()) {
                    append(t->field_names[i].text);
                    space();
                }
                type(t->type_args[i]);
            }
            push(')');
        }
        if (t->time_zone == TimeZoneSpec::kWith) {
            append(" WITH TIME ZONE");
        } else if (t->time_zone == TimeZoneSpec::kWithout) {
            append(" WITHOUT TIME ZONE");
        }
    }

    void frame_bound(const FrameBound& bound) {
        switch (bound.type) {
            case FrameBoundType::kUnboundedPreceding:
                append("(unbounded preceding)");
                break;
            case FrameBoundType::kPreceding:
                append("(preceding ");
                visit(bound.value);
                push(')');
                break;
            case FrameBoundType::kCurrentRow:
                append("(current row)");
                break;
            case FrameBoundType::kFollowing:
                append("(following ");
                visit(bound.value);
                push(')');
                break;
            case FrameBoundType::kUnboundedFollowing:
                append("(unbounded following)");
                break;
        }
    }

    void sort_item(const SortItem* item) {
        append("(item ");
        visit(item->sort_key);
        if (item->ordering == Ordering::kAsc) {
            append(" asc");
        } else if (item->ordering == Ordering::kDesc) {
            append(" desc");
        }
        if (item->null_ordering == NullOrdering::kFirst) {
            append(" nulls first");
        } else if (item->null_ordering == NullOrdering::kLast) {
            append(" nulls last");
        }
        push(')');
    }

    template <typename T> void pattern_clauses(const T* n) {
        for (const MeasureDefinition* measure : n->measures) {
            space();
            visit(measure);
        }
        if (n->rows_per_match != RowsPerMatch::kUnspecified) {
            append(n->rows_per_match == RowsPerMatch::kOne ? " one-row" : " all-rows");
            if (n->empty_match_behavior != EmptyMatchBehavior::kUnspecified) {
                static constexpr std::string_view behaviors[] = {"", "show", "omit", "unmatched"};
                space();
                append(behaviors[static_cast<uint8_t>(n->empty_match_behavior)]);
            }
        }
        if (n->after_match.skip_to != SkipTo::kNone) {
            static constexpr std::string_view skips[] = {
                "", "next", "past-last", "first", "last", "to"};
            append(" (skip ");
            append(skips[static_cast<uint8_t>(n->after_match.skip_to)]);
            if (!n->after_match.variable.text.empty()) {
                space();
                append(n->after_match.variable.text);
            }
            push(')');
        }
        if (n->has_pattern) {
            append(n->seek ? " (seek-pattern " : " (pattern ");
            append(n->pattern);
            push(')');
        }
        for (const SubsetDefinition* subset : n->subsets) {
            space();
            visit(subset);
        }
        for (const VariableDefinition* variable : n->variables) {
            space();
            visit(variable);
        }
    }

    void visit(const Node* node) {
        if (!structured_) {
            visit_impl(node);
            return;
        }
        events_.push_back({.type = DumpEvent::Type::kBegin, .node = node});
        visit_impl(node);
        events_.push_back({.type = DumpEvent::Type::kEnd});
    }

    void visit_logical_binary(const LogicalBinaryExpression* node) {
        // OR/AND chains are left-deep. Emit their left spine iteratively so a
        // generated predicate with hundreds of terms cannot overflow the stack.
        std::vector<const LogicalBinaryExpression*> chain;
        const Expression* left = node;
        while (left->kind == NodeKind::kLogicalBinary) {
            const auto* current = left->as<LogicalBinaryExpression>();
            if (structured_ && current != node) {
                events_.push_back({.type = DumpEvent::Type::kBegin, .node = current});
            }
            append(current->op == LogicalOp::kAnd ? "(and " : "(or ");
            chain.push_back(current);
            left = current->left;
        }
        visit(left);
        for (auto it = chain.rbegin(); it != chain.rend(); ++it) {
            space();
            visit((*it)->right);
            push(')');
            if (structured_ && *it != node) {
                events_.push_back({.type = DumpEvent::Type::kEnd});
            }
        }
    }

    void visit_impl(const Node* node) {
        switch (node->kind) {
            case NodeKind::kIdentifier:
                append(node->as<Identifier>()->name);
                break;
            case NodeKind::kDereference: {
                const auto* n = node->as<DereferenceExpression>();
                visit(n->base);
                push('.');
                append(n->field);
                break;
            }
            case NodeKind::kNumberLiteral:
                append(node->as<NumberLiteral>()->value);
                break;
            case NodeKind::kStringLiteral: {
                const auto* n = node->as<StringLiteral>();
                append(n->value);
                if (n->escape != '\0') {
                    append(" UESCAPE '");
                    push(n->escape);
                    push('\'');
                }
                break;
            }
            case NodeKind::kBooleanLiteral:
                append(node->as<BooleanLiteral>()->value ? "true" : "false");
                break;
            case NodeKind::kNullLiteral:
                append("null");
                break;
            case NodeKind::kIntervalLiteral: {
                const auto* n = node->as<IntervalLiteral>();
                append("(interval ");
                if (n->negative) {
                    append("-");
                }
                append(n->value);
                space();
                atom(n->from_unit);
                if (!n->to_unit.empty()) {
                    append(" TO ");
                    atom(n->to_unit);
                }
                push(')');
                break;
            }
            case NodeKind::kTypedLiteral: {
                const auto* n = node->as<TypedLiteral>();
                append(n->type_name);
                space();
                append(n->value);
                break;
            }
            case NodeKind::kCurrentDateTime: {
                const auto* n = node->as<CurrentDateTime>();
                append("(current ");
                switch (n->date_time_kind) {
                    case CurrentDateTimeKind::kCurrentDate:
                        append("CURRENT_DATE");
                        break;
                    case CurrentDateTimeKind::kCurrentTime:
                        append("CURRENT_TIME");
                        break;
                    case CurrentDateTimeKind::kCurrentTimestamp:
                        append("CURRENT_TIMESTAMP");
                        break;
                    case CurrentDateTimeKind::kLocalTime:
                        append("LOCALTIME");
                        break;
                    case CurrentDateTimeKind::kLocalTimestamp:
                        append("LOCALTIMESTAMP");
                        break;
                    case CurrentDateTimeKind::kCurrentUser:
                        append("CURRENT_USER");
                        break;
                    case CurrentDateTimeKind::kCurrentRole:
                        append("CURRENT_ROLE");
                        break;
                    case CurrentDateTimeKind::kCurrentCatalog:

                        append("CURRENT_CATALOG");
                        break;
                    case CurrentDateTimeKind::kCurrentSchema:
                        append("CURRENT_SCHEMA");
                        break;
                    case CurrentDateTimeKind::kCurrentPath:
                        append("CURRENT_PATH");
                        break;
                }
                if (n->has_precision) {
                    space();
                    append(std::to_string(n->precision));
                }
                push(')');
                break;
            }
            case NodeKind::kExtract: {
                const auto* n = node->as<ExtractExpression>();
                static constexpr std::string_view names[] = {"YEAR",
                                                             "QUARTER",
                                                             "MONTH",
                                                             "WEEK",
                                                             "DAY",
                                                             "DAY_OF_MONTH",
                                                             "DAY_OF_WEEK",
                                                             "DOW",
                                                             "DAY_OF_YEAR",
                                                             "DOY",
                                                             "YEAR_OF_WEEK",
                                                             "YOW",
                                                             "HOUR",
                                                             "MINUTE",
                                                             "SECOND",
                                                             "TIMEZONE_MINUTE",
                                                             "TIMEZONE_HOUR"};
                append("(extract ");
                append(names[static_cast<uint8_t>(n->field)]);
                space();
                visit(n->value);
                push(')');
                break;
            }
            case NodeKind::kNormalize: {
                const auto* n = node->as<NormalizeExpression>();
                append("(normalize ");
                visit(n->value);
                space();
                switch (n->form) {
                    case NormalForm::kNfc:
                        append("NFC");
                        break;
                    case NormalForm::kNfd:
                        append("NFD");
                        break;
                    case NormalForm::kNfkc:
                        append("NFKC");
                        break;
                    case NormalForm::kNfkd:
                        append("NFKD");
                        break;
                }
                append(n->explicit_form ? " explicit)" : ")");
                break;
            }
            case NodeKind::kJsonValueExpression: {
                const auto* n = node->as<JsonValueExpression>();
                append("(jvalue ");
                visit(n->value);
                if (n->explicit_format) {
                    static constexpr std::string_view formats[] = {
                        "JSON", "UTF8", "UTF16", "UTF32"};
                    append(" format-");
                    append(formats[static_cast<uint8_t>(n->format)]);
                }
                push(')');
                break;
            }
            case NodeKind::kJsonPathParameter: {
                const auto* n = node->as<JsonPathParameter>();
                append("(jparam ");
                append(n->name.text);
                space();
                visit(n->value);
                push(')');
                break;
            }
            case NodeKind::kJsonPathInvocation: {
                const auto* n = node->as<JsonPathInvocation>();
                append("(jpath ");
                visit(n->input);
                space();
                append(n->path);
                if (n->has_path_name) {
                    append(" AS ");
                    append(n->path_name.text);
                }
                for (JsonPathParameter* parameter : n->parameters) {
                    space();
                    visit(parameter);
                }
                push(')');
                break;
            }
            case NodeKind::kJsonMember: {
                const auto* n = node->as<JsonMember>();
                append("(jmember");
                if (n->key != nullptr) {
                    space();
                    visit(n->key);
                }
                space();
                visit(n->value);
                push(')');
                break;
            }
            case NodeKind::kJson: {
                const auto* n = node->as<JsonExpression>();
                append("(json ");
                switch (n->function_kind) {
                    case JsonFunctionKind::kConstructor:
                        append("CONSTRUCTOR ");
                        break;
                    case JsonFunctionKind::kExists:
                        append("EXISTS ");
                        break;
                    case JsonFunctionKind::kValue:
                        append("VALUE ");
                        break;
                    case JsonFunctionKind::kQuery:
                        append("QUERY ");
                        break;
                    case JsonFunctionKind::kObject:
                        append("OBJECT ");
                        break;
                    case JsonFunctionKind::kArray:
                        append("ARRAY ");
                        break;
                }
                if (n->invocation != nullptr) {
                    visit(n->invocation);
                }
                if (n->input != nullptr) {
                    visit(n->input);
                }
                if (!n->members.empty()) {
                    append(" (members");
                    for (JsonMember* member : n->members) {
                        space();
                        visit(member);
                    }
                    push(')');
                }
                if (n->returning != nullptr) {
                    append(" (returning ");
                    type(n->returning);
                    push(')');
                }
                if (n->has_output_format) {
                    static constexpr std::string_view formats[] = {
                        "JSON", "UTF8", "UTF16", "UTF32"};
                    append(" output-");
                    append(formats[static_cast<uint8_t>(n->output_format)]);
                }
                if (n->function_kind == JsonFunctionKind::kExists) {
                    static constexpr std::string_view behaviors[] = {
                        "FALSE", "TRUE", "UNKNOWN", "ERROR"};
                    space();
                    append(behaviors[static_cast<uint8_t>(n->exists_error)]);
                }
                if (n->function_kind == JsonFunctionKind::kValue) {
                    static constexpr std::string_view behaviors[] = {"NULL", "ERROR", "DEFAULT"};
                    append(" empty-");
                    append(behaviors[static_cast<uint8_t>(n->empty_value_behavior)]);
                    if (n->empty_default != nullptr) {
                        space();
                        visit(n->empty_default);
                    }
                    append(" error-");
                    append(behaviors[static_cast<uint8_t>(n->error_value_behavior)]);
                    if (n->error_default != nullptr) {
                        space();
                        visit(n->error_default);
                    }
                }
                if (n->function_kind == JsonFunctionKind::kQuery) {
                    static constexpr std::string_view behaviors[] = {
                        "NULL", "ERROR", "EMPTY_ARRAY", "EMPTY_OBJECT"};
                    static constexpr std::string_view wrappers[] = {
                        "WITHOUT", "CONDITIONAL", "UNCONDITIONAL"};
                    append(" wrapper-");
                    append(wrappers[static_cast<uint8_t>(n->wrapper)]);
                    if (n->has_quotes)
                        append(n->quotes == JsonQuotesBehavior::kKeep ? " keep-quotes"
                                                                      : " omit-quotes");
                    append(" empty-");
                    append(behaviors[static_cast<uint8_t>(n->empty_query_behavior)]);
                    append(" error-");
                    append(behaviors[static_cast<uint8_t>(n->error_query_behavior)]);
                }
                if (n->function_kind == JsonFunctionKind::kObject ||
                    n->function_kind == JsonFunctionKind::kArray) {
                    append(n->null_on_null ? " null-on-null" : " absent-on-null");
                    if (n->function_kind == JsonFunctionKind::kObject) {
                        append(n->unique_keys ? " unique" : " nonunique");
                    }
                }
                push(')');
                break;
            }
            case NodeKind::kArithmeticBinary: {
                const auto* n = node->as<ArithmeticBinaryExpression>();
                push('(');
                append(arithmetic_op_symbol(n->op));
                space();
                visit(n->left);
                space();
                visit(n->right);
                push(')');
                break;
            }
            case NodeKind::kArithmeticUnary: {
                const auto* n = node->as<ArithmeticUnaryExpression>();
                append(n->negative ? "(neg " : "(pos ");
                visit(n->value);
                push(')');
                break;
            }
            case NodeKind::kComparison: {
                const auto* n = node->as<ComparisonExpression>();
                push('(');
                if (n->op == ComparisonOp::kIsDistinctFrom && n->negated) {
                    append("isnotdistinct");
                } else {
                    append(comparison_op_symbol(n->op));
                }
                space();
                visit_opt(n->left);
                space();
                visit(n->right);
                push(')');
                break;
            }
            case NodeKind::kIsNull: {
                const auto* n = node->as<IsNullPredicate>();
                append(n->negated ? "(notnull " : "(isnull ");
                visit_opt(n->value);
                push(')');
                break;
            }
            case NodeKind::kBetween: {
                const auto* n = node->as<BetweenPredicate>();
                append(n->negated ? "(notbetween " : "(between ");
                if (n->symmetry == BetweenSymmetry::kSymmetric) {
                    append("sym ");
                }
                visit_opt(n->value);
                space();
                visit(n->min);
                space();
                visit(n->max);
                push(')');
                break;
            }
            case NodeKind::kInList: {
                const auto* n = node->as<InListExpression>();
                append("(list");
                each<Expression*>(n->items, &Dumper::visit_expr);
                push(')');
                break;
            }
            case NodeKind::kInPredicate: {
                const auto* n = node->as<InPredicate>();
                append(n->negated ? "(notin " : "(in ");
                visit_opt(n->value);
                space();
                visit(n->value_list);
                push(')');
                break;
            }
            case NodeKind::kLike: {
                const auto* n = node->as<LikePredicate>();
                push('(');
                if (n->negated) {
                    append("not");
                }
                switch (n->op) {
                    case LikeOp::kLike:
                        append("like ");
                        break;
                    case LikeOp::kILike:
                        append("ilike ");
                        break;
                    case LikeOp::kRLike:
                        append("rlike ");
                        break;
                    case LikeOp::kRegexp:
                        append("regexp ");
                        break;
                }
                visit_opt(n->value);
                space();
                visit(n->pattern);
                if (n->escape != nullptr) {
                    append(" (esc ");
                    visit(n->escape);
                    push(')');
                }
                push(')');
                break;
            }
            case NodeKind::kLogicalBinary:
                visit_logical_binary(node->as<LogicalBinaryExpression>());
                break;
            case NodeKind::kNot: {
                append("(not ");
                visit(node->as<NotExpression>()->value);
                push(')');
                break;
            }
            case NodeKind::kExists: {
                append("(exists ");
                visit(node->as<ExistsPredicate>()->query);
                push(')');
                break;
            }
            case NodeKind::kUnique: {
                append("(unique ");
                visit(node->as<UniquePredicate>()->query);
                push(')');
                break;
            }
            case NodeKind::kWhenClause: {
                const auto* n = node->as<WhenClause>();
                append("(when ");
                visit(n->when);
                space();
                visit(n->result);
                push(')');
                break;
            }
            case NodeKind::kSimpleCase: {
                const auto* n = node->as<SimpleCaseExpression>();
                append("(case ");
                visit(n->operand);
                each<WhenClause*>(n->when_clauses, &Dumper::visit_when);
                if (n->else_result != nullptr) {
                    append(" (else ");
                    visit(n->else_result);
                    push(')');
                }
                push(')');
                break;
            }
            case NodeKind::kSearchedCase: {
                const auto* n = node->as<SearchedCaseExpression>();
                append("(case");
                each<WhenClause*>(n->when_clauses, &Dumper::visit_when);
                if (n->else_result != nullptr) {
                    append(" (else ");
                    visit(n->else_result);
                    push(')');
                }
                push(')');
                break;
            }
            case NodeKind::kCast: {
                const auto* n = node->as<Cast>();
                append(n->try_cast ? "(trycast " : "(cast ");
                visit(n->expression);
                space();
                type(n->type);
                push(')');
                break;
            }
            case NodeKind::kFunctionCall: {
                const auto* n = node->as<FunctionCall>();
                append("(call ");
                name_parts(n->name);
                if (n->processing_mode != ProcessingMode::kNone) {
                    append(n->processing_mode == ProcessingMode::kRunning ? " running" : " final");
                }
                if (n->wildcard) {
                    append(" *");
                }
                if (n->distinct) {
                    append(" distinct");
                }
                each<CallArgument*>(n->args, &Dumper::visit_argument);
                if (!n->order_by.empty()) {
                    append(" (ord");
                    each<SortItem*>(n->order_by, &Dumper::visit_sort_item);
                    push(')');
                }
                if (n->filter != nullptr) {
                    append(" (filter ");
                    visit(n->filter);
                    push(')');
                }
                if (n->null_treatment != NullTreatment::kNone) {
                    append(n->null_treatment == NullTreatment::kIgnore ? " ignore-nulls"
                                                                       : " respect-nulls");
                }
                if (n->window != nullptr) {
                    space();
                    visit(n->window);
                }
                if (n->has_window_ref) {
                    append(" (over ");
                    append(n->window_ref.text);
                    push(')');
                }
                push(')');
                break;
            }
            case NodeKind::kCallArgument: {
                const auto* n = node->as<CallArgument>();
                if (n->has_name) {
                    append("(arg ");
                    append(n->name.text);
                    space();
                }
                visit(n->value);
                if (n->has_name) {
                    push(')');
                }
                break;
            }
            case NodeKind::kMethodCall: {
                const auto* n = node->as<MethodCall>();
                append("(method ");
                visit(n->receiver);
                space();
                append(n->method.text);
                each<CallArgument*>(n->args, &Dumper::visit_argument);
                push(')');
                break;
            }
            case NodeKind::kStaticMethodCall: {
                const auto* n = node->as<StaticMethodCall>();
                append("(static-method ");
                name_parts(n->type_name);
                space();
                append(n->method.text);
                each<CallArgument*>(n->args, &Dumper::visit_argument);
                push(')');
                break;
            }
            case NodeKind::kWindow: {
                const auto* n = node->as<Window>();
                append("(over");
                if (n->has_existing_window) {
                    space();
                    append(n->existing_window.text);
                }
                if (!n->partition_by.empty()) {
                    append(" (part");
                    each<Expression*>(n->partition_by, &Dumper::visit_expr);
                    push(')');
                }
                if (!n->order_by.empty()) {
                    append(" (order");
                    each<SortItem*>(n->order_by, &Dumper::visit_sort_item);
                    push(')');
                }
                if (n->frame != nullptr) {
                    space();
                    visit(n->frame);
                }
                pattern_clauses(n);
                push(')');
                break;
            }
            case NodeKind::kWindowFrame: {
                const auto* n = node->as<WindowFrame>();
                append("(frame ");
                append(frame_type_name(n->frame_type));
                append(" (start ");
                frame_bound(n->start);
                push(')');
                if (n->has_end) {
                    append(" (end ");
                    frame_bound(n->end);
                    push(')');
                }
                push(')');
                break;
            }
            case NodeKind::kMeasure: {
                const auto* n = node->as<MeasureExpression>();
                append("(measure-ref ");
                append(n->name.text);
                if (n->window != nullptr) {
                    space();
                    visit(n->window);
                } else {
                    append(" over ");
                    append(n->window_ref.text);
                }
                push(')');
                break;
            }
            case NodeKind::kSubscript: {
                const auto* n = node->as<SubscriptExpression>();
                append("(subscript ");
                visit(n->base);
                space();
                visit(n->index);
                push(')');
                break;
            }
            case NodeKind::kLambda: {
                const auto* n = node->as<LambdaExpression>();
                append("(lambda (");
                for (uint32_t i = 0; i < n->parameters.size; ++i) {
                    if (i > 0) {
                        space();
                    }
                    append(n->parameters[i].text);
                }
                append(") ");
                visit(n->body);
                push(')');
                break;
            }
            case NodeKind::kRow: {
                const auto* n = node->as<Row>();
                append("(row");
                each<Expression*>(n->items, &Dumper::visit_expr);
                push(')');
                break;
            }
            case NodeKind::kArrayConstructor: {
                const auto* n = node->as<ArrayConstructor>();
                append("(array");
                each<Expression*>(n->items, &Dumper::visit_expr);
                push(')');
                break;
            }
            case NodeKind::kSubqueryExpression: {
                append("(subquery ");
                visit(node->as<SubqueryExpression>()->query);
                push(')');
                break;
            }
            case NodeKind::kTypeName:
                type_impl(node->as<TypeName>());
                break;
            case NodeKind::kParameter:
                push('?');
                break;
            case NodeKind::kBooleanTest: {
                const auto* n = node->as<BooleanTestPredicate>();
                push('(');
                if (n->negated) {
                    append("not");
                }
                switch (n->test) {
                    case BooleanTestType::kTrue:
                        append("istrue ");
                        break;
                    case BooleanTestType::kFalse:
                        append("isfalse ");
                        break;
                    case BooleanTestType::kUnknown:
                        append("isunknown ");
                        break;
                }
                visit_opt(n->value);
                push(')');
                break;
            }
            case NodeKind::kTrim: {
                const auto* n = node->as<TrimExpression>();
                append("(trim ");
                switch (n->spec) {
                    case TrimSpec::kBoth:
                        append("both ");
                        break;
                    case TrimSpec::kLeading:
                        append("leading ");
                        break;
                    case TrimSpec::kTrailing:
                        append("trailing ");
                        break;
                }
                if (n->chars != nullptr) {
                    visit(n->chars);
                    space();
                }
                visit(n->source);
                push(')');
                break;
            }
            case NodeKind::kSubstring: {
                const auto* n = node->as<SubstringExpression>();
                append("(substr ");
                visit(n->value);
                space();
                visit(n->start);
                if (n->length != nullptr) {
                    space();
                    visit(n->length);
                }
                push(')');
                break;
            }
            case NodeKind::kPosition: {
                const auto* n = node->as<PositionExpression>();
                append("(position ");
                visit(n->needle);
                space();
                visit(n->haystack);
                push(')');
                break;
            }
            case NodeKind::kOverlay: {
                const auto* n = node->as<OverlayExpression>();
                append("(overlay ");
                visit(n->value);
                space();
                visit(n->replacement);
                space();
                visit(n->start);
                if (n->length != nullptr) {
                    space();
                    visit(n->length);
                }
                push(')');
                break;
            }
            case NodeKind::kAtTimeZone: {
                const auto* n = node->as<AtTimeZone>();
                if (n->local) {
                    append("(atlocal ");
                    visit(n->value);
                    push(')');
                } else {
                    append("(attz ");
                    visit(n->value);
                    space();
                    visit(n->zone);
                    push(')');
                }
                break;
            }
            case NodeKind::kMatchPredicate: {
                const auto* n = node->as<MatchPredicate>();
                append("(match ");
                if (n->unique) {
                    append("unique ");
                }
                switch (n->match_type) {
                    case MatchType::kSimple:
                        append("simple ");
                        break;
                    case MatchType::kPartial:
                        append("partial ");
                        break;
                    case MatchType::kFull:
                        append("full ");
                        break;
                    case MatchType::kUnspecified:
                        break;
                }
                visit_opt(n->value);
                space();
                visit(n->subquery);
                push(')');
                break;
            }
            case NodeKind::kGroupingAuto:
                append("(auto)");
                break;
            case NodeKind::kListagg: {
                const auto* n = node->as<ListaggExpression>();
                append("(listagg");
                if (n->distinct) {
                    append(" distinct");
                }
                space();
                visit(n->value);
                if (n->separator != nullptr) {
                    space();
                    visit(n->separator);
                }
                if (n->overflow == OverflowBehavior::kError) {
                    append(" (overflow error)");
                } else if (n->overflow == OverflowBehavior::kTruncate) {
                    append(" (overflow truncate");
                    if (!n->overflow_filler.empty()) {
                        space();
                        append(n->overflow_filler);
                    }
                    if (n->overflow_count == OverflowCount::kWith) {
                        append(" with");
                    } else if (n->overflow_count == OverflowCount::kWithout) {
                        append(" without");
                    }
                    push(')');
                }
                append(" (ord");
                each<SortItem*>(n->order_by, &Dumper::visit_sort_item);
                push(')');
                if (n->filter != nullptr) {
                    append(" (filter ");
                    visit(n->filter);
                    push(')');
                }
                if (n->window != nullptr) {
                    space();
                    visit(n->window);
                } else if (n->has_window_ref) {
                    append(" over ");
                    append(n->window_ref.text);
                }
                push(')');
                break;
            }
            case NodeKind::kGroupingOperation: {
                const auto* n = node->as<GroupingOperation>();
                append("(grouping");
                each<Expression*>(n->args, &Dumper::visit_expr);
                push(')');
                break;
            }
            case NodeKind::kQuantifiedComparison: {
                const auto* n = node->as<QuantifiedComparisonExpression>();
                append("(qcmp ");
                append(comparison_op_symbol(n->op));
                space();
                switch (n->quantifier) {
                    case Quantifier::kAny:
                        append("any ");
                        break;
                    case Quantifier::kSome:
                        append("some ");
                        break;
                    case Quantifier::kAll:
                        append("all ");
                        break;
                }
                visit_opt(n->value);
                space();
                visit(n->subquery);
                push(')');
                break;
            }
            case NodeKind::kSingleColumn: {
                const auto* n = node->as<SingleColumn>();
                append("(col ");
                visit(n->expression);
                if (n->has_alias) {
                    space();
                    append(n->alias.text);
                }
                if (!n->column_aliases.empty()) {
                    append(" (as (");
                    for (uint32_t i = 0; i < n->column_aliases.size; ++i) {
                        if (i > 0) {
                            space();
                        }
                        append(n->column_aliases[i].text);
                    }
                    append("))");
                }
                push(')');
                break;
            }
            case NodeKind::kAllColumns: {
                const auto* n = node->as<AllColumns>();
                if (n->target != nullptr) {
                    visit(n->target);
                    append(".*");
                } else if (n->prefix.empty()) {
                    push('*');
                } else {
                    name_parts(n->prefix);
                    append(".*");
                }
                if (!n->aliases.empty()) {
                    append(" (as (");
                    for (uint32_t i = 0; i < n->aliases.size; ++i) {
                        if (i > 0) {
                            space();
                        }
                        append(n->aliases[i].text);
                    }
                    append("))");
                }
                break;
            }
            case NodeKind::kTable: {
                const auto* n = node->as<Table>();
                append("(table ");
                name_parts(n->name);
                if (n->query_period != nullptr) {
                    space();
                    visit(n->query_period);
                }
                push(')');
                break;
            }
            case NodeKind::kQueryPeriod: {
                const auto* n = node->as<QueryPeriod>();
                append(n->range_type == QueryRangeType::kTimestamp ? "(asof TIMESTAMP "
                                                                   : "(asof VERSION ");
                visit(n->end);
                push(')');
                break;
            }
            case NodeKind::kAliasedRelation: {
                const auto* n = node->as<AliasedRelation>();
                append("(alias ");
                visit(n->relation);
                space();
                append(n->alias.text);
                if (!n->column_aliases.empty()) {
                    append(" (");
                    for (uint32_t i = 0; i < n->column_aliases.size; ++i) {
                        if (i > 0) {
                            space();
                        }
                        append(n->column_aliases[i].text);
                    }
                    push(')');
                }
                push(')');
                break;
            }
            case NodeKind::kJoin: {
                const auto* n = node->as<Join>();
                append("(join ");
                if (n->natural) {
                    append("NATURAL ");
                }
                append(join_type_name(n->join_type));
                space();
                visit(n->left);
                space();
                visit(n->right);
                if (n->on != nullptr) {
                    append(" (on ");
                    visit(n->on);
                    push(')');
                }
                if (!n->using_columns.empty()) {
                    append(" (using (");
                    for (uint32_t i = 0; i < n->using_columns.size; ++i) {
                        if (i > 0) {
                            space();
                        }
                        append(n->using_columns[i].text);
                    }
                    append("))");
                }
                push(')');
                break;
            }
            case NodeKind::kLateral: {
                append("(lateral ");
                visit(node->as<Lateral>()->query);
                push(')');
                break;
            }
            case NodeKind::kLateralView: {
                const auto* n = node->as<LateralView>();
                append(n->outer ? "(lateral-view outer " : "(lateral-view ");
                visit(n->relation);
                space();
                visit(n->function);
                if (n->has_table_alias) {
                    space();
                    append(n->table_alias.text);
                }
                append(" (as (");
                for (uint32_t i = 0; i < n->column_aliases.size; ++i) {
                    if (i > 0) {
                        space();
                    }
                    append(n->column_aliases[i].text);
                }
                append(")))");
                break;
            }
            case NodeKind::kNearest: {
                const auto* n = node->as<Nearest>();
                append("(nearest ");
                visit(n->relation);
                if (n->where != nullptr) {
                    append(" (where ");
                    visit(n->where);
                    push(')');
                }
                append(" (match ");
                visit(n->match);
                append("))");
                break;
            }
            case NodeKind::kTableSubquery: {
                append("(tsub ");
                visit(node->as<TableSubquery>()->query);
                push(')');
                break;
            }
            case NodeKind::kTableSample: {
                const auto* n = node->as<TableSample>();
                append(n->sample_type == SampleType::kBernoulli ? "(sample BERNOULLI "
                                                                : "(sample SYSTEM ");
                visit(n->relation);
                space();
                visit(n->percentage);
                push(')');
                break;
            }
            case NodeKind::kUnnest: {
                const auto* n = node->as<Unnest>();
                append(n->with_ordinality ? "(unnest-ord" : "(unnest");
                each<Expression*>(n->expressions, &Dumper::visit_expr);
                push(')');
                break;
            }
            case NodeKind::kMatchRecognize: {
                const auto* n = node->as<MatchRecognize>();
                append("(matchrec ");
                visit(n->input);
                if (!n->partition_by.empty()) {
                    append(" (part");
                    each<Expression*>(n->partition_by, &Dumper::visit_expr);
                    push(')');
                }
                if (!n->order_by.empty()) {
                    append(" (order");
                    each<SortItem*>(n->order_by, &Dumper::visit_sort_item);
                    push(')');
                }
                pattern_clauses(n);
                push(')');
                break;
            }
            case NodeKind::kMeasureDefinition: {
                const auto* n = node->as<MeasureDefinition>();
                append("(measure ");
                visit(n->expression);
                space();
                append(n->name.text);
                push(')');
                break;
            }
            case NodeKind::kSubsetDefinition: {
                const auto* n = node->as<SubsetDefinition>();
                append("(subset ");
                append(n->name.text);
                for (const NamePart& variable : n->variables) {
                    space();
                    append(variable.text);
                }
                push(')');
                break;
            }
            case NodeKind::kVariableDefinition: {
                const auto* n = node->as<VariableDefinition>();
                append("(define ");
                append(n->name.text);
                space();
                visit(n->expression);
                push(')');
                break;
            }
            case NodeKind::kTableFunction: {
                const auto* n = node->as<TableFunction>();
                append(n->with_ordinality ? "(ptf-ord " : "(ptf ");
                name_parts(n->name);
                for (const TableFunctionArgument* argument : n->arguments) {
                    space();
                    visit(argument);
                }
                for (const AstList<QualifiedName>& group : n->copartitions) {
                    append(" (copartition");
                    for (const QualifiedName& name : group) {
                        space();
                        name_parts(name.parts);
                    }
                    push(')');
                }
                push(')');
                break;
            }
            case NodeKind::kTableFunctionArgument: {
                const auto* n = node->as<TableFunctionArgument>();
                append("(ptfarg");
                if (n->has_name) {
                    space();
                    append(n->name.text);
                }
                if (n->argument_kind == TableFunctionArgumentKind::kScalar) {
                    space();
                    visit(n->expression);
                } else if (n->argument_kind == TableFunctionArgumentKind::kDescriptor) {
                    append(" (descriptor");
                    for (uint32_t i = 0; i < n->descriptor_names.size; ++i) {
                        append(" (");
                        append(n->descriptor_names[i].text);
                        if (n->descriptor_types[i] != nullptr) {
                            space();
                            type(n->descriptor_types[i]);
                        }
                        push(')');
                    }
                    push(')');
                } else {
                    append(" (input ");
                    visit(n->table);
                    push(')');
                    if (n->has_alias) {
                        append(" as ");
                        append(n->alias.text);
                        for (const NamePart& alias : n->column_aliases) {
                            space();
                            append(alias.text);
                        }
                    }
                    if (n->has_partition_by) {
                        append(" (part");
                        each<Expression*>(n->partition_by, &Dumper::visit_expr);
                        push(')');
                    }
                    if (!n->order_by.empty()) {
                        append(" (order");
                        each<SortItem*>(n->order_by, &Dumper::visit_sort_item);
                        push(')');
                    }
                    if (n->has_empty_option) {
                        append(n->prune_when_empty ? " prune" : " keep");
                    }
                }
                push(')');
                break;
            }
            case NodeKind::kJsonTable: {
                const auto* n = node->as<JsonTable>();
                append("(jtable ");
                visit(n->invocation);
                for (const JsonTableColumn* column : n->columns) {
                    space();
                    visit(column);
                }
                if (n->has_plan) {
                    append(n->plan_default ? " (plan-default " : " (plan ");
                    append(n->plan);
                    push(')');
                }
                if (n->error_on_error)
                    append(" error");
                if (n->empty_on_error)
                    append(" empty");
                push(')');
                break;
            }
            case NodeKind::kJsonTableColumn: {
                const auto* n = node->as<JsonTableColumn>();
                switch (n->column_kind) {
                    case JsonTableColumnKind::kRegular:
                        append("(jcolumn ");
                        break;
                    case JsonTableColumnKind::kExists:
                        append("(jexists ");
                        break;
                    case JsonTableColumnKind::kOrdinality:
                        append("(jordinality ");
                        break;
                    case JsonTableColumnKind::kNested:
                        append("(jnested");
                        break;
                }
                if (n->column_kind != JsonTableColumnKind::kNested)
                    append(n->name.text);
                if (n->type != nullptr) {
                    space();
                    type(n->type);
                }
                if (n->explicit_format) {
                    append(" format-");
                    append(std::to_string(static_cast<uint8_t>(n->format)));
                }
                if (n->has_path) {
                    space();
                    append(n->path);
                }
                if (n->has_path_name) {
                    append(" AS ");
                    append(n->path_name.text);
                }
                if (n->has_wrapper) {
                    static constexpr std::string_view wrappers[] = {
                        "WITHOUT", "CONDITIONAL", "UNCONDITIONAL"};
                    append(" wrapper-");
                    append(wrappers[static_cast<uint8_t>(n->wrapper)]);
                }
                if (n->has_quotes) {
                    append(n->quotes == JsonQuotesBehavior::kKeep ? " keep-quotes"
                                                                  : " omit-quotes");
                }
                if (n->has_exists_error) {
                    append(" exists-error-");
                    append(std::to_string(static_cast<uint8_t>(n->exists_error)));
                }
                if (n->quotes_on_scalar_text)
                    append(" scalar-text");
                for (const JsonTableColumn* child : n->columns) {
                    space();
                    visit(child);
                }
                if (n->empty_default != nullptr) {
                    append(" (empty-default ");
                    visit(n->empty_default);
                    push(')');
                }
                if (n->error_default != nullptr) {
                    append(" (error-default ");
                    visit(n->error_default);
                    push(')');
                }
                append(" empty-");
                append(std::to_string(static_cast<uint8_t>(n->empty_behavior)));
                append("-");
                append(std::to_string(static_cast<uint8_t>(n->empty_query_behavior)));
                append(" error-");
                append(std::to_string(static_cast<uint8_t>(n->error_behavior)));
                append("-");
                append(std::to_string(static_cast<uint8_t>(n->error_query_behavior)));
                push(')');
                break;
            }
            case NodeKind::kValues: {
                const auto* n = node->as<Values>();
                append("(values");
                each<Expression*>(n->rows, &Dumper::visit_expr);
                push(')');
                break;
            }
            case NodeKind::kSortItem:
                sort_item(node->as<SortItem>());
                break;
            case NodeKind::kWindowDefinition: {
                const auto* n = node->as<WindowDefinition>();
                append("(wdef ");
                append(n->name.text);
                space();
                visit(n->window);
                push(')');
                break;
            }
            case NodeKind::kWithQuery: {
                const auto* n = node->as<WithQuery>();
                append("(wq ");
                append(n->name.text);
                if (!n->column_aliases.empty()) {
                    append(" (");
                    for (uint32_t i = 0; i < n->column_aliases.size; ++i) {
                        if (i > 0) {
                            space();
                        }
                        append(n->column_aliases[i].text);
                    }
                    push(')');
                }
                space();
                visit(n->query);
                push(')');
                break;
            }
            case NodeKind::kSessionProperty: {
                const auto* n = node->as<SessionProperty>();
                append("(session ");
                name_parts(n->name);
                space();
                visit(n->value);
                push(')');
                break;
            }
            case NodeKind::kInlineFunction: {
                const auto* n = node->as<InlineFunction>();
                append("(function ");
                name_parts(n->name);
                append(" (params");
                for (const InlineFunctionParameter& parameter : n->parameters) {
                    append(" (");
                    if (parameter.has_name) {
                        append(parameter.name.text);
                        space();
                    }
                    type(parameter.type);
                    push(')');
                }
                append(") (returns ");
                type(n->return_type);
                push(')');
                if (n->has_language) {
                    append(" language-");
                    append(n->language.text);
                }
                if (n->deterministic >= 0) {
                    append(n->deterministic == 0 ? " non-deterministic" : " deterministic");
                }
                if (n->null_input != NullInputBehavior::kUnspecified) {
                    append(n->null_input == NullInputBehavior::kReturnsNull ? " returns-null"
                                                                            : " called");
                }
                if (n->security != FunctionSecurity::kUnspecified) {
                    append(n->security == FunctionSecurity::kDefiner ? " definer" : " invoker");
                }
                if (n->has_comment) {
                    space();
                    append(n->comment);
                }
                for (const InlineFunctionProperty& property : n->properties) {
                    append(" (property ");
                    name_parts(property.name);
                    space();
                    visit(property.value);
                    push(')');
                }
                append(" (return ");
                visit(n->return_expression);
                append("))");
                break;
            }
            case NodeKind::kWith: {
                const auto* n = node->as<With>();
                append(n->recursive ? "(with recursive" : "(with");
                each<WithQuery*>(n->queries, &Dumper::visit_with_query);
                push(')');
                break;
            }
            case NodeKind::kQuerySpecification: {
                const auto* n = node->as<QuerySpecification>();
                append("(spec (select");
                if (n->distinct) {
                    append(" distinct");
                }
                each<SelectItem*>(n->select_items, &Dumper::visit_select_item);
                push(')');
                if (!n->from.empty()) {
                    append(" (from");
                    each<Relation*>(n->from, &Dumper::visit_relation);
                    push(')');
                }
                if (n->where != nullptr) {
                    append(" (where ");
                    visit(n->where);
                    push(')');
                }
                if (!n->group_by.empty()) {
                    append(" (group");
                    if (n->group_by_distinct) {
                        append(" distinct");
                    }
                    each<Expression*>(n->group_by, &Dumper::visit_expr);
                    push(')');
                }
                if (n->having != nullptr) {
                    append(" (having ");
                    visit(n->having);
                    push(')');
                }
                if (!n->window_definitions.empty()) {
                    append(" (win");
                    each<WindowDefinition*>(n->window_definitions, &Dumper::visit_window_def);
                    push(')');
                }
                push(')');
                break;
            }
            case NodeKind::kSetOperation: {
                const auto* n = node->as<SetOperation>();
                push('(');
                append(set_op_name(n->op));
                if (n->all) {
                    append(" all");
                }
                if (n->corresponding) {
                    append(" corresponding");
                    if (!n->corresponding_by.empty()) {
                        append(" (");
                        for (uint32_t i = 0; i < n->corresponding_by.size; ++i) {
                            if (i > 0) {
                                space();
                            }
                            append(n->corresponding_by[i].text);
                        }
                        push(')');
                    }
                }
                space();
                visit(n->left);
                space();
                visit(n->right);
                push(')');
                break;
            }
            case NodeKind::kQuery: {
                const auto* n = node->as<Query>();
                append("(query");
                for (QueryExtension* extension : n->extensions) {
                    space();
                    visit(extension);
                }
                if (n->with != nullptr) {
                    space();
                    visit(n->with);
                }
                space();
                visit(n->body);
                if (!n->order_by.empty()) {
                    append(" (order");
                    each<SortItem*>(n->order_by, &Dumper::visit_sort_item);
                    push(')');
                }
                if (n->offset != nullptr) {
                    append(" (offset ");
                    visit(n->offset);
                    push(')');
                }
                if (n->limit != nullptr) {
                    append(" (limit ");
                    visit(n->limit);
                    push(')');
                }
                if (n->fetch_first != nullptr || n->fetch_with_ties) {
                    append(" (fetch");
                    if (n->fetch_first != nullptr) {
                        space();
                        visit(n->fetch_first);
                    }
                    if (n->fetch_with_ties) {
                        append(" ties");
                    }
                    push(')');
                }
                push(')');
                break;
            }
            case NodeKind::kScript: {
                const auto* n = node->as<Script>();
                append("(script");
                for (Node* statement : n->statements) {
                    space();
                    visit(statement);
                }
                push(')');
                break;
            }
            case NodeKind::kCreateTableAs: {
                const auto* n = node->as<CreateTableAs>();
                append("(create-table-as ");
                name_parts(n->name);
                if (n->if_not_exists) {
                    append(" if-not-exists");
                }
                space();
                visit(n->query);
                push(')');
                break;
            }
            case NodeKind::kShow: {
                const auto* n = node->as<ShowStatement>();
                append(n->show_kind == ShowKind::kPartitions ? "(show partitions "
                                                             : "(show create-table ");
                name_parts(n->name);
                push(')');
                break;
            }
            case NodeKind::kExplain: {
                const auto* n = node->as<Explain>();
                append("(explain");
                if (n->analyze) {
                    append(" analyze");
                }
                if (n->verbose) {
                    append(" verbose");
                }
                for (const ExplainOption& opt : n->options) {
                    append(" (opt ");
                    append(opt.name.text);
                    space();
                    append(opt.value.text);
                    push(')');
                }
                space();
                visit(n->statement);
                push(')');
                break;
            }
        }
    }

    // Typed wrappers for use with each<>.
    void visit_expr(Expression* n) { visit(n); }
    void visit_argument(CallArgument* n) { visit(n); }
    void visit_when(WhenClause* n) { visit(n); }
    void visit_sort_item(SortItem* n) { visit(n); }
    void visit_select_item(SelectItem* n) { visit(n); }
    void visit_relation(Relation* n) { visit(n); }
    void visit_with_query(WithQuery* n) { visit(n); }
    void visit_window_def(WindowDefinition* n) { visit(n); }

    std::string out_;
    std::vector<DumpEvent> events_;
    bool structured_;
};

struct TreeRecord;

struct TreePart {
    std::string text;
    std::unique_ptr<TreeRecord> child;
    bool atom = false;
};

struct TreeRecord {
    const Node* node = nullptr;
    std::vector<TreePart> parts;
};

struct TreeToken {
    enum class Type {
        kOpen,
        kClose,
        kAtom,
        kChild,
    };

    Type type;
    std::string text;
    const TreeRecord* child = nullptr;
};

struct DisplayNode {
    std::string label;
    std::vector<DisplayNode> children;
    bool atom = false;
};

class TreeRenderer {
public:
    std::string run(const std::vector<DumpEvent>& events, bool show_locations) {
        show_locations_ = show_locations;
        size_t index = 0;
        const std::unique_ptr<TreeRecord> root = parse_record(events, index);
        render(render_record(*root), "", true, true);
        return std::move(out_);
    }

private:
    static bool is_space(char c) { return c == ' ' || c == '\t' || c == '\n' || c == '\r'; }

    std::unique_ptr<TreeRecord> parse_record(const std::vector<DumpEvent>& events, size_t& index) {
        auto result = std::make_unique<TreeRecord>();
        result->node = events[index].node;
        ++index;
        while (index < events.size() && events[index].type != DumpEvent::Type::kEnd) {
            TreePart part;
            if (events[index].type == DumpEvent::Type::kBegin) {
                part.child = parse_record(events, index);
            } else {
                part.text = events[index].text;
                part.atom = events[index].type == DumpEvent::Type::kAtom;
                ++index;
            }
            result->parts.push_back(std::move(part));
        }
        ++index;
        return result;
    }

    static std::string flatten(const TreeRecord& record) {
        std::string result;
        for (const TreePart& part : record.parts) {
            if (part.child != nullptr) {
                result.append(flatten(*part.child));
            } else {
                result.append(part.text);
            }
        }
        return result;
    }

    static bool is_compact_list(const TreeRecord& record) {
        for (const TreePart& part : record.parts) {
            if (part.child != nullptr) {
                return false;
            }
            for (const char c : part.text) {
                if (!is_space(c)) {
                    return c == '(';
                }
            }
        }
        return false;
    }

    static std::vector<TreeToken> tokenize(const TreeRecord& record) {
        std::vector<TreeToken> tokens;
        std::string atom;
        char quote = '\0';
        const auto flush_atom = [&] {
            if (!atom.empty()) {
                tokens.push_back({.type = TreeToken::Type::kAtom, .text = std::move(atom)});
                atom.clear();
            }
        };
        for (const TreePart& part : record.parts) {
            if (part.child != nullptr) {
                flush_atom();
                tokens.push_back({.type = TreeToken::Type::kChild, .child = part.child.get()});
                continue;
            }
            if (part.atom) {
                flush_atom();
                tokens.push_back({.type = TreeToken::Type::kAtom, .text = part.text});
                continue;
            }
            const std::string& text = part.text;
            for (size_t i = 0; i < text.size(); ++i) {
                const char c = text[i];
                if (quote != '\0') {
                    atom.push_back(c);
                    if (c == quote) {
                        if (i + 1 < text.size() && text[i + 1] == quote) {
                            atom.push_back(text[++i]);
                        } else {
                            quote = '\0';
                        }
                    }
                } else if (c == '\'' || c == '"' || c == '`') {
                    quote = c;
                    atom.push_back(c);
                } else if (is_space(c)) {
                    flush_atom();
                } else if (c == '(' || c == ')') {
                    flush_atom();
                    tokens.push_back(
                        {.type = c == '(' ? TreeToken::Type::kOpen : TreeToken::Type::kClose});
                } else {
                    atom.push_back(c);
                }
            }
        }
        flush_atom();
        return tokens;
    }

    static bool is_operator(std::string_view head) {
        static constexpr std::string_view operators[] = {
            "+",
            "-",
            "*",
            "/",
            "%",
            "||",
            "=",
            "<>",
            "<",
            ">",
            "<=",
            ">=",
            "and",
            "or",
            "not",
        };
        for (const std::string_view op : operators) {
            if (head == op) {
                return true;
            }
        }
        return false;
    }

    DisplayNode parse_value(const std::vector<TreeToken>& tokens, size_t& index) const {
        if (tokens[index].type == TreeToken::Type::kChild) {
            return render_record(*tokens[index++].child);
        }
        if (tokens[index].type == TreeToken::Type::kAtom) {
            return {.label = tokens[index++].text, .atom = true};
        }
        if (tokens[index].type == TreeToken::Type::kClose) {
            ++index;
            return {};
        }

        ++index;
        DisplayNode result;
        if (index < tokens.size() && tokens[index].type == TreeToken::Type::kClose) {
            ++index;
            result.label = "()";
            return result;
        }
        DisplayNode head = parse_value(tokens, index);
        if (head.atom) {
            result.label = std::move(head.label);
        } else {
            result.label = "group";
            result.children.push_back(std::move(head));
        }
        while (index < tokens.size() && tokens[index].type != TreeToken::Type::kClose) {
            result.children.push_back(parse_value(tokens, index));
        }
        ++index;

        bool inline_atoms = !is_operator(result.label);
        for (const DisplayNode& child : result.children) {
            inline_atoms = inline_atoms && child.atom;
        }
        if (inline_atoms) {
            for (const DisplayNode& child : result.children) {
                result.label.push_back(' ');
                result.label.append(child.label);
            }
            result.children.clear();
        }
        return result;
    }

    DisplayNode render_record(const TreeRecord& record) const {
        const bool compact_list = is_compact_list(record);
        DisplayNode result;
        if (!record.parts.empty() && record.parts[0].child != nullptr) {
            const TreeRecord& base = *record.parts[0].child;
            if (record.node->kind == NodeKind::kCallArgument) {
                return render_record(base);
            }
            if (is_compact_list(base) && (record.node->kind == NodeKind::kDereference ||
                                          record.node->kind == NodeKind::kAllColumns)) {
                result.label = record.node->kind == NodeKind::kDereference ? "dereference "
                                                                           : "row-dereference ";
                for (const TreePart& part : record.parts) {
                    result.label.append(part.text);
                }
                result.children.push_back(render_record(base));
            } else {
                result.label = flatten(record);
                result.atom = !show_locations_;
            }
        } else if (!compact_list) {
            result.label = flatten(record);
            result.atom = !show_locations_;
            // Composite types contain real TypeName children. Keep the full
            // type as the parent label, but expose nested nodes when locations
            // are requested instead of silently discarding their positions.
            if (show_locations_ && record.node->kind == NodeKind::kTypeName) {
                for (const TreePart& part : record.parts) {
                    if (part.child != nullptr) {
                        result.children.push_back(render_record(*part.child));
                    }
                }
            }
        } else {
            const std::vector<TreeToken> tokens = tokenize(record);
            size_t index = 0;
            result = parse_value(tokens, index);
            if (index != tokens.size()) {
                result = {.label = flatten(record), .atom = !show_locations_};
            }
        }
        if (show_locations_) {
            std::string location = " [";
            location.append(std::to_string(record.node->location.line));
            location.push_back(':');
            location.append(std::to_string(record.node->location.column));
            location.push_back(']');
            const size_t field = compact_list ? result.label.find(' ') : std::string::npos;
            if (field == std::string::npos) {
                result.label.append(location);
            } else {
                result.label.insert(field, location);
            }
        }
        return result;
    }

    void push(char c) { out_.push_back(c); }

    void append_text(std::string_view text, const std::string& continuation_prefix) {
        size_t line_start = 0;
        while (true) {
            const size_t line_end = text.find('\n', line_start);
            if (line_start != 0) {
                push('\n');
                out_.append(continuation_prefix);
            }
            out_.append(text.substr(line_start, line_end - line_start));
            if (line_end == std::string_view::npos) {
                break;
            }
            line_start = line_end + 1;
        }
    }

    void render(const DisplayNode& node, const std::string& prefix, bool last, bool root = false) {
        if (!out_.empty()) {
            push('\n');
        }
        if (!root) {
            out_.append(prefix);
            out_.append(last ? "└─ " : "├─ ");
        }
        const std::string child_prefix = prefix + (root ? "" : (last ? "   " : "│  "));
        append_text(node.label, child_prefix);
        for (size_t i = 0; i < node.children.size(); ++i) {
            render(node.children[i], child_prefix, i + 1 == node.children.size());
        }
    }

    std::string out_;
    bool show_locations_ = false;
};

} // namespace

std::string dump(const Node* node) {
    Dumper dumper;
    return dumper.run(node);
}

std::string dump_tree(const Node* node, const AstTreeDumpOptions& options) {
    Dumper dumper(true);
    TreeRenderer renderer;
    return renderer.run(dumper.run_tree(node), options.show_locations);
}

} // namespace pl::prism::syntax
