/*
 * A strict JSON parser (RFC 8259) for the messages of spec/protocol.md.
 *
 * - The text is checked to be UTF-8 first; a NUL byte anywhere is invalid
 * - Member names are compared by their decoded code units, lone surrogates
 *   included, as JavaScript compares them: escaped and unescaped spellings
 *   of one name ("a" and "a") are the same name. The names of
 *   an object are sorted to find duplicates. They are not hashed: the page
 *   chooses them, and names that all collide would cost quadratic time
 * - It recurses once per level, and stops at the depth limit, so the stack
 *   it needs is bounded
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-json.h"

#include <string.h>

typedef struct
{
  const char *text;
  gsize       len;
  gsize       index;
  guint       depth;
  guint       max_depth;
  guint       materialize;
  /* The first duplicate member name found, if any. It is reported only
   * once the whole text is known to be valid JSON, so that invalid JSON is
   * always a syntax error (spec section 11 checks "not valid JSON" first). */
  gboolean    duplicate;
  SbJsonError error;
  char       *message;
} Parser;

static void
member_free (gpointer data)
{
  SbJsonMember *member = data;

  g_free (member->name);
  sb_json_node_free (member->value);
  g_free (member);
}

void
sb_json_node_free (SbJsonNode *node)
{
  if (node == NULL)
    return;
  g_free (node->string);
  if (node->children != NULL)
    g_ptr_array_unref (node->children);
  g_free (node);
}

static gboolean
fail (Parser     *parser,
      SbJsonError error,
      const char *what)
{
  if (parser->error == SB_JSON_ERROR_NONE)
    {
      parser->error = error;
      if (error == SB_JSON_ERROR_SYNTAX)
        parser->message = g_strdup_printf ("%s at offset %" G_GSIZE_FORMAT, what, parser->index);
      else
        parser->message = g_strdup (what);
    }
  return FALSE;
}

static int
peek (Parser *parser)
{
  return parser->index < parser->len ? (guchar) parser->text[parser->index] : -1;
}

static void
skip_whitespace (Parser *parser)
{
  while (parser->index < parser->len)
    {
      switch (parser->text[parser->index])
        {
        case ' ':
        case '\t':
        case '\n':
        case '\r':
          parser->index++;
          break;
        default:
          return;
        }
    }
}

static SbJsonNode *
new_node (SbJsonType type,
          gsize      start)
{
  SbJsonNode *node = g_new0 (SbJsonNode, 1);

  node->type = type;
  node->start = start;
  return node;
}

/* Appends the code point @c to @out as UTF-8, or a lone surrogate as the
 * three bytes WTF-8 uses for it. */
static void
append_code_point (GString *out,
                   guint32  c)
{
  if (c < 0x80)
    {
      g_string_append_c (out, (char) c);
    }
  else if (c < 0x800)
    {
      g_string_append_c (out, (char) (0xC0 | (c >> 6)));
      g_string_append_c (out, (char) (0x80 | (c & 0x3F)));
    }
  else if (c < 0x10000)
    {
      g_string_append_c (out, (char) (0xE0 | (c >> 12)));
      g_string_append_c (out, (char) (0x80 | ((c >> 6) & 0x3F)));
      g_string_append_c (out, (char) (0x80 | (c & 0x3F)));
    }
  else
    {
      g_string_append_c (out, (char) (0xF0 | (c >> 18)));
      g_string_append_c (out, (char) (0x80 | ((c >> 12) & 0x3F)));
      g_string_append_c (out, (char) (0x80 | ((c >> 6) & 0x3F)));
      g_string_append_c (out, (char) (0x80 | (c & 0x3F)));
    }
}

static gboolean
parse_hex4 (Parser  *parser,
            guint32 *out)
{
  guint32 code = 0;

  if (parser->len - parser->index < 4)
    return fail (parser, SB_JSON_ERROR_SYNTAX, "Invalid \\u escape");
  for (int i = 0; i < 4; i++)
    {
      char c = parser->text[parser->index++];
      int  digit;

      if (c >= '0' && c <= '9')
        digit = c - '0';
      else if (c >= 'a' && c <= 'f')
        digit = c - 'a' + 10;
      else if (c >= 'A' && c <= 'F')
        digit = c - 'A' + 10;
      else
        return fail (parser, SB_JSON_ERROR_SYNTAX, "Invalid \\u escape");
      code = code * 16 + (guint32) digit;
    }
  *out = code;
  return TRUE;
}

/*
 * Reads a string literal at the current position (a '"'). With @out, the
 * decoded value is appended to it; without, the literal is only checked.
 */
static gboolean
parse_string (Parser  *parser,
              GString *out)
{
  parser->index++; /* " */
  while (TRUE)
    {
      gsize run = parser->index;

      /* A run of plain bytes is copied at once. The text is valid UTF-8, so
       * multibyte sequences pass through unchanged. */
      while (parser->index < parser->len)
        {
          guchar c = (guchar) parser->text[parser->index];

          if (c == '"' || c == '\\' || c < 0x20)
            break;
          parser->index++;
        }
      if (out != NULL && parser->index > run)
        g_string_append_len (out, parser->text + run, (gssize) (parser->index - run));
      if (parser->index >= parser->len)
        return fail (parser, SB_JSON_ERROR_SYNTAX, "Unterminated string");

      guchar c = (guchar) parser->text[parser->index++];
      if (c == '"')
        return TRUE;
      if (c < 0x20)
        {
          parser->index--;
          return fail (parser, SB_JSON_ERROR_SYNTAX, "Unescaped control character in a string");
        }

      /* A backslash. */
      if (parser->index >= parser->len)
        return fail (parser, SB_JSON_ERROR_SYNTAX, "Unterminated escape");
      char    escape = parser->text[parser->index++];
      guint32 code;

      switch (escape)
        {
        case '"':
        case '\\':
        case '/':
          code = (guchar) escape;
          break;
        case 'b':
          code = '\b';
          break;
        case 'f':
          code = '\f';
          break;
        case 'n':
          code = '\n';
          break;
        case 'r':
          code = '\r';
          break;
        case 't':
          code = '\t';
          break;
        case 'u':
          if (!parse_hex4 (parser, &code))
            return FALSE;
          /* A high surrogate followed by an escaped low surrogate is one code
           * point; any other surrogate is kept on its own. */
          if (code >= 0xD800 && code <= 0xDBFF && parser->len - parser->index >= 6 && parser->text[parser->index] == '\\' && parser->text[parser->index + 1] == 'u')
            {
              gsize   saved = parser->index;
              guint32 low;

              parser->index += 2;
              if (!parse_hex4 (parser, &low))
                return FALSE;
              if (low >= 0xDC00 && low <= 0xDFFF)
                code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
              else
                parser->index = saved;
            }
          break;
        default:
          parser->index--;
          return fail (parser, SB_JSON_ERROR_SYNTAX, "Invalid escape");
        }
      if (out != NULL)
        append_code_point (out, code);
    }
}

static gboolean
parse_number (Parser *parser)
{
  /* -? (0 | [1-9][0-9]*) (\.[0-9]+)? ([eE][+-]?[0-9]+)? */
  if (peek (parser) == '-')
    parser->index++;
  if (peek (parser) == '0')
    {
      parser->index++;
    }
  else if (peek (parser) >= '1' && peek (parser) <= '9')
    {
      while (peek (parser) >= '0' && peek (parser) <= '9')
        parser->index++;
    }
  else
    {
      return fail (parser, SB_JSON_ERROR_SYNTAX, "Invalid number");
    }
  if (peek (parser) == '.')
    {
      parser->index++;
      if (!(peek (parser) >= '0' && peek (parser) <= '9'))
        return fail (parser, SB_JSON_ERROR_SYNTAX, "Invalid number");
      while (peek (parser) >= '0' && peek (parser) <= '9')
        parser->index++;
    }
  if (peek (parser) == 'e' || peek (parser) == 'E')
    {
      parser->index++;
      if (peek (parser) == '+' || peek (parser) == '-')
        parser->index++;
      if (!(peek (parser) >= '0' && peek (parser) <= '9'))
        return fail (parser, SB_JSON_ERROR_SYNTAX, "Invalid number");
      while (peek (parser) >= '0' && peek (parser) <= '9')
        parser->index++;
    }
  return TRUE;
}

static gboolean
parse_literal (Parser     *parser,
               const char *word)
{
  gsize length = strlen (word);

  if (parser->len - parser->index < length || memcmp (parser->text + parser->index, word, length) != 0)
    return fail (parser, SB_JSON_ERROR_SYNTAX, "Invalid literal");
  parser->index += length;
  return TRUE;
}

static gboolean parse_value (Parser      *parser,
                             guint        level,
                             SbJsonNode **out);

static gboolean
enter (Parser *parser)
{
  parser->depth++;
  if (parser->depth > parser->max_depth)
    {
      char *what = g_strdup_printf ("Arrays and objects nest deeper than %u levels", parser->max_depth);

      fail (parser, SB_JSON_ERROR_TOO_DEEP, what);
      g_free (what);
      return FALSE;
    }
  return TRUE;
}

static gboolean
parse_array (Parser     *parser,
             guint       level,
             SbJsonNode *node)
{
  if (!enter (parser))
    return FALSE;
  parser->index++; /* [ */
  if (node != NULL && level < parser->materialize)
    node->children = g_ptr_array_new_with_free_func ((GDestroyNotify) sb_json_node_free);
  skip_whitespace (parser);
  if (peek (parser) == ']')
    {
      parser->index++;
      parser->depth--;
      return TRUE;
    }
  while (TRUE)
    {
      SbJsonNode *element = NULL;

      if (!parse_value (parser, level + 1, node != NULL && node->children != NULL ? &element : NULL))
        return FALSE;
      if (element != NULL)
        g_ptr_array_add (node->children, element);
      skip_whitespace (parser);
      switch (peek (parser))
        {
        case ',':
          parser->index++;
          skip_whitespace (parser);
          break;
        case ']':
          parser->index++;
          parser->depth--;
          return TRUE;
        default:
          return fail (parser, SB_JSON_ERROR_SYNTAX, "Expected ',' or ']'");
        }
    }
}

static gint
compare_names (gconstpointer a,
               gconstpointer b)
{
  return g_bytes_compare (*(GBytes *const *) a, *(GBytes *const *) b);
}

/* Whether two of @names (GBytes *) are equal. Sorts @names: GLib's sort is a
 * merge sort, so no choice of names makes this quadratic. */
static gboolean
has_duplicate (GPtrArray *names)
{
  g_ptr_array_sort (names, compare_names);
  for (guint i = 1; i < names->len; i++)
    {
      if (g_bytes_equal (g_ptr_array_index (names, i - 1), g_ptr_array_index (names, i)))
        return TRUE;
    }
  return FALSE;
}

static gboolean
parse_object (Parser     *parser,
              guint       level,
              SbJsonNode *node)
{
  GPtrArray *names = NULL;
  gboolean   ok = FALSE;

  if (!enter (parser))
    return FALSE;
  parser->index++; /* { */
  if (node != NULL && level < parser->materialize)
    node->children = g_ptr_array_new_with_free_func (member_free);
  skip_whitespace (parser);
  if (peek (parser) == '}')
    {
      parser->index++;
      parser->depth--;
      return TRUE;
    }
  names = g_ptr_array_new_with_free_func ((GDestroyNotify) g_bytes_unref);
  while (TRUE)
    {
      GString    *name;
      SbJsonNode *value = NULL;

      if (peek (parser) != '"')
        {
          fail (parser, SB_JSON_ERROR_SYNTAX, "Expected a member name");
          goto out;
        }
      name = g_string_new (NULL);
      if (!parse_string (parser, name))
        {
          g_string_free (name, TRUE);
          goto out;
        }
      skip_whitespace (parser);
      if (peek (parser) != ':')
        {
          g_string_free (name, TRUE);
          fail (parser, SB_JSON_ERROR_SYNTAX, "Expected ':'");
          goto out;
        }
      parser->index++;
      skip_whitespace (parser);

      g_ptr_array_add (names, g_bytes_new (name->str, name->len));

      if (!parse_value (parser, level + 1, node != NULL && node->children != NULL ? &value : NULL))
        {
          g_string_free (name, TRUE);
          goto out;
        }
      if (value != NULL)
        {
          SbJsonMember *member = g_new0 (SbJsonMember, 1);

          member->name_len = name->len;
          member->name = g_string_free (name, FALSE);
          member->value = value;
          g_ptr_array_add (node->children, member);
        }
      else
        {
          g_string_free (name, TRUE);
        }

      skip_whitespace (parser);
      switch (peek (parser))
        {
        case ',':
          parser->index++;
          skip_whitespace (parser);
          break;
        case '}':
          parser->index++;
          parser->depth--;
          /* The parse continues after a duplicate, but its nodes are never
           * used: the message is dropped once the duplicate is reported (spec
           * section 2). */
          if (!parser->duplicate)
            parser->duplicate = has_duplicate (names);
          ok = TRUE;
          goto out;
        default:
          fail (parser, SB_JSON_ERROR_SYNTAX, "Expected ',' or '}'");
          goto out;
        }
    }

out:
  g_clear_pointer (&names, g_ptr_array_unref);
  return ok;
}

/*
 * Parses the value at the current position. With @out, a node is created
 * when @level is within the materialized levels; it is set only on success.
 */
static gboolean
parse_value (Parser      *parser,
             guint        level,
             SbJsonNode **out)
{
  gsize       start = parser->index;
  gboolean    build = out != NULL && level <= parser->materialize;
  SbJsonNode *node = NULL;
  gboolean    ok;

  switch (peek (parser))
    {
    case -1:
      return fail (parser, SB_JSON_ERROR_SYNTAX, "Unexpected end of text");
    case '{':
      if (build)
        node = new_node (SB_JSON_OBJECT, start);
      ok = parse_object (parser, level, node);
      break;
    case '[':
      if (build)
        node = new_node (SB_JSON_ARRAY, start);
      ok = parse_array (parser, level, node);
      break;
    case '"':
      if (build)
        {
          GString *value = g_string_new (NULL);

          node = new_node (SB_JSON_STRING, start);
          ok = parse_string (parser, value);
          node->string_len = value->len;
          node->string = g_string_free (value, FALSE);
        }
      else
        {
          ok = parse_string (parser, NULL);
        }
      break;
    case 't':
      if (build)
        {
          node = new_node (SB_JSON_BOOL, start);
          node->boolean = TRUE;
        }
      ok = parse_literal (parser, "true");
      break;
    case 'f':
      if (build)
        node = new_node (SB_JSON_BOOL, start);
      ok = parse_literal (parser, "false");
      break;
    case 'n':
      if (build)
        node = new_node (SB_JSON_NULL, start);
      ok = parse_literal (parser, "null");
      break;
    default:
      if (peek (parser) == '-' || (peek (parser) >= '0' && peek (parser) <= '9'))
        {
          if (build)
            node = new_node (SB_JSON_NUMBER, start);
          ok = parse_number (parser);
        }
      else
        {
          ok = fail (parser, SB_JSON_ERROR_SYNTAX, "Unexpected character");
        }
      break;
    }
  if (!ok)
    {
      sb_json_node_free (node);
      return FALSE;
    }
  if (node != NULL)
    {
      node->end = parser->index;
      *out = node;
    }
  return TRUE;
}

SbJsonNode *
sb_json_parse (const char  *text,
               gsize        len,
               guint        max_depth,
               guint        materialize,
               SbJsonError *error_out,
               char       **message_out)
{
  Parser      parser = { 0 };
  SbJsonNode *root = NULL;

  g_return_val_if_fail (text != NULL || len == 0, NULL);

  parser.text = text;
  parser.len = len;
  parser.max_depth = max_depth;
  parser.materialize = materialize;

  /* g_utf8_validate_len() also rejects NUL bytes. */
  if (!g_utf8_validate_len (text, len, NULL))
    {
      fail (&parser, SB_JSON_ERROR_SYNTAX, "Invalid UTF-8");
    }
  else
    {
      skip_whitespace (&parser);
      if (parse_value (&parser, 1, &root))
        {
          skip_whitespace (&parser);
          if (parser.index != parser.len)
            fail (&parser, SB_JSON_ERROR_SYNTAX, "Unexpected text after the value");
          else if (parser.duplicate)
            fail (&parser, SB_JSON_ERROR_DUPLICATE_MEMBER, "Duplicate member name");
        }
    }

  if (parser.error != SB_JSON_ERROR_NONE)
    g_clear_pointer (&root, sb_json_node_free);
  if (error_out != NULL)
    *error_out = parser.error;
  if (message_out != NULL)
    *message_out = g_steal_pointer (&parser.message);
  g_free (parser.message);
  return root;
}

const SbJsonNode *
sb_json_object_get (const SbJsonNode *object,
                    const char       *name)
{
  gsize length;

  if (object == NULL || object->type != SB_JSON_OBJECT || object->children == NULL)
    return NULL;
  length = strlen (name);
  for (guint i = 0; i < object->children->len; i++)
    {
      const SbJsonMember *member = g_ptr_array_index (object->children, i);

      if (member->name_len == length && memcmp (member->name, name, length) == 0)
        return member->value;
    }
  return NULL;
}

gboolean
sb_json_object_has (const SbJsonNode *object,
                    const char       *name)
{
  return sb_json_object_get (object, name) != NULL;
}

gboolean
sb_json_number_to_int32 (const char *text,
                         gsize       len,
                         gint32     *out)
{
  gsize    index = 0;
  gboolean negative;
  gsize    int_start, int_end, frac_start, frac_end;
  gint64   exponent = 0;
  gint64   scale;
  GString *digits;
  gsize    end;
  gint64   value = 0;
  gboolean fits;

  if (len == 0)
    return FALSE;
  negative = text[0] == '-';
  if (negative)
    index++;
  int_start = index;
  while (index < len && g_ascii_isdigit (text[index]))
    index++;
  int_end = index;
  frac_start = frac_end = index;
  if (index < len && text[index] == '.')
    {
      frac_start = ++index;
      while (index < len && g_ascii_isdigit (text[index]))
        index++;
      frac_end = index;
    }
  if (index < len)
    {
      gboolean exp_negative;

      index++; /* e or E */
      exp_negative = index < len && text[index] == '-';
      if (index < len && (text[index] == '+' || text[index] == '-'))
        index++;
      /* Saturated: any value beyond 10^9 decides the result alone. */
      while (index < len)
        {
          if (exponent < 1000000000)
            exponent = exponent * 10 + (text[index] - '0');
          index++;
        }
      if (exp_negative)
        exponent = -exponent;
    }

  /* The significant digits are the integer and fraction digits without
   * leading or trailing zeros; the value is digits * 10^scale. */
  digits = g_string_new (NULL);
  for (gsize i = int_start; i < int_end; i++)
    {
      if (digits->len > 0 || text[i] != '0')
        g_string_append_c (digits, text[i]);
    }
  {
    gsize i = frac_start;

    if (digits->len == 0)
      {
        while (i < frac_end && text[i] == '0')
          i++;
      }
    g_string_append_len (digits, text + i, (gssize) (frac_end - i));
  }
  scale = exponent - (gint64) (frac_end - frac_start);
  end = digits->len;
  while (end > 0 && digits->str[end - 1] == '0')
    {
      end--;
      scale++;
    }

  if (end == 0)
    {
      fits = TRUE; /* zero, with any exponent */
    }
  else if (scale < 0 || (gint64) end + scale > 10)
    {
      fits = FALSE; /* a nonzero fraction, or at least 10^10 */
    }
  else
    {
      for (gsize i = 0; i < end; i++)
        value = value * 10 + (digits->str[i] - '0');
      for (gint64 i = 0; i < scale; i++)
        value *= 10;
      if (negative)
        value = -value;
      fits = value >= G_MININT32 && value <= G_MAXINT32;
    }
  g_string_free (digits, TRUE);
  if (fits)
    *out = (gint32) value;
  return fits;
}

void
sb_json_append_quoted (GString    *out,
                       const char *value,
                       gsize       len)
{
  static const char hex[] = "0123456789abcdef";
  gsize             run = 0;

  g_string_append_c (out, '"');
  for (gsize i = 0; i < len; i++)
    {
      guchar      c = (guchar) value[i];
      const char *escape = NULL;
      char        unicode[7];

      switch (c)
        {
        case '"':
          escape = "\\\"";
          break;
        case '\\':
          escape = "\\\\";
          break;
        case '\b':
          escape = "\\b";
          break;
        case '\f':
          escape = "\\f";
          break;
        case '\n':
          escape = "\\n";
          break;
        case '\r':
          escape = "\\r";
          break;
        case '\t':
          escape = "\\t";
          break;
        default:
          if (c < 0x20)
            {
              unicode[0] = '\\';
              unicode[1] = 'u';
              unicode[2] = '0';
              unicode[3] = '0';
              unicode[4] = hex[c >> 4];
              unicode[5] = hex[c & 0xF];
              unicode[6] = '\0';
              escape = unicode;
            }
          else if (c == 0xED && i + 2 < len && (guchar) value[i + 1] >= 0xA0)
            {
              /* A lone surrogate in WTF-8 (ED A0..BF xx): not valid UTF-8, so it
               * is written as an escape, as JSON.stringify writes it. */
              guint32 code = 0xD000 | (((guint32) value[i + 1] & 0x3F) << 6) | ((guint32) value[i + 2] & 0x3F);

              g_string_append_len (out, value + run, (gssize) (i - run));
              g_string_append_printf (out, "\\u%04x", code);
              i += 2;
              run = i + 1;
              continue;
            }
          break;
        }
      if (escape != NULL)
        {
          g_string_append_len (out, value + run, (gssize) (i - run));
          g_string_append (out, escape);
          run = i + 1;
        }
    }
  g_string_append_len (out, value + run, (gssize) (len - run));
  g_string_append_c (out, '"');
}
