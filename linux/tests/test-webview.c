/*
 * Integration tests over a real WebKitWebView: the relay, the facade, and
 * the shim at work, in both directions. Needs a display (xvfb-run in CI).
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-webkit-compat.h"

#include <gtk/gtk.h>
#include <slimbridge/slimbridge.h>
#include <string.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#define BASE_URI "https://app.example/"
#define TIMEOUT_SECONDS 60

/* The origins of the test pages; others are refused by both allowlists. */
static const char *const test_origins[] = { "https://app.example", "https://other.example", "https://next.example",
                                            NULL };

typedef struct
{
  GtkWidget        *window;
  WebKitWebView    *web_view;
  SlimBridgeBridge *bridge;
  GPtrArray        *reports; /* char *: the params of test.report */
  GPtrArray        *origins; /* char *: the origin of each report */
  GArray           *diagnostics;
} Fixture;

/* The page: connects, calls the app, registers a method and an event
 * listener, reports what it saw, and lets a cross-origin iframe try to
 * reach the bridge. */
static const char page[] =
    "<!doctype html><html><body><script>\n"
    "(async () => {\n"
    "  const bridge = SlimBridge.bridge;\n"
    "  const report = (value) => bridge.call('test.report', value);\n"
    "  bridge.handle('page.double', (params) => ({ doubled: params.n * 2 }));\n"
    "  bridge.handle('page.never', () => new Promise(() => {}));\n"
    "  bridge.on('app.ping', (data) => { report({ ping: data === undefined ? 'none' : data }); });\n"
    "  try {\n"
    "    await bridge.whenConnected();\n"
    "    const echo = await bridge.call('math.echo', { a: 1, s: '\\u00e9' });\n"
    "    let failure = null;\n"
    "    try { await bridge.call('math.fail'); } catch (error) {\n"
    "      failure = { code: error.code, message: error.message, data: error.data };\n"
    "    }\n"
    "    let missing = null;\n"
    "    try { await bridge.call('math.missing'); } catch (error) { missing = error.code; }\n"
    "    window.addEventListener('message', (event) => { report({ iframe: event.data }); });\n"
    "    await report({ echo, failure, missing, origin: location.origin });\n"
    "    const frame = document.createElement('iframe');\n"
    "    frame.src = 'data:text/html,' + encodeURIComponent(\n"
    "      '<script>let parentAccess = true; try { parent.document.title; } catch (e) { parentAccess = false; }'\n"
    "      + 'parent.postMessage({ handler: typeof window.webkit?.messageHandlers?.slimbridge,'\n"
    "      + ' shim: typeof window.SlimBridge, parentAccess }, \"*\");<\\/script>');\n"
    "    document.body.appendChild(frame);\n"
    "  } catch (error) {\n"
    "    await report({ error: String(error && error.message) });\n"
    "  }\n"
    "})();\n"
    "</script></body></html>";

static void
echo_handler (SlimBridgeBridge     *bridge,
              SlimBridgeInvocation *invocation,
              gpointer              user_data)
{
  slim_bridge_invocation_return_result (invocation, slim_bridge_invocation_get_params (invocation));
}

static void
fail_handler (SlimBridgeBridge     *bridge,
              SlimBridgeInvocation *invocation,
              gpointer              user_data)
{
  slim_bridge_invocation_return_error (invocation, 1001, "Camera permission denied", "{\"permission\":\"camera\"}");
}

static void
report_handler (SlimBridgeBridge     *bridge,
                SlimBridgeInvocation *invocation,
                gpointer              user_data)
{
  Fixture *f = user_data;

  g_test_message ("report from %s: %s", slim_bridge_invocation_get_origin (invocation),
                  slim_bridge_invocation_get_params (invocation));
  g_ptr_array_add (f->reports, g_strdup (slim_bridge_invocation_get_params (invocation)));
  g_ptr_array_add (f->origins, g_strdup (slim_bridge_invocation_get_origin (invocation)));
  slim_bridge_invocation_return_result (invocation, NULL);
}

static void
on_diagnostic (SlimBridgeBridge        *bridge,
               SlimBridgeDiagnosticKind kind,
               const char              *message,
               gpointer                 user_data)
{
  Fixture *f = user_data;

  g_test_message ("diagnostic %d: %s", kind, message);
  g_array_append_val (f->diagnostics, kind);
}

static gboolean
on_timeout (gpointer data)
{
  *(gboolean *) data = TRUE;
  return G_SOURCE_REMOVE;
}

/* Runs the main loop until there are @count reports, or fails. */
static void
wait_for_reports (Fixture *f,
                  guint    count)
{
  gboolean timed_out = FALSE;
  guint    timer = g_timeout_add_seconds (TIMEOUT_SECONDS, on_timeout, &timed_out);

  while (f->reports->len < count && !timed_out)
    g_main_context_iteration (NULL, TRUE);
  if (!timed_out)
    g_source_remove (timer);
  if (timed_out)
    g_error ("Timed out waiting for report %u from the page", count);
}

static const char *
report (Fixture *f,
        guint    index)
{
  return g_ptr_array_index (f->reports, index);
}

static void
assert_contains (const char *text,
                 const char *part)
{
  if (strstr (text, part) == NULL)
    g_error ("Expected %s in %s", part, text);
}

static void
setup (Fixture      *f,
       gconstpointer data)
{
  GError *error = NULL;

  f->reports = g_ptr_array_new_with_free_func (g_free);
  f->origins = g_ptr_array_new_with_free_func (g_free);
  f->diagnostics = g_array_new (FALSE, FALSE, sizeof (SlimBridgeDiagnosticKind));
  f->web_view = WEBKIT_WEB_VIEW (webkit_web_view_new ());
#if SLIM_BRIDGE_WEBKIT_6
  f->window = gtk_window_new ();
  gtk_window_set_child (GTK_WINDOW (f->window), GTK_WIDGET (f->web_view));
  gtk_window_set_default_size (GTK_WINDOW (f->window), 400, 300);
  gtk_window_present (GTK_WINDOW (f->window));
#else
  f->window = gtk_window_new (GTK_WINDOW_TOPLEVEL);
  gtk_container_add (GTK_CONTAINER (f->window), GTK_WIDGET (f->web_view));
  gtk_window_set_default_size (GTK_WINDOW (f->window), 400, 300);
  gtk_widget_show_all (f->window);
#endif

  /* data: TRUE for a bridge that does not inject the shim. */
  f->bridge = data != NULL ? g_object_new (SLIM_BRIDGE_TYPE_BRIDGE, "injects-shim", FALSE, NULL)
                           : slim_bridge_bridge_new ();
  g_signal_connect (f->bridge, "diagnostic", G_CALLBACK (on_diagnostic), f);
  g_assert_true (slim_bridge_bridge_register_method (f->bridge, "math.echo", echo_handler, NULL, NULL, &error));
  g_assert_true (slim_bridge_bridge_register_method (f->bridge, "math.fail", fail_handler, NULL, NULL, &error));
  g_assert_true (slim_bridge_bridge_register_method (f->bridge, "test.report", report_handler, f, NULL, &error));
  g_assert_no_error (error);
  /* The test pages' origins may use math and receive the app's messages;
   * the reports of every page reach the test. */
  g_assert_true (slim_bridge_bridge_set_allowed_origins (f->bridge, "math", test_origins, &error));
  g_assert_true (slim_bridge_bridge_allow_any_origin (f->bridge, "test", &error));
  g_assert_true (slim_bridge_bridge_set_delivery_allowed_origins (f->bridge, test_origins, &error));
  g_assert_no_error (error);
  g_assert_true (slim_bridge_bridge_attach (f->bridge, f->web_view, &error));
  g_assert_no_error (error);
}

static void
teardown (Fixture      *f,
          gconstpointer data)
{
  g_clear_object (&f->bridge);
#if SLIM_BRIDGE_WEBKIT_6
  gtk_window_destroy (GTK_WINDOW (f->window));
#else
  gtk_widget_destroy (f->window);
#endif
  while (g_main_context_iteration (NULL, FALSE))
    ;
  g_ptr_array_unref (f->reports);
  g_ptr_array_unref (f->origins);
  g_array_unref (f->diagnostics);
}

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

  outcome->result = slim_bridge_bridge_call_finish (SLIM_BRIDGE_BRIDGE (source), result, &outcome->error_data,
                                                    &outcome->error);
  outcome->done = TRUE;
}

static void
wait_for_call (CallOutcome *outcome)
{
  gboolean timed_out = FALSE;
  guint    timer = g_timeout_add_seconds (TIMEOUT_SECONDS, on_timeout, &timed_out);

  while (!outcome->done && !timed_out)
    g_main_context_iteration (NULL, TRUE);
  if (timed_out)
    g_error ("Timed out waiting for a call to the page");
  g_source_remove (timer);
}

static void
test_round_trip (Fixture      *f,
                 gconstpointer data)
{
  GError     *error = NULL;
  CallOutcome outcome = { 0 };
  gboolean    found_iframe = FALSE;

  webkit_web_view_load_html (f->web_view, page, BASE_URI);

  /* JS -> native: a result, an application error, and an unknown method. */
  wait_for_reports (f, 1);
  assert_contains (report (f, 0), "\"echo\":{\"a\":1,\"s\":\"\xc3\xa9\"}");
  assert_contains (report (f, 0), "\"failure\":{\"code\":1001,\"message\":\"Camera permission denied\","
                                  "\"data\":{\"permission\":\"camera\"}}");
  assert_contains (report (f, 0), "\"missing\":-32601");
  assert_contains (report (f, 0), "\"origin\":\"https://app.example\"");
  /* The relay reads the origin in its own world. */
  g_assert_cmpstr (g_ptr_array_index (f->origins, 0), ==, "https://app.example");

  /* Native -> JS: an event, and a call. */
  g_assert_true (slim_bridge_bridge_emit (f->bridge, "app.ping", "{\"x\":1}", &error));
  g_assert_no_error (error);
  slim_bridge_bridge_call (f->bridge, "page.double", "{\"n\":21}", -1, NULL, on_call_done, &outcome);
  wait_for_call (&outcome);
  g_assert_no_error (outcome.error);
  g_assert_cmpstr (outcome.result, ==, "{\"doubled\":42}");
  g_free (outcome.result);

  /* The ping report, and the cross-origin iframe's findings: it has neither
   * the handler nor the shim, and cannot reach the top document. */
  wait_for_reports (f, 3);
  for (guint i = 1; i < f->reports->len; i++)
    {
      const char *text = report (f, i);

      if (strstr (text, "\"iframe\"") != NULL)
        {
          assert_contains (text, "\"handler\":\"undefined\"");
          assert_contains (text, "\"shim\":\"undefined\"");
          assert_contains (text, "\"parentAccess\":false");
          found_iframe = TRUE;
        }
      else
        {
          assert_contains (text, "\"ping\":{\"x\":1}");
        }
    }
  g_assert_true (found_iframe);
}

static void
test_navigation (Fixture      *f,
                 gconstpointer data)
{
  CallOutcome outcome = { 0 };

  webkit_web_view_load_html (f->web_view, page, BASE_URI);
  wait_for_reports (f, 1);

  /* A call the page never answers is rejected when the page goes away. */
  slim_bridge_bridge_call (f->bridge, "page.never", NULL, 0, NULL, on_call_done, &outcome);
  webkit_web_view_load_html (f->web_view, page, "https://other.example/");
  wait_for_call (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  g_clear_error (&outcome.error);

  /* The new page runs its own handshake, with its own origin. */
  {
    guint    seen = f->reports->len;
    gboolean found = FALSE;

    while (!found)
      {
        wait_for_reports (f, seen + 1);
        for (; seen < f->reports->len; seen++)
          {
            if (strstr (report (f, seen), "\"origin\":\"https://other.example\"") != NULL)
              {
                g_assert_cmpstr (g_ptr_array_index (f->origins, seen), ==, "https://other.example");
                found = TRUE;
              }
          }
      }
  }
}

/* What the app sends right after starting the first load waits for the
 * page's handshake, across the load's commit, and then reaches the page. */
static void
test_queued_before_first_load (Fixture      *f,
                               gconstpointer data)
{
  GError     *error = NULL;
  CallOutcome outcome = { 0 };
  gboolean    found = FALSE;

  webkit_web_view_load_html (f->web_view, page, BASE_URI);
  g_assert_true (slim_bridge_bridge_emit (f->bridge, "app.ping", "{\"early\":true}", &error));
  g_assert_no_error (error);
  slim_bridge_bridge_call (f->bridge, "page.double", "{\"n\":5}", -1, NULL, on_call_done, &outcome);
  wait_for_call (&outcome);
  g_assert_no_error (outcome.error);
  g_assert_cmpstr (outcome.result, ==, "{\"doubled\":10}");
  g_free (outcome.result);
  while (!found)
    {
      for (guint i = 0; i < f->reports->len; i++)
        found = found || strstr (report (f, i), "\"ping\":{\"early\":true}") != NULL;
      if (!found)
        wait_for_reports (f, f->reports->len + 1);
    }
}

static gboolean
on_quiet_period (gpointer data)
{
  *(gboolean *) data = TRUE;
  return G_SOURCE_REMOVE;
}

typedef struct
{
  Fixture    *fixture;
  CallOutcome outcome;
  gboolean    replaced;
} Replacement;

/* The test page with the shim in it, for a bridge that does not inject it.
 * "</" is escaped so the shim cannot end its script element early. */
static char *
page_with_shim (void)
{
  GBytes *bytes = g_resources_lookup_data ("/net/project-flora/slimbridge/slimbridge.js", 0, NULL);
  char  **parts;
  char   *shim;
  char   *html;

  g_assert_nonnull (bytes);
  parts = g_strsplit (g_bytes_get_data (bytes, NULL), "</", -1);
  shim = g_strjoinv ("<\\/", parts);
  g_assert_true (g_str_has_prefix (page, "<!doctype html><html><body>"));
  html = g_strconcat ("<!doctype html><html><body><script>", shim, "</script>",
                      page + strlen ("<!doctype html><html><body>"), NULL);
  g_strfreev (parts);
  g_free (shim);
  g_bytes_unref (bytes);
  return html;
}

/* Runs after the bridge's own handler for the same commit: the committed
 * document has not announced itself yet. */
static void
on_commit_then_replace (WebKitWebView  *web_view,
                        WebKitLoadEvent load_event,
                        gpointer        user_data)
{
  Replacement *replacement = user_data;
  GError      *error = NULL;

  char *successor;

  if (load_event != WEBKIT_LOAD_COMMITTED || replacement->replaced)
    return;
  replacement->replaced = TRUE;
  g_assert_true (slim_bridge_bridge_emit (replacement->fixture->bridge, "app.ping", "{\"stale\":true}", &error));
  g_assert_no_error (error);
  slim_bridge_bridge_call (replacement->fixture->bridge, "page.double", "{\"n\":1}", -1, NULL, on_call_done,
                           &replacement->outcome);
  successor = page_with_shim ();
  webkit_web_view_load_html (web_view, successor, "https://next.example/");
  g_free (successor);
}

/* What the app queued for a document that is replaced before it connects
 * is its page's: rejected and dropped, never sent to the successor. The
 * first document has no shim (the bridge does not inject it), so it never
 * connects; the successor carries its own copy. */
static void
test_queue_of_replaced_page (Fixture      *f,
                             gconstpointer data)
{
  Replacement replacement = { f, { 0 }, FALSE };
  gulong      handler = g_signal_connect (f->web_view, "load-changed", G_CALLBACK (on_commit_then_replace), &replacement);
  gboolean    found = FALSE;
  gboolean    quiet = FALSE;

  webkit_web_view_load_html (f->web_view, "<!doctype html><html><body>No shim</body></html>", BASE_URI);
  wait_for_call (&replacement.outcome);
  g_assert_error (replacement.outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  g_clear_error (&replacement.outcome.error);
  g_signal_handler_disconnect (f->web_view, handler);

  /* The successor connects, and never gets the event. */
  while (!found)
    {
      for (guint i = 0; i < f->reports->len; i++)
        found = found || strstr (report (f, i), "\"origin\":\"https://next.example\"") != NULL;
      if (!found)
        wait_for_reports (f, f->reports->len + 1);
    }
  g_timeout_add_seconds (1, on_quiet_period, &quiet);
  while (!quiet)
    g_main_context_iteration (NULL, TRUE);
  for (guint i = 0; i < f->reports->len; i++)
    g_assert_null (strstr (report (f, i), "\"stale\""));
}

static void
release_on_drop (SlimBridgeBridge        *bridge,
                 SlimBridgeDiagnosticKind kind,
                 const char              *message,
                 gpointer                 user_data)
{
  Fixture *f = user_data;

  if (kind == SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED && f->bridge != NULL)
    g_clear_object (&f->bridge); /* the last reference */
}

static void
on_title_changed (WebKitWebView *web_view,
                  GParamSpec    *pspec,
                  gpointer       user_data)
{
  if (g_strcmp0 (webkit_web_view_get_title (web_view), "ready") == 0)
    *(gboolean *) user_data = TRUE;
}

/* The app may release the bridge from a diagnostic that a commit raises
 * (a queued event dropped with its page). Run under ASan, this checks
 * that nothing touches the bridge afterwards, and that the bridge is
 * finalized then. */
static void
test_release_from_diagnostic (Fixture      *f,
                              gconstpointer data)
{
  /* No shim: the first document never sends a hello, so the event stays
   * queued. It shows in its title that slimbridge.ready reached it, which
   * the bridge sends only after the relay's token check has finished. */
  static const char first[] =
      "<!doctype html><script>window.__slimbridgeReceive = (text) => {"
      " if (text.includes('slimbridge.ready')) document.title = 'ready'; };</script>";
  GError  *error = NULL;
  gboolean ready = FALSE;
  gboolean timed_out = FALSE;
  gpointer weak = f->bridge;
  gulong   handler = g_signal_connect (f->web_view, "notify::title", G_CALLBACK (on_title_changed), &ready);
  guint    timer;

  g_object_add_weak_pointer (G_OBJECT (f->bridge), &weak);
  g_signal_connect (f->bridge, "diagnostic", G_CALLBACK (release_on_drop), f);
  webkit_web_view_load_html (f->web_view, first, BASE_URI);
  g_assert_true (slim_bridge_bridge_emit (f->bridge, "app.ping", NULL, &error));
  g_assert_no_error (error);
  timer = g_timeout_add_seconds (TIMEOUT_SECONDS, on_timeout, &timed_out);
  while (!ready && !timed_out)
    g_main_context_iteration (NULL, TRUE);
  g_assert_false (timed_out);
  g_signal_handler_disconnect (f->web_view, handler);

  /* The second document's commit drops the event; the diagnostic releases
   * the last reference, and the bridge is finalized. */
  webkit_web_view_load_html (f->web_view, "<!doctype html><p>Second</p>", BASE_URI);
  while (weak != NULL && !timed_out)
    g_main_context_iteration (NULL, TRUE);
  g_assert_false (timed_out);
  g_assert_null (f->bridge);
  g_source_remove (timer);
}

/* The callback of a call that detach rejects: it finishes the call, records
 * whether it was rejected with -32004, and releases the test's last
 * reference to the bridge, like an app's cleanup. */
typedef struct
{
  Fixture *fixture;
  gboolean called;
  gboolean rejected;
} ReleaseOutcome;

static void
on_call_release (GObject      *source,
                 GAsyncResult *result,
                 gpointer      user_data)
{
  ReleaseOutcome *outcome = user_data;
  GError         *error = NULL;
  char           *error_data = NULL;
  char           *value = slim_bridge_bridge_call_finish (SLIM_BRIDGE_BRIDGE (source), result, &error_data,
                                                          &error);

  g_free (value);
  g_free (error_data);
  outcome->called = TRUE;
  outcome->rejected = error != NULL && error->domain == SLIM_BRIDGE_PROTOCOL_ERROR && error->code == SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED;
  g_clear_error (&error);
  g_clear_object (&outcome->fixture->bridge); /* the last reference */
}

typedef struct
{
  SlimBridgeBridge *bridge;
  gboolean          done;
} DetachJob;

static gboolean
run_detach (gpointer data)
{
  DetachJob *job = data;

  slim_bridge_bridge_detach (job->bridge);
  job->done = TRUE;
  return G_SOURCE_REMOVE;
}

/* The app may release the bridge from the callback of a call that detach
 * rejects: GLib runs that callback right there when the detach happens in
 * a main loop iteration. Run under ASan, this checks that nothing touches
 * the bridge or its core afterwards, and that the bridge is finalized
 * then. */
static void
test_release_from_call_on_detach (Fixture      *f,
                                  gconstpointer data)
{
  ReleaseOutcome outcome = { f, FALSE, FALSE };
  DetachJob      job = { f->bridge, FALSE };
  gpointer       weak = f->bridge;
  gboolean       timed_out = FALSE;
  guint          timer;

  webkit_web_view_load_html (f->web_view, page, BASE_URI);
  wait_for_reports (f, 1);

  /* A call the page never answers: detach rejects it, and its callback
   * runs inside the detach and releases the test's last reference. */
  slim_bridge_bridge_call (f->bridge, "page.never", NULL, 0, NULL, on_call_release, &outcome);
  g_object_add_weak_pointer (G_OBJECT (f->bridge), &weak);

  /* Detach from a main loop iteration, so GLib runs the rejected call's
   * callback inside the detach. */
  g_idle_add (run_detach, &job);
  timer = g_timeout_add_seconds (TIMEOUT_SECONDS, on_timeout, &timed_out);
  while (!job.done && !timed_out)
    g_main_context_iteration (NULL, TRUE);
  g_assert_false (timed_out);
  g_source_remove (timer);
  g_assert_true (outcome.called);
  g_assert_true (outcome.rejected);
  g_assert_null (f->bridge);
  g_assert_null (weak);
}

typedef struct
{
  Fixture *fixture;
} RemovalJob;

static gboolean
remove_web_view (gpointer data)
{
  RemovalJob *job = data;

#if SLIM_BRIDGE_WEBKIT_6
  gtk_window_set_child (GTK_WINDOW (job->fixture->window), NULL);
#else
  gtk_container_remove (GTK_CONTAINER (job->fixture->window), GTK_WIDGET (job->fixture->web_view));
#endif
  return G_SOURCE_REMOVE;
}

/* Destroying the web view detaches the bridge like an explicit detach
 * does, so the same release must not free the bridge or its core while
 * the detach still uses them. Run under ASan, this checks that nothing
 * touches them afterwards, and that the bridge is finalized then. */
static void
test_release_from_call_on_web_view_gone (Fixture      *f,
                                         gconstpointer data)
{
  ReleaseOutcome outcome = { f, FALSE, FALSE };
  RemovalJob     job = { f };
  gpointer       weak = f->bridge;
  gboolean       timed_out = FALSE;
  guint          timer;

  webkit_web_view_load_html (f->web_view, page, BASE_URI);
  wait_for_reports (f, 1);
  slim_bridge_bridge_call (f->bridge, "page.never", NULL, 0, NULL, on_call_release, &outcome);
  g_object_add_weak_pointer (G_OBJECT (f->bridge), &weak);

  /* Remove the web view from a main loop iteration: once it is finalized,
   * on_web_view_gone detaches, and the rejected call's callback runs inside
   * the detach, releasing the last reference. The call's delivery may still
   * be in flight, and it keeps the view alive until it completes, so the
   * finalization can land a little later: wait for the callback itself. */
  g_idle_add (remove_web_view, &job);
  timer = g_timeout_add_seconds (TIMEOUT_SECONDS, on_timeout, &timed_out);
  while (!outcome.called && !timed_out)
    g_main_context_iteration (NULL, TRUE);
  g_assert_false (timed_out);
  g_source_remove (timer);
  g_assert_true (outcome.called);
  g_assert_true (outcome.rejected);
  g_assert_null (f->bridge);
  g_assert_null (weak);
}

/* A second view shares the attached view's user content manager: it gets the
 * scripts too, but the bridge serves only the attached view. */
static void
test_shared_manager (Fixture      *f,
                     gconstpointer data)
{
  WebKitWebView *other = WEBKIT_WEB_VIEW (g_object_new (WEBKIT_TYPE_WEB_VIEW, "user-content-manager",
                                                        webkit_web_view_get_user_content_manager (f->web_view),
                                                        NULL));
  GtkWidget     *window;
  CallOutcome    outcome = { 0 };
  gboolean       quiet = FALSE;
  gboolean       stale = FALSE;

#if SLIM_BRIDGE_WEBKIT_6
  window = gtk_window_new ();
  gtk_window_set_child (GTK_WINDOW (window), GTK_WIDGET (other));
  gtk_window_present (GTK_WINDOW (window));
#else
  window = gtk_window_new (GTK_WINDOW_TOPLEVEL);
  gtk_container_add (GTK_CONTAINER (window), GTK_WIDGET (other));
  gtk_widget_show_all (window);
#endif

  /* The other view loads first, so its relay announces itself first. */
  webkit_web_view_load_html (other, page, "https://other.example/");
  webkit_web_view_load_html (f->web_view, page, BASE_URI);
  wait_for_reports (f, 1);
  assert_contains (report (f, 0), "\"origin\":\"https://app.example\"");
  slim_bridge_bridge_call (f->bridge, "page.double", "{\"n\":2}", -1, NULL, on_call_done, &outcome);
  wait_for_call (&outcome);
  g_assert_no_error (outcome.error);
  g_assert_cmpstr (outcome.result, ==, "{\"doubled\":4}");
  g_free (outcome.result);

  /* The other view's page never connects, so it never reports. */
  g_timeout_add_seconds (2, on_quiet_period, &quiet);
  while (!quiet)
    g_main_context_iteration (NULL, TRUE);
  for (guint i = 0; i < f->reports->len; i++)
    g_assert_null (strstr (report (f, i), "other.example"));
  for (guint i = 0; i < f->diagnostics->len; i++)
    stale = stale || g_array_index (f->diagnostics, SlimBridgeDiagnosticKind, i) == SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT;
  g_assert_true (stale);

#if SLIM_BRIDGE_WEBKIT_6
  gtk_window_destroy (GTK_WINDOW (window));
#else
  gtk_widget_destroy (window);
#endif
}

/* A page from an origin on neither allowlist: it connects, but its calls
 * to math get -32000, registered or not, and the app's events and calls do
 * not reach it. */
static const char refused_page[] =
    "<!doctype html><html><body><script>\n"
    "(async () => {\n"
    "  const bridge = SlimBridge.bridge;\n"
    "  const report = (value) => bridge.call('test.report', value);\n"
    "  bridge.handle('page.double', (params) => ({ doubled: params.n * 2 }));\n"
    "  bridge.on('app.ping', (data) => { report({ ping: true }); });\n"
    "  await bridge.whenConnected();\n"
    "  const codes = [];\n"
    "  for (const method of ['math.echo', 'math.missing']) {\n"
    "    try { await bridge.call(method); codes.push('ok'); } catch (error) { codes.push(error.code); }\n"
    "  }\n"
    "  await report({ codes, origin: location.origin });\n"
    "})();\n"
    "</script></body></html>";

static gboolean
has_diagnostic (Fixture                 *f,
                SlimBridgeDiagnosticKind kind)
{
  for (guint i = 0; i < f->diagnostics->len; i++)
    {
      if (g_array_index (f->diagnostics, SlimBridgeDiagnosticKind, i) == kind)
        return TRUE;
    }
  return FALSE;
}

static void
test_origin_not_allowed (Fixture      *f,
                         gconstpointer data)
{
  GError     *error = NULL;
  CallOutcome outcome = { 0 };
  gboolean    quiet = FALSE;

  webkit_web_view_load_html (f->web_view, refused_page, "https://evil.example/");
  wait_for_reports (f, 1);
  assert_contains (report (f, 0), "\"codes\":[-32000,-32000]");
  g_assert_cmpstr (g_ptr_array_index (f->origins, 0), ==, "https://evil.example");
  g_assert_true (has_diagnostic (f, SLIM_BRIDGE_DIAGNOSTIC_ORIGIN_NOT_ALLOWED));

  /* Not on the delivery allowlist: the event is dropped, the call fails. */
  g_assert_true (slim_bridge_bridge_emit (f->bridge, "app.ping", NULL, &error));
  g_assert_no_error (error);
  g_assert_true (has_diagnostic (f, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED));
  slim_bridge_bridge_call (f->bridge, "page.double", "{\"n\":1}", -1, NULL, on_call_done, &outcome);
  wait_for_call (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  g_clear_error (&outcome.error);
  g_timeout_add_seconds (1, on_quiet_period, &quiet);
  while (!quiet)
    g_main_context_iteration (NULL, TRUE);
  g_assert_cmpuint (f->reports->len, ==, 1);
}

/* A minimal HTTP server for the redirect tests (issue #319): the load_html
 * pages cannot produce a real redirect, and a document is judged by the
 * origin it ends at, so the tests need a real 302 over real HTTP. It runs on
 * a background thread that touches no GLib objects: blocking sockets with a
 * poll timeout, so a stop is prompt. One request per connection, and every
 * response closes the connection. The pages belong to the server and are
 * freed with it. */

typedef struct
{
  char *path;     /* owned */
  int   status;   /* 200 or 302 */
  char *body;     /* owned; the body of a 200 */
  char *location; /* owned; the URL a 302 points to */
} ServerPage;

typedef struct
{
  int      listen_fd;
  guint16  port;
  char    *origin; /* "http://127.0.0.1:port", as the bridge reports it */
  GThread *thread;
  GArray  *pages; /* ServerPage */
  gint     stopping;
} TestServer;

static TestServer *
test_server_new (void)
{
  TestServer *server = g_new0 (TestServer, 1);
  server->pages = g_array_new (FALSE, FALSE, sizeof (ServerPage));
  int fd = socket (AF_INET, SOCK_STREAM, 0);
  g_assert_cmpint (fd, >=, 0);
  int reuse = 1;
  setsockopt (fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof (reuse));
  struct sockaddr_in address;
  memset (&address, 0, sizeof (address));
  address.sin_family = AF_INET;
  g_assert_cmpint (inet_pton (AF_INET, "127.0.0.1", &address.sin_addr), ==, 1);
  address.sin_port = 0;
  g_assert_cmpint (bind (fd, (struct sockaddr *) &address, sizeof (address)), ==, 0);
  socklen_t length = sizeof (address);
  g_assert_cmpint (getsockname (fd, (struct sockaddr *) &address, &length), ==, 0);
  g_assert_cmpint (listen (fd, 8), ==, 0);
  server->listen_fd = fd;
  server->port = ntohs (address.sin_port);
  server->origin = g_strdup_printf ("http://127.0.0.1:%u", (unsigned int) server->port);
  return server;
}

static void
test_server_serve_page (TestServer *server,
                        const char *path,
                        int         status,
                        const char *body,
                        const char *location)
{
  ServerPage entry;
  entry.path = g_strdup (path);
  entry.status = status;
  entry.body = g_strdup (body);
  entry.location = g_strdup (location);
  g_array_append_val (server->pages, entry);
}

static void
respond (int         client,
         GArray     *pages,
         const char *path)
{
  ServerPage *found = NULL;
  for (guint i = 0; i < pages->len && found == NULL; i++)
    {
      ServerPage *entry = &g_array_index (pages, ServerPage, i);
      if (g_strcmp0 (entry->path, path) == 0)
        found = entry;
    }
  char *message;
  if (found != NULL && found->status == 302)
    {
      message = g_strdup_printf ("HTTP/1.1 302 Found\r\nLocation: %s\r\nContent-Length: 0\r\n"
                                 "Connection: close\r\n\r\n",
                                 found->location);
    }
  else if (found != NULL)
    {
      message = g_strdup_printf ("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"
                                 "Content-Length: %lu\r\nConnection: close\r\n\r\n%s",
                                 (unsigned long) strlen (found->body != NULL ? found->body : ""),
                                 found->body != NULL ? found->body : "");
    }
  else
    {
      message = g_strdup ("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    }
  size_t length = strlen (message);
  size_t sent = 0;
  while (sent < length)
    {
      /* MSG_NOSIGNAL: a client that cancels while the response is being sent
       * must not end the process with SIGPIPE; the write fails with EPIPE
       * instead, which the loop handles. */
      ssize_t written = send (client, message + sent, length - sent, MSG_NOSIGNAL);
      if (written <= 0)
        break; /* the client went away */
      sent += (size_t) written;
    }
  g_free (message);
}

static void
serve_client (int     client,
              GArray *pages)
{
  /* A client that connects but never sends must not block the loop. */
  struct timeval receive_timeout;
  receive_timeout.tv_sec = 2;
  receive_timeout.tv_usec = 0;
  setsockopt (client, SOL_SOCKET, SO_RCVTIMEO, &receive_timeout, sizeof (receive_timeout));
  char    buffer[8192];
  ssize_t received = recv (client, buffer, sizeof (buffer) - 1, 0);
  if (received <= 0)
    return;
  buffer[received] = '\0';
  char *line_end = strstr (buffer, "\r\n");
  if (line_end == NULL)
    return;
  *line_end = '\0';
  /* The request line: METHOD SP PATH SP VERSION. */
  char *path = strchr (buffer, ' ');
  if (path == NULL)
    return;
  path++;
  char *end = strchr (path, ' ');
  if (end != NULL)
    *end = '\0';
  respond (client, pages, path);
}

static gpointer
serve (gpointer data)
{
  TestServer *server = data;
  while (!g_atomic_int_get (&server->stopping))
    {
      struct pollfd watch;
      watch.fd = server->listen_fd;
      watch.events = POLLIN;
      watch.revents = 0;
      int ready = poll (&watch, 1, 200);
      if (ready < 0)
        break; /* the listener went away: the run ends */
      if (ready == 0)
        continue; /* a timeout: recheck the stopping flag */
      int client = accept (server->listen_fd, NULL, NULL);
      if (client >= 0)
        {
          serve_client (client, server->pages);
          close (client);
        }
    }
  return NULL;
}

static void
test_server_start (TestServer *server)
{
  server->thread = g_thread_new ("slimbridge-test-server", serve, server);
}

static void
test_server_stop (TestServer *server)
{
  g_atomic_int_set (&server->stopping, 1);
  g_thread_join (server->thread);
  close (server->listen_fd);
  for (guint i = 0; i < server->pages->len; i++)
    {
      ServerPage *entry = &g_array_index (server->pages, ServerPage, i);
      g_free (entry->path);
      g_free (entry->body);
      g_free (entry->location);
    }
  g_array_free (server->pages, TRUE);
  g_free (server->origin);
  g_free (server);
}

/* The page of the redirect tests: it calls math.echo, reports the codes and
 * its own origin, listens for app.ping, and handles page.double, like the
 * page above. It is served over real HTTP by the local server, so a redirect
 * can move the document to another origin. */
static const char redirect_page[] =
    "<!doctype html><html><body><script>\n"
    "(async () => {\n"
    "  const bridge = SlimBridge.bridge;\n"
    "  const report = (value) => bridge.call('test.report', value);\n"
    "  bridge.handle('page.double', (params) => ({ doubled: params.n * 2 }));\n"
    "  bridge.on('app.ping', (data) => { report({ ping: true }); });\n"
    "  await bridge.whenConnected();\n"
    "  let codes;\n"
    "  try {\n"
    "    await bridge.call('math.echo', { n: 1 });\n"
    "    codes = ['ok'];\n"
    "  } catch (error) {\n"
    "    codes = [error.code];\n"
    "  }\n"
    "  await report({ codes, origin: location.origin });\n"
    "})();\n"
    "</script></body></html>";

/* A redirect from an allowed origin does not lend its origin (issue #319):
 * the document ends at another origin, and its requests and delivery are
 * judged by that origin, not by the URL the navigation started with, as the
 * Windows tests of #57 pin. */
static void
test_redirect_from_an_allowed_origin (Fixture      *f,
                                      gconstpointer data)
{
  GError     *error = NULL;
  CallOutcome outcome = { 0 };
  gboolean    quiet = FALSE;

  TestServer *other = test_server_new ();
  test_server_serve_page (other, "/plain.html", 200, redirect_page, NULL);
  char       *location = g_strdup_printf ("%s/plain.html", other->origin);
  TestServer *allowed = test_server_new ();
  test_server_serve_page (allowed, "/redirect", 302, NULL, location);
  g_free (location);
  test_server_start (other);
  test_server_start (allowed);

  /* The math and delivery allowlists name the allowed origin only. */
  const char *math_origins[] = { allowed->origin, NULL };
  g_assert_true (slim_bridge_bridge_set_allowed_origins (f->bridge, "math", math_origins, &error));
  g_assert_no_error (error);
  g_assert_true (slim_bridge_bridge_set_delivery_allowed_origins (f->bridge, math_origins, &error));
  g_assert_no_error (error);

  /* The navigation starts at the allowed origin and ends at the other one. */
  char *start = g_strdup_printf ("%s/redirect", allowed->origin);
  webkit_web_view_load_uri (f->web_view, start);
  g_free (start);

  wait_for_reports (f, 1);
  assert_contains (report (f, 0), "\"codes\":[-32000]");
  char *origin = g_strdup_printf ("\"origin\":\"%s\"", other->origin);
  assert_contains (report (f, 0), origin);
  g_free (origin);
  g_assert_cmpstr (g_ptr_array_index (f->origins, 0), ==, other->origin);
  g_assert_true (has_diagnostic (f, SLIM_BRIDGE_DIAGNOSTIC_ORIGIN_NOT_ALLOWED));

  /* Not on the delivery allowlist: the event is dropped, the call fails. */
  g_assert_true (slim_bridge_bridge_emit (f->bridge, "app.ping", NULL, &error));
  g_assert_no_error (error);
  g_assert_true (has_diagnostic (f, SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED));
  slim_bridge_bridge_call (f->bridge, "page.double", "{\"n\":1}", -1, NULL, on_call_done, &outcome);
  wait_for_call (&outcome);
  g_assert_error (outcome.error, SLIM_BRIDGE_PROTOCOL_ERROR, SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED);
  g_clear_error (&outcome.error);
  g_timeout_add_seconds (1, on_quiet_period, &quiet);
  while (!quiet)
    g_main_context_iteration (NULL, TRUE);
  g_assert_cmpuint (f->reports->len, ==, 1);

  test_server_stop (allowed);
  test_server_stop (other);
}

/* A redirect to an allowed origin is served (issue #319): the navigation
 * starts outside the allowlists and ends at the allowed origin, and the
 * document is served like any other page of it. */
static void
test_redirect_to_an_allowed_origin_is_served (Fixture      *f,
                                              gconstpointer data)
{
  GError     *error = NULL;
  CallOutcome outcome = { 0 };

  TestServer *allowed = test_server_new ();
  test_server_serve_page (allowed, "/plain.html", 200, redirect_page, NULL);
  char       *location = g_strdup_printf ("%s/plain.html", allowed->origin);
  TestServer *other = test_server_new ();
  test_server_serve_page (other, "/redirect", 302, NULL, location);
  g_free (location);
  test_server_start (other);
  test_server_start (allowed);

  const char *math_origins[] = { allowed->origin, NULL };
  g_assert_true (slim_bridge_bridge_set_allowed_origins (f->bridge, "math", math_origins, &error));
  g_assert_no_error (error);
  g_assert_true (slim_bridge_bridge_set_delivery_allowed_origins (f->bridge, math_origins, &error));
  g_assert_no_error (error);

  /* The navigation starts outside the allowlists and ends at the allowed
   * origin. */
  char *start = g_strdup_printf ("%s/redirect", other->origin);
  webkit_web_view_load_uri (f->web_view, start);
  g_free (start);

  wait_for_reports (f, 1);
  assert_contains (report (f, 0), "\"codes\":[\"ok\"]");
  char *origin = g_strdup_printf ("\"origin\":\"%s\"", allowed->origin);
  assert_contains (report (f, 0), origin);
  g_free (origin);
  g_assert_cmpstr (g_ptr_array_index (f->origins, 0), ==, allowed->origin);
  g_assert_false (has_diagnostic (f, SLIM_BRIDGE_DIAGNOSTIC_ORIGIN_NOT_ALLOWED));

  /* Delivery reaches the document: the event arrives, and the call is
   * answered. */
  g_assert_true (slim_bridge_bridge_emit (f->bridge, "app.ping", NULL, &error));
  g_assert_no_error (error);
  wait_for_reports (f, 2);
  assert_contains (report (f, 1), "\"ping\":true");
  slim_bridge_bridge_call (f->bridge, "page.double", "{\"n\":21}", -1, NULL, on_call_done, &outcome);
  wait_for_call (&outcome);
  g_assert_no_error (outcome.error);
  g_assert_cmpstr (outcome.result, ==, "{\"doubled\":42}");
  g_free (outcome.result);

  test_server_stop (allowed);
  test_server_stop (other);
}

/* The script of test_oversized_message_not_held, in the relay's world: a
 * presence notice for a token that is not the relay's, then a message one
 * byte over the default 1 MiB limit (1048576) for that token. */
static const char oversized_script[] = "(() => {"
                                       "  const post = (message) => window.webkit.messageHandlers.slimbridge.postMessage(message);"
                                       "  post({ token: 'oversized-test', origin: self.origin });"
                                       "  post({ token: 'oversized-test', origin: self.origin, text: 'x'.repeat(1048577) });"
                                       "  return true;"
                                       "})()";

/* The script only queues the two posts and returns true; the test waits for
 * the diagnostic, so the result is released here. */
static void
on_relay_script (GObject      *source,
                 GAsyncResult *result,
                 gpointer      user_data)
{
  JSCValue *value = webkit_web_view_call_async_javascript_function_finish (WEBKIT_WEB_VIEW (source), result, NULL);

  g_clear_object (&value);
}

/* An oversized message that arrives while its document is being checked is
 * dropped at once, with the MESSAGE_TOO_LARGE report, and never held until
 * the check ends (#317). */
static void
test_oversized_message_not_held (Fixture      *f,
                                 gconstpointer data)
{
  gboolean timed_out = FALSE;
  guint    timer;

  webkit_web_view_load_html (f->web_view, page, BASE_URI);
  wait_for_reports (f, 1);

  /* Both posts are delivered in order, before the notice's token check
   * completes, so the message meets the hold of a document under check. The
   * check then finds that the token is not the relay's, and drops the
   * document. */
  webkit_web_view_call_async_javascript_function (f->web_view, oversized_script, -1, NULL, "slimbridge", NULL, NULL,
                                                  on_relay_script, NULL);
  timer = g_timeout_add_seconds (TIMEOUT_SECONDS, on_timeout, &timed_out);
  while (!has_diagnostic (f, SLIM_BRIDGE_DIAGNOSTIC_MESSAGE_TOO_LARGE) && !timed_out)
    g_main_context_iteration (NULL, TRUE);
  g_assert_false (timed_out);
  g_source_remove (timer);
}

static void
test_attach_rules (void)
{
  WebKitWebView    *web_view = WEBKIT_WEB_VIEW (g_object_ref_sink (webkit_web_view_new ()));
  SlimBridgeBridge *first = slim_bridge_bridge_new ();
  SlimBridgeBridge *second = slim_bridge_bridge_new ();
  GError           *error = NULL;

  g_assert_true (slim_bridge_is_supported ());
  g_assert_true (slim_bridge_bridge_attach (first, web_view, &error));
  g_assert_no_error (error);
  /* Once per bridge, and one bridge per user content manager. */
  g_assert_false (slim_bridge_bridge_attach (first, web_view, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_STATE);
  g_clear_error (&error);
  g_assert_false (slim_bridge_bridge_attach (second, web_view, &error));
  g_assert_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_STATE);
  g_clear_error (&error);
  /* After a detach, the manager takes a new bridge. */
  slim_bridge_bridge_detach (first);
  g_assert_true (slim_bridge_bridge_attach (second, web_view, &error));
  g_assert_no_error (error);
  g_object_unref (first);
  g_object_unref (second);
  g_object_unref (web_view);
}

int
main (int    argc,
      char **argv)
{
  g_test_init (&argc, &argv, NULL);
  /* GTK and WebKit warn about their environment (no accessibility bus, no
   * GPU); only criticals fail the test. */
  g_log_set_always_fatal (G_LOG_FATAL_MASK | G_LOG_LEVEL_CRITICAL);
#if SLIM_BRIDGE_WEBKIT_6
  gtk_init ();
#else
  gtk_init (&argc, &argv);
#endif
  g_test_add ("/webview/round-trip", Fixture, NULL, setup, test_round_trip, teardown);
  g_test_add ("/webview/navigation", Fixture, NULL, setup, test_navigation, teardown);
  g_test_add ("/webview/queued-before-first-load", Fixture, NULL, setup, test_queued_before_first_load, teardown);
  g_test_add ("/webview/queue-of-replaced-page", Fixture, GINT_TO_POINTER (TRUE), setup, test_queue_of_replaced_page,
              teardown);
  g_test_add ("/webview/release-from-diagnostic", Fixture, GINT_TO_POINTER (TRUE), setup,
              test_release_from_diagnostic, teardown);
  g_test_add ("/webview/release-from-call-on-detach", Fixture, NULL, setup,
              test_release_from_call_on_detach, teardown);
  g_test_add ("/webview/release-from-call-on-web-view-gone", Fixture, NULL, setup,
              test_release_from_call_on_web_view_gone, teardown);
  g_test_add ("/webview/shared-manager", Fixture, NULL, setup, test_shared_manager, teardown);
  g_test_add ("/webview/origin-not-allowed", Fixture, NULL, setup, test_origin_not_allowed, teardown);
  g_test_add ("/webview/redirect-from-an-allowed-origin", Fixture, NULL, setup,
              test_redirect_from_an_allowed_origin, teardown);
  g_test_add ("/webview/redirect-to-an-allowed-origin", Fixture, NULL, setup,
              test_redirect_to_an_allowed_origin_is_served, teardown);
  g_test_add ("/webview/oversized-message-not-held", Fixture, NULL, setup, test_oversized_message_not_held, teardown);
  g_test_add_func ("/webview/attach-rules", test_attach_rules);
  return g_test_run ();
}
