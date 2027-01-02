/*
 * Tests of the protocol core, without a WebView: the handshake, requests in
 * both directions, events, size limits, the rows of spec section 11, and the
 * origin allowlists (spec sections 9.2 and 12.1).
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-core.h"
#include "sb-json.h"

#include <string.h>

#define ORIGIN "https://app.example"
#define OTHER_ORIGIN "https://other.example"

/* The modules the tests call, which the fixture opens to ORIGIN. */
static const char *const test_modules[] = { "math", "camera", "device", "big", "deep", "slow", "thread", "a" };
static const char *const test_origins[] = { ORIGIN, NULL };

typedef struct _Fixture Fixture;

struct _Fixture
{
  SbCore    *core;
  GPtrArray *sent;     /* char *, without the pings unless raw_pings is set */
  GPtrArray *call_ids; /* char *, "" for none */
  GArray    *diagnostics;
  guint      last_generation;
  /* The ids (char *) of the pings of the connection check (spec section
   * 13.4) that receive() answers, as a connected page does. */
  GPtrArray *pings;
  /* The test handles the pings itself: they are recorded in sent. */
  gboolean raw_pings;
  /* A text that contains it is not delivered. */
  const char *fails;
  /* Runs once, on the next diagnostic. */
  void (*on_report) (Fixture *f);
};

static void
on_send (const char *text,
         gsize       len,
         const char *call_id,
         guint       generation,
         gpointer    user_data)
{
  Fixture *f = user_data;

  if (!f->raw_pings && call_id != NULL && g_str_has_prefix (call_id, "native-ping-"))
    {
      g_ptr_array_add (f->pings, g_strdup (call_id));
      return;
    }
  g_ptr_array_add (f->sent, g_strndup (text, len));
  g_ptr_array_add (f->call_ids, g_strdup (call_id != NULL ? call_id : ""));
  f->last_generation = generation;
  if (f->fails != NULL && g_strstr_len (text, (gssize) len, f->fails) != NULL)
    sb_core_delivery_failed (f->core, call_id, generation, "test");
}

static void
on_diagnostic (SlimBridgeDiagnosticKind kind,
               const char              *message,
               gpointer                 user_data)
{
  Fixture *f = user_data;

  void (*on_report) (Fixture *f) = f->on_report;

  g_test_message ("diagnostic %d: %s", kind, message);
  g_array_append_val (f->diagnostics, kind);
  f->on_report = NULL;
  if (on_report != NULL)
    on_report (f);
}

static void
setup_core (Fixture *f,
            gboolean open_delivery)
{
  f->sent = g_ptr_array_new_with_free_func (g_free);
  f->call_ids = g_ptr_array_new_with_free_func (g_free);
  f->pings = g_ptr_array_new_with_free_func (g_free);
  f->diagnostics = g_array_new (FALSE, FALSE, sizeof (SlimBridgeDiagnosticKind));
  /* The test thread owns the main context, as the GTK main thread does while
   * it dispatches a message, so a handler's answer goes out at once. */
  g_assert_true (g_main_context_acquire (NULL));
  f->core = sb_core_new (SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE, NULL, NULL, on_send, on_diagnostic, f);
  /* Both allowlists fail closed; the tests that are not about them open
   * them, so they keep testing what they did before (#50). */
  for (gsize i = 0; i < G_N_ELEMENTS (test_modules); i++)
    g_assert_true (sb_core_set_allowed_origins (f->core, test_modules[i], test_origins, NULL));
  if (open_delivery)
    sb_core_allow_delivery_to_any_origin (f->core);
  sb_core_set_page_origin (f->core, ORIGIN);
}

static void
setup (Fixture      *f,
       gconstpointer data)
{
  setup_core (f, TRUE);
}

/* Leaves the delivery allowlist as sb_core_new() made it. */
static void
setup_default_delivery (Fixture      *f,
                        gconstpointer data)
{
  setup_core (f, FALSE);
}

static void
teardown (Fixture      *f,
          gconstpointer data)
{
  sb_core_unref (f->core);
  /* Let deferred task callbacks and idles run before the fixture goes. */
  while (g_main_context_iteration (NULL, FALSE))
    ;
  g_main_context_release (NULL);
  g_ptr_array_unref (f->sent);
  g_ptr_array_unref (f->call_ids);
  g_ptr_array_unref (f->pings);
  g_array_unref (f->diagnostics);
}

static void
answer_pings (Fixture    *f,
              const char *origin)
{
  while (f->pings->len > 0)
    {
      g_autofree char *id = g_ptr_array_steal_index (f->pings, 0);
      g_autofree char *answer =
          g_strdup_printf ("{\"id\":\"%s\",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}", id);

      sb_core_receive (f->core, answer, strlen (answer), origin);
    }
}

static void
receive_from (Fixture    *f,
              const char *text,
              const char *origin)
{
  sb_core_receive (f->core, text, strlen (text), origin);
  answer_pings (f, origin);
}

static void
receive (Fixture    *f,
         const char *text)
{
  receive_from (f, text, ORIGIN);
}

static const char *
last (Fixture *f)
{
  g_assert_cmpuint (f->sent->len, >, 0);
  return g_ptr_array_index (f->sent, f->sent->len - 1);
}

static void
assert_sent (Fixture    *f,
             const char *expected)
{
  g_assert_cmpstr (last (f), ==, expected);
}

static void
assert_nothing_sent (Fixture *f,
                     guint    count)
{
  g_assert_cmpuint (f->sent->len, ==, count);
}

static SlimBridgeDiagnosticKind
last_diagnostic (Fixture *f)
{
  g_assert_cmpuint (f->diagnostics->len, >, 0);
  return g_array_index (f->diagnostics, SlimBridgeDiagnosticKind, f->diagnostics->len - 1);
}

static void
connect_page (Fixture *f)
{
  receive (f, "{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
  g_assert_cmpstr (g_ptr_array_index (f->sent, 0), ==, "{\"id\":\"js-1\",\"result\":{\"version\":1}}");
  g_assert_cmpint (sb_core_get_version (f->core), ==, 1);
}

/* Completes the handshake of a page after the first, from @origin; returns
 * the index of the hello result in f->sent. */
static guint
connect_from (Fixture    *f,
              const char *origin)
{
  const char *hello = "{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}";
  guint       index = f->sent->len;

  receive_from (f, hello, origin);
  g_assert_cmpuint (f->sent->len, >, index);
  g_assert_cmpstr (g_ptr_array_index (f->sent, index), ==, "{\"id\":\"js-1\",\"result\":{\"version\":1}}");
  g_assert_cmpint (sb_core_get_version (f->core), ==, 1);
  return index;
}

/* Handlers */

static void
echo_handler (SlimBridgeBridge     *bridge,
              SlimBridgeInvocation *invocation,
              gpointer              user_data)
{
  g_assert_cmpstr (slim_bridge_invocation_get_origin (invocation), ==, ORIGIN);
  slim_bridge_invocation_return_result (invocation, slim_bridge_invocation_get_params (invocation));
}

static void
result_handler (SlimBridgeBridge     *bridge,
                SlimBridgeInvocation *invocation,
                gpointer              user_data)
{
  slim_bridge_invocation_return_result (invocation, user_data);
}

static void
error_handler (SlimBridgeBridge     *bridge,
               SlimBridgeInvocation *invocation,
               gpointer              user_data)
{
  slim_bridge_invocation_return_error (invocation, 1001, "Camera permission denied", user_data);
}

static void
silent_handler (SlimBridgeBridge     *bridge,
                SlimBridgeInvocation *invocation,
                gpointer              user_data)
{
  g_object_unref (invocation);
}

static void
keep_handler (SlimBridgeBridge     *bridge,
              SlimBridgeInvocation *invocation,
              gpointer              user_data)
{
  *(SlimBridgeInvocation **) user_data = invocation;
}

static void
register_or_fail (Fixture                *f,
                  const char             *method,
                  SlimBridgeMethodHandler handler,
                  gpointer                data)
{
  GError *error = NULL;

  g_assert_true (sb_core_register (f->core, method, handler, data, NULL, &error));
  g_assert_no_error (error);
}

/* Calls */

typedef struct
{
  gboolean done;
  char    *result;
  char    *error_data;
  GError  *error;
} CallOutcome;

static void
on_call_done (GObject      *source,
              GAsyncResult *result,
              gpointer      user_data)
{
  CallOutcome *outcome = user_data;

  outcome->result = sb_core_call_finish (NULL, result, &outcome->error_data, &outcome->error);
  outcome->done = TRUE;
}

static void
wait_for (CallOutcome *outcome)
{
  while (!outcome->done)
    g_main_context_iteration (NULL, TRUE);
}

static void
outcome_clear (CallOutcome *outcome)
{
  g_free (outcome->result);
  g_free (outcome->error_data);
  g_clear_error (&outcome->error);
}

/* Tests: handshake */

static void
test_handshake (Fixture      *f,
                gconstpointer data)
{
  connect_page (f);
  /* A later hello gets the fixed version. */
  receive (f, "{\"id\":\"b-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1,2]}}");
  assert_sent (f, "{\"id\":\"b-1\",\"result\":{\"version\":1}}");
  /* A later hello without it gets a mismatch with only the fixed version. */
  receive (f, "{\"id\":\"b-2\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[2]}}");
  assert_sent (f, "{\"id\":\"b-2\",\"error\":{\"code\":-32005,\"message\":\"Unsupported protocol version: no version "
                  "in common\",\"data\":{\"versions\":[1]}}}");
  g_assert_cmpint (sb_core_get_version (f->core), ==, 1);
}

static void
test_version_mismatch (Fixture      *f,
                       gconstpointer data)
{
  receive (f, "{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[2,3]}}");
  assert_sent (f, "{\"id\":\"js-1\",\"error\":{\"code\":-32005,\"message\":\"Unsupported protocol version: no version "
                  "in common\",\"data\":{\"versions\":[1]}}}");
  g_assert_cmpint (sb_core_get_version (f->core), ==, 0);
  /* The handshake is not complete. */
  register_or_fail (f, "math.echo", echo_handler, NULL);
  receive (f, "{\"id\":\"js-2\",\"method\":\"math.echo\"}");
  assert_sent (f, "{\"id\":\"js-2\",\"error\":{\"code\":-32004,\"message\":\"Not connected: the handshake is not "
                  "complete\"}}");
}

static void
test_hello_invalid (Fixture      *f,
                    gconstpointer data)
{
  const char *params[] = {
    "",
    ",\"params\":{}",
    ",\"params\":{\"versions\":[]}",
    ",\"params\":{\"versions\":[0]}",
    ",\"params\":{\"versions\":[1,1]}",
    ",\"params\":{\"versions\":[3,1,2,3]}",
    ",\"params\":{\"versions\":[2147483647,1,2147483647.0]}",
    ",\"params\":{\"versions\":\"1\"}",
    ",\"params\":{\"versions\":[1.5]}",
    ",\"params\":{\"versions\":[2147483648]}",
    ",\"params\":{\"versions\":[-1]}",
  };

  for (gsize i = 0; i < G_N_ELEMENTS (params); i++)
    {
      char *text = g_strdup_printf ("{\"id\":\"h\",\"method\":\"slimbridge.hello\"%s}", params[i]);

      receive (f, text);
      assert_sent (f, "{\"id\":\"h\",\"error\":{\"code\":-32602,\"message\":\"Invalid params: versions must be a "
                      "non-empty array of unique positive integers\"}}");
      g_free (text);
    }
  g_assert_cmpint (sb_core_get_version (f->core), ==, 0);
  /* 1.0 is the integer 1. */
  receive (f, "{\"id\":\"h2\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1.0, 7]}}");
  assert_sent (f, "{\"id\":\"h2\",\"result\":{\"version\":1}}");
  /* The versions may be in any order. */
  receive (f, "{\"id\":\"h3\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[2147483647, 3, 1, 2]}}");
  assert_sent (f, "{\"id\":\"h3\",\"result\":{\"version\":1}}");
}

/* Tests: requests from the page */

static void
test_request (Fixture      *f,
              gconstpointer data)
{
  connect_page (f);
  register_or_fail (f, "math.echo", echo_handler, NULL);
  receive (f, "{\"id\":\"js-2\",\"method\":\"math.echo\",\"params\": {\"b\" : [1, 2.5e3, \"\\u00e9\"]}}");
  assert_sent (f, "{\"id\":\"js-2\",\"result\":{\"b\" : [1, 2.5e3, \"\\u00e9\"]}}");
  receive (f, "{\"id\":\"js-3\",\"method\":\"math.echo\"}");
  assert_sent (f, "{\"id\":\"js-3\",\"result\":{}}");
  /* Unknown top-level members are ignored. */
  receive (f, "{\"id\":\"js-4\",\"method\":\"math.echo\",\"extra\":true}");
  assert_sent (f, "{\"id\":\"js-4\",\"result\":{}}");
}

static void
test_request_errors (Fixture      *f,
                     gconstpointer data)
{
  connect_page (f);
  register_or_fail (f, "math.echo", echo_handler, NULL);

  receive (f, "{\"id\":\"e1\",\"method\":\"camera.zoom\"}");
  assert_sent (f, "{\"id\":\"e1\",\"error\":{\"code\":-32601,\"message\":\"Method not found: camera.zoom\"}}");
  receive (f, "{\"id\":\"e2\",\"method\":\"slimbridge.other\"}");
  assert_sent (f, "{\"id\":\"e2\",\"error\":{\"code\":-32601,\"message\":\"Method not found: slimbridge.other\"}}");
  receive (f, "{\"id\":\"e3\",\"method\":\"getInfo\"}");
  assert_sent (f, "{\"id\":\"e3\",\"error\":{\"code\":-32600,\"message\":\"Invalid message: method is not a valid "
                  "name\"}}");
  receive (f, "{\"id\":\"e4\",\"method\":42}");
  assert_sent (f, "{\"id\":\"e4\",\"error\":{\"code\":-32600,\"message\":\"Invalid message: method is not a valid "
                  "name\"}}");
  /* Several kinds come before invalid params (spec section 11 example). */
  receive (f, "{\"id\":\"js-1\",\"method\":\"device.getInfo\",\"params\":[],\"event\":\"device.changed\"}");
  assert_sent (f, "{\"id\":\"js-1\",\"error\":{\"code\":-32600,\"message\":\"Invalid message: members of several "
                  "kinds\"}}");
  receive (f, "{\"id\":\"e5\",\"method\":\"math.echo\",\"params\":[0.8]}");
  assert_sent (f, "{\"id\":\"e5\",\"error\":{\"code\":-32602,\"message\":\"Invalid params: params must be an "
                  "object\"}}");
  receive (f, "{\"id\":\"e6\",\"method\":\"math.echo\",\"params\":null}");
  assert_sent (f, "{\"id\":\"e6\",\"error\":{\"code\":-32602,\"message\":\"Invalid params: params must be an "
                  "object\"}}");

  /* No valid id: dropped. */
  {
    guint count = f->sent->len;

    receive (f, "{\"id\":1,\"method\":\"math.echo\"}");
    g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_MISSING_ID);
    receive (f, "{\"method\":\"math.echo\"}");
    receive (f, "{\"id\":\"\",\"method\":\"math.echo\"}");
    receive (f, "{\"id\":\"a b\",\"method\":\"math.echo\"}");
    receive (f, "{\"id\":\"0123456789012345678901234567890123456789012345678901234567890123x\",\"method\":\"m.e\"}");
    g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_MISSING_ID);
    assert_nothing_sent (f, count);
  }
}

static void
test_handler_answers (Fixture      *f,
                      gconstpointer data)
{
  connect_page (f);
  register_or_fail (f, "camera.error", error_handler, "{\"permission\":\"camera\"}");
  register_or_fail (f, "camera.badData", error_handler, "{bad");
  register_or_fail (f, "camera.badResult", result_handler, "[1,");
  register_or_fail (f, "camera.null", result_handler, NULL);
  register_or_fail (f, "camera.silent", silent_handler, NULL);

  receive (f, "{\"id\":\"js-1\",\"method\":\"camera.error\"}");
  assert_sent (f, "{\"id\":\"js-1\",\"error\":{\"code\":1001,\"message\":\"Camera permission denied\",\"data\":"
                  "{\"permission\":\"camera\"}}}");
  receive (f, "{\"id\":\"js-2\",\"method\":\"camera.badData\"}");
  assert_sent (f, "{\"id\":\"js-2\",\"error\":{\"code\":1001,\"message\":\"Camera permission denied\"}}");
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_HANDLER_ERROR);
  receive (f, "{\"id\":\"js-3\",\"method\":\"camera.badResult\"}");
  assert_sent (f, "{\"id\":\"js-3\",\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}");
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_HANDLER_ERROR);
  receive (f, "{\"id\":\"js-4\",\"method\":\"camera.null\"}");
  assert_sent (f, "{\"id\":\"js-4\",\"result\":null}");
  receive (f, "{\"id\":\"js-5\",\"method\":\"camera.silent\"}");
  assert_sent (f, "{\"id\":\"js-5\",\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}");
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_HANDLER_ERROR);
}

static char *
nested_arrays (guint levels)
{
  GString *text = g_string_new (NULL);

  for (guint i = 0; i < levels; i++)
    g_string_append_c (text, '[');
  for (guint i = 0; i < levels; i++)
    g_string_append_c (text, ']');
  return g_string_free (text, FALSE);
}

static void
test_response_limits (Fixture      *f,
                      gconstpointer data)
{
  char *big = g_strnfill (SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE, 'x');
  char *big_string = g_strdup_printf ("\"%s\"", big);
  char *deep_ok = nested_arrays (SB_JSON_MAX_DEPTH - 1);
  char *deep = nested_arrays (SB_JSON_MAX_DEPTH);

  connect_page (f);
  register_or_fail (f, "big.result", result_handler, big_string);
  register_or_fail (f, "deep.ok", result_handler, deep_ok);
  register_or_fail (f, "deep.result", result_handler, deep);

  receive (f, "{\"id\":\"js-1\",\"method\":\"big.result\"}");
  assert_sent (f, "{\"id\":\"js-1\",\"error\":{\"code\":-32003,\"message\":\"Message too large: the result exceeds "
                  "1048576 bytes\"}}");
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_RESPONSE_TOO_LARGE);
  receive (f, "{\"id\":\"js-2\",\"method\":\"deep.ok\"}");
  g_assert_true (g_str_has_prefix (last (f), "{\"id\":\"js-2\",\"result\":[[["));
  receive (f, "{\"id\":\"js-3\",\"method\":\"deep.result\"}");
  assert_sent (f, "{\"id\":\"js-3\",\"error\":{\"code\":-32003,\"message\":\"Message too large: the result nests "
                  "deeper than 512 levels\"}}");

  g_free (big);
  g_free (big_string);
  g_free (deep_ok);
  g_free (deep);
}

static void
test_malformed (Fixture      *f,
                gconstpointer data)
{
  struct
  {
    const char              *text;
    SlimBridgeDiagnosticKind kind;
  } cases[] = {
    { "{", SLIM_BRIDGE_DIAGNOSTIC_PARSE_ERROR },
    { "{\"id\":\"a\",\"method\":\"m.e\",\"id\":\"b\"}", SLIM_BRIDGE_DIAGNOSTIC_DUPLICATE_MEMBER },
    { "[1]", SLIM_BRIDGE_DIAGNOSTIC_NOT_AN_OBJECT },
    { "\"text\"", SLIM_BRIDGE_DIAGNOSTIC_NOT_AN_OBJECT },
    { "{\"x\":1}", SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE },
    { "{\"event\":\"bad\"}", SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE },
    { "{\"id\":\"native-1\",\"event\":\"network.statusChanged\"}", SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE },
    { "{\"event\":\"a.b\",\"result\":1}", SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE },
    { "{\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}", SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE },
    { "{\"id\":\"js-1\",\"result\":1,\"error\":{\"code\":1,\"message\":\"x\"}}", SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE },
    { "{\"id\":\"native-9\",\"error\":{\"code\":1.5,\"message\":\"x\"}}", SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE },
    { "{\"id\":\"native-9\",\"error\":{\"code\":1}}", SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE },
    { "{\"id\":\"native-9\",\"error\":\"x\"}", SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE },
    { "{\"id\":\"native-9\",\"result\":1}", SLIM_BRIDGE_DIAGNOSTIC_UNKNOWN_RESPONSE },
    { "{\"event\":\"page.changed\"}", SLIM_BRIDGE_DIAGNOSTIC_RECEIVED_BEFORE_HANDSHAKE },
  };
  char *deep = nested_arrays (SB_JSON_MAX_DEPTH + 1);
  char *deep_message = g_strdup_printf ("{\"id\":\"x\",\"method\":\"m.e\",\"params\":{\"a\":%s}}", deep);
  char *big = g_strnfill (SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE + 1, ' ');

  for (gsize i = 0; i < G_N_ELEMENTS (cases); i++)
    {
      guint before = f->diagnostics->len;

      g_test_message ("%s", cases[i].text);
      receive (f, cases[i].text);
      g_assert_cmpuint (f->diagnostics->len, ==, before + 1);
      g_assert_cmpint (last_diagnostic (f), ==, cases[i].kind);
    }
  receive (f, deep_message);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_TOO_DEEP);
  sb_core_receive (f->core, big, strlen (big), ORIGIN);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_MESSAGE_TOO_LARGE);
  sb_core_receive (f->core, NULL, 0, ORIGIN);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE);
  /* An embedded NUL makes the text invalid, not shorter. */
  sb_core_receive (f->core, "{\"id\":\"a\",\"method\":\"m.e\"}\0x", 28, ORIGIN);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_PARSE_ERROR);
  /* None of these is answered. */
  assert_nothing_sent (f, 0);

  /* Events: the ready signal is dropped silently, and so are application
   * events once connected (there are no native listeners). */
  connect_page (f);
  {
    guint before = f->diagnostics->len;

    receive (f, "{\"event\":\"slimbridge.ready\"}");
    receive (f, "{\"event\":\"page.visibilityChanged\",\"data\":{\"visible\":true}}");
    g_assert_cmpuint (f->diagnostics->len, ==, before);
  }
  g_free (deep);
  g_free (deep_message);
  g_free (big);
}

/* Tests: events to the page */

static void
test_emit (Fixture      *f,
           gconstpointer data)
{
  GError *error = NULL;
  char   *big = g_strnfill (SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE, 'x');
  char   *big_string = g_strdup_printf ("\"%s\"", big);
  char   *deep = nested_arrays (SB_JSON_MAX_DEPTH);

  /* Queued until the page is confirmed, then sent in order. */
  g_assert_true (sb_core_emit (f->core, "network.statusChanged", "{\"online\":false}", &error));
  g_assert_true (sb_core_emit (f->core, "app.didBecomeActive", NULL, &error));
  g_assert_no_error (error);
  assert_nothing_sent (f, 0);
  connect_page (f);
  g_assert_cmpuint (f->sent->len, ==, 3);
  g_assert_cmpstr (g_ptr_array_index (f->sent, 1), ==, "{\"event\":\"network.statusChanged\",\"data\":{\"online\":false}}");
  g_assert_cmpstr (g_ptr_array_index (f->sent, 2), ==, "{\"event\":\"app.didBecomeActive\"}");

  g_assert_true (sb_core_emit (f->core, "a.b", "null", &error));
  assert_sent (f, "{\"event\":\"a.b\",\"data\":null}");

  g_assert_false (sb_core_emit (f->core, "bad", NULL, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_NAME);
  g_clear_error (&error);
  g_assert_false (sb_core_emit (f->core, "slimbridge.ready", NULL, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_RESERVED_NAME);
  g_clear_error (&error);
  g_assert_false (sb_core_emit (f->core, "a.b", "{\"x\":1,\"x\":2}", &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_JSON);
  g_clear_error (&error);
  g_assert_false (sb_core_emit (f->core, "a.b", big_string, &error));
  g_assert_error (error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_MESSAGE_TOO_LARGE);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_EVENT_TOO_LARGE);
  g_clear_error (&error);
  g_assert_false (sb_core_emit (f->core, "a.b", deep, &error));
  g_assert_error (error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_MESSAGE_TOO_LARGE);
  g_clear_error (&error);

  g_free (big);
  g_free (big_string);
  g_free (deep);
}

static void
test_events_dropped_with_page (Fixture      *f,
                               gconstpointer data)
{
  GError *error = NULL;

  g_assert_true (sb_core_emit (f->core, "a.b", NULL, &error));
  sb_core_page_started (f->core);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED);
  connect_page (f);
  assert_nothing_sent (f, 1);
}

/* Tests: calls to the page */

static void
test_call (Fixture      *f,
           gconstpointer data)
{
  CallOutcome outcome = { 0 };

  connect_page (f);
  sb_core_call (f->core, "page.getScrollPosition", NULL, -1, NULL, on_call_done, &outcome);
  assert_sent (f, "{\"id\":\"native-1\",\"method\":\"page.getScrollPosition\"}");
  g_assert_cmpstr (g_ptr_array_index (f->call_ids, f->call_ids->len - 1), ==, "native-1");
  receive (f, "{\"id\":\"native-1\",\"result\":{\"x\":0,\"y\":480}}");
  wait_for (&outcome);
  g_assert_no_error (outcome.error);
  g_assert_cmpstr (outcome.result, ==, "{\"x\":0,\"y\":480}");
  outcome_clear (&outcome);

  memset (&outcome, 0, sizeof outcome);
  sb_core_call (f->core, "page.fail", "{\"a\":1}", -1, NULL, on_call_done, &outcome);
  assert_sent (f, "{\"id\":\"native-2\",\"method\":\"page.fail\",\"params\":{\"a\":1}}");
  receive (f, "{\"id\":\"native-2\",\"error\":{\"code\":7,\"message\":\"No \\u00e9\",\"data\":[1, 2]}}");
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, 7);
  g_assert_cmpstr (outcome.error->message, ==, "No \xc3\xa9");
  g_assert_cmpstr (outcome.error_data, ==, "[1, 2]");
  outcome_clear (&outcome);

  /* The late response of a settled call matches nothing. */
  receive (f, "{\"id\":\"native-2\",\"result\":1}");
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_UNKNOWN_RESPONSE);
}

static void
test_call_queued (Fixture      *f,
                  gconstpointer data)
{
  CallOutcome outcome = { 0 };
  GError     *error = NULL;

  sb_core_call (f->core, "page.a", NULL, -1, NULL, on_call_done, &outcome);
  g_assert_true (sb_core_emit (f->core, "page.b", NULL, &error));
  assert_nothing_sent (f, 0);
  connect_page (f);
  g_assert_cmpuint (f->sent->len, ==, 3);
  g_assert_cmpstr (g_ptr_array_index (f->sent, 1), ==, "{\"id\":\"native-1\",\"method\":\"page.a\"}");
  g_assert_cmpstr (g_ptr_array_index (f->sent, 2), ==, "{\"event\":\"page.b\"}");
  receive (f, "{\"id\":\"native-1\",\"result\":true}");
  wait_for (&outcome);
  g_assert_cmpstr (outcome.result, ==, "true");
  outcome_clear (&outcome);
}

static void
test_call_timeout (Fixture      *f,
                   gconstpointer data)
{
  CallOutcome sent = { 0 };
  CallOutcome queued = { 0 };

  /* While queued, and once sent. */
  sb_core_call (f->core, "page.queued", NULL, 20, NULL, on_call_done, &queued);
  wait_for (&queued);
  g_assert_error (queued.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_TIMEOUT);
  connect_page (f);
  /* The timed-out call left the queue and is never sent. */
  assert_nothing_sent (f, 1);
  sb_core_call (f->core, "page.slow", NULL, 20, NULL, on_call_done, &sent);
  wait_for (&sent);
  g_assert_error (sent.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_TIMEOUT);
  receive (f, "{\"id\":\"native-2\",\"result\":1}");
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_UNKNOWN_RESPONSE);
  outcome_clear (&sent);
  outcome_clear (&queued);
}

static void
test_call_cancel (Fixture      *f,
                  gconstpointer data)
{
  CallOutcome   before = { 0 };
  CallOutcome   after = { 0 };
  GCancellable *cancellable = g_cancellable_new ();
  GCancellable *already = g_cancellable_new ();

  g_cancellable_cancel (already);
  connect_page (f);
  sb_core_call (f->core, "page.x", NULL, 0, already, on_call_done, &before);
  wait_for (&before);
  g_assert_error (before.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_CANCELLED);
  /* A call cancelled before it was made is never sent. */
  assert_nothing_sent (f, 1);

  sb_core_call (f->core, "page.y", NULL, 0, cancellable, on_call_done, &after);
  assert_nothing_sent (f, 2);
  g_cancellable_cancel (cancellable);
  wait_for (&after);
  g_assert_error (after.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_CANCELLED);

  outcome_clear (&before);
  outcome_clear (&after);
  g_object_unref (cancellable);
  g_object_unref (already);
}

static void
test_call_page_gone (Fixture      *f,
                     gconstpointer data)
{
  CallOutcome outstanding = { 0 };
  CallOutcome queued = { 0 };

  connect_page (f);
  sb_core_call (f->core, "page.x", NULL, 0, NULL, on_call_done, &outstanding);
  sb_core_page_started (f->core);
  sb_core_call (f->core, "page.y", NULL, 0, NULL, on_call_done, &queued);
  wait_for (&outstanding);
  g_assert_error (outstanding.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  sb_core_detach (f->core);
  wait_for (&queued);
  g_assert_error (queued.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  outcome_clear (&outstanding);
  outcome_clear (&queued);
}

/* Queue bound (spec section 13.6): a data-less event {"event":"page.x"} is
 * 18 bytes, so with a bound of 36 two events fit exactly (36 bytes) and a
 * third is dropped. The tests lower the bound through the internal seam; the
 * bound is fixed in production. */

static void
test_queue_bound_drops_event (Fixture      *f,
                              gconstpointer data)
{
  GError *error = NULL;

  sb_core_set_queue_size_limit_for_tests (f->core, 36);
  g_assert_true (sb_core_emit (f->core, "page.a", NULL, &error)); /* 18 bytes, queued */
  g_assert_no_error (error);
  g_assert_true (sb_core_emit (f->core, "page.b", NULL, &error)); /* 36 bytes: exactly the bound, still queued */
  g_assert_no_error (error);
  g_assert_true (sb_core_emit (f->core, "page.c", NULL, &error)); /* 54 > 36: dropped */
  g_assert_no_error (error);
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 36);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED);
  connect_page (f);
  /* The two that fit were sent (the hello result and two events); the dropped
   * one never was. */
  g_assert_cmpuint (f->sent->len, ==, 3);
  g_assert_cmpstr (g_ptr_array_index (f->sent, 1), ==, "{\"event\":\"page.a\"}");
  g_assert_cmpstr (g_ptr_array_index (f->sent, 2), ==, "{\"event\":\"page.b\"}");
}

static void
test_queue_bound_rejects_call (Fixture      *f,
                               gconstpointer data)
{
  CallOutcome outcome = { 0 };
  GError     *error = NULL;

  sb_core_set_queue_size_limit_for_tests (f->core, 50);
  g_assert_true (sb_core_emit (f->core, "page.a", NULL, &error)); /* 36 bytes queued */
  g_assert_true (sb_core_emit (f->core, "page.b", NULL, &error));
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 36);
  /* The call does not fit in the full queue: it rejects with -32004 and is
   * never queued. */
  sb_core_call (f->core, "page.x", NULL, -1, NULL, on_call_done, &outcome);
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 36);
  outcome_clear (&outcome);
}

/* A call the caller already cancelled fails with -32002 (Cancelled) even when
 * the queue is full: the bound must not turn the caller's own cancellation
 * into a connection failure (spec section 9.3). */
static void
test_queue_bound_already_cancelled_call (Fixture      *f,
                                         gconstpointer data)
{
  CallOutcome   outcome = { 0 };
  GError       *error = NULL;
  GCancellable *cancellable = g_cancellable_new ();

  g_cancellable_cancel (cancellable);
  sb_core_set_queue_size_limit_for_tests (f->core, 50);
  g_assert_true (sb_core_emit (f->core, "page.a", NULL, &error)); /* 36 bytes queued */
  g_assert_true (sb_core_emit (f->core, "page.b", NULL, &error));
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 36);
  sb_core_call (f->core, "page.x", NULL, -1, cancellable, on_call_done, &outcome);
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_CANCELLED);
  /* The call was never queued: the queue is untouched. */
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 36);
  outcome_clear (&outcome);
  g_object_unref (cancellable);
}

static void
test_queue_bound_total_goes_down_on_flush (Fixture      *f,
                                           gconstpointer data)
{
  GError *error = NULL;

  sb_core_set_queue_size_limit_for_tests (f->core, 50);
  g_assert_true (sb_core_emit (f->core, "page.a", NULL, &error));
  g_assert_true (sb_core_emit (f->core, "page.b", NULL, &error));
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 36);
  connect_page (f);
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 0);
}

static void
test_queue_bound_total_goes_down_on_timeout (Fixture      *f,
                                             gconstpointer data)
{
  CallOutcome outcome = { 0 };

  sb_core_set_queue_size_limit_for_tests (f->core, 200);
  sb_core_call (f->core, "page.x", NULL, 20, NULL, on_call_done, &outcome); /* queued */
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) > 0);
  wait_for (&outcome); /* the context runs; the 20 ms timer ends the call */
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_TIMEOUT);
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 0);
  outcome_clear (&outcome);
}

static void
test_queue_bound_total_goes_down_on_cancel (Fixture      *f,
                                            gconstpointer data)
{
  CallOutcome   outcome = { 0 };
  GCancellable *cancellable = g_cancellable_new ();

  sb_core_set_queue_size_limit_for_tests (f->core, 200);
  sb_core_call (f->core, "page.x", NULL, 0, cancellable, on_call_done, &outcome); /* queued */
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) > 0);
  g_cancellable_cancel (cancellable);
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_CANCELLED);
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 0);
  outcome_clear (&outcome);
  g_object_unref (cancellable);
}

static void
test_queue_bound_total_goes_down_when_page_gone (Fixture      *f,
                                                 gconstpointer data)
{
  GError *error = NULL;

  sb_core_set_queue_size_limit_for_tests (f->core, 200);
  g_assert_true (sb_core_emit (f->core, "page.a", NULL, &error)); /* queued */
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 18);
  sb_core_page_started (f->core); /* a new page: the old queue is dropped */
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 0);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED);
}

static void
test_queue_bound_is_the_larger_of_16mib_and_max_message_size (Fixture      *f,
                                                              gconstpointer data)
{
  /* With the default 1 MiB limit, the bound is 16 MiB. */
  g_assert_true (sb_core_get_queue_size_limit_for_tests (f->core) == (gsize) (16 * 1024 * 1024));
  /* A larger message size limit raises the bound to it. */
  SbCore *big = sb_core_new (17 * 1024 * 1024, NULL, NULL, on_send, on_diagnostic, f);
  g_assert_true (sb_core_get_queue_size_limit_for_tests (big) == (gsize) (17 * 1024 * 1024));
  sb_core_unref (big);
}

/* A diagnostics hook that forwards every diagnostic to the page as an event, as
 * a diagnostics panel does. The forwarded event meets the same full queue; without
 * the guard its drop is reported too and the hook reenters without end. The counter
 * bounds the reentry so a regression fails the test, not the stack. */
typedef struct
{
  SbCore  *core;
  guint    reports;
  gboolean enabled;
} OverflowHook;

static void
on_overflow_diagnostic (SlimBridgeDiagnosticKind kind,
                        const char              *message,
                        gpointer                 user_data)
{
  OverflowHook *hook = user_data;
  GError       *error = NULL;

  (void) kind;
  (void) message;
  hook->reports++;
  if (hook->enabled && hook->reports <= 10)
    {
      sb_core_emit (hook->core, "diagnostics.reported", NULL, &error);
      g_clear_error (&error);
    }
}

static void
on_ignore_send (const char *text,
                gsize       len,
                const char *call_id,
                guint       generation,
                gpointer    user_data)
{
  (void) text;
  (void) len;
  (void) call_id;
  (void) generation;
  (void) user_data;
}

static void
test_queue_bound_overflow_report_does_not_reenter (Fixture      *f,
                                                   gconstpointer data)
{
  OverflowHook hook = { NULL, 0, TRUE };
  GError      *error = NULL;
  SbCore      *core;

  (void) f;
  (void) data;
  core = sb_core_new (SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE, NULL, NULL, on_ignore_send,
                      on_overflow_diagnostic, &hook);
  hook.core = core;
  sb_core_set_queue_size_limit_for_tests (core, 36);
  g_assert_true (sb_core_emit (core, "page.a", NULL, &error)); /* 18 bytes, queued */
  g_assert_no_error (error);
  g_assert_true (sb_core_emit (core, "page.b", NULL, &error)); /* 36: exactly the bound */
  g_assert_no_error (error);
  g_assert_true (sb_core_get_queued_bytes_for_tests (core) == 36);
  /* The next event does not fit: it is dropped and reported once; the hook's
   * forwarded event meets the same full queue and is dropped without another
   * report. */
  g_assert_true (sb_core_emit (core, "page.c", NULL, &error));
  g_assert_no_error (error);
  g_assert_cmpuint (hook.reports, ==, 1);
  g_assert_true (sb_core_get_queued_bytes_for_tests (core) == 36);
  /* The guard ends with the report: a later overflow is reported again. */
  hook.enabled = FALSE;
  g_assert_true (sb_core_emit (core, "page.d", NULL, &error));
  g_assert_no_error (error);
  g_assert_cmpuint (hook.reports, ==, 2);
  sb_core_unref (core);
}

static void
test_call_not_delivered (Fixture      *f,
                         gconstpointer data)
{
  CallOutcome outcome = { 0 };

  connect_page (f);
  sb_core_call (f->core, "page.x", NULL, 0, NULL, on_call_done, &outcome);
  sb_core_delivery_failed (f->core, "native-1", f->last_generation, "test");
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ERROR);
  outcome_clear (&outcome);
}

static void
test_call_invalid (Fixture      *f,
                   gconstpointer data)
{
  CallOutcome outcome = { 0 };

  sb_core_call (f->core, "page.x", "[1]", -1, NULL, on_call_done, &outcome);
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_ARGUMENT);
  outcome_clear (&outcome);

  memset (&outcome, 0, sizeof outcome);
  sb_core_call (f->core, "slimbridge.hello", NULL, -1, NULL, on_call_done, &outcome);
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_RESERVED_NAME);
  outcome_clear (&outcome);

  memset (&outcome, 0, sizeof outcome);
  sb_core_call (f->core, "page.x", NULL, -5, NULL, on_call_done, &outcome);
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_ARGUMENT);
  outcome_clear (&outcome);
  assert_nothing_sent (f, 0);
}

/* Tests: pages, generations, threads */

static void
test_answer_after_page_gone (Fixture      *f,
                             gconstpointer data)
{
  SlimBridgeInvocation *invocation = NULL;

  connect_page (f);
  register_or_fail (f, "slow.op", keep_handler, &invocation);
  receive (f, "{\"id\":\"js-2\",\"method\":\"slow.op\"}");
  g_assert_nonnull (invocation);
  sb_core_page_started (f->core);
  slim_bridge_invocation_return_result (invocation, "1");
  /* The answer belonged to the page that went away. */
  assert_nothing_sent (f, 1);
}

static void
test_restore_version (Fixture      *f,
                      gconstpointer data)
{
  GError *error = NULL;

  connect_page (f);
  sb_core_page_started (f->core);
  g_assert_true (sb_core_emit (f->core, "page.back", NULL, &error));
  assert_nothing_sent (f, 1);
  sb_core_restore_version (f->core, 1, TRUE);
  g_assert_cmpint (sb_core_get_version (f->core), ==, 1);
  assert_sent (f, "{\"event\":\"page.back\"}");
}

/* A page restored from the back/forward cache may still answer a request
 * sent before it left: that late response must not settle a newer call. */
static void
test_ids_across_restore (Fixture      *f,
                         gconstpointer data)
{
  CallOutcome before = { 0 };
  CallOutcome after = { 0 };

  connect_page (f);
  sb_core_call (f->core, "page.a", NULL, 0, NULL, on_call_done, &before);
  assert_sent (f, "{\"id\":\"native-1\",\"method\":\"page.a\"}");
  sb_core_page_started (f->core);
  wait_for (&before);
  g_assert_error (before.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  sb_core_restore_version (f->core, 1, TRUE);
  sb_core_call (f->core, "page.b", NULL, 0, NULL, on_call_done, &after);
  assert_sent (f, "{\"id\":\"native-2\",\"method\":\"page.b\"}");
  receive (f, "{\"id\":\"native-1\",\"result\":\"late\"}");
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_UNKNOWN_RESPONSE);
  receive (f, "{\"id\":\"native-2\",\"result\":\"fresh\"}");
  wait_for (&after);
  g_assert_cmpstr (after.result, ==, "\"fresh\"");
  outcome_clear (&before);
  outcome_clear (&after);
}

static gpointer
answer_in_thread (gpointer data)
{
  slim_bridge_invocation_return_result (data, "\"from a thread\"");
  return NULL;
}

static void
thread_handler (SlimBridgeBridge     *bridge,
                SlimBridgeInvocation *invocation,
                gpointer              user_data)
{
  g_thread_unref (g_thread_new ("answer", answer_in_thread, invocation));
}

static void
test_answer_from_thread (Fixture      *f,
                         gconstpointer data)
{
  connect_page (f);
  register_or_fail (f, "thread.op", thread_handler, NULL);
  receive (f, "{\"id\":\"js-2\",\"method\":\"thread.op\"}");
  while (f->sent->len < 2)
    g_main_context_iteration (NULL, TRUE);
  assert_sent (f, "{\"id\":\"js-2\",\"result\":\"from a thread\"}");
}

static void
test_registration (Fixture      *f,
                   gconstpointer data)
{
  GError *error = NULL;

  g_assert_false (sb_core_register (f->core, "nope", echo_handler, NULL, NULL, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_NAME);
  g_clear_error (&error);
  g_assert_false (sb_core_register (f->core, "slimbridge.hello", echo_handler, NULL, NULL, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_RESERVED_NAME);
  g_clear_error (&error);
  register_or_fail (f, "a.b", echo_handler, NULL);
  g_assert_false (sb_core_register (f->core, "a.b", echo_handler, NULL, NULL, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_ALREADY_REGISTERED);
  g_clear_error (&error);
  g_assert_true (sb_core_unregister (f->core, "a.b"));
  g_assert_false (sb_core_unregister (f->core, "a.b"));

  connect_page (f);
  receive (f, "{\"id\":\"js-2\",\"method\":\"a.b\"}");
  assert_sent (f, "{\"id\":\"js-2\",\"error\":{\"code\":-32601,\"message\":\"Method not found: a.b\"}}");
}

static void
test_detach (Fixture      *f,
             gconstpointer data)
{
  GError *error = NULL;

  connect_page (f);
  sb_core_detach (f->core);
  receive (f, "{\"id\":\"js-2\",\"method\":\"a.b\"}");
  g_assert_true (sb_core_emit (f->core, "a.b", NULL, &error));
  assert_nothing_sent (f, 1);
}

/* #297: a handler that unregisters its own method or detaches the bridge
 * while it runs keeps its user_data for the rest of the call, and the app's
 * destroy notify runs only after the call returns. */

typedef struct
{
  SbCore     *core;
  const char *method;
  const char *text;
} LifetimeData;

static gboolean user_data_destroyed;

static void
user_data_free (gpointer data)
{
  user_data_destroyed = TRUE;
  g_free (data);
}

static void
unregister_op_handler (SlimBridgeBridge     *bridge,
                       SlimBridgeInvocation *invocation,
                       gpointer              user_data)
{
  LifetimeData *data = user_data;

  g_assert_true (sb_core_unregister (data->core, data->method));
  g_assert_false (user_data_destroyed);
  slim_bridge_invocation_return_result (invocation, data->text);
}

static void
test_unregister_during_dispatch (Fixture      *f,
                                 gconstpointer unused)
{
  LifetimeData *lifetime;
  GError       *error = NULL;

  user_data_destroyed = FALSE;
  connect_page (f);
  lifetime = g_new0 (LifetimeData, 1);
  lifetime->core = f->core;
  lifetime->method = "a.once";
  lifetime->text = "\"still here\"";
  g_assert_true (sb_core_register (f->core, "a.once", unregister_op_handler, lifetime, user_data_free, &error));
  g_assert_no_error (error);
  receive (f, "{\"id\":\"js-2\",\"method\":\"a.once\"}");
  /* The answer was built from user_data after the unregister, intact. */
  assert_sent (f, "{\"id\":\"js-2\",\"result\":\"still here\"}");
  g_assert_true (user_data_destroyed);
}

static void
detach_op_handler (SlimBridgeBridge     *bridge,
                   SlimBridgeInvocation *invocation,
                   gpointer              user_data)
{
  LifetimeData *data = user_data;

  sb_core_detach (data->core);
  g_assert_false (user_data_destroyed);
  slim_bridge_invocation_return_result (invocation, data->text);
}

static void
test_detach_during_dispatch (Fixture      *f,
                             gconstpointer unused)
{
  LifetimeData *lifetime;
  GError       *error = NULL;

  user_data_destroyed = FALSE;
  connect_page (f);
  lifetime = g_new0 (LifetimeData, 1);
  lifetime->core = f->core;
  lifetime->text = "\"still here\"";
  g_assert_true (sb_core_register (f->core, "a.close", detach_op_handler, lifetime, user_data_free, &error));
  g_assert_no_error (error);
  receive (f, "{\"id\":\"js-2\",\"method\":\"a.close\"}");
  g_assert_true (sb_core_is_detached (f->core));
  /* The detach silenced the bridge, so the answer is dropped; the handler
   * ran to completion with its user_data, freed only after the call. */
  assert_nothing_sent (f, 1);
  g_assert_true (user_data_destroyed);
}

/* The spec's example messages: valid ones parse, and no message, valid or
 * not, upsets the core. */
static void
feed_directory (Fixture    *f,
                const char *directory,
                gboolean    valid)
{
  GDir       *dir = g_dir_open (directory, 0, NULL);
  const char *name;
  guint       count = 0;

  if (dir == NULL)
    return;
  while ((name = g_dir_read_name (dir)) != NULL)
    {
      char *path;
      char *contents;
      gsize len;

      if (!g_str_has_suffix (name, ".json"))
        continue;
      path = g_build_filename (directory, name, NULL);
      g_assert_true (g_file_get_contents (path, &contents, &len, NULL));
      if (valid)
        {
          SbJsonError problem;

          sb_json_parse (contents, len, SB_JSON_MAX_DEPTH, 0, &problem, NULL);
          g_assert_cmpint (problem, ==, SB_JSON_ERROR_NONE);
        }
      sb_core_receive (f->core, contents, len, ORIGIN);
      g_free (contents);
      g_free (path);
      count++;
    }
  g_dir_close (dir);
  g_assert_cmpuint (count, >, 0);
}

static void
test_spec_examples (Fixture      *f,
                    gconstpointer data)
{
  const char *root = g_getenv ("SLIMBRIDGE_SPEC_EXAMPLES");
  char       *valid, *invalid, *handshake_valid, *handshake_invalid;

  if (root == NULL)
    {
      g_test_skip ("SLIMBRIDGE_SPEC_EXAMPLES is not set");
      return;
    }
  register_or_fail (f, "camera.takePhoto", echo_handler, NULL);
  register_or_fail (f, "device.getInfo", echo_handler, NULL);
  connect_page (f);
  valid = g_build_filename (root, "valid", NULL);
  invalid = g_build_filename (root, "invalid", NULL);
  handshake_valid = g_build_filename (root, "handshake", "valid", NULL);
  handshake_invalid = g_build_filename (root, "handshake", "invalid", NULL);
  feed_directory (f, valid, TRUE);
  feed_directory (f, invalid, FALSE);
  feed_directory (f, handshake_valid, TRUE);
  feed_directory (f, handshake_invalid, FALSE);
  /* Every answer is a valid message. */
  for (guint i = 0; i < f->sent->len; i++)
    {
      const char *text = g_ptr_array_index (f->sent, i);
      SbJsonError problem;

      sb_json_parse (text, strlen (text), SB_JSON_MAX_DEPTH, 0, &problem, NULL);
      g_assert_cmpint (problem, ==, SB_JSON_ERROR_NONE);
    }
  g_free (valid);
  g_free (invalid);
  g_free (handshake_valid);
  g_free (handshake_invalid);
}

/* Tests: the per-module origin allowlist (spec section 9.2) */

static void
test_origin_allowlist (Fixture      *f,
                       gconstpointer data)
{
  static const char *const none[] = { NULL };

  connect_page (f);
  register_or_fail (f, "math.echo", echo_handler, NULL);
  register_or_fail (f, "math.answer", result_handler, "42");
  register_or_fail (f, "other.answer", result_handler, "42");

  /* An allowed origin reaches the handler, in any spelling of it. */
  receive (f, "{\"id\":\"o1\",\"method\":\"math.echo\"}");
  assert_sent (f, "{\"id\":\"o1\",\"result\":{}}");
  receive_from (f, "{\"id\":\"o2\",\"method\":\"math.answer\"}", "HTTPS://App.example:443");
  assert_sent (f, "{\"id\":\"o2\",\"result\":42}");

  /* Another origin gets -32000, whether or not the method exists, so it
   * cannot learn which methods do. */
  receive_from (f, "{\"id\":\"o3\",\"method\":\"math.echo\"}", OTHER_ORIGIN);
  assert_sent (f, "{\"id\":\"o3\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: https://other.example\"}}");
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_ORIGIN_NOT_ALLOWED);
  receive_from (f, "{\"id\":\"o4\",\"method\":\"math.missing\"}", OTHER_ORIGIN);
  assert_sent (f, "{\"id\":\"o4\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: https://other.example\"}}");
  /* Not the same origin: another scheme, subdomain, or port. */
  receive_from (f, "{\"id\":\"o5\",\"method\":\"math.answer\"}", "http://app.example");
  assert_sent (f, "{\"id\":\"o5\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: http://app.example\"}}");
  receive_from (f, "{\"id\":\"o6\",\"method\":\"math.answer\"}", "https://www.app.example");
  assert_sent (f, "{\"id\":\"o6\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: "
                  "https://www.app.example\"}}");
  receive_from (f, "{\"id\":\"o7\",\"method\":\"math.answer\"}", "https://app.example:8443");
  assert_sent (f, "{\"id\":\"o7\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: "
                  "https://app.example:8443\"}}");
  /* An opaque origin matches no entry. */
  receive_from (f, "{\"id\":\"o8\",\"method\":\"math.answer\"}", "null");
  assert_sent (f, "{\"id\":\"o8\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: null\"}}");

  /* A module without an allowlist is callable from no origin, even with a
   * registered handler. */
  receive (f, "{\"id\":\"o9\",\"method\":\"other.answer\"}");
  assert_sent (f, "{\"id\":\"o9\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: https://app.example\"}}");
  receive (f, "{\"id\":\"o10\",\"method\":\"nothing.here\"}");
  assert_sent (f, "{\"id\":\"o10\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: "
                  "https://app.example\"}}");

  /* The slimbridge module is not subject to it. */
  receive_from (f, "{\"id\":\"o11\",\"method\":\"slimbridge.other\"}", OTHER_ORIGIN);
  assert_sent (f, "{\"id\":\"o11\",\"error\":{\"code\":-32601,\"message\":\"Method not found: slimbridge.other\"}}");
  receive_from (f, "{\"id\":\"o12\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}", OTHER_ORIGIN);
  assert_sent (f, "{\"id\":\"o12\",\"result\":{\"version\":1}}");

  /* Any origin, opaque ones included. */
  g_assert_true (sb_core_allow_any_origin (f->core, "other", NULL));
  receive_from (f, "{\"id\":\"o13\",\"method\":\"other.answer\"}", "null");
  assert_sent (f, "{\"id\":\"o13\",\"result\":42}");
  receive_from (f, "{\"id\":\"o14\",\"method\":\"other.answer\"}", OTHER_ORIGIN);
  assert_sent (f, "{\"id\":\"o14\",\"result\":42}");

  /* An empty allowlist allows no origin. */
  g_assert_true (sb_core_set_allowed_origins (f->core, "other", none, NULL));
  receive (f, "{\"id\":\"o15\",\"method\":\"other.answer\"}");
  assert_sent (f, "{\"id\":\"o15\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: "
                  "https://app.example\"}}");

  /* Removed: no origin again. */
  g_assert_true (sb_core_remove_allowed_origins (f->core, "math"));
  g_assert_false (sb_core_remove_allowed_origins (f->core, "math"));
  receive (f, "{\"id\":\"o16\",\"method\":\"math.answer\"}");
  assert_sent (f, "{\"id\":\"o16\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: "
                  "https://app.example\"}}");
}

static void
test_origin_before_handshake (Fixture      *f,
                              gconstpointer data)
{
  /* Before the handshake, -32004 whatever the origin. */
  receive_from (f, "{\"id\":\"b1\",\"method\":\"math.echo\"}", OTHER_ORIGIN);
  assert_sent (f, "{\"id\":\"b1\",\"error\":{\"code\":-32004,\"message\":\"Not connected: the handshake is not "
                  "complete\"}}");
  /* The handshake itself is open to every origin. */
  connect_from (f, OTHER_ORIGIN);
  receive_from (f, "{\"id\":\"b2\",\"method\":\"math.echo\"}", OTHER_ORIGIN);
  assert_sent (f, "{\"id\":\"b2\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: https://other.example\"}}");
}

static void
test_origin_registration (Fixture      *f,
                          gconstpointer data)
{
  static const char *const bad[] = { ORIGIN, "https://*.app.example", NULL };
  static const char *const other[] = { OTHER_ORIGIN, NULL };
  static const char *const modules[] = { "", "Math", "math.echo", "9lives", "ma-th" };
  GError                  *error = NULL;

  for (gsize i = 0; i < G_N_ELEMENTS (modules); i++)
    {
      g_assert_false (sb_core_set_allowed_origins (f->core, modules[i], other, &error));
      g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_MODULE);
      g_clear_error (&error);
      g_assert_false (sb_core_allow_any_origin (f->core, modules[i], &error));
      g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_MODULE);
      g_clear_error (&error);
    }
  g_assert_false (sb_core_set_allowed_origins (f->core, NULL, other, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_MODULE);
  g_clear_error (&error);
  g_assert_false (sb_core_set_allowed_origins (f->core, "slimbridge", other, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_RESERVED_NAME);
  g_clear_error (&error);
  g_assert_false (sb_core_allow_any_origin (f->core, "slimbridge", &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_RESERVED_NAME);
  g_clear_error (&error);
  g_assert_false (sb_core_remove_allowed_origins (f->core, NULL));

  /* A list with an invalid entry changes nothing. */
  g_assert_false (sb_core_set_allowed_origins (f->core, "math", bad, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_ORIGIN);
  g_clear_error (&error);
  connect_page (f);
  register_or_fail (f, "math.echo", echo_handler, NULL);
  receive (f, "{\"id\":\"r1\",\"method\":\"math.echo\"}");
  assert_sent (f, "{\"id\":\"r1\",\"result\":{}}");
}

/* Tests: the delivery allowlist (spec section 12.1) */

static void
test_delivery_closed_by_default (Fixture      *f,
                                 gconstpointer data)
{
  CallOutcome outcome = { 0 };
  GError     *error = NULL;
  guint       count;

  connect_page (f);
  count = f->sent->len;

  /* A refused event is dropped and reported; a refused call is never sent,
   * and fails with -32004. */
  g_assert_true (sb_core_emit (f->core, "network.statusChanged", NULL, &error));
  g_assert_no_error (error);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED);
  sb_core_call (f->core, "page.get", NULL, -1, NULL, on_call_done, &outcome);
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED);
  outcome_clear (&outcome);
  assert_nothing_sent (f, count);

  /* Answers to the page's requests are not subject to it. */
  register_or_fail (f, "math.echo", echo_handler, NULL);
  receive (f, "{\"id\":\"d1\",\"method\":\"math.echo\"}");
  assert_sent (f, "{\"id\":\"d1\",\"result\":{}}");
  /* Nor is slimbridge.ready. */
  sb_core_send_ready (f->core);
  assert_sent (f, "{\"event\":\"slimbridge.ready\"}");
}

static void
test_delivery_allowlist (Fixture      *f,
                         gconstpointer data)
{
  static const char *const allowed[] = { "HTTPS://APP.example:443/", NULL };
  static const char *const other[] = { OTHER_ORIGIN, NULL };
  static const char *const bad[] = { OTHER_ORIGIN, "https://app.example/path", NULL };
  CallOutcome              outcome = { 0 };
  GError                  *error = NULL;
  guint                    count;

  g_assert_true (sb_core_set_delivery_allowed_origins (f->core, allowed, &error));
  g_assert_no_error (error);
  connect_page (f);
  g_assert_true (sb_core_emit (f->core, "a.b", NULL, &error));
  assert_sent (f, "{\"event\":\"a.b\"}");
  sb_core_call (f->core, "page.get", NULL, -1, NULL, on_call_done, &outcome);
  assert_sent (f, "{\"id\":\"native-1\",\"method\":\"page.get\"}");
  receive (f, "{\"id\":\"native-1\",\"result\":1}");
  wait_for (&outcome);
  g_assert_cmpstr (outcome.result, ==, "1");
  outcome_clear (&outcome);

  /* An invalid entry changes nothing. */
  g_assert_false (sb_core_set_delivery_allowed_origins (f->core, bad, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_ORIGIN);
  g_clear_error (&error);
  g_assert_true (sb_core_emit (f->core, "a.c", NULL, &error));
  assert_sent (f, "{\"event\":\"a.c\"}");

  /* Another origin's list: refused. */
  g_assert_true (sb_core_set_delivery_allowed_origins (f->core, other, &error));
  count = f->sent->len;
  g_assert_true (sb_core_emit (f->core, "a.d", NULL, &error));
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED);
  memset (&outcome, 0, sizeof outcome);
  sb_core_call (f->core, "page.get", NULL, -1, NULL, on_call_done, &outcome);
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  outcome_clear (&outcome);
  assert_nothing_sent (f, count);

  /* An opaque page: only "any" delivers to it. */
  sb_core_set_page_origin (f->core, "null");
  g_assert_true (sb_core_emit (f->core, "a.e", NULL, &error));
  assert_nothing_sent (f, count);
  sb_core_allow_delivery_to_any_origin (f->core);
  g_assert_true (sb_core_emit (f->core, "a.f", NULL, &error));
  assert_sent (f, "{\"event\":\"a.f\"}");

  /* Removed: closed again. */
  sb_core_remove_delivery_allowed_origins (f->core);
  count = f->sent->len;
  g_assert_true (sb_core_emit (f->core, "a.g", NULL, &error));
  assert_nothing_sent (f, count);
}

static void
test_delivery_queued (Fixture      *f,
                      gconstpointer data)
{
  static const char *const allowed[] = { ORIGIN, NULL };
  static const char *const other[] = { OTHER_ORIGIN, NULL };
  CallOutcome              outcome = { 0 };
  GError                  *error = NULL;
  guint                    index;

  /* Queued before the handshake, and checked when the queue is sent, with
   * the allowlist in force then. */
  sb_core_remove_delivery_allowed_origins (f->core);
  g_assert_true (sb_core_emit (f->core, "a.queued", NULL, &error));
  sb_core_call (f->core, "page.queued", NULL, -1, NULL, on_call_done, &outcome);
  g_assert_true (sb_core_set_delivery_allowed_origins (f->core, allowed, &error));
  connect_page (f);
  g_assert_cmpuint (f->sent->len, ==, 3);
  g_assert_cmpstr (g_ptr_array_index (f->sent, 1), ==, "{\"event\":\"a.queued\"}");
  g_assert_cmpstr (g_ptr_array_index (f->sent, 2), ==, "{\"id\":\"native-1\",\"method\":\"page.queued\"}");
  receive (f, "{\"id\":\"native-1\",\"result\":true}");
  wait_for (&outcome);
  outcome_clear (&outcome);

  /* The next page is not on the list: its queue is refused. */
  sb_core_page_started (f->core);
  g_assert_true (sb_core_emit (f->core, "a.next", NULL, &error));
  memset (&outcome, 0, sizeof outcome);
  sb_core_call (f->core, "page.next", NULL, -1, NULL, on_call_done, &outcome);
  sb_core_set_page_origin (f->core, OTHER_ORIGIN);
  index = connect_from (f, OTHER_ORIGIN);
  g_assert_cmpuint (f->sent->len, ==, index + 1);
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED);
  outcome_clear (&outcome);

  /* A new page has no origin until it is set: nothing is delivered. */
  sb_core_page_started (f->core);
  g_assert_true (sb_core_set_delivery_allowed_origins (f->core, other, &error));
  index = connect_from (f, OTHER_ORIGIN);
  g_assert_true (sb_core_emit (f->core, "a.unknown", NULL, &error));
  g_assert_cmpuint (f->sent->len, ==, index + 1);
  sb_core_set_page_origin (f->core, OTHER_ORIGIN);
  g_assert_true (sb_core_emit (f->core, "a.known", NULL, &error));
  assert_sent (f, "{\"event\":\"a.known\"}");
}

/* Tests: the messages that wait to be handled (spec section 10.2, #330) */

/* A core that parses on its worker, as the bridge's does. */
static void
setup_worker (Fixture      *f,
              gconstpointer data)
{
  setup_core (f, TRUE);
  sb_core_start_worker (f->core);
}

/* Detaches first, as the bridge does, so that the waiting messages go. */
static void
teardown_worker (Fixture      *f,
                 gconstpointer data)
{
  sb_core_detach (f->core);
  teardown (f, data);
}

static void
wait_for_sent (Fixture *f,
               guint    count)
{
  while (f->sent->len < count)
    g_main_context_iteration (NULL, TRUE);
}

static void
wait_for_diagnostics (Fixture *f,
                      guint    count)
{
  while (f->diagnostics->len < count)
    g_main_context_iteration (NULL, TRUE);
}

/* Waits until the worker has parsed a message, without handling it: the main
 * thread is busy. */
static void
wait_for_parsed (void)
{
  while (!g_main_context_pending (NULL))
    g_usleep (100);
}

static void
connect_worker (Fixture *f)
{
  receive (f, "{\"id\":\"js-0\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
  /* Nothing is handled before the main context runs. */
  assert_nothing_sent (f, 0);
  wait_for_sent (f, 1);
  assert_sent (f, "{\"id\":\"js-0\",\"result\":{\"version\":1}}");
  /* The ping went out with the hello result. */
  g_assert_cmpuint (f->pings->len, ==, 1);
  answer_pings (f, ORIGIN);
  while (!sb_core_is_page_confirmed (f->core))
    g_main_context_iteration (NULL, TRUE);
}

static void
receive_request (Fixture *f,
                 guint    id)
{
  g_autofree char *text = g_strdup_printf ("{\"id\":\"js-%03u\",\"method\":\"math.none\"}", id);

  receive (f, text);
}

static void
assert_request_answered (Fixture *f,
                         guint    index,
                         guint    id)
{
  g_autofree char *expected = g_strdup_printf (
      "{\"id\":\"js-%03u\",\"error\":{\"code\":-32601,\"message\":\"Method not found: math.none\"}}", id);

  g_assert_cmpstr (g_ptr_array_index (f->sent, index), ==, expected);
}

static void
test_backlog_bound (Fixture      *f,
                    gconstpointer data)
{
  gsize size = strlen ("{\"id\":\"js-001\",\"method\":\"math.none\"}");

  connect_worker (f);
  sb_core_set_backlog_limits_for_tests (f->core, 2 * size, G_MAXUINT);
  receive_request (f, 1);
  receive_request (f, 2);
  receive_request (f, 3);
  g_assert_cmpuint (f->diagnostics->len, ==, 1);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_PARSE_QUEUE_FULL);
  /* A parsed message still counts while the main thread does not handle it. */
  wait_for_parsed ();
  g_assert_cmpuint (sb_core_get_backlog_bytes_for_tests (f->core), ==, 2 * size);
  receive_request (f, 4);
  g_assert_cmpuint (f->diagnostics->len, ==, 2);
  wait_for_sent (f, 3);
  assert_request_answered (f, 1, 1);
  assert_request_answered (f, 2, 2);
  g_assert_cmpuint (sb_core_get_backlog_bytes_for_tests (f->core), ==, 0);
  /* There is room again. */
  receive_request (f, 5);
  wait_for_sent (f, 4);
  assert_request_answered (f, 3, 5);
  g_assert_cmpuint (f->diagnostics->len, ==, 2);
}

static void
test_backlog_count_bound (Fixture      *f,
                          gconstpointer data)
{
  sb_core_set_backlog_limits_for_tests (f->core, G_MAXSIZE / 2, 2);
  /* An empty message has no size, but takes memory while it waits. */
  for (guint i = 0; i < 3; i++)
    receive (f, "");
  g_assert_cmpuint (f->diagnostics->len, ==, 1);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_PARSE_QUEUE_FULL);
  wait_for_diagnostics (f, 3);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_PARSE_ERROR);
}

static void
on_nested_diagnostic (SlimBridgeDiagnosticKind kind,
                      const char              *message,
                      gpointer                 user_data)
{
  Fixture *f = user_data;

  g_array_append_val (f->diagnostics, kind);
  /* The callback runs a nested loop, in which a message arrives. */
  if (f->diagnostics->len == 1)
    receive (f, "[]");
}

static void
test_backlog_counts_until_handled (Fixture      *f,
                                   gconstpointer data)
{
  sb_core_detach (f->core);
  sb_core_unref (f->core);
  f->core = sb_core_new (SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE, NULL, NULL, on_send, on_nested_diagnostic, f);
  sb_core_start_worker (f->core);
  sb_core_set_backlog_limits_for_tests (f->core, G_MAXSIZE / 2, 1);
  receive (f, "{");
  wait_for_diagnostics (f, 2);
  g_assert_cmpint (g_array_index (f->diagnostics, SlimBridgeDiagnosticKind, 0), ==, SLIM_BRIDGE_DIAGNOSTIC_PARSE_ERROR);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_PARSE_QUEUE_FULL);
  g_assert_cmpuint (sb_core_get_backlog_bytes_for_tests (f->core), ==, 0);
}

static void
test_backlog_order (Fixture      *f,
                    gconstpointer data)
{
  g_autofree char *open = g_strnfill (510, '[');
  g_autofree char *close = g_strnfill (510, ']');
  /* The message object is the first of the 512 levels. */
  g_autofree char *deep = g_strdup_printf ("{\"id\":\"deep\",\"method\":\"math.none\",\"params\":{\"a\":%s%s}}", open, close);

  connect_worker (f);
  for (guint i = 1; i <= 200; i++)
    receive_request (f, i);
  receive (f, deep);
  wait_for_sent (f, 202);
  for (guint i = 1; i <= 200; i++)
    assert_request_answered (f, i, i);
  assert_sent (f, "{\"id\":\"deep\",\"error\":{\"code\":-32601,\"message\":\"Method not found: math.none\"}}");
  g_assert_cmpuint (f->diagnostics->len, ==, 0);
}

static void
test_backlog_response (Fixture      *f,
                       gconstpointer data)
{
  CallOutcome outcome = { 0 };

  connect_worker (f);
  sb_core_call (f->core, "a.b", NULL, 0, NULL, on_call_done, &outcome);
  assert_sent (f, "{\"id\":\"native-1\",\"method\":\"a.b\"}");
  receive (f, "{\"id\":\"native-1\",\"error\":{\"code\":7,\"message\":\"no\",\"data\":[1]}}");
  wait_for (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, 7);
  g_assert_cmpstr (outcome.error_data, ==, "[1]");
  outcome_clear (&outcome);
}

static void
test_backlog_ready (Fixture      *f,
                    gconstpointer data)
{
  /* The signal waits for the messages received before it, also for one that
   * is dropped. */
  receive (f, "{\"id\":\"js-0\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
  receive (f, "{");
  sb_core_send_ready (f->core);
  sb_core_send_ready (f->core);
  assert_nothing_sent (f, 0);
  wait_for_sent (f, 2);
  g_assert_cmpstr (g_ptr_array_index (f->sent, 0), ==, "{\"id\":\"js-0\",\"result\":{\"version\":1}}");
  assert_sent (f, "{\"event\":\"slimbridge.ready\"}");
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_PARSE_ERROR);
  /* Nothing waits: it goes out at once. */
  sb_core_send_ready (f->core);
  assert_nothing_sent (f, 3);
}

static void
test_backlog_page_gone (Fixture      *f,
                        gconstpointer data)
{
  /* Discarded before or after the worker parsed them. */
  for (guint parsed = 0; parsed < 2; parsed++)
    {
      guint sent = f->sent->len;

      receive_request (f, 1);
      receive (f, "{");
      sb_core_send_ready (f->core);
      if (parsed)
        wait_for_parsed ();
      sb_core_page_started (f->core);
      g_assert_cmpuint (sb_core_get_backlog_bytes_for_tests (f->core), ==, 0);
      receive (f, "{\"id\":\"js-0\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
      wait_for_sent (f, sent + 1);
      assert_sent (f, "{\"id\":\"js-0\",\"result\":{\"version\":1}}");
      assert_nothing_sent (f, sent + 1);
      g_assert_cmpuint (sb_core_get_backlog_bytes_for_tests (f->core), ==, 0);
      g_assert_cmpuint (f->diagnostics->len, ==, 0);
    }
}

static void
test_backlog_detach (Fixture      *f,
                     gconstpointer data)
{
  connect_worker (f);
  receive_request (f, 1);
  wait_for_parsed ();
  receive (f, "{");
  sb_core_detach (f->core);
  while (g_main_context_iteration (NULL, FALSE))
    ;
  assert_nothing_sent (f, 1);
  g_assert_cmpuint (f->diagnostics->len, ==, 0);
}

static void
on_text_freed (gpointer data)
{
  g_atomic_int_set ((gint *) data, TRUE);
}

/* The waiting messages go with the bridge, also when nothing runs its main
 * context any more. */
static void
test_backlog_released_without_loop (void)
{
  static const char text[] = "{\"id\":\"js-1\",\"method\":\"math.none\"}";

  /* Detached before or after the worker parsed the message. */
  for (guint parsed = 0; parsed < 2; parsed++)
    {
      GMainContext *context = g_main_context_new ();
      SbCore       *core = sb_core_new (SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE, NULL, context, NULL, NULL, NULL);
      gint          freed = FALSE;
      GBytes       *bytes = g_bytes_new_with_free_func (text, sizeof text - 1, on_text_freed, &freed);
      gint64        end = g_get_monotonic_time () + 10 * G_TIME_SPAN_SECOND;

      sb_core_start_worker (core);
      sb_core_receive_bytes (core, bytes, ORIGIN);
      g_bytes_unref (bytes);
      if (parsed)
        {
          while (!g_main_context_pending (context))
            g_usleep (100);
        }
      sb_core_detach (core);
      sb_core_unref (core);
      g_main_context_unref (context);
      while (!g_atomic_int_get (&freed) && g_get_monotonic_time () < end)
        g_usleep (100);
      g_assert_true (g_atomic_int_get (&freed));
    }
}

static void
test_backlog_fits_a_message_at_the_size_limit (Fixture      *f,
                                               gconstpointer data)
{
  gsize            len = 17 * 1024 * 1024;
  g_autofree char *text = g_strnfill (len, 'a');
  SbCore          *big = sb_core_new (len, NULL, NULL, on_send, on_diagnostic, f);

  text[0] = text[len - 1] = '"';
  sb_core_receive (big, text, len, ORIGIN);
  g_assert_cmpuint (f->diagnostics->len, ==, 1);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_NOT_AN_OBJECT);
  sb_core_unref (big);
}

/* How long a flood of messages at the size limit keeps the main thread busy
 * (#330). Set SLIMBRIDGE_FLOOD_BENCH=1 to run it. It prints the numbers, and
 * asserts nothing about time. */

typedef enum
{
  FLOOD_LONG_STRING,
  FLOOD_OBJECT_LIST,
  FLOOD_MANY_MEMBERS,
  N_FLOOD_SHAPES,
} FloodShape;

#define FLOOD_COUNT 100

static GBytes *
flood_message (FloodShape shape,
               guint      index)
{
  const gsize limit = SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE;
  GString    *text = g_string_sized_new (limit);

  g_string_printf (text, "{\"id\":\"flood-%u\",\"method\":\"math.add\",\"params\":{", index);
  if (shape == FLOOD_LONG_STRING)
    {
      g_autofree char *fill = NULL;

      g_string_append (text, "\"s\":\"");
      fill = g_strnfill (limit - text->len - 3, 'a');
      g_string_append (text, fill);
      g_string_append (text, "\"}}");
    }
  else if (shape == FLOOD_OBJECT_LIST)
    {
      g_string_append (text, "\"items\":[");
      for (guint i = 0; text->len < limit - 100; i++)
        g_string_append_printf (text, "%s{\"name\":\"item-%05u\",\"value\":%u,\"active\":true}", i > 0 ? "," : "", i,
                                100000 + i);
      g_string_append (text, "]}}");
    }
  else
    {
      g_autofree char *value = g_strnfill (90, 'v');

      for (guint i = 0; text->len < limit - 200; i++)
        g_string_append_printf (text, "%s\"m%05u\":\"%s\"", i > 0 ? "," : "", i, value);
      g_string_append (text, "}}");
    }
  g_assert_cmpuint (text->len, <=, limit);
  return g_string_free_to_bytes (text);
}

static void
test_flood_bench (Fixture      *f,
                  gconstpointer data)
{
  const char *const shapes[] = { "one long string", "list of small objects", "one object with many members" };
  gboolean          on_worker = GPOINTER_TO_INT (data);

  if (g_strcmp0 (g_getenv ("SLIMBRIDGE_FLOOD_BENCH"), "1") != 0)
    {
      g_test_skip ("set SLIMBRIDGE_FLOOD_BENCH=1 to run it");
      return;
    }
  receive (f, "{\"id\":\"js-0\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
  wait_for_sent (f, 1);
  /* Nothing may be dropped: the numbers compare the same work. */
  sb_core_set_backlog_limits_for_tests (f->core, G_MAXSIZE / 2, G_MAXUINT);
  for (guint shape = 0; shape < N_FLOOD_SHAPES; shape++)
    {
      GBytes *messages[FLOOD_COUNT];
      guint   sent = f->sent->len;
      gint64  start, busy = 0, longest = 0;

      for (guint i = 0; i < FLOOD_COUNT; i++)
        messages[i] = flood_message (shape, i);
      start = g_get_monotonic_time ();
      for (guint i = 0; i < FLOOD_COUNT; i++)
        {
          gint64 begin = g_get_monotonic_time ();

          /* From an origin on no module's allowlist: answered with -32000. */
          sb_core_receive_bytes (f->core, messages[i], OTHER_ORIGIN);
          begin = g_get_monotonic_time () - begin;
          busy += begin;
          longest = MAX (longest, begin);
        }
      while (f->sent->len < sent + FLOOD_COUNT)
        {
          gint64 begin = g_get_monotonic_time ();

          if (!g_main_context_iteration (NULL, FALSE))
            {
              g_usleep (100);
              continue;
            }
          begin = g_get_monotonic_time () - begin;
          busy += begin;
          longest = MAX (longest, begin);
        }
      g_test_message ("[flood-bench] %s, %s: main thread busy %.1f ms in total, %.2f ms at most at a time; flood handled in %.1f ms",
                      shapes[shape], on_worker ? "parsed on the worker" : "parsed in place", busy / 1000.0,
                      longest / 1000.0, (g_get_monotonic_time () - start) / 1000.0);
      for (guint i = 0; i < FLOOD_COUNT; i++)
        g_bytes_unref (messages[i]);
    }
}

/* Tests: the connection check (spec section 13.4, #347). The app's calls and
 * events go out only to a page that showed it is connected. */

#define HELLO(id) "{\"id\":\"" id "\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}"
#define HELLO_RESULT(id) "{\"id\":\"" id "\",\"result\":{\"version\":1}}"
#define PING(n) "{\"id\":\"native-ping-" n "\",\"method\":\"slimbridge.ping\"}"
#define ANSWER(n, code) "{\"id\":\"native-ping-" n "\",\"error\":{\"code\":" code ",\"message\":\"m\"}}"
#define EVENT(name) "{\"event\":\"" name "\"}"
#define READY EVENT ("slimbridge.ready")

static void
setup_raw (Fixture      *f,
           gconstpointer data)
{
  setup_core (f, TRUE);
  f->raw_pings = TRUE;
}

static void
setup_raw_worker (Fixture      *f,
                  gconstpointer data)
{
  setup_raw (f, data);
  sb_core_start_worker (f->core);
}

/* Checks everything that was sent since the last check, in order. */
static void
assert_wire (Fixture *f,
             ...) G_GNUC_NULL_TERMINATED;

static void
assert_wire (Fixture *f,
             ...)
{
  va_list     args;
  const char *expected;
  guint       i = 0;

  va_start (args, f);
  while ((expected = va_arg (args, const char *)) != NULL)
    {
      g_assert_cmpuint (f->sent->len, >, i);
      g_assert_cmpstr (g_ptr_array_index (f->sent, i), ==, expected);
      i++;
    }
  va_end (args);
  g_assert_cmpuint (f->sent->len, ==, i);
  g_ptr_array_set_size (f->sent, 0);
}

static void
emit (Fixture    *f,
      const char *event)
{
  GError *error = NULL;

  g_assert_true (sb_core_emit (f->core, event, NULL, &error));
  g_assert_no_error (error);
}

static void
assert_call_failed (CallOutcome *outcome,
                    gint         code)
{
  wait_for (outcome);
  g_assert_error (outcome->error, SLIM_BRIDGE_PROTOCOL_ERROR, code);
  outcome_clear (outcome);
  memset (outcome, 0, sizeof *outcome);
}

static void
test_check_holds_messages (Fixture      *f,
                           gconstpointer data)
{
  CallOutcome outcome = { 0 };

  emit (f, "page.first");
  receive (f, HELLO ("js-1"));
  emit (f, "page.second");
  sb_core_call (f->core, "page.read", NULL, 0, NULL, on_call_done, &outcome);
  assert_wire (f, HELLO_RESULT ("js-1"), PING ("1"), NULL);
  g_assert_false (sb_core_is_page_confirmed (f->core));
  receive (f, ANSWER ("1", "-32601"));
  assert_wire (f, EVENT ("page.first"), EVENT ("page.second"), "{\"id\":\"native-1\",\"method\":\"page.read\"}", NULL);
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 0);
  receive (f, "{\"id\":\"native-1\",\"result\":7}");
  wait_for (&outcome);
  g_assert_cmpstr (outcome.result, ==, "7");
  outcome_clear (&outcome);
  /* From now on, messages go out at once. */
  emit (f, "page.third");
  assert_wire (f, EVENT ("page.third"), NULL);
  g_assert_cmpuint (f->diagnostics->len, ==, 0);
}

static void
test_check_what_confirms (Fixture      *f,
                          gconstpointer data)
{
  static const struct
  {
    /* The number of the page's ping goes between them. */
    const char *before;
    const char *after;
    gboolean    confirms;
  } texts[] = {
    { "{\"id\":\"native-ping-", "\",\"error\":{\"code\":-32601,\"message\":\"m\"}}", TRUE },
    { "{\"id\":\"native-ping-", "\",\"error\":{\"code\":-32603,\"message\":\"m\"}}", TRUE },
    { "{\"id\":\"native-ping-", "\",\"result\":null}", TRUE },
    /* No allowlist: refused with -32000. */
    { "{\"id\":\"js-", "\",\"method\":\"other.read\"}", TRUE },
    { "{\"event\":\"page.opened\",\"data\":", "}", TRUE },
    { "{\"id\":\"js-", "\",\"method\":\"slimbridge.other\"}", FALSE },
    { "{\"event\":\"slimbridge.other\",\"data\":", "}", FALSE },
    { "{\"id\":\"native-ping-", "0\",\"result\":null}", FALSE },
    { "{\"id\":\"native-ping-", "\"}", FALSE },
  };

  for (guint i = 0; i < G_N_ELEMENTS (texts); i++)
    {
      g_autofree char *text = g_strdup_printf ("%s%u%s", texts[i].before, i + 1, texts[i].after);

      /* The ping number is never reset: page i + 1 gets ping i + 1. */
      sb_core_page_started (f->core);
      emit (f, "page.changed");
      receive (f, HELLO ("js-1"));
      g_ptr_array_set_size (f->sent, 0);
      receive (f, text);
      g_assert_true (sb_core_is_page_confirmed (f->core) == texts[i].confirms);
      /* The queue goes out before the message is handled. */
      if (texts[i].confirms)
        g_assert_cmpstr (g_ptr_array_index (f->sent, 0), ==, EVENT ("page.changed"));
    }
}

static void
test_check_later_hello (Fixture      *f,
                        gconstpointer data)
{
  CallOutcome outcome = { 0 };

  receive (f, HELLO ("js-1"));
  receive (f, ANSWER ("1", "-32601"));
  sb_core_call (f->core, "page.read", NULL, 0, NULL, on_call_done, &outcome);
  g_ptr_array_set_size (f->sent, 0);
  /* The page has a new copy of the JS side. */
  receive (f, HELLO ("b-1"));
  emit (f, "page.changed");
  assert_wire (f, HELLO_RESULT ("b-1"), PING ("2"), NULL);
  /* A call that was sent before still settles. */
  receive (f, "{\"id\":\"native-1\",\"result\":7}");
  wait_for (&outcome);
  g_assert_cmpstr (outcome.result, ==, "7");
  outcome_clear (&outcome);
  receive (f, ANSWER ("2", "-32601"));
  assert_wire (f, EVENT ("page.changed"), NULL);
  /* A version mismatch changes nothing. */
  receive (f, "{\"id\":\"c-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[2]}}");
  g_assert_true (sb_core_is_page_confirmed (f->core));
}

static void
test_check_without_answer (Fixture      *f,
                           gconstpointer data)
{
  CallOutcome timed = { 0 };
  CallOutcome untimed = { 0 };

  receive (f, HELLO ("js-1"));
  emit (f, "page.changed");
  sb_core_call (f->core, "page.read", NULL, 20, NULL, on_call_done, &timed);
  sb_core_call (f->core, "page.read", NULL, 0, NULL, on_call_done, &untimed);
  assert_call_failed (&timed, SLIM_BRIDGE_PROTOCOL_ERROR_TIMEOUT);
  g_assert_false (untimed.done);
  g_assert_cmpuint (f->diagnostics->len, ==, 0);
  sb_core_page_started (f->core);
  assert_call_failed (&untimed, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  g_assert_cmpuint (f->diagnostics->len, ==, 1);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED);
  /* A late answer from the page that is gone confirms nothing. */
  receive (f, HELLO ("js-1"));
  receive (f, ANSWER ("1", "-32601"));
  g_assert_false (sb_core_is_page_confirmed (f->core));
}

static void
test_check_queue_bound (Fixture      *f,
                        gconstpointer data)
{
  receive (f, HELLO ("js-1"));
  sb_core_set_queue_size_limit_for_tests (f->core, strlen (EVENT ("page.changed")));
  emit (f, "page.changed");
  g_assert_cmpuint (f->diagnostics->len, ==, 0);
  emit (f, "page.changed");
  g_assert_cmpuint (f->diagnostics->len, ==, 1);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED);
}

/* The ping is not subject to the delivery allowlist. */
static void
test_check_delivery_closed (Fixture      *f,
                            gconstpointer data)
{
  sb_core_remove_delivery_allowed_origins (f->core);
  emit (f, "page.changed");
  receive (f, HELLO ("js-1"));
  assert_wire (f, HELLO_RESULT ("js-1"), PING ("1"), NULL);
  receive (f, ANSWER ("1", "-32601"));
  assert_wire (f, NULL);
  g_assert_cmpuint (f->diagnostics->len, ==, 1);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED);
}

static void
test_check_lost_hello_result (Fixture      *f,
                              gconstpointer data)
{
  emit (f, "page.changed");
  receive (f, HELLO ("js-1"));
  assert_wire (f, HELLO_RESULT ("js-1"), PING ("1"), NULL);
  receive (f, ANSWER ("1", "-32004"));
  assert_wire (f, READY, PING ("2"), NULL);
  /* The page sends a new hello, and then answers the second ping. */
  receive (f, HELLO ("js-2"));
  assert_wire (f, HELLO_RESULT ("js-2"), PING ("3"), NULL);
  receive (f, ANSWER ("2", "-32004"));
  assert_wire (f, NULL);
  receive (f, ANSWER ("3", "-32601"));
  assert_wire (f, EVENT ("page.changed"), NULL);
  g_assert_cmpuint (f->diagnostics->len, ==, 0);
}

static void
test_check_fails_after_retries (Fixture      *f,
                                gconstpointer data)
{
  CallOutcome   outcome = { 0 };
  GCancellable *cancellable = g_cancellable_new ();

  emit (f, "page.changed");
  sb_core_call (f->core, "page.read", NULL, 0, NULL, on_call_done, &outcome);
  receive (f, HELLO ("js-1"));
  receive (f, ANSWER ("1", "-32004"));
  receive (f, ANSWER ("2", "-32004"));
  receive (f, ANSWER ("3", "-32004"));
  g_assert_false (sb_core_has_check_failed_for_tests (f->core));
  g_ptr_array_set_size (f->sent, 0);
  receive (f, ANSWER ("4", "-32004"));
  g_assert_true (sb_core_has_check_failed_for_tests (f->core));
  assert_wire (f, NULL);
  g_assert_cmpuint (f->diagnostics->len, ==, 1);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED);
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 0);
  assert_call_failed (&outcome, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  /* Nothing waits for this page any more. */
  emit (f, "page.changed");
  g_assert_cmpuint (f->diagnostics->len, ==, 2);
  sb_core_call (f->core, "page.read", NULL, 1000, NULL, on_call_done, &outcome);
  assert_call_failed (&outcome, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  g_cancellable_cancel (cancellable);
  sb_core_call (f->core, "page.read", NULL, 1000, cancellable, on_call_done, &outcome);
  assert_call_failed (&outcome, SLIM_BRIDGE_PROTOCOL_ERROR_CANCELLED);
  g_object_unref (cancellable);
  /* A hello starts a new check, but does not give the retries back. */
  receive (f, HELLO ("js-2"));
  assert_wire (f, HELLO_RESULT ("js-2"), PING ("5"), NULL);
  receive (f, ANSWER ("5", "-32004"));
  g_assert_true (sb_core_has_check_failed_for_tests (f->core));
  /* A request from the page shows that it is connected after all. */
  receive (f, "{\"id\":\"js-3\",\"method\":\"other.read\"}");
  g_assert_true (sb_core_is_page_confirmed (f->core));
}

static void
test_check_ping_not_delivered (Fixture      *f,
                               gconstpointer data)
{
  f->fails = "slimbridge.ping";
  emit (f, "page.changed");
  receive (f, HELLO ("js-1"));
  g_assert_true (sb_core_has_check_failed_for_tests (f->core));
  g_assert_cmpuint (f->diagnostics->len, ==, 2);
  g_assert_cmpint (g_array_index (f->diagnostics, SlimBridgeDiagnosticKind, 0), ==, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ERROR);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED);
  g_ptr_array_set_size (f->sent, 0);
  receive (f, EVENT ("page.opened"));
  emit (f, "page.changed");
  assert_wire (f, EVENT ("page.changed"), NULL);

  /* The failure of an older ping, reported late, changes nothing. */
  f->fails = NULL;
  receive (f, HELLO ("js-2"));
  sb_core_delivery_failed (f->core, "native-ping-1", f->last_generation, "test");
  g_assert_false (sb_core_has_check_failed_for_tests (f->core));
}

static void
emit_again (Fixture *f)
{
  /* The bound makes a regression fail the test instead of the stack. */
  if (f->diagnostics->len < 10)
    f->on_report = emit_again;
  emit (f, "diagnostics.reported");
}

static void
test_check_failed_page_report_does_not_reenter (Fixture      *f,
                                                gconstpointer data)
{
  f->fails = "slimbridge.ping";
  receive (f, HELLO ("js-1"));
  g_assert_cmpuint (f->diagnostics->len, ==, 1);
  f->on_report = emit_again;
  emit (f, "page.changed");
  g_assert_cmpuint (f->diagnostics->len, ==, 2);
}

static void
hello_again (Fixture *f)
{
  receive (f, HELLO ("js-2"));
}

static void
test_check_hello_during_flush (Fixture      *f,
                               gconstpointer data)
{
  emit (f, "page.first");
  emit (f, "page.second");
  receive (f, HELLO ("js-1"));
  g_ptr_array_set_size (f->sent, 0);
  /* The delivery of the first event fails, and the callback runs a nested
   * loop, in which a hello arrives. */
  f->fails = "page.first";
  f->on_report = hello_again;
  receive (f, ANSWER ("1", "-32601"));
  assert_wire (f, EVENT ("page.first"), HELLO_RESULT ("js-2"), PING ("2"), NULL);
  receive (f, ANSWER ("2", "-32601"));
  assert_wire (f, EVENT ("page.second"), NULL);
  g_assert_true (sb_core_get_queued_bytes_for_tests (f->core) == 0);
}

static void
start_page (Fixture *f)
{
  sb_core_page_started (f->core);
}

static void
test_check_page_gone_during_flush (Fixture      *f,
                                   gconstpointer data)
{
  emit (f, "page.first");
  emit (f, "page.second");
  receive (f, HELLO ("js-1"));
  g_ptr_array_set_size (f->sent, 0);
  f->fails = "page.first";
  f->on_report = start_page;
  /* The request that confirms the page belongs to the page that is gone: it
   * is not answered. */
  receive (f, "{\"id\":\"js-2\",\"method\":\"other.read\"}");
  assert_wire (f, EVENT ("page.first"), NULL);
  g_assert_cmpuint (f->diagnostics->len, ==, 2);
  g_assert_cmpint (last_diagnostic (f), ==, SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED);
}

static void
test_check_restored_page (Fixture      *f,
                          gconstpointer data)
{
  receive (f, HELLO ("js-1"));
  receive (f, ANSWER ("1", "-32601"));
  sb_core_page_started (f->core);
  emit (f, "page.back");
  g_ptr_array_set_size (f->sent, 0);
  /* It was confirmed before it left, and it is the same document. */
  sb_core_restore_version (f->core, 1, TRUE);
  assert_wire (f, EVENT ("page.back"), NULL);

  /* It was not: its connection is checked again. */
  sb_core_page_started (f->core);
  emit (f, "page.back");
  sb_core_restore_version (f->core, 1, FALSE);
  assert_wire (f, PING ("2"), NULL);
  receive (f, ANSWER ("2", "-32601"));
  assert_wire (f, EVENT ("page.back"), NULL);
}

/* Handles what waits, the jobs that it adds included. */
static void
run_worker (Fixture *f,
            guint    count)
{
  gint64 end = g_get_monotonic_time () + 10 * G_TIME_SPAN_SECOND;

  while (f->sent->len < count && g_get_monotonic_time () < end)
    {
      if (!g_main_context_iteration (NULL, FALSE))
        g_usleep (100);
    }
  /* Nothing more may come. */
  g_usleep (20 * 1000);
  while (g_main_context_iteration (NULL, FALSE))
    ;
}

static void
check_nothing_sent (Fixture *f)
{
  /* The invalid event was handled before the retry step. */
  g_assert_cmpuint (f->sent->len, ==, 0);
}

static void
test_check_retry_waits (Fixture      *f,
                        gconstpointer data)
{
  receive (f, HELLO ("js-1"));
  run_worker (f, 2);
  assert_wire (f, HELLO_RESULT ("js-1"), PING ("1"), NULL);
  f->on_report = check_nothing_sent;
  receive (f, ANSWER ("1", "-32004"));
  receive (f, "{\"event\":\"bad\"}");
  /* Both wait before the first is handled. */
  wait_for_parsed ();
  run_worker (f, 2);
  g_assert_cmpuint (f->diagnostics->len, ==, 1);
  assert_wire (f, READY, PING ("2"), NULL);
}

static void
test_check_hello_cancels_retry (Fixture      *f,
                                gconstpointer data)
{
  gint64 end = g_get_monotonic_time () + 10 * G_TIME_SPAN_SECOND;

  receive (f, HELLO ("js-1"));
  run_worker (f, 2);
  assert_wire (f, HELLO_RESULT ("js-1"), PING ("1"), NULL);
  receive (f, ANSWER ("1", "-32004"));
  receive (f, HELLO ("js-2"));
  run_worker (f, 2);
  assert_wire (f, HELLO_RESULT ("js-2"), PING ("2"), NULL);
  /* The retry that was off does not count: the new check has all three. */
  receive (f, ANSWER ("2", "-32004"));
  run_worker (f, 2);
  assert_wire (f, READY, PING ("3"), NULL);
  receive (f, ANSWER ("3", "-32004"));
  run_worker (f, 2);
  assert_wire (f, READY, PING ("4"), NULL);
  receive (f, ANSWER ("4", "-32004"));
  run_worker (f, 2);
  assert_wire (f, READY, PING ("5"), NULL);
  receive (f, ANSWER ("5", "-32004"));
  while (!sb_core_has_check_failed_for_tests (f->core) && g_get_monotonic_time () < end)
    g_main_context_iteration (NULL, FALSE);
  g_assert_true (sb_core_has_check_failed_for_tests (f->core));
  assert_wire (f, NULL);
}

static void
ask_for_ready (Fixture *f)
{
  sb_core_send_ready (f->core);
}

/* A ready signal that is asked for while the page is checked again. */
static void
test_check_ready_is_merged (Fixture      *f,
                            gconstpointer data)
{
  receive (f, HELLO ("js-1"));
  run_worker (f, 2);
  assert_wire (f, HELLO_RESULT ("js-1"), PING ("1"), NULL);
  /* It waits before the retry does. */
  receive (f, ANSWER ("1", "-32004"));
  sb_core_send_ready (f->core);
  run_worker (f, 2);
  assert_wire (f, READY, PING ("2"), NULL);
  /* The retry waits first. */
  f->on_report = ask_for_ready;
  receive (f, ANSWER ("2", "-32004"));
  receive (f, "{\"event\":\"bad\"}");
  run_worker (f, 2);
  assert_wire (f, READY, PING ("3"), NULL);
}

static void
test_check_dropped_message (Fixture      *f,
                            gconstpointer data)
{
  receive (f, HELLO ("js-1"));
  run_worker (f, 2);
  assert_wire (f, HELLO_RESULT ("js-1"), PING ("1"), NULL);
  sb_core_set_backlog_limits_for_tests (f->core, G_MAXSIZE / 2, 1);
  receive (f, "{");
  receive (f, ANSWER ("1", "-32601"));
  receive (f, ANSWER ("1", "-32601"));
  assert_wire (f, NULL);
  run_worker (f, 1);
  /* Two drops, and the invalid message. */
  g_assert_cmpuint (f->diagnostics->len, ==, 3);
  assert_wire (f, PING ("2"), NULL);
}

static void
test_check_dropped_message_before_retry (Fixture      *f,
                                         gconstpointer data)
{
  receive (f, HELLO ("js-1"));
  run_worker (f, 2);
  assert_wire (f, HELLO_RESULT ("js-1"), PING ("1"), NULL);
  sb_core_set_backlog_limits_for_tests (f->core, G_MAXSIZE / 2, 1);
  receive (f, ANSWER ("1", "-32004"));
  receive (f, "{");
  run_worker (f, 2);
  assert_wire (f, READY, PING ("2"), NULL);
}

#define ADD(path, func) g_test_add (path, Fixture, NULL, setup, func, teardown)
#define ADD_DEFAULT_DELIVERY(path, func) \
  g_test_add (path, Fixture, NULL, setup_default_delivery, func, teardown)
#define ADD_WORKER(path, func) g_test_add (path, Fixture, NULL, setup_worker, func, teardown_worker)
#define ADD_RAW(path, func) g_test_add (path, Fixture, NULL, setup_raw, func, teardown)
#define ADD_RAW_WORKER(path, func) g_test_add (path, Fixture, NULL, setup_raw_worker, func, teardown_worker)

int
main (int    argc,
      char **argv)
{
  g_test_init (&argc, &argv, NULL);
  ADD ("/core/handshake", test_handshake);
  ADD ("/core/version-mismatch", test_version_mismatch);
  ADD ("/core/hello-invalid", test_hello_invalid);
  ADD ("/core/request", test_request);
  ADD ("/core/request-errors", test_request_errors);
  ADD ("/core/handler-answers", test_handler_answers);
  ADD ("/core/response-limits", test_response_limits);
  ADD ("/core/malformed", test_malformed);
  ADD ("/core/emit", test_emit);
  ADD ("/core/events-dropped-with-page", test_events_dropped_with_page);
  ADD ("/core/call", test_call);
  ADD ("/core/call-queued", test_call_queued);
  ADD ("/core/call-timeout", test_call_timeout);
  ADD ("/core/call-cancel", test_call_cancel);
  ADD ("/core/call-page-gone", test_call_page_gone);
  ADD ("/core/queue-bound-drops-event", test_queue_bound_drops_event);
  ADD ("/core/queue-bound-rejects-call", test_queue_bound_rejects_call);
  ADD ("/core/queue-bound-already-cancelled-call", test_queue_bound_already_cancelled_call);
  ADD ("/core/queue-bound-goes-down-on-flush", test_queue_bound_total_goes_down_on_flush);
  ADD ("/core/queue-bound-goes-down-on-timeout", test_queue_bound_total_goes_down_on_timeout);
  ADD ("/core/queue-bound-goes-down-on-cancel", test_queue_bound_total_goes_down_on_cancel);
  ADD ("/core/queue-bound-goes-down-when-page-gone", test_queue_bound_total_goes_down_when_page_gone);
  ADD ("/core/queue-bound-is-larger-of-16mib-and-max-message-size", test_queue_bound_is_the_larger_of_16mib_and_max_message_size);
  ADD ("/core/queue-bound-overflow-report-does-not-reenter", test_queue_bound_overflow_report_does_not_reenter);
  ADD ("/core/call-not-delivered", test_call_not_delivered);
  ADD ("/core/call-invalid", test_call_invalid);
  ADD ("/core/answer-after-page-gone", test_answer_after_page_gone);
  ADD ("/core/restore-version", test_restore_version);
  ADD ("/core/ids-across-restore", test_ids_across_restore);
  ADD ("/core/answer-from-thread", test_answer_from_thread);
  ADD ("/core/registration", test_registration);
  ADD ("/core/detach", test_detach);
  ADD ("/core/unregister-during-dispatch", test_unregister_during_dispatch);
  ADD ("/core/detach-during-dispatch", test_detach_during_dispatch);
  ADD ("/core/spec-examples", test_spec_examples);
  ADD ("/core/origin-allowlist", test_origin_allowlist);
  ADD ("/core/origin-before-handshake", test_origin_before_handshake);
  ADD ("/core/origin-registration", test_origin_registration);
  ADD_DEFAULT_DELIVERY ("/core/delivery-closed-by-default", test_delivery_closed_by_default);
  ADD ("/core/delivery-allowlist", test_delivery_allowlist);
  ADD ("/core/delivery-queued", test_delivery_queued);
  ADD_WORKER ("/core/backlog-bound", test_backlog_bound);
  ADD_WORKER ("/core/backlog-count-bound", test_backlog_count_bound);
  ADD_WORKER ("/core/backlog-counts-until-handled", test_backlog_counts_until_handled);
  ADD_WORKER ("/core/backlog-order", test_backlog_order);
  ADD_WORKER ("/core/backlog-response", test_backlog_response);
  ADD_WORKER ("/core/backlog-ready", test_backlog_ready);
  ADD_WORKER ("/core/backlog-page-gone", test_backlog_page_gone);
  ADD_WORKER ("/core/backlog-detach", test_backlog_detach);
  ADD_RAW ("/core/check/holds-messages", test_check_holds_messages);
  ADD_RAW ("/core/check/what-confirms", test_check_what_confirms);
  ADD_RAW ("/core/check/later-hello", test_check_later_hello);
  ADD_RAW ("/core/check/without-answer", test_check_without_answer);
  ADD_RAW ("/core/check/queue-bound", test_check_queue_bound);
  ADD_RAW ("/core/check/delivery-closed", test_check_delivery_closed);
  ADD_RAW ("/core/check/lost-hello-result", test_check_lost_hello_result);
  ADD_RAW ("/core/check/fails-after-retries", test_check_fails_after_retries);
  ADD_RAW ("/core/check/ping-not-delivered", test_check_ping_not_delivered);
  ADD_RAW ("/core/check/failed-page-report-does-not-reenter", test_check_failed_page_report_does_not_reenter);
  ADD_RAW ("/core/check/hello-during-flush", test_check_hello_during_flush);
  ADD_RAW ("/core/check/page-gone-during-flush", test_check_page_gone_during_flush);
  ADD_RAW ("/core/check/restored-page", test_check_restored_page);
  ADD_RAW_WORKER ("/core/check/retry-waits", test_check_retry_waits);
  ADD_RAW_WORKER ("/core/check/hello-cancels-retry", test_check_hello_cancels_retry);
  ADD_RAW_WORKER ("/core/check/ready-is-merged", test_check_ready_is_merged);
  ADD_RAW_WORKER ("/core/check/dropped-message", test_check_dropped_message);
  ADD_RAW_WORKER ("/core/check/dropped-message-before-retry", test_check_dropped_message_before_retry);
  g_test_add_func ("/core/backlog-released-without-loop", test_backlog_released_without_loop);
  ADD ("/core/backlog-fits-a-message-at-the-size-limit", test_backlog_fits_a_message_at_the_size_limit);
  g_test_add ("/core/flood-bench/in-place", Fixture, GINT_TO_POINTER (FALSE), setup, test_flood_bench, teardown);
  g_test_add ("/core/flood-bench/worker", Fixture, GINT_TO_POINTER (TRUE), setup_worker, test_flood_bench,
              teardown_worker);
  return g_test_run ();
}
