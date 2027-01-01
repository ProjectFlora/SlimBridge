/*
 * Error domains, enum types, and the protocol versions.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include <slimbridge/slimbridge.h>

G_DEFINE_QUARK (slim-bridge-error-quark, slim_bridge_error)
G_DEFINE_QUARK (slim-bridge-protocol-error-quark, slim_bridge_protocol_error)

static GType
register_enum (gsize            *once,
               const char       *name,
               const GEnumValue *values)
{
  if (g_once_init_enter (once))
    {
      GType type = g_enum_register_static (g_intern_static_string (name), values);

      g_once_init_leave (once, type);
    }
  return (GType) *once;
}

GType
slim_bridge_error_get_type (void)
{
  static gsize            type = 0;
  static const GEnumValue values[] = {
    { SLIM_BRIDGE_ERROR_NOT_SUPPORTED, "SLIM_BRIDGE_ERROR_NOT_SUPPORTED", "not-supported" },
    { SLIM_BRIDGE_ERROR_INVALID_STATE, "SLIM_BRIDGE_ERROR_INVALID_STATE", "invalid-state" },
    { SLIM_BRIDGE_ERROR_INVALID_NAME, "SLIM_BRIDGE_ERROR_INVALID_NAME", "invalid-name" },
    { SLIM_BRIDGE_ERROR_RESERVED_NAME, "SLIM_BRIDGE_ERROR_RESERVED_NAME", "reserved-name" },
    { SLIM_BRIDGE_ERROR_ALREADY_REGISTERED, "SLIM_BRIDGE_ERROR_ALREADY_REGISTERED", "already-registered" },
    { SLIM_BRIDGE_ERROR_INVALID_JSON, "SLIM_BRIDGE_ERROR_INVALID_JSON", "invalid-json" },
    { SLIM_BRIDGE_ERROR_INVALID_ARGUMENT, "SLIM_BRIDGE_ERROR_INVALID_ARGUMENT", "invalid-argument" },
    { SLIM_BRIDGE_ERROR_INVALID_MODULE, "SLIM_BRIDGE_ERROR_INVALID_MODULE", "invalid-module" },
    { SLIM_BRIDGE_ERROR_INVALID_ORIGIN, "SLIM_BRIDGE_ERROR_INVALID_ORIGIN", "invalid-origin" },
    { 0, NULL, NULL },
  };

  return register_enum (&type, "SlimBridgeError", values);
}

GType
slim_bridge_protocol_error_get_type (void)
{
  static gsize            type = 0;
  static const GEnumValue values[] = {
    { SLIM_BRIDGE_PROTOCOL_ERROR_PARSE_ERROR, "SLIM_BRIDGE_PROTOCOL_ERROR_PARSE_ERROR", "parse-error" },
    { SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_MESSAGE, "SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_MESSAGE", "invalid-message" },
    { SLIM_BRIDGE_PROTOCOL_ERROR_METHOD_NOT_FOUND, "SLIM_BRIDGE_PROTOCOL_ERROR_METHOD_NOT_FOUND", "method-not-found" },
    { SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_PARAMS, "SLIM_BRIDGE_PROTOCOL_ERROR_INVALID_PARAMS", "invalid-params" },
    { SLIM_BRIDGE_PROTOCOL_ERROR_INTERNAL_ERROR, "SLIM_BRIDGE_PROTOCOL_ERROR_INTERNAL_ERROR", "internal-error" },
    { SLIM_BRIDGE_PROTOCOL_ERROR_ORIGIN_NOT_ALLOWED, "SLIM_BRIDGE_PROTOCOL_ERROR_ORIGIN_NOT_ALLOWED",
      "origin-not-allowed" },
    { SLIM_BRIDGE_PROTOCOL_ERROR_TIMEOUT, "SLIM_BRIDGE_PROTOCOL_ERROR_TIMEOUT", "timeout" },
    { SLIM_BRIDGE_PROTOCOL_ERROR_CANCELLED, "SLIM_BRIDGE_PROTOCOL_ERROR_CANCELLED", "cancelled" },
    { SLIM_BRIDGE_PROTOCOL_ERROR_MESSAGE_TOO_LARGE, "SLIM_BRIDGE_PROTOCOL_ERROR_MESSAGE_TOO_LARGE",
      "message-too-large" },
    { SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED, "SLIM_BRIDGE_PROTOCOL_ERROR_NOT_CONNECTED", "not-connected" },
    { SLIM_BRIDGE_PROTOCOL_ERROR_UNSUPPORTED_PROTOCOL_VERSION,
      "SLIM_BRIDGE_PROTOCOL_ERROR_UNSUPPORTED_PROTOCOL_VERSION", "unsupported-protocol-version" },
    { 0, NULL, NULL },
  };

  return register_enum (&type, "SlimBridgeProtocolError", values);
}

GType
slim_bridge_diagnostic_kind_get_type (void)
{
  static gsize            type = 0;
  static const GEnumValue values[] = {
    { SLIM_BRIDGE_DIAGNOSTIC_PARSE_ERROR, "SLIM_BRIDGE_DIAGNOSTIC_PARSE_ERROR", "parse-error" },
    { SLIM_BRIDGE_DIAGNOSTIC_TOO_DEEP, "SLIM_BRIDGE_DIAGNOSTIC_TOO_DEEP", "too-deep" },
    { SLIM_BRIDGE_DIAGNOSTIC_DUPLICATE_MEMBER, "SLIM_BRIDGE_DIAGNOSTIC_DUPLICATE_MEMBER", "duplicate-member" },
    { SLIM_BRIDGE_DIAGNOSTIC_NOT_AN_OBJECT, "SLIM_BRIDGE_DIAGNOSTIC_NOT_AN_OBJECT", "not-an-object" },
    { SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE, "SLIM_BRIDGE_DIAGNOSTIC_INVALID_MESSAGE", "invalid-message" },
    { SLIM_BRIDGE_DIAGNOSTIC_MISSING_ID, "SLIM_BRIDGE_DIAGNOSTIC_MISSING_ID", "missing-id" },
    { SLIM_BRIDGE_DIAGNOSTIC_MESSAGE_TOO_LARGE, "SLIM_BRIDGE_DIAGNOSTIC_MESSAGE_TOO_LARGE", "message-too-large" },
    { SLIM_BRIDGE_DIAGNOSTIC_RECEIVED_BEFORE_HANDSHAKE, "SLIM_BRIDGE_DIAGNOSTIC_RECEIVED_BEFORE_HANDSHAKE",
      "received-before-handshake" },
    { SLIM_BRIDGE_DIAGNOSTIC_UNKNOWN_RESPONSE, "SLIM_BRIDGE_DIAGNOSTIC_UNKNOWN_RESPONSE", "unknown-response" },
    { SLIM_BRIDGE_DIAGNOSTIC_HANDLER_ERROR, "SLIM_BRIDGE_DIAGNOSTIC_HANDLER_ERROR", "handler-error" },
    { SLIM_BRIDGE_DIAGNOSTIC_RESPONSE_TOO_LARGE, "SLIM_BRIDGE_DIAGNOSTIC_RESPONSE_TOO_LARGE", "response-too-large" },
    { SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ERROR, "SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ERROR", "delivery-error" },
    { SLIM_BRIDGE_DIAGNOSTIC_EVENT_TOO_LARGE, "SLIM_BRIDGE_DIAGNOSTIC_EVENT_TOO_LARGE", "event-too-large" },
    { SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED, "SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED", "event-dropped" },
    { SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT, "SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT", "stale-document" },
    { SLIM_BRIDGE_DIAGNOSTIC_ORIGIN_NOT_ALLOWED, "SLIM_BRIDGE_DIAGNOSTIC_ORIGIN_NOT_ALLOWED", "origin-not-allowed" },
    { SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED, "SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED",
      "delivery-origin-not-allowed" },
    { SLIM_BRIDGE_DIAGNOSTIC_PARSE_QUEUE_FULL, "SLIM_BRIDGE_DIAGNOSTIC_PARSE_QUEUE_FULL", "parse-queue-full" },
    { 0, NULL, NULL },
  };

  return register_enum (&type, "SlimBridgeDiagnosticKind", values);
}

/**
 * slim_bridge_get_protocol_versions:
 * @n_versions: (out): the number of versions
 *
 * The protocol versions this library supports (spec section 13.2).
 *
 * Returns: (array length=n_versions) (transfer none): the protocol versions
 *   this library supports (spec section 13.2).
 */
const gint *
slim_bridge_get_protocol_versions (gsize *n_versions)
{
  static const gint versions[] = { 1 };

  if (n_versions != NULL)
    *n_versions = G_N_ELEMENTS (versions);
  return versions;
}
