/*
 * The Linux example app (#52): one window with a WebKitWebView, showing the
 * SlimBridge WebKitGTK adapter at work (examples/linux/README.md):
 *
 * - a page -> app call: the page calls demo.add and demo.status
 * - an app -> page event: "Emit demo.tick" sends a demo.tick event
 * - an app -> page call: "Call page.getState" runs a method the page registered
 * - the origin allowlist: the demo module allows the page's origin,
 *   example://local, and nothing else
 *
 * The page is served through a custom scheme handler, like the Apple example
 * and the conformance harness, so it has a real origin the allowlist can
 * name: a file:// page has an opaque origin and matches no entry.
 *
 * It is a target of the linux/ Meson project (linux/meson.build), built for
 * both WebKitGTK APIs: SLIM_BRIDGE_WEBKIT_6 picks the API and the GTK version
 * (webkitgtk-6.0 with GTK 4, webkit2gtk-4.1 with GTK 3), and EXAMPLE_WEB_DIR
 * points at the web/ folder in the source tree.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#if SLIM_BRIDGE_WEBKIT_6
#include <webkit/webkit.h>
#else
#include <webkit2/webkit2.h>
#endif

#include <gtk/gtk.h>
#include <json-glib/json-glib.h>
#include <slimbridge/slimbridge.h>

#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

/* The scheme the page is served through, as the Apple example serves its
 * page: the page then has a tuple origin the allowlist can name. */
#define SCHEME "example"
#define PAGE_ORIGIN SCHEME "://" "local"
#define PAGE_URL PAGE_ORIGIN "/index.html"

#define APP_ID "org.projectflora.slimbridge.Example"

/* Application errors use codes outside the protocol's reserved range (spec
 * section 9.2); code 1 is this app's. */
#define BAD_PARAMS_CODE 1

/* The page sends integers within +/- (2^53 - 1), what a JavaScript number
 * holds exactly, and checks before sending; the app checks again, so the sum
 * cannot overflow a gint64. */
#define MAX_INTEGER 9007199254740991.0

/* The app's state, shared by every callback. One window at a time; the
 * process ends with the window, and the bridge lives as long as it. */
typedef struct {
  SlimBridgeBridge *bridge;
  GtkWidget        *window;
  GtkWidget        *emit_button;
  GtkWidget        *call_button;
  GtkTextBuffer    *log; /* the log view's buffer */
  int               tick_count;
} App;

static App app;

/* Appends a line to the log view. Runs on the main thread: the bridge's call
 * callbacks run there too (linux/README.md, "Threads"). */
G_GNUC_PRINTF (2, 3)
static void
log_line (App        *a,
          const char *format,
          ...)
{
  char       *text;
  va_list     args;
  GtkTextIter end;

  va_start (args, format);
  text = g_strdup_vprintf (format, args);
  va_end (args);
  gtk_text_buffer_get_end_iter (a->log, &end);
  gtk_text_buffer_insert (a->log, &end, text, -1);
  gtk_text_buffer_insert (a->log, &end, "\n", 1);
  g_free (text);
}

/* Protocol problems, such as a refused request; nothing reported here
 * reaches the page. */
static void
on_diagnostic (SlimBridgeBridge        *bridge,
               SlimBridgeDiagnosticKind kind,
               const char              *message,
               gpointer                 user_data)
{
  App *a = user_data;

  log_line (a, "diagnostic %d: %s", kind, message);
}

/* Reads a member that must hold an integer within the range a JavaScript
 * number holds exactly. json-glib parses numbers as int64 or double;
 * anything else - a string, a boolean, a fraction, a number too large - is
 * refused. */
static gboolean
read_integer_member (JsonObject *object,
                     const char  *name,
                     gint64      *out)
{
  JsonNode *node;
  GType     type;
  GValue    value = G_VALUE_INIT;
  gboolean  ok = FALSE;

  if (!json_object_has_member (object, name))
    return FALSE;
  node = json_object_get_member (object, name);
  /* Only a scalar can be a number; asking the type of an object, an array,
   * or null would warn. */
  if (!JSON_NODE_HOLDS_VALUE (node))
    return FALSE;
  type = json_node_get_value_type (node);
  if (type == G_TYPE_INT64 || type == G_TYPE_DOUBLE) {
    json_node_get_value (node, &value);
    if (type == G_TYPE_INT64) {
      gint64 integer = g_value_get_int64 (&value);

      ok = integer <= (gint64) MAX_INTEGER && integer >= -(gint64) MAX_INTEGER;
      if (ok)
        *out = integer;
    } else {
      gdouble number = g_value_get_double (&value);

      /* The range check comes first, so the cast below cannot overflow. */
      ok = number >= -MAX_INTEGER && number <= MAX_INTEGER && number == (gint64) number;
      if (ok)
        *out = (gint64) number;
    }
    g_value_unset (&value);
  }
  return ok;
}

static void
answer_bad_params (SlimBridgeInvocation *invocation)
{
  slim_bridge_invocation_return_error (invocation, BAD_PARAMS_CODE,
                                       "demo.add expects a JSON object with integer members a and b",
                                       NULL);
}

/* A page -> app call with params: the page sends { a, b }, the app answers
 * with the sum. A plain + would wrap around; answer with an application
 * error instead, like the other examples. */
static void
add_handler (SlimBridgeBridge     *bridge,
             SlimBridgeInvocation *invocation,
             gpointer              user_data)
{
  const char *params = slim_bridge_invocation_get_params (invocation);
  JsonParser *parser = json_parser_new ();
  JsonNode   *root;
  JsonObject *object;
  gint64      a = 0;
  gint64      b = 0;
  GError     *error = NULL;
  char       *result;

  /* The bridge checked the params text before calling the handler, so the
   * parse cannot fail in a normal run. */
  if (!json_parser_load_from_data (parser, params, -1, &error)) {
    g_clear_error (&error);
    answer_bad_params (invocation);
    g_object_unref (parser);
    return;
  }
  root = json_parser_get_root (parser);
  object = root != NULL && JSON_NODE_HOLDS_OBJECT (root) ? json_node_get_object (root) : NULL;
  if (object == NULL || !read_integer_member (object, "a", &a) || !read_integer_member (object, "b", &b)) {
    answer_bad_params (invocation);
    g_object_unref (parser);
    return;
  }
  /* JSON text out is built by hand: the bridge checks it before sending
   * (linux/README.md, "Usage"). The result is the plain number the page
   * expects. */
  result = g_strdup_printf ("%lld", (long long) (a + b));
  slim_bridge_invocation_return_result (invocation, result);
  g_free (result);
  g_object_unref (parser);
}

/* A page -> app call without params: what the page shows as platform info. */
static void
status_handler (SlimBridgeBridge     *bridge,
                SlimBridgeInvocation *invocation,
                gpointer              user_data)
{
  char *result;

  result = g_strdup_printf ("{\"platform\":\"Linux\",\"webkitgtk\":\"%d.%d\",\"gtk\":\"%d.%d\"}",
                            webkit_get_major_version (), webkit_get_minor_version (),
                            gtk_get_major_version (), gtk_get_minor_version ());
  slim_bridge_invocation_return_result (invocation, result);
  g_free (result);
}

/* An app -> page event: the page's demo.tick listener shows each one. */
static void
on_emit_clicked (GtkButton *button, gpointer user_data)
{
  App    *a = user_data;
  GError *error = NULL;
  char   *data;

  a->tick_count += 1;
  data = g_strdup_printf ("{\"count\":%d}", a->tick_count);
  if (slim_bridge_bridge_emit (a->bridge, "demo.tick", data, &error))
    log_line (a, "emit demo.tick #%d", a->tick_count);
  else {
    log_line (a, "emit demo.tick failed: %s", error->message);
    g_clear_error (&error);
  }
  g_free (data);
}

/* The answer of the app's call to the page, on the bridge's main context. */
static void
on_call_done (GObject      *source,
              GAsyncResult *result,
              gpointer      user_data)
{
  App    *a = user_data;
  char   *error_data = NULL;
  GError *error = NULL;
  char   *state;

  state = slim_bridge_bridge_call_finish (SLIM_BRIDGE_BRIDGE (source), result, &error_data, &error);
  if (state != NULL) {
    log_line (a, "page.getState answered: %s", state);
    g_free (state);
  } else {
    log_line (a, "page.getState failed: %d: %s", error->code, error->message);
    g_clear_error (&error);
  }
  g_free (error_data);
}

/* An app -> page call: the page's page.getState handler answers. Messages
 * made before the page's handshake completes wait in a queue and go out right
 * after it connects, so the button works while the page is still loading. */
static void
on_call_clicked (GtkButton *button, gpointer user_data)
{
  App *a = user_data;

  slim_bridge_bridge_call (a->bridge, "page.getState", NULL, 5000, NULL, on_call_done, a);
}

static const char *
content_type_for (const char *name)
{
  if (g_str_has_suffix (name, ".html"))
    return "text/html";
  if (g_str_has_suffix (name, ".js"))
    return "text/javascript";
  if (g_str_has_suffix (name, ".css"))
    return "text/css";
  return "application/octet-stream";
}

/* Serves the bundled web/ folder at example://local, so the page has a real
 * origin the allowlist can name (see "Why a custom scheme" in
 * examples/linux/README.md). A file:// page has an opaque origin and matches
 * no entry; the handler serves files inside the folder only. */
static void
on_uri_scheme_request (WebKitURISchemeRequest *request,
                       gpointer                user_data)
{
  const char   *uri = webkit_uri_scheme_request_get_uri (request);
  const char   *suffix = PAGE_ORIGIN "/";
  char         *relative = NULL;
  char         *cut;
  char         *path = NULL;
  char         *contents = NULL;
  gsize         length = 0;
  GError       *error = NULL;
  GInputStream *stream;

  if (uri != NULL && g_str_has_prefix (uri, suffix)) {
    relative = g_strdup (uri + strlen (suffix));
    /* The query string and the fragment are not part of the file name. */
    cut = strpbrk (relative, "?#");
    if (cut != NULL)
      *cut = '\0';
    if (relative[0] != '\0' && strstr (relative, "..") == NULL)
      path = g_build_filename (EXAMPLE_WEB_DIR, relative, NULL);
  }
  if (path != NULL && g_file_get_contents (path, &contents, &length, &error)) {
    stream = g_memory_input_stream_new_from_data (contents, length, g_free);
    webkit_uri_scheme_request_finish (request, stream, (gint64) length, content_type_for (relative));
    g_object_unref (stream);
  } else {
    /* The source tree holds the page, so it cannot be missing in a normal
     * run: answer an empty text so the page fails visibly, and say what was
     * asked for. */
    g_clear_error (&error);
    g_warning ("example: could not serve %s", uri != NULL ? uri : "(null)");
    stream = g_memory_input_stream_new_from_data ("", 0, NULL);
    webkit_uri_scheme_request_finish (request, stream, 0, "text/plain");
    g_object_unref (stream);
  }
  g_free (path);
  g_free (relative);
}

/* The names, methods, and origins above are constants, so setup only fails
 * on a broken environment: say why and stop, like the other examples' fatal
 * path. */
static void
setup_failed (GError *error)
{
  g_printerr ("SlimBridge example: %s\n", error->message);
  exit (EXIT_FAILURE);
}

static void
on_window_destroy (GtkWidget *window, gpointer user_data)
{
  App *a = user_data;

  /* A queued activation must not present the window that is going away. */
  a->window = NULL;
}

static void
on_activate (GtkApplication *application, gpointer user_data)
{
  GtkWidget *window;
  GtkWidget *web_view;
  GtkWidget *outer;
  GtkWidget *bottom;
  GtkWidget *scrolled;
  GtkWidget *log_view;
  GError    *error = NULL;

  if (app.window != NULL) {
    /* A second launch activates the running instance: show its window. */
    gtk_window_present (GTK_WINDOW (app.window));
    return;
  }

  /* 1. Create the bridge. Protocol problems, such as a refused request, are
   *    reported to the diagnostic signal; nothing reported there reaches the
   *    page. */
  app.bridge = slim_bridge_bridge_new ();
  g_signal_connect (app.bridge, "diagnostic", G_CALLBACK (on_diagnostic), &app);

  /* 2. Register the methods the page may call. */
  if (!slim_bridge_bridge_register_method (app.bridge, "demo.add", add_handler, NULL, NULL, &error) ||
      !slim_bridge_bridge_register_method (app.bridge, "demo.status", status_handler, NULL, NULL, &error))
    setup_failed (error);

  /* 3. The origin allowlists. Only the page's origin may call the demo
   *    module; delivery is closed by default, so the same origin must be on
   *    the delivery allowlist for the app's events and calls to reach the
   *    page (linux/README.md, "Origins and frames"). */
  static const char *const page_origins[] = { PAGE_ORIGIN, NULL };

  if (!slim_bridge_bridge_set_allowed_origins (app.bridge, "demo", page_origins, &error) ||
      !slim_bridge_bridge_set_delivery_allowed_origins (app.bridge, page_origins, &error))
    setup_failed (error);

  /* 4. Serve the bundled web/ folder, so the page has a real origin. */
  webkit_web_context_register_uri_scheme (webkit_web_context_get_default (), SCHEME,
                                          on_uri_scheme_request, NULL, NULL);

  /* 5. The window: the page on top, the app's side of the demo below - two
   *    buttons and a log. */
  window = gtk_application_window_new (application);
  gtk_window_set_title (GTK_WINDOW (window), "SlimBridge example");
  gtk_window_set_default_size (GTK_WINDOW (window), 1000, 700);
  g_signal_connect (window, "destroy", G_CALLBACK (on_window_destroy), &app);

  web_view = webkit_web_view_new ();

  log_view = gtk_text_view_new ();
  gtk_text_view_set_editable (GTK_TEXT_VIEW (log_view), FALSE);
  gtk_text_view_set_cursor_visible (GTK_TEXT_VIEW (log_view), FALSE);
  app.log = gtk_text_view_get_buffer (GTK_TEXT_VIEW (log_view));

  outer = gtk_box_new (GTK_ORIENTATION_VERTICAL, 0);
  bottom = gtk_box_new (GTK_ORIENTATION_HORIZONTAL, 8);
  gtk_widget_set_margin_start (bottom, 8);
  gtk_widget_set_margin_end (bottom, 8);
  gtk_widget_set_margin_top (bottom, 8);
  gtk_widget_set_margin_bottom (bottom, 8);

  app.emit_button = gtk_button_new_with_label ("Emit demo.tick");
  app.call_button = gtk_button_new_with_label ("Call page.getState");
  g_signal_connect (app.emit_button, "clicked", G_CALLBACK (on_emit_clicked), &app);
  g_signal_connect (app.call_button, "clicked", G_CALLBACK (on_call_clicked), &app);

#if SLIM_BRIDGE_WEBKIT_6
  scrolled = gtk_scrolled_window_new ();
#else
  /* GTK 3 takes the two adjustment arguments; NULL lets it create them. */
  scrolled = gtk_scrolled_window_new (NULL, NULL);
#endif
  gtk_widget_set_vexpand (scrolled, TRUE);

#if SLIM_BRIDGE_WEBKIT_6
  /* GTK 4: gtk_window_set_child, gtk_box_append, gtk_scrolled_window_set_child. */
  gtk_window_set_child (GTK_WINDOW (window), outer);
  gtk_box_append (GTK_BOX (bottom), app.emit_button);
  gtk_box_append (GTK_BOX (bottom), app.call_button);
  gtk_scrolled_window_set_child (GTK_SCROLLED_WINDOW (scrolled), log_view);
  gtk_box_append (GTK_BOX (outer), web_view);
  gtk_widget_set_vexpand (web_view, TRUE);
  gtk_box_append (GTK_BOX (outer), bottom);
  gtk_box_append (GTK_BOX (outer), scrolled);
#else
  /* GTK 3: gtk_container_add, gtk_box_pack_start. */
  gtk_container_add (GTK_CONTAINER (window), outer);
  gtk_box_pack_start (GTK_BOX (bottom), app.emit_button, FALSE, FALSE, 0);
  gtk_box_pack_start (GTK_BOX (bottom), app.call_button, FALSE, FALSE, 0);
  gtk_container_add (GTK_CONTAINER (scrolled), log_view);
  gtk_box_pack_start (GTK_BOX (outer), web_view, TRUE, TRUE, 0);
  gtk_box_pack_start (GTK_BOX (outer), bottom, FALSE, FALSE, 0);
  gtk_box_pack_start (GTK_BOX (outer), scrolled, TRUE, TRUE, 0);
  /* GTK 3 widgets start hidden, so the window shows them all before it
   * presents, as the conformance harness does. */
  gtk_widget_show_all (GTK_WIDGET (window));
#endif

  /* 6. Attach the bridge before loading: a page that has already loaded does
   *    not get the scripts until it reloads (linux/README.md, "Usage"). */
  if (!slim_bridge_bridge_attach (app.bridge, WEBKIT_WEB_VIEW (web_view), &error))
    setup_failed (error);
  webkit_web_view_load_uri (WEBKIT_WEB_VIEW (web_view), PAGE_URL);

  app.window = window;
  gtk_window_present (GTK_WINDOW (window));
  log_line (&app, "bridge attached; the page loads next");
}

int
main (int argc, char **argv)
{
  GtkApplication *application;
  int             status;

#if !SLIM_BRIDGE_WEBKIT_6
  gtk_init (&argc, &argv); /* GTK 3 needs it; GTK 4 initializes on its own. */
#endif
  application = gtk_application_new (APP_ID, G_APPLICATION_DEFAULT_FLAGS);
  g_signal_connect (application, "activate", G_CALLBACK (on_activate), NULL);
  status = g_application_run (G_APPLICATION (application), argc, argv);
  g_object_unref (application);
  return status;
}
