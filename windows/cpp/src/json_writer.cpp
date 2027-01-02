//
// Writes JSON text.
//
// Copyright 2027 ProjectFlora
// SPDX-License-Identifier: Apache-2.0
//

#include "json_internal.h"

namespace SlimBridge::Detail
{

namespace
{

// A container being written, and its next item.
struct Frame
{
    const JsonArray *array;
    const JsonObject *object;
    std::size_t next;
};

} // namespace

JsonWriteOutcome WriteJson(const JsonValue &root, std::wstring &output, std::size_t maxDepth, std::uint64_t maxBytes)
{
    std::uint64_t left = maxBytes;
    // ASCII text is as many UTF-8 bytes as characters.
    const auto ascii = [&](std::wstring_view text) {
        if (text.size() > left)
            return false;
        output.append(text);
        left -= text.size();
        return true;
    };
    const auto string = [&](std::wstring_view text) {
        const std::optional<std::uint64_t> written = WriteJsonString(text, output, left);
        if (written)
            left -= *written;
        return written.has_value();
    };

    std::vector<Frame> open;
    const JsonValue *value = &root;
    while (true)
    {
        bool fits = true;
        switch (value->Type())
        {
        case JsonType::Null:
            fits = ascii(L"null");
            break;
        case JsonType::Bool:
            fits = ascii(value->AsBool() ? L"true" : L"false");
            break;
        case JsonType::Number:
            fits = ascii(value->NumberText());
            break;
        case JsonType::String:
            fits = string(value->AsString());
            break;
        case JsonType::Array:
            if (open.size() >= maxDepth)
                return JsonWriteOutcome::TooDeep;
            open.push_back({&value->AsArray(), nullptr, 0});
            fits = ascii(L"[");
            break;
        case JsonType::Object:
            if (open.size() >= maxDepth)
                return JsonWriteOutcome::TooDeep;
            open.push_back({nullptr, &value->AsObject(), 0});
            fits = ascii(L"{");
            break;
        }
        if (!fits)
            return JsonWriteOutcome::TooLarge;

        // Close what is complete, and go to the next value.
        while (true)
        {
            if (open.empty())
                return JsonWriteOutcome::Written;
            const Frame &top = open.back();
            if (top.next < (top.array ? top.array->size() : top.object->Size()))
                break;
            if (!ascii(top.array ? L"]" : L"}"))
                return JsonWriteOutcome::TooLarge;
            open.pop_back();
        }
        Frame &top = open.back();
        if (top.next > 0 && !ascii(L","))
            return JsonWriteOutcome::TooLarge;
        if (top.array)
        {
            value = &(*top.array)[top.next];
        }
        else
        {
            const JsonMember &member = top.object->begin()[static_cast<std::ptrdiff_t>(top.next)];
            if (!string(member.name) || !ascii(L":"))
                return JsonWriteOutcome::TooLarge;
            value = &member.value;
        }
        top.next++;
    }
}

std::optional<std::uint64_t> WriteJsonString(std::wstring_view value, std::wstring &output, std::uint64_t maxBytes)
{
    if (maxBytes < 2)
        return std::nullopt;
    output.push_back(L'"');
    std::uint64_t bytes = 1;
    // Room for the closing quote is kept at every step.
    const std::uint64_t limit = maxBytes - 1;
    // Appends text when its size in UTF-8 fits.
    const auto append = [&](std::wstring_view text, std::uint64_t size) {
        if (size > limit - bytes)
            return false;
        output.append(text);
        bytes += size;
        return true;
    };
    for (std::size_t i = 0; i < value.size(); i++)
    {
        const wchar_t c = value[i];
        const bool pair =
            c >= 0xD800 && c <= 0xDBFF && i + 1 < value.size() && value[i + 1] >= 0xDC00 && value[i + 1] <= 0xDFFF;
        bool fits = false;
        if (pair)
        {
            fits = append(value.substr(i, 2), 4);
            i++;
        }
        else if (c == L'"')
            fits = append(L"\\\"", 2);
        else if (c == L'\\')
            fits = append(L"\\\\", 2);
        else if (c == L'\b')
            fits = append(L"\\b", 2);
        else if (c == L'\f')
            fits = append(L"\\f", 2);
        else if (c == L'\n')
            fits = append(L"\\n", 2);
        else if (c == L'\r')
            fits = append(L"\\r", 2);
        else if (c == L'\t')
            fits = append(L"\\t", 2);
        else if (c < L' ' || (c >= 0xD800 && c <= 0xDFFF))
        {
            // A control character or a lone surrogate.
            constexpr wchar_t hex[] = L"0123456789abcdef";
            const wchar_t escape[] = {L'\\', L'u', hex[c >> 12], hex[(c >> 8) & 15], hex[(c >> 4) & 15], hex[c & 15]};
            fits = append(std::wstring_view(escape, 6), 6);
        }
        else
            fits = append(value.substr(i, 1), c < 0x80 ? 1 : c < 0x800 ? 2 : 3);
        if (!fits)
            return std::nullopt;
    }
    output.push_back(L'"');
    return bytes + 1;
}

} // namespace SlimBridge::Detail
