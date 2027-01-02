//
// The JSON value, the strict parser, and the writer.
//
// Copyright 2027 ProjectFlora
// SPDX-License-Identifier: Apache-2.0
//

// First, with the macros of windows.h (min, max, GetObject), as in an app.
#include <windows.h>

#include "slimbridge/json.h"

#include "json_internal.h"
#include "test.h"

#include <cmath>
#include <limits>
#include <thread>

using namespace SlimBridge;
using Detail::JsonWriteOutcome;
using Reason = JsonParseError::Reason;

static_assert(std::is_nothrow_move_constructible_v<JsonValue>);
static_assert(!std::is_convertible_v<const char *, JsonValue>);
static_assert(!std::is_convertible_v<void *, JsonValue>);
static_assert(!std::is_convertible_v<wchar_t, JsonValue>);

namespace
{

std::optional<Reason> ParseProblem(std::wstring_view text)
{
    try
    {
        JsonValue::Parse(text);
        return std::nullopt;
    }
    catch (const JsonParseError &error)
    {
        return error.Kind();
    }
}

std::wstring Repeat(std::wstring_view text, std::size_t count)
{
    std::wstring result;
    result.reserve(text.size() * count);
    for (std::size_t i = 0; i < count; i++)
        result += text;
    return result;
}

std::wstring Quoted(std::wstring_view text)
{
    std::wstring output;
    Detail::WriteJsonString(text, output);
    return output;
}

} // namespace

TEST(ParsesValidJson)
{
    for (const wchar_t *text :
         {L"null", L"true", L"false", L"0", L"-0", L"42", L"-0.5", L"1e3", L"1E+3", L"\"a\\nb\"", L"[]", L"{}",
          L"[1, [2, [3]]]", L"{\"a\":1,\"b\":\"two\",\"c\":null}", L" \t\r\n[ 1 , { \"a\" : [ ] } ] "})
        CHECK(!ParseProblem(text));
}

TEST(RejectsInvalidJsonAsSyntax)
{
    for (const wchar_t *text : {L"",
                                L" ",
                                L"nulll",
                                L"nul",
                                L"tru",
                                L"\"unterminated",
                                L"\"bad\\escape\"",
                                L"\"raw\nnewline\"",
                                L"\"\\",
                                L"\"\\u12\"",
                                L"\"\\u12g4\"",
                                L"01",
                                L"-",
                                L"1.",
                                L".5",
                                L"1e",
                                L"+1",
                                L"--1",
                                L"[1,]",
                                L"[,1]",
                                L"[",
                                L"[1",
                                L"{",
                                L"{a:1}",
                                L"{\"a\"",
                                L"{\"a\":",
                                L"{\"a\":1",
                                L"{\"a\":1,}",
                                L"{\"a\" 1}",
                                L"{} {}",
                                L"[1 2]",
                                L"[1}",
                                L"{\"a\":1]",
                                L"]",
                                L"\xFEFF{}",
                                L"\x00A0{}",
                                L"NaN"})
        CHECK(ParseProblem(text) == Reason::Syntax);
    CHECK(ParseProblem(std::wstring_view(L"1\0", 2)) == Reason::Syntax);
    CHECK(ParseProblem(std::wstring_view(L"\"\0\"", 3)) == Reason::Syntax);
}

TEST(DetectsDuplicateMembersAtAnyDepth)
{
    CHECK(ParseProblem(L"{\"a\":1,\"a\":2}") == Reason::DuplicateMember);
    CHECK(ParseProblem(L"{\"a\":1,\"b\":2,\"a\":1}") == Reason::DuplicateMember);
    CHECK(ParseProblem(L"{\"a\":{\"b\":[1,{\"c\":null,\"c\":1}]}}") == Reason::DuplicateMember);
    CHECK(ParseProblem(L"{\"\":1,\"\":2}") == Reason::DuplicateMember);
    CHECK(ParseProblem(L"{\"a\":1,\"\\u0061\":2}") == Reason::DuplicateMember);
    CHECK(!ParseProblem(L"{\"a\":{\"a\":1},\"A\":2}"));
}

TEST(ReportsADuplicateOnlyOnceTheTextIsValidJson)
{
    // "Not valid JSON" comes first in spec section 11.
    CHECK(ParseProblem(L"{\"a\":1,\"a\":2,}") == Reason::Syntax);
    CHECK(ParseProblem(L"[{\"a\":1,\"a\":2}") == Reason::Syntax);
}

TEST(NamesTheDuplicateInUtf8)
{
    try
    {
        JsonValue::Parse(L"{\"\\u3042\\ud83d\\ude00\\ud800\":1,\"\\u3042\\ud83d\\ude00\\ud800\":2}");
        CHECK(false);
    }
    catch (const JsonParseError &error)
    {
        CHECK(std::string(error.what()) == "Duplicate member name: \"\xE3\x81\x82\xF0\x9F\x98\x80\\ud800\"");
    }
}

TEST(KeepsAndComparesLoneSurrogates)
{
    for (const std::wstring name : {L"\\ud800", L"\xD800"}) // Escaped and raw.
    {
        const JsonValue value = JsonValue::Parse(L"{\"" + name + L"\":1,\"\\udc00\":2,\"\xFFFD\":3}");
        CHECK(value.AsObject().Size() == 3);
        CHECK(value.AsObject().Find(L"\xD800") != nullptr);
        CHECK(ParseProblem(L"{\"" + name + L"\":1,\"\\ud800\":2}") == Reason::DuplicateMember);
    }
}

TEST(LimitsTheNestingTo512Levels)
{
    CHECK(!ParseProblem(Repeat(L"[", 512) + Repeat(L"]", 512)));
    CHECK(ParseProblem(Repeat(L"[", 513) + Repeat(L"]", 513)) == Reason::TooDeep);
    CHECK(!ParseProblem(Repeat(L"{\"a\":", 511) + L"{}" + Repeat(L"}", 511)));
    CHECK(ParseProblem(Repeat(L"{\"a\":", 512) + L"{}" + Repeat(L"}", 512)) == Reason::TooDeep);
    // Siblings do not add up.
    CHECK(!ParseProblem(L"[" + Repeat(L"[],", 2000) + L"[]]"));
    // It stops at the limit, without reading the rest.
    CHECK(ParseProblem(Repeat(L"[", 1'000'000)) == Reason::TooDeep);
}

TEST(ReadsManyMembers)
{
    // Close to the largest number of members in a 1 MiB message. Names are in
    // descending order, and a quadratic check would not end in time.
    std::wstring text = L"{";
    for (int i = 100'000; i > 0; i--)
        text += L"\"" + std::to_wstring(i) + L"\":0,";
    const JsonValue value = JsonValue::Parse(text + L"\"last\":1}");
    CHECK(value.AsObject().Size() == 100'001);
    CHECK(value.AsObject().begin()->name == L"100000");
    CHECK(value.AsObject().Find(L"last")->ToInt32() == 1);
    CHECK(ParseProblem(text + L"\"1\":1}") == Reason::DuplicateMember);
}

TEST(NumbersKeepTheirText)
{
    const JsonValue value = JsonValue::Parse(L"1.500");
    CHECK(value.NumberText() == L"1.500");
    CHECK(value.ToDouble() == 1.5);
    CHECK(value.ToJsonText() == L"1.500");
    CHECK(JsonValue::Parse(L"1") != JsonValue::Parse(L"1.0"));
    CHECK(JsonValue::FromNumberText(L"1e3").ToInt32() == 1000);
    CHECK_THROWS(std::invalid_argument, JsonValue::FromNumberText(L"1e"));
    CHECK_THROWS(std::invalid_argument, JsonValue::FromNumberText(L""));
}

TEST(ReadsIntegersExactly)
{
    const auto int32 = [](const wchar_t *text) { return JsonValue::Parse(text).ToInt32(); };
    const auto int64 = [](const wchar_t *text) { return JsonValue::Parse(text).ToInt64(); };
    CHECK(int32(L"42") == 42);
    CHECK(int32(L"1.0") == 1);
    CHECK(int32(L"1e0") == 1);
    CHECK(int32(L"0.05e2") == 5);
    CHECK(int32(L"1200e-2") == 12);
    CHECK(int32(L"-0") == 0);
    CHECK(int32(L"0e999999999999") == 0);
    CHECK(int32(L"2147483647") == INT32_MAX);
    CHECK(int32(L"-2147483648") == INT32_MIN);
    CHECK(!int32(L"2147483648"));
    CHECK(!int32(L"1.5"));
    CHECK(!int32(L"1e-999999999999"));
    CHECK(!int32(L"1e999999999999"));
    CHECK(!int32(L"99999999999999999999"));
    CHECK(int64(L"9223372036854775807") == INT64_MAX);
    CHECK(!int64(L"9223372036854775808"));
    CHECK(int64(L"-9223372036854775808") == INT64_MIN);
    CHECK(!int64(L"-9223372036854775809"));
    CHECK(!int64(L"9999999999999999999"));
}

TEST(ReadsDoubles)
{
    const auto read = [](const wchar_t *text) { return JsonValue::Parse(text).ToDouble(); };
    const double infinity = std::numeric_limits<double>::infinity();
    CHECK(read(L"-0.5") == -0.5);
    CHECK(read(L"1E+3") == 1000);
    CHECK(std::signbit(read(L"-0")));
    CHECK(read(L"1e400") == infinity);
    CHECK(read(L"-1e400") == -infinity);
    CHECK(read(L"1e-400") == 0);
    CHECK(read(L"0e999") == 0);
    CHECK(read(L"0.0000000001e-400") == 0);
}

TEST(WritesNumbers)
{
    CHECK(JsonValue(3).ToJsonText() == L"3");
    CHECK(JsonValue(-3L).ToJsonText() == L"-3");
    CHECK(JsonValue(UINT64_MAX).ToJsonText() == L"18446744073709551615");
    CHECK(JsonValue(3.0).ToJsonText() == L"3");
    CHECK(JsonValue(-0.0).ToJsonText() == L"0");
    CHECK(JsonValue(0.5f).ToJsonText() == L"0.5");
    for (const double value : {0.1, 1e300, 5e-324, -1.7976931348623157e308, 9007199254740992.0, 1e-7})
    {
        const JsonValue written = JsonValue::Parse(JsonValue(value).ToJsonText());
        CHECK(written.ToDouble() == value);
    }
    CHECK_THROWS(std::invalid_argument, JsonValue(std::numeric_limits<double>::infinity()));
    CHECK_THROWS(std::invalid_argument, JsonValue(std::numeric_limits<double>::quiet_NaN()));
}

TEST(WritesStringsTheWayJsonStringifyDoes)
{
    CHECK(Quoted(L"a\"b\\c\n\r\t\b\f/") == L"\"a\\\"b\\\\c\\n\\r\\t\\b\\f/\"");
    CHECK(Quoted(std::wstring_view(L"\0\x1f", 2)) == L"\"\\u0000\\u001f\"");
    CHECK(Quoted(L"\xD800") == L"\"\\ud800\"");
    CHECK(Quoted(L"\xDE00\xD83D") == L"\"\\ude00\\ud83d\"");
    CHECK(Quoted(L"\xD83D\xDE00") == L"\"\xD83D\xDE00\"");
    CHECK(Quoted(L"\x3042\x20AC") == L"\"\x3042\x20AC\"");
}

TEST(MeasuresStringsInUtf8)
{
    const auto size = [](std::wstring_view text, std::uint64_t maxBytes) {
        std::wstring output;
        return Detail::WriteJsonString(text, output, maxBytes);
    };
    // 1, 2, 3, and 4 bytes, an escape of 6, and the quotes.
    const std::wstring_view text = L"a\x00E9\x3042\xD83D\xDE00\xD800";
    CHECK(size(text, UINT64_MAX) == 18);
    CHECK(size(text, 18) == 18);
    for (std::uint64_t limit = 0; limit < 18; limit++)
        CHECK(!size(text, limit));
}

TEST(TheWriterStopsAtItsLimits)
{
    JsonValue value = 1;
    for (int i = 0; i < 10; i++)
        value = JsonArray{value};
    const auto write = [](const JsonValue &written, std::size_t maxDepth, std::uint64_t maxBytes) {
        std::wstring output;
        const JsonWriteOutcome outcome = Detail::WriteJson(written, output, maxDepth, maxBytes);
        CHECK(output.size() <= maxBytes);
        return outcome;
    };
    CHECK(write(value, 9, UINT64_MAX) == JsonWriteOutcome::TooDeep);
    CHECK(write(value, 10, UINT64_MAX) == JsonWriteOutcome::Written);

    const std::wstring text = L"{\"a\":[1,true,null],\"b\":{\"c\":\"d\"}}";
    value = JsonValue::Parse(text);
    CHECK(write(value, 10, text.size()) == JsonWriteOutcome::Written);
    for (std::uint64_t limit = 0; limit < text.size(); limit++)
        CHECK(write(value, 10, limit) == JsonWriteOutcome::TooLarge);

    // Small in memory, 2^60 elements as text.
    value = 1;
    for (int i = 0; i < 60; i++)
        value = JsonArray{value, value};
    CHECK(write(value, 100, 1000) == JsonWriteOutcome::TooLarge);
}

TEST(ObjectsKeepTheirMemberOrder)
{
    const std::wstring text = L"{\"b\":1,\"a\":2,\"c\":3}";
    CHECK(JsonValue::Parse(text).ToJsonText() == text);

    JsonObject object{{L"b", 1}, {L"a", 2}, {L"b", 3}};
    CHECK(JsonValue(object).ToJsonText() == L"{\"b\":3,\"a\":2}");
    object.Set(L"a", nullptr);
    object.Set(L"0", L"x");
    CHECK(JsonValue(object).ToJsonText() == L"{\"b\":3,\"a\":null,\"0\":\"x\"}");
    CHECK(object.Find(L"c") == nullptr);
    CHECK(object.Find(L"a")->IsNull());
}

TEST(ValuesCompareByContent)
{
    const auto parse = [](const wchar_t *text) { return JsonValue::Parse(text); };
    CHECK(parse(L"{\"a\":[1,null],\"b\":true}") == parse(L"{\"b\":true,\"a\":[1,null]}"));
    CHECK(parse(L"{\"a\":[1,null]}") != parse(L"{\"a\":[1]}"));
    CHECK(parse(L"{\"a\":1}") != parse(L"{\"b\":1}"));
    CHECK(parse(L"[true]") != parse(L"[false]"));
    CHECK(parse(L"\"1\"") != parse(L"1"));
    CHECK(JsonObject({{L"a", 1}}) == parse(L"{\"a\":1}").AsObject());
}

TEST(ComparesSharedPartsOnce)
{
    // Small in memory, 2^60 leaves when every path is followed.
    const auto build = [](int leaf) {
        JsonValue value = leaf;
        for (int i = 0; i < 30; i++)
        {
            value = JsonArray{value, value};
            value = JsonObject{{L"a", value}, {L"b", value}};
        }
        return value;
    };
    CHECK(build(1) == build(1));
    CHECK(build(1) != build(2));
}

TEST(ComparesDifferentlySharedPartsOnce)
{
    // Equal values that share their children on alternating levels. One starts
    // with a shared level and the other with a separate one, so that in every
    // pair of containers one side has a single owner.
    const auto build = [](int leaf, int first, bool objects) {
        const auto clone = [](const JsonValue &value) {
            return value.Type() == JsonType::Array ? JsonValue(JsonArray(value.AsArray()))
                                                   : JsonValue(JsonObject(value.AsObject()));
        };
        JsonValue value = JsonArray{leaf};
        for (int i = 0; i < 60; i++)
        {
            const bool shared = (i + first) % 2 == 0;
            const JsonValue a = shared ? value : clone(value);
            const JsonValue b = shared ? value : clone(value);
            value = objects ? JsonValue(JsonObject{{L"a", a}, {L"b", b}}) : JsonValue(JsonArray{a, b});
        }
        return value;
    };
    for (const bool objects : {false, true})
    {
        CHECK(build(1, 0, objects) == build(1, 1, objects));
        CHECK(build(1, 0, objects) != build(2, 1, objects));
    }
}

TEST(ReadingAnotherTypeThrows)
{
    const JsonValue value;
    CHECK(value.Type() == JsonType::Null);
    CHECK_THROWS(JsonTypeError, value.AsBool());
    CHECK_THROWS(JsonTypeError, value.AsString());
    CHECK_THROWS(JsonTypeError, value.AsArray());
    CHECK_THROWS(JsonTypeError, value.AsObject());
    CHECK_THROWS(JsonTypeError, value.NumberText());
    CHECK_THROWS(JsonTypeError, value.ToInt32());
    CHECK_THROWS(JsonTypeError, value.ToDouble());
}

TEST(MovingLeavesNull)
{
    JsonValue value = JsonArray{1, L"x"};
    const JsonValue moved = std::move(value);
    CHECK(value.IsNull());
    CHECK(moved.AsArray().size() == 2);

    // A value can be replaced with a part of itself.
    JsonValue nested = JsonArray{JsonValue(JsonArray{L"inner"})};
    nested = nested.AsArray()[0];
    CHECK(nested.ToJsonText() == L"[\"inner\"]");
}

TEST(AnObjectCanBeReplacedWithAPartOfItself)
{
    JsonObject object{{L"z", JsonObject{{L"b", 1}, {L"a", L"a string too long to be stored inline"}}}, {L"y", 2}};
    object = object.Find(L"z")->AsObject();
    CHECK(JsonValue(object).ToJsonText() == L"{\"b\":1,\"a\":\"a string too long to be stored inline\"}");
    CHECK(object.Find(L"a") != nullptr);
    CHECK(object.Find(L"b") != nullptr);
    CHECK(object.Find(L"z") == nullptr);

    const JsonObject moved = std::move(object);
    CHECK(moved.Size() == 2);
    CHECK(object.Size() == 0);
    CHECK(object.Find(L"a") == nullptr);
}

TEST(NestingTakesNoStack)
{
    const auto build = [] {
        JsonValue value;
        for (int i = 0; i < 100'000; i++)
            value = i % 2 == 0 ? JsonValue(JsonArray{value}) : JsonValue(JsonObject{{L"a", value}});
        return value;
    };
    JsonValue left = build();
    const JsonValue right = build();
    CHECK(left == right);
    CHECK(left.ToJsonText().size() == 50'000 * 2 + 50'000 * 6 + 4);
    const JsonValue shared = left;
    left = nullptr;
    CHECK(shared == right);
}

TEST(DestroyingSharedSiblingsTakesNoStack)
{
    JsonValue value;
    for (int i = 0; i < 100'000; i++)
        value = i % 2 == 0 ? JsonValue(JsonArray{value, value}) : JsonValue(JsonObject{{L"a", value}, {L"b", value}});
    value = nullptr;
    CHECK(value.IsNull());
}

TEST(CopiesAreReleasedOnAnyThread)
{
    for (int round = 0; round < 50; round++)
    {
        JsonValue value = JsonValue::Parse(Repeat(L"[1,{\"a\":", 200) + L"[]" + Repeat(L"}]", 200));
        std::vector<std::thread> threads;
        for (int i = 0; i < 4; i++)
            threads.emplace_back([copy = value]() mutable {
                CHECK(copy.AsArray().size() == 2);
                copy = nullptr;
            });
        value = nullptr;
        for (std::thread &thread : threads)
            thread.join();
    }
}

TEST(DeepCopiesAreReleasedOnAnyThread)
{
    for (int round = 0; round < 5; round++)
    {
        JsonValue value;
        for (int i = 0; i < 50'000; i++)
            value = JsonArray{value, value};
        std::vector<std::thread> threads;
        for (int i = 0; i < 4; i++)
            threads.emplace_back([copy = value]() mutable { copy = nullptr; });
        value = nullptr;
        for (std::thread &thread : threads)
            thread.join();
    }
}

int main()
{
    return SlimBridge::Tests::RunAll();
}
