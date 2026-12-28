/*
 * Tests of the JSON parser and writer.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-json.h"

#include <string.h>

static SbJsonError
problem_of (const char *text,
            gsize       len)
{
  SbJsonError error;
  SbJsonNode *node = sb_json_parse (text, len, SB_JSON_MAX_DEPTH, 8, &error, NULL);

  sb_json_node_free (node);
  return error;
}

static SbJsonError
problem (const char *text)
{
  return problem_of (text, strlen (text));
}

static void
test_valid (void)
{
  const char *texts[] = {
    "{}",
    "[]",
    "null",
    "true",
    "false",
    "0",
    "-0",
    "1.5",
    "-1e10",
    "2E-3",
    "1.0e+2",
    "\"\"",
    "\"a\\\"b\\\\c\\/d\\b\\f\\n\\r\\t\\u00e9\\ud83d\\ude00\"",
    " \t\n\r{ \"a\" : [ 1 , 2 ] } ",
    "{\"a\":{\"b\":{\"c\":[]}}}",
    "\"\\ud800\"",
    "\"\\udc00\\ud800\"",
    "\"caf\xc3\xa9\"",
  };

  for (gsize i = 0; i < G_N_ELEMENTS (texts); i++)
    {
      g_test_message ("%s", texts[i]);
      g_assert_cmpint (problem (texts[i]), ==, SB_JSON_ERROR_NONE);
    }
}

static void
test_syntax (void)
{
  const char *texts[] = {
    "",
    " ",
    "{",
    "}",
    "[",
    "[1,]",
    "{\"a\":1,}",
    "{\"a\"}",
    "{a:1}",
    "{'a':1}",
    "01",
    "1.",
    ".5",
    "-",
    "+1",
    "1e",
    "1e+",
    "tru",
    "nul",
    "NaN",
    "Infinity",
    "\"abc",
    "\"\\x\"",
    "\"\\u12\"",
    "\"\\u12G4\"",
    "\"a\tb\"",
    "\"a\nb\"",
    "{} {}",
    "[1 2]",
    "{\"a\" 1}",
    "\"\\",
    "[\"a\",]",
  };

  for (gsize i = 0; i < G_N_ELEMENTS (texts); i++)
    {
      g_test_message ("%s", texts[i]);
      g_assert_cmpint (problem (texts[i]), ==, SB_JSON_ERROR_SYNTAX);
    }
}

static void
test_utf8 (void)
{
  /* Invalid UTF-8: a lone continuation byte, an overlong form, an encoded
   * surrogate, and a truncated sequence. */
  g_assert_cmpint (problem ("\"\x80\""), ==, SB_JSON_ERROR_SYNTAX);
  g_assert_cmpint (problem ("\"\xc0\xaf\""), ==, SB_JSON_ERROR_SYNTAX);
  g_assert_cmpint (problem ("\"\xed\xa0\x80\""), ==, SB_JSON_ERROR_SYNTAX);
  g_assert_cmpint (problem ("\"\xe2\x82\""), ==, SB_JSON_ERROR_SYNTAX);
  /* A NUL byte anywhere is invalid, even after a complete value. */
  g_assert_cmpint (problem_of ("{}\0", 3), ==, SB_JSON_ERROR_SYNTAX);
  g_assert_cmpint (problem_of ("\"a\0b\"", 5), ==, SB_JSON_ERROR_SYNTAX);
}

static void
test_duplicates (void)
{
  g_assert_cmpint (problem ("{\"a\":1,\"a\":2}"), ==, SB_JSON_ERROR_DUPLICATE_MEMBER);
  /* Escaped and unescaped spellings of one name are the same name. */
  g_assert_cmpint (problem ("{\"a\":1,\"\\u0061\":2}"), ==, SB_JSON_ERROR_DUPLICATE_MEMBER);
  g_assert_cmpint (problem ("{\"\\ud800\":1,\"\\uD800\":2}"), ==, SB_JSON_ERROR_DUPLICATE_MEMBER);
  /* At any depth. */
  g_assert_cmpint (problem ("[{\"x\":[{\"b\":1,\"b\":1}]}]"), ==, SB_JSON_ERROR_DUPLICATE_MEMBER);
  /* Not next to each other, and a name that is a prefix of another. */
  g_assert_cmpint (problem ("{\"b\":1,\"a\":2,\"ab\":3,\"c\":4,\"b\":5}"), ==, SB_JSON_ERROR_DUPLICATE_MEMBER);
  g_assert_cmpint (problem ("{\"\":1,\"a\":2,\"\":3}"), ==, SB_JSON_ERROR_DUPLICATE_MEMBER);
  g_assert_cmpint (problem ("{\"b\":1,\"ab\":2,\"a\":3,\"\":4,\"a\\u0000\":5}"), ==, SB_JSON_ERROR_NONE);
  /* The same name in different objects is not a duplicate. */
  g_assert_cmpint (problem ("{\"a\":{\"a\":[{\"a\":1},{\"a\":2}]}}"), ==, SB_JSON_ERROR_NONE);
  /* Different names. */
  g_assert_cmpint (problem ("{\"a\":1,\"A\":2,\"a \":3,\"\\ud800\":4,\"\\udc00\":5}"), ==, SB_JSON_ERROR_NONE);
  /* Invalid JSON wins over a duplicate (spec section 11 order). */
  g_assert_cmpint (problem ("{\"a\":1,\"a\":2"), ==, SB_JSON_ERROR_SYNTAX);
}

static void
test_many_members (void)
{
  GString *text = g_string_new ("{");

  for (int i = 0; i < 20000; i++)
    g_string_append_printf (text, "%s\"m%d\":%d", i == 0 ? "" : ",", i, i);
  g_string_append (text, ",\"m19999\":0}");
  g_assert_cmpint (problem_of (text->str, text->len), ==, SB_JSON_ERROR_DUPLICATE_MEMBER);
  g_string_free (text, TRUE);
}

#define COLLIDING_BITS 15
#define COLLIDING_NAMES (1 << COLLIDING_BITS)

/* A name of 2 * COLLIDING_BITS characters for each number below
 * COLLIDING_NAMES. g_bytes_hash (h * 33 + c) gives all of them one hash,
 * because it gives "aZ" and "b9" the same one. */
static void
append_colliding_name (GString *text,
                       guint    number)
{
  for (guint bit = 0; bit < COLLIDING_BITS; bit++)
    g_string_append (text, (number >> bit) & 1 ? "b9" : "aZ");
}

static double
seconds_to_parse (const GString *text,
                  SbJsonError    expected)
{
  gint64      start = g_get_monotonic_time ();
  SbJsonError error = problem_of (text->str, text->len);
  gint64      end = g_get_monotonic_time ();

  g_assert_cmpint (error, ==, expected);
  return (double) (end - start) / G_USEC_PER_SEC;
}

static void
test_colliding_names (void)
{
  GString *ordinary = g_string_new ("{");
  GString *colliding = g_string_new ("{");
  double   ordinary_time, colliding_time;

  for (guint i = 0; i < COLLIDING_NAMES; i++)
    {
      const char *separator = i == 0 ? "" : ",";

      g_string_append_printf (ordinary, "%s\"%0*u\":0", separator, 2 * COLLIDING_BITS, i);
      g_string_append_printf (colliding, "%s\"", separator);
      append_colliding_name (colliding, i);
      g_string_append (colliding, "\":0");
    }
  g_string_append_c (ordinary, '}');
  g_string_append_c (colliding, '}');

  /* A hash set of the names takes several seconds for the colliding ones.
   * The limit is generous, so that a slow machine does not fail the test. */
  ordinary_time = seconds_to_parse (ordinary, SB_JSON_ERROR_NONE);
  colliding_time = seconds_to_parse (colliding, SB_JSON_ERROR_NONE);
  g_test_message ("ordinary names: %.3f s, colliding names: %.3f s", ordinary_time, colliding_time);
  g_assert_cmpfloat (colliding_time, <, 10 * ordinary_time + 1);

  /* A duplicate among them is still found. */
  g_string_truncate (colliding, colliding->len - 1);
  g_string_append (colliding, ",\"");
  append_colliding_name (colliding, 0);
  g_string_append (colliding, "\":0}");
  seconds_to_parse (colliding, SB_JSON_ERROR_DUPLICATE_MEMBER);

  g_string_free (ordinary, TRUE);
  g_string_free (colliding, TRUE);
}

static char *
nested (guint levels)
{
  GString *text = g_string_new (NULL);

  for (guint i = 0; i < levels; i++)
    g_string_append_c (text, '[');
  for (guint i = 0; i < levels; i++)
    g_string_append_c (text, ']');
  return g_string_free (text, FALSE);
}

static void
test_depth (void)
{
  char *at_limit = nested (SB_JSON_MAX_DEPTH);
  char *over = nested (SB_JSON_MAX_DEPTH + 1);
  char *far_over = nested (100000);

  g_assert_cmpint (problem (at_limit), ==, SB_JSON_ERROR_NONE);
  g_assert_cmpint (problem (over), ==, SB_JSON_ERROR_TOO_DEEP);
  g_assert_cmpint (problem (far_over), ==, SB_JSON_ERROR_TOO_DEEP);
  g_free (at_limit);
  g_free (over);
  g_free (far_over);
}

static void
test_nodes (void)
{
  const char       *text = "{\"id\":\"js-1\",\"params\":{\"a\":[1,2]},\"s\":\"x\\u0000y\",\"n\":-2.5}";
  SbJsonError       error;
  SbJsonNode       *root = sb_json_parse (text, strlen (text), SB_JSON_MAX_DEPTH, 2, &error, NULL);
  const SbJsonNode *params, *s, *n;

  g_assert_nonnull (root);
  g_assert_cmpint (root->type, ==, SB_JSON_OBJECT);
  g_assert_cmpstr (sb_json_object_get (root, "id")->string, ==, "js-1");
  params = sb_json_object_get (root, "params");
  g_assert_cmpint (params->type, ==, SB_JSON_OBJECT);
  /* The last materialized level has no children, but keeps its text. */
  g_assert_null (params->children);
  g_assert_cmpint (params->end - params->start, ==, strlen ("{\"a\":[1,2]}"));
  g_assert_cmpint (memcmp (text + params->start, "{\"a\":[1,2]}", params->end - params->start), ==, 0);
  s = sb_json_object_get (root, "s");
  g_assert_cmpuint (s->string_len, ==, 3);
  g_assert_cmpint (memcmp (s->string, "x\0y", 3), ==, 0);
  n = sb_json_object_get (root, "n");
  g_assert_cmpint (n->type, ==, SB_JSON_NUMBER);
  g_assert_null (sb_json_object_get (root, "missing"));
  sb_json_node_free (root);

  /* Validation only. */
  g_assert_null (sb_json_parse ("[1]", 3, SB_JSON_MAX_DEPTH, 0, &error, NULL));
  g_assert_cmpint (error, ==, SB_JSON_ERROR_NONE);
}

static void
test_int32 (void)
{
  struct
  {
    const char *text;
    gboolean    fits;
    gint32      value;
  } cases[] = {
    { "0", TRUE, 0 },
    { "-0", TRUE, 0 },
    { "1", TRUE, 1 },
    { "1.0", TRUE, 1 },
    { "1e0", TRUE, 1 },
    { "10e-1", TRUE, 1 },
    { "0.1e1", TRUE, 1 },
    { "100e-2", TRUE, 1 },
    { "2147483647", TRUE, G_MAXINT32 },
    { "-2147483648", TRUE, G_MININT32 },
    { "2147483648", FALSE, 0 },
    { "-2147483649", FALSE, 0 },
    { "1.5", FALSE, 0 },
    { "1e-1", FALSE, 0 },
    { "1e10", FALSE, 0 },
    { "1e1000000000000", FALSE, 0 },
    { "0e1000000000000", TRUE, 0 },
    { "-32700", TRUE, -32700 },
    { "123456789012345678901234567890", FALSE, 0 },
    { "0.000000000000000000000000000000000000001e39", TRUE, 1 },
  };

  for (gsize i = 0; i < G_N_ELEMENTS (cases); i++)
    {
      gint32   value = 12345;
      gboolean fits = sb_json_number_to_int32 (cases[i].text, strlen (cases[i].text), &value);

      g_test_message ("%s", cases[i].text);
      g_assert_cmpint (fits, ==, cases[i].fits);
      if (fits)
        g_assert_cmpint (value, ==, cases[i].value);
    }
}

static void
check_quoted (const char *value,
              gsize       len,
              const char *expected)
{
  GString *out = g_string_new (NULL);

  sb_json_append_quoted (out, value, len);
  g_assert_cmpstr (out->str, ==, expected);
  g_string_free (out, TRUE);
}

static void
test_quote (void)
{
  check_quoted ("plain", 5, "\"plain\"");
  check_quoted ("a\"b\\c", 5, "\"a\\\"b\\\\c\"");
  check_quoted ("\b\f\n\r\t\x01\x1f", 7, "\"\\b\\f\\n\\r\\t\\u0001\\u001f\"");
  check_quoted ("x\0y", 3, "\"x\\u0000y\"");
  check_quoted ("caf\xc3\xa9", 5, "\"caf\xc3\xa9\"");
  /* A lone surrogate from the parser (WTF-8) becomes an escape again. */
  check_quoted ("\xed\xa0\x80", 3, "\"\\ud800\"");
}

static void
test_round_trip (void)
{
  const char *text = "\"\\ud800x\\u00e9\\n\"";
  SbJsonError error;
  SbJsonNode *node = sb_json_parse (text, strlen (text), SB_JSON_MAX_DEPTH, 1, &error, NULL);
  GString    *out = g_string_new (NULL);

  g_assert_nonnull (node);
  sb_json_append_quoted (out, node->string, node->string_len);
  g_assert_cmpstr (out->str, ==, "\"\\ud800x\xc3\xa9\\n\"");
  g_string_free (out, TRUE);
  sb_json_node_free (node);
}

int
main (int    argc,
      char **argv)
{
  g_test_init (&argc, &argv, NULL);
  g_test_add_func ("/json/valid", test_valid);
  g_test_add_func ("/json/syntax", test_syntax);
  g_test_add_func ("/json/utf8", test_utf8);
  g_test_add_func ("/json/duplicates", test_duplicates);
  g_test_add_func ("/json/many-members", test_many_members);
  g_test_add_func ("/json/colliding-names", test_colliding_names);
  g_test_add_func ("/json/depth", test_depth);
  g_test_add_func ("/json/nodes", test_nodes);
  g_test_add_func ("/json/int32", test_int32);
  g_test_add_func ("/json/quote", test_quote);
  g_test_add_func ("/json/round-trip", test_round_trip);
  return g_test_run ();
}
