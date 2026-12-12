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

#pragma once

#include <cstdint>
#include <string_view>

namespace pl::prism::syntax {

struct SourceLocation {
    uint32_t offset = 0;
    uint32_t line = 1;
    uint32_t column = 1;
};

// A list of AST elements stored contiguously in the arena. Trivially
// copyable; the backing array is owned by the arena.
template <typename T> struct AstList {
    T* data = nullptr;
    uint32_t size = 0;

    [[nodiscard]] bool empty() const { return size == 0; }
    [[nodiscard]] T* begin() const { return data; }
    [[nodiscard]] T* end() const { return data + size; }
    [[nodiscard]] T& operator[](uint32_t i) const { return data[i]; }
};

// A (possibly quoted) name fragment, e.g. one part of a.b.c. For quoted
// parts, text holds the raw source text including the quotes.
struct NamePart {
    std::string_view text;
    bool quoted = false;
};

struct QualifiedName {
    AstList<NamePart> parts;
};

enum class NodeKind : uint16_t {
    // Expressions
    kIdentifier,
    kDereference,
    kNumberLiteral,
    kStringLiteral,
    kBooleanLiteral,
    kNullLiteral,
    kIntervalLiteral,
    kTypedLiteral,
    kCurrentDateTime,
    kExtract,
    kNormalize,
    kJson,
    kJsonValueExpression,
    kJsonPathInvocation,
    kJsonPathParameter,
    kJsonMember,
    kArithmeticBinary,
    kArithmeticUnary,
    kComparison,
    kIsNull,
    kBetween,
    kInPredicate,
    kInList,
    kLike,
    kLogicalBinary,
    kNot,
    kExists,
    kUnique,
    kSimpleCase,
    kSearchedCase,
    kWhenClause,
    kCast,
    kFunctionCall,
    kCallArgument,
    kMethodCall,
    kStaticMethodCall,
    kWindow,
    kWindowFrame,
    kSubscript,
    kLambda,
    kRow,
    kArrayConstructor,
    kSubqueryExpression,
    kTypeName,
    kParameter,
    kBooleanTest,
    kTrim,
    kSubstring,
    kPosition,
    kOverlay,
    kAtTimeZone,
    kQuantifiedComparison,
    kGroupingOperation,
    kListagg,
    kMeasure,
    kMatchPredicate,
    kGroupingAuto,
    // Select items
    kSingleColumn,
    kAllColumns,
    // Relations
    kTable,
    kAliasedRelation,
    kJoin,
    kLateral,
    kLateralView,
    kNearest,
    kTableSubquery,
    kTableSample,
    kUnnest,
    kValues,
    kQueryPeriod,
    kTableFunction,
    kTableFunctionArgument,
    kJsonTable,
    kJsonTableColumn,
    kMatchRecognize,
    kMeasureDefinition,
    kSubsetDefinition,
    kVariableDefinition,
    // Query nodes
    kQuery,
    kQuerySpecification,
    kSetOperation,
    kWith,
    kWithQuery,
    kSessionProperty,
    kInlineFunction,
    kSortItem,
    kWindowDefinition,
    // Statements
    kExplain,
    kCreateTableAs,
    kShow,
    kScript,
};

enum class ArithmeticOp : uint8_t {
    kAdd,
    kSubtract,
    kMultiply,
    kDivide,
    kModulus,
    kConcatenate,
    kBitwiseOr,
    kBitwiseXor,
    kBitwiseAnd,
};

enum class ComparisonOp : uint8_t {
    kEqual,
    kNotEqual,
    kLessThan,
    kGreaterThan,
    kLessThanOrEqual,
    kGreaterThanOrEqual,
    kIsDistinctFrom,
};

enum class LogicalOp : uint8_t { kAnd, kOr };

enum class JoinType : uint8_t { kInner, kLeft, kRight, kFull, kCross };

enum class SetOp : uint8_t { kUnion, kIntersect, kExcept };

enum class Ordering : uint8_t { kUnspecified, kAsc, kDesc };

enum class NullOrdering : uint8_t { kUnspecified, kFirst, kLast };

enum class FrameType : uint8_t { kRows, kRange, kGroups };

enum class FrameBoundType : uint8_t {
    kUnboundedPreceding,
    kPreceding,
    kCurrentRow,
    kFollowing,
    kUnboundedFollowing,
};

enum class TimeZoneSpec : uint8_t { kNone, kWith, kWithout };

enum class SampleType : uint8_t { kBernoulli, kSystem };

enum class BooleanTestType : uint8_t { kTrue, kFalse, kUnknown };

enum class TrimSpec : uint8_t { kBoth, kLeading, kTrailing };

enum class Quantifier : uint8_t { kAny, kSome, kAll };

enum class BetweenSymmetry : uint8_t { kAsymmetric, kSymmetric };

enum class MatchType : uint8_t { kUnspecified, kSimple, kPartial, kFull };

enum class CurrentDateTimeKind : uint8_t {
    kCurrentDate,
    kCurrentTime,
    kCurrentTimestamp,
    kLocalTime,
    kLocalTimestamp,
    kCurrentUser,
    kCurrentRole,
    kCurrentCatalog,

    kCurrentSchema,
    kCurrentPath,
};

enum class ExtractField : uint8_t {
    kYear,
    kQuarter,
    kMonth,
    kWeek,
    kDay,
    kDayOfMonth,
    kDayOfWeek,
    kDow,
    kDayOfYear,
    kDoy,
    kYearOfWeek,
    kYow,
    kHour,
    kMinute,
    kSecond,
    kTimezoneMinute,
    kTimezoneHour,
};

enum class NormalForm : uint8_t { kNfc, kNfd, kNfkc, kNfkd };
enum class NullTreatment : uint8_t { kNone, kIgnore, kRespect };
enum class ProcessingMode : uint8_t { kNone, kRunning, kFinal };
enum class QueryRangeType : uint8_t { kTimestamp, kVersion };
enum class NullInputBehavior : uint8_t { kUnspecified, kReturnsNull, kCalled };
enum class FunctionSecurity : uint8_t { kUnspecified, kDefiner, kInvoker };

enum class JsonFunctionKind : uint8_t { kConstructor, kExists, kValue, kQuery, kObject, kArray };
enum class JsonFormat : uint8_t { kJson, kUtf8, kUtf16, kUtf32 };
enum class JsonExistsBehavior : uint8_t { kFalse, kTrue, kUnknown, kError };
enum class JsonValueBehavior : uint8_t { kNull, kError, kDefault };
enum class JsonQueryBehavior : uint8_t { kNull, kError, kEmptyArray, kEmptyObject };
enum class JsonWrapperBehavior : uint8_t { kWithout, kConditional, kUnconditional };
enum class JsonQuotesBehavior : uint8_t { kKeep, kOmit };
enum class TableFunctionArgumentKind : uint8_t { kScalar, kTable, kDescriptor };
enum class JsonTableColumnKind : uint8_t { kRegular, kExists, kOrdinality, kNested };
enum class RowsPerMatch : uint8_t { kUnspecified, kOne, kAll };
enum class EmptyMatchBehavior : uint8_t { kUnspecified, kShow, kOmit, kWithUnmatched };
enum class SkipTo : uint8_t { kNone, kNextRow, kPastLastRow, kFirst, kLast, kVariable };

enum class OverflowBehavior : uint8_t { kUnspecified, kError, kTruncate };

enum class OverflowCount : uint8_t { kUnspecified, kWith, kWithout };

struct Query;
struct SortItem;
struct Window;
struct WindowFrame;
struct TypeName;
struct WhenClause;
struct With;
struct QueryPeriod;
struct TableFunctionArgument;
struct JsonTableColumn;

// All nodes are arena-allocated and trivially destructible: they only hold
// pointers, string_views and AstLists. The arena frees them in bulk.
struct Node {
    NodeKind kind;
    SourceLocation location;

    template <typename T> [[nodiscard]] bool is() const { return kind == T::kKind; }
    template <typename T> [[nodiscard]] T* as() { return static_cast<T*>(this); }
    template <typename T> [[nodiscard]] const T* as() const { return static_cast<const T*>(this); }

protected:
    Node(NodeKind k, SourceLocation loc) : kind(k), location(loc) {}
};

struct Expression : Node {
protected:
    Expression(NodeKind k, SourceLocation loc) : Node(k, loc) {}
};

// Expression nodes.

struct Identifier final : Expression {
    static constexpr NodeKind kKind = NodeKind::kIdentifier;
    std::string_view name;
    bool quoted;

    Identifier(SourceLocation loc, std::string_view n, bool q)
        : Expression(kKind, loc), name(n), quoted(q) {}
};

// base.field, e.g. a.b.c is Dereference(Dereference(a, b), c).
struct DereferenceExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kDereference;
    Expression* base;
    std::string_view field;
    bool field_quoted;

    DereferenceExpression(SourceLocation loc, Expression* b, std::string_view f, bool q)
        : Expression(kKind, loc), base(b), field(f), field_quoted(q) {}
};

struct NumberLiteral final : Expression {
    static constexpr NodeKind kKind = NodeKind::kNumberLiteral;
    std::string_view value; // raw source text

    NumberLiteral(SourceLocation loc, std::string_view v) : Expression(kKind, loc), value(v) {}
};

struct StringLiteral final : Expression {
    static constexpr NodeKind kKind = NodeKind::kStringLiteral;
    std::string_view value; // raw source text, including quotes and any prefix
    char escape;            // UESCAPE character for U&'...' strings, '\0' when absent

    StringLiteral(SourceLocation loc, std::string_view v, char e)
        : Expression(kKind, loc), value(v), escape(e) {}
};

struct BooleanLiteral final : Expression {
    static constexpr NodeKind kKind = NodeKind::kBooleanLiteral;
    bool value;

    BooleanLiteral(SourceLocation loc, bool v) : Expression(kKind, loc), value(v) {}
};

struct NullLiteral final : Expression {
    static constexpr NodeKind kKind = NodeKind::kNullLiteral;

    explicit NullLiteral(SourceLocation loc) : Expression(kKind, loc) {}
};

// INTERVAL [-] ('value' | number) unit [TO unit]
struct IntervalLiteral final : Expression {
    static constexpr NodeKind kKind = NodeKind::kIntervalLiteral;
    bool negative;
    std::string_view value; // raw string or number token text
    std::string_view from_unit;
    std::string_view to_unit; // empty when absent

    IntervalLiteral(SourceLocation loc,
                    bool neg,
                    std::string_view v,
                    std::string_view from,
                    std::string_view to)
        : Expression(kKind, loc), negative(neg), value(v), from_unit(from), to_unit(to) {}
};

// DATE 'x' / TIME 'x' / TIMESTAMP 'x'
struct TypedLiteral final : Expression {
    static constexpr NodeKind kKind = NodeKind::kTypedLiteral;
    std::string_view type_name; // raw keyword text
    std::string_view value;     // raw string token text

    TypedLiteral(SourceLocation loc, std::string_view t, std::string_view v)
        : Expression(kKind, loc), type_name(t), value(v) {}
};

struct CurrentDateTime final : Expression {
    static constexpr NodeKind kKind = NodeKind::kCurrentDateTime;
    CurrentDateTimeKind date_time_kind;
    bool has_precision;
    uint32_t precision;

    CurrentDateTime(SourceLocation loc, CurrentDateTimeKind k, bool hp = false, uint32_t p = 0)
        : Expression(kKind, loc), date_time_kind(k), has_precision(hp), precision(p) {}
};

struct ExtractExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kExtract;
    ExtractField field;
    Expression* value;

    ExtractExpression(SourceLocation loc, ExtractField f, Expression* v)
        : Expression(kKind, loc), field(f), value(v) {}
};

struct NormalizeExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kNormalize;
    Expression* value;
    NormalForm form;
    bool explicit_form;

    NormalizeExpression(SourceLocation loc, Expression* v, NormalForm f, bool ef)
        : Expression(kKind, loc), value(v), form(f), explicit_form(ef) {}
};

struct JsonValueExpression final : Node {
    static constexpr NodeKind kKind = NodeKind::kJsonValueExpression;
    Expression* value;
    JsonFormat format = JsonFormat::kJson;
    bool explicit_format = false;

    JsonValueExpression(SourceLocation loc, Expression* v) : Node(kKind, loc), value(v) {}
};

struct JsonPathParameter final : Node {
    static constexpr NodeKind kKind = NodeKind::kJsonPathParameter;
    JsonValueExpression* value;
    NamePart name;

    JsonPathParameter(SourceLocation loc, JsonValueExpression* v, NamePart n)
        : Node(kKind, loc), value(v), name(n) {}
};

struct JsonPathInvocation final : Node {
    static constexpr NodeKind kKind = NodeKind::kJsonPathInvocation;
    JsonValueExpression* input;
    std::string_view path; // raw string token text
    NamePart path_name;
    bool has_path_name = false;
    AstList<JsonPathParameter*> parameters;

    JsonPathInvocation(SourceLocation loc, JsonValueExpression* i, std::string_view p)
        : Node(kKind, loc), input(i), path(p) {}
};

struct JsonMember final : Node {
    static constexpr NodeKind kKind = NodeKind::kJsonMember;
    Expression* key; // nullptr for JSON_ARRAY elements
    JsonValueExpression* value;

    JsonMember(SourceLocation loc, Expression* k, JsonValueExpression* v)
        : Node(kKind, loc), key(k), value(v) {}
};

struct JsonExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kJson;
    JsonFunctionKind function_kind;
    JsonPathInvocation* invocation = nullptr;
    JsonValueExpression* input = nullptr;
    AstList<JsonMember*> members;
    TypeName* returning = nullptr;
    JsonFormat output_format = JsonFormat::kJson;
    bool has_output_format = false;
    JsonExistsBehavior exists_error = JsonExistsBehavior::kFalse;
    JsonValueBehavior empty_value_behavior = JsonValueBehavior::kNull;
    JsonValueBehavior error_value_behavior = JsonValueBehavior::kNull;
    Expression* empty_default = nullptr;
    Expression* error_default = nullptr;
    JsonQueryBehavior empty_query_behavior = JsonQueryBehavior::kNull;
    JsonQueryBehavior error_query_behavior = JsonQueryBehavior::kNull;
    JsonWrapperBehavior wrapper = JsonWrapperBehavior::kWithout;
    bool explicit_wrapper = false;
    JsonQuotesBehavior quotes = JsonQuotesBehavior::kKeep;
    bool has_quotes = false;
    bool null_on_null = true;
    bool explicit_null_clause = false;
    bool unique_keys = false;
    bool explicit_unique_clause = false;

    JsonExpression(SourceLocation loc, JsonFunctionKind k)
        : Expression(kKind, loc), function_kind(k) {}
};

struct ArithmeticBinaryExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kArithmeticBinary;
    ArithmeticOp op;
    Expression* left;
    Expression* right;

    ArithmeticBinaryExpression(SourceLocation loc, ArithmeticOp o, Expression* l, Expression* r)
        : Expression(kKind, loc), op(o), left(l), right(r) {}
};

struct ArithmeticUnaryExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kArithmeticUnary;
    bool negative;
    Expression* value;

    ArithmeticUnaryExpression(SourceLocation loc, bool neg, Expression* v)
        : Expression(kKind, loc), negative(neg), value(v) {}
};

// The left operand (`left`, `value`) of the predicate nodes may be nullptr:
// that marks a partial predicate, which only appears as the WHEN clause of a
// simple CASE (CASE x WHEN > 5 THEN ...) and is bound to the CASE operand
// during analysis.
struct ComparisonExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kComparison;
    ComparisonOp op;
    Expression* left;
    Expression* right;
    bool negated; // only meaningful for kIsDistinctFrom (IS NOT DISTINCT FROM)

    ComparisonExpression(SourceLocation loc, ComparisonOp o, Expression* l, Expression* r, bool n)
        : Expression(kKind, loc), op(o), left(l), right(r), negated(n) {}
};

struct IsNullPredicate final : Expression {
    static constexpr NodeKind kKind = NodeKind::kIsNull;
    Expression* value;
    bool negated;

    IsNullPredicate(SourceLocation loc, Expression* v, bool n)
        : Expression(kKind, loc), value(v), negated(n) {}
};

struct BetweenPredicate final : Expression {
    static constexpr NodeKind kKind = NodeKind::kBetween;
    Expression* value;
    Expression* min;
    Expression* max;
    bool negated;
    BetweenSymmetry symmetry; // kAsymmetric is the default

    BetweenPredicate(SourceLocation loc,
                     Expression* v,
                     Expression* lo,
                     Expression* hi,
                     bool n,
                     BetweenSymmetry s)
        : Expression(kKind, loc), value(v), min(lo), max(hi), negated(n), symmetry(s) {}
};

struct InListExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kInList;
    AstList<Expression*> items;

    InListExpression(SourceLocation loc, AstList<Expression*> i)
        : Expression(kKind, loc), items(i) {}
};

struct InPredicate final : Expression {
    static constexpr NodeKind kKind = NodeKind::kInPredicate;
    Expression* value;
    Expression* value_list; // InListExpression or SubqueryExpression
    bool negated;

    InPredicate(SourceLocation loc, Expression* v, Expression* vl, bool n)
        : Expression(kKind, loc), value(v), value_list(vl), negated(n) {}
};

enum class LikeOp {
    kLike,
    kILike,
    kRLike,
    kRegexp,
};

struct LikePredicate final : Expression {
    static constexpr NodeKind kKind = NodeKind::kLike;
    Expression* value;
    Expression* pattern;
    Expression* escape; // nullptr when absent; only LIKE/ILIKE accept ESCAPE
    LikeOp op;
    bool negated;

    LikePredicate(SourceLocation loc, Expression* v, Expression* p, Expression* e, LikeOp o, bool n)
        : Expression(kKind, loc), value(v), pattern(p), escape(e), op(o), negated(n) {}
};

struct LogicalBinaryExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kLogicalBinary;
    LogicalOp op;
    Expression* left;
    Expression* right;

    LogicalBinaryExpression(SourceLocation loc, LogicalOp o, Expression* l, Expression* r)
        : Expression(kKind, loc), op(o), left(l), right(r) {}
};

struct NotExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kNot;
    Expression* value;

    NotExpression(SourceLocation loc, Expression* v) : Expression(kKind, loc), value(v) {}
};

struct ExistsPredicate final : Expression {
    static constexpr NodeKind kKind = NodeKind::kExists;
    Query* query;

    ExistsPredicate(SourceLocation loc, Query* q) : Expression(kKind, loc), query(q) {}
};

// UNIQUE (query). NOT UNIQUE is represented as Not(Unique), as in Trino.
struct UniquePredicate final : Expression {
    static constexpr NodeKind kKind = NodeKind::kUnique;
    Query* query;

    UniquePredicate(SourceLocation loc, Query* q) : Expression(kKind, loc), query(q) {}
};

struct WhenClause final : Node {
    static constexpr NodeKind kKind = NodeKind::kWhenClause;
    Expression* when;
    Expression* result;

    WhenClause(SourceLocation loc, Expression* w, Expression* r)
        : Node(kKind, loc), when(w), result(r) {}
};

// CASE operand WHEN ... END
struct SimpleCaseExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kSimpleCase;
    Expression* operand;
    AstList<WhenClause*> when_clauses;
    Expression* else_result; // nullptr when absent

    SimpleCaseExpression(SourceLocation loc, Expression* op, AstList<WhenClause*> w, Expression* e)
        : Expression(kKind, loc), operand(op), when_clauses(w), else_result(e) {}
};

// CASE WHEN ... END
struct SearchedCaseExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kSearchedCase;
    AstList<WhenClause*> when_clauses;
    Expression* else_result; // nullptr when absent

    SearchedCaseExpression(SourceLocation loc, AstList<WhenClause*> w, Expression* e)
        : Expression(kKind, loc), when_clauses(w), else_result(e) {}
};

// Structured type reference: VARCHAR(10), DECIMAL(10,2), ARRAY(BIGINT),
// MAP(VARCHAR, INT), ROW(a INT, b VARCHAR), TIMESTAMP WITH TIME ZONE.
struct TypeName final : Node {
    static constexpr NodeKind kKind = NodeKind::kTypeName;
    std::string_view name; // raw source text of the type keyword(s)
    AstList<TypeName*> type_args;
    AstList<std::string_view> num_args;
    AstList<NamePart> field_names; // parallel to type_args for ROW (empty text = anonymous)
    TimeZoneSpec time_zone;

    TypeName(SourceLocation loc,
             std::string_view n,
             AstList<TypeName*> ta,
             AstList<std::string_view> na,
             AstList<NamePart> fn,
             TimeZoneSpec tz)
        : Node(kKind, loc), name(n), type_args(ta), num_args(na), field_names(fn), time_zone(tz) {}
};

struct Cast final : Expression {
    static constexpr NodeKind kKind = NodeKind::kCast;
    Expression* expression;
    TypeName* type;
    bool try_cast;

    Cast(SourceLocation loc, Expression* e, TypeName* t, bool try_)
        : Expression(kKind, loc), expression(e), type(t), try_cast(try_) {}
};

// One positional or named call argument: value or name => value.
struct CallArgument final : Node {
    static constexpr NodeKind kKind = NodeKind::kCallArgument;
    NamePart name;
    bool has_name;
    Expression* value;

    CallArgument(SourceLocation loc, NamePart n, bool h, Expression* v)
        : Node(kKind, loc), name(n), has_name(h), value(v) {}
};

struct FunctionCall final : Expression {
    static constexpr NodeKind kKind = NodeKind::kFunctionCall;
    AstList<NamePart> name;
    bool distinct;
    bool wildcard; // f(*)
    AstList<CallArgument*> args;
    Expression* filter;          // FILTER (WHERE ...), nullptr when absent
    AstList<SortItem*> order_by; // aggregate-internal ORDER BY, e.g. array_agg(x ORDER BY y)
    Window* window;              // OVER (...), nullptr when absent
    NamePart window_ref;         // OVER window_name
    bool has_window_ref;
    ProcessingMode processing_mode = ProcessingMode::kNone;
    NullTreatment null_treatment = NullTreatment::kNone;

    FunctionCall(SourceLocation loc,
                 AstList<NamePart> n,
                 bool d,
                 bool w,
                 AstList<CallArgument*> a,
                 Expression* f,
                 AstList<SortItem*> o,
                 Window* win,
                 NamePart wr,
                 bool hwr)
        : Expression(kKind, loc),
          name(n),
          distinct(d),
          wildcard(w),
          args(a),
          filter(f),
          order_by(o),
          window(win),
          window_ref(wr),
          has_window_ref(hwr) {}
};

// receiver.method(argument, ...)
struct MethodCall final : Expression {
    static constexpr NodeKind kKind = NodeKind::kMethodCall;
    Expression* receiver;
    NamePart method;
    AstList<CallArgument*> args;

    MethodCall(SourceLocation loc, Expression* r, NamePart m, AstList<CallArgument*> a)
        : Expression(kKind, loc), receiver(r), method(m), args(a) {}
};

// type_name::method(argument, ...)
struct StaticMethodCall final : Expression {
    static constexpr NodeKind kKind = NodeKind::kStaticMethodCall;
    AstList<NamePart> type_name;
    NamePart method;
    AstList<CallArgument*> args;

    StaticMethodCall(SourceLocation loc, AstList<NamePart> t, NamePart m, AstList<CallArgument*> a)
        : Expression(kKind, loc), type_name(t), method(m), args(a) {}
};

struct FrameBound {
    FrameBoundType type = FrameBoundType::kCurrentRow;
    Expression* value = nullptr; // only for kPreceding / kFollowing
};

struct WindowFrame final : Node {
    static constexpr NodeKind kKind = NodeKind::kWindowFrame;
    FrameType frame_type;
    FrameBound start;
    FrameBound end;
    bool has_end;

    WindowFrame(SourceLocation loc, FrameType t, FrameBound s, FrameBound e, bool he)
        : Node(kKind, loc), frame_type(t), start(s), end(e), has_end(he) {}
};

struct MeasureDefinition final : Node {
    static constexpr NodeKind kKind = NodeKind::kMeasureDefinition;
    Expression* expression;
    NamePart name;
    ProcessingMode processing_mode = ProcessingMode::kNone;

    MeasureDefinition(SourceLocation loc, Expression* e, NamePart n)
        : Node(kKind, loc), expression(e), name(n) {}
};

struct SubsetDefinition final : Node {
    static constexpr NodeKind kKind = NodeKind::kSubsetDefinition;
    NamePart name;
    AstList<NamePart> variables;

    SubsetDefinition(SourceLocation loc, NamePart n, AstList<NamePart> v)
        : Node(kKind, loc), name(n), variables(v) {}
};

struct VariableDefinition final : Node {
    static constexpr NodeKind kKind = NodeKind::kVariableDefinition;
    NamePart name;
    Expression* expression;

    VariableDefinition(SourceLocation loc, NamePart n, Expression* e)
        : Node(kKind, loc), name(n), expression(e) {}
};

struct PatternSkip {
    SkipTo skip_to = SkipTo::kNone;
    NamePart variable;
};

struct Window final : Node {
    static constexpr NodeKind kKind = NodeKind::kWindow;
    NamePart existing_window; // named window referenced by a derived specification
    bool has_existing_window;
    AstList<Expression*> partition_by;
    AstList<SortItem*> order_by;
    WindowFrame* frame; // nullptr when absent
    AstList<MeasureDefinition*> measures;
    RowsPerMatch rows_per_match = RowsPerMatch::kUnspecified;
    EmptyMatchBehavior empty_match_behavior = EmptyMatchBehavior::kUnspecified;
    PatternSkip after_match;
    std::string_view pattern;
    bool has_pattern = false;
    bool seek = false;
    AstList<SubsetDefinition*> subsets;
    AstList<VariableDefinition*> variables;

    Window(SourceLocation loc,
           NamePart ew,
           bool hew,
           AstList<Expression*> p,
           AstList<SortItem*> o,
           WindowFrame* f)
        : Node(kKind, loc),
          existing_window(ew),
          has_existing_window(hew),
          partition_by(p),
          order_by(o),
          frame(f) {}
};

struct SubscriptExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kSubscript;
    Expression* base;
    Expression* index;

    SubscriptExpression(SourceLocation loc, Expression* b, Expression* i)
        : Expression(kKind, loc), base(b), index(i) {}
};

struct LambdaExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kLambda;
    AstList<NamePart> parameters;
    Expression* body;

    LambdaExpression(SourceLocation loc, AstList<NamePart> p, Expression* b)
        : Expression(kKind, loc), parameters(p), body(b) {}
};

struct Row final : Expression {
    static constexpr NodeKind kKind = NodeKind::kRow;
    AstList<Expression*> items;

    Row(SourceLocation loc, AstList<Expression*> i) : Expression(kKind, loc), items(i) {}
};

// ARRAY[a, b, ...]
struct ArrayConstructor final : Expression {
    static constexpr NodeKind kKind = NodeKind::kArrayConstructor;
    AstList<Expression*> items;

    ArrayConstructor(SourceLocation loc, AstList<Expression*> i)
        : Expression(kKind, loc), items(i) {}
};

// (SELECT ...) as a scalar expression
struct SubqueryExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kSubqueryExpression;
    Query* query;

    SubqueryExpression(SourceLocation loc, Query* q) : Expression(kKind, loc), query(q) {}
};

// Parameter placeholder (?) in prepared statements.
struct ParameterExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kParameter;

    explicit ParameterExpression(SourceLocation loc) : Expression(kKind, loc) {}
};

// x IS [NOT] TRUE / FALSE / UNKNOWN
struct BooleanTestPredicate final : Expression {
    static constexpr NodeKind kKind = NodeKind::kBooleanTest;
    Expression* value;
    BooleanTestType test;
    bool negated;

    BooleanTestPredicate(SourceLocation loc, Expression* v, BooleanTestType t, bool n)
        : Expression(kKind, loc), value(v), test(t), negated(n) {}
};

// TRIM([BOTH | LEADING | TRAILING] [chars] FROM source)
struct TrimExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kTrim;
    TrimSpec spec;
    Expression* source;
    Expression* chars; // nullptr when absent

    TrimExpression(SourceLocation loc, TrimSpec sp, Expression* s, Expression* c)
        : Expression(kKind, loc), spec(sp), source(s), chars(c) {}
};

// SUBSTRING(value FROM start [FOR length])
struct SubstringExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kSubstring;
    Expression* value;
    Expression* start;
    Expression* length; // nullptr when absent

    SubstringExpression(SourceLocation loc, Expression* v, Expression* s, Expression* l)
        : Expression(kKind, loc), value(v), start(s), length(l) {}
};

// POSITION(needle IN haystack)
struct PositionExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kPosition;
    Expression* needle;
    Expression* haystack;

    PositionExpression(SourceLocation loc, Expression* n, Expression* h)
        : Expression(kKind, loc), needle(n), haystack(h) {}
};

// OVERLAY(value PLACING replacement FROM start [FOR length])
struct OverlayExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kOverlay;
    Expression* value;
    Expression* replacement;
    Expression* start;
    Expression* length; // nullptr when absent

    OverlayExpression(
        SourceLocation loc, Expression* v, Expression* r, Expression* s, Expression* l)
        : Expression(kKind, loc), value(v), replacement(r), start(s), length(l) {}
};

// value AT TIME ZONE zone | value AT LOCAL
struct AtTimeZone final : Expression {
    static constexpr NodeKind kKind = NodeKind::kAtTimeZone;
    Expression* value;
    Expression* zone; // nullptr for AT LOCAL
    bool local;

    AtTimeZone(SourceLocation loc, Expression* v, Expression* z, bool l)
        : Expression(kKind, loc), value(v), zone(z), local(l) {}
};

// value MATCH [UNIQUE] [SIMPLE | PARTIAL | FULL] (subquery)
struct MatchPredicate final : Expression {
    static constexpr NodeKind kKind = NodeKind::kMatchPredicate;
    Expression* value; // nullptr in a partial WHEN clause
    bool unique;
    MatchType match_type;
    Query* subquery;

    MatchPredicate(SourceLocation loc, Expression* v, bool u, MatchType t, Query* s)
        : Expression(kKind, loc), value(v), unique(u), match_type(t), subquery(s) {}
};

// value op ANY | SOME | ALL (subquery)
struct QuantifiedComparisonExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kQuantifiedComparison;
    ComparisonOp op;
    Expression* value;
    Quantifier quantifier;
    Query* subquery;

    QuantifiedComparisonExpression(
        SourceLocation loc, ComparisonOp o, Expression* v, Quantifier q, Query* s)
        : Expression(kKind, loc), op(o), value(v), quantifier(q), subquery(s) {}
};

// GROUPING(a, b, ...) — tests which grouping-set columns are aggregated.
struct GroupingOperation final : Expression {
    static constexpr NodeKind kKind = NodeKind::kGroupingOperation;
    AstList<Expression*> args;

    GroupingOperation(SourceLocation loc, AstList<Expression*> a)
        : Expression(kKind, loc), args(a) {}
};

// GROUP BY AUTO — derives the grouping sets from the select items.
struct GroupingAuto final : Expression {
    static constexpr NodeKind kKind = NodeKind::kGroupingAuto;

    explicit GroupingAuto(SourceLocation loc) : Expression(kKind, loc) {}
};

// LISTAGG([DISTINCT] value [, separator [ON OVERFLOW overflow]])
//     WITHIN GROUP (ORDER BY ...)
struct MeasureExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kMeasure;
    NamePart name;
    Window* window = nullptr;
    NamePart window_ref;
    bool has_window_ref = false;

    explicit MeasureExpression(SourceLocation loc, NamePart n) : Expression(kKind, loc), name(n) {}
};

struct ListaggExpression final : Expression {
    static constexpr NodeKind kKind = NodeKind::kListagg;
    bool distinct;
    Expression* value;
    Expression* separator; // nullptr when absent
    OverflowBehavior overflow;
    std::string_view overflow_filler; // raw string text, empty when absent
    OverflowCount overflow_count;
    AstList<SortItem*> order_by;
    Expression* filter = nullptr;
    Window* window = nullptr;
    NamePart window_ref;
    bool has_window_ref = false;

    ListaggExpression(SourceLocation loc,
                      bool d,
                      Expression* v,
                      Expression* s,
                      OverflowBehavior ob,
                      std::string_view of,
                      OverflowCount oc,
                      AstList<SortItem*> o)
        : Expression(kKind, loc),
          distinct(d),
          value(v),
          separator(s),
          overflow(ob),
          overflow_filler(of),
          overflow_count(oc),
          order_by(o) {}
};

// Select items.

struct SelectItem : Node {
protected:
    SelectItem(NodeKind k, SourceLocation loc) : Node(k, loc) {}
};

// expression [AS alias | AS (column_alias, ...)]
struct SingleColumn final : SelectItem {
    static constexpr NodeKind kKind = NodeKind::kSingleColumn;
    Expression* expression;
    NamePart alias;
    bool has_alias;
    AstList<NamePart> column_aliases; // Hive UDTF output columns, empty when absent

    SingleColumn(SourceLocation loc, Expression* e, NamePart a, bool ha, AstList<NamePart> ca = {})
        : SelectItem(kKind, loc), expression(e), alias(a), has_alias(ha), column_aliases(ca) {}
};

// *, prefix.*, or (expression).* with optional column aliases.
struct AllColumns final : SelectItem {
    static constexpr NodeKind kKind = NodeKind::kAllColumns;
    AstList<NamePart> prefix;  // empty for bare *
    Expression* target;        // (expr).* form, nullptr for bare/prefixed star
    AstList<NamePart> aliases; // AS (f1, f2, ...), empty when absent

    AllColumns(SourceLocation loc, AstList<NamePart> p, Expression* t, AstList<NamePart> a)
        : SelectItem(kKind, loc), prefix(p), target(t), aliases(a) {}
};

// Relation nodes.

struct Relation : Node {
protected:
    Relation(NodeKind k, SourceLocation loc) : Node(k, loc) {}
};

struct Table final : Relation {
    static constexpr NodeKind kKind = NodeKind::kTable;
    AstList<NamePart> name;
    QueryPeriod* query_period; // nullptr when absent

    Table(SourceLocation loc, AstList<NamePart> n, QueryPeriod* qp = nullptr)
        : Relation(kKind, loc), name(n), query_period(qp) {}
};

struct QueryPeriod final : Node {
    static constexpr NodeKind kKind = NodeKind::kQueryPeriod;
    QueryRangeType range_type;
    Expression* end;

    QueryPeriod(SourceLocation loc, QueryRangeType t, Expression* e)
        : Node(kKind, loc), range_type(t), end(e) {}
};

// relation [AS] alias [(col1, col2, ...)]
struct AliasedRelation final : Relation {
    static constexpr NodeKind kKind = NodeKind::kAliasedRelation;
    Relation* relation;
    NamePart alias;
    AstList<NamePart> column_aliases;

    AliasedRelation(SourceLocation loc, Relation* r, NamePart a, AstList<NamePart> ca)
        : Relation(kKind, loc), relation(r), alias(a), column_aliases(ca) {}
};

struct Join final : Relation {
    static constexpr NodeKind kKind = NodeKind::kJoin;
    JoinType join_type;
    bool natural;
    Relation* left;
    Relation* right;
    Expression* on;                  // nullptr when USING or CROSS
    AstList<NamePart> using_columns; // empty when ON or CROSS

    Join(SourceLocation loc,
         JoinType t,
         bool nat,
         Relation* l,
         Relation* r,
         Expression* o,
         AstList<NamePart> u)
        : Relation(kKind, loc),
          join_type(t),
          natural(nat),
          left(l),
          right(r),
          on(o),
          using_columns(u) {}
};

// LATERAL (query)
struct Lateral final : Relation {
    static constexpr NodeKind kKind = NodeKind::kLateral;
    Query* query;

    Lateral(SourceLocation loc, Query* q) : Relation(kKind, loc), query(q) {}
};

// relation LATERAL VIEW [OUTER] function(args) [table_alias] AS column_alias, ...
struct LateralView final : Relation {
    static constexpr NodeKind kKind = NodeKind::kLateralView;
    Relation* relation;
    Expression* function;
    NamePart table_alias;
    bool has_table_alias;
    AstList<NamePart> column_aliases;
    bool outer;

    LateralView(SourceLocation loc,
                Relation* r,
                Expression* f,
                NamePart ta,
                bool hta,
                AstList<NamePart> ca,
                bool o)
        : Relation(kKind, loc),
          relation(r),
          function(f),
          table_alias(ta),
          has_table_alias(hta),
          column_aliases(ca),
          outer(o) {}
};

// NEAREST (FROM relation [WHERE predicate] MATCH predicate)
struct Nearest final : Relation {
    static constexpr NodeKind kKind = NodeKind::kNearest;
    Relation* relation;
    Expression* where; // nullptr when absent
    Expression* match;

    Nearest(SourceLocation loc, Relation* r, Expression* w, Expression* m)
        : Relation(kKind, loc), relation(r), where(w), match(m) {}
};

struct TableSubquery final : Relation {
    static constexpr NodeKind kKind = NodeKind::kTableSubquery;
    Query* query;

    TableSubquery(SourceLocation loc, Query* q) : Relation(kKind, loc), query(q) {}
};

// relation TABLESAMPLE BERNOULLI|SYSTEM (percentage)
struct TableSample final : Relation {
    static constexpr NodeKind kKind = NodeKind::kTableSample;
    Relation* relation;
    SampleType sample_type;
    Expression* percentage;

    TableSample(SourceLocation loc, Relation* r, SampleType t, Expression* p)
        : Relation(kKind, loc), relation(r), sample_type(t), percentage(p) {}
};

// UNNEST(a, b) [WITH ORDINALITY]
struct Unnest final : Relation {
    static constexpr NodeKind kKind = NodeKind::kUnnest;
    AstList<Expression*> expressions;
    bool with_ordinality;

    Unnest(SourceLocation loc, AstList<Expression*> e, bool ord)
        : Relation(kKind, loc), expressions(e), with_ordinality(ord) {}
};

// VALUES (1, 2), (3, 4) — each row is a Row node or a bare expression.
struct Values final : Relation {
    static constexpr NodeKind kKind = NodeKind::kValues;
    AstList<Expression*> rows;

    Values(SourceLocation loc, AstList<Expression*> r) : Relation(kKind, loc), rows(r) {}
};

// TABLE(name(arg => value, input => TABLE(t) PARTITION BY ...))
struct TableFunctionArgument final : Node {
    static constexpr NodeKind kKind = NodeKind::kTableFunctionArgument;
    NamePart name;
    bool has_name = false;
    TableFunctionArgumentKind argument_kind = TableFunctionArgumentKind::kScalar;
    Expression* expression = nullptr;
    Relation* table = nullptr;
    AstList<Expression*> partition_by;
    bool has_partition_by = false;
    AstList<SortItem*> order_by;
    bool prune_when_empty = false;
    bool has_empty_option = false;
    NamePart alias;
    bool has_alias = false;
    AstList<NamePart> column_aliases;
    AstList<NamePart> descriptor_names;
    AstList<TypeName*> descriptor_types;

    explicit TableFunctionArgument(SourceLocation loc) : Node(kKind, loc) {}
};

struct TableFunction final : Relation {
    static constexpr NodeKind kKind = NodeKind::kTableFunction;
    AstList<NamePart> name;
    AstList<TableFunctionArgument*> arguments;
    AstList<AstList<QualifiedName>> copartitions;
    bool with_ordinality;

    TableFunction(SourceLocation loc,
                  AstList<NamePart> n,
                  AstList<TableFunctionArgument*> a,
                  bool ord)
        : Relation(kKind, loc), name(n), arguments(a), with_ordinality(ord) {}
};

// One JSON_TABLE output column. Nested columns carry their children in columns.
struct JsonTableColumn final : Node {
    static constexpr NodeKind kKind = NodeKind::kJsonTableColumn;
    JsonTableColumnKind column_kind;
    NamePart name;
    TypeName* type = nullptr;
    bool exists = false;
    bool has_path = false;
    std::string_view path;
    bool has_path_name = false;
    NamePart path_name;
    AstList<JsonTableColumn*> columns;
    JsonFormat format = JsonFormat::kJson;
    bool explicit_format = false;
    JsonValueBehavior empty_behavior = JsonValueBehavior::kNull;
    JsonValueBehavior error_behavior = JsonValueBehavior::kNull;
    Expression* empty_default = nullptr;
    Expression* error_default = nullptr;
    JsonQueryBehavior empty_query_behavior = JsonQueryBehavior::kNull;
    JsonQueryBehavior error_query_behavior = JsonQueryBehavior::kNull;
    JsonWrapperBehavior wrapper = JsonWrapperBehavior::kWithout;
    JsonQuotesBehavior quotes = JsonQuotesBehavior::kKeep;
    bool has_wrapper = false;
    bool has_quotes = false;
    bool quotes_on_scalar_text = false;
    JsonExistsBehavior exists_error = JsonExistsBehavior::kTrue;
    bool has_exists_error = false;

    JsonTableColumn(SourceLocation loc, JsonTableColumnKind k) : Node(kKind, loc), column_kind(k) {}
};

struct JsonTable final : Relation {
    static constexpr NodeKind kKind = NodeKind::kJsonTable;
    JsonPathInvocation* invocation;
    AstList<JsonTableColumn*> columns;
    std::string_view plan; // canonical token text inside PLAN(...), empty when absent
    bool has_plan = false;
    bool plan_default = false;
    bool error_on_error = false;
    bool empty_on_error = false;

    JsonTable(SourceLocation loc, JsonPathInvocation* i, AstList<JsonTableColumn*> c)
        : Relation(kKind, loc), invocation(i), columns(c) {}
};

struct MatchRecognize final : Relation {
    static constexpr NodeKind kKind = NodeKind::kMatchRecognize;
    Relation* input;
    AstList<Expression*> partition_by;
    AstList<SortItem*> order_by;
    AstList<MeasureDefinition*> measures;
    RowsPerMatch rows_per_match = RowsPerMatch::kUnspecified;
    EmptyMatchBehavior empty_match_behavior = EmptyMatchBehavior::kUnspecified;
    PatternSkip after_match;
    std::string_view pattern;
    bool has_pattern = false;
    bool seek = false;
    AstList<SubsetDefinition*> subsets;
    AstList<VariableDefinition*> variables;

    MatchRecognize(SourceLocation loc, Relation* i) : Relation(kKind, loc), input(i) {}
};

// Query nodes and statements.

struct SortItem final : Node {
    static constexpr NodeKind kKind = NodeKind::kSortItem;
    Expression* sort_key;
    Ordering ordering;
    NullOrdering null_ordering;

    SortItem(SourceLocation loc, Expression* k, Ordering o, NullOrdering n)
        : Node(kKind, loc), sort_key(k), ordering(o), null_ordering(n) {}
};

// WINDOW name AS (window specification)
struct WindowDefinition final : Node {
    static constexpr NodeKind kKind = NodeKind::kWindowDefinition;
    NamePart name;
    Window* window;

    WindowDefinition(SourceLocation loc, NamePart n, Window* w)
        : Node(kKind, loc), name(n), window(w) {}
};

struct WithQuery final : Node {
    static constexpr NodeKind kKind = NodeKind::kWithQuery;
    NamePart name;
    AstList<NamePart> column_aliases;
    Query* query;

    WithQuery(SourceLocation loc, NamePart n, AstList<NamePart> ca, Query* q)
        : Node(kKind, loc), name(n), column_aliases(ca), query(q) {}
};

struct QueryExtension : Node {
protected:
    QueryExtension(NodeKind k, SourceLocation loc) : Node(k, loc) {}
};

struct SessionProperty final : QueryExtension {
    static constexpr NodeKind kKind = NodeKind::kSessionProperty;
    AstList<NamePart> name;
    Expression* value;

    SessionProperty(SourceLocation loc, AstList<NamePart> n, Expression* v)
        : QueryExtension(kKind, loc), name(n), value(v) {}
};

struct InlineFunctionParameter {
    NamePart name;
    bool has_name = false;
    TypeName* type = nullptr;
};

struct InlineFunctionProperty {
    AstList<NamePart> name;
    Expression* value = nullptr;
};

struct InlineFunction final : QueryExtension {
    static constexpr NodeKind kKind = NodeKind::kInlineFunction;
    AstList<NamePart> name;
    AstList<InlineFunctionParameter> parameters;
    TypeName* return_type = nullptr;
    NamePart language;
    bool has_language = false;
    int8_t deterministic = -1; // -1 unspecified, 0 NOT DETERMINISTIC, 1 DETERMINISTIC
    NullInputBehavior null_input = NullInputBehavior::kUnspecified;
    FunctionSecurity security = FunctionSecurity::kUnspecified;
    std::string_view comment;
    bool has_comment = false;
    AstList<InlineFunctionProperty> properties;
    Expression* return_expression = nullptr;

    InlineFunction(SourceLocation loc, AstList<NamePart> n) : QueryExtension(kKind, loc), name(n) {}
};

struct With final : Node {
    static constexpr NodeKind kKind = NodeKind::kWith;
    bool recursive;
    AstList<WithQuery*> queries;

    With(SourceLocation loc, bool r, AstList<WithQuery*> q)
        : Node(kKind, loc), recursive(r), queries(q) {}
};

struct QuerySpecification final : Node {
    static constexpr NodeKind kKind = NodeKind::kQuerySpecification;
    bool distinct;
    AstList<SelectItem*> select_items;
    AstList<Relation*> from; // empty when no FROM clause
    Expression* where;       // nullptr when absent
    Expression* having;      // nullptr when absent
    AstList<Expression*> group_by;
    bool group_by_distinct; // GROUP BY DISTINCT (ALL/default is false)
    AstList<WindowDefinition*> window_definitions;

    QuerySpecification(SourceLocation loc,
                       bool d,
                       AstList<SelectItem*> si,
                       AstList<Relation*> f,
                       Expression* w,
                       Expression* h,
                       AstList<Expression*> g,
                       bool gd,
                       AstList<WindowDefinition*> wd)
        : Node(kKind, loc),
          distinct(d),
          select_items(si),
          from(f),
          where(w),
          having(h),
          group_by(g),
          group_by_distinct(gd),
          window_definitions(wd) {}
};

struct SetOperation final : Node {
    static constexpr NodeKind kKind = NodeKind::kSetOperation;
    SetOp op;
    Node* left;
    Node* right;
    bool all; // false = DISTINCT (also the default when unspecified)
    bool corresponding;
    AstList<NamePart> corresponding_by;

    SetOperation(
        SourceLocation loc, SetOp o, Node* l, Node* r, bool a, bool c, AstList<NamePart> cb)
        : Node(kKind, loc),
          op(o),
          left(l),
          right(r),
          all(a),
          corresponding(c),
          corresponding_by(cb) {}
};

struct Query final : Node {
    static constexpr NodeKind kKind = NodeKind::kQuery;
    AstList<QueryExtension*> extensions; // WITH SESSION / WITH FUNCTION prelude
    With* with;                          // nullptr when absent
    Node* body; // QuerySpecification / SetOperation / Values / Query / Table
    AstList<SortItem*> order_by;
    Expression* offset;      // nullptr when absent
    Expression* limit;       // nullptr when absent or LIMIT ALL
    Expression* fetch_first; // FETCH FIRST/NEXT count; nullptr when absent (or count defaults to 1)
    bool fetch_with_ties;

    Query(SourceLocation loc,
          With* w,
          Node* b,
          AstList<SortItem*> o,
          Expression* off,
          Expression* lim,
          Expression* ff,
          bool fwt)
        : Node(kKind, loc),
          with(w),
          body(b),
          order_by(o),
          offset(off),
          limit(lim),
          fetch_first(ff),
          fetch_with_ties(fwt) {}
};

// A sequence of independently parsed statements. Produced only by parse_script();
// parse_statement() retains its strict single-statement contract.
struct Script final : Node {
    static constexpr NodeKind kKind = NodeKind::kScript;
    AstList<Node*> statements;

    Script(SourceLocation loc, AstList<Node*> s) : Node(kKind, loc), statements(s) {}
};

// CREATE TABLE [IF NOT EXISTS] name AS query
struct CreateTableAs final : Node {
    static constexpr NodeKind kKind = NodeKind::kCreateTableAs;
    AstList<NamePart> name;
    Query* query;
    bool if_not_exists;

    CreateTableAs(SourceLocation loc, AstList<NamePart> n, Query* q, bool ine = false)
        : Node(kKind, loc), name(n), query(q), if_not_exists(ine) {}
};

enum class ShowKind : uint8_t { kPartitions, kCreateTable };

// SHOW PARTITIONS name | SHOW CREATE TABLE name
struct ShowStatement final : Node {
    static constexpr NodeKind kKind = NodeKind::kShow;
    ShowKind show_kind;
    AstList<NamePart> name;

    ShowStatement(SourceLocation loc, ShowKind k, AstList<NamePart> n)
        : Node(kKind, loc), show_kind(k), name(n) {}
};

struct ExplainOption {
    NamePart name;
    NamePart value;
};

// EXPLAIN [ANALYZE] [VERBOSE] [(option value, ...)] statement
struct Explain final : Node {
    static constexpr NodeKind kKind = NodeKind::kExplain;
    bool analyze;
    bool verbose;
    AstList<ExplainOption> options;
    Node* statement;

    Explain(SourceLocation loc, bool a, bool v, AstList<ExplainOption> o, Node* s)
        : Node(kKind, loc), analyze(a), verbose(v), options(o), statement(s) {}
};

} // namespace pl::prism::syntax
