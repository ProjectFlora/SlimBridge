//
// The JSON value types.
//
// Copyright 2027 ProjectFlora
// SPDX-License-Identifier: Apache-2.0
//

#include "json_internal.h"

#include <algorithm>
#include <atomic>
#include <charconv>
#include <cmath>
#include <limits>
#include <set>
#include <utility>

namespace SlimBridge
{

namespace
{

constexpr double MaxSafeInteger = 9007199254740991.0;

bool IsDigit(wchar_t c) noexcept
{
    return c >= L'0' && c <= L'9';
}

// A number as digits * 10^scale. The digits have no leading or trailing zeros,
// so they are empty exactly for zero.
struct Decimal
{
    bool negative = false;
    std::wstring digits;
    std::int64_t scale = 0;
};

// Reads valid number text, in linear time.
Decimal ToDecimal(std::wstring_view text)
{
    Decimal result;
    std::size_t index = 0;
    if (text[0] == L'-')
    {
        result.negative = true;
        index++;
    }
    bool inFraction = false;
    for (; index < text.size() && (IsDigit(text[index]) || text[index] == L'.'); index++)
    {
        if (text[index] == L'.')
        {
            inFraction = true;
            continue;
        }
        if (inFraction)
            result.scale--;
        if (text[index] != L'0' || !result.digits.empty())
            result.digits.push_back(text[index]);
    }
    if (index < text.size())
    {
        index++; // e or E
        const bool negative = text[index] == L'-';
        if (text[index] == L'-' || text[index] == L'+')
            index++;
        // Saturated: beyond 10^9 the exponent decides the result alone.
        std::int64_t exponent = 0;
        for (; index < text.size(); index++)
        {
            if (exponent < 1'000'000'000)
                exponent = exponent * 10 + (text[index] - L'0');
        }
        result.scale += negative ? -exponent : exponent;
    }
    while (!result.digits.empty() && result.digits.back() == L'0')
    {
        result.digits.pop_back();
        result.scale++;
    }
    return result;
}

[[noreturn]] void ThrowTypeError(const char *expected)
{
    throw JsonTypeError(std::string("The JSON value is not ") + expected);
}

} // namespace

struct JsonValue::ArrayNode
{
    JsonArray content;
    // The next container to destroy, while ~JsonValue runs.
    Storage next;
};

struct JsonValue::ObjectNode
{
    JsonObject content;
    Storage next;
};

bool Detail::IsJsonNumber(std::wstring_view text) noexcept
{
    std::size_t index = 0;
    const auto at = [&](wchar_t c) { return index < text.size() && text[index] == c; };
    const auto digits = [&] {
        const std::size_t start = index;
        while (index < text.size() && IsDigit(text[index]))
            index++;
        return index > start;
    };
    if (at(L'-'))
        index++;
    if (at(L'0'))
        index++;
    else if (!digits())
        return false;
    if (at(L'.'))
    {
        index++;
        if (!digits())
            return false;
    }
    if (at(L'e') || at(L'E'))
    {
        index++;
        if (at(L'+') || at(L'-'))
            index++;
        if (!digits())
            return false;
    }
    return index == text.size();
}

std::wstring JsonValue::DoubleText(double value)
{
    if (!std::isfinite(value))
        throw std::invalid_argument("JSON has no number for NaN and the infinities");
    if (value == std::trunc(value) && std::abs(value) <= MaxSafeInteger)
    {
        // -0.0 is written as 0, as JSON.stringify writes it.
        return std::to_wstring(static_cast<std::int64_t>(value));
    }
    // The shortest text that reads back as the same double.
    char buffer[32];
    const std::to_chars_result end = std::to_chars(buffer, buffer + sizeof(buffer), value);
    return std::wstring(buffer, end.ptr);
}

JsonValue::JsonValue(std::wstring value) noexcept : storage_(std::move(value))
{
}

JsonValue::JsonValue(std::wstring_view value) : storage_(std::wstring(value))
{
}

JsonValue::JsonValue(const wchar_t *value) : storage_(std::wstring(value))
{
}

JsonValue::JsonValue(JsonArray elements) : storage_(std::make_shared<ArrayNode>())
{
    std::get<std::shared_ptr<ArrayNode>>(storage_)->content = std::move(elements);
}

JsonValue::JsonValue(JsonObject members) : storage_(std::make_shared<ObjectNode>())
{
    std::get<std::shared_ptr<ObjectNode>>(storage_)->content = std::move(members);
}

JsonValue::JsonValue(JsonValue &&other) noexcept : storage_(std::exchange(other.storage_, Storage()))
{
}

JsonValue &JsonValue::operator=(JsonValue other) noexcept
{
    storage_.swap(other.storage_);
    return *this;
}

JsonValue::~JsonValue()
{
    if (!IsContainer())
        return;
    // An app can build a value nested deeper than the stack allows, so nested
    // containers are linked into a list and destroyed one by one. The links
    // are in the nodes: this allocates nothing, so it cannot fail.
    Storage pending;
    LinkNested(storage_, pending);
    while (pending.index() != 0)
    {
        Storage current = std::exchange(pending, Storage());
        if (auto *array = std::get_if<std::shared_ptr<ArrayNode>>(&current))
            pending = std::exchange((*array)->next, Storage());
        else
            pending = std::exchange(std::get<std::shared_ptr<ObjectNode>>(current)->next, Storage());
        LinkNested(current, pending);
    }
}

bool JsonValue::IsContainer() const noexcept
{
    return Type() == JsonType::Array || Type() == JsonType::Object;
}

// Moves the containers inside container to the front of the list pending, when
// nothing else shares them, and releases the others.
void JsonValue::LinkNested(Storage &container, Storage &pending) noexcept
{
    const auto link = [&pending](JsonValue &value) {
        const auto linkNode = [&](auto &node) {
            if (node.use_count() != 1)
            {
                // Released now, not with the container: when a sibling shares
                // it, the last of them finds it unshared and links it.
                value.storage_ = Storage();
                return;
            }
            // Pairs with the release of the other owners, which may have been
            // reading on other threads.
            std::atomic_thread_fence(std::memory_order_acquire);
            node->next = std::move(pending);
            pending = std::exchange(value.storage_, Storage());
        };
        if (auto *array = std::get_if<std::shared_ptr<ArrayNode>>(&value.storage_))
            linkNode(*array);
        else if (auto *object = std::get_if<std::shared_ptr<ObjectNode>>(&value.storage_))
            linkNode(*object);
    };
    if (auto *array = std::get_if<std::shared_ptr<ArrayNode>>(&container))
    {
        if (array->use_count() != 1)
            return;
        std::atomic_thread_fence(std::memory_order_acquire);
        for (JsonValue &element : (*array)->content)
            link(element);
    }
    else if (auto *object = std::get_if<std::shared_ptr<ObjectNode>>(&container))
    {
        if (object->use_count() != 1)
            return;
        std::atomic_thread_fence(std::memory_order_acquire);
        for (JsonMember &member : (*object)->content.members_)
            link(member.value);
    }
}

JsonValue JsonValue::FromNumberText(std::wstring text)
{
    if (!Detail::IsJsonNumber(text))
        throw std::invalid_argument("Not a JSON number");
    JsonValue result;
    result.storage_ = Number{std::move(text)};
    return result;
}

JsonType JsonValue::Type() const noexcept
{
    return static_cast<JsonType>(storage_.index());
}

bool JsonValue::IsNull() const noexcept
{
    return Type() == JsonType::Null;
}

bool JsonValue::AsBool() const
{
    if (const bool *value = std::get_if<bool>(&storage_))
        return *value;
    ThrowTypeError("a bool");
}

const std::wstring &JsonValue::AsString() const
{
    if (const std::wstring *value = std::get_if<std::wstring>(&storage_))
        return *value;
    ThrowTypeError("a string");
}

const JsonArray &JsonValue::AsArray() const
{
    if (const auto *value = std::get_if<std::shared_ptr<ArrayNode>>(&storage_))
        return (*value)->content;
    ThrowTypeError("an array");
}

const JsonObject &JsonValue::AsObject() const
{
    if (const auto *value = std::get_if<std::shared_ptr<ObjectNode>>(&storage_))
        return (*value)->content;
    ThrowTypeError("an object");
}

const std::wstring &JsonValue::NumberText() const
{
    if (const Number *value = std::get_if<Number>(&storage_))
        return value->text;
    ThrowTypeError("a number");
}

std::optional<std::int32_t> JsonValue::ToInt32() const
{
    const std::optional<std::int64_t> value = ToInt64();
    if (!value || *value < INT32_MIN || *value > INT32_MAX)
        return std::nullopt;
    return static_cast<std::int32_t>(*value);
}

std::optional<std::int64_t> JsonValue::ToInt64() const
{
    const Decimal decimal = ToDecimal(NumberText());
    if (decimal.digits.empty())
        return 0;
    if (decimal.scale < 0)
        return std::nullopt; // A nonzero fraction.
    if (static_cast<std::int64_t>(decimal.digits.size()) + decimal.scale > 19)
        return std::nullopt; // At least 10^19.
    // At most 19 digits, which always fit in 64 bits without a sign.
    std::uint64_t magnitude = 0;
    for (const wchar_t digit : decimal.digits)
        magnitude = magnitude * 10 + static_cast<std::uint64_t>(digit - L'0');
    for (std::int64_t i = 0; i < decimal.scale; i++)
        magnitude *= 10;
    constexpr std::uint64_t max = INT64_MAX;
    if (!decimal.negative)
        return magnitude <= max ? std::optional(static_cast<std::int64_t>(magnitude)) : std::nullopt;
    if (magnitude == max + 1)
        return INT64_MIN;
    return magnitude <= max ? std::optional(-static_cast<std::int64_t>(magnitude)) : std::nullopt;
}

double JsonValue::ToDouble() const
{
    const std::wstring &text = NumberText();
    std::string ascii;
    ascii.reserve(text.size());
    for (const wchar_t c : text)
        ascii.push_back(static_cast<char>(c));
    double value = 0;
    const std::from_chars_result result = std::from_chars(ascii.data(), ascii.data() + ascii.size(), value);
    if (result.ec != std::errc::result_out_of_range)
        return value;
    // Too large for a double, or too close to zero.
    const Decimal decimal = ToDecimal(text);
    const bool large = static_cast<std::int64_t>(decimal.digits.size()) + decimal.scale > 0;
    return std::copysign(large ? std::numeric_limits<double>::infinity() : 0.0, decimal.negative ? -1.0 : 1.0);
}

std::wstring JsonValue::ToJsonText() const
{
    std::wstring output;
    Detail::WriteJson(*this, output, SIZE_MAX, UINT64_MAX);
    return output;
}

bool operator==(const JsonValue &left, const JsonValue &right)
{
    // A list instead of recursion, as in the destructor.
    std::vector<std::pair<const JsonValue *, const JsonValue *>> pending{{&left, &right}};
    // The pairs of shared containers already compared, or about to be. Without
    // it, a small value that shares its parts on many levels would take
    // exponential time. Only a pair shared on both sides can come up twice
    // within one pair of parents.
    std::set<std::pair<const void *, const void *>> seen;
    const auto isNew = [&seen](const auto &x, const auto &y) {
        return x.use_count() == 1 || y.use_count() == 1 || seen.emplace(x.get(), y.get()).second;
    };
    while (!pending.empty())
    {
        const auto [a, b] = pending.back();
        pending.pop_back();
        if (a->Type() != b->Type())
            return false;
        switch (a->Type())
        {
        case JsonType::Null:
            break;
        case JsonType::Bool:
            if (a->AsBool() != b->AsBool())
                return false;
            break;
        case JsonType::Number:
            if (a->NumberText() != b->NumberText())
                return false;
            break;
        case JsonType::String:
            if (a->AsString() != b->AsString())
                return false;
            break;
        case JsonType::Array: {
            const JsonArray &x = a->AsArray();
            const JsonArray &y = b->AsArray();
            if (&x == &y || !isNew(std::get<std::shared_ptr<JsonValue::ArrayNode>>(a->storage_),
                                   std::get<std::shared_ptr<JsonValue::ArrayNode>>(b->storage_)))
                break;
            if (x.size() != y.size())
                return false;
            for (std::size_t i = 0; i < x.size(); i++)
                pending.emplace_back(&x[i], &y[i]);
            break;
        }
        case JsonType::Object: {
            const JsonObject &x = a->AsObject();
            const JsonObject &y = b->AsObject();
            if (&x == &y || !isNew(std::get<std::shared_ptr<JsonValue::ObjectNode>>(a->storage_),
                                   std::get<std::shared_ptr<JsonValue::ObjectNode>>(b->storage_)))
                break;
            if (x.Size() != y.Size())
                return false;
            for (const JsonMember &member : x)
            {
                const JsonValue *other = y.Find(member.name);
                if (!other)
                    return false;
                pending.emplace_back(&member.value, other);
            }
            break;
        }
        }
    }
    return true;
}

JsonObject::JsonObject(std::initializer_list<JsonMember> members)
{
    for (const JsonMember &member : members)
        Set(member.name, member.value);
}

// By value: the copy is complete before anything here is replaced, so other may
// be a part of this object, and a failed copy leaves this object unchanged.
JsonObject &JsonObject::operator=(JsonObject other) noexcept
{
    members_.swap(other.members_);
    sorted_.swap(other.sorted_);
    return *this;
}

std::vector<std::size_t>::const_iterator JsonObject::LowerBound(std::wstring_view name) const noexcept
{
    return std::lower_bound(sorted_.begin(), sorted_.end(), name, [this](std::size_t index, std::wstring_view wanted) {
        return std::wstring_view(members_[index].name) < wanted;
    });
}

void JsonObject::Set(std::wstring name, JsonValue value)
{
    const auto place = LowerBound(name);
    if (place != sorted_.end() && members_[*place].name == name)
    {
        members_[*place].value = std::move(value);
        return;
    }
    const auto inserted = sorted_.insert(place, members_.size());
    try
    {
        members_.push_back({std::move(name), std::move(value)});
    }
    catch (...)
    {
        sorted_.erase(inserted);
        throw;
    }
}

const JsonValue *JsonObject::Find(std::wstring_view name) const noexcept
{
    const auto place = LowerBound(name);
    return place != sorted_.end() && members_[*place].name == name ? &members_[*place].value : nullptr;
}

std::size_t JsonObject::Size() const noexcept
{
    return members_.size();
}

std::vector<JsonMember>::const_iterator JsonObject::begin() const noexcept
{
    return members_.begin();
}

std::vector<JsonMember>::const_iterator JsonObject::end() const noexcept
{
    return members_.end();
}

bool operator==(const JsonObject &left, const JsonObject &right)
{
    if (left.Size() != right.Size())
        return false;
    for (const JsonMember &member : left)
    {
        const JsonValue *other = right.Find(member.name);
        if (!other || member.value != *other)
            return false;
    }
    return true;
}

} // namespace SlimBridge
