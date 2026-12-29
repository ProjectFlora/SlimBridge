/*
 * The Linux platform harness of the conformance suite: runs the runner page
 * (conformance/runner/) in a real WebKitWebView, with the Linux adapter and
 * the native test API as the native side, and collects the report
 * (conformance/README.md, "How the harness reads results").
 *
 * It is the Android harness's shape (ConformanceHarness.kt), because
 * WebKitGTK shares Android's constraint: the platform channel and the page's
 * scripts only exist for a page that loads after the native side attached, so
 * an afterLoad page attaches before the load with the ready hold armed
 * (sb_bridge_hold_ready_for_conformance), and releases the hold once
 * the case transport has found the channel. A never page injects the adapter's
 * own shim and attaches nothing.
 *
 * It is built for both WebKitGTK APIs but is not a meson test: like the other
 * platforms' conformance runs, it is too long for the regular test run, and
 * the ci-conformance workflow's linux job runs it (linux/ci/run-conformance.sh).
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-webkit-compat.h"

#include "conformance-native.h"
#include "sb-conformance.h"
#include "sb-json.h"

#include <gtk/gtk.h>
#include <slimbridge/slimbridge.h>
#include <string.h>

/* The platform of the report. */
#define PLATFORM "linux"
/* The implementation name of the report. */
#define IMPLEMENTATION_NAME "SlimBridge Linux adapter"
/* The runner offers neither capability: the adapter has no native event
 * listener (no conformance.events), and a fixed [1] version list. */

/* The scheme the runner page is served through, as the Apple harness serves
 * it: the page keeps its query string and has a tuple origin. */
#define SCHEME "slimbridge-test"
#define SCHEME_HOST "conformance"
/* The runner page's origin: the relay reports it with the page's messages,
 * and the adapter's allowlists (#50) are matched against it. */
#define RUNNER_ORIGIN SCHEME "://" SCHEME_HOST
#define RUNNER_URL RUNNER_ORIGIN "/index.html"

#define DEFAULT_CASE_TIMEOUT_MS 15000
#define DRAIN_MS 2000
#define POLL_MS 50

/* How long a page may take to load (conformance/README.md, "Page load"). */
#define LOAD_TIMEOUT_MS 60000
/* How long one read of the page state may take. */
#define EVALUATE_TIMEOUT_MS 10000

/* The depth case files are read with: past the protocol's 512 levels, because
 * the case files nest past it (size/nesting-at-limit nests 514). The limit is
 * a parser parameter, and only the top-level members are materialized, so the
 * deep values keep their spans and cost no nodes. */
#define CASE_FILE_MAX_DEPTH 4096

typedef struct _Harness Harness;

struct _Harness
{
  char *runner_dir; /* the repository's conformance/runner/ */
  char *cases_dir;  /* the repository's conformance/cases/ */
  /* Reads of the page state in flight, owned here until read_state takes the
   * answer; a read the poll abandons is freed by its callback, which is its
   * last user. Their callbacks only write to these structs. */
  GList *evaluations;
};

/* One result of the report, as the page wrote it, and its id and status. */
typedef struct
{
  char *id;
  char *status;
  char *text; /* the result's JSON text, for the report */
} CaseResult;

/* A fresh entry of the page's state. */
typedef struct
{
  char *id;
  char *attach;
  int   attach_delay_ms;
  int   timeout_ms;
} FreshEntry;

/* What the harness reads from globalThis.__slimbridgeConformance. The results
 * and fresh members stay NULL when the page did not set them, which is how a
 * failed page is told from one with no results. */
typedef struct
{
  gboolean   done;
  char      *transport;
  char      *error;
  char      *started_at;
  GPtrArray *results; /* CaseResult * */
  GPtrArray *fresh;   /* FreshEntry * */
} PageState;

/* What one page run ended with. */
typedef enum
{
  PAGE_REPORTED, /* the page reported its state */
  PAGE_FAILED,   /* the page could not run: the harness fails its cases */
} PageOutcomeKind;

typedef struct
{
  PageOutcomeKind kind;
  PageState      *state;   /* when PAGE_REPORTED */
  char           *message; /* when PAGE_FAILED */
} PageOutcome;

/* Every case's id and effective timeout, read from the case files. */
typedef struct
{
  char *id;
  int   timeout_ms;
} CaseInfo;

/* One read of the page state. */
typedef struct _Evaluation
{
  Harness      *harness;
  GList        *link;
  gboolean      done;
  gboolean      abandoned; /* the poll gave up: the callback frees the read */
  char         *text;      /* the JSON text the page answered, or NULL */
  GError       *error;
  GCancellable *cancellable;
} Evaluation;

/* One page run: the view, its window, and the bridge (NULL for a never page). */
typedef struct
{
  WebKitWebView    *web_view;
  GtkWidget        *window;
  SlimBridgeBridge *bridge;
} PageRun;

static void
case_result_free (gpointer data)
{
  CaseResult *result = data;

  g_free (result->id);
  g_free (result->status);
  g_free (result->text);
  g_free (result);
}

static void
fresh_entry_free (gpointer data)
{
  FreshEntry *entry = data;

  g_free (entry->id);
  g_free (entry->attach);
  g_free (entry);
}

static void
case_info_free (gpointer data)
{
  CaseInfo *info = data;

  g_free (info->id);
  g_free (info);
}

static void
page_state_free (gpointer data)
{
  PageState *state = data;

  if (state == NULL)
    return;
  g_free (state->transport);
  g_free (state->error);
  g_free (state->started_at);
  /* The poll frees a state the page has not finished with, and such a state
   * carries neither array; g_clear_pointer skips the NULL ones instead of
   * letting g_ptr_array_unref raise a critical on every read. */
  g_clear_pointer (&state->results, g_ptr_array_unref);
  g_clear_pointer (&state->fresh, g_ptr_array_unref);
  g_free (state);
}

static void
evaluation_free (gpointer data)
{
  Evaluation *evaluation = data;

  g_free (evaluation->text);
  g_clear_error (&evaluation->error);
  g_clear_object (&evaluation->cancellable);
  g_free (evaluation);
}

static void
page_outcome_free (gpointer data)
{
  PageOutcome *outcome = data;

  page_state_free (outcome->state);
  g_free (outcome->message);
  g_free (outcome);
}

/* Main-context waiting: the page's scripts, the bridge, and the pending reads
 * all run on the main context, so nothing may block it. */

static gboolean
on_flag_timeout (gpointer data)
{
  *(gboolean *) data = TRUE;
  return G_SOURCE_REMOVE;
}

/* Iterates the main context for @ms milliseconds. */
static void
wait_ms (int ms)
{
  gboolean fired = FALSE;

  g_timeout_add ((guint) ms, on_flag_timeout, &fired);
  while (!fired)
    g_main_context_iteration (NULL, TRUE);
}

/* Serving the runner page */

static const char *
content_type_for (const char *name)
{
  if (g_str_has_suffix (name, ".js"))
    return "text/javascript";
  if (g_str_has_suffix (name, ".html"))
    return "text/html";
  if (g_str_has_suffix (name, ".json"))
    return "application/json";
  return "application/octet-stream";
}

static void
on_uri_scheme_request (WebKitURISchemeRequest *request,
                       gpointer                user_data)
{
  Harness      *h = user_data;
  const char   *uri = webkit_uri_scheme_request_get_uri (request);
  const char   *prefix = RUNNER_ORIGIN;
  char         *owned;
  char         *relative;
  char         *path;
  char         *contents = NULL;
  gsize         length = 0;
  GError       *error = NULL;
  GInputStream *stream;

  if (uri == NULL || !g_str_has_prefix (uri, prefix))
    {
      g_warning ("Conformance: unexpected scheme URI: %s", uri != NULL ? uri : "(null)");
      goto missing;
    }
  owned = g_strdup (uri + strlen (prefix));
  /* The query string and the fragment are not part of the file name. */
  {
    char *cut = strpbrk (owned, "?#");

    if (cut != NULL)
      *cut = '\0';
  }
  /* A borrowed cursor past the leading slashes; owned keeps the base for the
   * free, which must get the allocation's start. */
  relative = owned;
  while (*relative == '/')
    relative++;
  /* The handler serves the runner directory only. */
  if (*relative == '\0' || strstr (relative, "..") != NULL)
    {
      g_warning ("Conformance: refused path: %s", relative);
      g_free (owned);
      goto missing;
    }
  path = g_build_filename (h->runner_dir, relative, NULL);
  if (!g_file_get_contents (path, &contents, &length, &error))
    {
      g_clear_error (&error);
      g_free (path);
      g_free (owned);
      goto missing;
    }
  g_free (path);
  stream = g_memory_input_stream_new_from_data (contents, length, g_free);
  /* The content type of the file the stripped name points at: the query
   * string is not part of it. */
  webkit_uri_scheme_request_finish (request, stream, (gint64) length, content_type_for (relative));
  g_object_unref (stream);
  g_free (owned);
  return;

missing:
  /* The checkout holds the runner directory, so a file it needs cannot be
   * missing. Answer an empty text so the page fails visibly, and say what was
   * asked for. */
  stream = g_memory_input_stream_new_from_data ("", 0, NULL);

  g_warning ("Conformance: could not serve %s", uri != NULL ? uri : "(null)");
  webkit_uri_scheme_request_finish (request, stream, 0, "text/plain");
  g_object_unref (stream);
}

/* All views share the default context; register the scheme once per run. */
static gboolean scheme_registered = FALSE;

static void
ensure_scheme_registered (Harness *h)
{
  if (!scheme_registered)
    {
      webkit_web_context_register_uri_scheme (webkit_web_context_get_default (), SCHEME,
                                              on_uri_scheme_request, h, NULL);
      scheme_registered = TRUE;
    }
}

/* Reading the page state */

/* Reads globalThis.__slimbridgeConformance as JSON text (the Android and
 * Windows harnesses' readStateSource), or null while the page has not set it.
 * The script returns a string, so the answer is the text itself. */
static const char read_state_source[] =
    "return (function () {\n"
    "  var s = globalThis.__slimbridgeConformance;\n"
    "  if (!s) return null;\n"
    "  if (!s.done) return JSON.stringify({ done: false, transport: s.transport });\n"
    "  var r = s.report;\n"
    "  return JSON.stringify({\n"
    "    done: true,\n"
    "    transport: s.transport,\n"
    "    error: s.error === undefined ? null : String(s.error),\n"
    "    startedAt: r ? r.startedAt : null,\n"
    "    results: r ? r.results.map(function (x) {\n"
    "      return {\n"
    "        id: x.id,\n"
    "        status: x.status,\n"
    "        message: x.failure ? String(x.failure.message) : null,\n"
    "        step: x.failure ? String(x.failure.step) : null,\n"
    "        text: JSON.stringify(x),\n"
    "      };\n"
    "    }) : null,\n"
    "    fresh: (s.fresh || []).map(function (e) {\n"
    "      var native = (e.setup && e.setup.native) || {};\n"
    "      return {\n"
    "        id: e.id,\n"
    "        attach: native.attach || 'beforeLoad',\n"
    "        attachDelayMs: native.attachDelayMs || 0,\n"
    "        timeoutMs: e.timeoutMs,\n"
    "      };\n"
    "    }),\n"
    "  });\n"
    "})()";

static void
on_evaluation_done (GObject      *source,
                    GAsyncResult *result,
                    gpointer      user_data)
{
  Evaluation *evaluation = user_data;
  JSCValue   *value = webkit_web_view_call_async_javascript_function_finish (WEBKIT_WEB_VIEW (source), result,
                                                                             &evaluation->error);

  if (value != NULL)
    {
      if (jsc_value_is_string (value))
        {
          evaluation->text = jsc_value_to_string (value);
        }
      else if (!jsc_value_is_null (value) && !jsc_value_is_undefined (value))
        {
          g_set_error (&evaluation->error, G_IO_ERROR, G_IO_ERROR_FAILED,
                       "The page state is not a string or null");
        }
      g_object_unref (value);
    }
  evaluation->done = TRUE;
  if (evaluation->abandoned)
    {
      /* The poll gave up on this read and left it on the harness's list: this
       * callback is its last user, so it frees it. */
      evaluation->harness->evaluations =
          g_list_delete_link (evaluation->harness->evaluations, evaluation->link);
      evaluation_free (evaluation);
    }
}

/* One read of the page state. Returns the JSON text (which the caller frees),
 * or NULL: the page has no state yet, the read did not answer in time, or it
 * failed (@out_error says which). A read that does not answer in time is
 * abandoned: its callback frees it when it runs, so it never touches this
 * stack again. */
static char *
read_state (Harness       *h,
            WebKitWebView *web_view,
            GError       **out_error)
{
  Evaluation *evaluation = g_new0 (Evaluation, 1);
  gboolean    timed_out = FALSE;
  guint       timer;
  char       *text = NULL;

  *out_error = NULL;
  evaluation->harness = h;
  evaluation->cancellable = g_cancellable_new ();
  webkit_web_view_call_async_javascript_function (web_view, read_state_source, -1, NULL, NULL, NULL,
                                                  evaluation->cancellable, on_evaluation_done, evaluation);
  /* Prepend and keep the new head: g_list_append would return the head of a
   * list that still holds an abandoned read, and the new read would then
   * delete the older read's node instead of its own. */
  h->evaluations = g_list_prepend (h->evaluations, evaluation);
  evaluation->link = h->evaluations;
  timer = g_timeout_add (EVALUATE_TIMEOUT_MS, on_flag_timeout, &timed_out);
  while (!evaluation->done && !timed_out)
    g_main_context_iteration (NULL, TRUE);
  /* The timeout removes itself when it fires (on_flag_timeout returns
   * G_SOURCE_REMOVE), so g_source_remove is only safe while it is pending. */
  if (!timed_out)
    g_source_remove (timer);
  /* The read is abandoned only when it never answered; an answer that
   * arrived as the deadline hit is here after all and is used like any
   * other. Deciding on done, not on timed_out, also covers the callback and
   * the timeout running in the same context iteration. */
  if (!evaluation->done)
    {
      /* Abandon the read: cancel it, and its callback frees it when it runs. */
      evaluation->abandoned = TRUE;
      g_cancellable_cancel (evaluation->cancellable);
      return NULL;
    }
  if (evaluation->error != NULL)
    {
      /* g_propagate_error takes the error over; stealing it keeps
       * evaluation_free from freeing it a second time. */
      g_propagate_error (out_error, g_steal_pointer (&evaluation->error));
    }
  else
    {
      text = evaluation->text;
      evaluation->text = NULL;
    }
  h->evaluations = g_list_delete_link (h->evaluations, evaluation->link);
  evaluation_free (evaluation);
  return text;
}

/* The page state as parsed JSON, or NULL when it is not shaped as expected. */
static PageState *
parse_state (const char *text)
{
  SbJsonError       error = SB_JSON_ERROR_NONE;
  char             *message = NULL;
  SbJsonNode       *root = sb_json_parse (text, strlen (text), SB_JSON_MAX_DEPTH, 4, &error, &message);
  PageState        *state;
  const SbJsonNode *member;

  g_free (message);
  if (root == NULL || root->type != SB_JSON_OBJECT)
    {
      sb_json_node_free (root);
      return NULL;
    }
  state = g_new0 (PageState, 1);
  member = sb_json_object_get (root, "done");
  state->done = member != NULL && member->type == SB_JSON_BOOL && member->boolean;
  {
    const SbJsonNode *transport = sb_json_object_get (root, "transport");
    const SbJsonNode *error_member = sb_json_object_get (root, "error");
    const SbJsonNode *started = sb_json_object_get (root, "startedAt");

    if (transport != NULL && transport->type == SB_JSON_STRING)
      state->transport = g_strdup (transport->string);
    if (error_member != NULL && error_member->type == SB_JSON_STRING)
      state->error = g_strdup (error_member->string);
    if (started != NULL && started->type == SB_JSON_STRING)
      state->started_at = g_strdup (started->string);
  }
  member = sb_json_object_get (root, "results");
  if (member != NULL && member->type == SB_JSON_ARRAY)
    {
      state->results = g_ptr_array_new_with_free_func (case_result_free);
      for (guint i = 0; i < member->children->len; i++)
        {
          SbJsonNode       *item = g_ptr_array_index (member->children, i);
          const SbJsonNode *id = sb_json_object_get (item, "id");
          const SbJsonNode *status = sb_json_object_get (item, "status");
          const SbJsonNode *result_text = sb_json_object_get (item, "text");
          CaseResult       *result;

          if (item->type != SB_JSON_OBJECT || id == NULL || id->type != SB_JSON_STRING || status == NULL || status->type != SB_JSON_STRING || result_text == NULL || result_text->type != SB_JSON_STRING)
            {
              g_warning ("Conformance: result %u of the page is not shaped as expected", i);
              page_state_free (state);
              sb_json_node_free (root);
              return NULL;
            }
          result = g_new0 (CaseResult, 1);
          result->id = g_strdup (id->string);
          result->status = g_strdup (status->string);
          result->text = g_strdup (result_text->string);
          g_ptr_array_add (state->results, result);
        }
    }
  member = sb_json_object_get (root, "fresh");
  if (member != NULL && member->type == SB_JSON_ARRAY)
    {
      state->fresh = g_ptr_array_new_with_free_func (fresh_entry_free);
      for (guint i = 0; i < member->children->len; i++)
        {
          SbJsonNode       *item = g_ptr_array_index (member->children, i);
          const SbJsonNode *id = sb_json_object_get (item, "id");
          const SbJsonNode *attach = sb_json_object_get (item, "attach");
          const SbJsonNode *attach_delay = sb_json_object_get (item, "attachDelayMs");
          const SbJsonNode *timeout = sb_json_object_get (item, "timeoutMs");
          FreshEntry       *entry;
          gint32            value = 0;

          if (item->type != SB_JSON_OBJECT || id == NULL || id->type != SB_JSON_STRING)
            {
              g_warning ("Conformance: a fresh entry of the page is not shaped as expected");
              page_state_free (state);
              sb_json_node_free (root);
              return NULL;
            }
          entry = g_new0 (FreshEntry, 1);
          entry->id = g_strdup (id->string);
          entry->attach = g_strdup (attach != NULL && attach->type == SB_JSON_STRING ? attach->string
                                                                                     : "beforeLoad");
          entry->attach_delay_ms = 0;
          entry->timeout_ms = DEFAULT_CASE_TIMEOUT_MS;
          if (attach_delay != NULL && attach_delay->type == SB_JSON_NUMBER && sb_json_number_to_int32 (text + attach_delay->start, attach_delay->end - attach_delay->start, &value))
            entry->attach_delay_ms = value;
          if (timeout != NULL && timeout->type == SB_JSON_NUMBER && sb_json_number_to_int32 (text + timeout->start, timeout->end - timeout->start, &value) && value > 0)
            entry->timeout_ms = value;
          g_ptr_array_add (state->fresh, entry);
        }
    }
  sb_json_node_free (root);
  return state;
}

/* One page run */

static void
on_load_changed (WebKitWebView  *web_view,
                 WebKitLoadEvent load_event,
                 gpointer        user_data)
{
  if (load_event == WEBKIT_LOAD_FINISHED)
    *(gboolean *) user_data = TRUE;
}

static void
on_diagnostic (SlimBridgeBridge        *bridge,
               SlimBridgeDiagnosticKind kind,
               const char              *message,
               gpointer                 user_data)
{
  g_printerr ("conformance diagnostic %d: %s\n", kind, message);
}

/* A window for the view, as the WebView test makes it. */
static void
make_window (PageRun *run)
{
#if SLIM_BRIDGE_WEBKIT_6
  run->window = gtk_window_new ();
  gtk_window_set_child (GTK_WINDOW (run->window), GTK_WIDGET (run->web_view));
  gtk_window_set_default_size (GTK_WINDOW (run->window), 400, 300);
  gtk_window_present (GTK_WINDOW (run->window));
#else
  run->window = gtk_window_new (GTK_WINDOW_TOPLEVEL);
  gtk_container_add (GTK_CONTAINER (run->window), GTK_WIDGET (run->web_view));
  gtk_window_set_default_size (GTK_WINDOW (run->window), 400, 300);
  gtk_widget_show_all (run->window);
#endif
}

static void
destroy_window (PageRun *run)
{
  if (run->window == NULL)
    return;
#if SLIM_BRIDGE_WEBKIT_6
  gtk_window_destroy (GTK_WINDOW (run->window));
#else
  gtk_widget_destroy (run->window);
#endif
  run->window = NULL;
}

/* The adapter's own shim, as a document-start script: the never page gets
 * SlimBridge.createBridge without an adapter (conformance/README.md,
 * "Late attachment", step 1). */
static void
inject_shim (WebKitUserContentManager *manager)
{
  GBytes           *bytes = g_resources_lookup_data ("/net/project-flora/slimbridge/slimbridge.js", 0, NULL);
  WebKitUserScript *script;

  g_assert_nonnull (bytes); /* the library carries its own shim */
  script = webkit_user_script_new (g_bytes_get_data (bytes, NULL), WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                   WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, NULL, NULL);
  g_assert_nonnull (script);
  webkit_user_content_manager_add_script (manager, script);
  /* WebKitUserScript is a boxed type: it is released with its own unref. */
  webkit_user_script_unref (script);
  g_bytes_unref (bytes);
}

/* Loads the runner page once, in a new web view with a new bridge, with the
 * native side attached as @attach says, and reads its report.
 *
 * On WebKitGTK the channel and the page's scripts only exist for a page that
 * loads after the attach, so afterLoad attaches before the load with the
 * ready hold armed, and releases it once the case transport has found the
 * channel (conformance/README.md, "Late attachment"); never injects the shim
 * and attaches nothing. The page has LOAD_TIMEOUT_MS to load; @deadline_ms
 * and @attach_deadline_ms count from when it has loaded. The caller frees the
 * outcome. */
static PageOutcome *
run_page (Harness    *h,
          const char *query,
          const char *attach,
          int         attach_delay_ms,
          int         deadline_ms,
          int         attach_deadline_ms)
{
  PageOutcome *outcome = g_new0 (PageOutcome, 1);
  PageRun      run = { NULL, NULL, NULL };
  GError      *error = NULL;
  char        *url = g_strconcat (RUNNER_URL, query, NULL);
  gboolean     never = g_strcmp0 (attach, "never") == 0;
  gboolean     after_load = g_strcmp0 (attach, "afterLoad") == 0;
  gint64       loaded_at;

  outcome->kind = PAGE_FAILED;
  if (!never && !after_load && g_strcmp0 (attach, "beforeLoad") != 0)
    {
      outcome->message = g_strdup_printf ("Unknown attach mode: %s", attach != NULL ? attach : "(null)");
      goto out;
    }
  ensure_scheme_registered (h);
  run.web_view = WEBKIT_WEB_VIEW (webkit_web_view_new ());
  make_window (&run);
  if (never)
    {
      inject_shim (webkit_web_view_get_user_content_manager (run.web_view));
    }
  else
    {
      run.bridge = slim_bridge_bridge_new ();
      g_signal_connect (run.bridge, "diagnostic", G_CALLBACK (on_diagnostic), NULL);
      if (!conformance_native_register (run.bridge, RUNNER_ORIGIN, &error))
        {
          outcome->message = g_strdup_printf ("The page could not be set up: %s", error->message);
          g_clear_error (&error);
          goto out;
        }
      if (after_load)
        sb_bridge_hold_ready_for_conformance (run.bridge);
      if (!slim_bridge_bridge_attach (run.bridge, run.web_view, &error))
        {
          outcome->message = g_strdup_printf ("The page could not be set up: %s", error->message);
          g_clear_error (&error);
          goto out;
        }
    }
  /* The page has LOAD_TIMEOUT_MS to finish loading. */
  {
    gboolean finished = FALSE;
    gulong   handler = g_signal_connect (run.web_view, "load-changed", G_CALLBACK (on_load_changed), &finished);
    gint64   start = g_get_monotonic_time ();

    webkit_web_view_load_uri (run.web_view, url);
    while (!finished && (g_get_monotonic_time () - start) < (gint64) LOAD_TIMEOUT_MS * 1000)
      wait_ms (POLL_MS);
    g_signal_handler_disconnect (run.web_view, handler);
    if (!finished)
      {
        outcome->message = g_strdup_printf ("The runner page did not load within %d ms", LOAD_TIMEOUT_MS);
        goto out;
      }
  }
  loaded_at = g_get_monotonic_time ();
  if (after_load)
    {
      gboolean found = FALSE;

      wait_ms (attach_delay_ms);
      /* The channel is available and the page's case transport is looking for
       * it: wait until it has found it, then release the held ready signal so
       * the bridge reconnects (conformance/README.md, "Late attachment"). */
      while (!found)
        {
          GError *read_error = NULL;
          char   *text = read_state (h, run.web_view, &read_error);

          if (read_error != NULL)
            {
              outcome->message = g_strdup (read_error->message);
              g_clear_error (&read_error);
              goto out;
            }
          if (text != NULL)
            {
              PageState *state = parse_state (text);

              g_free (text);
              if (state == NULL)
                {
                  outcome->message = g_strdup ("The page state is not valid");
                  goto out;
                }
              found = state->transport != NULL && g_strcmp0 (state->transport, "found") == 0;
              page_state_free (state);
            }
          if (found)
            break;
          if ((g_get_monotonic_time () - loaded_at) >= (gint64) attach_deadline_ms * 1000)
            {
              outcome->message = g_strdup ("The case transport never found the platform transport");
              goto out;
            }
          wait_ms (POLL_MS);
        }
      sb_bridge_send_ready_for_conformance (run.bridge);
    }
  /* Read the report: the page sets done when it has run its cases. */
  {
    gint64 deadline = loaded_at + (gint64) deadline_ms * 1000;

    for (;;)
      {
        GError    *read_error = NULL;
        char      *text = read_state (h, run.web_view, &read_error);
        PageState *state;

        if (read_error != NULL)
          {
            outcome->message = g_strdup (read_error->message);
            g_clear_error (&read_error);
            goto out;
          }
        if (text != NULL)
          {
            state = parse_state (text);
            g_free (text);
            if (state == NULL)
              {
                outcome->message = g_strdup ("The page state is not valid");
                goto out;
              }
            if (state->done)
              {
                if (state->results == NULL)
                  {
                    outcome->message = g_strdup_printf ("The page failed: %s",
                                                        state->error != NULL ? state->error : "no report");
                    page_state_free (state);
                    goto out;
                  }
                outcome->kind = PAGE_REPORTED;
                outcome->state = state;
                goto out;
              }
            page_state_free (state);
          }
        if (g_get_monotonic_time () >= deadline)
          {
            outcome->message = g_strdup_printf ("The page did not report within %d ms", deadline_ms);
            goto out;
          }
        wait_ms (POLL_MS);
      }
  }
out:
  g_free (url);
  if (run.bridge != NULL)
    {
      slim_bridge_bridge_detach (run.bridge);
      g_object_unref (run.bridge);
    }
  destroy_window (&run);
  /* Let the main context run out what the detach and the view's end left. */
  while (g_main_context_iteration (NULL, FALSE))
    ;
  return outcome;
}

/* The cases */

static gint
compare_case_ids (gconstpointer a,
                  gconstpointer b)
{
  return g_strcmp0 (((const CaseInfo *) a)->id, ((const CaseInfo *) b)->id);
}

/* Reads one case file: its id and effective timeout, or NULL when the file is
 * not a case the harness can read (the other harnesses skip those too). Case
 * files nest past the protocol parser's limit, so the parser's limit is raised
 * for them (CASE_FILE_MAX_DEPTH), and only the top-level members are read. */
static CaseInfo *
read_case_file (const char *path)
{
  char             *contents = NULL;
  gsize             length = 0;
  GError           *error = NULL;
  char             *parse_message = NULL;
  SbJsonError       parse_error = SB_JSON_ERROR_NONE;
  SbJsonNode       *root;
  const SbJsonNode *id;
  const SbJsonNode *timeout;
  CaseInfo         *info = NULL;

  if (!g_file_get_contents (path, &contents, &length, &error))
    {
      g_clear_error (&error);
      return NULL;
    }
  root = sb_json_parse (contents, length, CASE_FILE_MAX_DEPTH, 2, &parse_error, &parse_message);
  g_free (parse_message);
  if (root != NULL && root->type == SB_JSON_OBJECT)
    {
      id = sb_json_object_get (root, "id");
      timeout = sb_json_object_get (root, "timeoutMs");
      if (id != NULL && id->type == SB_JSON_STRING)
        {
          gint32 value = 0;

          info = g_new0 (CaseInfo, 1);
          info->id = g_strdup (id->string);
          info->timeout_ms = DEFAULT_CASE_TIMEOUT_MS;
          if (timeout != NULL && timeout->type == SB_JSON_NUMBER && sb_json_number_to_int32 (contents + timeout->start, timeout->end - timeout->start, &value) && value > 0)
            info->timeout_ms = value;
        }
    }
  sb_json_node_free (root);
  g_free (contents);
  return info;
}

static void
collect_json_files (const char *dir,
                    GPtrArray  *out)
{
  g_autoptr (GFile) directory = g_file_new_for_path (dir);
  g_autoptr (GFileEnumerator) enumerator = NULL;
  GFileInfo *info;
  GError    *error = NULL;

  enumerator = g_file_enumerate_children (directory,
                                          G_FILE_ATTRIBUTE_STANDARD_NAME "," G_FILE_ATTRIBUTE_STANDARD_TYPE,
                                          G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, NULL, &error);
  if (enumerator == NULL)
    {
      g_clear_error (&error);
      return;
    }
  while ((info = g_file_enumerator_next_file (enumerator, NULL, NULL)) != NULL)
    {
      GFileType type = g_file_info_get_file_type (info);
      char     *path = g_build_filename (dir, g_file_info_get_name (info), NULL);
      gboolean  is_json = g_str_has_suffix (path, ".json");

      g_object_unref (info);
      if (type == G_FILE_TYPE_DIRECTORY)
        collect_json_files (path, out);
      else if (is_json)
        g_ptr_array_add (out, path);
      else
        g_free (path);
    }
}

/* Every case's id and effective timeout, read from the case files, sorted by
 * id (the case id is its file path without .json, so this is the file order).
 * The caller frees the list. */
static GList *
read_cases (Harness *h)
{
  g_autoptr (GPtrArray) files = g_ptr_array_new_with_free_func (g_free);
  GList *cases = NULL;

  collect_json_files (h->cases_dir, files);
  for (guint i = 0; i < files->len; i++)
    {
      CaseInfo *info = read_case_file (g_ptr_array_index (files, i));

      if (info != NULL)
        cases = g_list_prepend (cases, info);
    }
  return g_list_sort (cases, compare_case_ids);
}

static const CaseInfo *
find_case (GList      *cases,
           const char *id)
{
  for (; cases != NULL; cases = cases->next)
    {
      if (g_strcmp0 (((const CaseInfo *) cases->data)->id, id) == 0)
        return cases->data;
    }
  return NULL;
}

/* The report */

static char *
utc_now (void)
{
  GDateTime *now = g_date_time_new_now_utc ();
  char      *text = g_date_time_format (now, "%Y-%m-%dT%H:%M:%SZ");

  g_date_time_unref (now);
  return text;
}

/* A JSON string literal, as the protocol's quoter writes it. */
static char *
quote_json (const char *text)
{
  GString *out = g_string_new (NULL);

  sb_json_append_quoted (out, text, strlen (text));
  return g_string_free (out, FALSE);
}

static char *
failed_result_text (const char *id,
                    const char *message,
                    gint64      duration_ms)
{
  char *quoted_id = quote_json (id);
  char *quoted_message = quote_json (message);
  char *text = g_strdup_printf ("{\"id\":%s,\"status\":\"fail\",\"durationMs\":%" G_GINT64_FORMAT
                                ",\"failure\":{\"step\":null,\"message\":%s}}",
                                quoted_id, duration_ms, quoted_message);

  g_free (quoted_id);
  g_free (quoted_message);
  return text;
}

static char *
build_report (const char *started_at,
              GPtrArray  *results)
{
  gsize       n_versions = 0;
  const gint *versions = slim_bridge_get_protocol_versions (&n_versions);
  char       *quoted_platform = quote_json (PLATFORM);
  char       *quoted_name = quote_json (IMPLEMENTATION_NAME);
  char       *quoted_started = quote_json (started_at);
  GString    *out = g_string_new (NULL);

  g_string_append_printf (out, "{\"format\":1,\"platform\":%s,\"implementation\":{\"name\":%s},",
                          quoted_platform, quoted_name);
  g_string_append (out, "\"protocolVersions\":[");
  for (gsize i = 0; i < n_versions; i++)
    g_string_append_printf (out, "%s%d", i > 0 ? "," : "", versions[i]);
  g_string_append (out, "],\"capabilities\":[],\"startedAt\":");
  g_string_append (out, quoted_started);
  g_string_append (out, ",\"results\":[");
  for (guint i = 0; i < results->len; i++)
    g_string_append_printf (out, "%s%s", i > 0 ? "," : "", (const char *) g_ptr_array_index (results, i));
  g_string_append (out, "]}");
  g_free (quoted_platform);
  g_free (quoted_name);
  g_free (quoted_started);
  return g_string_free (out, FALSE);
}

/* Consuming one page run's results */

/* Adds one result's id, text, and failure to the report's parts. */
static void
add_result (CaseResult *result,
            GPtrArray  *results,
            GPtrArray  *result_ids,
            GPtrArray  *failed_ids)
{
  g_print ("%s: %s\n", result->id, result->status);
  g_ptr_array_add (results, g_strdup (result->text));
  g_ptr_array_add (result_ids, g_strdup (result->id));
  if (g_strcmp0 (result->status, "fail") == 0)
    g_ptr_array_add (failed_ids, g_strdup (result->id));
}

static void
add_failed (const char *id,
            const char *message,
            gint64      duration_ms,
            GPtrArray  *results,
            GPtrArray  *result_ids,
            GPtrArray  *failed_ids)
{
  g_ptr_array_add (results, failed_result_text (id, message, duration_ms));
  g_ptr_array_add (result_ids, g_strdup (id));
  g_ptr_array_add (failed_ids, g_strdup (id));
}

/* One fresh page: it runs one case, and contributes its one result, or the
 * case fails the way the Windows harness fails it. */
static void
consume_fresh_page (PageOutcome *page,
                    FreshEntry  *entry,
                    gint64       elapsed_ms,
                    GPtrArray   *results,
                    GPtrArray   *result_ids,
                    GPtrArray   *failed_ids)
{
  if (page->kind == PAGE_FAILED)
    {
      add_failed (entry->id, page->message, elapsed_ms, results, result_ids, failed_ids);
      return;
    }
  if (page->state->results == NULL)
    {
      char *message = g_strdup_printf ("The page failed: %s",
                                       page->state->error != NULL ? page->state->error : "no result");

      add_failed (entry->id, message, 0, results, result_ids, failed_ids);
      g_free (message);
      return;
    }
  if (page->state->results->len == 1)
    {
      CaseResult *result = g_ptr_array_index (page->state->results, 0);

      if (g_strcmp0 (result->id, entry->id) == 0)
        {
          add_result (result, results, result_ids, failed_ids);
          return;
        }
    }
  {
    GString *ids = g_string_new ("[");

    for (guint i = 0; i < page->state->results->len; i++)
      g_string_append_printf (ids, "%s%s", i > 0 ? ", " : "",
                              ((CaseResult *) g_ptr_array_index (page->state->results, i))->id);
    g_string_append_c (ids, ']');
    {
      char *message = g_strdup_printf ("The page reported %s instead of one result for %s",
                                       ids->str, entry->id);

      add_failed (entry->id, message, 0, results, result_ids, failed_ids);
      g_free (message);
    }
    g_string_free (ids, TRUE);
  }
}

/* Runs every case and returns the report JSON text (which the caller frees).
 * @result_ids and @failed_ids collect the report's case ids, for the id check
 * and the exit status. */
static char *
run_suite (Harness   *h,
           GList     *cases,
           GPtrArray *result_ids,
           GPtrArray *failed_ids)
{
  char *base_query = g_strdup_printf ("?platform=" PLATFORM "&capabilities=");
  char *started_at = utc_now ();
  g_autoptr (GPtrArray) results = g_ptr_array_new_with_free_func (g_free);
  gint64 timeout_sum = 0;
  guint  case_count = 0;

  for (GList *link = cases; link != NULL; link = link->next)
    {
      timeout_sum += ((CaseInfo *) link->data)->timeout_ms;
      case_count++;
    }
  if (case_count == 0)
    g_warning ("Conformance: no case files under %s", h->cases_dir);
  {
    gint64       shared_deadline = timeout_sum + (gint64) case_count * DRAIN_MS + 5000;
    PageOutcome *shared = run_page (h, base_query, "beforeLoad", 0,
                                    (int) shared_deadline, (int) shared_deadline);

    if (shared->kind == PAGE_FAILED)
      {
        g_printerr ("The shared page failed: %s\n", shared->message);
        for (GList *link = cases; link != NULL; link = link->next)
          add_failed (((CaseInfo *) link->data)->id, shared->message, 0, results, result_ids, failed_ids);
      }
    else
      {
        PageState *state = shared->state;

        if (state->results == NULL)
          {
            char *message = g_strdup_printf ("The page failed: %s",
                                             state->error != NULL ? state->error : "no report");

            g_printerr ("%s\n", message);
            for (GList *link = cases; link != NULL; link = link->next)
              add_failed (((CaseInfo *) link->data)->id, message, 0, results, result_ids, failed_ids);
            g_free (message);
          }
        else
          {
            if (state->started_at != NULL)
              {
                g_free (started_at);
                started_at = g_strdup (state->started_at);
              }
            for (guint i = 0; i < state->results->len; i++)
              add_result (g_ptr_array_index (state->results, i), results, result_ids, failed_ids);
            for (guint i = 0; i < state->fresh->len; i++)
              {
                FreshEntry  *entry = g_ptr_array_index (state->fresh, i);
                char        *query = g_strconcat (base_query, "&case=", entry->id, NULL);
                gint64       started = g_get_monotonic_time ();
                PageOutcome *page = run_page (h, query, entry->attach, entry->attach_delay_ms,
                                              entry->timeout_ms + 5000, entry->timeout_ms);

                g_free (query);
                consume_fresh_page (page, entry, (g_get_monotonic_time () - started) / 1000,
                                    results, result_ids, failed_ids);
                page_outcome_free (page);
              }
          }
        /* The state stays owned by the outcome: page_outcome_free frees it. */
      }
    page_outcome_free (shared);
  }
  g_free (base_query);
  {
    char *report = build_report (started_at, results);

    g_free (started_at);
    return report;
  }
}

/* What is wrong with the result ids of a report, compared with the case ids:
 * every case must have exactly one result, and every result must belong to a
 * case (the Android harness's idProblems). Empty when the ids match. */
static GPtrArray *
id_problems (GPtrArray *result_ids,
             GList     *cases)
{
  GHashTable    *counts = g_hash_table_new_full (g_str_hash, g_str_equal, g_free, NULL);
  GPtrArray     *problems = g_ptr_array_new_with_free_func (g_free);
  GHashTableIter iter;
  gpointer       key;
  gpointer       value;

  for (guint i = 0; i < result_ids->len; i++)
    {
      const char *id = g_ptr_array_index (result_ids, i);
      gpointer    existing = g_hash_table_lookup (counts, id);
      gint        count = existing != NULL ? GPOINTER_TO_INT (existing) : 0;

      g_hash_table_replace (counts, g_strdup (id), GINT_TO_POINTER (count + 1));
    }
  for (GList *link = cases; link != NULL; link = link->next)
    {
      const char *id = ((CaseInfo *) link->data)->id;
      gpointer    existing = g_hash_table_lookup (counts, id);
      gint        count = existing != NULL ? GPOINTER_TO_INT (existing) : 0;

      if (count == 0)
        g_ptr_array_add (problems, g_strdup_printf ("%s: the report has no result for this case", id));
      else if (count > 1)
        g_ptr_array_add (problems, g_strdup_printf ("%s: the report has %d results for this case", id, count));
    }
  g_hash_table_iter_init (&iter, counts);
  while (g_hash_table_iter_next (&iter, &key, &value))
    {
      if (find_case (cases, key) == NULL)
        g_ptr_array_add (problems, g_strdup_printf ("%s: the report has a result for no known case",
                                                    (const char *) key));
    }
  g_hash_table_unref (counts);
  return problems;
}

int
main (int    argc,
      char **argv)
{
  const char *repo_root;
  const char *report_path;
  Harness     h = { NULL, NULL, NULL };
  g_autoptr (GPtrArray) result_ids = g_ptr_array_new_with_free_func (g_free);
  g_autoptr (GPtrArray) failed_ids = g_ptr_array_new_with_free_func (g_free);
  GList *cases;
  char  *report;
  int    exit_code = 0;

#if SLIM_BRIDGE_WEBKIT_6
  gtk_init ();
#else
  gtk_init (&argc, &argv);
#endif
  repo_root = g_getenv ("SLIMBRIDGE_CONFORMANCE_REPO");
  if (repo_root == NULL || repo_root[0] == '\0')
    {
      g_printerr ("Set SLIMBRIDGE_CONFORMANCE_REPO to the repository root\n");
      return 2;
    }
  h.runner_dir = g_build_filename (repo_root, "conformance", "runner", NULL);
  h.cases_dir = g_build_filename (repo_root, "conformance", "cases", NULL);
  {
    char    *index = g_build_filename (h.runner_dir, "index.html", NULL);
    gboolean present = g_file_test (index, G_FILE_TEST_IS_REGULAR);

    g_free (index);
    if (!present)
      {
        g_printerr ("The runner page is not under %s\n", h.runner_dir);
        return 2;
      }
  }
  cases = read_cases (&h);
  report = run_suite (&h, cases, result_ids, failed_ids);
  report_path = g_getenv ("SLIMBRIDGE_CONFORMANCE_REPORT");
  if (report_path != NULL && report_path[0] != '\0')
    {
      GError *error = NULL;

      if (!g_file_set_contents (report_path, report, -1, &error))
        {
          g_printerr ("Could not write the report to %s: %s\n", report_path, error->message);
          g_clear_error (&error);
          exit_code = 2;
        }
    }
  else
    {
      g_print ("%s\n", report);
    }
  /* Every case must have exactly one result: a case that went missing would
   * otherwise pass unnoticed, as the schema allows any subset. */
  {
    g_autoptr (GPtrArray) problems = id_problems (result_ids, cases);

    for (guint i = 0; i < problems->len; i++)
      g_printerr ("%s\n", (const char *) g_ptr_array_index (problems, i));
    if (problems->len > 0)
      exit_code = 1;
  }
  if (failed_ids->len > 0)
    {
      g_printerr ("Conformance failures (%u):\n", failed_ids->len);
      for (guint i = 0; i < failed_ids->len; i++)
        g_printerr ("  - %s\n", (const char *) g_ptr_array_index (failed_ids, i));
      exit_code = 1;
    }
  else if (exit_code == 0)
    {
      g_print ("All %u results passed or skipped.\n", result_ids->len);
    }
  /* The reads the poll abandoned free themselves: their callbacks own them.
   * Give the main context a moment to run them, with a timed wakeup so the
   * wait cannot run past its deadline, and leave what is still pending to
   * the process exit: freeing it there would race its callback. */
  {
    gboolean woke = FALSE;
    guint    wakeup;

    wakeup = g_timeout_add (2000, on_flag_timeout, &woke);
    while (h.evaluations != NULL && !woke)
      g_main_context_iteration (NULL, TRUE);
    /* The wakeup removes itself when it fires, so it is only removed here
     * while it is still pending; removing a fired source is a GLib
     * critical, fatal under G_DEBUG=fatal-criticals. */
    if (!woke)
      g_source_remove (wakeup);
  }
  g_list_free_full (cases, case_info_free);
  g_free (h.runner_dir);
  g_free (h.cases_dir);
  g_free (report);
  return exit_code;
}
