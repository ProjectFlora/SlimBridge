/*
 * SlimBridgeInvocation: one request from the page, answered once by the
 * handler, from any thread.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-core.h"

struct _SlimBridgeInvocation
{
  GObject parent_instance;
  SbCore *core;
  guint   generation;
  char   *id;
  char   *method;
  char   *params;
  char   *origin;
  gint    answered; /* atomic */
};

G_DEFINE_TYPE (SlimBridgeInvocation, slim_bridge_invocation, G_TYPE_OBJECT)

typedef struct
{
  SbCore  *core;
  guint    generation;
  char    *id;
  gboolean is_error;
  char    *result_json;
  gint     code;
  char    *message;
  char    *data_json;
  gboolean unanswered;
} Answer;

static void
answer_free (gpointer data)
{
  Answer *answer = data;

  sb_core_unref (answer->core);
  g_free (answer->id);
  g_free (answer->result_json);
  g_free (answer->message);
  g_free (answer->data_json);
  g_free (answer);
}

static gboolean
answer_dispatch (gpointer data)
{
  Answer *answer = data;

  sb_core_answer (answer->core, answer->generation, answer->id, answer->is_error, answer->result_json,
                  answer->code, answer->message, answer->data_json, answer->unanswered);
  return G_SOURCE_REMOVE;
}

/* Sends the answer on the core's context: at once when the calling thread
 * owns it (a handler answering while it runs), and through an idle source
 * otherwise. Not g_main_context_invoke(): it would run the answer on the
 * calling thread whenever that thread can acquire the context, concurrently
 * with the thread the bridge belongs to. */
static void
send_answer (SlimBridgeInvocation *self,
             Answer               *answer)
{
  GMainContext *context = sb_core_get_context (self->core);

  answer->core = sb_core_ref (self->core);
  answer->generation = self->generation;
  answer->id = g_strdup (self->id);
  if (g_main_context_is_owner (context))
    {
      answer_dispatch (answer);
      answer_free (answer);
    }
  else
    {
      GSource *source = g_idle_source_new ();

      g_source_set_priority (source, G_PRIORITY_DEFAULT);
      g_source_set_callback (source, answer_dispatch, answer, answer_free);
      g_source_attach (source, context);
      g_source_unref (source);
    }
}

static gboolean
claim (SlimBridgeInvocation *self)
{
  if (!g_atomic_int_compare_and_exchange (&self->answered, 0, 1))
    {
      g_critical ("The invocation of %s (%s) was answered already", self->method, self->id);
      return FALSE;
    }
  return TRUE;
}

static void
slim_bridge_invocation_finalize (GObject *object)
{
  SlimBridgeInvocation *self = SLIM_BRIDGE_INVOCATION (object);

  if (!g_atomic_int_get (&self->answered))
    {
      Answer *answer = g_new0 (Answer, 1);

      answer->unanswered = TRUE;
      send_answer (self, answer);
    }
  sb_core_unref (self->core);
  g_free (self->id);
  g_free (self->method);
  g_free (self->params);
  g_free (self->origin);
  G_OBJECT_CLASS (slim_bridge_invocation_parent_class)->finalize (object);
}

static void
slim_bridge_invocation_class_init (SlimBridgeInvocationClass *klass)
{
  G_OBJECT_CLASS (klass)->finalize = slim_bridge_invocation_finalize;
}

static void
slim_bridge_invocation_init (SlimBridgeInvocation *self)
{
}

SlimBridgeInvocation *
sb_invocation_new (SbCore     *core,
                   guint       generation,
                   const char *id,
                   const char *method,
                   const char *params,
                   gsize       params_len,
                   const char *origin)
{
  SlimBridgeInvocation *self = g_object_new (SLIM_BRIDGE_TYPE_INVOCATION, NULL);

  self->core = sb_core_ref (core);
  self->generation = generation;
  self->id = g_strdup (id);
  self->method = g_strdup (method);
  self->params = g_strndup (params, params_len);
  self->origin = g_strdup (origin);
  return self;
}

/**
 * slim_bridge_invocation_get_method:
 * @invocation: a #SlimBridgeInvocation
 *
 * The method the page called, written `module.member` (spec section 8).
 *
 * Returns: the name of the method the page called.
 */
const char *
slim_bridge_invocation_get_method (SlimBridgeInvocation *invocation)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_INVOCATION (invocation), NULL);
  return invocation->method;
}

/**
 * slim_bridge_invocation_get_params:
 * @invocation: a #SlimBridgeInvocation
 *
 * The parameters the page sent, as JSON text.
 *
 * Returns: the JSON text of the request's `params` object, as the page sent
 *   it, or `{}` when the request has none (spec section 4).
 */
const char *
slim_bridge_invocation_get_params (SlimBridgeInvocation *invocation)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_INVOCATION (invocation), NULL);
  return invocation->params;
}

/**
 * slim_bridge_invocation_get_origin:
 * @invocation: a #SlimBridgeInvocation
 *
 * The origin of the page's document that sent the request.
 *
 * Returns: the origin of the document that sent the request, serialized as
 *   the web platform does (`https://app.example`), or `null` for an opaque
 *   origin. The relay reads it in its own script world, so the page cannot
 *   change it.
 */
const char *
slim_bridge_invocation_get_origin (SlimBridgeInvocation *invocation)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_INVOCATION (invocation), NULL);
  return invocation->origin;
}

/**
 * slim_bridge_invocation_return_result:
 * @invocation: (transfer full): a #SlimBridgeInvocation
 * @result_json: (nullable): the JSON text of the result, or %NULL for `null`
 *
 * Answers the request with a result. The text must be valid JSON; a text
 * that is not is answered with -32603 (Internal error) and reported, and one
 * over the size or depth limit with -32003. May be called from any thread;
 * the answer is sent on the bridge's main context. The answer of a request
 * whose page has gone away is dropped. Consumes @invocation.
 */
void
slim_bridge_invocation_return_result (SlimBridgeInvocation *invocation,
                                      const char           *result_json)
{
  g_return_if_fail (SLIM_BRIDGE_IS_INVOCATION (invocation));

  if (claim (invocation))
    {
      Answer *answer = g_new0 (Answer, 1);

      answer->result_json = g_strdup (result_json);
      send_answer (invocation, answer);
    }
  g_object_unref (invocation);
}

/**
 * slim_bridge_invocation_return_error:
 * @invocation: (transfer full): a #SlimBridgeInvocation
 * @code: the error code. Positive codes are recommended for application
 *   errors (spec section 9.2)
 * @message: a short description; the page receives it, so it must not
 *   contain secrets
 * @data_json: (nullable): the JSON text of the error's `data`, or %NULL for
 *   none
 *
 * Answers the request with an error. Data that is not valid JSON is left
 * out and reported. May be called from any thread. Consumes @invocation.
 */
void
slim_bridge_invocation_return_error (SlimBridgeInvocation *invocation,
                                     gint                  code,
                                     const char           *message,
                                     const char           *data_json)
{
  g_return_if_fail (SLIM_BRIDGE_IS_INVOCATION (invocation));

  if (claim (invocation))
    {
      Answer *answer = g_new0 (Answer, 1);

      answer->is_error = TRUE;
      answer->code = code;
      answer->message = g_strdup (message != NULL ? message : "");
      answer->data_json = g_strdup (data_json);
      send_answer (invocation, answer);
    }
  g_object_unref (invocation);
}
