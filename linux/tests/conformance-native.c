/*
 * The native test API of the conformance suite (conformance/README.md,
 * "Native test API"), registered on the Linux adapter under test. It is the
 * port of the Windows ConformanceNative: every method checks its params as
 * the table says, and params that do not follow it are answered with -32602
 * (Invalid params).
 *
 * The handlers run on the bridge's main context. conformance.callJs and
 * conformance.slowReply answer their invocation later, from the call's
 * callback or from a timer; the invocation is kept until then.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "conformance-native.h"

#include "sb-json.h"
#include "sb-protocol.h"

#include <string.h>

/* The default timeout of conformance.callJs, in milliseconds. */
#define CONFORMANCE_DEFAULT_CALL_TIMEOUT_MS 5000

/* Answers the invocation with an invalid-params error (-32602), as the
 * conformance README's table says for params that do not follow it. */
static void
answer_invalid_params (SlimBridgeInvocation *invocation,
                       const char           *detail)
{
  char *message = g_strdup_printf ("Invalid params: %s", detail);

  slim_bridge_invocation_return_error (invocation, SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_PARAMS, message, NULL);
  g_free (message);
}

/*
 * The params of one request as a parsed object, or NULL. The params text of
 * a request is valid JSON within the limits and has no duplicate members:
 * it came from a parsed message. Only the members are read as nodes
 * (materialize 2); a member's value is handed on as the text it was written
 * as, through its byte span. Free the result with sb_json_node_free().
 */
static SbJsonNode *
params_object (SlimBridgeInvocation *invocation)
{
  const char *text = slim_bridge_invocation_get_params (invocation);
  SbJsonError error = SB_JSON_ERROR_NONE;
  char       *message = NULL;
  SbJsonNode *root = sb_json_parse (text, strlen (text), SB_JSON_MAX_DEPTH, 2, &error, &message);

  g_free (message);
  return root;
}

/* Whether the object has a member that @allowed (NULL-terminated) does not
 * list. A name with an embedded NUL never matches, so it counts as unknown. */
static gboolean
has_unknown_member (const SbJsonNode  *object,
                    const char *const *allowed)
{
  for (guint i = 0; i < object->children->len; i++)
    {
      SbJsonMember *member = g_ptr_array_index (object->children, i);
      gboolean      known = FALSE;

      for (gsize j = 0; allowed[j] != NULL; j++)
        known = known || strcmp (member->name, allowed[j]) == 0;
      if (!known)
        return TRUE;
    }
  return FALSE;
}

/* The byte span of @node in @text, duplicated. */
static char *
raw_text (const char       *text,
          const SbJsonNode *node)
{
  return g_strndup (text + node->start, node->end - node->start);
}

/* conformance.echo: the params object as received; the request without
 * params already arrives as {} (spec section 4), and the text is the params
 * text itself, so every value comes back as the same JSON value. */
static void
on_echo (SlimBridgeBridge     *bridge,
         SlimBridgeInvocation *invocation,
         gpointer              user_data)
{
  slim_bridge_invocation_return_result (invocation, slim_bridge_invocation_get_params (invocation));
}

/* conformance.fail: answers with the error the params give, exactly: an
 * absent data member sends no data, an explicit null sends it (spec
 * section 9.1). */
static void
on_fail (SlimBridgeBridge     *bridge,
         SlimBridgeInvocation *invocation,
         gpointer              user_data)
{
  static const char *const allowed[] = { "code", "message", "data", NULL };
  const char              *text = slim_bridge_invocation_get_params (invocation);
  SbJsonNode              *params = params_object (invocation);
  const SbJsonNode        *code;
  const SbJsonNode        *message;
  const SbJsonNode        *data;
  gint32                   code_value = 0;

  if (params == NULL || params->type != SB_JSON_OBJECT || has_unknown_member (params, allowed))
    {
      /* The params of a request are valid JSON; the parse cannot fail. */
      answer_invalid_params (invocation, "code must be a 32-bit integer, message must be a string, "
                                         "and data may be any value; no other members are allowed");
      sb_json_node_free (params);
      return;
    }
  code = sb_json_object_get (params, "code");
  message = sb_json_object_get (params, "message");
  if (code == NULL || code->type != SB_JSON_NUMBER || !sb_json_number_to_int32 (text + code->start, code->end - code->start, &code_value))
    {
      answer_invalid_params (invocation, "code must be a 32-bit integer");
      sb_json_node_free (params);
      return;
    }
  if (message == NULL || message->type != SB_JSON_STRING)
    {
      answer_invalid_params (invocation, "message must be a string");
      sb_json_node_free (params);
      return;
    }
  data = sb_json_object_get (params, "data");
  if (data != NULL)
    {
      char *data_text = raw_text (text, data);

      slim_bridge_invocation_return_error (invocation, code_value, message->string, data_text);
      g_free (data_text);
    }
  else
    {
      slim_bridge_invocation_return_error (invocation, code_value, message->string, NULL);
    }
  sb_json_node_free (params);
}

/* conformance.emit: sends the event to the page, with the data as its
 * payload or with none when data was absent, then answers with null. The
 * event is sent before the answer, so it reaches the page first (spec
 * section 6). */
static void
on_emit (SlimBridgeBridge     *bridge,
         SlimBridgeInvocation *invocation,
         gpointer              user_data)
{
  static const char *const allowed[] = { "event", "data", NULL };
  const char              *text = slim_bridge_invocation_get_params (invocation);
  SbJsonNode              *params = params_object (invocation);
  const SbJsonNode        *event;
  const SbJsonNode        *data;
  GError                  *error = NULL;
  char                    *data_text = NULL;

  if (params == NULL || params->type != SB_JSON_OBJECT || has_unknown_member (params, allowed))
    {
      answer_invalid_params (invocation, "event must be a valid name, data may be any value, "
                                         "and no other members are allowed");
      sb_json_node_free (params);
      return;
    }
  event = sb_json_object_get (params, "event");
  if (event == NULL || event->type != SB_JSON_STRING)
    {
      answer_invalid_params (invocation, "event must be a valid name");
      sb_json_node_free (params);
      return;
    }
  data = sb_json_object_get (params, "data");
  if (data != NULL)
    data_text = raw_text (text, data);
  /* An invalid or reserved event name, or data over the limits, is refused
   * by the adapter: -32602, as on the other platforms. NULL data sends the
   * event without data; the raw text carries an explicit null as it is. */
  if (!slim_bridge_bridge_emit (bridge, event->string, data_text, &error))
    {
      answer_invalid_params (invocation, error != NULL ? error->message : "the event was refused");
      g_clear_error (&error);
      g_free (data_text);
      sb_json_node_free (params);
      return;
    }
  g_free (data_text);
  sb_json_node_free (params);
  slim_bridge_invocation_return_result (invocation, NULL);
}

/* The invocation of one conformance.callJs request, answered from the call's
 * callback. */
typedef struct
{
  SlimBridgeInvocation *invocation;
} CallJsAnswer;

/* The result of conformance.callJs: the call's value, or its failure. The
 * call's failure is the result, so that the case sees what the native side
 * received (including a locally produced -32001). */
static void
on_call_js_done (GObject      *source,
                 GAsyncResult *result,
                 gpointer      user_data)
{
  CallJsAnswer *answer = user_data;
  char         *error_data = NULL;
  GError       *error = NULL;
  char         *result_text = slim_bridge_bridge_call_finish (SLIM_BRIDGE_BRIDGE (source), result, &error_data, &error);
  GString      *out = g_string_new (NULL);

  if (error == NULL)
    {
      /* The wrapper is what the core would send as the result member of the
       * callJs response: a result over the depth limit nests deeper than the
       * limit with this object around it, and return_result then answers
       * -32003 instead of sending it (spec section 10.1). NULL is the JSON
       * null of a method that returned nothing. */
      g_string_append (out, "{\"result\":");
      g_string_append (out, result_text != NULL ? result_text : "null");
      g_string_append_c (out, '}');
      slim_bridge_invocation_return_result (answer->invocation, out->str);
    }
  else
    {
      gint32 code;

      if (error->domain == SLIM_BRIDGE_PROTOCOL_ERROR)
        {
          /* The page's error code, or the spec's (-32001, -32002, -32003,
           * -32004). */
          code = error->code;
        }
      else
        {
          /* A call that could not start: a name the adapter cannot call, or
           * params it refuses. The case sees it as the call's failure, like on
           * the other platforms. */
          code = SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_PARAMS;
        }
      g_string_append (out, "{\"error\":{\"code\":");
      g_string_append_printf (out, "%d", code);
      g_string_append (out, ",\"message\":");
      sb_json_append_quoted (out, error->message, strlen (error->message));
      if (error_data != NULL)
        {
          g_string_append (out, ",\"data\":");
          g_string_append (out, error_data);
        }
      g_string_append (out, "}}");
      slim_bridge_invocation_return_result (answer->invocation, out->str);
    }
  g_free (result_text);
  g_free (error_data);
  g_clear_error (&error);
  g_string_free (out, TRUE);
  g_free (answer);
}

/* conformance.callJs: calls the JS method with the adapter's own call API
 * and waits for it to settle, then answers with the outcome as the result.
 * A method name the adapter could not call either is answered with -32602,
 * before the call starts. */
static void
on_call_js (SlimBridgeBridge     *bridge,
            SlimBridgeInvocation *invocation,
            gpointer              user_data)
{
  static const char *const allowed[] = { "method", "params", "timeoutMs", NULL };
  const char              *text = slim_bridge_invocation_get_params (invocation);
  SbJsonNode              *params = params_object (invocation);
  const SbJsonNode        *method;
  const SbJsonNode        *call_params;
  const SbJsonNode        *timeout;
  gint                     timeout_ms = CONFORMANCE_DEFAULT_CALL_TIMEOUT_MS;
  char                    *params_text = NULL;
  CallJsAnswer            *answer;

  if (params == NULL || params->type != SB_JSON_OBJECT || has_unknown_member (params, allowed))
    {
      answer_invalid_params (invocation, "method must be a valid name, params must be an object, "
                                         "timeoutMs must be a positive integer, and no other members "
                                         "are allowed");
      sb_json_node_free (params);
      return;
    }
  method = sb_json_object_get (params, "method");
  if (method == NULL || method->type != SB_JSON_STRING)
    {
      answer_invalid_params (invocation, "method must be a valid name");
      sb_json_node_free (params);
      return;
    }
  if (!sb_is_valid_name (method->string, strlen (method->string)) || sb_is_reserved_name (method->string))
    {
      answer_invalid_params (invocation, "method must be a name the adapter can call");
      sb_json_node_free (params);
      return;
    }
  call_params = sb_json_object_get (params, "params");
  if (call_params != NULL)
    {
      if (call_params->type != SB_JSON_OBJECT)
        {
          answer_invalid_params (invocation, "params must be an object");
          sb_json_node_free (params);
          return;
        }
      params_text = raw_text (text, call_params);
    }
  timeout = sb_json_object_get (params, "timeoutMs");
  if (timeout != NULL)
    {
      gint32 timeout_value = 0;

      if (timeout->type != SB_JSON_NUMBER || !sb_json_number_to_int32 (text + timeout->start, timeout->end - timeout->start, &timeout_value) || timeout_value <= 0)
        {
          answer_invalid_params (invocation, "timeoutMs must be a positive integer");
          g_free (params_text);
          sb_json_node_free (params);
          return;
        }
      timeout_ms = timeout_value;
    }
  /* The invocation answers from the callback: it is kept until then. The
   * params are freed only after the call started: sb_core_call reads the
   * method name and the params text while it starts the call. */
  answer = g_new0 (CallJsAnswer, 1);
  answer->invocation = invocation;
  slim_bridge_bridge_call (bridge, method->string, params_text, timeout_ms, NULL, on_call_js_done, answer);
  sb_json_node_free (params);
  g_free (params_text);
}

/* The answer of one conformance.slowReply request, sent from its timer. */
typedef struct
{
  SlimBridgeInvocation *invocation;
  char                 *result_text; /* NULL: answer with null */
} SlowReply;

static gboolean
on_slow_reply_fire (gpointer data)
{
  SlowReply *slow = data;

  slim_bridge_invocation_return_result (slow->invocation, slow->result_text);
  g_free (slow->result_text);
  g_free (slow);
  return G_SOURCE_REMOVE;
}

/* conformance.slowReply: waits delayMs milliseconds without blocking other
 * messages, then answers with the params' result, or with null when it is
 * absent. The answer comes from a timer: the main context stays free for
 * the rest of the suite while the wait runs. */
static void
on_slow_reply_request (SlimBridgeBridge     *bridge,
                       SlimBridgeInvocation *invocation,
                       gpointer              user_data)
{
  static const char *const allowed[] = { "delayMs", "result", NULL };
  const char              *text = slim_bridge_invocation_get_params (invocation);
  SbJsonNode              *params = params_object (invocation);
  const SbJsonNode        *delay;
  const SbJsonNode        *result;
  gint32                   delay_ms = 0;
  SlowReply               *slow;

  if (params == NULL || params->type != SB_JSON_OBJECT || has_unknown_member (params, allowed))
    {
      answer_invalid_params (invocation, "delayMs must be a non-negative integer, result may be any "
                                         "value, and no other members are allowed");
      sb_json_node_free (params);
      return;
    }
  delay = sb_json_object_get (params, "delayMs");
  if (delay == NULL || delay->type != SB_JSON_NUMBER || !sb_json_number_to_int32 (text + delay->start, delay->end - delay->start, &delay_ms) || delay_ms < 0)
    {
      answer_invalid_params (invocation, "delayMs must be a non-negative integer");
      sb_json_node_free (params);
      return;
    }
  result = sb_json_object_get (params, "result");
  slow = g_new0 (SlowReply, 1);
  slow->invocation = invocation;
  if (result != NULL)
    slow->result_text = raw_text (text, result);
  sb_json_node_free (params);
  g_timeout_add ((guint) delay_ms, on_slow_reply_fire, slow);
}

/* The module every method of the native test API belongs to. */
#define CONFORMANCE_MODULE "conformance"

/* #50 gates each module and delivery by the page's origin: @origin (the
 * runner page's origin) goes on both lists, so the page may call the
 * conformance module and receive the app's events and calls, as Windows's
 * ConformanceNative.Register allows it. */
gboolean
conformance_native_register (SlimBridgeBridge *bridge,
                             const char       *origin,
                             GError          **error)
{
  struct
  {
    const char             *method;
    SlimBridgeMethodHandler handler;
  } methods[] = {
    { CONFORMANCE_MODULE ".echo", on_echo },
    { CONFORMANCE_MODULE ".fail", on_fail },
    { CONFORMANCE_MODULE ".emit", on_emit },
    { CONFORMANCE_MODULE ".callJs", on_call_js },
    { CONFORMANCE_MODULE ".slowReply", on_slow_reply_request },
  };

  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), FALSE);
  g_return_val_if_fail (error == NULL || *error == NULL, FALSE);
  g_return_val_if_fail (origin != NULL, FALSE);

  {
    const char *const origins[] = { origin, NULL };

    if (!slim_bridge_bridge_set_allowed_origins (bridge, CONFORMANCE_MODULE, origins, error))
      return FALSE;
    if (!slim_bridge_bridge_set_delivery_allowed_origins (bridge, origins, error))
      return FALSE;
  }
  for (gsize i = 0; i < G_N_ELEMENTS (methods); i++)
    {
      if (!slim_bridge_bridge_register_method (bridge, methods[i].method, methods[i].handler,
                                               NULL, NULL, error))
        return FALSE;
    }
  return TRUE;
}
