//
// A minimal test helper: TEST defines a test, and CHECK and CHECK_THROWS
// report a failure and go on. main() is in test_json.cpp.
//
// Copyright 2027 ProjectFlora
// SPDX-License-Identifier: Apache-2.0
//

#pragma once

#include <atomic>
#include <cstdio>
#include <exception>
#include <vector>

namespace SlimBridge::Tests
{

struct Test
{
    const char *name;
    void (*run)();
};

inline std::vector<Test> &AllTests()
{
    static std::vector<Test> tests;
    return tests;
}

// Atomic, because CHECK also runs on the threads of a test.
inline std::atomic<int> &Failures()
{
    static std::atomic<int> failures = 0;
    return failures;
}

struct Registration
{
    Registration(const char *name, void (*run)())
    {
        AllTests().push_back({name, run});
    }
};

inline void Fail(const char *file, int line, const char *what)
{
    std::printf("%s(%d): %s\n", file, line, what);
    Failures()++;
}

// Runs every test, and returns the exit code.
inline int RunAll()
{
    for (const Test &test : AllTests())
    {
        const int before = Failures();
        try
        {
            test.run();
        }
        catch (const std::exception &error)
        {
            Fail(test.name, 0, error.what());
        }
        std::printf("%s %s\n", Failures() == before ? "ok    " : "FAILED", test.name);
        std::fflush(stdout);
    }
    std::printf("%zu tests, %d failures\n", AllTests().size(), Failures().load());
    return Failures() == 0 && !AllTests().empty() ? 0 : 1;
}

} // namespace SlimBridge::Tests

#define TEST(name)                                                                                                     \
    static void name();                                                                                                \
    static const SlimBridge::Tests::Registration register_##name(#name, name);                                         \
    static void name()

#define CHECK(condition)                                                                                               \
    do                                                                                                                 \
    {                                                                                                                  \
        if (!(condition))                                                                                              \
            SlimBridge::Tests::Fail(__FILE__, __LINE__, #condition);                                                   \
    } while (false)

#define CHECK_THROWS(type, expression)                                                                                 \
    do                                                                                                                 \
    {                                                                                                                  \
        bool thrown = false;                                                                                           \
        try                                                                                                            \
        {                                                                                                              \
            static_cast<void>(expression);                                                                             \
        }                                                                                                              \
        catch (const type &)                                                                                           \
        {                                                                                                              \
            thrown = true;                                                                                             \
        }                                                                                                              \
        if (!thrown)                                                                                                   \
            SlimBridge::Tests::Fail(__FILE__, __LINE__, #expression " does not throw " #type);                         \
    } while (false)
