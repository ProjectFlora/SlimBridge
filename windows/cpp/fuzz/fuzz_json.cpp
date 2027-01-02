//
// A libFuzzer target for the strict JSON parser. Each input is read as UTF-16,
// and again as Latin-1, in which libFuzzer finds JSON syntax more easily. What
// the parser accepts must read back as the same value from its own text.
//
// Copyright 2027 ProjectFlora
// SPDX-License-Identifier: Apache-2.0
//

#include "json_internal.h"

#include <cstdlib>
#include <cstring>

using namespace SlimBridge;

namespace
{

void Check(bool condition)
{
    if (!condition)
        std::abort();
}

// Reads the numbers in value, the conversions being parsers of their own.
void ReadNumbers(const JsonValue &value)
{
    std::vector<const JsonValue *> pending{&value};
    while (!pending.empty())
    {
        const JsonValue &next = *pending.back();
        pending.pop_back();
        if (next.Type() == JsonType::Array)
        {
            for (const JsonValue &element : next.AsArray())
                pending.push_back(&element);
        }
        else if (next.Type() == JsonType::Object)
        {
            for (const JsonMember &member : next.AsObject())
            {
                Check(next.AsObject().Find(member.name) == &member.value);
                pending.push_back(&member.value);
            }
        }
        else if (next.Type() == JsonType::Number)
        {
            const std::optional<std::int64_t> integer = next.ToInt64();
            const double number = next.ToDouble();
            Check(!integer || static_cast<double>(*integer) == number);
        }
    }
}

void Run(std::wstring_view text)
{
    JsonValue value;
    try
    {
        value = JsonValue::Parse(text);
    }
    catch (const JsonParseError &)
    {
        return;
    }
    ReadNumbers(value);
    std::wstring written;
    Check(Detail::WriteJson(value, written, Detail::MaxJsonDepth, UINT64_MAX) == Detail::JsonWriteOutcome::Written);
    Check(JsonValue::Parse(written) == value);
}

} // namespace

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t *data, std::size_t size)
{
    std::wstring wide(size / sizeof(wchar_t), L'\0');
    if (!wide.empty())
        std::memcpy(wide.data(), data, wide.size() * sizeof(wchar_t));
    Run(wide);
    Run(std::wstring(data, data + size));
    return 0;
}
