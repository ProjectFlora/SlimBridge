/*
 * The rules of spec/protocol.md that do not depend on state.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-protocol.h"

#include <string.h>

gboolean
sb_is_valid_name (const char *name,
                  gsize       len)
{
  guint segments = 0;
  gsize i = 0;

  if (name == NULL || len == 0 || len > 128)
    return FALSE;
  while (i < len)
    {
      /* A segment: [a-z][a-zA-Z0-9]* */
      if (!(name[i] >= 'a' && name[i] <= 'z'))
        return FALSE;
      i++;
      while (i < len && g_ascii_isalnum (name[i]))
        i++;
      segments++;
      if (i == len)
        break;
      if (name[i] != '.')
        return FALSE;
      i++;
      if (i == len)
        return FALSE; /* a trailing '.' */
    }
  return segments >= 2;
}

gboolean
sb_is_valid_module_name (const char *module)
{
  /* The segment rule of sb_is_valid_name(), and its length limit. */
  gsize len;

  if (module == NULL || !(module[0] >= 'a' && module[0] <= 'z'))
    return FALSE;
  len = strlen (module);
  if (len > 128)
    return FALSE;
  for (gsize i = 1; i < len; i++)
    {
      if (!g_ascii_isalnum (module[i]))
        return FALSE;
    }
  return TRUE;
}

gboolean
sb_is_valid_id (const char *id,
                gsize       len)
{
  if (id == NULL || len == 0 || len > 64)
    return FALSE;
  for (gsize i = 0; i < len; i++)
    {
      if ((guchar) id[i] < 0x21 || (guchar) id[i] > 0x7E)
        return FALSE;
    }
  return TRUE;
}

gboolean
sb_is_reserved_name (const char *name)
{
  return g_str_has_prefix (name, SB_RESERVED_PREFIX);
}
