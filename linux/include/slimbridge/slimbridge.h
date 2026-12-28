/*
 * SlimBridge for WebKitGTK: the public API.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#ifndef SLIMBRIDGE_H
#define SLIMBRIDGE_H

#include <gio/gio.h>
#include <glib-object.h>

G_BEGIN_DECLS

/*
 * The web view type of the WebKitGTK API the library was built for
 * (webkitgtk-6.0 or webkit2gtk-4.1). Include that API's header to use it.
 */
typedef struct _WebKitWebView WebKitWebView;

/**
 * SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE:
 *
 * The size limit every implementation accepts, and the default: 1 MiB
 * (spec section 10).
 */
#define SLIM_BRIDGE_DEFAULT_MAX_MESSAGE_SIZE 1048576

/**
 * SlimBridgeError:
 * @SLIM_BRIDGE_ERROR_NOT_SUPPORTED: The WebKitGTK release in use is older
 *   than the minimum (2.52).
 * @SLIM_BRIDGE_ERROR_INVALID_STATE: The bridge is attached already, was
 *   detached, or the web view cannot take the bridge's script message handler.
 * @SLIM_BRIDGE_ERROR_INVALID_NAME: A method or event name is not valid
 *   (spec section 8).
 * @SLIM_BRIDGE_ERROR_RESERVED_NAME: A method or event name is in the
 *   reserved `slimbridge` module.
 * @SLIM_BRIDGE_ERROR_ALREADY_REGISTERED: The method has a handler already.
 * @SLIM_BRIDGE_ERROR_INVALID_JSON: A JSON text is not valid JSON, is not
 *   valid UTF-8, has duplicate member names, or nests too deep.
 * @SLIM_BRIDGE_ERROR_INVALID_ARGUMENT: Another argument is not valid, such
 *   as call parameters that are not a JSON object.
 * @SLIM_BRIDGE_ERROR_INVALID_MODULE: A module name is not one lowerCamelCase
 *   segment (spec section 8).
 * @SLIM_BRIDGE_ERROR_INVALID_ORIGIN: An origin allowlist entry is not an
 *   origin of the form `scheme://host` or `scheme://host:port`.
 *
 * Errors in the %SLIM_BRIDGE_ERROR domain: mistakes in how the API is used.
 */
typedef enum
{
  SLIM_BRIDGE_ERROR_NOT_SUPPORTED,
  SLIM_BRIDGE_ERROR_INVALID_STATE,
  SLIM_BRIDGE_ERROR_INVALID_NAME,
  SLIM_BRIDGE_ERROR_RESERVED_NAME,
  SLIM_BRIDGE_ERROR_ALREADY_REGISTERED,
  SLIM_BRIDGE_ERROR_INVALID_JSON,
  SLIM_BRIDGE_ERROR_INVALID_ARGUMENT,
  SLIM_BRIDGE_ERROR_INVALID_MODULE,
  SLIM_BRIDGE_ERROR_INVALID_ORIGIN,
} SlimBridgeError;

/**
 * SlimBridgeProtocolError:
 * @SLIM_BRIDGE_PROTOCOL_ERROR_PARSE_ERROR: -32700, the message is not valid JSON.
 * @SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_MESSAGE: -32600, not a valid request.
 * @SLIM_BRIDGE_PROTOCOL_ERROR_METHOD_NOT_FOUND: -32601, no such method.
 * @SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_PARAMS: -32602, the params were rejected.
 * @SLIM_BRIDGE_PROTOCOL_ERROR_INTERNAL_ERROR: -32603, the callee failed.
 * @SLIM_BRIDGE_PROTOCOL_ERROR_ORIGIN_NOT_ALLOWED: -32000, the origin may not
 *   use the module.
 * @SLIM_BRIDGE_PROTOCOL_ERROR_TIMEOUT: -32001, no response in time.
 * @SLIM_BRIDGE_PROTOCOL_ERROR_CANCELLED: -32002, the caller cancelled.
 * @SLIM_BRIDGE_PROTOCOL_ERROR_MESSAGE_TOO_LARGE: -32003, over the size or
 *   depth limit.
 * @SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED: -32004, no handshake, or the
 *   page went away.
 * @SLIM_BRIDGE_PROTOCOL_ERROR_UNSUPPORTED_PROTOCOL_VERSION: -32005, no
 *   protocol version in common.
 *
 * The reserved error codes of spec section 9.2. Errors in the
 * %SLIM_BRIDGE_PROTOCOL_ERROR domain carry one of them as their code, or the
 * code of the page's own error object, which may be any 32-bit integer.
 */
typedef enum
{
  SLIM_BRIDGE_PROTOCOL_ERROR_PARSE_ERROR = -32700,
  SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_MESSAGE = -32600,
  SLIM_BRIDGE_PROTOCOL_ERROR_METHOD_NOT_FOUND = -32601,
  SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_PARAMS = -32602,
  SLIM_BRIDGE_PROTOCOL_ERROR_INTERNAL_ERROR = -32603,
  SLIM_BRIDGE_PROTOCOL_ERROR_ORIGIN_NOT_ALLOWED = -32000,
  SLIM_BRIDGE_PROTOCOL_ERROR_TIMEOUT = -32001,
  SLIM_BRIDGE_PROTOCOL_ERROR_CANCELLED = -32002,
  SLIM_BRIDGE_PROTOCOL_ERROR_MESSAGE_TOO_LARGE = -32003,
  SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED = -32004,
  SLIM_BRIDGE_PROTOCOL_ERROR_UNSUPPORTED_PROTOCOL_VERSION = -32005,
} SlimBridgeProtocolError;

/**
 * SlimBridgeDiagnosticKind:
 * @SLIM_BRIDGE_DIAGNOSTIC_PARSE_ERROR: A message is not valid JSON (-32700).
 * @SLIM_BRIDGE_DIAGNOSTIC_TOO_DEEP: A message nests deeper than 512 levels;
 *   dropped like an oversized message.
 * @SLIM_BRIDGE_DIAGNOSTIC_DUPLICATE_MEMBER: An object in a message has two
 *   members with the same name.
 * @SLIM_BRIDGE_DIAGNOSTIC_NOT_AN_OBJECT: A message's top-level value is not an
 *   object.
 * @SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE: A message is not valid: an invalid
 *   response or event, a message that matches no kind, or one that is not a
 *   string.
 * @SLIM_BRIDGE_DIAGNOSTIC_MISSING_ID: A request has no valid `id`, so it
 *   cannot be answered.
 * @SLIM_BRIDGE_DIAGNOSTIC_MESSAGE_TOO_LARGE: A received message is larger
 *   than the size limit.
 * @SLIM_BRIDGE_DIAGNOSTIC_RECEIVED_BEFORE_HANDSHAKE: An application event
 *   arrived before the page's handshake completed.
 * @SLIM_BRIDGE_DIAGNOSTIC_UNKNOWN_RESPONSE: A response matches no outstanding
 *   request.
 * @SLIM_BRIDGE_DIAGNOSTIC_HANDLER_ERROR: A handler answered with a result
 *   that is not valid JSON, or did not answer at all; the page received
 *   -32603.
 * @SLIM_BRIDGE_DIAGNOSTIC_RESPONSE_TOO_LARGE: A response was over the size
 *   or depth limit and was replaced with -32003.
 * @SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ERROR: A message to the page could not be
 *   delivered.
 * @SLIM_BRIDGE_DIAGNOSTIC_EVENT_TOO_LARGE: An event the application emitted
 *   was over the size or depth limit and was not sent.
 * @SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED: A queued event was dropped because
 *   its page went away or the bridge was detached.
 * @SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT: A message came from a document
 *   other than the page's current one, and was dropped.
 * @SLIM_BRIDGE_DIAGNOSTIC_ORIGIN_NOT_ALLOWED: A request came from an origin
 *   that is not on the allowlist of its method's module; the page received
 *   -32000.
 * @SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED: An event or a call of
 *   the application was not delivered, because the page's origin is not on
 *   the delivery allowlist; the event was dropped, the call failed with
 *   -32004.
 *
 * What a #SlimBridgeBridge::diagnostic signal reports. New values are added
 * at the end.
 */
typedef enum
{
  SLIM_BRIDGE_DIAGNOSTIC_PARSE_ERROR,
  SLIM_BRIDGE_DIAGNOSTIC_TOO_DEEP,
  SLIM_BRIDGE_DIAGNOSTIC_DUPLICATE_MEMBER,
  SLIM_BRIDGE_DIAGNOSTIC_NOT_AN_OBJECT,
  SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE,
  SLIM_BRIDGE_DIAGNOSTIC_MISSING_ID,
  SLIM_BRIDGE_DIAGNOSTIC_MESSAGE_TOO_LARGE,
  SLIM_BRIDGE_DIAGNOSTIC_RECEIVED_BEFORE_HANDSHAKE,
  SLIM_BRIDGE_DIAGNOSTIC_UNKNOWN_RESPONSE,
  SLIM_BRIDGE_DIAGNOSTIC_HANDLER_ERROR,
  SLIM_BRIDGE_DIAGNOSTIC_RESPONSE_TOO_LARGE,
  SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ERROR,
  SLIM_BRIDGE_DIAGNOSTIC_EVENT_TOO_LARGE,
  SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED,
  SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT,
  SLIM_BRIDGE_DIAGNOSTIC_ORIGIN_NOT_ALLOWED,
  SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED,
} SlimBridgeDiagnosticKind;

#define SLIM_BRIDGE_ERROR (slim_bridge_error_quark ())
GQuark slim_bridge_error_quark (void);

#define SLIM_BRIDGE_PROTOCOL_ERROR (slim_bridge_protocol_error_quark ())
GQuark slim_bridge_protocol_error_quark (void);

#define SLIM_BRIDGE_TYPE_ERROR (slim_bridge_error_get_type ())
GType slim_bridge_error_get_type (void) G_GNUC_CONST;

#define SLIM_BRIDGE_TYPE_PROTOCOL_ERROR (slim_bridge_protocol_error_get_type ())
GType slim_bridge_protocol_error_get_type (void) G_GNUC_CONST;

#define SLIM_BRIDGE_TYPE_DIAGNOSTIC_KIND (slim_bridge_diagnostic_kind_get_type ())
GType slim_bridge_diagnostic_kind_get_type (void) G_GNUC_CONST;

/**
 * SlimBridgeInvocation:
 *
 * One request from the page, handed to a #SlimBridgeMethodHandler. The
 * handler answers it exactly once, now or later, with
 * slim_bridge_invocation_return_result() or
 * slim_bridge_invocation_return_error(). An invocation that is finalized
 * without an answer is answered with -32603 (Internal error).
 */
#define SLIM_BRIDGE_TYPE_INVOCATION (slim_bridge_invocation_get_type ())
G_DECLARE_FINAL_TYPE (SlimBridgeInvocation, slim_bridge_invocation, SLIM_BRIDGE, INVOCATION, GObject)

const char *slim_bridge_invocation_get_method (SlimBridgeInvocation *invocation);
const char *slim_bridge_invocation_get_params (SlimBridgeInvocation *invocation);
const char *slim_bridge_invocation_get_origin (SlimBridgeInvocation *invocation);

void slim_bridge_invocation_return_result (SlimBridgeInvocation *invocation,
                                           const char           *result_json);

void slim_bridge_invocation_return_error (SlimBridgeInvocation *invocation,
                                          gint                  code,
                                          const char           *message,
                                          const char           *data_json);

/**
 * SlimBridgeBridge:
 *
 * The bridge between one WebKitWebView and the app.
 */
#define SLIM_BRIDGE_TYPE_BRIDGE (slim_bridge_bridge_get_type ())
G_DECLARE_FINAL_TYPE (SlimBridgeBridge, slim_bridge_bridge, SLIM_BRIDGE, BRIDGE, GObject)

/**
 * SlimBridgeMethodHandler:
 * @bridge: the bridge that received the request
 * @invocation: (transfer full): the request; answer it exactly once
 * @user_data: the data passed when the handler was registered
 *
 * Handles a request for a registered method.
 */
typedef void (*SlimBridgeMethodHandler) (SlimBridgeBridge     *bridge,
                                         SlimBridgeInvocation *invocation,
                                         gpointer              user_data);

SlimBridgeBridge *slim_bridge_bridge_new (void);

guint    slim_bridge_bridge_get_max_message_size (SlimBridgeBridge *bridge);
gboolean slim_bridge_bridge_get_injects_shim (SlimBridgeBridge *bridge);

gboolean slim_bridge_bridge_attach (SlimBridgeBridge *bridge,
                                    WebKitWebView    *web_view,
                                    GError          **error);

void slim_bridge_bridge_detach (SlimBridgeBridge *bridge);

/**
 * slim_bridge_bridge_hold_ready_for_conformance:
 * @bridge: a #SlimBridgeBridge
 *
 * Conformance testing only (conformance/README.md, "Late attachment"):
 * arms the ready hold, like the test-only hooks the other platforms'
 * adapters carry. While it is held, the bridge sends no
 * slimbridge.ready, and messages from the page are dropped unprocessed,
 * so the page's first hello goes unanswered. Arm it before the page
 * loads; slim_bridge_bridge_send_ready_for_conformance() releases the
 * hold. Not part of the app-facing API.
 */
void slim_bridge_bridge_hold_ready_for_conformance (SlimBridgeBridge *bridge);

/**
 * slim_bridge_bridge_send_ready_for_conformance:
 * @bridge: a #SlimBridgeBridge
 *
 * Conformance testing only: releases the hold set by
 * slim_bridge_bridge_hold_ready_for_conformance(), and sends
 * slimbridge.ready to the page once. When the page's token is adopted
 * already, the ready goes out now; when it is not yet, the request is
 * remembered, and the ready goes out when the token is adopted. Calling
 * it without a hold, or again after the release, does nothing. Not part
 * of the app-facing API.
 */
void slim_bridge_bridge_send_ready_for_conformance (SlimBridgeBridge *bridge);

gboolean slim_bridge_bridge_register_method (SlimBridgeBridge       *bridge,
                                             const char             *method,
                                             SlimBridgeMethodHandler handler,
                                             gpointer                user_data,
                                             GDestroyNotify          destroy,
                                             GError                **error);

/**
 * slim_bridge_bridge_unregister_method:
 * @bridge: a #SlimBridgeBridge
 * @method: the method name
 *
 * Unregisters the handler of a method. A handler that is running while its
 * own method is unregistered, or while the bridge is detached, keeps its
 * `user_data` for the rest of that call, and the `destroy` notify given at
 * registration runs after the call returns.
 *
 * Returns: %TRUE if a handler was registered for @method
 */
gboolean slim_bridge_bridge_unregister_method (SlimBridgeBridge *bridge,
                                               const char       *method);

gboolean slim_bridge_bridge_set_allowed_origins (SlimBridgeBridge  *bridge,
                                                 const char        *module,
                                                 const char *const *origins,
                                                 GError           **error);

gboolean slim_bridge_bridge_allow_any_origin (SlimBridgeBridge *bridge,
                                              const char       *module,
                                              GError          **error);

gboolean slim_bridge_bridge_remove_allowed_origins (SlimBridgeBridge *bridge,
                                                    const char       *module);

gboolean slim_bridge_bridge_set_delivery_allowed_origins (SlimBridgeBridge  *bridge,
                                                          const char *const *origins,
                                                          GError           **error);

void slim_bridge_bridge_allow_delivery_to_any_origin (SlimBridgeBridge *bridge);

void slim_bridge_bridge_remove_delivery_allowed_origins (SlimBridgeBridge *bridge);

gboolean slim_bridge_bridge_emit (SlimBridgeBridge *bridge,
                                  const char       *event,
                                  const char       *data_json,
                                  GError          **error);

void slim_bridge_bridge_call (SlimBridgeBridge   *bridge,
                              const char         *method,
                              const char         *params_json,
                              gint                timeout_ms,
                              GCancellable       *cancellable,
                              GAsyncReadyCallback callback,
                              gpointer            user_data);

char *slim_bridge_bridge_call_finish (SlimBridgeBridge *bridge,
                                      GAsyncResult     *result,
                                      char            **error_data,
                                      GError          **error);

gboolean slim_bridge_is_supported (void);

const gint *slim_bridge_get_protocol_versions (gsize *n_versions);

G_END_DECLS

#endif /* SLIMBRIDGE_H */
