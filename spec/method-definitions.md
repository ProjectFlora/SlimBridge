# SlimBridge Method Definition Format

This document defines the **method definition file**: the shared,
language-neutral description of one native module — its methods, their params
and results, its events, and the application error codes its methods may
answer with — in terms of the [protocol](protocol.md). The native tools emit
these files (the Swift macros and the Kotlin KSP processor), and the
TypeScript generator in the [`js/`](../js/) package reads them to produce
typed wrappers for `bridge.call` and `bridge.on`.

A method definition file is a **build-time artifact**: it is never sent over
the bridge, and it is never bundled into web content. What the page receives
is the generated types, not the file.

The key words "MUST", "MUST NOT", "SHOULD", "SHOULD NOT", and "MAY" are to be
interpreted as described in [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119)
and [RFC 8174](https://www.rfc-editor.org/rfc/rfc8174) when, and only when,
they appear in all capitals.

Status: format 1, final. Changes follow [Format versioning](#11-format-versioning).

## Contents

1. [Purpose and scope](#1-purpose-and-scope)
2. [The file](#2-the-file)
3. [Document structure](#3-document-structure)
4. [Methods](#4-methods)
5. [Events](#5-events)
6. [Type expressions](#6-type-expressions)
7. [Optional and nullable members](#7-optional-and-nullable-members)
8. [Type mapping](#8-type-mapping)
9. [Error codes](#9-error-codes)
10. [Placement in an app's build](#10-placement-in-an-apps-build)
11. [Format versioning](#11-format-versioning)
12. [Validation](#12-validation)
13. [Examples](#13-examples)

## 1. Purpose and scope

The protocol fixes what travels on the wire: the messages of
[protocol.md](protocol.md). A method definition file describes the **surface
of one native module** in terms of that wire: which methods the native side
registers and the shape of their params and results, which events the native
side emits and their payloads, and which application error codes each method
may answer with.

| Role | Who | When |
|---|---|---|
| Producer | The native tools: the Swift macros ([#54](https://github.com/ProjectFlora/SlimBridge/issues/54)) and the Kotlin KSP processor ([#55](https://github.com/ProjectFlora/SlimBridge/issues/55)) | Build time, from the code that declares the module |
| Consumer | The TypeScript generator ([#56](https://github.com/ProjectFlora/SlimBridge/issues/56)) | Build time, to generate types for the [`js/`](../js/) package |

- The scope is the **methods the native side registers** — the page calls
  them ([Both directions](protocol.md#12-both-directions)) — and the
  **events the native side emits** ([Events](protocol.md#6-events)). Methods
  the JS side handles (`bridge.handle`) are declared in JS code, not by a
  native tool, and are out of scope for format 1. The optional-member rule
  of [Format versioning](#11-format-versioning) allows a later extension
  without a new format version.
- The protocol stays the single source of truth for the wire; where the two
  documents could disagree, the protocol wins. Names follow
  [Method and event names](protocol.md#8-method-and-event-names), params,
  results, and events follow [Requests](protocol.md#4-requests),
  [Responses](protocol.md#5-responses), and [Events](protocol.md#6-events),
  and error codes follow [Errors](protocol.md#9-errors).

## 2. The file

- One JSON file ([RFC 8259](https://www.rfc-editor.org/rfc/rfc8259)) per
  module, named `{module}.json`, where `{module}` is the module name: the
  first segment of the method and event names it defines, and the unit of
  registration and access control.
- The `slimbridge` module is reserved for the protocol itself
  ([Method and event names](protocol.md#8-method-and-event-names)): a file
  MUST NOT define it.
- A file is **self-contained**: every type it references is declared in its
  own `$defs` ([Document structure](#3-document-structure)). There are no
  cross-file or cross-module references, so files generate, check in, and
  regenerate independently.
- Files are UTF-8. Member names are case-sensitive.

## 3. Document structure

| Member | Type | Required | Meaning |
|---|---|---|---|
| `format` | integer | Yes | The format version this file uses: `1` for this document ([Format versioning](#11-format-versioning)) |
| `module` | string | Yes | The module name: one lowerCamelCase segment per [protocol §8](protocol.md#8-method-and-event-names), never `slimbridge` |
| `methods` | object | Yes | The method definitions, keyed by member name; may be empty ([Methods](#4-methods)) |
| `events` | object | Yes | The event definitions, keyed by member name; may be empty ([Events](#5-events)) |
| `$defs` | object | No | The named types ([Type expressions](#6-type-expressions)), keyed by PascalCase names |

- The keys of `methods` and `events` are **member names**: the part after the
  dot of `module.member`. They follow the same segment rule as the module
  name, and the full name they form MUST be a valid name per
  [protocol §8](protocol.md#8-method-and-event-names): two or more segments,
  at most 128 characters. The validation tool checks the length.
- Methods and events are separate namespaces
  ([protocol §8](protocol.md#8-method-and-event-names)): a module MAY have a
  method and an event with the same member name.
- **Unknown members**: consumers MUST ignore members not listed here in the
  document, in a method definition, or in an event definition, and senders
  MUST NOT add members this document does not define — the rule that
  [Message kinds](protocol.md#3-message-kinds) states for wire messages. It
  is what lets a revision add optional members
  ([Format versioning](#11-format-versioning)). Type expressions are the
  exception: their shapes are a closed subset
  ([Type expressions](#6-type-expressions)).

## 4. Methods

A method definition describes one method the native side registers. The page
calls it, and the native side answers with exactly one response
([Requests](protocol.md#4-requests)).

| Member | Type | Required | Meaning |
|---|---|---|---|
| `params` | type expression ([§6](#6-type-expressions)) | No | The type of the `params` object: a record or a map after resolving `$ref`s. Absent means the method takes no parameters: an absent `params` and `{}` are the same. Protocol §4 allows an object only, never an array or `null` ([protocol §4](protocol.md#4-requests)) |
| `result` | type expression ([§6](#6-type-expressions)) | Yes | The type of the result. A method that returns nothing uses `{"type": "null"}` and answers with `"result": null` ([protocol §5](protocol.md#5-responses)) |
| `errors` | array of integers | No | The application error codes this method may answer with ([Error codes](#9-error-codes)): positive, unique |
| `description` | string | No | A human-readable description, for example for generated documentation |

- `result` is required: every method declares its result type, even one that
  returns nothing. "Returns nothing" stays explicit instead of implied by an
  absent member, matching the protocol's rule that success is always explicit
  ([protocol §5](protocol.md#5-responses)).

## 5. Events

An event definition describes one event the native side emits
([Events](protocol.md#6-events)). An event is one-way and never answered.

| Member | Type | Required | Meaning |
|---|---|---|---|
| `data` | type expression ([§6](#6-type-expressions)) | No | The type of the payload. Absent means the event carries no payload; a `data` type of `{"type": "null"}` means the payload is `null` |
| `description` | string | No | A human-readable description, for example for generated documentation |

- Absent `data` and `data` of type `null` are different, and the format keeps
  the difference the protocol draws ([Events](protocol.md#6-events)): the
  first carries no payload, the second carries the payload `null`. Consumers
  MUST NOT collapse the two ([§7](#7-optional-and-nullable-members)).

## 6. Type expressions

A **type expression** describes one JSON value: a method's `params` and
`result`, an event's `data`, and the values inside `$defs`.

Type expressions are a **closed subset** of JSON Schema draft 2020-12:
exactly the shapes below are valid, and each shape allows only the members it
shows. Anything else — another keyword, another combination of members, a bare
`{"type": "object"}` — is invalid. Adding or changing a shape is a format
version change ([Format versioning](#11-format-versioning)), not a revision.

| Shape | Example | Meaning |
|---|---|---|
| Scalar | `{"type": "integer"}` | One JSON type: `null`, `boolean`, `integer`, `number`, or `string` |
| String enum | `{"type": "string", "enum": ["info", "warn"]}` | A string equal to one of the listed values: one or more, unique |
| Integer enum | `{"type": "integer", "enum": [0, 1, 2]}` | An integer equal to one of the listed values: one or more, unique |
| Array | `{"type": "array", "items": {"type": "string"}}` | A JSON array whose elements all have the `items` type |
| Record | `{"type": "object", "properties": {"a": {"type": "integer"}}, "required": ["a"]}` | A JSON object with named members (below) |
| Map | `{"type": "object", "additionalProperties": {"type": "number"}}` | A JSON object whose members all have one type |
| Reference | `{"$ref": "#/$defs/Status"}` | A named type from the same file's `$defs` |
| Nullable | `{"anyOf": [{"type": "string"}, {"type": "null"}]}` | A value of the other branch's type, or `null` |

The rules:

- **Record members**: the keys of `properties` are member names and follow
  the same lowerCamelCase segment rule as method member names. `required`
  lists the members that MUST be present in the JSON object; a member whose
  name is not in `required` is **optional**
  ([§7](#7-optional-and-nullable-members)). `required` is itself optional:
  absent means no required members. Every name in `required` MUST be a key of
  `properties`. A record (`properties`) and a map (`additionalProperties`)
  are exclusive: an object is one or the other.
- **References**: a `$ref` value is `#/$defs/Name`, and `Name` MUST be a key
  of the same file's `$defs`, which may be absent — then no `$ref` is valid.
  References MAY be recursive, with one limit: a cycle of references MUST
  pass through a structural type — a record, a map, or an array. A cycle of
  pure aliases and nullable wrappers (`Loop` referencing itself, directly or
  through other aliases) is invalid: the mapping would generate
  `type Loop = Loop`, which TypeScript rejects. Recursion through a record,
  as in the `Reading` example ([§13](#13-examples)), is fine. A name is
  PascalCase: it matches `^[A-Z][A-Za-z0-9]*$`. A file never references
  another file.
- **Nullable**: `anyOf` holds exactly two branches, exactly one of which is
  `{"type": "null"}`; the other is any type expression but MUST NOT itself be
  nullable, directly or through a `$ref`: a branch that references a `$defs`
  entry whose expression is nullable — an `anyOf`, or `{"type": "null"}`
  itself — is invalid too. The branch order does not matter. This is the only
  union the subset allows.
- **Numbers**: `integer` is a JSON number whose value has no fractional part:
  `1`, `1.0`, and `1e0` all denote the integer 1, and `1.5` does not.
  Integrality is defined by numeric value, not by spelling: the schema
  validates parsed values, and `JSON.parse` yields the same value for `1e0`
  and `1`, so no consumer can consistently enforce one spelling. `number` is
  any JSON number. JSON numbers are IEEE 754 double-precision values, and
  JavaScript loses integer precision above 2^53−1
  (`Number.MAX_SAFE_INTEGER`): apps SHOULD keep `integer` values within that
  range on the wire. An integer enum declaration is bounded: `JSON.parse`
  collapses integers above that range onto the same double, so two distinct
  declared members could lose their distinction on the wire — the schema
  requires every enum item to be a safe integer, from -9007199254740991 to
  9007199254740991.
- **Not in the subset (format 1)**: an "any" type (an empty schema), a bare
  `{"type": "object"}` (an object of any shape), a `type` array such as
  `["string", "null"]` (use the nullable shape), a union of two or more
  non-null types, and references to other files.

## 7. Optional and nullable members

The format distinguishes two different kinds of "maybe" for a record member
and for an event payload, and consumers MUST keep them apart:

| Kind | In the file | On the wire | TypeScript |
|---|---|---|---|
| Optional | the name is not in `required` | the member MAY be absent | `member?: T` |
| Nullable | the nullable type expression | the member, when present, MAY be `null` | `member: T \| null` |
| Optional and nullable | not in `required`, and the nullable type expression | MAY be absent, or present as `null` | `member?: T \| null` |

- A method's `result` is never optional: every method answers with exactly one
  response ([protocol §4](protocol.md#4-requests)), and a method that returns
  nothing declares `{"type": "null"}` and answers with `"result": null`
  ([protocol §5](protocol.md#5-responses)).
- An event's `data` follows the protocol's distinction
  ([protocol §6](protocol.md#6-events)): absent `data` carries no payload, and
  `data` of type `null` carries the payload `null`. Generated listeners MUST
  tell the two apart where the platform API can express it.
- An explicit `null` is not a valid state for an optional, non-nullable
  member: its wire states are absence and the value. A decoder SHOULD reject
  `null` there instead of reading it as absence; §8's `quality` shows the
  check — `contains`, then `decode` when the key is present, which throws on
  `null`.
- How the two kinds map onto each platform:
  - **Swift**: the synthesized `Codable` conformance encodes a `nil` optional
    as an *absent* member (`encodeIfPresent`), which is exactly the optional
    kind. A nullable member (present as `null`) needs custom encoding: the
    synthesized form would omit the key when `nil`, so the encoder writes
    `encodeNil` for the null state. An optional and nullable member has three
    wire states — absent, `null`, and a value — and one `Optional` cannot tell
    absent from `null`, so the member needs a representation that carries the
    state (an enum or a flag), plus custom keyed decoding (`contains` and
    `decodeNil`) and encoding (`encodeNil` for the explicit `null`); the
    `Reading` declaration in §8 is the full pattern.
  - **Kotlin**: a `JsonObject` member is either absent (the key is not
    present) or present, and `JsonNull` is the present `null`. Both kinds map
    directly.
  - **C# (System.Text.Json)**: `null` members are written by default. An
    optional member uses an ignore-null policy (for example
    `JsonSerializerOptions.DefaultIgnoreCondition = WhenWritingNull`, or
    `[JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]` on the
    property); a nullable member writes `null`. An ignore-null policy cannot
    tell an optional and nullable member's `null` from its absent state —
    both are written as nothing — so preserving all three wire states needs
    custom handling, for example a `JsonConverter<T>`, not just the policy.
  - **TypeScript**: `?` marks the optional kind, `| null` the nullable one.

## 8. Type mapping

The mapping between a type expression and each platform. `T` stands for the
type expression itself; the cells show the idiomatic declaration.

| Definition | On the wire (JSON) | Swift (Codable) | Kotlin | C# (System.Text.Json) | TypeScript |
|---|---|---|---|---|---|
| `{"type": "null"}` | `null` | No result: a `Void` handler | Return `JsonNull` | No result: a handler that returns nothing | `null` |
| `{"type": "boolean"}` | `true` / `false` | `Bool` | `Boolean` | `bool` | `boolean` |
| `{"type": "integer"}` | a JSON integer | `Int` | `Int` / `Long` | `int` / `long` | `number` |
| `{"type": "number"}` | a JSON number | `Double` | `Double` | `double` | `number` |
| `{"type": "string"}` | a JSON string | `String` | `String` | `string` | `string` |
| String enum | one of the listed strings | an `enum` with a `String` raw value and an exact-value `Codable` (below) | an `enum class` | an `enum` with the exact-value converter (below) | a union of string literals |
| Integer enum | one of the listed integers | an `enum` with an `Int` raw value | an `enum class` | an `enum` with the exact-value converter (below) | a union of numeric literals |
| Array | a JSON array | `[T]` (a recursive array: a nominal wrapper, below) | `List<T>` | `List<T>` / `T[]` | `T[]` |
| Record | a JSON object with named members | a `struct: Codable` (a record cycle: a `final class: Codable`, below) | a `data class` | a `record` / `class` | an `interface` |
| Map | a JSON object, uniform values | `[String: T]` (a recursive map: a nominal wrapper, below) | `Map<String, T>` | `Dictionary<string, T>` | `Record<string, T>` (a recursive map: an index-signature interface, below) |
| Reference | (the named type) | the named type | the named type | the named type | the named type |
| Nullable | the value or `null` | `T?` (see [§7](#7-optional-and-nullable-members): the default encoding omits `nil`, the optional kind) | `T?` | `T?` | `T \| null` |
| Optional member | the key absent | `T?`; `nil` encodes as absent | the key absent | an ignore-null write ([§7](#7-optional-and-nullable-members)) | `member?: T` |

A method that returns nothing answers with `"result": null`
([protocol §5](protocol.md#5-responses)): the Apple and Windows adapters have
handler overloads that return nothing, and the Android handler returns
`JsonNull`.

A **record cycle** — records referencing each other through by-value
storage, directly (`Reading.previous` in `sensor.json`) or mutually (a
record `Message` with an optional `reply` of type `Reply`, and a `Reply`
with an optional `original` of type `Message`, as in
`mutual-recursion.json`) — must not be Swift `struct`s. Both forms are
rejected: `Optional<Reading>` still embeds `Reading` by value, and two
structs referencing each other through `Optional` fields form the same
infinite-size cycle. A generator follows the references through aliases,
nullable wrappers, and other records, and breaks every cycle it finds
with a reference type or indirection — breaking it at any one record is
enough.

The declaration below maps the `Reading` record of `sensor.json`: the
reference type breaks the storage cycle, the enums preserve the value
constraints (`Quality` encodes as the JSON numbers 0 to 2, and decoding
rejects an out-of-range value), and `previous` — optional and nullable, so
its wire states are absent, `null`, and a nested object — uses the
three-state pattern of [§7](#7-optional-and-nullable-members): an enum
carries the state, keyed decoding tells absent from `null` with `contains`
and `decodeNil`, and encoding writes `encodeNil` for the explicit `null`.

```swift
enum Unit: String, Codable {
    case celsius
    case fahrenheit
    case percent
}

enum Quality: Int, Codable {
    case q0 = 0
    case q1 = 1
    case q2 = 2
}

// previous is optional and nullable: absent, null, or a Reading. One
// Optional cannot tell absent from null, so the state needs its own type.
enum Previous {
    case null
    case reading(Reading)
}

final class Reading: Codable {
    var value: Double
    var unit: Unit
    var quality: Quality?
    var previous: Previous?

    init(value: Double, unit: Unit, quality: Quality? = nil, previous: Previous? = nil) {
        self.value = value
        self.unit = unit
        self.quality = quality
        self.previous = previous
    }

    private enum CodingKeys: String, CodingKey {
        case value, unit, quality, previous
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        value = try container.decode(Double.self, forKey: .value)
        unit = try container.decode(Unit.self, forKey: .unit)
        // quality is optional and not nullable: an explicit null is not a
        // valid state, and decode throws on it instead of reading it as absent
        quality = container.contains(.quality)
            ? try container.decode(Quality.self, forKey: .quality)
            : nil
        if container.contains(.previous) {
            previous = try container.decodeNil(forKey: .previous)
                ? .null
                : .reading(try container.decode(Reading.self, forKey: .previous))
        } else {
            previous = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(value, forKey: .value)
        try container.encode(unit, forKey: .unit)
        try container.encodeIfPresent(quality, forKey: .quality)
        switch previous {
        case .none:
            break // absent: the key is omitted
        case .some(.null):
            try container.encodeNil(forKey: .previous)
        case .some(.reading(let reading)):
            try container.encode(reading, forKey: .previous)
        }
    }
}
```

Boxed or `indirect` storage works too. The other platforms need no such
rule: a Kotlin `data class`, a C# `record` / `class`, and a
TypeScript `interface` may reference themselves. Arrays and dictionaries
already break the Swift storage cycle (`[Node]` and `[String: Reg]`
compile as structs), so only a by-value cycle through records, aliases,
and nullable wrappers needs the reference type.

A **recursive map** — one whose value type references the map itself, with
or without `null`, like `Registry` in the `recursive-map.json` example
([§13](#13-examples)) — must not be a plain type alias in TypeScript or
Swift: `type Loop = Record<string, Loop>` fails with TS2456, and
`typealias Registry = [String: Registry]` fails with "type alias
'Registry' references itself". TypeScript gets an interface with an index
signature:

```ts
interface Loop {
  [key: string]: Loop;
}
```

A Swift dictionary already breaks a record's storage cycle (the record
cycle note above), but a named recursive map still needs a nominal
wrapper: one whose single-value `Codable` decodes and encodes its
`[String: Registry]` storage directly, so the wire value stays a bare
JSON object:

```swift
struct Registry: Codable {
    var values: [String: Registry]

    init(values: [String: Registry] = [:]) {
        self.values = values
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        values = try container.decode([String: Registry].self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(values)
    }
}
```

An empty registry encodes as `{}`, and a nested one as
`{"a":{"b":{}}}`; both decode back to the same values (verified with
Swift 6.4.4).

A recursive array needs no such rule in TypeScript: `type N = N[]`
type-checks. Swift differs: `typealias N = [N]` is rejected ("type alias
'N' references itself"), so a named recursive array uses the same nominal
wrapper — single-value `Codable` over `[N]` instead of
`[String: Registry]` — which keeps `[]` and `[[]]` bare JSON arrays on the
wire:

```swift
struct N: Codable {
    var items: [N]

    init(items: [N] = []) {
        self.items = items
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        items = try container.decode([N].self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(items)
    }
}
```

Both `[]` and `[[]]` round-trip through this declaration (verified with
Swift 6.4.4).

Map member names are constrained so that every platform in the table above
can represent them: they MUST be NFC-normalized (Unicode canonical
composition). Swift's string equality is canonical equivalence, and
Foundation's JSON does not keep two member names that are canonically
equivalent: with Swift 6.4.4, decoding `{"\u00e9":1,"e\u0301":2}` yields
one key (the decoder merges the pair at parse time), and encoding two such
keys yields one member (the encoder merges them at write time), so no
Swift map representation — the plain `[String: T]` or the recursive
wrapper — can round-trip both names. Distinct NFC-normalized names are
never canonically equivalent, so an NFC-only map has pairwise-distinct keys
on every platform in the table: the `[String: T]` mapping round-trips them
exactly (verified with Swift 6.4.4: four distinct NFC keys, including
non-ASCII ones, with distinct values, round-trip). Record member names are
already restricted to ASCII lowerCamelCase (§6), so records cannot collide.

C# **enums** must not rely on System.Text.Json's built-in converters: the
default writes a string enum's members as numbers (`Warn` becomes `2`) and
rejects the wire value `"warn"`; `JsonStringEnumConverter` trims its input
and accepts comma-separated lists (`" warn "` and `"debug, warn"` both
decode as `Warn`); and for an integer enum it accepts undeclared numbers
(`99` decodes as an unnamed value of an enum whose values are 0–2). The
mapping is an `enum` that carries the declared values — `[JsonStringEnumMemberName]`
for a string enum, explicit numbers for an integer enum — read and written
through an explicit converter that compares the whole decoded value with
the declared literals: ordinal equality for strings, membership for
numbers. It refuses trimmed, comma-separated, and undeclared values on read,
and an undeclared value on write:

```csharp
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Serialization;

public enum Level
{
    [JsonStringEnumMemberName("debug")] Debug,
    [JsonStringEnumMemberName("info")] Info,
    [JsonStringEnumMemberName("warn")] Warn,
    [JsonStringEnumMemberName("error")] Error
}

public enum Quality { Q0 = 0, Q1 = 1, Q2 = 2 }

// Maps an enum to its declared wire values exactly. A member with
// [JsonStringEnumMemberName] puts the enum in string mode: the wire
// values are the exact declared strings. Members without put it in
// integer mode: the wire values are the declared numbers. Read compares
// the whole decoded value with the declared literals — ordinal equality
// for strings, membership for numbers — and Write refuses an undeclared
// value, so trimmed, comma-separated, and undeclared values never
// cross the wire.
sealed class ExactEnumConverter<TEnum> : JsonConverter<TEnum>
    where TEnum : struct, Enum
{
    private static readonly FieldInfo[] Members =
        typeof(TEnum).GetFields(BindingFlags.Public | BindingFlags.Static);

    private static readonly bool IsString = Members
        .Any(field => field.GetCustomAttribute<JsonStringEnumMemberNameAttribute>() is not null);

    private static readonly Dictionary<string, TEnum> ByString = new(StringComparer.Ordinal);
    private static readonly Dictionary<TEnum, string> AsString = new();
    private static readonly Dictionary<long, TEnum> ByNumber = new();

    static ExactEnumConverter()
    {
        foreach (var field in Members)
        {
            var value = (TEnum)field.GetValue(null)!;
            if (IsString)
            {
                var name = field.GetCustomAttribute<JsonStringEnumMemberNameAttribute>()?.Name
                    ?? throw new InvalidOperationException(
                        $"{typeof(TEnum).Name}.{field.Name} needs [JsonStringEnumMemberName]");
                ByString[name] = value;
                AsString[value] = name;
            }
            else
            {
                ByNumber[Convert.ToInt64(value)] = value;
            }
        }
    }

    public override TEnum Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (IsString)
        {
            if (reader.TokenType == JsonTokenType.String
                && ByString.TryGetValue(reader.GetString()!, out var byName))
                return byName;
            throw new JsonException($"{typeof(TEnum).Name} expects one of its declared strings");
        }
        // Section 6 defines JSON numbers as IEEE 754 double-precision
        // values: JSON.parse("1.00000000000000001") is the integer 1. Read
        // the token as binary64 and check finiteness, integrality, and the
        // Int64 range — exclusive above, because (double)long.MaxValue
        // rounds to 2^63 — before casting and checking membership.
        if (reader.TokenType == JsonTokenType.Number
            && reader.TryGetDouble(out var number)
            && double.IsFinite(number)
            && number == Math.Floor(number)
            && number >= (double)long.MinValue && number < (double)long.MaxValue
            && ByNumber.TryGetValue((long)number, out var value))
            return value;
        throw new JsonException($"{typeof(TEnum).Name} expects one of its declared numbers");
    }

    public override void Write(Utf8JsonWriter writer, TEnum value, JsonSerializerOptions options)
    {
        if (IsString)
        {
            if (AsString.TryGetValue(value, out var name))
            {
                writer.WriteStringValue(name);
                return;
            }
            throw new JsonException($"{value} is not a declared {typeof(TEnum).Name} value");
        }
        if (Enum.IsDefined(value))
        {
            writer.WriteNumberValue(Convert.ToInt64(value));
            return;
        }
        throw new JsonException($"{value} is not a declared {typeof(TEnum).Name} value");
    }
}

// Registration:
// options.Converters.Add(new ExactEnumConverter<Level>());
// options.Converters.Add(new ExactEnumConverter<Quality>());
```

Verified with .NET 11 and System.Text.Json: `Level.Warn` round-trips as
`"warn"`; `" warn "`, `"debug, warn"`, `"WARN"`, `1`, and `"bogus"` are
rejected; `Quality.Q2` round-trips as `2`; `1.0`, `1e0`, and the rounding
input `1.00000000000000001` all decode as the integer 1 they denote under
§6's IEEE 754 semantics; `99`, `"warn"`, and `1.5` are rejected; and
writing an undeclared value is rejected.

A **string enum** in Swift also needs an explicit `Codable`: the synthesized
decoder looks the raw value up with Swift's string equality, which is
canonical equivalence — `"é"` and `"e\u{0301}"` (e plus a combining acute
accent) are equal in Swift, although they are two distinct JSON strings and
the schema accepts them as two enum members. Decoding the second spelling
would select the first case, and re-encoding would emit the first spelling —
the loss of exact membership the C# mapping above prevents. The Swift
mapping compares the decoded string's UTF-8 code units against each case's
literal, so only an exact spelling selects a case, and encoding writes each
case's original literal:

```swift
enum Level: String, CaseIterable {
    case precomposed = "\u{00E9}"
    case decomposed = "e\u{0301}"
}

extension Level: Codable {
    init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        if let match = Self.allCases.first(where: { $0.rawValue.utf8.elementsEqual(text.utf8) }) {
            self = match
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath,
                                      debugDescription: "\"\(text)\" is not a declared Level value"))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
```

Verified with Swift 6.4.4: each spelling round-trips to its own member and
back to its own literal; an enum declaring only the first spelling rejects
decoding the second (the synthesized `Codable` accepts it as the first
case); ordinary values like `"warn"` are unaffected.

Conventions for what format 1 has no dedicated type for:

- **Binary data**: encode it as a base64 `string` (`{"type": "string"}`). The
  Swift `Data` Codable conformance already encodes as a base64 string by
  default. A generator MAY offer a typed wrapper that decodes it to a
  `Uint8Array`; that is a generator concern, not a format concern.
- **Dates and times**: encode them as ISO 8601 strings
  (`{"type": "string"}`), for example Swift's `Date().ISO8601Format()`.
- **Integer widths**: the wire type is one `integer`; the platform widths
  differ (Kotlin `Int` is 32-bit and `Long` 64-bit, Swift `Int` is 64-bit,
  C# `int` is 32-bit and `long` 64-bit). Keep values within the JavaScript
  safe-integer range ([§6](#6-type-expressions)).

## 9. Error codes

- A method's `errors` member lists the **application error codes** the method
  may answer with: unique positive integers.
  [Reserved codes](protocol.md#92-reserved-codes) reserve -32768 to -32000
  for the protocol and recommend positive codes for applications, and
  [the error object](protocol.md#91-error-object) bounds a code to a 32-bit
  signed integer: the schema requires a code from 1 to 2147483647, so neither
  the reserved range nor an unwireable code can appear here.
- The list is a declaration of intent for consumers — a generator MAY use it,
  for example to type the error codes of a call — not a runtime restriction:
  the protocol does not limit what a method may answer with
  ([Reserved codes](protocol.md#92-reserved-codes)).

## 10. Placement in an app's build

- **Emission**: the native tools emit `{module}.json` into their build output
  directory (tool-specific: a KSP generated-sources directory, a macro output
  directory).
- **Checked-in copy**: the app copies the emitted files into a definitions
  directory under source control — by convention, `slimbridge/` at the
  repository root, one file per module. That directory is the generator's
  input; the convention is a recommendation, and the generator takes the
  directory path as its input.
- **One file per module**: two files in one definitions directory MUST NOT
  define the same module. An app that generates types for more than one
  target MAY keep a definitions directory per target. Where two platform
  codebases define the same module, their definitions SHOULD describe the
  same surface; otherwise each target keeps its own directory.
- **Not shipped**: definition files are build-time inputs. They are never
  bundled into web content and never sent over the bridge; what ships is the
  generated types.
- **Staleness**: detecting a checked-in generated type that no longer matches
  its definitions — regenerating in CI and diffing — is the generator's job
  ([#56](https://github.com/ProjectFlora/SlimBridge/issues/56)).

## 11. Format versioning

- `format` is a positive integer. This document defines format **1**; the
  schema requires `1`.
- A new format version is defined only for a change that an implementation of
  an earlier version would misread or reject: changing the meaning of a
  member, making an optional member required, changing or removing a type
  expression shape, or changing a name rule. The rule that
  [Protocol versions](protocol.md#131-protocol-versions) states for the wire
  protocol is the same one.
- **Revisions within format 1**: new optional members in the document, a
  method definition, or an event definition. Consumers ignore unknown members
  there ([Document structure](#3-document-structure)), so an earlier consumer
  keeps working. The type expression subset is closed
  ([Type expressions](#6-type-expressions)): a change there is a new format
  version, not a revision.
- A consumer that does not support a file's `format` MUST report it and MUST
  NOT process the file: never silently ignore it, and never guess.
- The format version is independent of the protocol version
  ([protocol §13](protocol.md#13-handshake-and-versioning)) and of the
  package versions.

## 12. Validation

- [`schema/method-definition.schema.json`](schema/method-definition.schema.json)
  (draft 2020-12) checks the structure: the envelope, the name rules, the
  reserved module, the closed type expression subset, the error codes
  (positive, within the wire range), the safe-integer bound on integer enum
  values, and `format: 1`.
- [`tools/validate_examples.py`](tools/validate_examples.py) checks what a
  schema cannot express, on every definition example and on the JSON code
  blocks of this document:
  - every `$ref` resolves to a name in the same file's `$defs`
  - every `required` name is a key of its record's `properties`
  - every full `module.member` name is at most 128 characters
  - a method's `params` describe a JSON object — a record or a map — after
    resolving `$ref`s
  - a reference cycle passes through a record, map, or array: a cycle of pure
    aliases and nullable wrappers is invalid
  - a nullable `anyOf` holds exactly one `{"type": "null"}` branch, and its
    other branch resolves, through any `$ref` chain, to neither an `anyOf`
    nor `{"type": "null"}`
- [`examples/method-definitions/valid/`](examples/method-definitions/valid/)
  holds files that MUST validate, and
  [`examples/method-definitions/invalid/`](examples/method-definitions/invalid/)
  holds files that MUST NOT, each for one reason. Every JSON code block in
  this document equals one of the valid example files.
- To check them, run [`tools/validate_examples.py`](tools/validate_examples.py)
  (see [`README.md`](README.md)).

## 13. Examples

`demo.json` — a module with methods and events, named types, an optional and
a nullable member, an enum, an array, a map, a void result, and an
application error code:

```json
{
  "format": 1,
  "module": "demo",
  "methods": {
    "add": {
      "description": "Adds two integers",
      "params": { "$ref": "#/$defs/AddParams" },
      "result": { "type": "integer" },
      "errors": [1]
    },
    "status": {
      "description": "Reports the platform and the current time",
      "result": { "$ref": "#/$defs/Status" }
    },
    "ping": {
      "description": "A method with no result: the page gets null",
      "result": { "type": "null" }
    }
  },
  "events": {
    "tick": {
      "description": "Sent with the tick count and its level",
      "data": { "$ref": "#/$defs/TickData" }
    },
    "appActive": {
      "description": "Sent without a payload when the app becomes active"
    }
  },
  "$defs": {
    "AddParams": {
      "type": "object",
      "properties": {
        "a": { "type": "integer" },
        "b": { "type": "integer" }
      },
      "required": ["a", "b"]
    },
    "Status": {
      "type": "object",
      "properties": {
        "platform": { "type": "string" },
        "time": { "type": "string" },
        "note": { "anyOf": [{ "type": "string" }, { "type": "null" }] }
      },
      "required": ["platform", "time"]
    },
    "TickData": {
      "type": "object",
      "properties": {
        "count": { "type": "integer" },
        "level": { "$ref": "#/$defs/Level" },
        "tags": { "type": "array", "items": { "type": "string" } },
        "labels": { "type": "object", "additionalProperties": { "type": "number" } }
      },
      "required": ["count", "level"]
    },
    "Level": {
      "type": "string",
      "enum": ["debug", "info", "warn", "error"]
    }
  }
}
```

`sensor.json` — an events-only module with an inline record, a recursive
nullable reference, and string and integer enums:

```json
{
  "format": 1,
  "module": "sensor",
  "methods": {},
  "events": {
    "reading": {
      "description": "A new reading from the sensor",
      "data": { "$ref": "#/$defs/Reading" }
    },
    "battery": {
      "description": "The battery state, as an inline record",
      "data": {
        "type": "object",
        "properties": {
          "level": { "type": "integer" },
          "charging": { "type": "boolean" }
        },
        "required": ["level"]
      }
    },
    "calibrationFailed": {
      "description": "The sensor could not calibrate; no payload"
    }
  },
  "$defs": {
    "Reading": {
      "type": "object",
      "properties": {
        "value": { "type": "number" },
        "unit": { "$ref": "#/$defs/Unit" },
        "quality": { "$ref": "#/$defs/Quality" },
        "previous": { "anyOf": [{ "$ref": "#/$defs/Reading" }, { "type": "null" }] }
      },
      "required": ["value", "unit"]
    },
    "Unit": {
      "type": "string",
      "enum": ["celsius", "fahrenheit", "percent"]
    },
    "Quality": {
      "type": "integer",
      "enum": [0, 1, 2]
    }
  }
}
```

`minimal.json` (in the same folder) is the smallest valid file: a module with
no methods and no events. `unknown-members.json` shows the forward
compatibility rule of [Document structure](#3-document-structure): unknown
members in a method or event definition are ignored, so a compatible revision
can add optional members. `recursive-map.json` defines a recursive map — the
case [Type mapping](#8-type-mapping) maps to an index-signature interface in
TypeScript and a nominal wrapper in Swift. `integer-form.json` writes an enum
value and an error code in the exponent form (`1e0`, `1e3`): integrality is a
property of the value, not of the spelling ([§6](#6-type-expressions)).
`mutual-recursion.json` defines two records referencing each other through
optional members — the mutual record cycle that
[Type mapping](#8-type-mapping) breaks with a reference type in Swift.
