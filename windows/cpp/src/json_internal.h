//
// The parser and the writer behind slimbridge/json.h.
//
// Copyright 2027 ProjectFlora
// SPDX-License-Identifier: Apache-2.0
//

#pragma once

#include "slimbridge/json.h"

namespace SlimBridge::Detail
{

// The nesting limit: the minimum the protocol requires (spec section 10).
inline constexpr std::size_t MaxJsonDepth = 512;

// Whether text is -?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?
bool IsJsonNumber(std::wstring_view text) noexcept;

// How WriteJson ended. The output is incomplete unless it is Written.
enum class JsonWriteOutcome
{
    Written,
    TooDeep,
    TooLarge,
};

// Appends the JSON text of value to output, without recursion. It stops as
// soon as arrays and objects nest deeper than maxDepth, or the text passes
// maxBytes in UTF-8. The byte limit bounds the work for a value that is small
// in memory but large as text, such as one array shared many times.
JsonWriteOutcome WriteJson(const JsonValue &value, std::wstring &output, std::size_t maxDepth, std::uint64_t maxBytes);

// Appends value as a JSON string, escaped as JSON.stringify does. Returns its
// size in UTF-8, or nothing, with the output incomplete, when it does not fit
// in maxBytes.
std::optional<std::uint64_t> WriteJsonString(std::wstring_view value, std::wstring &output,
                                             std::uint64_t maxBytes = UINT64_MAX);

} // namespace SlimBridge::Detail
