/*
 * Tests of the origin parser and the origin allowlist rules. The cases are
 * those of the Windows core (windows/dotnet/tests/SlimBridge.Core.Tests/
 * OriginTests.cs), so the adapters read an entry the same way.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-origin.h"

#include <slimbridge/slimbridge.h>

#include <string.h>

typedef struct
{
  const char *text;
  const char *expected;
} Case;

static void
assert_normal (const char *text,
               const char *expected)
{
  g_autofree char *normal = sb_origin_normalize (text);

  g_test_message ("%s -> %s", text, normal != NULL ? normal : "(not an origin)");
  g_assert_cmpstr (normal, ==, expected);
}

static void
test_normal_form (void)
{
  static const Case cases[] = {
    { "https://app.example", "https://app.example" },
    { "https://app.example/", "https://app.example" },
    { "HTTPS://App.EXAMPLE:443", "https://app.example" },
    { "http://app.example:80", "http://app.example" },
    { "http://app.example:8080", "http://app.example:8080" },
    { "https://app.example:80", "https://app.example:80" },
    { "ws://app.example:80", "ws://app.example" },
    { "wss://app.example:443", "wss://app.example" },
    { "slimbridge-test://app", "slimbridge-test://app" },
    { "SlimBridge-Test://APP", "slimbridge-test://app" },
    { "app://Local/", "app://local" },
    { "http://127.0.0.1:3000", "http://127.0.0.1:3000" },
    { "http://[::1]:8080", "http://[::1]:8080" },
    { "https://[::1]:443/", "https://[::1]" },
    { "http://app.example:65535", "http://app.example:65535" },
    { "https://app.example:000443", "https://app.example" },
    { "http://app.example:08080", "http://app.example:8080" },
    { "http://app.example:0000000000065535", "http://app.example:65535" },
    { "http://[::1]:0080", "http://[::1]" },
    { "https://xn--bcher-kva.example", "https://xn--bcher-kva.example" },
    { "https://XN--Bcher-KVA.example:8443/", "https://xn--bcher-kva.example:8443" },
    { "http://[0:0:0:0:0:0:0:1]:8080", "http://[::1]:8080" },
    { "https://[2001:DB8:0000:0:1:0:0:1]", "https://[2001:db8::1:0:0:1]" },
    { "https://[::ffff:192.168.0.1]", "https://[::ffff:c0a8:1]" },
    { "http://127.1:3000", "http://127.0.0.1:3000" },
    { "http://0x7F.0.0.1", "http://127.0.0.1" },
    { "https://0177.0.0.1/", "https://127.0.0.1" },
    { "ws://2130706433", "ws://127.0.0.1" },
    /* Other schemes have opaque hosts, not IPv4 addresses. */
    { "slimbridge-test://127.1", "slimbridge-test://127.1" },
  };

  for (gsize i = 0; i < G_N_ELEMENTS (cases); i++)
    assert_normal (cases[i].text, cases[i].expected);
}

static void
test_not_origins (void)
{
  static const char *const entries[] = {
    "",
    "null",
    "app.example",
    "https://",
    "https://app.example/path",
    "https://app.example?q=1",
    "https://app.example#top",
    "https://user@app.example",
    "https://user:pw@app.example",
    "https://app.example:0",
    "https://*.app.example",
    "*",
    "about:blank",
    "mailto:a@app.example",
    "file://",
    "https://app.example:",
    "https://app.example:65536",
    "https://app.example:00",
    "https://app.example:0065536",
    "https://app.example:99999999999999999999",
    "https://app.example:-1",
    "https://app.example:+443",
    "https://app.example:44a",
    "https://app.example:%34%34%33",
    "http://[::1]:",
    "http://[::1]:99999999999999999999",
    "http://[::1]x",
    "http://[1::2::3]",
    "http://[1:2:3]",
    "https://[abcd]",
    "https://[123]",
    "https://[:::]",
    "http://256.0.0.1",
    "http://1.2.3.4.5",
    "https://app.123",
    "https://09.0.0.1",
    "https://app%2Eexample",
    "https://%61pp.example",
    "https://b\xc3\xbc"
    "cher.example",
    "1https://app.example",
    "ht tp://app.example",
    "https://app example",
    "https://app.example\\",
  };

  g_assert_null (sb_origin_normalize (NULL));
  for (gsize i = 0; i < G_N_ELEMENTS (entries); i++)
    assert_normal (entries[i], NULL);
}

static void
test_ipv6 (void)
{
  static const Case valid[] = {
    { "::", "::" },
    { "::1", "::1" },
    { "1::", "1::" },
    { "1:0:0:0:0:0:0:0", "1::" },
    { "1:0:0:2:0:0:0:3", "1:0:0:2::3" },
    { "1:0:0:2:0:0:3:4", "1::2:0:0:3:4" },
    { "1:0:2:3:4:5:6:7", "1:0:2:3:4:5:6:7" },
    { "0001:02:003:4:5:6:7:8", "1:2:3:4:5:6:7:8" },
    { "::0.0.0.1", "::1" },
    { "1:2:3:4:5:6:1.2.3.4", "1:2:3:4:5:6:102:304" },
  };
  static const char *const invalid[] = {
    ":",
    ":1",
    "1:",
    "1::2::3",
    "1:2:3:4:5:6:7",
    "1:2:3:4:5:6:7:8:9",
    "1:2:3:4:5:6:7::8",
    "12345::",
    "::1.2.3",
    "::1.2.3.4.5",
    "::1.2.3.256",
    "::01.2.3.4",
    "1:2:3:4:5:6:7:1.2.3.4",
    "::1.2.3.4:5",
  };

  for (gsize i = 0; i < G_N_ELEMENTS (valid); i++)
    {
      g_autofree char *serialized = sb_origin_serialize_ipv6 (valid[i].text);

      g_assert_cmpstr (serialized, ==, valid[i].expected);
    }
  for (gsize i = 0; i < G_N_ELEMENTS (invalid); i++)
    {
      g_autofree char *serialized = sb_origin_serialize_ipv6 (invalid[i]);

      g_test_message ("%s", invalid[i]);
      g_assert_null (serialized);
    }
}

static void
test_ipv4 (void)
{
  static const Case valid[] = {
    { "1.2.3.4", "1.2.3.4" },
    { "127.1", "127.0.0.1" },
    { "127.0.1", "127.0.0.1" },
    { "192.168.257", "192.168.1.1" },
    { "2130706433", "127.0.0.1" },
    { "0x7F000001", "127.0.0.1" },
    { "0x7f.1", "127.0.0.1" },
    { "0177.0.0.1", "127.0.0.1" },
    { "010.0x10.0", "8.16.0.0" },
    { "127.0.0.1.", "127.0.0.1" },
    { "0x", "0.0.0.0" },
    { "0", "0.0.0.0" },
    { "255.255.255.255", "255.255.255.255" },
  };
  static const char *const invalid[] = {
    "",
    ".",
    "1..2",
    "1.2.3.4.5",
    "256.0.0.1",
    "1.2.3.256",
    "1.2.65536",
    "4294967296",
    "99999999999999999999999",
    "09.1.1.1",
    "0x1g",
    "app.123",
    "1.2.3.4..",
  };

  for (gsize i = 0; i < G_N_ELEMENTS (valid); i++)
    {
      g_autofree char *serialized = sb_origin_serialize_ipv4 (valid[i].text);

      g_assert_cmpstr (serialized, ==, valid[i].expected);
    }
  for (gsize i = 0; i < G_N_ELEMENTS (invalid); i++)
    {
      g_autofree char *serialized = sb_origin_serialize_ipv4 (invalid[i]);

      g_test_message ("%s", invalid[i]);
      g_assert_null (serialized);
    }
}

static void
test_rules (void)
{
  static const char *const origins[] = { "https://App.example:443/", "http://localhost:3000", NULL };
  static const char *const empty[] = { NULL };
  static const char *const bad[] = { "https://app.example", "https://*.app.example", NULL };
  g_autoptr (SbOriginRule) rule = sb_origin_rule_new (origins, NULL);
  g_autoptr (SbOriginRule) none = sb_origin_rule_new (empty, NULL);
  g_autoptr (SbOriginRule) null_list = sb_origin_rule_new (NULL, NULL);
  g_autoptr (SbOriginRule) any = sb_origin_rule_new_any ();
  GError *error = NULL;

  g_assert_nonnull (rule);
  g_assert_true (sb_origin_rule_allows (rule, "https://app.example"));
  g_assert_true (sb_origin_rule_allows (rule, "http://localhost:3000"));
  g_assert_false (sb_origin_rule_allows (rule, "http://app.example"));
  g_assert_false (sb_origin_rule_allows (rule, "https://www.app.example"));
  g_assert_false (sb_origin_rule_allows (rule, "https://app.example:8443"));
  g_assert_false (sb_origin_rule_allows (rule, NULL));

  g_assert_false (sb_origin_rule_allows (none, "https://app.example"));
  g_assert_false (sb_origin_rule_allows (null_list, "https://app.example"));
  g_assert_false (sb_origin_rule_allows (NULL, "https://app.example"));

  g_assert_true (sb_origin_rule_allows (any, "https://app.example"));
  g_assert_true (sb_origin_rule_allows (any, NULL));

  g_assert_null (sb_origin_rule_new (bad, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_ORIGIN);
  g_assert_nonnull (strstr (error->message, "https://*.app.example"));
  g_clear_error (&error);
}

int
main (int    argc,
      char **argv)
{
  g_test_init (&argc, &argv, NULL);
  g_test_add_func ("/origin/normal-form", test_normal_form);
  g_test_add_func ("/origin/not-origins", test_not_origins);
  g_test_add_func ("/origin/ipv6", test_ipv6);
  g_test_add_func ("/origin/ipv4", test_ipv4);
  g_test_add_func ("/origin/rules", test_rules);
  return g_test_run ();
}
