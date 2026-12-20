// SlimBridge for WebKitGTK: the facade, in the page's script world, in the
// top frame, at document start, before the shim.
//
// It gives the shim's webkit transport the handler it looks for,
// window.webkit.messageHandlers.slimbridge, and passes messages to and from
// the relay, which runs in the isolated script world that holds the real
// script message handler. The two worlds share the DOM, so they talk through
// CustomEvents on the document, with the JSON text of one message as the
// detail. Only scripts with access to the top document can dispatch them;
// window.postMessage is not used, because any frame can post to the window.
//
// Copyright 2026 ProjectFlora
// SPDX-License-Identifier: Apache-2.0
(() => {
  'use strict';
  const doc = document;
  const dispatch = (type, detail) => doc.dispatchEvent(new CustomEvent(type, { detail }));
  // Messages sent before the relay listens wait here. Each side announces
  // itself, so whichever starts second connects the two.
  let relayUp = false;
  const queue = [];
  doc.addEventListener('slimbridge:relay', () => {
    if (relayUp) return;
    relayUp = true;
    for (const text of queue.splice(0)) dispatch('slimbridge:send', text);
  });
  // The relay delivers what the native side sends; the shim installs the
  // receive function while its bridge listens.
  doc.addEventListener('slimbridge:receive', (event) => {
    const text = event.detail;
    const receive = window.__slimbridgeReceive;
    if (typeof text === 'string' && typeof receive === 'function') receive(text);
  });
  const handler = Object.freeze({
    postMessage(message) {
      const text = String(message);
      if (relayUp) dispatch('slimbridge:send', text);
      else queue.push(text);
    },
  });
  let webkit = window.webkit;
  if (webkit === undefined || webkit === null) {
    webkit = {};
    Object.defineProperty(window, 'webkit', { value: webkit, configurable: true, writable: true });
  }
  let handlers = webkit.messageHandlers;
  if (handlers === undefined || handlers === null) {
    handlers = {};
    Object.defineProperty(webkit, 'messageHandlers', { value: handlers, configurable: true, writable: true });
  }
  Object.defineProperty(handlers, 'slimbridge', { value: handler, configurable: true });
  dispatch('slimbridge:facade');
})();
