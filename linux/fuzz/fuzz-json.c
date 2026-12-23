/*
 * A libFuzzer target for the strict JSON parser (src/sb-json.c), #226.
 * linux/ci/fuzz.sh builds it with -fsanitize=fuzzer,address,undefined;
 * the Meson build does not build it, so the library build stays untouched.
 *
 * Every input is parsed at the nesting limit the protocol allows, at three
 * materialization levels: 0 only validates, 2 is the number of levels the
 * core reads (MESSAGE_LEVELS in src/sb-core.c), and 5 also materializes
 * nested containers and their children.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-json.h"

#include <stddef.h>
#include <stdint.h>

/* The materialization levels every input is parsed at. */
static const guint materialize_levels[] = { 0, 2, 5 };

int
LLVMFuzzerTestOneInput (const uint8_t *data,
                        size_t         size)
{
  for (gsize i = 0; i < G_N_ELEMENTS (materialize_levels); i++)
    {
      SbJsonError problem = SB_JSON_ERROR_NONE;
      char       *message = NULL;
      SbJsonNode *node = sb_json_parse ((const char *) data,
                                        size,
                                        SB_JSON_MAX_DEPTH,
                                        materialize_levels[i],
                                        &problem,
                                        &message);

      if (node != NULL)
        sb_json_node_free (node);
      g_free (message);
    }
  return 0;
}
