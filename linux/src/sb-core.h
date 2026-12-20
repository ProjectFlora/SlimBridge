/*
 * The protocol core: everything the bridge does that does not depend on
 * WebKit. The transport hands it the text of each message and the origin of
 * the document that sent it, and sends what it produces.
 *
 * Every function runs on the thread that owns the core's main context.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#pragma once

#include <slimbridge/slimbridge.h>

G_BEGIN_DECLS

typedef struct _SbCore SbCore;

/*
 * Sends @len bytes of @text to the page. @call_id is the id of the request
 * when the message is one of this side's requests, and NULL otherwise; when
 * the delivery fails, the transport reports it with sb_core_delivery_failed()
 * and the same @call_id and @generation.
 */
typedef void (*SbCoreSendFunc) (const char *text,
                                gsize       len,
                                const char *call_id,
                                guint       generation,
                                gpointer    user_data);

typedef void (*SbCoreDiagnosticFunc) (SlimBridgeDiagnosticKind kind,
                                      const char              *message,
                                      gpointer                 user_data);

/*
 * A core with a size limit of @max_message_size bytes (at least 1 MiB).
 * @owner is passed to the method handlers and is the source object of the
 * call tasks (the bridge; NULL in tests). Timers, cancellations, and
 * answers from other threads run on @context.
 */
SbCore *sb_core_new (guint                max_message_size,
                     gpointer             owner,
                     GMainContext        *context,
                     SbCoreSendFunc       send,
                     SbCoreDiagnosticFunc diagnostic,
                     gpointer             user_data);

SbCore *sb_core_ref (SbCore *core);
void sb_core_unref (SbCore *core);

guint sb_core_get_max_message_size (SbCore *core);
GMainContext *sb_core_get_context (SbCore *core);

/* Stops for good: later messages are ignored, answers still pending are
 * dropped, and the page's calls are rejected with -32004. */
void sb_core_detach (SbCore *core);
gboolean sb_core_is_detached (SbCore *core);

/* A new page began: the previous one is gone, its calls are rejected with
 * -32004 and its queued events dropped, and the next page runs its own
 * handshake (spec sections 13.4, 13.6). */
void sb_core_page_started (SbCore *core);

/* The protocol version fixed for the current page, or 0 before its
 * handshake completed. */
gint sb_core_get_version (SbCore *core);

/* The current page turned out to be a page whose handshake completed with
 * @version before it was suspended (restored from the back/forward cache):
 * its handshake is complete again, and the queue is sent. */
void sb_core_restore_version (SbCore *core,
                              gint    version);

/* Sends slimbridge.ready to the current page (spec section 13.4). */
void sb_core_send_ready (SbCore *core);

/* Handles one message from the page: @text is NULL when the message was not
 * a string. @origin is the serialized origin of the sending document. */
void sb_core_receive (SbCore     *core,
                      const char *text,
                      gsize       len,
                      const char *origin);

/* A message sent with @call_id (or NULL) and @generation was not delivered. */
void sb_core_delivery_failed (SbCore     *core,
                              const char *call_id,
                              guint       generation,
                              const char *reason);

gboolean sb_core_register (SbCore                 *core,
                           const char             *method,
                           SlimBridgeMethodHandler handler,
                           gpointer                user_data,
                           GDestroyNotify          destroy,
                           GError                **error);

gboolean sb_core_unregister (SbCore     *core,
                             const char *method);

gboolean sb_core_emit (SbCore     *core,
                       const char *event,
                       const char *data_json,
                       GError    **error);

void sb_core_call (SbCore             *core,
                   const char         *method,
                   const char         *params_json,
                   gint                timeout_ms,
                   GCancellable       *cancellable,
                   GAsyncReadyCallback callback,
                   gpointer            user_data);

char *sb_core_call_finish (SbCore       *core,
                           GAsyncResult *result,
                           char        **error_data,
                           GError      **error);

/*
 * The answer of the invocation of request @id, received in @generation. A
 * result when @is_error is FALSE (@result_json, NULL for null); an error
 * otherwise; @unanswered when the invocation was finalized without one.
 * Runs on the core's context.
 */
void sb_core_answer (SbCore     *core,
                     guint       generation,
                     const char *id,
                     gboolean    is_error,
                     const char *result_json,
                     gint        code,
                     const char *message,
                     const char *data_json,
                     gboolean    unanswered);

/* Internal: creates the invocation for a request (slimbridge-invocation.c). */
SlimBridgeInvocation *sb_invocation_new (SbCore     *core,
                                         guint       generation,
                                         const char *id,
                                         const char *method,
                                         const char *params,
                                         gsize       params_len,
                                         const char *origin);

G_END_DECLS
