/*
 * The differences between the two WebKitGTK APIs the adapter supports
 * (webkitgtk-6.0 and webkit2gtk-4.1), in one place. Meson defines
 * SLIM_BRIDGE_WEBKIT_6 to 1 for webkitgtk-6.0 and to 0 for webkit2gtk-4.1.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#pragma once

#if SLIM_BRIDGE_WEBKIT_6
#include <webkit/webkit.h>
#else
#include <webkit2/webkit2.h>
#endif

/* The argument of the script-message-received signal. */
#if SLIM_BRIDGE_WEBKIT_6
typedef JSCValue SbScriptMessage;
#else
typedef WebKitJavascriptResult SbScriptMessage;
#endif

/* The value a script message carries (transfer none). */
static inline JSCValue *
sb_script_message_get_value (SbScriptMessage *message)
{
#if SLIM_BRIDGE_WEBKIT_6
  return message;
#else
  return webkit_javascript_result_get_js_value (message);
#endif
}

/* Registers the script message handler @name, available only in the script
 * world @world. FALSE when the name is taken in that world. */
static inline gboolean
sb_register_script_message_handler (WebKitUserContentManager *manager,
                                    const char               *name,
                                    const char               *world)
{
#if SLIM_BRIDGE_WEBKIT_6
  return webkit_user_content_manager_register_script_message_handler (manager, name, world);
#else
  return webkit_user_content_manager_register_script_message_handler_in_world (manager, name, world);
#endif
}

static inline void
sb_unregister_script_message_handler (WebKitUserContentManager *manager,
                                      const char               *name,
                                      const char               *world)
{
#if SLIM_BRIDGE_WEBKIT_6
  webkit_user_content_manager_unregister_script_message_handler (manager, name, world);
#else
  webkit_user_content_manager_unregister_script_message_handler_in_world (manager, name, world);
#endif
}
