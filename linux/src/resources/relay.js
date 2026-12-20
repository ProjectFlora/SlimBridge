// SlimBridge for WebKitGTK: the relay, in the isolated script world
// "slimbridge", in the top frame, at document start.
//
// The script message handler is registered only in this world, so page
// scripts, and scripts in any frame, cannot post to it. The relay carries
// the facade's messages to it, with the document's origin, read in this
// world, where the page cannot redefine it, and a random token for the
// document. The native side delivers to it with the token it expects, and
// the relay passes a delivery on only when the token is its own, so a
// message never reaches a document it was not meant for.
//
// Copyright 2026 ProjectFlora
// SPDX-License-Identifier: Apache-2.0
(() => {
  'use strict';
  const handler = window.webkit?.messageHandlers?.slimbridge;
  if (handler === undefined) return;
  const doc = document;
  const words = new Uint32Array(4);
  crypto.getRandomValues(words);
  const token = Array.from(words, (word) => word.toString(16).padStart(8, '0')).join('');
  const READY = '{"event":"slimbridge.ready"}';
  const post = (message) => handler.postMessage(message);
  const dispatch = (type, detail) => doc.dispatchEvent(new CustomEvent(type, { detail }));

  doc.addEventListener('slimbridge:send', (event) => {
    const text = event.detail;
    if (typeof text === 'string') post({ token, origin: self.origin, text });
  });
  doc.addEventListener('slimbridge:facade', () => dispatch('slimbridge:relay'));
  // A page restored from the back/forward cache keeps its token, and
  // announces it again, so the native side can resume its handshake.
  window.addEventListener('pageshow', (event) => {
    if (event.persisted) post({ token, origin: self.origin });
  });
  // Called by the native side, in this world, with the token it expects.
  // An empty token is accepted only for the ready signal.
  window.__slimbridgeRelayDeliver = (to, text) => {
    if (to === '' ? text !== READY : to !== token) return false;
    dispatch('slimbridge:receive', text);
    return true;
  };
  // The native side asks the attached view's relay for its token, to tell
  // its documents from those of other views that share the handler.
  window.__slimbridgeRelayToken = token;
  // The presence notice: the native side learns the document's token, and
  // sends slimbridge.ready once the token is confirmed.
  post({ token, origin: self.origin });
  dispatch('slimbridge:relay');
})();
