//
// A JSON value, as the bridge reads it from a message and writes it to one.
//
// Copyright 2027 ProjectFlora
// SPDX-License-Identifier: Apache-2.0
//

#pragma once

#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <memory>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <type_traits>
#include <variant>
#include <vector>

namespace SlimBridge
{

class JsonValue;
class JsonObject;
struct JsonMember;

namespace Detail
{
class JsonParser;
}

/// The elements of a JSON array. To put a single array in another, write
/// JsonArray{JsonValue(inner)}: JsonArray{inner} is a copy of inner.
using JsonArray = std::vector<JsonValue>;

/// The kinds of JSON values.
enum class JsonType
{
    Null,
    Bool,
    Number,
    String,
    Array,
    Object,
};

/// Why JsonValue::Parse did not accept a text.
class JsonParseError : public std::runtime_error
{
  public:
    /// The kinds of problems.
    enum class Reason
    {
        /// The text is not valid JSON.
        Syntax,
        /// An object has two members with the same name (spec section 2). The
        /// text is valid JSON, but readers would disagree on what it says.
        DuplicateMember,
        /// Arrays and objects nest deeper than 512 levels (spec section 10).
        /// The text may be valid JSON; parsing stopped at the limit.
        TooDeep,
    };

    /// An error of the given kind, with a UTF-8 message.
    JsonParseError(Reason kind, const std::string &message) : std::runtime_error(message), kind_(kind)
    {
    }

    /// What kind of problem it is.
    Reason Kind() const noexcept
    {
        return kind_;
    }

  private:
    Reason kind_;
};

/// A JsonValue was read as a type it does not have.
class JsonTypeError : public std::runtime_error
{
  public:
    using std::runtime_error::runtime_error;
};

/// A JSON value (RFC 8259).
///
/// - It is immutable, and copying it is cheap: copies share arrays and objects.
/// - Numbers keep the exact text they were written with, so no precision is
///   lost between the wire and the app. 1 and 1.0 are therefore not equal.
/// - Strings and member names are UTF-16, compared by their code units (lone
///   surrogates included), as JavaScript compares them.
class JsonValue
{
  public:
    /// The JSON null.
    JsonValue() noexcept = default;

    /// The JSON null.
    JsonValue(std::nullptr_t) noexcept
    {
    }

    /// true or false. Only bool converts, so that a pointer never becomes one.
    template <typename T, std::enable_if_t<std::is_same_v<T, bool>, int> = 0>
    JsonValue(T value) noexcept : storage_(std::in_place_type<bool>, value)
    {
    }

    /// An integer. Character types do not convert.
    template <typename T, std::enable_if_t<std::is_integral_v<T> && !std::is_same_v<T, bool> &&
                                               !std::is_same_v<T, char> && !std::is_same_v<T, wchar_t> &&
                                               !std::is_same_v<T, char16_t> && !std::is_same_v<T, char32_t>,
                                           int> = 0>
    JsonValue(T value) : storage_(std::in_place_type<Number>, Number{std::to_wstring(value)})
    {
    }

    /// A number. An integral value within 2^53 is written without a fraction
    /// (3, not 3.0). Throws std::invalid_argument for NaN and the infinities,
    /// which JSON cannot write.
    template <typename T, std::enable_if_t<std::is_same_v<T, double> || std::is_same_v<T, float>, int> = 0>
    JsonValue(T value) : storage_(std::in_place_type<Number>, Number{DoubleText(value)})
    {
    }

    /// A string.
    JsonValue(std::wstring value) noexcept;

    /// A string.
    JsonValue(std::wstring_view value);

    /// A string, from NUL-terminated text.
    JsonValue(const wchar_t *value);

    /// An array.
    JsonValue(JsonArray elements);

    /// An object.
    JsonValue(JsonObject members);

    /// A copy, which shares arrays and objects with the original.
    JsonValue(const JsonValue &other) = default;

    /// Takes over the value of other, which becomes null.
    JsonValue(JsonValue &&other) noexcept;

    /// Replaces the value.
    JsonValue &operator=(JsonValue other) noexcept;

    /// Destroys the value, without recursion into nested ones.
    ~JsonValue();

    /// The number with this JSON text (for example "1e3"). Throws
    /// std::invalid_argument when it is not a JSON number.
    static JsonValue FromNumberText(std::wstring text);

    /// Parses JSON text strictly, the way the bridge reads messages: an object
    /// with two members of the same name, at any depth, is an error, and so is
    /// nesting deeper than 512 levels. Throws JsonParseError.
    static JsonValue Parse(std::wstring_view text);

    /// The type of the value.
    JsonType Type() const noexcept;

    /// Whether the value is null.
    bool IsNull() const noexcept;

    /// The value of a bool. Throws JsonTypeError for other types.
    bool AsBool() const;

    /// The characters of a string. Throws JsonTypeError for other types.
    const std::wstring &AsString() const;

    /// The elements of an array. Throws JsonTypeError for other types.
    const JsonArray &AsArray() const;

    /// The members of an object. Throws JsonTypeError for other types.
    const JsonObject &AsObject() const;

    /// The JSON text of a number. Throws JsonTypeError for other types.
    const std::wstring &NumberText() const;

    /// The number, when it is an integer in the range of std::int32_t (1.0 and
    /// 1e0 are 1). Linear time. Throws JsonTypeError for other types.
    std::optional<std::int32_t> ToInt32() const;

    /// The number, when it is an integer in the range of std::int64_t. Linear
    /// time. Throws JsonTypeError for other types.
    std::optional<std::int64_t> ToInt64() const;

    /// The nearest double (infinite when out of range). Throws JsonTypeError
    /// when the value is not a number.
    double ToDouble() const;

    /// The JSON text, without insignificant whitespace. Lone surrogates are
    /// written as \uXXXX escapes, as JSON.stringify writes them.
    std::wstring ToJsonText() const;

    /// Whether two values have the same type and content. Numbers compare by
    /// their text, and objects without regard to the order of their members.
    friend bool operator==(const JsonValue &left, const JsonValue &right);

    /// Whether two values differ.
    friend bool operator!=(const JsonValue &left, const JsonValue &right)
    {
        return !(left == right);
    }

  private:
    struct Number
    {
        std::wstring text;
    };

    // A shared array or object.
    struct ArrayNode;
    struct ObjectNode;

    // The alternatives are in the order of JsonType.
    using Storage = std::variant<std::monostate, bool, Number, std::wstring, std::shared_ptr<ArrayNode>,
                                 std::shared_ptr<ObjectNode>>;

    static std::wstring DoubleText(double value);
    bool IsContainer() const noexcept;
    static void LinkNested(Storage &container, Storage &pending) noexcept;

    Storage storage_;
};

/// A JSON object: its members, in insertion order, each name once.
class JsonObject
{
  public:
    /// An empty object.
    JsonObject() = default;

    /// An object with these members. A name given twice keeps its first place
    /// and its last value.
    JsonObject(std::initializer_list<JsonMember> members);

    /// A copy.
    JsonObject(const JsonObject &other) = default;

    /// Takes over the members of other, which becomes empty.
    JsonObject(JsonObject &&other) noexcept = default;

    /// Replaces the members. The new ones may come from inside this object.
    JsonObject &operator=(JsonObject other) noexcept;

    /// Destroys the object.
    ~JsonObject() = default;

    /// Adds a member, or replaces the value of the one with this name.
    void Set(std::wstring name, JsonValue value);

    /// The value of the member with this name, or nullptr when there is none.
    /// The pointer is valid until the object changes or is destroyed.
    const JsonValue *Find(std::wstring_view name) const noexcept;

    /// The number of members.
    std::size_t Size() const noexcept;

    /// The first member, in insertion order.
    std::vector<JsonMember>::const_iterator begin() const noexcept;

    /// The end of the members.
    std::vector<JsonMember>::const_iterator end() const noexcept;

    /// Whether two objects have the same members, in any order.
    friend bool operator==(const JsonObject &left, const JsonObject &right);

    /// Whether two objects differ.
    friend bool operator!=(const JsonObject &left, const JsonObject &right)
    {
        return !(left == right);
    }

  private:
    friend class JsonValue;
    friend class Detail::JsonParser;

    // The place of name in sorted_, or where it would go.
    std::vector<std::size_t>::const_iterator LowerBound(std::wstring_view name) const noexcept;

    std::vector<JsonMember> members_;
    // Indexes into members_, ordered by name. Not a hash table: MSVC's
    // std::hash has no seed, so a page could choose names that collide.
    std::vector<std::size_t> sorted_;
};

/// A member of a JsonObject.
struct JsonMember
{
    /// The name.
    std::wstring name;
    /// The value.
    JsonValue value;
};

} // namespace SlimBridge
