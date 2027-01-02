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
 * when the message is one of this side's requests (a call, or a ping of the
 * connection check), and NULL otherwise; when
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
void    sb_core_unref (SbCore *core);

guint         sb_core_get_max_message_size (SbCore *core);
GMainContext *sb_core_get_context (SbCore *core);

/*
 * Parses the messages received from now on on a worker thread, in order,
 * and handles them on the core's context (spec section 10.2). Without it, a
 * message is parsed and handled before sb_core_receive() returns. Call
 * sb_core_detach() before the last reference goes.
 */
void sb_core_start_worker (SbCore *core);

/* Test-only seams for the bounds on the messages that wait to be handled
 * (spec section 10.2): their total size in bytes, and their number. */
void  sb_core_set_backlog_limits_for_tests (SbCore *core, gsize bytes, guint count);
gsize sb_core_get_backlog_bytes_for_tests (SbCore *core);

/* Test-only seams for the pre-handshake queue bound (spec section 13.6): the
 * bound is fixed in production, these let the unit tests fill a small queue
 * and check the running total. Not part of the public API. */
void  sb_core_set_queue_size_limit_for_tests (SbCore *core, gsize limit);
gsize sb_core_get_queue_size_limit_for_tests (SbCore *core);
gsize sb_core_get_queued_bytes_for_tests (SbCore *core);

/* Stops for good: later messages are ignored, answers still pending are
 * dropped, and the page's calls are rejected with -32004. */
void     sb_core_detach (SbCore *core);
gboolean sb_core_is_detached (SbCore *core);

/* A new page began: the previous one is gone, its calls are rejected with
 * -32004 and its queued events dropped, and the next page runs its own
 * handshake (spec sections 13.4, 13.6). */
void sb_core_page_started (SbCore *core);

/* The protocol version fixed for the current page, or 0 before its
 * handshake completed. */
gint sb_core_get_version (SbCore *core);

/* Whether the current page is known to be connected (spec section 13.4,
 * "Connection check"): the app's events and calls go out to it. */
gboolean sb_core_is_page_confirmed (SbCore *core);

/* Whether the connection check of the current page failed. Test only. */
gboolean sb_core_has_check_failed_for_tests (SbCore *core);

/* The current page turned out to be a page whose handshake completed with
 * @version before it was suspended (restored from the back/forward cache):
 * its handshake is complete again. When it was @confirmed then, it still is,
 * and the queue is sent; otherwise its connection is checked again. */
void sb_core_restore_version (SbCore  *core,
                              gint     version,
                              gboolean confirmed);

/* Sends slimbridge.ready to the current page (spec section 13.4). The signal
 * never overtakes the messages received before it: a page that gets it
 * before the result of its hello would send a second hello. */
void sb_core_send_ready (SbCore *core);

/* Handles one message from the page: @text is NULL when the message was not
 * a string. @origin is the serialized origin of the sending document. */
void sb_core_receive (SbCore     *core,
                      const char *text,
                      gsize       len,
                      const char *origin);

/* The same, with the text as a GBytes, which is not copied. */
void sb_core_receive_bytes (SbCore     *core,
                            GBytes     *text,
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

/* The per-module origin allowlists (spec section 9.2). A module without
 * one is callable from no origin. */
gboolean sb_core_set_allowed_origins (SbCore            *core,
                                      const char        *module,
                                      const char *const *origins,
                                      GError           **error);
gboolean sb_core_allow_any_origin (SbCore     *core,
                                   const char *module,
                                   GError    **error);
gboolean sb_core_remove_allowed_origins (SbCore     *core,
                                         const char *module);

/* The delivery allowlist (spec section 12.1): closed until one is set. */
gboolean sb_core_set_delivery_allowed_origins (SbCore            *core,
                                               const char *const *origins,
                                               GError           **error);
void     sb_core_allow_delivery_to_any_origin (SbCore *core);
void     sb_core_remove_delivery_allowed_origins (SbCore *core);

/* The serialized origin of the current page's document ("null" when it is
 * opaque), which the delivery allowlist is checked against. A new page
 * (sb_core_page_started()) has none until it is set. */
void sb_core_set_page_origin (SbCore     *core,
                              const char *origin);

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
