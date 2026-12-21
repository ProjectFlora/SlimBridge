/*
 * A libFuzzer target for the inbound message path: sb_core_receive() in
 * src/sb-core.c, #226. linux/ci/fuzz.sh builds it with
 * -fsanitize=fuzzer,address,undefined; the Meson build does not build it, so
 * the library build stays untouched.
 *
 * Every input goes to a fresh core, so no state carries over between inputs.
 * The target covers the size limit (the corpus holds one message over the
 * 1 MiB limit), the JSON parse with its depth limit, and the validation of
 * each message kind: ids, method and event names, origins, and the hello
 * handshake. No handler is registered: the fuzzed path is the message
 * handling that comes before a handler runs.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-core.h"

#include <stddef.h>
#include <stdint.h>

/* The origin of the sending document; the core normalizes it. */
static const char page_origin[] = "https://app.example";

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

int
LLVMFuzzerTestOneInput (const uint8_t *data,
                        size_t          size)
{
  SbCore *core;

  /* The core's deferred work runs on the thread's main context, as in the
   * unit tests (tests/test-core.c): acquire it, receive, drain, unref. */
  g_main_context_acquire (NULL);
  core = sb_core_new (SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE,
                      NULL, NULL, on_send, on_diagnostic, NULL);
  if (core != NULL) {
    sb_core_receive (core, (const char *) data, size, page_origin);
    sb_core_unref (core);
    /* Let deferred task callbacks and idles run before the core goes. */
    while (g_main_context_iteration (NULL, FALSE))
      ;
  }
  g_main_context_release (NULL);
  return 0;
}