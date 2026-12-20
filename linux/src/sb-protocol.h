/*
 * The rules of spec/protocol.md that do not depend on state.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#pragma once

#include <glib.h>

G_BEGIN_DECLS

/* The prefix of the reserved module (spec section 8). */
#define SB_RESERVED_PREFIX "slimbridge."

/* The prefix of the ids of the requests the native side sends (spec section 7). */
#define SB_REQUEST_ID_PREFIX "native-"

/* The default call timeout (spec section 9.3), in milliseconds. */
#define SB_DEFAULT_TIMEOUT_MS 30000

/* Whether @name (@len bytes) is a valid method or event name: two or more
 * lowerCamelCase segments separated by '.', at most 128 characters (spec
 * section 8). */
gboolean sb_is_valid_name (const char *name,
                           gsize       len);

/* Whether @module is a valid module name: one lowerCamelCase segment, the
 * first segment of a method or event name (spec section 8). */
gboolean sb_is_valid_module_name (const char *module);

/* Whether @id (@len bytes) is a valid id: 1 to 64 characters from U+0021 to
 * U+007E (spec section 7). */
gboolean sb_is_valid_id (const char *id,
                         gsize       len);

/* Whether the valid name @name is in the reserved slimbridge module. */
gboolean sb_is_reserved_name (const char *name);

G_END_DECLS
