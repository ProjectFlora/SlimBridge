/*
 * A libFuzzer target for the inbound message path: sb_core_receive() in
 * src/sb-core.c, #226. linux/ci/fuzz.sh builds it with
 * -fsanitize=fuzzer,address,undefined; the Meson build does not build it, so
 * the library build stays untouched.
 *
 * Every input goes to two fresh cores, so no state carries over between
 * inputs: once to a page that has not sent hello, and once to a page
 * connected by a known-good hello. The second pass is what exercises the
 * validation that comes after the handshake: a non-hello request otherwise
 * returns at the handshake guard before the origin check and the method
 * lookup. The input can also be the answer to the ping that follows the hello
 * result (spec section 13.4). The target covers the size limit (the corpus holds one message over
 * the 1 MiB limit), the JSON parse with its depth limit, and the validation
 * of each message kind: ids, method and event names, origins, and the hello
 * handshake. No handler is registered: the fuzzed path is the message
 * handling that comes before a handler runs.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-core.h"

#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* The origin of the sending document; the core normalizes it. */
static const char page_origin[] = "https://app.example";

/* The known-good hello of the unit tests (tests/test-core.c): versions [1]
 * is supported, so the core answers with the hello result and a ping, and the
 * page's handshake is complete. */
static const char hello[] =
    "{\"id\":\"fuzz-hello\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}";

static void
on_send (const char *text,
         gsize       len,
         const char *call_id,
         guint       generation,
         gpointer    user_data)
{
  /* The answers go nowhere: the target is about receiving messages. */
}

static void
on_diagnostic (SlimBridgeDiagnosticKind kind,
               const char              *message,
               gpointer                 user_data)
{
}

static void
feed (const uint8_t *data,
      size_t         size,
      gboolean       after_handshake)
{
  SbCore *core;

  /* The core's deferred work runs on the thread's main context, as in the
   * unit tests (tests/test-core.c): acquire it, receive, drain, unref. */
  g_main_context_acquire (NULL);
  core = sb_core_new (SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE,
                      NULL, NULL, on_send, on_diagnostic, NULL);
  if (core != NULL)
    {
      if (after_handshake)
        {
          /* Connect the page first, so the input reaches the code past the
           * handshake guard of process_request(): the origin normalization and
           * the method lookup of a request, the event path after the handshake.
           * The hello is fixed and valid, so the handshake always completes;
           * the check keeps a future change from calling a pre-handshake feed
           * post-handshake coverage. */
          sb_core_receive (core, hello, strlen (hello), page_origin);
          if (sb_core_get_version (core) != 0)
            sb_core_receive (core, (const char *) data, size, page_origin);
        }
      else
        {
          sb_core_receive (core, (const char *) data, size, page_origin);
        }
      sb_core_unref (core);
      /* Let deferred task callbacks and idles run before the core goes. */
      while (g_main_context_iteration (NULL, FALSE))
        ;
    }
  g_main_context_release (NULL);
}

int
LLVMFuzzerTestOneInput (const uint8_t *data,
                        size_t         size)
{
  /* The initial state: the input meets a page that has not sent hello. */
  feed (data, size, FALSE);
  /* After the handshake: the input meets a connected page. */
  feed (data, size, TRUE);
  return 0;
}
