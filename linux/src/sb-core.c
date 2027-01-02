/*
 * The protocol core: the handshake, requests in both directions, events,
 * size limits, and the handling of malformed messages (spec/protocol.md).
 * It follows the Windows core (windows/dotnet/src/SlimBridge.Core/
 * BridgeCore.cs), so the adapters behave alike.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-core.h"

#include "sb-json.h"
#include "sb-origin.h"
#include "sb-protocol.h"
#include "sb-worker.h"

#include <string.h>

/* The levels of a message the core reads: the message object (1) and its
 * members (2). The few nested values it reads (the versions of a hello, the
 * members of an error object) are read again from their own text, so a large
 * params, result, or data is never turned into nodes. */
#define MESSAGE_LEVELS 2

/* The default pre-handshake queue size bound (spec section 13.6): 16 MiB. The
 * effective bound is the larger of this and the message size limit, so a
 * message within the size limit always fits in an empty queue. */
#define SLIM_BRIDGE_QUEUE_SIZE_LIMIT ((gsize) (16 * 1024 * 1024))

/* How many received messages may wait to be handled (spec section 10.2).
 * Their total size has a bound too (the same as the queue's), but small
 * messages take more memory than their size says. */
#define BACKLOG_COUNT_LIMIT 65536

/* The method of the page's handshake request (spec section 13.3). */
#define HELLO_METHOD "slimbridge.hello"

/* The ids of the pings of the connection check (spec section 13.4). */
#define PING_ID_PREFIX "native-ping-"

/* How often a page that answers a ping with -32004 is asked to start its
 * handshake again (spec section 13.4). */
#define MAX_CHECK_RETRIES 3

/* Whether a page is known to be connected (spec section 13.4, "Connection
 * check"). It decides only whether application messages go out: how the
 * page's requests are answered depends on the handshake alone. */
typedef enum
{
  CONNECTION_UNCHECKED, /* no hello result was sent in this page yet */
  CONNECTION_CHECKING,  /* the answer to a ping is awaited, or the retry step waits */
  CONNECTION_CONFIRMED, /* the page showed that it is connected */
  CONNECTION_FAILED,    /* the check ended without a confirmation */
} Connection;

typedef struct
{
  SlimBridgeMethodHandler func;
  gpointer                user_data;
  GDestroyNotify          destroy;
  /* One reference for the handlers table, one more while a dispatch runs,
   * so a handler that unregisters itself or detaches keeps its user_data
   * until the call returns (#297). */
  gatomicrefcount ref_count;
} Handler;

typedef struct _PendingCall PendingCall;

/* What a timer or a cancellation needs to find its call again. */
typedef struct
{
  SbCore *core;
  char   *id;
  guint   generation;
} CallRef;

struct _PendingCall
{
  char         *id;
  char         *text;
  gsize         len;
  guint         generation;
  GTask        *task;
  gint          timeout_ms; /* 0: none */
  gint64        deadline;   /* monotonic microseconds; 0: none */
  GSource      *timer;
  GCancellable *cancellable;
  gulong        cancel_handler;
};

typedef struct
{
  PendingCall *call;  /* a call, or NULL for an event */
  char        *event; /* the event's name, or the method of the call */
  char        *text;
  gsize        len;
} Queued;

/* The messages of one page that wait to be parsed and handled (spec section
 * 10.2). A message counts from when it is received until it is handled,
 * parsed or not, so that parsed messages cannot pile up while the main
 * thread is busy. */
typedef struct
{
  gatomicrefcount ref_count; /* the page, and each waiting job */
  guint           count;
  gsize           bytes;
  /* The number of the step that waits for the messages before it (see
   * after_waiting_messages()), or 0, and of the last such step. */
  guint    waiting_step;
  guint    last_step;
  gboolean ready_waiting; /* the waiting step sends the ready signal in any case */
  /* A message was dropped unread since the latest ping: it could have been
   * the answer. */
  gboolean dropped_message;
  /* Atomic: the page is gone, and its messages are neither parsed nor
   * handled any more. The worker reads it. */
  gint discarded;
  /* The sources that hand the parsed messages back to the main context:
   * GSource *, one reference each, in order. Destroyed when the page is gone,
   * so that their jobs go even when nothing runs the context any more. The
   * mutex guards the list, and that none is attached after that. */
  GMutex mutex;
  GQueue sources;
} Backlog;

/* One waiting message, or a step that waits for the messages before it. It
 * belongs to one thread at a time: the main one, the worker, the main one
 * again, and the worker to free it. */
typedef struct
{
  SbCore  *core;
  Backlog *backlog;
  GBytes  *text; /* NULL for a step */
  guint    step; /* the number of the step */
  char    *origin;
  gboolean handled;
  /* What the worker read from the text. */
  SbJsonNode *message;
  SbJsonError problem;
  GArray     *offered; /* the versions of a hello, NULL when not valid */
  SbJsonNode *error;   /* the error object of a response */
} Job;

typedef struct
{
  gint        version; /* 0 until the handshake completes */
  Connection  connection;
  guint64     ping;          /* the number of the latest ping while its answer is awaited, or 0 */
  guint       check_retries; /* the retries sent, until the page is confirmed: a hello does not reset them */
  GHashTable *outstanding;   /* id -> PendingCall *, owned */
  GQueue     *queue;         /* Queued *, owned */
  gboolean    flushing;
  /* The total UTF-8 size of the messages in queue, in bytes, counted against
   * the queue bound (spec section 13.6). */
  gsize queued_bytes;
  /* The origin of the page's document, in normal form, for the delivery
   * allowlist; NULL while unknown or opaque. */
  char    *origin;
  Backlog *backlog;
} PageState;

struct _SbCore
{
  gatomicrefcount ref_count;
  guint           max_message_size;
  /* The pre-handshake queue size bound (spec section 13.6): the larger of
   * SLIM_BRIDGE_QUEUE_SIZE_LIMIT and max_message_size. Fixed in v1; the
   * tests lower it to fill a small queue. */
  gsize queue_size_limit;
  /* The bounds on the messages that wait to be handled (spec section 10.2);
   * the tests lower them. */
  gsize backlog_size_limit;
  guint backlog_count_limit;
  /* Parses the messages; NULL to parse in place. */
  SbWorker            *worker;
  gpointer             owner;
  GMainContext        *context;
  SbCoreSendFunc       send;
  SbCoreDiagnosticFunc diagnostic;
  gpointer             user_data;
  GHashTable          *handlers; /* method -> Handler *, one reference each */
  /* The per-module origin allowlists (spec section 9.2): module ->
   * SbOriginRule *, owned. A module without one is callable from no
   * origin. */
  GHashTable *allowed_origins;
  /* The delivery allowlist (spec section 12.1); NULL delivers nothing. */
  SbOriginRule *delivery;
  PageState    *page;
  /* The document generation: moved on every time a new page begins. A
   * request remembers the generation it was received in, and its reply goes
   * out only while that generation is still the current one. */
  guint generation;
  /* The number of the last request this side sent. It is never reset: a
   * page restored from the back/forward cache is the same JavaScript
   * context, which may still answer requests sent before it left, so an id
   * must stay unique across pages (spec section 7). */
  guint64 next_request;
  /* The number of the latest ping. It is never reset either, so that a late
   * answer from an earlier page cannot match a ping to this one. */
  guint64  last_ping;
  gboolean detached;
  /* Set while a queue-overflow drop report runs (spec section 13.6). A
   * diagnostics hook that forwards every diagnostic to the page as an event
   * would otherwise reenter without end: the forwarded event meets the same
   * full queue and is dropped with another report. As with the delivery
   * refusal on the other adapters, the drop made while an overflow report runs
   * is not reported again. */
  gboolean reporting_queue_overflow;
  /* The same for an event dropped because the page is not connected. */
  gboolean reporting_unconnected_drop;
};

static const gint supported_versions[] = { 1 };

static void after_waiting_messages (SbCore *core);

/* Diagnostics and errors */

static void
report (SbCore                  *core,
        SlimBridgeDiagnosticKind kind,
        const char              *format,
        ...) G_GNUC_PRINTF (3, 4);

static void
report (SbCore                  *core,
        SlimBridgeDiagnosticKind kind,
        const char              *format,
        ...)
{
  va_list args;
  char   *message;

  if (core->diagnostic == NULL)
    return;
  va_start (args, format);
  message = g_strdup_vprintf (format, args);
  va_end (args);
  core->diagnostic (kind, message, core->user_data);
  g_free (message);
}

static GError *
protocol_error (gint        code,
                const char *message)
{
  return g_error_new_literal (SLIM_BRIDGE_PROTOCOL_ERROR, code, message);
}

/* Reports the drop of an event because the page did not turn out to be
 * connected (spec section 13.4). The drop of an event that the diagnostics
 * hook emits while this report runs is not reported, for the same reason as
 * a queue overflow's. */
static void
report_unconnected_drop (SbCore     *core,
                         const char *event)
{
  if (core->reporting_unconnected_drop)
    return;
  core->reporting_unconnected_drop = TRUE;
  report (core, SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED, "Dropped the event %s: the page is not connected", event);
  core->reporting_unconnected_drop = FALSE;
}

static GError *
not_connected (const char *reason)
{
  return g_error_new (SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED,
                      "Not connected: %s", reason);
}

/* Pending calls */

static void
call_ref_free (gpointer data)
{
  CallRef *ref = data;

  g_free (ref->id);
  g_free (ref);
}

static CallRef *
call_ref_new (SbCore      *core,
              PendingCall *call)
{
  CallRef *ref = g_new0 (CallRef, 1);

  ref->core = core;
  ref->id = g_strdup (call->id);
  ref->generation = call->generation;
  return ref;
}

/* Stops the call's timer and cancellation callback, and frees it. Its task
 * must have returned already. */
static void
pending_call_free (PendingCall *call)
{
  if (call->timer != NULL)
    {
      g_source_destroy (call->timer);
      g_source_unref (call->timer);
    }
  if (call->cancellable != NULL)
    {
      if (call->cancel_handler != 0)
        g_cancellable_disconnect (call->cancellable, call->cancel_handler);
      g_object_unref (call->cancellable);
    }
  g_clear_object (&call->task);
  g_free (call->id);
  g_free (call->text);
  g_free (call);
}

/* Settles one call with an error, and frees it. Only the first settlement
 * counts: the caller has removed the call from the page already. */
static void
settle_error (PendingCall *call,
              GError      *error,
              char        *error_data)
{
  if (error_data != NULL)
    g_task_set_task_data (call->task, error_data, g_free);
  g_task_return_error (call->task, error);
  pending_call_free (call);
}

static void
settle_result (PendingCall *call,
               char        *result)
{
  g_task_return_pointer (call->task, result, g_free);
  pending_call_free (call);
}

static GError *
timeout_error (PendingCall *call)
{
  return g_error_new (SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_TIMEOUT,
                      "Timeout: no response within %d ms", call->timeout_ms);
}

static GError *
cancelled_error (void)
{
  return protocol_error (SLIM_BRIDGE_PROTOCOL_ERROR_CANCELLED, "Cancelled");
}

static gboolean
expired (PendingCall *call)
{
  return call->deadline != 0 && g_get_monotonic_time () >= call->deadline;
}

static gboolean
cancelled (PendingCall *call)
{
  return call->cancellable != NULL && g_cancellable_is_cancelled (call->cancellable);
}

static void
queued_free (Queued *queued)
{
  g_free (queued->event);
  g_free (queued->text);
  g_free (queued);
}

/* Settles the call with this id, if it is still outstanding or queued and
 * the generation is still the current one (spec sections 7, 9.3). */
static void
settle_call (SbCore     *core,
             const char *id,
             guint       generation,
             GError     *error)
{
  PendingCall *call;

  if (generation != core->generation || core->detached)
    {
      g_error_free (error);
      return;
    }
  call = g_hash_table_lookup (core->page->outstanding, id);
  if (call != NULL)
    {
      g_hash_table_steal (core->page->outstanding, id);
      settle_error (call, error, NULL);
      return;
    }
  for (GList *link = core->page->queue->head; link != NULL; link = link->next)
    {
      Queued *queued = link->data;

      if (queued->call != NULL && strcmp (queued->call->id, id) == 0)
        {
          core->page->queued_bytes -= queued->len;
          g_queue_delete_link (core->page->queue, link);
          call = queued->call;
          queued->call = NULL;
          queued_free (queued);
          settle_error (call, error, NULL);
          return;
        }
    }
  /* Already settled, or the page is gone: nothing to do. */
  g_error_free (error);
}

static gboolean
on_call_timeout (gpointer data)
{
  CallRef     *ref = data;
  SbCore      *core = ref->core;
  PendingCall *call = g_hash_table_lookup (core->page->outstanding, ref->id);

  if (call == NULL)
    {
      for (GList *link = core->page->queue->head; link != NULL; link = link->next)
        {
          Queued *queued = link->data;

          if (queued->call != NULL && strcmp (queued->call->id, ref->id) == 0)
            {
              call = queued->call;
              break;
            }
        }
    }
  if (call != NULL && call->generation == ref->generation)
    {
      /* The timer is destroyed with the call: drop its own reference first,
       * so freeing the call does not destroy the source that is running. */
      g_clear_pointer (&call->timer, g_source_unref);
      settle_call (core, ref->id, ref->generation, timeout_error (call));
    }
  return G_SOURCE_REMOVE;
}

static gboolean
on_call_cancelled_idle (gpointer data)
{
  CallRef *ref = data;

  settle_call (ref->core, ref->id, ref->generation, cancelled_error ());
  return G_SOURCE_REMOVE;
}

static void
idle_ref_free (gpointer data)
{
  CallRef *ref = data;

  sb_core_unref (ref->core);
  call_ref_free (ref);
}

/* Runs in the thread that cancelled, possibly inside
 * g_cancellable_connect(): the settlement goes through the core's context. */
static void
on_call_cancelled (GCancellable *cancellable,
                   gpointer      data)
{
  CallRef *ref = data;
  CallRef *idle_ref = g_new0 (CallRef, 1);
  GSource *source = g_idle_source_new ();

  idle_ref->core = sb_core_ref (ref->core);
  idle_ref->id = g_strdup (ref->id);
  idle_ref->generation = ref->generation;
  g_source_set_callback (source, on_call_cancelled_idle, idle_ref, idle_ref_free);
  g_source_attach (source, ref->core->context);
  g_source_unref (source);
}

/* Page state */

static PageState *
page_state_new (void)
{
  PageState *page = g_new0 (PageState, 1);

  page->outstanding = g_hash_table_new (g_str_hash, g_str_equal);
  page->queue = g_queue_new ();
  page->backlog = g_new0 (Backlog, 1);
  g_atomic_ref_count_init (&page->backlog->ref_count);
  g_mutex_init (&page->backlog->mutex);
  g_queue_init (&page->backlog->sources);
  return page;
}

static void
backlog_unref (Backlog *backlog)
{
  if (!g_atomic_ref_count_dec (&backlog->ref_count))
    return;
  g_mutex_clear (&backlog->mutex);
  g_free (backlog);
}

/* The page is gone, or the bridge was detached: nothing that waits is
 * handled any more. */
static void
backlog_discard (Backlog *backlog)
{
  GQueue   sources;
  GSource *source;

  g_mutex_lock (&backlog->mutex);
  g_atomic_int_set (&backlog->discarded, TRUE);
  sources = backlog->sources;
  g_queue_init (&backlog->sources);
  g_mutex_unlock (&backlog->mutex);
  while ((source = g_queue_pop_head (&sources)) != NULL)
    {
      /* Releases the job: see on_job_done(). */
      g_source_destroy (source);
      g_source_unref (source);
    }
}

/* Settles what a page left behind: its calls are rejected with -32004 and
 * its queued events are dropped and reported (spec section 13.6). */
static void
settle_page_gone (SbCore     *core,
                  PageState  *page,
                  const char *reason)
{
  GHashTableIter iter;
  gpointer       value;
  Queued        *queued;

  backlog_discard (page->backlog);
  g_hash_table_iter_init (&iter, page->outstanding);
  while (g_hash_table_iter_next (&iter, NULL, &value))
    {
      g_hash_table_iter_steal (&iter);
      settle_error (value, not_connected (reason), NULL);
    }
  while ((queued = g_queue_pop_head (page->queue)) != NULL)
    {
      if (queued->call != NULL)
        {
          PendingCall *call = queued->call;

          queued->call = NULL;
          settle_error (call, not_connected (reason), NULL);
        }
      else
        {
          report (core, SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED, "Dropped the event %s: %s", queued->event, reason);
        }
      queued_free (queued);
    }
  g_hash_table_unref (page->outstanding);
  g_queue_free (page->queue);
  backlog_unref (page->backlog);
  g_free (page->origin);
  g_free (page);
}

/* Core lifecycle */

/* Drops one reference to a handler; the last one runs the app's destroy
 * notify and frees the handler. A dispatch holds a reference while the
 * handler runs, so destroying it from within the handler (by unregistering
 * the method or detaching) frees nothing until the call returns. */
static void
handler_unref (gpointer data)
{
  Handler *handler = data;

  if (!g_atomic_ref_count_dec (&handler->ref_count))
    return;
  if (handler->destroy != NULL)
    handler->destroy (handler->user_data);
  g_free (handler);
}

SbCore *
sb_core_new (guint                max_message_size,
             gpointer             owner,
             GMainContext        *context,
             SbCoreSendFunc       send,
             SbCoreDiagnosticFunc diagnostic,
             gpointer             user_data)
{
  SbCore *core;

  g_return_val_if_fail (max_message_size >= SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE, NULL);

  core = g_new0 (SbCore, 1);
  g_atomic_ref_count_init (&core->ref_count);
  core->max_message_size = max_message_size;
  core->queue_size_limit =
      max_message_size > SLIM_BRIDGE_QUEUE_SIZE_LIMIT ? (gsize) max_message_size : SLIM_BRIDGE_QUEUE_SIZE_LIMIT;
  core->backlog_size_limit = core->queue_size_limit;
  core->backlog_count_limit = BACKLOG_COUNT_LIMIT;
  core->owner = owner;
  core->context = context != NULL ? g_main_context_ref (context) : g_main_context_ref_thread_default ();
  core->send = send;
  core->diagnostic = diagnostic;
  core->user_data = user_data;
  core->handlers = g_hash_table_new_full (g_str_hash, g_str_equal, g_free, handler_unref);
  core->allowed_origins = g_hash_table_new_full (g_str_hash, g_str_equal, g_free,
                                                 (GDestroyNotify) sb_origin_rule_free);
  core->page = page_state_new ();
  return core;
}

SbCore *
sb_core_ref (SbCore *core)
{
  g_atomic_ref_count_inc (&core->ref_count);
  return core;
}

void
sb_core_unref (SbCore *core)
{
  if (!g_atomic_ref_count_dec (&core->ref_count))
    return;
  sb_core_detach (core);
  settle_page_gone (core, core->page, "the bridge was detached");
  g_hash_table_unref (core->handlers);
  g_hash_table_unref (core->allowed_origins);
  sb_origin_rule_free (core->delivery);
  g_main_context_unref (core->context);
  g_free (core);
}

guint
sb_core_get_max_message_size (SbCore *core)
{
  return core->max_message_size;
}

void
sb_core_set_backlog_limits_for_tests (SbCore *core, gsize bytes, guint count)
{
  core->backlog_size_limit = bytes;
  core->backlog_count_limit = count;
}

gsize
sb_core_get_backlog_bytes_for_tests (SbCore *core)
{
  return core->page->backlog->bytes;
}

/* Test-only seams for the pre-handshake queue bound (spec section 13.6). The
 * bound is fixed in production (sb_core_new() sets it); these let the unit
 * tests fill a small queue and check the running total. They are internal to
 * sb-core.h and are not part of the public API. */
void
sb_core_set_queue_size_limit_for_tests (SbCore *core, gsize limit)
{
  core->queue_size_limit = limit;
}

gsize
sb_core_get_queue_size_limit_for_tests (SbCore *core)
{
  return core->queue_size_limit;
}

gsize
sb_core_get_queued_bytes_for_tests (SbCore *core)
{
  return core->page->queued_bytes;
}

GMainContext *
sb_core_get_context (SbCore *core)
{
  return core->context;
}

void
sb_core_detach (SbCore *core)
{
  PageState *gone;

  if (core->detached)
    return;
  core->detached = TRUE;
  /* An intentional detach is not a protocol problem: the page's calls are
   * rejected as when the page goes away, and nothing more is sent. */
  core->diagnostic = NULL;
  core->send = NULL;
  gone = core->page;
  core->page = page_state_new ();
  settle_page_gone (core, gone, "the bridge was detached");
  /* The waiting messages are discarded now: the worker only frees them. */
  g_clear_pointer (&core->worker, sb_worker_free);
  g_hash_table_remove_all (core->handlers);
}

gboolean
sb_core_is_detached (SbCore *core)
{
  return core->detached;
}

void
sb_core_page_started (SbCore *core)
{
  PageState *gone;

  if (core->detached)
    return;
  /* A reply to a request of the page that is going away is dropped when it
   * completes, so that it cannot settle a call of the successor that reused
   * the request's id (spec section 7). */
  core->generation++;
  /* The new state is in place before the old one is settled: a diagnostic
   * callback that makes a call or emits an event belongs to the new page. */
  gone = core->page;
  core->page = page_state_new ();
  settle_page_gone (core, gone, "the page went away");
}

gint
sb_core_get_version (SbCore *core)
{
  return core->page->version;
}

gboolean
sb_core_is_page_confirmed (SbCore *core)
{
  return core->page->connection == CONNECTION_CONFIRMED;
}

gboolean
sb_core_has_check_failed_for_tests (SbCore *core)
{
  return core->page->connection == CONNECTION_FAILED;
}

/* Whether the page of @generation is still there. A diagnostic callback may
 * have detached the bridge or started a new page, and the page's state is
 * freed then. */
static gboolean
page_is_current (SbCore *core,
                 guint   generation)
{
  return !core->detached && core->generation == generation;
}

/* Sending */

/* Hands one message to the transport. A failed delivery comes back through
 * sb_core_delivery_failed(). */
static void
send_text (SbCore     *core,
           const char *text,
           gsize       len,
           const char *call_id)
{
  if (core->detached || core->send == NULL)
    return;
  core->send (text, len, call_id, core->generation, core->user_data);
}

static void
send_string (SbCore  *core,
             GString *text)
{
  send_text (core, text->str, text->len, NULL);
}

/* Whether the application's events and calls may go to the current page:
 * its origin is on the delivery allowlist (spec section 12.1). The
 * handshake and the answers to the page's own requests are not subject to
 * it. */
static gboolean
delivery_allowed (SbCore *core)
{
  return sb_origin_rule_allows (core->delivery, core->page->origin);
}

static const char *
page_origin_text (SbCore *core)
{
  return core->page->origin != NULL ? core->page->origin : "null";
}

static void
refuse_event (SbCore     *core,
              const char *event)
{
  report (core, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED,
          "Did not deliver the event %s: the page's origin %s is not on the delivery allowlist", event,
          page_origin_text (core));
}

static void
refuse_call (SbCore      *core,
             PendingCall *call,
             const char  *method)
{
  report (core, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED,
          "Did not deliver the call %s: the page's origin %s is not on the delivery allowlist", method,
          page_origin_text (core));
  settle_error (call, not_connected ("the page's origin is not allowed for delivery"), NULL);
}

/* Whether an application message goes out now, instead of joining the queue
 * (spec section 13.6). */
static gboolean
sends_immediately (SbCore *core)
{
  return core->page->connection == CONNECTION_CONFIRMED && !core->page->flushing;
}

/* Sends the whole queue of a confirmed page, in order (spec section 13.6).
 * A message made meanwhile joins the queue instead of overtaking it. What is
 * left stays in the queue when a hello starts a new check meanwhile, which a
 * diagnostic callback with a nested loop can let in. */
static void
flush_queue (SbCore *core)
{
  PageState *page = core->page;
  guint      generation = core->generation;
  Queued    *queued;

  page->flushing = TRUE;
  while (page_is_current (core, generation) && page->connection == CONNECTION_CONFIRMED && (queued = g_queue_pop_head (page->queue)) != NULL)
    {
      PendingCall *call = queued->call;

      page->queued_bytes -= queued->len;
      if (call == NULL)
        {
          /* A queued message is checked when it is sent, so the allowlist in
           * force then applies, and the page's origin is known. */
          if (delivery_allowed (core))
            send_text (core, queued->text, queued->len, NULL);
          else
            refuse_event (core, queued->event);
          queued_free (queued);
          continue;
        }
      queued->call = NULL;
      /* A queued call is rechecked before it is sent (spec section 9.3): the
       * caller may have cancelled it, or its deadline may have passed, while
       * it waited in the queue. */
      if (cancelled (call))
        {
          queued_free (queued);
          settle_error (call, cancelled_error (), NULL);
          continue;
        }
      if (expired (call))
        {
          queued_free (queued);
          settle_error (call, timeout_error (call), NULL);
          continue;
        }
      if (!delivery_allowed (core))
        {
          refuse_call (core, call, queued->event);
          queued_free (queued);
          continue;
        }
      queued_free (queued);
      g_hash_table_insert (page->outstanding, call->id, call);
      send_text (core, call->text, call->len, call->id);
    }
  if (page_is_current (core, generation))
    page->flushing = FALSE;
}

static void
send_ready_now (SbCore *core)
{
  static const char ready[] = "{\"event\":\"slimbridge.ready\"}";

  send_text (core, ready, sizeof ready - 1, NULL);
}

/* The connection check (spec section 13.4) */

/* Sends a ping to the page. From now on, only the answer to this one counts.
 * The transport reports a failed delivery through sb_core_delivery_failed(),
 * as a call's. */
static void
send_ping (SbCore *core)
{
  PageState       *page = core->page;
  g_autofree char *id = NULL;
  g_autofree char *text = NULL;

  /* Recorded before the ping is sent: the delivery can fail at once. */
  page->connection = CONNECTION_CHECKING;
  page->ping = ++core->last_ping;
  page->backlog->dropped_message = FALSE;
  id = g_strdup_printf (PING_ID_PREFIX "%" G_GUINT64_FORMAT, page->ping);
  text = g_strdup_printf ("{\"id\":\"%s\",\"method\":\"slimbridge.ping\"}", id);
  send_text (core, text, strlen (text), id);
}

/* Whether @id is the id of the ping whose answer is awaited. */
static gboolean
is_awaited_ping (SbCore     *core,
                 const char *id)
{
  g_autofree char *awaited = NULL;

  if (core->page->ping == 0)
    return FALSE;
  awaited = g_strdup_printf (PING_ID_PREFIX "%" G_GUINT64_FORMAT, core->page->ping);
  return strcmp (id, awaited) == 0;
}

/* The page showed that it is connected: its queue goes out first, in order. */
static void
confirm (SbCore *core)
{
  PageState *page = core->page;

  if (page->connection != CONNECTION_CHECKING && page->connection != CONNECTION_FAILED)
    return;
  page->connection = CONNECTION_CONFIRMED;
  page->ping = 0;
  page->check_retries = 0;
  /* A flush that is running goes on with what is left. */
  if (!page->flushing)
    flush_queue (core);
}

/* The page is not connected, or cannot be reached: nothing waits for it any
 * more. */
static void
fail_check (SbCore *core)
{
  PageState *page = core->page;
  GQueue    *queue = page->queue;
  Queued    *queued;

  page->connection = CONNECTION_FAILED;
  page->ping = 0;
  /* The page's state can go while the drops are reported. */
  page->queue = g_queue_new ();
  page->queued_bytes = 0;
  while ((queued = g_queue_pop_head (queue)) != NULL)
    {
      if (queued->call != NULL)
        {
          PendingCall *call = queued->call;

          queued->call = NULL;
          if (cancelled (call))
            settle_error (call, cancelled_error (), NULL);
          else if (expired (call))
            settle_error (call, timeout_error (call), NULL);
          else
            settle_error (call, not_connected ("the page is not connected"), NULL);
        }
      else
        {
          report_unconnected_drop (core, queued->event);
        }
      queued_free (queued);
    }
  g_queue_free (queue);
}

/* Whether the page is being checked without a ping whose answer is awaited. */
static gboolean
retry_is_due (SbCore *core)
{
  return core->page->connection == CONNECTION_CHECKING && core->page->ping == 0;
}

/* The step that waited for the messages before it: the ready signal that was
 * asked for, and the retry of the connection check. */
static void
run_waiting_step (SbCore *core,
                  guint   step)
{
  Backlog *backlog = core->page->backlog;
  guint    generation = core->generation;
  gboolean sends_ready;
  gboolean retries;

  if (backlog->waiting_step != step)
    return;
  backlog->waiting_step = 0;
  sends_ready = backlog->ready_waiting;
  backlog->ready_waiting = FALSE;
  /* A retry is due when no ping is awaited. A message that was handled
   * meanwhile can have confirmed the page or, with a hello, started a newer
   * check: the retry is off then. */
  retries = retry_is_due (core);
  if (!sends_ready && !retries)
    return;
  /* Counted here: a retry that is off was never made. */
  if (retries)
    core->page->check_retries++;
  send_ready_now (core);
  if (page_is_current (core, generation) && retry_is_due (core))
    send_ping (core);
}

/* Handles the answer to the latest ping: the @code of its error, or 0 for a
 * result. */
static void
ping_answered (SbCore *core,
               gint32  code)
{
  PageState *page = core->page;

  page->ping = 0;
  /* Only -32004 says that the page is not connected. A connected page
   * answers with another error, or a later version with a result. */
  if (code != SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED)
    {
      confirm (core);
      return;
    }
  if (page->check_retries >= MAX_CHECK_RETRIES)
    {
      fail_check (core);
      return;
    }
  /* The page is asked to start its handshake again, and checked again. The
   * messages received before now are handled first: a hello among them starts
   * a newer check. */
  after_waiting_messages (core);
}

/* Sends a new ping when a message of the page was dropped unread while the
 * answer to the latest one was awaited, and none waits any more: the dropped
 * one could have been that answer. */
static void
check_again_after_drop (SbCore  *core,
                        Backlog *backlog)
{
  if (!backlog->dropped_message || backlog->count > 0 || g_atomic_int_get (&backlog->discarded))
    return;
  backlog->dropped_message = FALSE;
  /* Without a ping that is awaited, the retry step sends one anyway. */
  if (core->page->connection == CONNECTION_CHECKING && core->page->ping != 0)
    send_ping (core);
}

void
sb_core_restore_version (SbCore  *core,
                         gint     version,
                         gboolean confirmed)
{
  if (core->detached || core->page->version != 0 || version <= 0)
    return;
  core->page->version = version;
  core->page->connection = CONNECTION_CHECKING;
  if (confirmed)
    confirm (core);
  else
    send_ping (core);
}

void
sb_core_delivery_failed (SbCore     *core,
                         const char *call_id,
                         guint       generation,
                         const char *reason)
{
  if (core->detached)
    return;
  report (core, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ERROR, "A message to the page could not be delivered: %s",
          reason != NULL ? reason : "unknown reason");
  if (call_id == NULL)
    return;
  if (g_str_has_prefix (call_id, PING_ID_PREFIX))
    {
      if (page_is_current (core, generation) && is_awaited_ping (core, call_id))
        fail_check (core);
    }
  else
    settle_call (core, call_id, generation, not_connected ("the message was not delivered to the page"));
}

/* Responses */

static void
append_error_head (GString    *out,
                   const char *id,
                   gint        code)
{
  g_string_append (out, "{\"id\":");
  sb_json_append_quoted (out, id, strlen (id));
  g_string_append_printf (out, ",\"error\":{\"code\":%d,\"message\":", code);
}

static void
send_error (SbCore     *core,
            const char *id,
            gint        code,
            const char *message)
{
  GString *out = g_string_new (NULL);

  append_error_head (out, id, code);
  sb_json_append_quoted (out, message, strlen (message));
  g_string_append (out, "}}");
  send_string (core, out);
  g_string_free (out, TRUE);
}

/* Answers with -32003 in place of a response over the size or depth limit
 * (spec section 10.1). */
static void
send_too_large (SbCore     *core,
                const char *id,
                const char *what,
                const char *why)
{
  char *message = g_strdup_printf ("Message too large: the %s %s", what, why);

  report (core, SLIM_BRIDGE_DIAGNOSTIC_RESPONSE_TOO_LARGE, "The %s for %s %s; answered with -32003", what, id, why);
  send_error (core, id, SLIM_BRIDGE_PROTOCOL_ERROR_MESSAGE_TOO_LARGE, message);
  g_free (message);
}

static char *
deeper_than (guint levels)
{
  return g_strdup_printf ("nests deeper than %u levels", levels);
}

static char *
exceeds (SbCore *core)
{
  return g_strdup_printf ("exceeds %u bytes", core->max_message_size);
}

static void
send_result (SbCore     *core,
             const char *id,
             const char *result_json)
{
  const char *text = result_json != NULL ? result_json : "null";
  gsize       len = strlen (text);
  SbJsonError problem;
  GString    *out;
  char       *why;

  /* The response object adds one level. */
  if (len > core->max_message_size)
    {
      why = exceeds (core);
      send_too_large (core, id, "result", why);
      g_free (why);
      return;
    }
  sb_json_parse (text, len, SB_JSON_MAX_DEPTH - 1, 0, &problem, NULL);
  if (problem == SB_JSON_ERROR_TOO_DEEP)
    {
      why = deeper_than (SB_JSON_MAX_DEPTH);
      send_too_large (core, id, "result", why);
      g_free (why);
      return;
    }
  if (problem != SB_JSON_ERROR_NONE)
    {
      report (core, SLIM_BRIDGE_DIAGNOSTIC_HANDLER_ERROR,
              "The result of the request %s is not valid JSON; answered with -32603", id);
      send_error (core, id, SLIM_BRIDGE_PROTOCOL_ERROR_INTERNAL_ERROR, "Internal error");
      return;
    }
  out = g_string_new ("{\"id\":");
  sb_json_append_quoted (out, id, strlen (id));
  g_string_append (out, ",\"result\":");
  g_string_append_len (out, text, (gssize) len);
  g_string_append_c (out, '}');
  if (out->len > core->max_message_size)
    {
      why = exceeds (core);
      send_too_large (core, id, "result", why);
      g_free (why);
    }
  else
    {
      send_string (core, out);
    }
  g_string_free (out, TRUE);
}

static void
send_error_full (SbCore     *core,
                 const char *id,
                 gint        code,
                 const char *message,
                 const char *data_json)
{
  char    *valid_message = g_utf8_make_valid (message != NULL ? message : "", -1);
  GString *out = g_string_new (NULL);
  char    *why;

  if (data_json != NULL)
    {
      gsize       len = strlen (data_json);
      SbJsonError problem = SB_JSON_ERROR_NONE;

      if (len <= core->max_message_size)
        sb_json_parse (data_json, len, SB_JSON_MAX_DEPTH - 2, 0, &problem, NULL);
      if (problem == SB_JSON_ERROR_TOO_DEEP)
        {
          why = deeper_than (SB_JSON_MAX_DEPTH);
          send_too_large (core, id, "error", why);
          g_free (why);
          goto out;
        }
      if (problem != SB_JSON_ERROR_NONE)
        {
          /* The error still goes out, without its data, rather than not at all. */
          report (core, SLIM_BRIDGE_DIAGNOSTIC_HANDLER_ERROR,
                  "The data of the error for %s is not valid JSON; sent the error without it", id);
          data_json = NULL;
        }
    }
  append_error_head (out, id, code);
  sb_json_append_quoted (out, valid_message, strlen (valid_message));
  if (data_json != NULL)
    {
      g_string_append (out, ",\"data\":");
      g_string_append (out, data_json);
    }
  g_string_append (out, "}}");
  if (out->len > core->max_message_size)
    {
      why = exceeds (core);
      send_too_large (core, id, "error", why);
      g_free (why);
    }
  else
    {
      send_string (core, out);
    }

out:
  g_string_free (out, TRUE);
  g_free (valid_message);
}

void
sb_core_answer (SbCore     *core,
                guint       generation,
                const char *id,
                gboolean    is_error,
                const char *result_json,
                gint        code,
                const char *message,
                const char *data_json,
                gboolean    unanswered)
{
  /* The reply belongs to the document that sent the request. */
  if (core->detached || generation != core->generation)
    return;
  if (unanswered)
    {
      report (core, SLIM_BRIDGE_DIAGNOSTIC_HANDLER_ERROR,
              "The handler of the request %s did not answer it; answered with -32603", id);
      send_error (core, id, SLIM_BRIDGE_PROTOCOL_ERROR_INTERNAL_ERROR, "Internal error");
    }
  else if (is_error)
    {
      send_error_full (core, id, code, message, data_json);
    }
  else
    {
      send_result (core, id, result_json);
    }
}

/* Receiving */

static const char *
string_of (const SbJsonNode *node)
{
  return node != NULL && node->type == SB_JSON_STRING ? node->string : NULL;
}

static gboolean
is_id (const SbJsonNode *node)
{
  return node != NULL && node->type == SB_JSON_STRING && sb_is_valid_id (node->string, node->string_len);
}

static gboolean
is_name (const SbJsonNode *node)
{
  return node != NULL && node->type == SB_JSON_STRING && sb_is_valid_name (node->string, node->string_len);
}

static void
send_version_mismatch (SbCore     *core,
                       const char *id,
                       const gint *versions,
                       gsize       n_versions)
{
  GString *out = g_string_new (NULL);

  append_error_head (out, id, SLIM_BRIDGE_PROTOCOL_ERROR_UNSUPPORTED_PROTOCOL_VERSION);
  g_string_append (out, "\"Unsupported protocol version: no version in common\",\"data\":{\"versions\":[");
  for (gsize i = 0; i < n_versions; i++)
    g_string_append_printf (out, i == 0 ? "%d" : ",%d", versions[i]);
  g_string_append (out, "]}}}");
  send_string (core, out);
  g_string_free (out, TRUE);
}

static void
send_hello_result (SbCore     *core,
                   const char *id,
                   gint        version)
{
  GString *out = g_string_new ("{\"id\":");

  sb_json_append_quoted (out, id, strlen (id));
  g_string_append_printf (out, ",\"result\":{\"version\":%d}}", version);
  send_string (core, out);
  g_string_free (out, TRUE);
}

static gint
compare_versions (gconstpointer a,
                  gconstpointer b)
{
  gint32 left = *(const gint32 *) a;
  gint32 right = *(const gint32 *) b;

  return (left > right) - (left < right);
}

/* The versions (gint32) of a hello in ascending order, or NULL unless they
 * are a non-empty array of unique integers from 1 to 2147483647. They are
 * sorted, not hashed, to find duplicates: the page chooses them, and numbers
 * that collide would cost quadratic time. */
static GArray *
offered_versions (const SbJsonNode *params,
                  const char       *text)
{
  const SbJsonNode *versions = sb_json_object_get (params, "versions");
  GArray           *offered;

  if (versions == NULL || versions->type != SB_JSON_ARRAY || versions->children == NULL || versions->children->len == 0)
    return NULL;
  offered = g_array_sized_new (FALSE, FALSE, sizeof (gint32), versions->children->len);
  for (guint i = 0; i < versions->children->len; i++)
    {
      const SbJsonNode *element = g_ptr_array_index (versions->children, i);
      gint32            version;

      if (element->type != SB_JSON_NUMBER || !sb_json_number_to_int32 (text + element->start, element->end - element->start, &version) || version < 1)
        {
          g_array_unref (offered);
          return NULL;
        }
      g_array_append_val (offered, version);
    }
  g_array_sort (offered, compare_versions);
  for (guint i = 1; i < offered->len; i++)
    {
      if (g_array_index (offered, gint32, i - 1) == g_array_index (offered, gint32, i))
        {
          g_array_unref (offered);
          return NULL;
        }
    }
  return offered;
}

static gboolean
offers_version (GArray *offered,
                gint32  version)
{
  return g_array_binary_search (offered, &version, compare_versions, NULL);
}

/* Parses the value @node of @text again, with @levels levels as nodes. The
 * value was valid within the message, so this cannot fail. The offsets of
 * the nodes are relative to text + node->start. */
static SbJsonNode *
reparse (const SbJsonNode *node,
         const char       *text,
         guint             levels)
{
  return sb_json_parse (text + node->start, node->end - node->start, SB_JSON_MAX_DEPTH, levels, NULL, NULL);
}

/* Answers a hello with a hello result, and checks the connection (spec
 * section 13.4). */
static void
accept_hello (SbCore     *core,
              const char *id,
              gint        version)
{
  guint generation = core->generation;

  /* The check starts before the result is sent: a message that a diagnostic
   * callback makes meanwhile joins the queue. */
  core->page->connection = CONNECTION_CHECKING;
  core->page->ping = 0;
  send_hello_result (core, id, version);
  if (page_is_current (core, generation) && retry_is_due (core))
    send_ping (core);
}

/* Answers slimbridge.hello (spec sections 13.3 and 13.4). @offered: the
 * versions in it, or NULL when they are not valid. */
static void
hello (SbCore     *core,
       const char *id,
       GArray     *offered)
{
  gint version = 0;

  if (offered == NULL)
    {
      send_error (core, id, SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_PARAMS,
                  "Invalid params: versions must be a non-empty array of unique positive integers");
      return;
    }
  if (core->page->version != 0)
    {
      gint fixed = core->page->version;

      if (offers_version (offered, fixed))
        accept_hello (core, id, fixed);
      else
        send_version_mismatch (core, id, &fixed, 1);
      return;
    }
  for (gsize i = 0; i < G_N_ELEMENTS (supported_versions); i++)
    {
      if (offers_version (offered, supported_versions[i]) && supported_versions[i] > version)
        version = supported_versions[i];
    }
  if (version == 0)
    {
      send_version_mismatch (core, id, supported_versions, G_N_ELEMENTS (supported_versions));
      return;
    }
  core->page->version = version;
  accept_hello (core, id, version);
}

static void
dispatch (SbCore           *core,
          const char       *id,
          const char       *method,
          Handler          *handler,
          const SbJsonNode *params,
          const char       *text,
          const char       *origin)
{
  SlimBridgeInvocation *invocation;

  if (params != NULL)
    invocation = sb_invocation_new (core, core->generation, id, method, text + params->start,
                                    params->end - params->start, origin);
  else
    invocation = sb_invocation_new (core, core->generation, id, method, "{}", 2, origin);
  /* The handler owns the invocation, and answers it now or later. The
   * reference keeps the handler, and its user_data, alive while it runs,
   * even if it unregisters its method or detaches the bridge (#297). */
  g_atomic_ref_count_inc (&handler->ref_count);
  handler->func (core->owner, invocation, handler->user_data);
  handler_unref (handler);
}

static void
process_request (SbCore           *core,
                 const SbJsonNode *message,
                 gboolean          has_other_kinds,
                 GArray           *offered,
                 const char       *text,
                 const char       *origin)
{
  const SbJsonNode *id_node = sb_json_object_get (message, "id");
  const SbJsonNode *method_node = sb_json_object_get (message, "method");
  const SbJsonNode *params = sb_json_object_get (message, "params");
  const char       *id;
  const char       *method;
  Handler          *handler;

  if (!is_id (id_node))
    {
      report (core, SLIM_BRIDGE_DIAGNOSTIC_MISSING_ID, "Dropped a request without a valid id");
      return;
    }
  id = id_node->string;
  if (has_other_kinds)
    {
      send_error (core, id, SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_MESSAGE, "Invalid message: members of several kinds");
      return;
    }
  if (!is_name (method_node))
    {
      send_error (core, id, SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_MESSAGE, "Invalid message: method is not a valid name");
      return;
    }
  method = method_node->string;
  if (params != NULL && params->type != SB_JSON_OBJECT)
    {
      send_error (core, id, SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_PARAMS, "Invalid params: params must be an object");
      return;
    }
  if (strcmp (method, HELLO_METHOD) == 0)
    {
      hello (core, id, offered);
      return;
    }
  if (core->page->version == 0)
    {
      send_error (core, id, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED, "Not connected: the handshake is not complete");
      return;
    }
  /* The origin check comes before the method lookup (spec section 9.2), so
   * that a disallowed origin cannot learn which methods exist. The
   * slimbridge module is not subject to the allowlist (spec section 13.3);
   * its names other than hello are answered with -32601 below. */
  if (!sb_is_reserved_name (method))
    {
      g_autofree char *module = g_strndup (method, strcspn (method, "."));
      g_autofree char *normal = sb_origin_normalize (origin);
      guint            generation = core->generation;

      /* A page sends application requests only once it is connected, so this
       * one confirms it, even when it is refused below (spec section 13.4). */
      confirm (core);
      if (!page_is_current (core, generation))
        return;
      if (!sb_origin_rule_allows (g_hash_table_lookup (core->allowed_origins, module), normal))
        {
          const char      *origin_text = normal != NULL ? normal : "null";
          g_autofree char *error = g_strdup_printf ("Origin not allowed: %s", origin_text);

          report (core, SLIM_BRIDGE_DIAGNOSTIC_ORIGIN_NOT_ALLOWED,
                  "Answered a request for %s from %s with -32000: the origin is not allowed for the module %s", method,
                  origin_text, module);
          send_error (core, id, SLIM_BRIDGE_PROTOCOL_ERROR_ORIGIN_NOT_ALLOWED, error);
          return;
        }
    }
  handler = sb_is_reserved_name (method) ? NULL : g_hash_table_lookup (core->handlers, method);
  if (handler == NULL)
    {
      char *error = g_strdup_printf ("Method not found: %s", method);

      send_error (core, id, SLIM_BRIDGE_PROTOCOL_ERROR_METHOD_NOT_FOUND, error);
      g_free (error);
      return;
    }
  dispatch (core, id, method, handler, params, text, origin);
}

static void
process_event (SbCore           *core,
               const SbJsonNode *message,
               gboolean          has_other_kinds)
{
  const SbJsonNode *name = sb_json_object_get (message, "event");

  if (has_other_kinds || sb_json_object_has (message, "id") || !is_name (name))
    {
      report (core, SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE, "Dropped an invalid event");
      return;
    }
  /* slimbridge.ready is never sent to the native side: dropped as an event
   * with no listener (spec section 13.3). */
  if (strcmp (name->string, "slimbridge.ready") == 0)
    return;
  if (core->page->version == 0)
    {
      report (core, SLIM_BRIDGE_DIAGNOSTIC_RECEIVED_BEFORE_HANDSHAKE,
              "Dropped the event %s: the handshake is not complete", name->string);
      return;
    }
  /* As with a request: it confirms the page (spec section 13.4). */
  if (!sb_is_reserved_name (name->string))
    confirm (core);
  /* There are no native event listeners: dropped silently (spec section 6). */
}

static void
process_response (SbCore           *core,
                  const SbJsonNode *message,
                  const SbJsonNode *error,
                  const char       *text)
{
  const SbJsonNode *id_node = sb_json_object_get (message, "id");
  const SbJsonNode *result = sb_json_object_get (message, "result");
  const SbJsonNode *error_node = sb_json_object_get (message, "error");
  const char       *error_text = NULL;
  const SbJsonNode *code_node = NULL;
  const char       *error_message = NULL;
  gint32            code = 0;
  PendingCall      *call;

  if (!is_id (id_node))
    {
      report (core, SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE, "Dropped a response without a valid id");
      return;
    }
  if ((result != NULL) == (error_node != NULL))
    {
      report (core, SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE, "Dropped a response with both result and error");
      return;
    }
  /* The error object must carry an integer code and a string message (spec
   * section 9.1); one that does not matches no kind. */
  if (error_node != NULL)
    {
      error_text = text + error_node->start;
      code_node = sb_json_object_get (error, "code");
      error_message = string_of (sb_json_object_get (error, "message"));
      if (error->type != SB_JSON_OBJECT || code_node == NULL || code_node->type != SB_JSON_NUMBER || !sb_json_number_to_int32 (error_text + code_node->start, code_node->end - code_node->start, &code) || error_message == NULL)
        {
          report (core, SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE, "Dropped a response with an invalid error object");
          return;
        }
    }
  /* The answer to a ping. Only the latest one counts: an older answer, or
   * one from before the page was confirmed, is dropped silently. */
  if (g_str_has_prefix (id_node->string, PING_ID_PREFIX))
    {
      if (is_awaited_ping (core, id_node->string))
        ping_answered (core, code);
      return;
    }
  call = g_hash_table_lookup (core->page->outstanding, id_node->string);
  if (call == NULL)
    {
      /* A late response to a call that timed out or was cancelled, or one
       * the page made on its own (spec section 9.3). */
      report (core, SLIM_BRIDGE_DIAGNOSTIC_UNKNOWN_RESPONSE,
              "Dropped a response that matches no outstanding request: %s", id_node->string);
      return;
    }
  g_hash_table_steal (core->page->outstanding, id_node->string);
  /* The cancellation or the deadline may have come first, with its
   * settlement still waiting for the main context. */
  if (cancelled (call))
    {
      settle_error (call, cancelled_error (), NULL);
    }
  else if (expired (call))
    {
      settle_error (call, timeout_error (call), NULL);
    }
  else if (result != NULL)
    {
      settle_result (call, g_strndup (text + result->start, result->end - result->start));
    }
  else
    {
      const SbJsonNode *data = sb_json_object_get (error, "data");
      char             *valid_message = g_utf8_make_valid (error_message, -1);
      char             *error_data = data != NULL ? g_strndup (error_text + data->start, data->end - data->start) : NULL;

      settle_error (call, protocol_error (code, valid_message), error_data);
      g_free (valid_message);
    }
}

/* What a job is for */

static const char *
job_text (const Job *job,
          gsize     *len)
{
  const char *text = g_bytes_get_data (job->text, len);

  /* An empty GBytes has no data. */
  return text != NULL ? text : "";
}

/* Reads the message of @job. It runs on the worker, so it uses no state of
 * the core. The nested values the core needs are read here too: a page of
 * any origin may send a hello with a list of versions, or an error object,
 * as long as the size limit allows. */
static void
parse_job (Job *job)
{
  gsize             len;
  const char       *text = job_text (job, &len);
  const SbJsonNode *method;
  const SbJsonNode *params;
  const SbJsonNode *error;

  job->message = sb_json_parse (text, len, SB_JSON_MAX_DEPTH, MESSAGE_LEVELS, &job->problem, NULL);
  if (job->problem != SB_JSON_ERROR_NONE || job->message->type != SB_JSON_OBJECT)
    return;
  method = sb_json_object_get (job->message, "method");
  if (method != NULL)
    {
      params = sb_json_object_get (job->message, "params");
      if (params != NULL && g_strcmp0 (string_of (method), HELLO_METHOD) == 0)
        {
          /* params (1), versions (2), its elements (3). */
          SbJsonNode *members = reparse (params, text, 3);

          job->offered = offered_versions (members, text + params->start);
          sb_json_node_free (members);
        }
      return;
    }
  /* The error object (1) and its members (2). */
  error = sb_json_object_get (job->message, "error");
  if (error != NULL)
    job->error = reparse (error, text, 2);
}

/* Applies the rows of spec section 11, in order, to one message. */
static void
handle_message (SbCore *core,
                Job    *job)
{
  const SbJsonNode *message = job->message;
  const char       *text = job_text (job, NULL);
  gboolean          has_event, has_response;

  switch (job->problem)
    {
    case SB_JSON_ERROR_NONE:
      break;
    case SB_JSON_ERROR_SYNTAX:
      report (core, SLIM_BRIDGE_DIAGNOSTIC_PARSE_ERROR, "Dropped a message that is not valid JSON (-32700)");
      return;
    case SB_JSON_ERROR_DUPLICATE_MEMBER:
      report (core, SLIM_BRIDGE_DIAGNOSTIC_DUPLICATE_MEMBER, "Dropped a message with a duplicate member name");
      return;
    case SB_JSON_ERROR_TOO_DEEP:
    default:
      /* Dropped like an oversized message; not a parse error (spec section 10). */
      report (core, SLIM_BRIDGE_DIAGNOSTIC_TOO_DEEP, "Dropped a message nested deeper than %d levels",
              SB_JSON_MAX_DEPTH);
      return;
    }
  if (message->type != SB_JSON_OBJECT)
    {
      report (core, SLIM_BRIDGE_DIAGNOSTIC_NOT_AN_OBJECT, "Dropped a message whose top-level value is not an object");
      return;
    }

  has_event = sb_json_object_has (message, "event");
  has_response = sb_json_object_has (message, "result") || sb_json_object_has (message, "error");
  if (sb_json_object_has (message, "method"))
    process_request (core, message, has_event || has_response, job->offered, text, job->origin);
  else if (has_event)
    process_event (core, message, has_response);
  else if (has_response)
    process_response (core, message, job->error, text);
  else
    report (core, SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE, "Dropped a message that matches no kind");
}

/* Jobs: a message goes through parse_job() and handle_job(), in place or
 * through the worker and back. */

static Job *
job_new (SbCore     *core,
         GBytes     *text,
         const char *origin)
{
  Job *job = g_new0 (Job, 1);

  job->core = sb_core_ref (core);
  job->backlog = core->page->backlog;
  g_atomic_ref_count_inc (&job->backlog->ref_count);
  if (text != NULL)
    job->text = g_bytes_ref (text);
  job->origin = g_strdup (origin);
  return job;
}

/* May run on the worker. The reference to the core can then be the last one,
 * as an invocation's can: the core was detached, so nothing of the app is
 * left in it. */
static void
job_free (Job *job)
{
  g_clear_pointer (&job->message, sb_json_node_free);
  g_clear_pointer (&job->error, sb_json_node_free);
  g_clear_pointer (&job->offered, g_array_unref);
  g_clear_pointer (&job->text, g_bytes_unref);
  g_free (job->origin);
  backlog_unref (job->backlog);
  sb_core_unref (job->core);
  g_free (job);
}

static void
handle_job (Job *job)
{
  SbCore  *core = job->core;
  Backlog *backlog = job->backlog;
  GObject *owner;

  /* When the page went away, or the bridge was detached, while the message
   * waited, it belongs to no page any more. */
  if (g_atomic_int_get (&backlog->discarded))
    return;
  /* A handler may release the bridge while it runs. */
  owner = core->owner != NULL ? g_object_ref (core->owner) : NULL;
  if (job->text == NULL)
    {
      run_waiting_step (core, job->step);
    }
  else
    {
      /* It counts until it is handled: a callback that runs a nested loop can
       * let more messages in meanwhile. */
      handle_message (core, job);
      backlog->count--;
      backlog->bytes -= g_bytes_get_size (job->text);
      check_again_after_drop (core, backlog);
    }
  g_clear_object (&owner);
}

static gboolean
on_job_parsed (gpointer data)
{
  Job     *job = data;
  Backlog *backlog = job->backlog;
  GSource *source = g_main_current_source ();
  gboolean listed;

  g_mutex_lock (&backlog->mutex);
  listed = g_queue_remove (&backlog->sources, source);
  g_mutex_unlock (&backlog->mutex);
  /* The context still holds the source while it runs. */
  if (listed)
    g_source_unref (source);
  handle_job (job);
  return G_SOURCE_REMOVE;
}

/* The source of @data is gone, after it ran or without. It runs on the
 * context's thread, once for each job that got a source. */
static void
on_job_done (gpointer data)
{
  Job *job = data;

  /* A parsed message can take a while to free, so the worker does it. */
  job->handled = TRUE;
  if (job->core->worker != NULL)
    sb_worker_push (job->core->worker, job);
  else
    job_free (job);
}

/* Runs on the worker. */
static void
work_on_job (gpointer data,
             gpointer user_data)
{
  Job     *job = data;
  Backlog *backlog = job->backlog;
  GSource *source;

  if (job->handled || g_atomic_int_get (&backlog->discarded))
    {
      job_free (job);
      return;
    }
  if (job->text != NULL)
    parse_job (job);
  /* The context runs sources of one priority in the order they were
   * attached, which keeps the messages in order. */
  g_mutex_lock (&backlog->mutex);
  if (g_atomic_int_get (&backlog->discarded))
    {
      g_mutex_unlock (&backlog->mutex);
      job_free (job);
      return;
    }
  source = g_idle_source_new ();
  g_source_set_priority (source, G_PRIORITY_DEFAULT);
  g_source_set_callback (source, on_job_parsed, job, on_job_done);
  g_queue_push_tail (&backlog->sources, source);
  g_source_attach (source, job->core->context);
  g_mutex_unlock (&backlog->mutex);
}

void
sb_core_start_worker (SbCore *core)
{
  if (core->worker == NULL && !core->detached)
    core->worker = sb_worker_new (work_on_job, NULL);
}

void
sb_core_send_ready (SbCore *core)
{
  Backlog *backlog = core->page->backlog;

  /* One signal is enough for the page, however often it is asked for. */
  if (backlog->waiting_step != 0)
    {
      backlog->ready_waiting = TRUE;
      return;
    }
  /* Without a worker nothing waits, except a message that is being handled. */
  if (backlog->count == 0 || core->worker == NULL)
    {
      send_ready_now (core);
      return;
    }
  backlog->ready_waiting = TRUE;
  after_waiting_messages (core);
}

/* Runs the waiting step once the messages received so far are handled. A
 * newer step replaces one that still waits, so that the page gets one ready
 * signal, behind everything that either of them waits for. */
static void
after_waiting_messages (SbCore *core)
{
  Backlog *backlog = core->page->backlog;
  Job     *job;

  backlog->waiting_step = ++backlog->last_step;
  if (core->worker == NULL)
    {
      run_waiting_step (core, backlog->waiting_step);
      return;
    }
  job = job_new (core, NULL, NULL);
  job->step = backlog->waiting_step;
  sb_worker_push (core->worker, job);
}

void
sb_core_receive_bytes (SbCore     *core,
                       GBytes     *text,
                       const char *origin)
{
  Backlog *backlog = core->page->backlog;
  gsize    len;
  Job     *job;

  if (core->detached)
    return;
  if (text == NULL)
    {
      report (core, SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE, "Dropped a message that is not a string");
      return;
    }
  /* The size limit comes before parsing (spec section 10.2). */
  len = g_bytes_get_size (text);
  if (len > core->max_message_size)
    {
      report (core, SLIM_BRIDGE_DIAGNOSTIC_MESSAGE_TOO_LARGE,
              "Dropped a message of %" G_GSIZE_FORMAT " bytes; the limit is %u", len, core->max_message_size);
      return;
    }
  if (backlog->bytes + len > core->backlog_size_limit || backlog->count >= core->backlog_count_limit)
    {
      backlog->dropped_message = TRUE;
      report (core, SLIM_BRIDGE_DIAGNOSTIC_PARSE_QUEUE_FULL,
              "Dropped a message of %" G_GSIZE_FORMAT " bytes: %u messages of %" G_GSIZE_FORMAT " bytes already wait to be handled",
              len, backlog->count, backlog->bytes);
      return;
    }
  job = job_new (core, text, origin != NULL ? origin : "null");
  backlog->count++;
  backlog->bytes += len;
  if (core->worker != NULL)
    {
      sb_worker_push (core->worker, job);
      return;
    }
  parse_job (job);
  handle_job (job);
  job_free (job);
}

void
sb_core_receive (SbCore     *core,
                 const char *text,
                 gsize       len,
                 const char *origin)
{
  GBytes *bytes = text != NULL ? g_bytes_new (text, len) : NULL;

  sb_core_receive_bytes (core, bytes, origin);
  g_clear_pointer (&bytes, g_bytes_unref);
}

/* Registration */

static gboolean
check_name (const char *name,
            const char *what,
            GError    **error)
{
  if (name == NULL || !sb_is_valid_name (name, strlen (name)))
    {
      g_set_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_NAME, "Not a valid %s name: %s", what,
                   name != NULL ? name : "(null)");
      return FALSE;
    }
  if (sb_is_reserved_name (name))
    {
      g_set_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_RESERVED_NAME, "The slimbridge module is reserved: %s",
                   name);
      return FALSE;
    }
  return TRUE;
}

gboolean
sb_core_register (SbCore                 *core,
                  const char             *method,
                  SlimBridgeMethodHandler func,
                  gpointer                user_data,
                  GDestroyNotify          destroy,
                  GError                **error)
{
  Handler *handler;

  if (!check_name (method, "method", error))
    return FALSE;
  if (g_hash_table_contains (core->handlers, method))
    {
      g_set_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_ALREADY_REGISTERED,
                   "A handler is already registered for %s", method);
      return FALSE;
    }
  handler = g_new0 (Handler, 1);
  handler->func = func;
  handler->user_data = user_data;
  handler->destroy = destroy;
  /* The table's reference; a dispatch adds one while the handler runs. */
  g_atomic_ref_count_init (&handler->ref_count);
  g_hash_table_insert (core->handlers, g_strdup (method), handler);
  return TRUE;
}

gboolean
sb_core_unregister (SbCore     *core,
                    const char *method)
{
  return method != NULL && g_hash_table_remove (core->handlers, method);
}

/* Origin allowlists */

static gboolean
check_module (const char *module,
              GError    **error)
{
  if (!sb_is_valid_module_name (module))
    {
      g_set_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_MODULE, "Not a valid module name: %s",
                   module != NULL ? module : "(null)");
      return FALSE;
    }
  if (strcmp (module, "slimbridge") == 0)
    {
      g_set_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_RESERVED_NAME, "The slimbridge module is reserved: %s",
                   module);
      return FALSE;
    }
  return TRUE;
}

gboolean
sb_core_set_allowed_origins (SbCore            *core,
                             const char        *module,
                             const char *const *origins,
                             GError           **error)
{
  SbOriginRule *rule;

  if (!check_module (module, error))
    return FALSE;
  rule = sb_origin_rule_new (origins, error);
  if (rule == NULL)
    return FALSE;
  g_hash_table_insert (core->allowed_origins, g_strdup (module), rule);
  return TRUE;
}

gboolean
sb_core_allow_any_origin (SbCore     *core,
                          const char *module,
                          GError    **error)
{
  if (!check_module (module, error))
    return FALSE;
  g_hash_table_insert (core->allowed_origins, g_strdup (module), sb_origin_rule_new_any ());
  return TRUE;
}

gboolean
sb_core_remove_allowed_origins (SbCore     *core,
                                const char *module)
{
  return module != NULL && g_hash_table_remove (core->allowed_origins, module);
}

gboolean
sb_core_set_delivery_allowed_origins (SbCore            *core,
                                      const char *const *origins,
                                      GError           **error)
{
  SbOriginRule *rule = sb_origin_rule_new (origins, error);

  if (rule == NULL)
    return FALSE;
  sb_origin_rule_free (core->delivery);
  core->delivery = rule;
  return TRUE;
}

void
sb_core_allow_delivery_to_any_origin (SbCore *core)
{
  sb_origin_rule_free (core->delivery);
  core->delivery = sb_origin_rule_new_any ();
}

void
sb_core_remove_delivery_allowed_origins (SbCore *core)
{
  g_clear_pointer (&core->delivery, sb_origin_rule_free);
}

void
sb_core_set_page_origin (SbCore     *core,
                         const char *origin)
{
  g_free (core->page->origin);
  core->page->origin = sb_origin_normalize (origin);
}

/* Validates an application JSON text that goes into a message at one level
 * below the top. Returns FALSE with @error set: SLIM_BRIDGE_ERROR_INVALID_JSON
 * for text that is not valid JSON, or -32003 for text over the depth limit.
 * With @object, the text must be a JSON object. */
static gboolean
check_payload (SbCore     *core,
               const char *json,
               gboolean    object,
               const char *what,
               gboolean   *too_deep,
               GError    **error)
{
  gsize       len = strlen (json);
  SbJsonError problem;
  char       *message = NULL;
  SbJsonNode *root;

  *too_deep = FALSE;
  /* Over the size limit on its own: no need to read it. */
  if (len > core->max_message_size)
    return TRUE;
  root = sb_json_parse (json, len, SB_JSON_MAX_DEPTH - 1, object ? 1 : 0, &problem, &message);
  if (problem == SB_JSON_ERROR_TOO_DEEP)
    {
      *too_deep = TRUE;
      g_set_error (error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_MESSAGE_TOO_LARGE,
                   "Message too large: the %s nests deeper than %d levels", what, SB_JSON_MAX_DEPTH);
      g_free (message);
      return FALSE;
    }
  if (problem != SB_JSON_ERROR_NONE)
    {
      g_set_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_JSON, "The %s is not valid JSON: %s", what,
                   message);
      g_free (message);
      return FALSE;
    }
  g_free (message);
  if (object && root->type != SB_JSON_OBJECT)
    {
      sb_json_node_free (root);
      g_set_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_ARGUMENT,
                   "Invalid params: params must be a JSON object (spec section 4)");
      return FALSE;
    }
  sb_json_node_free (root);
  return TRUE;
}

gboolean
sb_core_emit (SbCore     *core,
              const char *event,
              const char *data_json,
              GError    **error)
{
  GString *out;
  gboolean too_deep;
  GError  *local_error = NULL;

  if (!check_name (event, "event", error))
    return FALSE;
  if (data_json != NULL && !check_payload (core, data_json, FALSE, "event", &too_deep, &local_error))
    {
      if (too_deep)
        report (core, SLIM_BRIDGE_DIAGNOSTIC_EVENT_TOO_LARGE, "Did not send the event %s: it nests deeper than %d levels",
                event, SB_JSON_MAX_DEPTH);
      g_propagate_error (error, local_error);
      return FALSE;
    }
  /* A detached bridge sends nothing; an intentional detach is not a protocol
   * problem, so the event is dropped without a diagnostic. */
  if (core->detached)
    return TRUE;
  out = g_string_new ("{\"event\":");
  sb_json_append_quoted (out, event, strlen (event));
  if (data_json != NULL)
    {
      g_string_append (out, ",\"data\":");
      g_string_append (out, data_json);
    }
  g_string_append_c (out, '}');
  if (out->len > core->max_message_size)
    {
      report (core, SLIM_BRIDGE_DIAGNOSTIC_EVENT_TOO_LARGE, "Did not send the event %s: it exceeds %u bytes", event,
              core->max_message_size);
      g_set_error (error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_MESSAGE_TOO_LARGE,
                   "Message too large: the event exceeds %u bytes", core->max_message_size);
      g_string_free (out, TRUE);
      return FALSE;
    }
  if (core->page->connection == CONNECTION_FAILED)
    {
      report_unconnected_drop (core, event);
      g_string_free (out, TRUE);
    }
  else if (sends_immediately (core))
    {
      if (delivery_allowed (core))
        send_string (core, out);
      else
        refuse_event (core, event);
      g_string_free (out, TRUE);
    }
  else
    {
      if (core->page->queued_bytes + out->len > core->queue_size_limit)
        {
          if (!core->reporting_queue_overflow)
            {
              core->reporting_queue_overflow = TRUE;
              report (core, SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED,
                      "Dropped the event %s: the pre-handshake queue is full", event);
              core->reporting_queue_overflow = FALSE;
            }
          g_string_free (out, TRUE);
          return TRUE;
        }
      Queued *queued = g_new0 (Queued, 1);

      queued->event = g_strdup (event);
      queued->len = out->len;
      queued->text = g_string_free (out, FALSE);
      core->page->queued_bytes += queued->len;
      g_queue_push_tail (core->page->queue, queued);
    }
  return TRUE;
}

void
sb_core_call (SbCore             *core,
              const char         *method,
              const char         *params_json,
              gint                timeout_ms,
              GCancellable       *cancellable,
              GAsyncReadyCallback callback,
              gpointer            user_data)
{
  GTask       *task = g_task_new (core->owner, NULL, callback, user_data);
  GError      *error = NULL;
  gboolean     too_deep;
  PendingCall *call;
  GString     *out;
  gint         effective = timeout_ms == -1 ? SB_DEFAULT_TIMEOUT_MS : timeout_ms;

  g_task_set_source_tag (task, sb_core_call);
  if (!check_name (method, "method", &error) || (params_json != NULL && !check_payload (core, params_json, TRUE, "request", &too_deep, &error)))
    {
      g_task_return_error (task, error);
      g_object_unref (task);
      return;
    }
  if (effective < 0)
    {
      g_task_return_new_error (task, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_ARGUMENT,
                               "The timeout must be -1 (the default), 0 (none), or a positive number of milliseconds");
      g_object_unref (task);
      return;
    }
  /* A detached bridge sends nothing, so a request could never be answered. */
  if (core->detached)
    {
      g_task_return_error (task, not_connected ("the bridge was detached"));
      g_object_unref (task);
      return;
    }

  /* The id and the size check happen when the call is made, before the
   * request is queued (spec sections 7, 10.1). */
  call = g_new0 (PendingCall, 1);
  call->id = g_strdup_printf (SB_REQUEST_ID_PREFIX "%" G_GUINT64_FORMAT, ++core->next_request);
  out = g_string_new ("{\"id\":");
  sb_json_append_quoted (out, call->id, strlen (call->id));
  g_string_append (out, ",\"method\":");
  sb_json_append_quoted (out, method, strlen (method));
  if (params_json != NULL)
    {
      g_string_append (out, ",\"params\":");
      g_string_append (out, params_json);
    }
  g_string_append_c (out, '}');
  call->task = task;
  if (out->len > core->max_message_size)
    {
      g_string_free (out, TRUE);
      settle_error (call, g_error_new (SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_MESSAGE_TOO_LARGE, "Message too large: the request exceeds %u bytes", core->max_message_size),
                    NULL);
      return;
    }
  call->len = out->len;
  call->text = g_string_free (out, FALSE);
  call->generation = core->generation;
  call->timeout_ms = effective;
  /* Nothing waits for a page that did not turn out to be connected. */
  if (core->page->connection == CONNECTION_FAILED)
    {
      if (cancellable != NULL && g_cancellable_is_cancelled (cancellable))
        settle_error (call, cancelled_error (), NULL);
      else
        settle_error (call, not_connected ("the page is not connected"), NULL);
      return;
    }
  /* The queue bound (spec section 13.6): a call that would join the queue but
   * does not fit is rejected with -32004, before any timeout task or queue
   * entry is created for it. A call the caller already cancelled fails with
   * -32002 instead, as the check below gives it: the bound must not turn the
   * caller's own cancellation into a connection failure (spec section 9.3). */
  if (!sends_immediately (core) && core->page->queued_bytes + call->len > core->queue_size_limit)
    {
      if (cancellable != NULL && g_cancellable_is_cancelled (cancellable))
        {
          settle_error (call, cancelled_error (), NULL);
          return;
        }
      settle_error (call, not_connected ("the pre-handshake queue is full"), NULL);
      return;
    }
  if (effective > 0)
    {
      call->deadline = g_get_monotonic_time () + (gint64) effective * 1000;
      call->timer = g_timeout_source_new ((guint) effective);
      g_source_set_callback (call->timer, on_call_timeout, call_ref_new (core, call), call_ref_free);
      g_source_attach (call->timer, core->context);
    }
  if (cancellable != NULL)
    {
      call->cancellable = g_object_ref (cancellable);
      if (g_cancellable_is_cancelled (cancellable))
        {
          /* Cancelled before it was made: never sent (spec section 9.3). */
          settle_error (call, cancelled_error (), NULL);
          return;
        }
      call->cancel_handler = g_cancellable_connect (cancellable, G_CALLBACK (on_call_cancelled),
                                                    call_ref_new (core, call), call_ref_free);
    }

  if (sends_immediately (core))
    {
      if (!delivery_allowed (core))
        {
          refuse_call (core, call, method);
          return;
        }
      g_hash_table_insert (core->page->outstanding, call->id, call);
      send_text (core, call->text, call->len, call->id);
    }
  else
    {
      Queued *queued = g_new0 (Queued, 1);

      queued->call = call;
      queued->event = g_strdup (method);
      queued->len = call->len;
      core->page->queued_bytes += queued->len;
      g_queue_push_tail (core->page->queue, queued);
    }
}

char *
sb_core_call_finish (SbCore       *core,
                     GAsyncResult *result,
                     char        **error_data,
                     GError      **error)
{
  GTask  *task = G_TASK (result);
  GError *local_error = NULL;
  char   *value;

  if (error_data != NULL)
    *error_data = NULL;
  value = g_task_propagate_pointer (task, &local_error);
  if (local_error != NULL)
    {
      if (error_data != NULL)
        *error_data = g_strdup (g_task_get_task_data (task));
      g_propagate_error (error, local_error);
      return NULL;
    }
  return value;
}
