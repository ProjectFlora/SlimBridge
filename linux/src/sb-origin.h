/*
 * Origins of web content, and the origin allowlists: the per-module
 * allowlist of spec section 9.2 (#15) and the delivery allowlist of spec
 * section 12.1. It mirrors the Windows core
 * (windows/dotnet/src/SlimBridge.Core/Origin.cs), so every adapter reads an
 * allowlist entry the same way.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#pragma once

#include <glib.h>

G_BEGIN_DECLS

/*
 * Parses @text as an origin, `scheme://host` or `scheme://host:port`,
 * optionally followed by `/`, and returns it in its one normal form: the
 * scheme and the host in lowercase, the scheme's default port left out, an
 * IPv6 address and (in the host of a special scheme) an IPv4 address in the
 * form the URL Standard serializes. Returns NULL for anything else: NULL,
 * `null` (an opaque origin), a missing scheme or host, a user, a path, a
 * query, a fragment, a wildcard, a character that is not ASCII, or a port
 * outside 1...65535. Free the result with g_free().
 */
char *sb_origin_normalize (const char *text);

/* Exposed for the tests: @text without brackets, serialized as the URL
 * Standard does, or NULL when it is not a valid address. */
char *sb_origin_serialize_ipv6 (const char *text);
char *sb_origin_serialize_ipv4 (const char *text);

typedef struct _SbOriginRule SbOriginRule;

/* A rule that allows every origin, opaque origins included. */
SbOriginRule *sb_origin_rule_new_any (void);

/*
 * A rule that allows exactly @origins (NULL-terminated; NULL is the empty
 * list, which allows no origin). Returns NULL and sets @error
 * (SLIM_BRIDGE_ERROR_INVALID_ORIGIN) for the first entry that is not an
 * origin.
 */
SbOriginRule *sb_origin_rule_new (const char * const *origins,
                                  GError            **error);

/* Whether @rule allows @origin, an origin in normal form, or NULL for an
 * opaque origin. A NULL rule allows nothing. */
gboolean sb_origin_rule_allows (const SbOriginRule *rule,
                                const char         *origin);

void sb_origin_rule_free (SbOriginRule *rule);

G_DEFINE_AUTOPTR_CLEANUP_FUNC (SbOriginRule, sb_origin_rule_free)

G_END_DECLS
