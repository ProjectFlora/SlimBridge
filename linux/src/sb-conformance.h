/*
 * The conformance suite's hooks into the bridge. Internal: the header is not
 * installed and the shared library does not export the functions, so the
 * harness links the library's code statically (tests/meson.build).
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#pragma once

#include <slimbridge/slimbridge.h>

G_BEGIN_DECLS

/*
 * Arms the ready hold (conformance/README.md, "Late attachment"), like the
 * test-only hooks the other platforms' adapters carry. While it is held, the
 * bridge sends no slimbridge.ready, and messages from the page are dropped
 * unprocessed, so the page's first hello goes unanswered. Arm it before the
 * page loads; sb_bridge_send_ready_for_conformance() releases the hold.
 */
void sb_bridge_hold_ready_for_conformance (SlimBridgeBridge *bridge);

/*
 * Releases the hold set by sb_bridge_hold_ready_for_conformance(), and sends
 * slimbridge.ready to the page once. When the page's token is adopted
 * already, the ready goes out now; when it is not yet, the request is
 * remembered, and the ready goes out when the token is adopted. Calling it
 * without a hold, or again after the release, does nothing.
 */
void sb_bridge_send_ready_for_conformance (SlimBridgeBridge *bridge);

G_END_DECLS
