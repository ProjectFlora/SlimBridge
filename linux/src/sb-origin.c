/*
 * Origins of web content, and the origin allowlists. A port of the Windows
 * core's WebOrigin and OriginRule
 * (windows/dotnet/src/SlimBridge.Core/Origin.cs).
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-origin.h"

#include <slimbridge/slimbridge.h>

#include <string.h>

struct _SbOriginRule
{
  gboolean    any;
  GHashTable *origins; /* char * in normal form -> itself, owned; NULL for any */
};

/* Larger than any IPv4 address, so a part never overflows while it is read. */
#define IPV4_CLAMP (G_GINT64_CONSTANT (1) << 33)

static gint
hex_value (char c)
{
  if (c >= '0' && c <= '9')
    return c - '0';
  if (c >= 'a' && c <= 'f')
    return c - 'a' + 10;
  if (c >= 'A' && c <= 'F')
    return c - 'A' + 10;
  return -1;
}

/* An ASCII letter or digit, `-`, `.`, or `_`. This rejects wildcards,
 * characters that are not ASCII, and percent-encoding, which no origin
 * WebKit reports contains. */
static gboolean
is_host_character (char c)
{
  return g_ascii_isalnum (c) || c == '-' || c == '.' || c == '_';
}

static gboolean
is_ipv6_character (char c)
{
  return hex_value (c) >= 0 || c == ':' || c == '.';
}

static gboolean
is_special_scheme (const char *scheme)
{
  static const char *const special[] = { "ftp", "file", "http", "https", "ws", "wss" };

  for (gsize i = 0; i < G_N_ELEMENTS (special); i++)
    {
      if (strcmp (scheme, special[i]) == 0)
        return TRUE;
    }
  return FALSE;
}

static gint
default_port (const char *scheme)
{
  if (strcmp (scheme, "http") == 0 || strcmp (scheme, "ws") == 0)
    return 80;
  if (strcmp (scheme, "https") == 0 || strcmp (scheme, "wss") == 0)
    return 443;
  return -1;
}

/* One part of an IPv4 address (@len bytes): decimal, octal after a leading
 * `0`, or hexadecimal after `0x` or `0X` (`0x` alone is 0). Returns -1 for an
 * empty part or a digit outside the radix. */
static gint64
ipv4_number (const char *part,
             gsize       len)
{
  gint   radix = 10;
  gint64 value = 0;

  if (len == 0)
    return -1;
  if (len >= 2 && part[0] == '0' && (part[1] == 'x' || part[1] == 'X'))
    {
      part += 2;
      len -= 2;
      radix = 16;
    }
  else if (len >= 2 && part[0] == '0')
    {
      part += 1;
      len -= 1;
      radix = 8;
    }
  for (gsize i = 0; i < len; i++)
    {
      gint digit = hex_value (part[i]);

      if (digit < 0 || digit >= radix)
        return -1;
      value = MIN (value * radix + digit, IPV4_CLAMP);
    }
  return value;
}

/* Splits @text at `.`, without a trailing empty part (`127.0.0.1.` has four
 * parts), as the URL Standard's IPv4 parser does. */
static gchar **
ipv4_parts (const char *text,
            guint      *n_parts)
{
  gchar **parts = g_strsplit (text, ".", -1);
  guint   n = g_strv_length (parts);

  if (n > 1 && parts[n - 1][0] == '\0')
    {
      g_free (parts[n - 1]);
      parts[n - 1] = NULL;
      n--;
    }
  *n_parts = n;
  return parts;
}

/* Whether the URL Standard parses the host @text as an IPv4 address: its
 * last part is decimal digits, or a number ipv4_number() accepts, such as
 * `0x7f`. */
static gboolean
ends_in_a_number (const char *text)
{
  guint       n;
  gchar     **parts = ipv4_parts (text, &n);
  const char *last = n > 0 ? parts[n - 1] : "";
  gsize       len = strlen (last);
  gboolean    digits = len > 0;
  gboolean    result;

  for (gsize i = 0; i < len; i++)
    digits = digits && g_ascii_isdigit (last[i]);
  result = digits || ipv4_number (last, len) >= 0;
  g_strfreev (parts);
  return result;
}

char *
sb_origin_serialize_ipv4 (const char *text)
{
  guint   n;
  gchar **parts = ipv4_parts (text, &n);
  gint64  numbers[4];
  gint64  address;
  char   *result = NULL;

  if (n == 0 || n > 4)
    goto out;
  for (guint i = 0; i < n; i++)
    {
      numbers[i] = ipv4_number (parts[i], strlen (parts[i]));
      if (numbers[i] < 0)
        goto out;
    }
  /* Every part but the last is at most 255; the last fills the rest. */
  for (guint i = 0; i + 1 < n; i++)
    {
      if (numbers[i] > 255)
        goto out;
    }
  if (numbers[n - 1] >= (G_GINT64_CONSTANT (1) << (8 * (5 - n))))
    goto out;
  address = numbers[n - 1];
  for (guint i = 0; i + 1 < n; i++)
    address += numbers[i] << (8 * (3 - i));
  result = g_strdup_printf ("%d.%d.%d.%d", (gint) ((address >> 24) & 0xff), (gint) ((address >> 16) & 0xff),
                            (gint) ((address >> 8) & 0xff), (gint) (address & 0xff));
out:
  g_strfreev (parts);
  return result;
}

char *
sb_origin_serialize_ipv6 (const char *text)
{
  guint    address[8] = { 0 };
  gint     piece_index = 0;
  gint     compress = -1;
  gsize    pointer = 0;
  gsize    length = strlen (text);
  gint     compressed = -1;
  gint     longest = 1;
  GString *output;

  if (length > 0 && text[0] == ':')
    {
      if (length < 2 || text[1] != ':')
        return NULL;
      pointer = 2;
      piece_index = 1;
      compress = piece_index;
    }
  while (pointer < length)
    {
      guint value = 0;
      gint  digits = 0;

      if (piece_index >= 8)
        return NULL;
      if (text[pointer] == ':')
        {
          if (compress >= 0)
            return NULL;
          pointer++;
          piece_index++;
          compress = piece_index;
          continue;
        }
      while (digits < 4 && pointer < length && hex_value (text[pointer]) >= 0)
        {
          value = value * 0x10 + (guint) hex_value (text[pointer]);
          pointer++;
          digits++;
        }
      if (pointer < length && text[pointer] == '.')
        {
          gint numbers_seen = 0;

          /* An embedded IPv4 address fills the last two pieces. */
          if (digits == 0 || piece_index > 6)
            return NULL;
          pointer -= (gsize) digits;
          while (pointer < length)
            {
              guint number;

              if (numbers_seen > 0)
                {
                  if (text[pointer] != '.' || numbers_seen >= 4)
                    return NULL;
                  pointer++;
                }
              if (pointer >= length || !g_ascii_isdigit (text[pointer]))
                return NULL;
              number = (guint) (text[pointer] - '0');
              pointer++;
              while (pointer < length && g_ascii_isdigit (text[pointer]))
                {
                  /* No leading zeros, and at most 255. */
                  if (number == 0)
                    return NULL;
                  number = number * 10 + (guint) (text[pointer] - '0');
                  if (number > 255)
                    return NULL;
                  pointer++;
                }
              address[piece_index] = address[piece_index] * 0x100 + number;
              numbers_seen++;
              if (numbers_seen == 2 || numbers_seen == 4)
                piece_index++;
            }
          if (numbers_seen != 4)
            return NULL;
          break;
        }
      if (pointer < length && text[pointer] == ':')
        {
          pointer++;
          if (pointer >= length)
            return NULL;
        }
      else if (pointer < length)
        {
          return NULL;
        }
      address[piece_index] = value;
      piece_index++;
    }

  if (compress >= 0)
    {
      gint swaps = piece_index - compress;

      piece_index = 7;
      while (piece_index != 0 && swaps > 0)
        {
          guint swap = address[piece_index];

          address[piece_index] = address[compress + swaps - 1];
          address[compress + swaps - 1] = swap;
          piece_index--;
          swaps--;
        }
    }
  else if (piece_index != 8)
    {
      return NULL;
    }

  /* The first longest run of two or more zero pieces is written `::`. */
  for (gint start = 0; start < 8;)
    {
      gint end = start;

      if (address[start] != 0)
        {
          start++;
          continue;
        }
      while (end < 8 && address[end] == 0)
        end++;
      if (end - start > longest)
        {
          compressed = start;
          longest = end - start;
        }
      start = end;
    }

  output = g_string_new (NULL);
  for (gint piece = 0; piece < 8;)
    {
      if (piece == compressed)
        {
          g_string_append (output, piece == 0 ? "::" : ":");
          piece += longest;
          continue;
        }
      g_string_append_printf (output, "%x", address[piece]);
      if (piece != 7)
        g_string_append_c (output, ':');
      piece++;
    }
  return g_string_free (output, FALSE);
}

/* The origin of @scheme, @host (an IPv6 address may be in brackets), and
 * @port (-1: none), in normal form, or NULL when it is not one. */
static char *
from_parts (const char *scheme_text,
            const char *host_text,
            gint        port)
{
  g_autofree char *scheme = NULL;
  g_autofree char *host = NULL;
  gsize            host_len = strlen (host_text);
  gint             scheme_default;

  if (host_len >= 2 && host_text[0] == '[' && host_text[host_len - 1] == ']')
    host = g_strndup (host_text + 1, host_len - 2);
  else
    host = g_strdup (host_text);
  if (scheme_text[0] == '\0' || host[0] == '\0' || port == 0 || port > 65535)
    return NULL;
  scheme = g_ascii_strdown (scheme_text, -1);
  if (strchr (host, ':') != NULL)
    {
      /* The same IPv6 address can be written in many ways; compare the one
       * form the URL Standard serializes. */
      char *serialized = sb_origin_serialize_ipv6 (host);

      if (serialized == NULL)
        return NULL;
      g_free (host);
      host = serialized;
    }
  else if (is_special_scheme (scheme) && ends_in_a_number (host))
    {
      /* So can an IPv4 address (`127.1`, `0x7f.0.0.1`, `0177.0.0.1`), in the
       * host of a special scheme. Other schemes have opaque hosts, which are
       * not parsed as IPv4 addresses. */
      char *serialized = sb_origin_serialize_ipv4 (host);

      if (serialized == NULL)
        return NULL;
      g_free (host);
      host = serialized;
    }
  else
    {
      /* WebKit lowercases the host of every origin, custom schemes included:
       * a page at `app://Local/` has the origin `app://local`. */
      char *lower = g_ascii_strdown (host, -1);

      g_free (host);
      host = lower;
    }
  scheme_default = default_port (scheme);
  if (port == scheme_default)
    port = -1;
  if (strchr (host, ':') != NULL)
    return port < 0 ? g_strdup_printf ("%s://[%s]", scheme, host)
                    : g_strdup_printf ("%s://[%s]:%d", scheme, host, port);
  return port < 0 ? g_strdup_printf ("%s://%s", scheme, host) : g_strdup_printf ("%s://%s:%d", scheme, host, port);
}

char *
sb_origin_normalize (const char *text)
{
  const char      *separator;
  g_autofree char *scheme = NULL;
  g_autofree char *authority = NULL;
  g_autofree char *host = NULL;
  const char      *port_text = NULL;
  gsize            authority_len;
  gint             port = -1;

  if (text == NULL)
    return NULL;
  separator = strstr (text, "://");
  if (separator == NULL)
    return NULL;
  /* A scheme starts with a letter and continues with letters, digits, `+`,
   * `-`, or `.` (RFC 3986). */
  scheme = g_strndup (text, (gsize) (separator - text));
  if (!g_ascii_isalpha (scheme[0]))
    return NULL;
  for (const char *c = scheme; *c != '\0'; c++)
    {
      if (!g_ascii_isalnum (*c) && *c != '-' && *c != '+' && *c != '.')
        return NULL;
    }
  /* A path, query, fragment, or user must not be there: the entry is only
   * `scheme://host` or `scheme://host:port`, a trailing `/` aside. */
  if (strpbrk (text, "@?#") != NULL)
    return NULL;
  authority = g_strdup (separator + 3);
  authority_len = strlen (authority);
  if (authority_len > 0 && authority[authority_len - 1] == '/')
    authority[--authority_len] = '\0';
  if (authority_len == 0)
    return NULL;

  if (authority[0] == '[')
    {
      char *bracket = strchr (authority, ']');
      gsize address_len;

      if (bracket == NULL)
        return NULL;
      /* A bracketed host is an IPv6 address: it must contain a colon (so it
       * is not a plain host name in brackets), and its characters must be IPv6
       * characters. from_parts() serializes it, which rejects an address that
       * is not valid. */
      address_len = (gsize) (bracket - authority - 1);
      if (address_len == 0 || memchr (authority + 1, ':', address_len) == NULL)
        return NULL;
      for (gsize i = 1; i <= address_len; i++)
        {
          if (!is_ipv6_character (authority[i]))
            return NULL;
        }
      host = g_strndup (authority, address_len + 2);
      if (bracket[1] == ':')
        port_text = bracket + 2;
      else if (bracket[1] != '\0')
        return NULL;
    }
  else
    {
      char *colon = strchr (authority, ':');

      if (colon != NULL)
        {
          host = g_strndup (authority, (gsize) (colon - authority));
          port_text = colon + 1;
        }
      else
        {
          host = g_strdup (authority);
        }
      if (host[0] == '\0')
        return NULL;
      for (const char *c = host; *c != '\0'; c++)
        {
          if (!is_host_character (*c))
            return NULL;
        }
    }

  if (port_text != NULL)
    {
      gsize digits;

      if (port_text[0] == '\0')
        return NULL;
      for (const char *c = port_text; *c != '\0'; c++)
        {
          if (!g_ascii_isdigit (*c))
            return NULL;
        }
      /* Leading zeros do not change the port (`:000443` is 443), as the URL
       * Standard and the other adapters read it. They are skipped before the
       * length check, which only keeps the value from overflowing. */
      while (*port_text == '0')
        port_text++;
      digits = strlen (port_text);
      if (digits > 5)
        return NULL;
      port = 0;
      for (const char *c = port_text; *c != '\0'; c++)
        port = port * 10 + (*c - '0');
      if (port < 1 || port > 65535)
        return NULL;
    }
  return from_parts (scheme, host, port);
}

SbOriginRule *
sb_origin_rule_new_any (void)
{
  SbOriginRule *rule = g_new0 (SbOriginRule, 1);

  rule->any = TRUE;
  return rule;
}

SbOriginRule *
sb_origin_rule_new (const char *const *origins,
                    GError           **error)
{
  SbOriginRule *rule = g_new0 (SbOriginRule, 1);

  rule->origins = g_hash_table_new_full (g_str_hash, g_str_equal, g_free, NULL);
  for (gsize i = 0; origins != NULL && origins[i] != NULL; i++)
    {
      char *origin = sb_origin_normalize (origins[i]);

      if (origin == NULL)
        {
          g_set_error (error, SLIM_BRIDGE_ERROR, SLIM_BRIDGE_ERROR_INVALID_ORIGIN, "Not a valid origin: %s", origins[i]);
          sb_origin_rule_free (rule);
          return NULL;
        }
      g_hash_table_add (rule->origins, origin);
    }
  return rule;
}

gboolean
sb_origin_rule_allows (const SbOriginRule *rule,
                       const char         *origin)
{
  if (rule == NULL)
    return FALSE;
  if (rule->any)
    return TRUE;
  return origin != NULL && g_hash_table_contains (rule->origins, origin);
}

void
sb_origin_rule_free (SbOriginRule *rule)
{
  if (rule == NULL)
    return;
  g_clear_pointer (&rule->origins, g_hash_table_unref);
  g_free (rule);
}
