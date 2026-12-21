/*
 * The native test API of the conformance suite (conformance/README.md,
 * "Native test API"), registered on the Linux adapter under test.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#pragma once

#include <slimbridge/slimbridge.h>

G_BEGIN_DECLS

/*
 * Registers the native test API on @bridge: conformance.echo,
 * conformance.fail, conformance.emit, conformance.callJs, and
 * conformance.slowReply, and allows @origin (the runner page's origin) for
 * the conformance module and for delivery: the adapter gates both by the
 * page's origin (#50), so the page may call the module and receive the app's
 * events and calls only with @origin on the lists. conformance.events is not
 * registered: the adapter has no native event listener API yet (as on Windows
 * and Android), so the harness does not offer the nativeEvents capability.
 *
 * Every method checks its params as the table in conformance/README.md
 * says; params that do not follow it are answered with -32602 (Invalid
 * params). Other method names in the conformance module stay unregistered,
 * so a case can use one to get -32601 (Method not found).
 *
 * Fails with a %SLIM_BRIDGE_ERROR when the allowlists or a method cannot be
 * set or registered, and leaves @error set.
 *
 * Returns: whether the API is registered.
 */
gboolean conformance_native_register (SlimBridgeBridge *bridge,
                                      const char       *origin,
                                      GError          **error);

G_END_DECLS
