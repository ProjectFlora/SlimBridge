/*
 * SlimBridgeBridge: connects the protocol core to a WebKitWebView.
 *
 * The transport is a relay in an isolated script world (see
 * resources/relay.js and resources/facade.js): the script message handler
 * exists only in that world, the relay posts each message with the origin
 * and a per-document token, and the native side delivers into that world
 * with the token it expects.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-conformance.h"
#include "sb-core.h"
#include "sb-webkit-compat.h"

#include <string.h>

/* The script world of the relay and the name of its message handler. */
#define SB_WORLD "slimbridge"
#define SB_HANDLER "slimbridge"
#define SB_RESOURCE_PATH "/net/project-flora/slimbridge/"

/* How many suspended pages keep their handshake for a return from the
 * back/forward cache. */
#define SB_MAX_SUSPENDED 16

/* Bounds on what waits while a document's token is checked: documents, and
 * messages per document. */
#define SB_MAX_UNVERIFIED 8
#define SB_MAX_HELD_MESSAGES 64

/* The minimum WebKitGTK release (decided in #48). */
#define SB_MIN_MAJOR 2
#define SB_MIN_MINOR 52

typedef enum
{
  STATE_NEW,
  STATE_ATTACHED,
  STATE_DETACHED,
} State;

typedef struct
{
  char *token;
  gint  version;
} SuspendedPage;

struct _SlimBridgeBridge
{
  GObject                   parent_instance;
  guint                     max_message_size;
  gboolean                  injects_shim;
  SbCore                   *core;
  State                     state;
  WebKitWebView            *web_view; /* weak */
  WebKitUserContentManager *manager;
  GPtrArray                *scripts; /* WebKitUserScript * */
  gulong                    message_handler;
  gulong                    load_handler;
  /* The token of the current page's document, from its relay; NULL until
   * the relay's presence notice arrives. */
  char *token;
  /* Whether a main-frame document has committed since the attach. */
  gboolean committed;
  GQueue   suspended; /* SuspendedPage *, newest first */
  /* Tokens announced on the user content manager, which other web views
   * may share, and not yet confirmed to be the attached view's: token ->
   * GPtrArray of HeldMessage, the messages that arrived meanwhile. */
  GHashTable   *unverified;
  GCancellable *deliveries;
  /* The conformance ready hold (test only, see
   * sb_bridge_hold_ready_for_conformance): while it is held,
   * page messages are dropped unprocessed and no slimbridge.ready goes
   * out; ready_requested remembers a release that arrived before the
   * page's token was adopted. */
  gboolean ready_held;
  gboolean ready_requested;
};

typedef struct
{
  GBytes *text; /* NULL when the message was not a string */
  char   *origin;
} HeldMessage;

static void
held_message_free (gpointer data)
{
  HeldMessage *held = data;

  g_clear_pointer (&held->text, g_bytes_unref);
  g_free (held->origin);
  g_free (held);
}

enum
{
  PROP_0,
  PROP_MAX_MESSAGE_SIZE,
  PROP_INJECTS_SHIM,
  N_PROPS,
};

enum
{
  SIGNAL_DIAGNOSTIC,
  N_SIGNALS,
};

static GParamSpec *properties[N_PROPS];
static guint       signals[N_SIGNALS];

G_DEFINE_TYPE (SlimBridgeBridge, slim_bridge_bridge, G_TYPE_OBJECT)

static void
suspended_page_free (gpointer data)
{
  SuspendedPage *page = data;

  g_free (page->token);
  g_free (page);
}

/* Diagnostics */

static void
on_core_diagnostic (SlimBridgeDiagnosticKind kind,
                    const char              *message,
                    gpointer                 user_data)
{
  SlimBridgeBridge *self = user_data;

  g_signal_emit (self, signals[SIGNAL_DIAGNOSTIC], 0, kind, message);
}

static void
report (SlimBridgeBridge        *self,
        SlimBridgeDiagnosticKind kind,
        const char              *format,
        ...) G_GNUC_PRINTF (3, 4);

static void
report (SlimBridgeBridge        *self,
        SlimBridgeDiagnosticKind kind,
        const char              *format,
        ...)
{
  va_list args;
  char   *message;

  if (self->state != STATE_ATTACHED)
    return;
  va_start (args, format);
  message = g_strdup_vprintf (format, args);
  va_end (args);
  g_signal_emit (self, signals[SIGNAL_DIAGNOSTIC], 0, kind, message);
  g_free (message);
}

/* The ready signal (spec section 13.4), respecting the conformance hold
 * (test only): while the hold is armed and not yet released, nothing goes
 * out; a release that arrived before the page's token was adopted is
 * remembered in ready_requested, and the signal then goes out when the
 * token is adopted (see on_token_checked). */
static void
send_ready_maybe (SlimBridgeBridge *self)
{
  if (!self->ready_held)
    {
      sb_core_send_ready (self->core);
    }
  else if (self->ready_requested)
    {
      self->ready_held = FALSE;
      self->ready_requested = FALSE;
      sb_core_send_ready (self->core);
    }
}

/* Delivery (native to JS) */

typedef struct
{
  SbCore  *core;
  char    *call_id;
  guint    generation;
  gboolean ready;
} Delivery;

static void
delivery_free (Delivery *delivery)
{
  sb_core_unref (delivery->core);
  g_free (delivery->call_id);
  g_free (delivery);
}

static void
on_delivered (GObject      *source,
              GAsyncResult *result,
              gpointer      user_data)
{
  Delivery *delivery = user_data;
  GError   *error = NULL;
  JSCValue *value = webkit_web_view_call_async_javascript_function_finish (WEBKIT_WEB_VIEW (source), result, &error);
  gboolean  delivered = value != NULL && jsc_value_is_boolean (value) && jsc_value_to_boolean (value);

  /* The ready signal reaches only a document that has the relay; a failure
   * is expected for a page without it, and is not reported. */
  if (!delivered && !delivery->ready && !g_error_matches (error, G_IO_ERROR, G_IO_ERROR_CANCELLED))
    {
      const char *reason = error != NULL ? error->message : "the page is no longer the one the message was meant for";

      sb_core_delivery_failed (delivery->core, delivery->call_id, delivery->generation, reason);
    }
  g_clear_object (&value);
  g_clear_error (&error);
  delivery_free (delivery);
}

static void
on_core_send (const char *text,
              gsize       len,
              const char *call_id,
              guint       generation,
              gpointer    user_data)
{
  SlimBridgeBridge *self = user_data;
  static const char ready[] = "{\"event\":\"slimbridge.ready\"}";
  Delivery         *delivery;
  GVariantBuilder   arguments;

  if (self->state != STATE_ATTACHED || self->web_view == NULL || self->token == NULL)
    {
      /* No document to deliver to: a call fails now. */
      if (call_id != NULL)
        sb_core_delivery_failed (self->core, call_id, generation, "no page is connected");
      return;
    }
  delivery = g_new0 (Delivery, 1);
  delivery->core = sb_core_ref (self->core);
  delivery->call_id = g_strdup (call_id);
  delivery->generation = generation;
  delivery->ready = len == sizeof ready - 1 && memcmp (text, ready, len) == 0;

  /* The text and the token are arguments of a fixed function body: no
   * JavaScript source is built from data. The texts the core builds are
   * valid UTF-8 without NUL bytes. */
  g_variant_builder_init (&arguments, G_VARIANT_TYPE_VARDICT);
  g_variant_builder_add (&arguments, "{sv}", "to", g_variant_new_string (self->token));
  g_variant_builder_add (&arguments, "{sv}", "text", g_variant_new_string (text));
  webkit_web_view_call_async_javascript_function (self->web_view, "return __slimbridgeRelayDeliver(to, text);", -1,
                                                  g_variant_builder_end (&arguments), SB_WORLD, NULL,
                                                  self->deliveries, on_delivered, delivery);
}

/* Receiving (JS to native) */

/* The string value of @object's property @name, or NULL. */
static char *
string_property (JSCValue   *object,
                 const char *name)
{
  JSCValue *value = jsc_value_object_get_property (object, name);
  char     *string = NULL;

  if (value != NULL && jsc_value_is_string (value))
    string = jsc_value_to_string (value);
  g_clear_object (&value);
  return string;
}

/* The current page ends: its handshake is kept, with its token, in case it
 * comes back from the back/forward cache, and the core starts a new page. */
static void
suspend_page (SlimBridgeBridge *self)
{
  gint version = sb_core_get_version (self->core);

  if (self->token != NULL && version != 0)
    {
      SuspendedPage *page = g_new0 (SuspendedPage, 1);

      page->token = g_steal_pointer (&self->token);
      page->version = version;
      g_queue_push_head (&self->suspended, page);
      while (g_queue_get_length (&self->suspended) > SB_MAX_SUSPENDED)
        suspended_page_free (g_queue_pop_tail (&self->suspended));
    }
  g_clear_pointer (&self->token, g_free);
  sb_core_page_started (self->core);
}

/* @token is the attached view's current document, whose relay reported
 * @origin: it becomes the page. The caller sends slimbridge.ready. */
static void
adopt_token (SlimBridgeBridge *self,
             const char       *token,
             const char       *origin)
{
  if (self->token != NULL && strcmp (self->token, token) == 0)
    return;
  if (self->token != NULL)
    {
      /* A document other than the current one, without a commit in between:
       * the current page is gone. */
      suspend_page (self);
    }
  self->token = g_strdup (token);
  /* The delivery allowlist is checked against it (spec section 12.1),
   * before a restored page's queue is sent below. */
  sb_core_set_page_origin (self->core, origin != NULL ? origin : "null");
  for (GList *link = self->suspended.head; link != NULL; link = link->next)
    {
      SuspendedPage *page = link->data;

      if (strcmp (page->token, token) == 0)
        {
          gint version = page->version;

          g_queue_delete_link (&self->suspended, link);
          suspended_page_free (page);
          sb_core_restore_version (self->core, version);
          break;
        }
    }
}

static void
receive_text (SlimBridgeBridge *self,
              GBytes           *text,
              const char       *origin)
{
  if (text != NULL)
    {
      gsize       len;
      const char *data = g_bytes_get_data (text, &len);

      sb_core_receive (self->core, data != NULL ? data : "", len, origin != NULL ? origin : "null");
    }
  else
    {
      sb_core_receive (self->core, NULL, 0, origin);
    }
}

typedef struct
{
  SlimBridgeBridge *bridge;
  char             *token;
  char             *origin; /* the origin its relay reported */
} Verification;

static void
on_token_checked (GObject      *source,
                  GAsyncResult *result,
                  gpointer      user_data)
{
  Verification     *verification = user_data;
  SlimBridgeBridge *self = verification->bridge;
  JSCValue         *value = webkit_web_view_call_async_javascript_function_finish (WEBKIT_WEB_VIEW (source), result, NULL);
  char             *current = value != NULL && jsc_value_is_string (value) ? jsc_value_to_string (value) : NULL;
  GPtrArray        *held = NULL;
  char             *key = NULL;

  if (self->state == STATE_ATTACHED && g_hash_table_steal_extended (self->unverified, verification->token, (gpointer *) &key, (gpointer *) &held))
    {
      if (current != NULL && strcmp (current, verification->token) == 0)
        {
          adopt_token (self, verification->token, verification->origin);
          /* The messages that arrived meanwhile, in order. Under the
           * conformance hold they are dropped unprocessed, like every other
           * message the page sends while it is held. */
          for (guint i = 0; i < held->len && self->state == STATE_ATTACHED; i++)
            {
              HeldMessage *message = g_ptr_array_index (held, i);

              if (!self->ready_held)
                receive_text (self, message->text, message->origin);
            }
          /* The page can receive a hello now, and be sent to (spec section
           * 13.4). After the held messages: a hello among them has been
           * answered, and the connected page ignores the signal. */
          if (self->state == STATE_ATTACHED)
            send_ready_maybe (self);
        }
      else
        {
          report (self, SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT,
                  "Dropped a document that is not the attached web view's current one");
        }
      g_ptr_array_unref (held);
      g_free (key);
    }
  g_free (current);
  g_clear_object (&value);
  g_free (verification->token);
  g_free (verification->origin);
  g_object_unref (verification->bridge);
  g_free (verification);
}

/*
 * A relay announced its document: at document start, or when the document
 * returns from the back/forward cache. The handler belongs to the user
 * content manager, which other web views may share, so the token is
 * adopted only once the attached view's relay confirms it is its own.
 * @origin is the document's origin, which the relay reads in its own world.
 */
static void
on_notice (SlimBridgeBridge *self,
           const char       *token,
           const char       *origin)
{
  Verification *verification;

  if (self->token != NULL && strcmp (self->token, token) == 0)
    {
      send_ready_maybe (self);
      return;
    }
  if (g_hash_table_contains (self->unverified, token))
    return;
  if (g_hash_table_size (self->unverified) >= SB_MAX_UNVERIFIED || self->web_view == NULL)
    {
      report (self, SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT, "Dropped a document announced while too many others wait");
      return;
    }
  g_hash_table_insert (self->unverified, g_strdup (token), g_ptr_array_new_with_free_func (held_message_free));
  verification = g_new0 (Verification, 1);
  verification->bridge = g_object_ref (self);
  verification->token = g_strdup (token);
  verification->origin = g_strdup (origin);
  webkit_web_view_call_async_javascript_function (self->web_view, "return __slimbridgeRelayToken;", -1, NULL,
                                                  SB_WORLD, NULL, self->deliveries, on_token_checked, verification);
}

static void
on_script_message (WebKitUserContentManager *manager,
                   SbScriptMessage          *message,
                   gpointer                  user_data)
{
  SlimBridgeBridge *self = user_data;
  JSCValue         *value = sb_script_message_get_value (message);
  JSCValue         *text;
  char             *token;
  char             *origin;

  /* Only the relay can post to the handler, and it posts objects. */
  if (self->state != STATE_ATTACHED || value == NULL || !jsc_value_is_object (value))
    return;
  token = string_property (value, "token");
  if (token == NULL)
    return;
  origin = string_property (value, "origin");
  text = jsc_value_object_get_property (value, "text");
  g_object_ref (self);

  if (text == NULL || jsc_value_is_undefined (text))
    {
      on_notice (self, token, origin);
    }
  else
    {
      /* Read as bytes with their length: an embedded NUL must not shorten the
       * message into another, valid one. */
      GBytes    *bytes = jsc_value_is_string (text) ? jsc_value_to_string_as_bytes (text) : NULL;
      GPtrArray *held;

      if (self->token != NULL && strcmp (self->token, token) == 0)
        {
          /* Under the conformance hold (test only) the message is dropped
           * unprocessed, like Android's hold drops it: the page's first hello
           * stays unanswered until the harness releases the ready. */
          if (!self->ready_held)
            receive_text (self, bytes, origin);
        }
      else if ((held = g_hash_table_lookup (self->unverified, token)) != NULL)
        {
          /* Its document is being checked: the message waits for the result,
           * unless it is above the size limit. An oversized message is
           * dropped at once, with the report sb_core_receive gives (spec
           * section 10.2): holding it would tie up memory until the check
           * ends, for a message that is dropped either way. */
          if (bytes != NULL && g_bytes_get_size (bytes) > self->max_message_size)
            {
              report (self, SLIM_BRIDGE_DIAGNOSTIC_MESSAGE_TOO_LARGE,
                      "Dropped a message of %" G_GSIZE_FORMAT " bytes; the limit is %u", g_bytes_get_size (bytes),
                      self->max_message_size);
            }
          else if (held->len < SB_MAX_HELD_MESSAGES)
            {
              HeldMessage *held_message = g_new0 (HeldMessage, 1);

              held_message->text = bytes != NULL ? g_bytes_ref (bytes) : NULL;
              held_message->origin = g_strdup (origin);
              g_ptr_array_add (held, held_message);
            }
          else
            {
              report (self, SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT,
                      "Dropped a message from a document that is still being checked");
            }
        }
      else
        {
          /* From a document that is not the current page's: the page it
           * belonged to is gone, or it is in another web view. */
          report (self, SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT,
                  "Dropped a message from a document that is not the current page");
        }
      g_clear_pointer (&bytes, g_bytes_unref);
    }

  g_object_unref (self);
  g_clear_object (&text);
  g_free (token);
  g_free (origin);
}

static void
on_load_changed (WebKitWebView  *web_view,
                 WebKitLoadEvent load_event,
                 gpointer        user_data)
{
  SlimBridgeBridge *self = user_data;

  /* A new main-frame document begins: a new JavaScript context, and a new
   * handshake (spec section 13.4). The commit is reported before the new
   * document's scripts run, so its relay's notice meets the fresh state.
   * The first commit after the attach ends no page: what the app queued
   * before it (for example right after starting the first load) stays
   * queued for that document. Every later commit ends the page of the
   * document before it, whether or not that document announced itself. */
  if (load_event != WEBKIT_LOAD_COMMITTED || self->state != STATE_ATTACHED)
    return;
  /* Ending the page reports what it drops, and the app may release the
   * bridge from that diagnostic: keep it alive until the last access. */
  g_object_ref (self);
  if (self->committed)
    suspend_page (self);
  self->committed = TRUE;
  g_object_unref (self);
}

/* Attach and detach */

static WebKitUserScript *
load_script (const char *name,
             const char *world,
             GError    **error)
{
  char             *path = g_strconcat (SB_RESOURCE_PATH, name, NULL);
  GBytes           *bytes = g_resources_lookup_data (path, G_RESOURCE_LOOKUP_FLAGS_NONE, error);
  WebKitUserScript *script = NULL;

  g_free (path);
  if (bytes == NULL)
    return NULL;
  /* Resource data is always NUL-terminated. */
  if (world != NULL)
    script = webkit_user_script_new_for_world (g_bytes_get_data (bytes, NULL), WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                               WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, world, NULL, NULL);
  else
    script = webkit_user_script_new (g_bytes_get_data (bytes, NULL), WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                     WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, NULL, NULL);
  g_bytes_unref (bytes);
  return script;
}

static void
on_web_view_gone (gpointer data,
                  GObject *where_the_object_was)
{
  SlimBridgeBridge *self = data;

  self->web_view = NULL;
  slim_bridge_bridge_detach (self);
}

static void
remove_from_web_view (SlimBridgeBridge *self)
{
  if (self->manager != NULL)
    {
      g_clear_signal_handler (&self->message_handler, self->manager);
      sb_unregister_script_message_handler (self->manager, SB_HANDLER, SB_WORLD);
      for (guint i = 0; i < self->scripts->len; i++)
        webkit_user_content_manager_remove_script (self->manager, g_ptr_array_index (self->scripts, i));
      g_clear_object (&self->manager);
    }
  g_ptr_array_set_size (self->scripts, 0);
  if (self->web_view != NULL)
    {
      g_clear_signal_handler (&self->load_handler, self->web_view);
      g_object_weak_unref (G_OBJECT (self->web_view), on_web_view_gone, self);
      self->web_view = NULL;
    }
}

/**
 * slim_bridge_bridge_attach:
 * @bridge: a #SlimBridgeBridge
 * @web_view: the web view to serve
 * @error: return location for a #GError
 *
 * Attaches the bridge to @web_view: registers its script message handler in
 * the isolated script world `slimbridge`, and adds its scripts (the relay,
 * the facade, and, unless #SlimBridgeBridge:injects-shim is %FALSE, the
 * shim) to the web view's user content manager, for the top frame, at
 * document start. Pages that load afterwards run the handshake; a page that
 * has already loaded does not get the scripts: attach before loading, or
 * reload.
 *
 * The bridge serves @web_view only. When other web views share its user
 * content manager (for example views created with a related view), they
 * get the scripts too, but the bridge checks that each document belongs to
 * @web_view before it answers, and drops the others' messages
 * (%SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT): their pages stay unconnected.
 *
 * Fails with %SLIM_BRIDGE_ERROR_NOT_SUPPORTED when WebKitGTK is older than
 * 2.52 (see slim_bridge_is_supported()), and with
 * %SLIM_BRIDGE_ERROR_INVALID_STATE when the bridge was attached before, or
 * when another bridge serves a web view with the same user content manager.
 * Nothing is attached then.
 *
 * Returns: whether the bridge is attached.
 */
gboolean
slim_bridge_bridge_attach (SlimBridgeBridge *bridge,
                           WebKitWebView    *web_view,
                           GError          **error)
{
  const char *names[] = { "relay.js", "facade.js", "slimbridge.js" };
  const char *worlds[] = { SB_WORLD, NULL, NULL };

  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), FALSE);
  g_return_val_if_fail (WEBKIT_IS_WEB_VIEW (web_view), FALSE);
  g_return_val_if_fail (error == NULL || *error == NULL, FALSE);

  if (!slim_bridge_is_supported ())
    {
      g_set_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_NOT_SUPPORTED,
                   "SlimBridge needs WebKitGTK %d.%d or later; this is %u.%u.%u", SB_MIN_MAJOR, SB_MIN_MINOR,
                   webkit_get_major_version (), webkit_get_minor_version (), webkit_get_micro_version ());
      return FALSE;
    }
  if (bridge->state != STATE_NEW)
    {
      g_set_error_literal (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_STATE,
                           "A bridge is attached once; create a new bridge for another attach");
      return FALSE;
    }

  bridge->manager = g_object_ref (webkit_web_view_get_user_content_manager (web_view));
  if (!sb_register_script_message_handler (bridge->manager, SB_HANDLER, SB_WORLD))
    {
      g_clear_object (&bridge->manager);
      g_set_error_literal (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_STATE,
                           "The web view's user content manager has a SlimBridge handler already");
      return FALSE;
    }
  bridge->message_handler = g_signal_connect (bridge->manager, "script-message-received::" SB_HANDLER,
                                              G_CALLBACK (on_script_message), bridge);
  bridge->web_view = web_view;
  g_object_weak_ref (G_OBJECT (web_view), on_web_view_gone, bridge);
  bridge->load_handler = g_signal_connect (web_view, "load-changed", G_CALLBACK (on_load_changed), bridge);

  /* The facade runs before the shim, in the page's world; the relay runs in
   * its own world, and the two find each other whichever starts first. */
  for (gsize i = 0; i < G_N_ELEMENTS (names); i++)
    {
      WebKitUserScript *script;

      if (i == 2 && !bridge->injects_shim)
        break;
      script = load_script (names[i], worlds[i], error);
      if (script == NULL)
        {
          remove_from_web_view (bridge);
          return FALSE;
        }
      webkit_user_content_manager_add_script (bridge->manager, script);
      g_ptr_array_add (bridge->scripts, script);
    }
  bridge->state = STATE_ATTACHED;
  return TRUE;
}

/**
 * slim_bridge_bridge_detach:
 * @bridge: a #SlimBridgeBridge
 *
 * Detaches the bridge: removes its handler and its scripts from the web view.
 * Pages that are already loaded keep their scripts, but their messages no
 * longer reach the app. Calls still waiting are rejected with -32004, and the
 * answers of requests whose handlers still run are dropped. A detached bridge
 * cannot be attached again. Calling it twice, or before attaching, is
 * allowed.
 */
void
slim_bridge_bridge_detach (SlimBridgeBridge *bridge)
{
  g_return_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge));

  if (bridge->state == STATE_DETACHED)
    return;
  /* Rejecting the waiting calls can run the app's callbacks right here, and
   * the app may release the bridge from one: keep it, and with it the core,
   * alive until the last access, as on_load_changed does for the commit. */
  g_object_ref (bridge);
  bridge->state = STATE_DETACHED;
  g_cancellable_cancel (bridge->deliveries);
  remove_from_web_view (bridge);
  g_clear_pointer (&bridge->token, g_free);
  g_queue_clear_full (&bridge->suspended, suspended_page_free);
  g_hash_table_remove_all (bridge->unverified);
  sb_core_detach (bridge->core);
  g_object_unref (bridge);
}

void
sb_bridge_hold_ready_for_conformance (SlimBridgeBridge *bridge)
{
  g_return_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge));

  bridge->ready_held = TRUE;
  bridge->ready_requested = FALSE;
}

void
sb_bridge_send_ready_for_conformance (SlimBridgeBridge *bridge)
{
  g_return_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge));

  if (!bridge->ready_held)
    return;
  bridge->ready_requested = TRUE;
  /* Delivered now when the page's token is adopted already; when it is
   * not, the hold stays armed (held messages keep being dropped) and
   * on_token_checked delivers the ready once the token is adopted. */
  if (bridge->token != NULL)
    send_ready_maybe (bridge);
}

/* GObject */

static void
slim_bridge_bridge_constructed (GObject *object)
{
  SlimBridgeBridge *self = SLIM_BRIDGE_BRIDGE (object);

  G_OBJECT_CLASS (slim_bridge_bridge_parent_class)->constructed (object);
  self->core = sb_core_new (self->max_message_size, self, NULL, on_core_send, on_core_diagnostic, self);
}

static void
slim_bridge_bridge_dispose (GObject *object)
{
  SlimBridgeBridge *self = SLIM_BRIDGE_BRIDGE (object);

  slim_bridge_bridge_detach (self);
  G_OBJECT_CLASS (slim_bridge_bridge_parent_class)->dispose (object);
}

static void
slim_bridge_bridge_finalize (GObject *object)
{
  SlimBridgeBridge *self = SLIM_BRIDGE_BRIDGE (object);

  g_clear_pointer (&self->core, sb_core_unref);
  g_ptr_array_unref (self->scripts);
  g_hash_table_unref (self->unverified);
  g_clear_object (&self->deliveries);
  G_OBJECT_CLASS (slim_bridge_bridge_parent_class)->finalize (object);
}

static void
slim_bridge_bridge_get_property (GObject    *object,
                                 guint       prop_id,
                                 GValue     *value,
                                 GParamSpec *pspec)
{
  SlimBridgeBridge *self = SLIM_BRIDGE_BRIDGE (object);

  switch (prop_id)
    {
    case PROP_MAX_MESSAGE_SIZE:
      g_value_set_uint (value, self->max_message_size);
      break;
    case PROP_INJECTS_SHIM:
      g_value_set_boolean (value, self->injects_shim);
      break;
    default:
      G_OBJECT_WARN_INVALID_PROPERTY_ID (object, prop_id, pspec);
    }
}

static void
slim_bridge_bridge_set_property (GObject      *object,
                                 guint         prop_id,
                                 const GValue *value,
                                 GParamSpec   *pspec)
{
  SlimBridgeBridge *self = SLIM_BRIDGE_BRIDGE (object);

  switch (prop_id)
    {
    case PROP_MAX_MESSAGE_SIZE:
      self->max_message_size = g_value_get_uint (value);
      break;
    case PROP_INJECTS_SHIM:
      self->injects_shim = g_value_get_boolean (value);
      break;
    default:
      G_OBJECT_WARN_INVALID_PROPERTY_ID (object, prop_id, pspec);
    }
}

static void
slim_bridge_bridge_class_init (SlimBridgeBridgeClass *klass)
{
  GObjectClass *object_class = G_OBJECT_CLASS (klass);

  object_class->constructed = slim_bridge_bridge_constructed;
  object_class->dispose = slim_bridge_bridge_dispose;
  object_class->finalize = slim_bridge_bridge_finalize;
  object_class->get_property = slim_bridge_bridge_get_property;
  object_class->set_property = slim_bridge_bridge_set_property;

  /**
   * SlimBridgeBridge:max-message-size:
   *
   * The size limit of messages, in UTF-8 bytes: 1 MiB, the default, or more
   * (spec section 10). Both sides of a bridge should use the same limit.
   */
  properties[PROP_MAX_MESSAGE_SIZE] =
      g_param_spec_uint ("max-message-size", NULL, NULL, SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE, G_MAXINT32,
                         SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE,
                         G_PARAM_READWRITE | G_PARAM_CONSTRUCT_ONLY | G_PARAM_STATIC_STRINGS);

  /**
   * SlimBridgeBridge:injects-shim:
   *
   * Whether attaching adds the JS shim to the web view. Set it to %FALSE
   * when the page bundles the `slimbridge` package itself.
   */
  properties[PROP_INJECTS_SHIM] =
      g_param_spec_boolean ("injects-shim", NULL, NULL, TRUE,
                            G_PARAM_READWRITE | G_PARAM_CONSTRUCT_ONLY | G_PARAM_STATIC_STRINGS);

  g_object_class_install_properties (object_class, N_PROPS, properties);

  /**
   * SlimBridgeBridge::diagnostic:
   * @bridge: the bridge
   * @kind: what happened
   * @message: a description, for logs
   *
   * Reports a protocol problem (spec section 1). Nothing reported here is
   * sent to the page.
   */
  signals[SIGNAL_DIAGNOSTIC] =
      g_signal_new ("diagnostic", G_TYPE_FROM_CLASS (klass), G_SIGNAL_RUN_LAST, 0, NULL, NULL, NULL, G_TYPE_NONE, 2,
                    SLIM_BRIDGE_TYPE_DIAGNOSTIC_KIND, G_TYPE_STRING);
}

static void
slim_bridge_bridge_init (SlimBridgeBridge *self)
{
  self->max_message_size = SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE;
  self->injects_shim = TRUE;
  self->scripts = g_ptr_array_new_with_free_func ((GDestroyNotify) webkit_user_script_unref);
  g_queue_init (&self->suspended);
  self->unverified = g_hash_table_new_full (g_str_hash, g_str_equal, g_free, (GDestroyNotify) g_ptr_array_unref);
  self->deliveries = g_cancellable_new ();
}

/* Public API */

/**
 * slim_bridge_bridge_new:
 *
 * Creates a bridge with the default options. Use g_object_new() with
 * #SlimBridgeBridge:max-message-size or #SlimBridgeBridge:injects-shim for
 * others.
 *
 * Returns: (transfer full): a new bridge
 */
SlimBridgeBridge *
slim_bridge_bridge_new (void)
{
  return g_object_new (SLIM_BRIDGE_TYPE_BRIDGE, NULL);
}

/**
 * slim_bridge_bridge_get_max_message_size:
 * @bridge: a #SlimBridgeBridge
 *
 * The bridge's limit on message size, in UTF-8 bytes.
 *
 * Returns: the size limit of messages, in UTF-8 bytes
 */
guint
slim_bridge_bridge_get_max_message_size (SlimBridgeBridge *bridge)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), 0);
  return bridge->max_message_size;
}

/**
 * slim_bridge_bridge_get_injects_shim:
 * @bridge: a #SlimBridgeBridge
 *
 * Whether attaching adds the JS shim to the web view.
 *
 * Returns: whether attaching adds the JS shim
 */
gboolean
slim_bridge_bridge_get_injects_shim (SlimBridgeBridge *bridge)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), FALSE);
  return bridge->injects_shim;
}

/**
 * slim_bridge_bridge_register_method:
 * @bridge: a #SlimBridgeBridge
 * @method: a method name: `module.member`, lowerCamelCase segments, at most
 *   128 characters (spec section 8), outside the reserved `slimbridge` module
 * @handler: (scope notified) (closure user_data) (destroy destroy): the handler
 * @user_data: data for @handler
 * @destroy: (nullable): frees @user_data when the handler is removed
 * @error: return location for a #GError
 *
 * Registers the handler of @method. Requests for it reach the handler once
 * the page's handshake is complete.
 *
 * Returns: %FALSE with %SLIM_BRIDGE_ERROR_INVALID_NAME,
 *   %SLIM_BRIDGE_ERROR_RESERVED_NAME, or %SLIM_BRIDGE_ERROR_ALREADY_REGISTERED
 */
gboolean
slim_bridge_bridge_register_method (SlimBridgeBridge       *bridge,
                                    const char             *method,
                                    SlimBridgeMethodHandler handler,
                                    gpointer                user_data,
                                    GDestroyNotify          destroy,
                                    GError                **error)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), FALSE);
  g_return_val_if_fail (handler != NULL, FALSE);
  return sb_core_register (bridge->core, method, handler, user_data, destroy, error);
}

/**
 * slim_bridge_bridge_unregister_method:
 * @bridge: a #SlimBridgeBridge
 * @method: the method name
 *
 * Removes the handler of @method. Later requests for it get -32601.
 *
 * Returns: whether @method had a handler
 */
gboolean
slim_bridge_bridge_unregister_method (SlimBridgeBridge *bridge,
                                      const char       *method)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), FALSE);
  return sb_core_unregister (bridge->core, method);
}

/**
 * slim_bridge_bridge_set_allowed_origins:
 * @bridge: a #SlimBridgeBridge
 * @module: the module: the first segment of its method names, such as
 *   `camera` for `camera.takePhoto`
 * @origins: (array zero-terminated=1) (nullable): the origins that may call
 *   the module's methods, each `scheme://host` or `scheme://host:port`, such
 *   as `https://app.example`; %NULL or an empty array allows no origin
 * @error: return location for a #GError
 *
 * Replaces the origin allowlist of @module (spec section 9.2). A request
 * for one of its methods reaches its handler only when the origin of the
 * page's document is on the list; any other is answered with -32000
 * (Origin not allowed), before the method is looked up. A module without
 * an allowlist is callable from no origin.
 *
 * Entries are exact origins, without wildcards. Scheme and host are
 * compared in lowercase, the scheme's default port may be written or left
 * out, and IP addresses are compared in their URL Standard form. Opaque
 * origins (`null`) match no entry.
 *
 * Returns: %FALSE with %SLIM_BRIDGE_ERROR_INVALID_MODULE,
 *   %SLIM_BRIDGE_ERROR_RESERVED_NAME (for `slimbridge`), or
 *   %SLIM_BRIDGE_ERROR_INVALID_ORIGIN (for the first entry that is not an
 *   origin); the allowlist does not change then
 */
gboolean
slim_bridge_bridge_set_allowed_origins (SlimBridgeBridge  *bridge,
                                        const char        *module,
                                        const char *const *origins,
                                        GError           **error)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), FALSE);
  return sb_core_set_allowed_origins (bridge->core, module, origins, error);
}

/**
 * slim_bridge_bridge_allow_any_origin:
 * @bridge: a #SlimBridgeBridge
 * @module: the module
 * @error: return location for a #GError
 *
 * Lets every origin call the methods of @module, opaque origins included,
 * replacing its allowlist. Use it only for modules that are safe to expose
 * to any web content.
 *
 * Returns: %FALSE with %SLIM_BRIDGE_ERROR_INVALID_MODULE or
 *   %SLIM_BRIDGE_ERROR_RESERVED_NAME; the allowlist does not change then
 */
gboolean
slim_bridge_bridge_allow_any_origin (SlimBridgeBridge *bridge,
                                     const char       *module,
                                     GError          **error)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), FALSE);
  return sb_core_allow_any_origin (bridge->core, module, error);
}

/**
 * slim_bridge_bridge_remove_allowed_origins:
 * @bridge: a #SlimBridgeBridge
 * @module: the module
 *
 * Removes the origin allowlist of @module, so that no origin may call it.
 *
 * Returns: whether @module had one
 */
gboolean
slim_bridge_bridge_remove_allowed_origins (SlimBridgeBridge *bridge,
                                           const char       *module)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), FALSE);
  return sb_core_remove_allowed_origins (bridge->core, module);
}

/**
 * slim_bridge_bridge_set_delivery_allowed_origins:
 * @bridge: a #SlimBridgeBridge
 * @origins: (array zero-terminated=1) (nullable): the origins that events
 *   and calls are delivered to, written as for
 *   slim_bridge_bridge_set_allowed_origins(); %NULL or an empty array
 *   delivers to none
 * @error: return location for a #GError
 *
 * Replaces the delivery allowlist (spec section 12.1). Events and calls of
 * the application reach the page only while the origin of its document is
 * on the list: a refused event is dropped, a refused call fails with -32004
 * (Not connected), and both are reported
 * (%SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED). Until an allowlist
 * is set, nothing is delivered. The handshake and the answers to the page's
 * requests are not subject to it. A message queued before the handshake is
 * checked when it is sent.
 *
 * Returns: %FALSE with %SLIM_BRIDGE_ERROR_INVALID_ORIGIN for the first entry
 *   that is not an origin; the allowlist does not change then
 */
gboolean
slim_bridge_bridge_set_delivery_allowed_origins (SlimBridgeBridge  *bridge,
                                                 const char *const *origins,
                                                 GError           **error)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), FALSE);
  return sb_core_set_delivery_allowed_origins (bridge->core, origins, error);
}

/**
 * slim_bridge_bridge_allow_delivery_to_any_origin:
 * @bridge: a #SlimBridgeBridge
 *
 * Delivers events and calls to a page of any origin, opaque origins
 * included, replacing the delivery allowlist.
 */
void
slim_bridge_bridge_allow_delivery_to_any_origin (SlimBridgeBridge *bridge)
{
  g_return_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge));
  sb_core_allow_delivery_to_any_origin (bridge->core);
}

/**
 * slim_bridge_bridge_remove_delivery_allowed_origins:
 * @bridge: a #SlimBridgeBridge
 *
 * Removes the delivery allowlist, so that no event or call is delivered
 * until one is set again.
 */
void
slim_bridge_bridge_remove_delivery_allowed_origins (SlimBridgeBridge *bridge)
{
  g_return_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge));
  sb_core_remove_delivery_allowed_origins (bridge->core);
}

/**
 * slim_bridge_bridge_emit:
 * @bridge: a #SlimBridgeBridge
 * @event: an event name (spec section 8), outside the reserved module
 * @data_json: (nullable): the JSON text of the event's `data`, or %NULL for
 *   an event without data (`"null"` sends an explicit null; spec section 6)
 * @error: return location for a #GError
 *
 * Sends an event to the page. It is fire and forget: this returns when the
 * event is queued or handed to the web view. Events emitted before the
 * page's handshake completes wait, and are sent in order right after it
 * (spec section 13.6). Events emitted after a detach are dropped.
 *
 * Returns: %FALSE with %SLIM_BRIDGE_ERROR_INVALID_NAME,
 *   %SLIM_BRIDGE_ERROR_RESERVED_NAME, %SLIM_BRIDGE_ERROR_INVALID_JSON, or
 *   -32003 in %SLIM_BRIDGE_PROTOCOL_ERROR when the event is over the size or
 *   depth limit
 */
gboolean
slim_bridge_bridge_emit (SlimBridgeBridge *bridge,
                         const char       *event,
                         const char       *data_json,
                         GError          **error)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), FALSE);
  return sb_core_emit (bridge->core, event, data_json, error);
}

/**
 * slim_bridge_bridge_call:
 * @bridge: a #SlimBridgeBridge
 * @method: the name of a method the page registered
 * @params_json: (nullable): the JSON text of the `params` object, or %NULL
 *   for none
 * @timeout_ms: how long to wait for the response: -1 for the default of 30
 *   seconds, 0 for no timeout
 * @cancellable: (nullable): cancels the call (-32002)
 * @callback: called when the call is settled
 * @user_data: data for @callback
 *
 * Runs a method the page registered (spec sections 4 and 9.3). The request
 * is sent once the page's handshake is complete; its timeout runs from now.
 */
void
slim_bridge_bridge_call (SlimBridgeBridge   *bridge,
                         const char         *method,
                         const char         *params_json,
                         gint                timeout_ms,
                         GCancellable       *cancellable,
                         GAsyncReadyCallback callback,
                         gpointer            user_data)
{
  g_return_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge));
  sb_core_call (bridge->core, method, params_json, timeout_ms, cancellable, callback, user_data);
}

/**
 * slim_bridge_bridge_call_finish:
 * @bridge: a #SlimBridgeBridge
 * @result: the result passed to the callback
 * @error_data: (out) (optional) (nullable) (transfer full): the JSON text of
 *   the `data` of the page's error object, when the call failed with one
 * @error: return location for a #GError
 *
 * Finishes a call. A failure is an error in %SLIM_BRIDGE_PROTOCOL_ERROR whose
 * code is the page's error code, or -32003 (the request was over the limits),
 * -32001 (timeout), -32002 (cancelled), or -32004 (the page went away, the
 * request was not delivered, or the bridge was detached); or an error in
 * %SLIM_BRIDGE_ERROR for invalid arguments.
 *
 * Returns: (transfer full): the JSON text of the page's result, or %NULL
 */
char *
slim_bridge_bridge_call_finish (SlimBridgeBridge *bridge,
                                GAsyncResult     *result,
                                char            **error_data,
                                GError          **error)
{
  g_return_val_if_fail (SLIM_BRIDGE_IS_BRIDGE (bridge), NULL);
  g_return_val_if_fail (g_task_is_valid (result, bridge), NULL);
  return sb_core_call_finish (bridge->core, result, error_data, error);
}

/**
 * slim_bridge_is_supported:
 *
 * Whether the WebKitGTK release in use is one the bridge supports: 2.52 or
 * later. slim_bridge_bridge_attach() fails otherwise.
 *
 * Returns: whether the bridge can attach
 */
gboolean
slim_bridge_is_supported (void)
{
  guint major = webkit_get_major_version ();
  guint minor = webkit_get_minor_version ();

  return major > SB_MIN_MAJOR || (major == SB_MIN_MAJOR && minor >= SB_MIN_MINOR);
}
