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

#include "cpp/pl/prism/printer/sql_printer.h"

#include <cstdint>
#include <stdexcept>
#include <string>
#include <string_view>

namespace pl::prism::printer {

using syntax::AliasedRelation;
using syntax::AllColumns;
using syntax::ArithmeticBinaryExpression;
using syntax::ArithmeticOp;
using syntax::ArithmeticUnaryExpression;
using syntax::ArrayConstructor;
using syntax::AstList;
using syntax::AtTimeZone;
using syntax::BetweenPredicate;
using syntax::BetweenSymmetry;
using syntax::BooleanTestPredicate;
using syntax::BooleanTestType;
using syntax::CallArgument;
using syntax::Cast;
using syntax::ComparisonExpression;
using syntax::ComparisonOp;
using syntax::CreateTableAs;
using syntax::CurrentDateTime;
using syntax::CurrentDateTimeKind;
using syntax::DereferenceExpression;
using syntax::EmptyMatchBehavior;
using syntax::Explain;
using syntax::Expression;
using syntax::ExtractExpression;
using syntax::FrameBound;
using syntax::FrameBoundType;
using syntax::FrameType;
using syntax::FunctionCall;
using syntax::FunctionSecurity;
using syntax::GroupingOperation;
using syntax::Identifier;
using syntax::InlineFunction;
using syntax::InlineFunctionParameter;
using syntax::InlineFunctionProperty;
using syntax::InListExpression;
using syntax::InPredicate;
using syntax::IntervalLiteral;
using syntax::IsNullPredicate;
using syntax::Join;
using syntax::JoinType;
using syntax::JsonExistsBehavior;
using syntax::JsonExpression;
using syntax::JsonFormat;
using syntax::JsonFunctionKind;
using syntax::JsonMember;
using syntax::JsonPathInvocation;
using syntax::JsonPathParameter;
using syntax::JsonQueryBehavior;
using syntax::JsonQuotesBehavior;
using syntax::JsonTable;
using syntax::JsonTableColumn;
using syntax::JsonTableColumnKind;
using syntax::JsonValueBehavior;
using syntax::JsonValueExpression;
using syntax::JsonWrapperBehavior;
using syntax::LambdaExpression;
using syntax::Lateral;
using syntax::LateralView;
using syntax::LikeOp;
using syntax::LikePredicate;
using syntax::ListaggExpression;
using syntax::LogicalBinaryExpression;
using syntax::LogicalOp;
using syntax::MatchPredicate;
using syntax::MatchRecognize;
using syntax::MatchType;
using syntax::MeasureDefinition;
using syntax::MeasureExpression;
using syntax::MethodCall;
using syntax::NamePart;
using syntax::Nearest;
using syntax::Node;
using syntax::NodeKind;
using syntax::NormalForm;
using syntax::NormalizeExpression;
using syntax::NotExpression;
using syntax::NullInputBehavior;
using syntax::NullOrdering;
using syntax::NullTreatment;
using syntax::NumberLiteral;
using syntax::Ordering;
using syntax::OverflowBehavior;
using syntax::OverflowCount;
using syntax::OverlayExpression;
using syntax::PatternSkip;
using syntax::PositionExpression;
using syntax::ProcessingMode;
using syntax::QuantifiedComparisonExpression;
using syntax::Quantifier;
using syntax::Query;
using syntax::QueryExtension;
using syntax::QueryRangeType;
using syntax::QuerySpecification;
using syntax::Row;
using syntax::RowsPerMatch;
using syntax::SampleType;
using syntax::Script;
using syntax::SearchedCaseExpression;
using syntax::SessionProperty;
using syntax::SetOp;
using syntax::SetOperation;
using syntax::ShowKind;
using syntax::ShowStatement;
using syntax::SimpleCaseExpression;
using syntax::SkipTo;
using syntax::SortItem;
using syntax::StaticMethodCall;
using syntax::StringLiteral;
using syntax::SubqueryExpression;
using syntax::SubscriptExpression;
using syntax::SubsetDefinition;
using syntax::SubstringExpression;
using syntax::Table;
using syntax::TableFunction;
using syntax::TableFunctionArgument;
using syntax::TableFunctionArgumentKind;
using syntax::TableSample;
using syntax::TableSubquery;
using syntax::TimeZoneSpec;
using syntax::TrimExpression;
using syntax::TrimSpec;
using syntax::TypedLiteral;
using syntax::TypeName;
using syntax::UniquePredicate;
using syntax::Unnest;
using syntax::Values;
using syntax::VariableDefinition;
using syntax::WhenClause;
using syntax::Window;
using syntax::WindowDefinition;
using syntax::WindowFrame;
using syntax::With;
using syntax::WithQuery;

namespace {

// Operator precedence ladder for minimal parenthesization, mirroring the
// parser's precedence chain: a child is parenthesized iff its own precedence
// is strictly lower than the context requires. Left-associative chains pass
// min = prec to the left subtree and min = prec + 1 to the right subtree,
// which preserves the exact tree shape across a re-parse.
constexpr uint8_t kPrecOr = 1;
constexpr uint8_t kPrecAnd = 2;
constexpr uint8_t kPrecNot = 3;
constexpr uint8_t kPrecPredicate = 4;
constexpr uint8_t kPrecValue = 5; // predicate operands (concat level and above)
constexpr uint8_t kPrecConcat = 6;
constexpr uint8_t kPrecBitwiseOr = 7;
constexpr uint8_t kPrecBitwiseXor = 8;
constexpr uint8_t kPrecBitwiseAnd = 9;
constexpr uint8_t kPrecAdd = 10;
constexpr uint8_t kPrecMul = 11;
constexpr uint8_t kPrecUnary = 12;
constexpr uint8_t kPrecPostfix = 13;
constexpr uint8_t kPrecPrimary = 14;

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
            return "IS DISTINCT FROM";
    }
    return "?";
}

bool is_chained_postfix_receiver(const Expression* e) {
    if (e->kind == NodeKind::kDereference) {
        return is_chained_postfix_receiver(e->as<DereferenceExpression>()->base);
    }
    return e->kind == NodeKind::kSubqueryExpression || e->kind == NodeKind::kMethodCall ||
           e->kind == NodeKind::kSubscript;
}

uint8_t precedence(const Expression* e) {
    switch (e->kind) {
        case NodeKind::kLambda:
            // A lambda swallows the rest of the expression as its body, so it
            // only stays bare where a full expression is accepted.
            return 0;
        case NodeKind::kLogicalBinary:
            return e->as<LogicalBinaryExpression>()->op == LogicalOp::kOr ? kPrecOr : kPrecAnd;
        case NodeKind::kNot:
            return kPrecNot;
        case NodeKind::kComparison:
        case NodeKind::kIsNull:
        case NodeKind::kBetween:
        case NodeKind::kInPredicate:
        case NodeKind::kLike:
        case NodeKind::kBooleanTest:
        case NodeKind::kQuantifiedComparison:
        case NodeKind::kMatchPredicate:
        case NodeKind::kUnique:
            return kPrecPredicate;
        case NodeKind::kArithmeticBinary:
            switch (e->as<ArithmeticBinaryExpression>()->op) {
                case ArithmeticOp::kConcatenate:
                    return kPrecConcat;
                case ArithmeticOp::kBitwiseOr:
                    return kPrecBitwiseOr;
                case ArithmeticOp::kBitwiseXor:
                    return kPrecBitwiseXor;
                case ArithmeticOp::kBitwiseAnd:
                    return kPrecBitwiseAnd;
                case ArithmeticOp::kAdd:
                case ArithmeticOp::kSubtract:
                    return kPrecAdd;
                case ArithmeticOp::kMultiply:
                case ArithmeticOp::kDivide:
                case ArithmeticOp::kModulus:
                    return kPrecMul;
            }
            return kPrecPrimary;
        case NodeKind::kArithmeticUnary:
            return kPrecUnary;
        case NodeKind::kSubscript:
        case NodeKind::kDereference:
        case NodeKind::kMethodCall:
        case NodeKind::kAtTimeZone:
            return kPrecPostfix;
        default:
            return kPrecPrimary;
    }
}

class Printer {
public:
    explicit Printer(const dialect::Dialect& dialect) : dialect_(dialect) {}

    std::string run(const Node* node) {
        visit(node);
        return std::move(out_);
    }

    std::string run_name(const NamePart& name) {
        name_part(name);
        return std::move(out_);
    }

private:
    void append(std::string_view s) { out_.append(s); }
    void space() { out_.push_back(' '); }
    void sep() {
        if (!out_.empty() && out_.back() != ' ' && out_.back() != '(') {
            space();
        }
    }

    void expr(const Expression* e, uint8_t min_prec) {
        const bool parens = precedence(e) < min_prec;
        if (parens) {
            out_.push_back('(');
        }
        visit_expr(e);
        if (parens) {
            out_.push_back(')');
        }
    }

    // Identifiers and names.

    void identifier(std::string_view text, bool quoted) {
        if (!quoted || text.size() < 2 || dialect_.identifier_quote == text.front()) {
            append(text);
            return;
        }
        // Re-quote an identifier with the dialect's quote character, decoding
        // doubled source quotes and escaping quotes in the target dialect.
        const char source_quote = text.front();
        const char quote = dialect_.identifier_quote;
        out_.push_back(quote);
        for (size_t i = 1; i + 1 < text.size(); ++i) {
            const char c = text[i];
            if (c == source_quote && text[i + 1] == source_quote) {
                ++i;
                out_.push_back(source_quote);
                continue;
            }
            if (c == quote) {
                out_.push_back(quote);
            }
            out_.push_back(c);
        }
        out_.push_back(quote);
    }

    void name_part(const NamePart& part) { identifier(part.text, part.quoted); }

    void name_parts(const AstList<NamePart>& parts) {
        for (uint32_t i = 0; i < parts.size; ++i) {
            if (i > 0) {
                out_.push_back('.');
            }
            name_part(parts[i]);
        }
    }

    void name_list(const AstList<NamePart>& parts) {
        for (uint32_t i = 0; i < parts.size; ++i) {
            if (i > 0) {
                append(", ");
            }
            name_part(parts[i]);
        }
    }

    // Types.

    void type(const TypeName* t) {
        append(t->name);
        if (!t->num_args.empty()) {
            out_.push_back('(');
            for (uint32_t i = 0; i < t->num_args.size; ++i) {
                if (i > 0) {
                    append(", ");
                }
                append(t->num_args[i]);
            }
            out_.push_back(')');
        }
        if (!t->type_args.empty()) {
            out_.push_back('(');
            for (uint32_t i = 0; i < t->type_args.size; ++i) {
                if (i > 0) {
                    append(", ");
                }
                if (!t->field_names.empty() && !t->field_names[i].text.empty()) {
                    name_part(t->field_names[i]);
                    space();
                }
                type(t->type_args[i]);
            }
            out_.push_back(')');
        }
        if (t->time_zone == TimeZoneSpec::kWith) {
            append(" WITH TIME ZONE");
        } else if (t->time_zone == TimeZoneSpec::kWithout) {
            append(" WITHOUT TIME ZONE");
        }
    }

    // Sort items and windows.

    void sort_item(const SortItem* item) {
        expr(item->sort_key, 0);
        if (item->ordering == Ordering::kAsc) {
            append(" ASC");
        } else if (item->ordering == Ordering::kDesc) {
            append(" DESC");
        }
        if (item->null_ordering == NullOrdering::kFirst) {
            append(" NULLS FIRST");
        } else if (item->null_ordering == NullOrdering::kLast) {
            append(" NULLS LAST");
        }
    }

    void expression_list(const AstList<Expression*>& items) {
        for (uint32_t i = 0; i < items.size; ++i) {
            if (i > 0)
                append(", ");
            expr(items[i], 0);
        }
    }

    void sort_list(const AstList<SortItem*>& items) {
        for (uint32_t i = 0; i < items.size; ++i) {
            if (i > 0) {
                append(", ");
            }
            sort_item(items[i]);
        }
    }

    void frame_bound(const FrameBound& bound) {
        switch (bound.type) {
            case FrameBoundType::kUnboundedPreceding:
                append("UNBOUNDED PRECEDING");
                break;
            case FrameBoundType::kPreceding:
                expr(bound.value, 0);
                append(" PRECEDING");
                break;
            case FrameBoundType::kCurrentRow:
                append("CURRENT ROW");
                break;
            case FrameBoundType::kFollowing:
                expr(bound.value, 0);
                append(" FOLLOWING");
                break;
            case FrameBoundType::kUnboundedFollowing:
                append("UNBOUNDED FOLLOWING");
                break;
        }
    }

    void frame(const WindowFrame* f) {
        switch (f->frame_type) {
            case FrameType::kRows:
                append("ROWS");
                break;
            case FrameType::kRange:
                append("RANGE");
                break;
            case FrameType::kGroups:
                append("GROUPS");
                break;
        }
        if (f->has_end) {
            append(" BETWEEN ");
            frame_bound(f->start);
            append(" AND ");
            frame_bound(f->end);
        } else {
            space();
            frame_bound(f->start);
        }
    }

    // The body of a window specification, without the enclosing parens.
    void pattern_skip(const PatternSkip& skip) {
        if (skip.skip_to == SkipTo::kNone)
            return;
        append("AFTER MATCH SKIP ");
        switch (skip.skip_to) {
            case SkipTo::kNextRow:
                append("TO NEXT ROW");
                break;
            case SkipTo::kPastLastRow:
                append("PAST LAST ROW");
                break;
            case SkipTo::kFirst:
                append("TO FIRST ");
                name_part(skip.variable);
                break;
            case SkipTo::kLast:
                append("TO LAST ");
                name_part(skip.variable);
                break;
            case SkipTo::kVariable:
                append("TO ");
                name_part(skip.variable);
                break;
            case SkipTo::kNone:
                break;
        }
    }

    template <typename T>
    void pattern_clauses(const T* n, const WindowFrame* pattern_frame = nullptr) {
        if (!n->measures.empty()) {
            sep();
            append("MEASURES ");
            for (uint32_t i = 0; i < n->measures.size; ++i) {
                if (i > 0)
                    append(", ");
                expr(n->measures[i]->expression, 0);
                append(" AS ");
                name_part(n->measures[i]->name);
            }
        }
        if (n->rows_per_match != RowsPerMatch::kUnspecified) {
            sep();
            if (n->rows_per_match == RowsPerMatch::kOne) {
                append("ONE ROW PER MATCH");
            } else {
                append("ALL ROWS PER MATCH");
                switch (n->empty_match_behavior) {
                    case EmptyMatchBehavior::kShow:
                        append(" SHOW EMPTY MATCHES");
                        break;
                    case EmptyMatchBehavior::kOmit:
                        append(" OMIT EMPTY MATCHES");
                        break;
                    case EmptyMatchBehavior::kWithUnmatched:
                        append(" WITH UNMATCHED ROWS");
                        break;
                    case EmptyMatchBehavior::kUnspecified:
                        break;
                }
            }
        }
        if (pattern_frame != nullptr) {
            sep();
            frame(pattern_frame);
        }
        if (n->after_match.skip_to != SkipTo::kNone) {
            sep();
            pattern_skip(n->after_match);
        }
        if (n->seek) {
            sep();
            append("SEEK");
        }
        if (n->has_pattern) {
            sep();
            append("PATTERN (");
            append(n->pattern);
            out_.push_back(')');
        }
        if (!n->subsets.empty()) {
            sep();
            append("SUBSET ");
            for (uint32_t i = 0; i < n->subsets.size; ++i) {
                if (i > 0)
                    append(", ");
                name_part(n->subsets[i]->name);
                append(" = (");
                name_list(n->subsets[i]->variables);
                out_.push_back(')');
            }
        }
        if (!n->variables.empty()) {
            sep();
            append("DEFINE ");
            for (uint32_t i = 0; i < n->variables.size; ++i) {
                if (i > 0)
                    append(", ");
                name_part(n->variables[i]->name);
                append(" AS ");
                expr(n->variables[i]->expression, 0);
            }
        }
    }

    void window_contents(const Window* w) {
        bool first = true;
        const auto sep = [&]() {
            if (!first) {
                space();
            }
            first = false;
        };
        if (w->has_existing_window) {
            sep();
            name_part(w->existing_window);
        }
        if (!w->partition_by.empty()) {
            sep();
            append("PARTITION BY ");
            for (uint32_t i = 0; i < w->partition_by.size; ++i) {
                if (i > 0) {
                    append(", ");
                }
                expr(w->partition_by[i], 0);
            }
        }
        if (!w->order_by.empty()) {
            sep();
            append("ORDER BY ");
            sort_list(w->order_by);
        }
        pattern_clauses(w, w->frame);
    }

    // Expressions.

    void json_representation(JsonFormat format) {
        append("FORMAT JSON");
        switch (format) {
            case JsonFormat::kJson:
                break;
            case JsonFormat::kUtf8:
                append(" ENCODING UTF8");
                break;
            case JsonFormat::kUtf16:
                append(" ENCODING UTF16");
                break;
            case JsonFormat::kUtf32:
                append(" ENCODING UTF32");
                break;
        }
    }

    void json_value(const JsonValueExpression* value) {
        expr(value->value, 0);
        if (value->explicit_format) {
            space();
            json_representation(value->format);
        }
    }

    void json_path(const JsonPathInvocation* path) {
        json_value(path->input);
        append(", ");
        append(path->path);
        if (path->has_path_name) {
            append(" AS ");
            name_part(path->path_name);
        }
        if (!path->parameters.empty()) {
            append(" PASSING ");
            for (uint32_t i = 0; i < path->parameters.size; ++i) {
                if (i > 0)
                    append(", ");
                const JsonPathParameter* parameter = path->parameters[i];
                json_value(parameter->value);
                append(" AS ");
                name_part(parameter->name);
            }
        }
    }

    void json_value_behavior(JsonValueBehavior behavior, const Expression* default_value) {
        switch (behavior) {
            case JsonValueBehavior::kNull:
                append("NULL");
                break;
            case JsonValueBehavior::kError:
                append("ERROR");
                break;
            case JsonValueBehavior::kDefault:
                append("DEFAULT ");
                expr(default_value, 0);
                break;
        }
    }

    void json_query_behavior(JsonQueryBehavior behavior) {
        switch (behavior) {
            case JsonQueryBehavior::kNull:
                append("NULL");
                break;
            case JsonQueryBehavior::kError:
                append("ERROR");
                break;
            case JsonQueryBehavior::kEmptyArray:
                append("EMPTY ARRAY");
                break;
            case JsonQueryBehavior::kEmptyObject:
                append("EMPTY OBJECT");
                break;
        }
    }

    void json_expression(const JsonExpression* n) {
        switch (n->function_kind) {
            case JsonFunctionKind::kConstructor:
                append("JSON(");
                break;
            case JsonFunctionKind::kExists:
                append("JSON_EXISTS(");
                break;
            case JsonFunctionKind::kValue:
                append("JSON_VALUE(");
                break;
            case JsonFunctionKind::kQuery:
                append("JSON_QUERY(");
                break;
            case JsonFunctionKind::kObject:
                append("JSON_OBJECT(");
                break;
            case JsonFunctionKind::kArray:
                append("JSON_ARRAY(");
                break;
        }
        if (n->function_kind == JsonFunctionKind::kConstructor) {
            json_value(n->input);
            out_.push_back(')');
            return;
        }
        if (n->invocation != nullptr) {
            json_path(n->invocation);
        }
        if (n->function_kind == JsonFunctionKind::kObject ||
            n->function_kind == JsonFunctionKind::kArray) {
            for (uint32_t i = 0; i < n->members.size; ++i) {
                if (i > 0)
                    append(", ");
                const JsonMember* member = n->members[i];
                if (member->key != nullptr) {
                    append("KEY ");
                    expr(member->key, 0);
                    append(" VALUE ");
                }
                json_value(member->value);
            }
        }
        if (n->returning != nullptr && n->function_kind != JsonFunctionKind::kObject &&
            n->function_kind != JsonFunctionKind::kArray) {
            append(" RETURNING ");
            type(n->returning);
            if (n->has_output_format) {
                space();
                json_representation(n->output_format);
            }
        }
        switch (n->function_kind) {
            case JsonFunctionKind::kExists:
                switch (n->exists_error) {
                    case JsonExistsBehavior::kFalse:
                        append(" FALSE ON ERROR");
                        break;
                    case JsonExistsBehavior::kTrue:
                        append(" TRUE ON ERROR");
                        break;
                    case JsonExistsBehavior::kUnknown:
                        append(" UNKNOWN ON ERROR");
                        break;
                    case JsonExistsBehavior::kError:
                        append(" ERROR ON ERROR");
                        break;
                }
                break;
            case JsonFunctionKind::kValue:
                space();
                json_value_behavior(n->empty_value_behavior, n->empty_default);
                append(" ON EMPTY ");
                json_value_behavior(n->error_value_behavior, n->error_default);
                append(" ON ERROR");
                break;
            case JsonFunctionKind::kQuery:
                if (n->explicit_wrapper) {
                    switch (n->wrapper) {
                        case JsonWrapperBehavior::kWithout:
                            append(" WITHOUT ARRAY WRAPPER");
                            break;
                        case JsonWrapperBehavior::kConditional:
                            append(" WITH CONDITIONAL ARRAY WRAPPER");
                            break;
                        case JsonWrapperBehavior::kUnconditional:
                            append(" WITH UNCONDITIONAL ARRAY WRAPPER");
                            break;
                    }
                }
                if (n->has_quotes) {
                    append(n->quotes == JsonQuotesBehavior::kKeep
                               ? " KEEP QUOTES ON SCALAR STRING"
                               : " OMIT QUOTES ON SCALAR STRING");
                }
                space();
                json_query_behavior(n->empty_query_behavior);
                append(" ON EMPTY ");
                json_query_behavior(n->error_query_behavior);
                append(" ON ERROR");
                break;
            case JsonFunctionKind::kObject:
            case JsonFunctionKind::kArray:
                if (n->explicit_null_clause) {
                    append(n->null_on_null ? " NULL ON NULL" : " ABSENT ON NULL");
                }
                if (n->function_kind == JsonFunctionKind::kObject && n->explicit_unique_clause) {
                    append(n->unique_keys ? " WITH UNIQUE KEYS" : " WITHOUT UNIQUE KEYS");
                }
                break;
            case JsonFunctionKind::kConstructor:
                break;
        }
        if (n->returning != nullptr && (n->function_kind == JsonFunctionKind::kObject ||
                                        n->function_kind == JsonFunctionKind::kArray)) {
            append(" RETURNING ");
            type(n->returning);
            if (n->has_output_format) {
                space();
                json_representation(n->output_format);
            }
        }
        out_.push_back(')');
    }

    void call_argument(const CallArgument* argument) {
        if (argument->has_name) {
            name_part(argument->name);
            append(" => ");
        }
        expr(argument->value, 0);
    }

    void call_arguments(const AstList<CallArgument*>& arguments) {
        for (uint32_t i = 0; i < arguments.size; ++i) {
            if (i > 0) {
                append(", ");
            }
            call_argument(arguments[i]);
        }
    }

    void function_call(const FunctionCall* n) {
        if (n->processing_mode != ProcessingMode::kNone) {
            append(n->processing_mode == ProcessingMode::kRunning ? "RUNNING " : "FINAL ");
        }
        name_parts(n->name);
        out_.push_back('(');
        if (n->wildcard) {
            out_.push_back('*');
        } else {
            if (n->distinct) {
                append("DISTINCT ");
            }
            call_arguments(n->args);
            if (!n->order_by.empty()) {
                if (!n->args.empty() || n->distinct) {
                    space();
                }
                append("ORDER BY ");
                sort_list(n->order_by);
            }
        }
        out_.push_back(')');
        if (n->filter != nullptr) {
            append(" FILTER (WHERE ");
            expr(n->filter, 0);
            out_.push_back(')');
        }
        if (n->null_treatment != NullTreatment::kNone) {
            append(n->null_treatment == NullTreatment::kIgnore ? " IGNORE NULLS"
                                                               : " RESPECT NULLS");
        }
        if (n->window != nullptr) {
            append(" OVER (");
            window_contents(n->window);
            out_.push_back(')');
        } else if (n->has_window_ref) {
            append(" OVER ");
            name_part(n->window_ref);
        }
    }

    void listagg(const ListaggExpression* n) {
        append("LISTAGG(");
        if (n->distinct) {
            append("DISTINCT ");
        }
        expr(n->value, 0);
        if (n->separator != nullptr) {
            append(", ");
            expr(n->separator, 0);
            if (n->overflow != OverflowBehavior::kUnspecified) {
                append(" ON OVERFLOW ");
                if (n->overflow == OverflowBehavior::kError) {
                    append("ERROR");
                } else {
                    append("TRUNCATE");
                    if (!n->overflow_filler.empty()) {
                        space();
                        append(n->overflow_filler);
                    }
                    if (n->overflow_count == OverflowCount::kWith) {
                        append(" WITH COUNT");
                    } else if (n->overflow_count == OverflowCount::kWithout) {
                        append(" WITHOUT COUNT");
                    }
                }
            }
        }
        append(") WITHIN GROUP (ORDER BY ");
        sort_list(n->order_by);
        out_.push_back(')');
        if (n->filter != nullptr) {
            append(" FILTER (WHERE ");
            expr(n->filter, 0);
            out_.push_back(')');
        }
        if (n->window != nullptr) {
            append(" OVER (");
            window_contents(n->window);
            out_.push_back(')');
        } else if (n->has_window_ref) {
            append(" OVER ");
            name_part(n->window_ref);
        }
    }

    void like(const LikePredicate* n) {
        if (n->op == LikeOp::kILike && !dialect_.ilike) {
            // No native ILIKE: rewrite as a case-folded LIKE.
            append("LOWER(");
            if (n->value != nullptr) {
                expr(n->value, 0);
            }
            out_.push_back(')');
            if (n->negated) {
                append(" NOT");
            }
            append(" LIKE LOWER(");
            expr(n->pattern, 0);
            out_.push_back(')');
        } else {
            if (n->value != nullptr) {
                expr(n->value, kPrecValue);
                space();
            }
            if (n->negated) {
                append("NOT ");
            }
            switch (n->op) {
                case LikeOp::kLike:
                    append("LIKE ");
                    break;
                case LikeOp::kILike:
                    append("ILIKE ");
                    break;
                case LikeOp::kRLike:
                    append("RLIKE ");
                    break;
                case LikeOp::kRegexp:
                    append("REGEXP ");
                    break;
            }
            expr(n->pattern, kPrecValue);
        }
        if (n->escape != nullptr) {
            append(" ESCAPE ");
            expr(n->escape, kPrecValue);
        }
    }

    void comparison(const ComparisonExpression* n) {
        if (n->op == ComparisonOp::kIsDistinctFrom) {
            if (n->left != nullptr) {
                expr(n->left, kPrecValue);
                space();
            }
            append("IS ");
            if (n->negated) {
                append("NOT ");
            }
            append("DISTINCT FROM ");
            expr(n->right, kPrecValue);
            return;
        }
        // A null left operand marks a partial predicate (simple CASE WHEN).
        if (n->left == nullptr) {
            append(comparison_op_symbol(n->op));
            space();
            expr(n->right, kPrecValue);
            return;
        }
        expr(n->left, kPrecValue);
        space();
        append(comparison_op_symbol(n->op));
        space();
        expr(n->right, kPrecValue);
    }

    void when_clauses(const AstList<WhenClause*>& clauses) {
        for (const WhenClause* clause : clauses) {
            append(" WHEN ");
            expr(clause->when, 0);
            append(" THEN ");
            expr(clause->result, 0);
        }
    }

    void visit_expr(const Expression* e) {
        switch (e->kind) {
            case NodeKind::kIdentifier: {
                const auto* n = e->as<Identifier>();
                identifier(n->name, n->quoted);
                break;
            }
            case NodeKind::kDereference: {
                const auto* n = e->as<DereferenceExpression>();
                expr(n->base, kPrecPostfix);
                out_.push_back('.');
                identifier(n->field, n->field_quoted);
                break;
            }
            case NodeKind::kNumberLiteral:
                append(e->as<NumberLiteral>()->value);
                break;
            case NodeKind::kStringLiteral: {
                const auto* n = e->as<StringLiteral>();
                append(n->value);
                if (n->escape != '\0') {
                    append(" UESCAPE '");
                    out_.push_back(n->escape);
                    out_.push_back('\'');
                }
                break;
            }
            case NodeKind::kBooleanLiteral:
                append(e->as<syntax::BooleanLiteral>()->value ? "TRUE" : "FALSE");
                break;
            case NodeKind::kNullLiteral:
                append("NULL");
                break;
            case NodeKind::kIntervalLiteral: {
                const auto* n = e->as<IntervalLiteral>();
                append("INTERVAL ");
                if (n->negative) {
                    out_.push_back('-');
                }
                append(n->value);
                space();
                append(n->from_unit);
                if (!n->to_unit.empty()) {
                    append(" TO ");
                    append(n->to_unit);
                }
                break;
            }
            case NodeKind::kTypedLiteral: {
                const auto* n = e->as<TypedLiteral>();
                append(n->type_name);
                space();
                append(n->value);
                break;
            }
            case NodeKind::kCurrentDateTime: {
                const auto* n = e->as<CurrentDateTime>();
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
                    out_.push_back('(');
                    append(std::to_string(n->precision));
                    out_.push_back(')');
                }
                break;
            }
            case NodeKind::kExtract: {
                const auto* n = e->as<ExtractExpression>();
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
                append("EXTRACT(");
                append(names[static_cast<uint8_t>(n->field)]);
                append(" FROM ");
                expr(n->value, 0);
                out_.push_back(')');
                break;
            }
            case NodeKind::kNormalize: {
                const auto* n = e->as<NormalizeExpression>();
                append("NORMALIZE(");
                expr(n->value, 0);
                if (n->explicit_form) {
                    append(", ");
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
                }
                out_.push_back(')');
                break;
            }
            case NodeKind::kJson:
                json_expression(e->as<JsonExpression>());
                break;
            case NodeKind::kArithmeticBinary: {
                const auto* n = e->as<ArithmeticBinaryExpression>();
                const uint8_t prec = precedence(e);
                const char* sym = nullptr;
                switch (n->op) {
                    case ArithmeticOp::kAdd:
                        sym = "+";
                        break;
                    case ArithmeticOp::kSubtract:
                        sym = "-";
                        break;
                    case ArithmeticOp::kMultiply:
                        sym = "*";
                        break;
                    case ArithmeticOp::kDivide:
                        sym = "/";
                        break;
                    case ArithmeticOp::kModulus:
                        sym = "%";
                        break;
                    case ArithmeticOp::kConcatenate:
                        sym = "||";
                        break;
                    case ArithmeticOp::kBitwiseOr:
                        sym = "|";
                        break;
                    case ArithmeticOp::kBitwiseXor:
                        sym = "^";
                        break;
                    case ArithmeticOp::kBitwiseAnd:
                        sym = "&";
                        break;
                }
                expr(n->left, prec);
                space();
                append(sym);
                space();
                expr(n->right, static_cast<uint8_t>(prec + 1));
                break;
            }
            case NodeKind::kArithmeticUnary: {
                const auto* n = e->as<ArithmeticUnaryExpression>();
                out_.push_back(n->negative ? '-' : '+');
                // '--9' would lex as a line comment; separate stacked signs.
                if (n->value->kind == NodeKind::kArithmeticUnary) {
                    space();
                }
                expr(n->value, kPrecUnary);
                break;
            }
            case NodeKind::kComparison:
                comparison(e->as<ComparisonExpression>());
                break;
            case NodeKind::kIsNull: {
                const auto* n = e->as<IsNullPredicate>();
                if (n->value != nullptr) {
                    expr(n->value, kPrecValue);
                    space();
                }
                append("IS ");
                if (n->negated) {
                    append("NOT ");
                }
                append("NULL");
                break;
            }
            case NodeKind::kBetween: {
                const auto* n = e->as<BetweenPredicate>();
                if (n->value != nullptr) {
                    expr(n->value, kPrecValue);
                    space();
                }
                if (n->negated) {
                    append("NOT ");
                }
                append("BETWEEN ");
                if (n->symmetry == BetweenSymmetry::kSymmetric) {
                    append("SYMMETRIC ");
                }
                expr(n->min, kPrecValue);
                append(" AND ");
                expr(n->max, kPrecValue);
                break;
            }
            case NodeKind::kInList: {
                const auto* n = e->as<InListExpression>();
                out_.push_back('(');
                for (uint32_t i = 0; i < n->items.size; ++i) {
                    if (i > 0) {
                        append(", ");
                    }
                    expr(n->items[i], 0);
                }
                out_.push_back(')');
                break;
            }
            case NodeKind::kInPredicate: {
                const auto* n = e->as<InPredicate>();
                if (n->value != nullptr) {
                    expr(n->value, kPrecValue);
                    space();
                }
                if (n->negated) {
                    append("NOT ");
                }
                append("IN ");
                expr(n->value_list, kPrecPrimary);
                break;
            }
            case NodeKind::kLike:
                like(e->as<LikePredicate>());
                break;
            case NodeKind::kLogicalBinary: {
                const auto* n = e->as<LogicalBinaryExpression>();
                const uint8_t prec = precedence(e);
                expr(n->left, prec);
                space();
                append(n->op == LogicalOp::kAnd ? "AND" : "OR");
                space();
                expr(n->right, static_cast<uint8_t>(prec + 1));
                break;
            }
            case NodeKind::kNot: {
                append("NOT ");
                expr(e->as<NotExpression>()->value, kPrecNot);
                break;
            }
            case NodeKind::kExists: {
                append("EXISTS (");
                query(e->as<syntax::ExistsPredicate>()->query);
                out_.push_back(')');
                break;
            }
            case NodeKind::kUnique: {
                append("UNIQUE (");
                query(e->as<UniquePredicate>()->query);
                out_.push_back(')');
                break;
            }
            case NodeKind::kSimpleCase: {
                const auto* n = e->as<SimpleCaseExpression>();
                append("CASE ");
                expr(n->operand, 0);
                when_clauses(n->when_clauses);
                if (n->else_result != nullptr) {
                    append(" ELSE ");
                    expr(n->else_result, 0);
                }
                append(" END");
                break;
            }
            case NodeKind::kSearchedCase: {
                const auto* n = e->as<SearchedCaseExpression>();
                append("CASE");
                when_clauses(n->when_clauses);
                if (n->else_result != nullptr) {
                    append(" ELSE ");
                    expr(n->else_result, 0);
                }
                append(" END");
                break;
            }
            case NodeKind::kCast: {
                const auto* n = e->as<Cast>();
                if (n->try_cast && !dialect_.try_cast) {
                    throw std::invalid_argument(std::string("dialect ") +
                                                std::string(dialect_.name) +
                                                " does not support TRY_CAST");
                }
                append(n->try_cast ? "TRY_CAST(" : "CAST(");
                expr(n->expression, 0);
                append(" AS ");
                type(n->type);
                out_.push_back(')');
                break;
            }
            case NodeKind::kFunctionCall:
                function_call(e->as<FunctionCall>());
                break;
            case NodeKind::kMethodCall: {
                const auto* n = e->as<MethodCall>();
                const bool postfix_receiver = is_chained_postfix_receiver(n->receiver);
                if (!postfix_receiver) {
                    out_.push_back('(');
                }
                expr(n->receiver, 0);
                append(postfix_receiver ? "." : ").");
                name_part(n->method);
                out_.push_back('(');
                call_arguments(n->args);
                out_.push_back(')');
                break;
            }
            case NodeKind::kStaticMethodCall: {
                const auto* n = e->as<StaticMethodCall>();
                name_parts(n->type_name);
                append("::");
                name_part(n->method);
                out_.push_back('(');
                call_arguments(n->args);
                out_.push_back(')');
                break;
            }
            case NodeKind::kMeasure: {
                const auto* n = e->as<MeasureExpression>();
                name_part(n->name);
                if (n->window != nullptr) {
                    append(" OVER (");
                    window_contents(n->window);
                    out_.push_back(')');
                } else {
                    append(" OVER ");
                    name_part(n->window_ref);
                }
                break;
            }
            case NodeKind::kSubscript: {
                const auto* n = e->as<SubscriptExpression>();
                expr(n->base, kPrecPostfix);
                out_.push_back('[');
                expr(n->index, 0);
                out_.push_back(']');
                break;
            }
            case NodeKind::kLambda: {
                const auto* n = e->as<LambdaExpression>();
                if (n->parameters.size == 1 && !n->parameters[0].quoted) {
                    name_part(n->parameters[0]);
                } else {
                    out_.push_back('(');
                    name_list(n->parameters);
                    out_.push_back(')');
                }
                append(" -> ");
                expr(n->body, 0);
                break;
            }
            case NodeKind::kRow: {
                const auto* n = e->as<Row>();
                append("ROW(");
                for (uint32_t i = 0; i < n->items.size; ++i) {
                    if (i > 0) {
                        append(", ");
                    }
                    expr(n->items[i], 0);
                }
                out_.push_back(')');
                break;
            }
            case NodeKind::kArrayConstructor: {
                const auto* n = e->as<ArrayConstructor>();
                append("ARRAY[");
                for (uint32_t i = 0; i < n->items.size; ++i) {
                    if (i > 0) {
                        append(", ");
                    }
                    expr(n->items[i], 0);
                }
                out_.push_back(']');
                break;
            }
            case NodeKind::kSubqueryExpression: {
                out_.push_back('(');
                query(e->as<SubqueryExpression>()->query);
                out_.push_back(')');
                break;
            }
            case NodeKind::kParameter:
                out_.push_back('?');
                break;
            case NodeKind::kBooleanTest: {
                const auto* n = e->as<BooleanTestPredicate>();
                if (n->value != nullptr) {
                    expr(n->value, kPrecValue);
                    space();
                }
                append("IS ");
                if (n->negated) {
                    append("NOT ");
                }
                switch (n->test) {
                    case BooleanTestType::kTrue:
                        append("TRUE");
                        break;
                    case BooleanTestType::kFalse:
                        append("FALSE");
                        break;
                    case BooleanTestType::kUnknown:
                        append("UNKNOWN");
                        break;
                }
                break;
            }
            case NodeKind::kTrim: {
                const auto* n = e->as<TrimExpression>();
                append("TRIM(");
                if (n->chars != nullptr || n->spec != TrimSpec::kBoth) {
                    switch (n->spec) {
                        case TrimSpec::kBoth:
                            append("BOTH ");
                            break;
                        case TrimSpec::kLeading:
                            append("LEADING ");
                            break;
                        case TrimSpec::kTrailing:
                            append("TRAILING ");
                            break;
                    }
                    if (n->chars != nullptr) {
                        expr(n->chars, 0);
                        space();
                    }
                    append("FROM ");
                }
                expr(n->source, 0);
                out_.push_back(')');
                break;
            }
            case NodeKind::kSubstring: {
                const auto* n = e->as<SubstringExpression>();
                append("SUBSTRING(");
                expr(n->value, 0);
                append(" FROM ");
                expr(n->start, 0);
                if (n->length != nullptr) {
                    append(" FOR ");
                    expr(n->length, 0);
                }
                out_.push_back(')');
                break;
            }
            case NodeKind::kPosition: {
                const auto* n = e->as<PositionExpression>();
                append("POSITION(");
                expr(n->needle, 0);
                append(" IN ");
                expr(n->haystack, 0);
                out_.push_back(')');
                break;
            }
            case NodeKind::kOverlay: {
                const auto* n = e->as<OverlayExpression>();
                append("OVERLAY(");
                expr(n->value, 0);
                append(" PLACING ");
                expr(n->replacement, 0);
                append(" FROM ");
                expr(n->start, 0);
                if (n->length != nullptr) {
                    append(" FOR ");
                    expr(n->length, 0);
                }
                out_.push_back(')');
                break;
            }
            case NodeKind::kAtTimeZone: {
                const auto* n = e->as<AtTimeZone>();
                expr(n->value, kPrecPostfix);
                if (n->local) {
                    append(" AT LOCAL");
                } else {
                    append(" AT TIME ZONE ");
                    expr(n->zone, kPrecPrimary);
                }
                break;
            }
            case NodeKind::kQuantifiedComparison: {
                const auto* n = e->as<QuantifiedComparisonExpression>();
                if (n->value != nullptr) {
                    expr(n->value, kPrecValue);
                    space();
                }
                append(comparison_op_symbol(n->op));
                space();
                switch (n->quantifier) {
                    case Quantifier::kAny:
                        append("ANY");
                        break;
                    case Quantifier::kSome:
                        append("SOME");
                        break;
                    case Quantifier::kAll:
                        append("ALL");
                        break;
                }
                append(" (");
                query(n->subquery);
                out_.push_back(')');
                break;
            }
            case NodeKind::kMatchPredicate: {
                const auto* n = e->as<MatchPredicate>();
                if (n->value != nullptr) {
                    expr(n->value, kPrecValue);
                    space();
                }
                append("MATCH ");
                if (n->unique) {
                    append("UNIQUE ");
                }
                switch (n->match_type) {
                    case MatchType::kSimple:
                        append("SIMPLE ");
                        break;
                    case MatchType::kPartial:
                        append("PARTIAL ");
                        break;
                    case MatchType::kFull:
                        append("FULL ");
                        break;
                    case MatchType::kUnspecified:
                        break;
                }
                out_.push_back('(');
                query(n->subquery);
                out_.push_back(')');
                break;
            }
            case NodeKind::kGroupingOperation: {
                const auto* n = e->as<GroupingOperation>();
                append("GROUPING(");
                for (uint32_t i = 0; i < n->args.size; ++i) {
                    if (i > 0) {
                        append(", ");
                    }
                    expr(n->args[i], 0);
                }
                out_.push_back(')');
                break;
            }
            case NodeKind::kGroupingAuto:
                append("AUTO");
                break;
            case NodeKind::kListagg:
                listagg(e->as<ListaggExpression>());
                break;
            default:
                append("<?>");
                break;
        }
    }

    // Relations.

    void json_table_column(const JsonTableColumn* n) {
        if (n->column_kind == JsonTableColumnKind::kNested) {
            append("NESTED PATH ");
            append(n->path);
            if (n->has_path_name) {
                append(" AS ");
                name_part(n->path_name);
            }
            append(" COLUMNS (");
            for (uint32_t i = 0; i < n->columns.size; ++i) {
                if (i > 0)
                    append(", ");
                json_table_column(n->columns[i]);
            }
            out_.push_back(')');
            return;
        }
        name_part(n->name);
        if (n->column_kind == JsonTableColumnKind::kOrdinality) {
            append(" FOR ORDINALITY");
            return;
        }
        space();
        type(n->type);
        if (n->explicit_format) {
            space();
            json_representation(n->format);
        }
        if (n->column_kind == JsonTableColumnKind::kExists)
            append(" EXISTS");
        if (n->has_path) {
            append(" PATH ");
            append(n->path);
        }
        if (n->column_kind == JsonTableColumnKind::kExists) {
            if (n->has_exists_error) {
                switch (n->exists_error) {
                    case JsonExistsBehavior::kTrue:
                        append(" TRUE ON ERROR");
                        break;
                    case JsonExistsBehavior::kFalse:
                        append(" FALSE ON ERROR");
                        break;
                    case JsonExistsBehavior::kUnknown:
                        append(" UNKNOWN ON ERROR");
                        break;
                    case JsonExistsBehavior::kError:
                        append(" ERROR ON ERROR");
                        break;
                }
            }
            return;
        }
        if (n->has_wrapper) {
            switch (n->wrapper) {
                case JsonWrapperBehavior::kWithout:
                    append(" WITHOUT ARRAY WRAPPER");
                    break;
                case JsonWrapperBehavior::kConditional:
                    append(" CONDITIONAL ARRAY WRAPPER");
                    break;
                case JsonWrapperBehavior::kUnconditional:
                    append(" UNCONDITIONAL ARRAY WRAPPER");
                    break;
            }
        }
        if (n->has_quotes) {
            append(n->quotes == JsonQuotesBehavior::kKeep ? " KEEP QUOTES" : " OMIT QUOTES");
            if (n->quotes_on_scalar_text)
                append(" ON SCALAR TEXT_STRING");
        }
        if (n->empty_query_behavior == JsonQueryBehavior::kEmptyArray ||
            n->empty_query_behavior == JsonQueryBehavior::kEmptyObject) {
            space();
            json_query_behavior(n->empty_query_behavior);
            append(" ON EMPTY");
        } else if (n->empty_behavior != JsonValueBehavior::kNull || n->empty_default != nullptr) {
            space();
            json_value_behavior(n->empty_behavior, n->empty_default);
            append(" ON EMPTY");
        }
        if (n->error_query_behavior == JsonQueryBehavior::kEmptyArray ||
            n->error_query_behavior == JsonQueryBehavior::kEmptyObject) {
            space();
            json_query_behavior(n->error_query_behavior);
            append(" ON ERROR");
        } else if (n->error_behavior != JsonValueBehavior::kNull || n->error_default != nullptr) {
            space();
            json_value_behavior(n->error_behavior, n->error_default);
            append(" ON ERROR");
        }
    }

    void table_function_argument(const TableFunctionArgument* n) {
        if (n->has_name) {
            name_part(n->name);
            append(" => ");
        }
        if (n->argument_kind == TableFunctionArgumentKind::kDescriptor) {
            append("DESCRIPTOR(");
            for (uint32_t i = 0; i < n->descriptor_names.size; ++i) {
                if (i > 0)
                    append(", ");
                name_part(n->descriptor_names[i]);
                if (n->descriptor_types[i] != nullptr) {
                    space();
                    type(n->descriptor_types[i]);
                }
            }
            out_.push_back(')');
            return;
        }
        if (n->argument_kind == TableFunctionArgumentKind::kScalar) {
            expr(n->expression, 0);
            return;
        }
        append("TABLE(");
        if (n->table->kind == NodeKind::kTableSubquery) {
            query(n->table->as<TableSubquery>()->query);
        } else {
            relation(n->table);
        }
        out_.push_back(')');
        if (n->has_alias) {
            append(" AS ");
            name_part(n->alias);
            if (!n->column_aliases.empty()) {
                append(" (");
                name_list(n->column_aliases);
                out_.push_back(')');
            }
        }
        if (n->has_partition_by) {
            append(" PARTITION BY (");
            expression_list(n->partition_by);
            out_.push_back(')');
        }
        if (n->has_empty_option) {
            append(n->prune_when_empty ? " PRUNE WHEN EMPTY" : " KEEP WHEN EMPTY");
        }
        if (!n->order_by.empty()) {
            append(" ORDER BY (");
            sort_list(n->order_by);
            out_.push_back(')');
        }
    }

    // Prints a relation in a position where the grammar requires a primary.
    // A join is the only relation node whose own rendering needs wrapping.
    void relation_primary(const Node* r) {
        const bool parens = r->kind == NodeKind::kJoin;
        if (parens) {
            out_.push_back('(');
        }
        relation(r);
        if (parens) {
            out_.push_back(')');
        }
    }

    void relation(const Node* r) {
        switch (r->kind) {
            case NodeKind::kTable: {
                const auto* n = r->as<Table>();
                name_parts(n->name);
                if (n->query_period != nullptr) {
                    append(n->query_period->range_type == QueryRangeType::kTimestamp
                               ? " FOR TIMESTAMP AS OF "
                               : " FOR VERSION AS OF ");
                    expr(n->query_period->end, 0);
                }
                break;
            }
            case NodeKind::kAliasedRelation: {
                const auto* n = r->as<AliasedRelation>();
                relation_primary(n->relation);
                append(" AS ");
                name_part(n->alias);
                if (!n->column_aliases.empty()) {
                    append(" (");
                    name_list(n->column_aliases);
                    out_.push_back(')');
                }
                break;
            }
            case NodeKind::kJoin: {
                const auto* n = r->as<Join>();
                relation(n->left);
                if (n->natural) {
                    append(" NATURAL");
                }
                switch (n->join_type) {
                    case JoinType::kInner:
                        append(" INNER JOIN ");
                        break;
                    case JoinType::kLeft:
                        append(" LEFT JOIN ");
                        break;
                    case JoinType::kRight:
                        append(" RIGHT JOIN ");
                        break;
                    case JoinType::kFull:
                        append(" FULL JOIN ");
                        break;
                    case JoinType::kCross:
                        append(" CROSS JOIN ");
                        break;
                }
                relation_primary(n->right);
                if (n->on != nullptr) {
                    append(" ON ");
                    expr(n->on, 0);
                } else if (!n->using_columns.empty()) {
                    append(" USING (");
                    name_list(n->using_columns);
                    out_.push_back(')');
                }
                break;
            }
            case NodeKind::kLateral: {
                append("LATERAL (");
                query(r->as<Lateral>()->query);
                out_.push_back(')');
                break;
            }
            case NodeKind::kLateralView: {
                const auto* n = r->as<LateralView>();
                relation_primary(n->relation);
                append(n->outer ? " LATERAL VIEW OUTER " : " LATERAL VIEW ");
                expr(n->function, 0);
                if (n->has_table_alias) {
                    space();
                    name_part(n->table_alias);
                }
                append(" AS ");
                name_list(n->column_aliases);
                break;
            }
            case NodeKind::kNearest: {
                const auto* n = r->as<Nearest>();
                append("NEAREST (FROM ");
                relation(n->relation);
                if (n->where != nullptr) {
                    append(" WHERE ");
                    expr(n->where, 0);
                }
                append(" MATCH ");
                expr(n->match, 0);
                out_.push_back(')');
                break;
            }
            case NodeKind::kTableSubquery: {
                out_.push_back('(');
                query(r->as<TableSubquery>()->query);
                out_.push_back(')');
                break;
            }
            case NodeKind::kTableSample: {
                const auto* n = r->as<TableSample>();
                relation_primary(n->relation);
                append(n->sample_type == SampleType::kBernoulli ? " TABLESAMPLE BERNOULLI ("
                                                                : " TABLESAMPLE SYSTEM (");
                expr(n->percentage, 0);
                out_.push_back(')');
                break;
            }
            case NodeKind::kUnnest: {
                const auto* n = r->as<Unnest>();
                append("UNNEST(");
                for (uint32_t i = 0; i < n->expressions.size; ++i) {
                    if (i > 0) {
                        append(", ");
                    }
                    expr(n->expressions[i], 0);
                }
                out_.push_back(')');
                if (n->with_ordinality) {
                    append(" WITH ORDINALITY");
                }
                break;
            }
            case NodeKind::kMatchRecognize: {
                const auto* n = r->as<MatchRecognize>();
                relation_primary(n->input);
                append(" MATCH_RECOGNIZE (");
                bool has_contents = false;
                if (!n->partition_by.empty()) {
                    append("PARTITION BY ");
                    expression_list(n->partition_by);
                    has_contents = true;
                }
                if (!n->order_by.empty()) {
                    if (has_contents)
                        space();
                    append("ORDER BY ");
                    sort_list(n->order_by);
                    has_contents = true;
                }
                pattern_clauses(n);
                out_.push_back(')');
                break;
            }
            case NodeKind::kTableFunction: {
                const auto* n = r->as<TableFunction>();
                append("TABLE(");
                name_parts(n->name);
                out_.push_back('(');
                for (uint32_t i = 0; i < n->arguments.size; ++i) {
                    if (i > 0)
                        append(", ");
                    table_function_argument(n->arguments[i]);
                }
                if (!n->copartitions.empty()) {
                    append(" COPARTITION ");
                    for (uint32_t i = 0; i < n->copartitions.size; ++i) {
                        if (i > 0)
                            append(", ");
                        out_.push_back('(');
                        for (uint32_t j = 0; j < n->copartitions[i].size; ++j) {
                            if (j > 0)
                                append(", ");
                            name_parts(n->copartitions[i][j].parts);
                        }
                        out_.push_back(')');
                    }
                }
                append("))");
                if (n->with_ordinality)
                    append(" WITH ORDINALITY");
                break;
            }
            case NodeKind::kJsonTable: {
                const auto* n = r->as<JsonTable>();
                append("JSON_TABLE(");
                json_path(n->invocation);
                append(", COLUMNS (");
                for (uint32_t i = 0; i < n->columns.size; ++i) {
                    if (i > 0)
                        append(", ");
                    json_table_column(n->columns[i]);
                }
                out_.push_back(')');
                if (n->has_plan) {
                    if (n->plan_default) {
                        append(" PLAN DEFAULT");
                        if (!n->plan.empty()) {
                            append(" (");
                            append(n->plan);
                            out_.push_back(')');
                        }
                    } else {
                        append(" PLAN (");
                        append(n->plan);
                        out_.push_back(')');
                    }
                }
                if (n->error_on_error)
                    append(" ERROR ON ERROR");
                if (n->empty_on_error)
                    append(" EMPTY ON ERROR");
                out_.push_back(')');
                break;
            }
            case NodeKind::kValues: {
                // VALUES is not a relation primary; in FROM position it must
                // be enclosed in parens (parsed back as a table subquery).
                append("(VALUES ");
                const auto* n = r->as<Values>();
                for (uint32_t i = 0; i < n->rows.size; ++i) {
                    if (i > 0) {
                        append(", ");
                    }
                    expr(n->rows[i], 0);
                }
                out_.push_back(')');
                break;
            }
            default:
                append("<?>");
                break;
        }
    }

    // Queries and statements.

    // The body of a Query node, or one operand of a set operation.
    void query_body(const Node* body) {
        switch (body->kind) {
            case NodeKind::kQuery:
                // Only reachable via explicit parens in the source; keep them.
                out_.push_back('(');
                query(body->as<Query>());
                out_.push_back(')');
                break;
            case NodeKind::kTable:
                // The TABLE command form, not a relation.
                append("TABLE ");
                name_parts(body->as<Table>()->name);
                break;
            case NodeKind::kValues: {
                const auto* n = body->as<Values>();
                append("VALUES ");
                for (uint32_t i = 0; i < n->rows.size; ++i) {
                    if (i > 0) {
                        append(", ");
                    }
                    expr(n->rows[i], 0);
                }
                break;
            }
            default:
                visit(body);
                break;
        }
    }

    void set_operand(const Node* child, bool right_side, SetOp parent_op) {
        bool parens = false;
        if (child->kind == NodeKind::kSetOperation) {
            // INTERSECT binds tighter than UNION/EXCEPT; restore the parens
            // needed to keep the exact tree shape after a re-parse.
            const int child_prec = child->as<SetOperation>()->op == SetOp::kIntersect ? 2 : 1;
            const int parent_prec = parent_op == SetOp::kIntersect ? 2 : 1;
            parens = right_side ? (child_prec <= parent_prec) : (child_prec < parent_prec);
        }
        if (parens) {
            out_.push_back('(');
        }
        query_body(child);
        if (parens) {
            out_.push_back(')');
        }
    }

    void query_extension(const QueryExtension* extension) {
        if (extension->kind == NodeKind::kSessionProperty) {
            const auto* property = extension->as<SessionProperty>();
            name_parts(property->name);
            append(" = ");
            expr(property->value, 0);
            return;
        }
        const auto* function = extension->as<InlineFunction>();
        append("FUNCTION ");
        name_parts(function->name);
        out_.push_back('(');
        for (uint32_t i = 0; i < function->parameters.size; ++i) {
            if (i > 0)
                append(", ");
            const InlineFunctionParameter& parameter = function->parameters[i];
            if (parameter.has_name) {
                name_part(parameter.name);
                space();
            }
            type(parameter.type);
        }
        append(") RETURNS ");
        type(function->return_type);
        if (function->has_language) {
            append(" LANGUAGE ");
            name_part(function->language);
        }
        if (function->deterministic >= 0) {
            append(function->deterministic == 0 ? " NOT DETERMINISTIC" : " DETERMINISTIC");
        }
        if (function->null_input == NullInputBehavior::kReturnsNull) {
            append(" RETURNS NULL ON NULL INPUT");
        } else if (function->null_input == NullInputBehavior::kCalled) {
            append(" CALLED ON NULL INPUT");
        }
        if (function->security == FunctionSecurity::kDefiner) {
            append(" SECURITY DEFINER");
        } else if (function->security == FunctionSecurity::kInvoker) {
            append(" SECURITY INVOKER");
        }
        if (function->has_comment) {
            append(" COMMENT ");
            append(function->comment);
        }
        if (!function->properties.empty()) {
            append(" WITH (");
            for (uint32_t i = 0; i < function->properties.size; ++i) {
                if (i > 0)
                    append(", ");
                const InlineFunctionProperty& property = function->properties[i];
                name_parts(property.name);
                append(" = ");
                expr(property.value, 0);
            }
            out_.push_back(')');
        }
        append(" RETURN ");
        expr(function->return_expression, 0);
    }

    void query(const Query* n) {
        if (!n->extensions.empty()) {
            bool printed_group = false;
            for (const NodeKind kind : {NodeKind::kSessionProperty, NodeKind::kInlineFunction}) {
                bool first = true;
                for (QueryExtension* extension : n->extensions) {
                    if (extension->kind != kind)
                        continue;
                    if (first) {
                        if (printed_group)
                            space();
                        append("WITH ");
                        if (kind == NodeKind::kSessionProperty) {
                            append("SESSION ");
                        }
                    } else {
                        append(", ");
                    }
                    query_extension(extension);
                    first = false;
                    printed_group = true;
                }
            }
            if (printed_group)
                space();
        }
        if (n->with != nullptr) {
            with(n->with);
            space();
        }
        query_body(n->body);
        if (!n->order_by.empty()) {
            append(" ORDER BY ");
            sort_list(n->order_by);
        }
        if (n->offset != nullptr) {
            append(" OFFSET ");
            expr(n->offset, 0);
            append(" ROWS");
        }
        if (n->limit != nullptr) {
            append(" LIMIT ");
            expr(n->limit, 0);
        }
        if (n->fetch_first != nullptr || n->fetch_with_ties) {
            append(" FETCH FIRST ");
            if (n->fetch_first != nullptr) {
                expr(n->fetch_first, 0);
                space();
            }
            append("ROWS ");
            append(n->fetch_with_ties ? "WITH TIES" : "ONLY");
        }
    }

    void with(const With* n) {
        append("WITH ");
        if (n->recursive) {
            append("RECURSIVE ");
        }
        for (uint32_t i = 0; i < n->queries.size; ++i) {
            if (i > 0) {
                append(", ");
            }
            const WithQuery* wq = n->queries[i];
            name_part(wq->name);
            if (!wq->column_aliases.empty()) {
                append(" (");
                name_list(wq->column_aliases);
                out_.push_back(')');
            }
            append(" AS (");
            query(wq->query);
            out_.push_back(')');
        }
    }

    void query_specification(const QuerySpecification* n) {
        append("SELECT ");
        if (n->distinct) {
            append("DISTINCT ");
        }
        for (uint32_t i = 0; i < n->select_items.size; ++i) {
            if (i > 0) {
                append(", ");
            }
            visit(n->select_items[i]);
        }
        if (!n->from.empty()) {
            append(" FROM ");
            for (uint32_t i = 0; i < n->from.size; ++i) {
                if (i > 0) {
                    append(", ");
                }
                relation(n->from[i]);
            }
        }
        if (n->where != nullptr) {
            append(" WHERE ");
            expr(n->where, 0);
        }
        if (!n->group_by.empty()) {
            append(" GROUP BY ");
            if (n->group_by_distinct) {
                append("DISTINCT ");
            }
            for (uint32_t i = 0; i < n->group_by.size; ++i) {
                if (i > 0) {
                    append(", ");
                }
                expr(n->group_by[i], 0);
            }
        }
        if (n->having != nullptr) {
            append(" HAVING ");
            expr(n->having, 0);
        }
        if (!n->window_definitions.empty()) {
            append(" WINDOW ");
            for (uint32_t i = 0; i < n->window_definitions.size; ++i) {
                if (i > 0) {
                    append(", ");
                }
                const WindowDefinition* def = n->window_definitions[i];
                name_part(def->name);
                append(" AS (");
                window_contents(def->window);
                out_.push_back(')');
            }
        }
    }

    void visit(const Node* node) {
        switch (node->kind) {
            case NodeKind::kSingleColumn: {
                const auto* n = node->as<syntax::SingleColumn>();
                expr(n->expression, 0);
                if (n->has_alias) {
                    append(" AS ");
                    name_part(n->alias);
                }
                if (!n->column_aliases.empty()) {
                    append(" AS (");
                    name_list(n->column_aliases);
                    out_.push_back(')');
                }
                break;
            }
            case NodeKind::kAllColumns: {
                const auto* n = node->as<AllColumns>();
                if (n->target != nullptr) {
                    out_.push_back('(');
                    expr(n->target, 0);
                    append(").*");
                } else if (n->prefix.empty()) {
                    out_.push_back('*');
                } else {
                    name_parts(n->prefix);
                    append(".*");
                }
                if (!n->aliases.empty()) {
                    append(" AS (");
                    name_list(n->aliases);
                    out_.push_back(')');
                }
                break;
            }
            case NodeKind::kTable:
            case NodeKind::kAliasedRelation:
            case NodeKind::kJoin:
            case NodeKind::kLateral:
            case NodeKind::kNearest:
            case NodeKind::kTableSubquery:
            case NodeKind::kTableSample:
            case NodeKind::kUnnest:
            case NodeKind::kMatchRecognize:
            case NodeKind::kTableFunction:
            case NodeKind::kJsonTable:
                relation(node);
                break;
            case NodeKind::kValues: {
                const auto* n = node->as<Values>();
                append("VALUES ");
                for (uint32_t i = 0; i < n->rows.size; ++i) {
                    if (i > 0) {
                        append(", ");
                    }
                    expr(n->rows[i], 0);
                }
                break;
            }
            case NodeKind::kSortItem:
                sort_item(node->as<SortItem>());
                break;
            case NodeKind::kWindowDefinition: {
                const auto* n = node->as<WindowDefinition>();
                name_part(n->name);
                append(" AS (");
                window_contents(n->window);
                out_.push_back(')');
                break;
            }
            case NodeKind::kWithQuery: {
                const auto* n = node->as<WithQuery>();
                name_part(n->name);
                if (!n->column_aliases.empty()) {
                    append(" (");
                    name_list(n->column_aliases);
                    out_.push_back(')');
                }
                append(" AS (");
                query(n->query);
                out_.push_back(')');
                break;
            }
            case NodeKind::kWith:
                with(node->as<With>());
                break;
            case NodeKind::kQuerySpecification:
                query_specification(node->as<QuerySpecification>());
                break;
            case NodeKind::kSetOperation: {
                const auto* n = node->as<SetOperation>();
                set_operand(n->left, false, n->op);
                space();
                switch (n->op) {
                    case SetOp::kUnion:
                        append("UNION");
                        break;
                    case SetOp::kIntersect:
                        append("INTERSECT");
                        break;
                    case SetOp::kExcept:
                        append("EXCEPT");
                        break;
                }
                if (n->all) {
                    append(" ALL");
                }
                if (n->corresponding) {
                    append(" CORRESPONDING");
                    if (!n->corresponding_by.empty()) {
                        append(" BY (");
                        name_list(n->corresponding_by);
                        out_.push_back(')');
                    }
                }
                space();
                set_operand(n->right, true, n->op);
                break;
            }
            case NodeKind::kQuery:
                query(node->as<Query>());
                break;
            case NodeKind::kScript: {
                const auto* n = node->as<Script>();
                for (uint32_t i = 0; i < n->statements.size; ++i) {
                    if (i > 0) {
                        append(";\n");
                    }
                    visit(n->statements[i]);
                }
                break;
            }
            case NodeKind::kCreateTableAs: {
                const auto* n = node->as<CreateTableAs>();
                append("CREATE TABLE ");
                if (n->if_not_exists) {
                    append("IF NOT EXISTS ");
                }
                name_parts(n->name);
                append(" AS ");
                query(n->query);
                break;
            }
            case NodeKind::kShow: {
                const auto* n = node->as<ShowStatement>();
                append(n->show_kind == ShowKind::kPartitions ? "SHOW PARTITIONS "
                                                             : "SHOW CREATE TABLE ");
                name_parts(n->name);
                break;
            }
            case NodeKind::kExplain: {
                const auto* n = node->as<Explain>();
                append("EXPLAIN ");
                if (n->analyze) {
                    append("ANALYZE ");
                }
                if (n->verbose) {
                    append("VERBOSE ");
                }
                if (!n->options.empty()) {
                    out_.push_back('(');
                    for (uint32_t i = 0; i < n->options.size; ++i) {
                        if (i > 0) {
                            append(", ");
                        }
                        name_part(n->options[i].name);
                        space();
                        name_part(n->options[i].value);
                    }
                    append(") ");
                }
                visit(n->statement);
                break;
            }
            case NodeKind::kWhenClause: {
                const auto* n = node->as<WhenClause>();
                append("WHEN ");
                expr(n->when, 0);
                append(" THEN ");
                expr(n->result, 0);
                break;
            }
            case NodeKind::kWindow:
                out_.push_back('(');
                window_contents(node->as<Window>());
                out_.push_back(')');
                break;
            case NodeKind::kWindowFrame:
                frame(node->as<WindowFrame>());
                break;
            case NodeKind::kTypeName:
                type(node->as<TypeName>());
                break;
            default:
                expr(static_cast<const Expression*>(node), 0);
                break;
        }
    }

    std::string out_;
    const dialect::Dialect& dialect_;
};

} // namespace

std::string print(const syntax::Node* node, const dialect::Dialect& dialect) {
    Printer printer(dialect);
    return printer.run(node);
}

std::string print_name(const syntax::NamePart& name, const dialect::Dialect& dialect) {
    Printer printer(dialect);
    return printer.run_name(name);
}

} // namespace pl::prism::printer
