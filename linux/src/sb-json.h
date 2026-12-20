/*
 * A strict JSON parser (RFC 8259) for the messages of spec/protocol.md, and
 * the string quoting the outgoing messages need.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#pragma once

#include <glib.h>

G_BEGIN_DECLS

/* The nesting limit: the minimum the protocol requires (spec section 10). */
#define SB_JSON_MAX_DEPTH 512

typedef enum {
  SB_JSON_NULL,
  SB_JSON_BOOL,
  SB_JSON_NUMBER,
  SB_JSON_STRING,
  SB_JSON_ARRAY,
  SB_JSON_OBJECT,
} SbJsonType;

typedef struct _SbJsonNode SbJsonNode;

typedef struct {
  char       *name;     /* decoded, NUL-terminated (may also contain NUL) */
  gsize       name_len;
  SbJsonNode *value;
} SbJsonMember;

/*
 * A parsed value. Only the levels the caller asked for are materialized as
 * nodes (see sb_json_parse); every value keeps its byte span in the text, so
 * a nested value is handed on as the text it was written as.
 */
struct _SbJsonNode {
  SbJsonType type;
  gsize      start;       /* byte offset of the value in the text */
  gsize      end;         /* byte offset just past the value */
  gboolean   boolean;
  /* SB_JSON_STRING: the decoded value. Lone surrogates are kept, encoded as
   * three bytes each (WTF-8), so two strings are equal exactly when their
   * UTF-16 code units are, as JavaScript compares them. */
  char      *string;
  gsize      string_len;
  /* SB_JSON_ARRAY: SbJsonNode *; SB_JSON_OBJECT: SbJsonMember *. NULL when
   * the container is at the last materialized level. */
  GPtrArray *children;
};

typedef enum {
  SB_JSON_ERROR_NONE,
  /* Not valid JSON, or not valid UTF-8. */
  SB_JSON_ERROR_SYNTAX,
  /* Valid JSON, but an object has two members with the same name (spec
   * section 2). */
  SB_JSON_ERROR_DUPLICATE_MEMBER,
  /* Arrays and objects nest deeper than the limit (spec section 10). The
   * text may be valid JSON; parsing stopped at the limit. */
  SB_JSON_ERROR_TOO_DEEP,
} SbJsonError;

/*
 * Parses @len bytes of @text as one JSON text.
 *
 * - @max_depth: the deepest nesting of arrays and objects accepted
 * - @materialize: how many levels become nodes. The top-level value is level
 *   1, and a value inside a container at level n is at level n + 1. Values at
 *   levels up to @materialize get a node; containers at a level below it also
 *   get their children. 0 only validates and returns NULL on success.
 *
 * Returns the root node (free it with sb_json_node_free), or NULL with
 * @error_out set to the problem (and @message_out to a description, unless
 * NULL; free it with g_free). With @materialize 0, a valid text returns NULL
 * and sets @error_out to SB_JSON_ERROR_NONE.
 */
SbJsonNode *sb_json_parse (const char  *text,
                           gsize        len,
                           guint        max_depth,
                           guint        materialize,
                           SbJsonError *error_out,
                           char       **message_out);

void sb_json_node_free (SbJsonNode *node);

/* The value of the member named @name (ASCII, no NUL) of a materialized
 * object, or NULL. */
const SbJsonNode *sb_json_object_get (const SbJsonNode *object,
                                      const char       *name);

/* Whether the materialized object has a member named @name. */
gboolean sb_json_object_has (const SbJsonNode *object,
                             const char       *name);

/*
 * The exact integer value of the valid JSON number text @number (@len
 * bytes), when it is an integer from G_MININT32 to G_MAXINT32. 1.0 and 1e0
 * are 1. Linear time, with no arbitrary-precision arithmetic.
 */
gboolean sb_json_number_to_int32 (const char *number,
                                  gsize       len,
                                  gint32     *out);

/* Appends @len bytes of @value (UTF-8, or WTF-8 from the parser) to @out as a
 * JSON string literal. Lone surrogates are written as \u escapes. */
void sb_json_append_quoted (GString    *out,
                            const char *value,
                            gsize       len);

G_END_DECLS
