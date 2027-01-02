//
// A strict JSON parser (RFC 8259) for the messages of spec/protocol.md.
//
// Copyright 2027 ProjectFlora
// SPDX-License-Identifier: Apache-2.0
//

#include "json_internal.h"

#include <algorithm>
#include <numeric>
#include <utility>

namespace SlimBridge
{

namespace
{

// UTF-16 without lone surrogates, as WriteJsonString writes it, as UTF-8.
std::string ToUtf8(std::wstring_view text)
{
    std::string output;
    for (std::size_t i = 0; i < text.size(); i++)
    {
        std::uint32_t code = text[i];
        if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.size())
            code = 0x10000 + ((code - 0xD800) << 10) + (static_cast<std::uint32_t>(text[++i]) - 0xDC00);
        if (code < 0x80)
        {
            output.push_back(static_cast<char>(code));
            continue;
        }
        const int trailing = code < 0x800 ? 1 : code < 0x10000 ? 2 : 3;
        const std::uint32_t lead = trailing == 1 ? 0xC0 : trailing == 2 ? 0xE0 : 0xF0;
        output.push_back(static_cast<char>(lead | (code >> (6 * trailing))));
        for (int shift = 6 * (trailing - 1); shift >= 0; shift -= 6)
            output.push_back(static_cast<char>(0x80 | ((code >> shift) & 0x3F)));
    }
    return output;
}

} // namespace

// It keeps the open arrays and objects in a list instead of recursing, so the
// nesting of a message takes no stack from the app's thread.
class Detail::JsonParser
{
  public:
    explicit JsonParser(std::wstring_view text) noexcept : text_(text)
    {
    }

    JsonValue Parse()
    {
        SkipWhitespace();
        JsonValue value;
        while (true)
        {
            // The text is at the start of a value.
            if (!ReadValueOrOpen(value))
                continue;
            // A value is complete: it goes into its container, which it may
            // complete in turn.
            while (!open_.empty())
            {
                Container &container = open_.back();
                if (container.isObject)
                    container.members.push_back({std::move(container.name), std::move(value)});
                else
                    container.elements.push_back(std::move(value));
                SkipWhitespace();
                if (At(L','))
                {
                    index_++;
                    SkipWhitespace();
                    if (container.isObject)
                        container.name = ReadName();
                    break;
                }
                if (!At(container.isObject ? L'}' : L']'))
                    ThrowSyntax(container.isObject ? "Expected ',' or '}'" : "Expected ',' or ']'");
                index_++;
                value = container.isObject ? MakeObject(std::move(container.members))
                                           : JsonValue(std::move(container.elements));
                open_.pop_back();
            }
            if (open_.empty())
                break;
        }
        SkipWhitespace();
        if (index_ != text_.size())
            ThrowSyntax("Unexpected text after the value");
        // Reported only once the whole text is known to be valid JSON, so that
        // invalid JSON is always a syntax error (spec section 11 checks "not
        // valid JSON" first).
        if (duplicate_)
        {
            std::wstring quoted;
            WriteJsonString(*duplicate_, quoted);
            throw JsonParseError(JsonParseError::Reason::DuplicateMember, "Duplicate member name: " + ToUtf8(quoted));
        }
        return value;
    }

  private:
    struct Container
    {
        bool isObject = false;
        JsonArray elements;
        std::vector<JsonMember> members;
        // The name of the member whose value comes next.
        std::wstring name;
    };

    // Reads a whole value, and returns true. For an array or object that is
    // not empty, it opens it, goes to its first value, and returns false.
    bool ReadValueOrOpen(JsonValue &value)
    {
        if (index_ >= text_.size())
            ThrowSyntax("Unexpected end of text");
        switch (text_[index_])
        {
        case L'{':
        case L'[':
            break;
        case L'"':
            value = ReadString();
            return true;
        case L't':
            ReadLiteral(L"true");
            value = true;
            return true;
        case L'f':
            ReadLiteral(L"false");
            value = false;
            return true;
        case L'n':
            ReadLiteral(L"null");
            value = nullptr;
            return true;
        default:
            value = ReadNumber();
            return true;
        }

        const bool isObject = At(L'{');
        if (open_.size() >= MaxJsonDepth)
            throw JsonParseError(JsonParseError::Reason::TooDeep,
                                 "Arrays and objects nest deeper than " + std::to_string(MaxJsonDepth) + " levels");
        index_++;
        SkipWhitespace();
        if (At(isObject ? L'}' : L']'))
        {
            index_++;
            value = isObject ? JsonValue(JsonObject()) : JsonValue(JsonArray());
            return true;
        }
        Container container;
        container.isObject = isObject;
        if (isObject)
            container.name = ReadName();
        open_.push_back(std::move(container));
        return false;
    }

    // Reads a member's name and the colon after it.
    std::wstring ReadName()
    {
        if (!At(L'"'))
            ThrowSyntax("Expected a member name");
        std::wstring name = ReadString();
        SkipWhitespace();
        if (!At(L':'))
            ThrowSyntax("Expected ':'");
        index_++;
        SkipWhitespace();
        return name;
    }

    // Duplicates are neighbors once the names are sorted. This takes
    // O(n log n) comparisons whatever names the page chose.
    JsonValue MakeObject(std::vector<JsonMember> members)
    {
        std::vector<std::size_t> sorted(members.size());
        std::iota(sorted.begin(), sorted.end(), std::size_t{0});
        std::sort(sorted.begin(), sorted.end(),
                  [&](std::size_t a, std::size_t b) { return members[a].name < members[b].name; });
        const auto same = std::adjacent_find(sorted.begin(), sorted.end(), [&](std::size_t a, std::size_t b) {
            return members[a].name == members[b].name;
        });
        if (same != sorted.end())
        {
            // The message is dropped once the rest of the text is checked.
            if (!duplicate_)
                duplicate_ = std::move(members[*same].name);
            return nullptr;
        }
        JsonObject object;
        object.members_ = std::move(members);
        object.sorted_ = std::move(sorted);
        return object;
    }

    std::wstring ReadString()
    {
        index_++; // "
        std::wstring output;
        while (true)
        {
            // Everything up to the next special character is copied at once.
            const std::size_t start = index_;
            while (index_ < text_.size() && text_[index_] != L'"' && text_[index_] != L'\\' && text_[index_] >= L' ')
                index_++;
            output.append(text_.substr(start, index_ - start));
            if (index_ >= text_.size())
                ThrowSyntax("Unterminated string");
            const wchar_t c = text_[index_];
            if (c < L' ')
                ThrowSyntax("Unescaped control character in a string");
            index_++;
            if (c == L'"')
                return output;
            output.push_back(ReadEscape());
        }
    }

    // Reads what follows a backslash. Lone surrogates are kept, as JSON.parse
    // keeps them.
    wchar_t ReadEscape()
    {
        if (index_ >= text_.size())
            ThrowSyntax("Unterminated escape");
        switch (text_[index_++])
        {
        case L'"':
            return L'"';
        case L'\\':
            return L'\\';
        case L'/':
            return L'/';
        case L'b':
            return L'\b';
        case L'f':
            return L'\f';
        case L'n':
            return L'\n';
        case L'r':
            return L'\r';
        case L't':
            return L'\t';
        case L'u':
            break;
        default:
            ThrowSyntax("Invalid escape");
        }
        unsigned code = 0;
        for (int i = 0; i < 4; i++)
        {
            const wchar_t c = index_ < text_.size() ? text_[index_] : L'\0';
            unsigned digit = 0;
            if (c >= L'0' && c <= L'9')
                digit = c - L'0';
            else if (c >= L'a' && c <= L'f')
                digit = c - L'a' + 10;
            else if (c >= L'A' && c <= L'F')
                digit = c - L'A' + 10;
            else
                ThrowSyntax("Invalid \\u escape");
            code = code * 16 + digit;
            index_++;
        }
        return static_cast<wchar_t>(code);
    }

    JsonValue ReadNumber()
    {
        const auto inNumber = [](wchar_t c) {
            return (c >= L'0' && c <= L'9') || c == L'-' || c == L'+' || c == L'.' || c == L'e' || c == L'E';
        };
        const std::size_t start = index_;
        while (index_ < text_.size() && inNumber(text_[index_]))
            index_++;
        const std::wstring_view number = text_.substr(start, index_ - start);
        if (number.empty())
            ThrowSyntax("Unexpected character");
        if (!IsJsonNumber(number))
            ThrowSyntax("Invalid number");
        return JsonValue::FromNumberText(std::wstring(number));
    }

    void ReadLiteral(std::wstring_view word)
    {
        if (text_.substr(index_, word.size()) != word)
            ThrowSyntax("Invalid literal");
        index_ += word.size();
    }

    bool At(wchar_t c) const noexcept
    {
        return index_ < text_.size() && text_[index_] == c;
    }

    void SkipWhitespace() noexcept
    {
        while (At(L' ') || At(L'\t') || At(L'\n') || At(L'\r'))
            index_++;
    }

    [[noreturn]] void ThrowSyntax(const char *message) const
    {
        throw JsonParseError(JsonParseError::Reason::Syntax,
                             std::string(message) + " at offset " + std::to_string(index_));
    }

    std::wstring_view text_;
    std::size_t index_ = 0;
    std::vector<Container> open_;
    // The first duplicate member name found, if any.
    std::optional<std::wstring> duplicate_;
};

JsonValue JsonValue::Parse(std::wstring_view text)
{
    return Detail::JsonParser(text).Parse();
}

} // namespace SlimBridge
