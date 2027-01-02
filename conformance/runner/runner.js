/*
 * The SlimBridge conformance runner page: runs the cases in
 * globalThis.__slimbridgeConformanceCases (cases.js) with only the injected
 * shim (globalThis.SlimBridge), and publishes the results in
 * globalThis.__slimbridgeConformance for the platform harness.
 *
 * The format it follows is conformance/README.md. Plain ES2020 in one
 * script, with no modules and no build step, so that every WebView can load
 * it as it is.
 */
(function () {
  'use strict';

  var root = globalThis;
  var DEFAULT_CASE_TIMEOUT_MS = 15000;
  var DEFAULT_WITHIN_MS = 2000;
  var POLL_MS = 10;
  var DRAIN_MS = 2000;
  var SETTLE_QUIET_MS = 200;
  var SETTLE_MAX_MS = 2000;
  var MAX_MESSAGE_SIZE = 1048576;
  var MAX_NESTING_DEPTH = 512;
  var ID_PATTERN = /^[!-~]{1,64}$/;
  var NAME_PATTERN = /^[a-z][a-zA-Z0-9]*(?:\.[a-z][a-zA-Z0-9]*)+$/;

  var state = { done: false, transport: 'waiting', report: null, fresh: [] };
  root.__slimbridgeConformance = state;

  // ---------------------------------------------------------------------
  // Small helpers

  function hasOwn(object, key) {
    return Object.prototype.hasOwnProperty.call(object, key);
  }

  function isObject(value) {
    return typeof value === 'object' && value !== null && !Array.isArray(value);
  }

  function delay(ms) {
    return new Promise(function (resolve) {
      setTimeout(resolve, ms);
    });
  }

  function now() {
    return Date.now();
  }

  function describe(value) {
    if (value instanceof Error || (value && typeof value.message === 'string')) {
      return (value.name ? value.name + ': ' : '') + value.message;
    }
    try {
      return JSON.stringify(value);
    } catch (e) {
      return String(value);
    }
  }

  /** Thrown by a step to fail the case at that step. */
  function StepFailure(message, details) {
    this.message = message;
    this.details = details || {};
  }

  /** Thrown into the steps when the case has ended (its timeout). */
  function CaseAborted() {}

  function parseQuery(search) {
    var query = {};
    var text = (search || '').replace(/^\?/, '');
    if (text === '') return query;
    text.split('&').forEach(function (pair) {
      var at = pair.indexOf('=');
      var key = decodeURIComponent((at < 0 ? pair : pair.slice(0, at)).replace(/\+/g, ' '));
      var value = at < 0 ? '' : decodeURIComponent(pair.slice(at + 1).replace(/\+/g, ' '));
      query[key] = value;
    });
    return query;
  }

  // ---------------------------------------------------------------------
  // Reading wire text the way a receiver must (spec §2, §10, §11)

  function utf8Length(text) {
    var bytes = 0;
    for (var i = 0; i < text.length; i++) {
      var unit = text.charCodeAt(i);
      if (unit < 0x80) bytes += 1;
      else if (unit < 0x800) bytes += 2;
      else if (unit >= 0xd800 && unit <= 0xdbff && i + 1 < text.length) {
        var next = text.charCodeAt(i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          bytes += 4;
          i++;
        } else bytes += 3;
      } else bytes += 3;
    }
    return bytes;
  }

  /**
   * Scans valid JSON text: its nesting depth, and whether an object has
   * duplicate member names. Iterative, so deep input cannot overflow.
   */
  function scanJson(text) {
    var stack = [];
    var maxDepth = 0;
    var duplicate = false;
    for (var i = 0; i < text.length; i++) {
      var c = text.charCodeAt(i);
      if (c === 0x22) {
        var start = i;
        var escaped = false;
        i++;
        while (i < text.length) {
          var d = text.charCodeAt(i);
          if (d === 0x5c) {
            escaped = true;
            i += 2;
          } else if (d === 0x22) break;
          else i++;
        }
        var top = stack[stack.length - 1];
        if (top && top.expectingKey) {
          var key = escaped ? JSON.parse(text.slice(start, i + 1)) : text.slice(start + 1, i);
          if (top.keys[key] === true) duplicate = true;
          top.keys[key] = true;
          top.expectingKey = false;
        }
      } else if (c === 0x7b) {
        stack.push({ keys: Object.create(null), expectingKey: true });
        if (stack.length > maxDepth) maxDepth = stack.length;
      } else if (c === 0x5b) {
        stack.push(null);
        if (stack.length > maxDepth) maxDepth = stack.length;
      } else if (c === 0x7d || c === 0x5d) {
        stack.pop();
      } else if (c === 0x2c) {
        var frame = stack[stack.length - 1];
        if (frame) frame.expectingKey = true;
      }
    }
    return { depth: maxDepth, duplicate: duplicate };
  }

  /**
   * The id of a message that spec §11 requires the native side to answer (a
   * request it must not drop), or undefined.
   */
  function answerableRequestId(entry) {
    if (!isReadable(entry)) return undefined;
    var value = entry.value;
    if (!isObject(value) || !hasOwn(value, 'method')) return undefined;
    return isId(value.id) ? value.id : undefined;
  }

  /** Whether the receiver parses the message: it is JSON within the limits (spec §10). */
  function isReadable(entry) {
    if (!entry.json || utf8Length(entry.text) > MAX_MESSAGE_SIZE) return false;
    var scan = scanJson(entry.text);
    return scan.depth <= MAX_NESTING_DEPTH && !scan.duplicate;
  }

  function isId(value) {
    return typeof value === 'string' && ID_PATTERN.test(value);
  }

  /** Whether the message is a valid request or event of the application (spec §4, §6, and §8). */
  function isAppMessage(entry) {
    if (!isReadable(entry) || !isObject(entry.value)) return false;
    var value = entry.value;
    if (hasOwn(value, 'result') || hasOwn(value, 'error')) return false;
    var isRequest = hasOwn(value, 'method');
    if (isRequest === hasOwn(value, 'event') || isRequest !== hasOwn(value, 'id')) return false;
    if (isRequest && (!isId(value.id) || (hasOwn(value, 'params') && !isObject(value.params)))) return false;
    var name = isRequest ? value.method : value.event;
    return (
      typeof name === 'string' && name.length <= 128 && NAME_PATTERN.test(name) && name.indexOf('slimbridge.') !== 0
    );
  }

  /** Whether the message is a valid response (spec §5). */
  function isValidResponse(entry) {
    if (!isReadable(entry) || !isResponse(entry.value)) return false;
    var value = entry.value;
    if (!isId(value.id) || hasOwn(value, 'event') || hasOwn(value, 'result') === hasOwn(value, 'error')) return false;
    if (hasOwn(value, 'result')) return true;
    var error = value.error;
    return isObject(error) && typeof error.message === 'string' && Number.isInteger(error.code) && (error.code | 0) === error.code;
  }

  function isResponse(value) {
    return isObject(value) && !hasOwn(value, 'method') && (hasOwn(value, 'result') || hasOwn(value, 'error'));
  }

  // ---------------------------------------------------------------------
  // Matching (conformance/README.md, "Matching")

  function pointer(path) {
    return path
      .map(function (part) {
        return '/' + String(part).replace(/~/g, '~0').replace(/\//g, '~1');
      })
      .join('');
  }

  function jsonType(value) {
    if (value === null) return 'null';
    if (Array.isArray(value)) return 'array';
    if (typeof value === 'number') return 'number';
    return typeof value;
  }

  function matcherOf(pattern) {
    if (!isObject(pattern)) return undefined;
    var keys = Object.keys(pattern);
    return keys.length === 1 && keys[0].charAt(0) === '$' ? keys[0] : undefined;
  }

  function mismatch(path, expected, actual, message) {
    return { path: pointer(path), expected: expected, actual: actual, message: message };
  }

  /** Strict JSON equality, without matchers. */
  function jsonEqual(a, b) {
    var type = jsonType(a);
    if (type !== jsonType(b)) return false;
    if (type === 'array') {
      if (a.length !== b.length) return false;
      for (var i = 0; i < a.length; i++) if (!jsonEqual(a[i], b[i])) return false;
      return true;
    }
    if (type === 'object') {
      var keys = Object.keys(a);
      if (keys.length !== Object.keys(b).length) return false;
      return keys.every(function (key) {
        return hasOwn(b, key) && jsonEqual(a[key], b[key]);
      });
    }
    return a === b;
  }

  /**
   * Matches `actual` against `pattern`. Returns undefined on a match, or a
   * mismatch with a JSON Pointer path. `$capture` writes into `captures`.
   */
  function match(pattern, actual, path, captures) {
    var matcher = matcherOf(pattern);
    if (matcher !== undefined) {
      var arg = pattern[matcher];
      switch (matcher) {
        case '$type': {
          var types = Array.isArray(arg) ? arg : [arg];
          if (actual === undefined) return mismatch(path, pattern, undefined, 'The value is missing');
          var ok = types.some(function (type) {
            if (type === 'any') return true;
            if (type === 'integer') return typeof actual === 'number' && Number.isInteger(actual);
            return jsonType(actual) === type;
          });
          return ok ? undefined : mismatch(path, pattern, actual, 'The value has the wrong type');
        }
        case '$capture':
          if (actual === undefined) return mismatch(path, pattern, undefined, 'The value is missing');
          if (hasOwn(captures, arg)) return mismatch(path, pattern, actual, 'The name ' + arg + ' is already captured');
          captures[arg] = actual;
          return undefined;
        case '$ref':
          if (!hasOwn(captures, arg)) return mismatch(path, pattern, actual, 'Nothing was captured as ' + arg);
          if (actual === undefined) return mismatch(path, captures[arg], undefined, 'The value is missing');
          return jsonEqual(captures[arg], actual)
            ? undefined
            : mismatch(path, captures[arg], actual, 'The value differs from the one captured as ' + arg);
        case '$absent':
          return actual === undefined ? undefined : mismatch(path, pattern, actual, 'The member must be absent');
        case '$literal':
          if (actual === undefined) return mismatch(path, arg, undefined, 'The value is missing');
          return jsonEqual(arg, actual) ? undefined : mismatch(path, arg, actual, 'The value does not match');
        default:
          // Not a known matcher: compare as a plain object below.
          break;
      }
    }
    if (actual === undefined) return mismatch(path, pattern, undefined, 'The value is missing');
    var type = jsonType(pattern);
    if (type !== jsonType(actual)) return mismatch(path, pattern, actual, 'The value has the wrong type');
    if (type === 'array') {
      if (pattern.length !== actual.length) {
        return mismatch(path, pattern, actual, 'The array has ' + actual.length + ' elements, not ' + pattern.length);
      }
      for (var i = 0; i < pattern.length; i++) {
        var inner = match(pattern[i], actual[i], path.concat(i), captures);
        if (inner) return inner;
      }
      return undefined;
    }
    if (type === 'object') {
      var keys = Object.keys(pattern);
      for (var k = 0; k < keys.length; k++) {
        var key = keys[k];
        var member = match(pattern[key], hasOwn(actual, key) ? actual[key] : undefined, path.concat(key), captures);
        if (member) return member;
      }
      var extra = Object.keys(actual).filter(function (key) {
        return !hasOwn(pattern, key);
      });
      if (extra.length > 0) {
        return mismatch(path.concat(extra[0]), undefined, actual[extra[0]], 'The member ' + extra[0] + ' is not expected');
      }
      return undefined;
    }
    return pattern === actual ? undefined : mismatch(path, pattern, actual, 'The value does not match');
  }

  // ---------------------------------------------------------------------
  // The case transport and its wire log (conformance/README.md)

  function createCaseTransport(includeHandshake, includeChecks) {
    var platform;
    var unsubscribePlatform;
    var listener;
    var disposed = false;
    var timer;
    var helloIds = Object.create(null);
    var sentIds = Object.create(null);
    var pingIds = Object.create(null);
    /** The latest ping, until it is answered: no other answer counts. */
    var latestPingId;
    /** Whether the native side owes a ready signal for a -32004 answer to it. */
    var checkReadyDue = false;
    /** The retries since the page was last confirmed (at most 3, spec §13.4). */
    var checkRetries = 0;
    /** Whether the bridge is handling the ready signal of a check now. */
    var checkAsksForHello = false;
    /** The hellos the bridge sent meanwhile: the check caused them, not the case. */
    var checkHelloIds = Object.create(null);
    var log = { toNative: [], toJs: [] };
    var all = { toNative: [], toJs: [] };

    /** The page showed that it is connected, so no retry follows. */
    function pageConfirmed() {
      latestPingId = undefined;
      checkReadyDue = false;
      checkRetries = 0;
    }

    /** Whether there is anything for `pageConfirmed` to end. */
    function checkPending() {
      return latestPingId !== undefined || checkReadyDue || checkRetries > 0;
    }

    function record(direction, text) {
      var entry = { text: text, json: false, value: undefined, consumed: false };
      if (typeof text === 'string') {
        try {
          entry.value = JSON.parse(text);
          entry.json = true;
        } catch (e) {
          entry.json = false;
        }
      }
      all[direction].push(entry);
      var value = entry.value;
      var handshake = false;
      var foreign = false;
      // The connection check (spec §13.4): a ping, its answer, and the ready
      // signal that follows a -32004 answer.
      var check = false;
      if (entry.json && isObject(value)) {
        if (direction === 'toNative') {
          if (typeof value.id === 'string') sentIds[value.id] = true;
          if (value.method === 'slimbridge.hello') {
            handshake = true;
            if (typeof value.id === 'string') {
              helloIds[value.id] = true;
              if (checkAsksForHello) checkHelloIds[value.id] = true;
            }
          } else if (isResponse(value) && pingIds[value.id]) {
            check = true;
            if (value.id !== latestPingId || !isValidResponse(entry)) {
              // The native side ignores it: the ping was answered already, a
              // newer check has replaced it, or the answer is malformed.
            } else if (hasOwn(value, 'error') && value.error.code === -32004) {
              // Only the first answer to a ping counts.
              latestPingId = undefined;
              // The native side gives up after the last retry.
              checkReadyDue = checkRetries < 3;
              if (checkReadyDue) checkRetries++;
            } else {
              pageConfirmed();
            }
          } else if (checkPending() && isAppMessage(entry)) {
            pageConfirmed();
          }
        } else if (value.method === 'slimbridge.ping' && typeof value.id === 'string') {
          check = true;
          pingIds[value.id] = true;
          latestPingId = value.id;
          // A newer check: a retry that did not happen by now is off.
          checkReadyDue = false;
        } else if (value.event === 'slimbridge.ready' && !hasOwn(value, 'id')) {
          if (checkReadyDue) {
            checkReadyDue = false;
            checkAsksForHello = true;
            check = true;
          } else {
            handshake = true;
          }
        } else if (isResponse(value) && typeof value.id === 'string') {
          if (helloIds[value.id]) {
            handshake = true;
          } else if (!sentIds[value.id]) {
            // A response to an ID this transport never sent answers a request
            // of another bridge on the same channel, such as the shim's own
            // hello. No case causes it, so it stays out of the case log
            // whatever its timing (#133); it remains in `all`, like every
            // message the wire carried.
            foreign = true;
          }
        }
      }
      if (foreign) return;
      if (handshake && !includeHandshake) return;
      if (check && !includeChecks) return;
      log[direction].push(entry);
    }

    function deliver(text) {
      record('toJs', text);
      // The bridge answers a ready signal with its hello at once, if at all.
      try {
        if (listener) listener(text);
      } finally {
        checkAsksForHello = false;
      }
    }

    function subscribe(found) {
      // Subscribe first, then publish the platform. If onMessage throws, the
      // platform remains unset so detect will try again.
      unsubscribePlatform = found.onMessage(deliver);
      platform = found;
      state.transport = 'found';
    }

    function detect() {
      if (disposed || platform) return;
      var found;
      try {
        found = root.SlimBridge.detectTransport();
      } catch (e) {
        found = undefined;
      }
      if (found) {
        try {
          subscribe(found);
          return;
        } catch (e) {
          // The channel still has another listener; try again.
        }
      }
      timer = setTimeout(detect, POLL_MS);
    }

    state.transport = 'waiting';
    detect();

    var transport = {
      send: function (text) {
        record('toNative', text);
        if (!platform) return undefined;
        var reply = platform.send(text);
        if (reply && typeof reply.then === 'function') {
          return reply.then(function (answer) {
            if (typeof answer === 'string') record('toJs', answer);
            return answer;
          });
        }
        return reply;
      },
      onMessage: function (newListener) {
        listener = newListener;
        return function () {
          if (listener === newListener) listener = undefined;
        };
      },
    };

    return {
      transport: transport,
      log: log,
      /** Sends text straight to the platform, bypassing the bridge. */
      sendRaw: function (text) {
        transport.send(text);
      },
      /** Whether the request `id` is a hello that the connection check caused. */
      isCheckHello: function (id) {
        return checkHelloIds[id] === true;
      },
      /** The ids of the requests the native side still has to answer. */
      outstanding: function () {
        var answered = Object.create(null);
        all.toJs.forEach(function (entry) {
          if (entry.json && isResponse(entry.value) && typeof entry.value.id === 'string') {
            var value = entry.value;
            // Validate response shape: must have either result or error, not both
            var hasResult = hasOwn(value, 'result');
            var hasError = hasOwn(value, 'error');
            if (hasResult !== hasError) {
              answered[value.id] = true;
            }
          }
        });
        var ids = [];
        all.toNative.forEach(function (entry) {
          var id = answerableRequestId(entry);
          if (id !== undefined && !answered[id] && ids.indexOf(id) < 0) ids.push(id);
        });
        return ids;
      },
      dispose: function () {
        disposed = true;
        clearTimeout(timer);
        listener = undefined;
        if (unsubscribePlatform) unsubscribePlatform();
        unsubscribePlatform = undefined;
      },
    };
  }

  // ---------------------------------------------------------------------
  // Running one case

  var caseNumber = 0;

  function runCase(testCase, shared) {
    caseNumber++;
    var setup = testCase.setup || {};
    var wire = setup.wire || {};
    var strict = wire.strict !== false;
    var timeoutMs = testCase.timeoutMs !== undefined ? testCase.timeoutMs : DEFAULT_CASE_TIMEOUT_MS;
    var started = now();
    var aborted = false;
    var captures = Object.create(null);
    var calls = Object.create(null);
    var listeners = Object.create(null);
    var settleCounter = 0;
    var caseTransport = createCaseTransport(wire.includeHandshake === true, wire.includeChecks === true);
    var bridgeOptions = { transport: caseTransport.transport, idPrefix: 'c' + caseNumber + '-' };
    if (setup.bridge && setup.bridge.handshakeTimeoutMs !== undefined) {
      bridgeOptions.handshakeTimeout = setup.bridge.handshakeTimeoutMs;
    }
    var bridge;
    var currentStep = null;

    function checkAborted() {
      if (aborted) throw new CaseAborted();
    }

    /** Waits until `test()` returns true, or `withinMs` passes. Resolves with the last test. */
    function waitFor(test, withinMs) {
      var deadline = now() + withinMs;
      return new Promise(function (resolve, reject) {
        (function poll() {
          if (aborted) return reject(new CaseAborted());
          var ok = test();
          if (ok || now() >= deadline) return resolve(ok);
          setTimeout(poll, POLL_MS);
        })();
      });
    }

    function sleep(ms) {
      return delay(ms).then(checkAborted);
    }

    function settleOutcome(promise) {
      return promise.then(
        function (result) {
          return { result: result };
        },
        function (error) {
          var BridgeError = root.SlimBridge.BridgeError;
          if (error instanceof BridgeError) {
            var object = { code: error.code, message: error.message };
            if (error.hasData) object.data = error.data;
            return { error: object };
          }
          return { rejected: error };
        },
      );
    }

    function checkOutcome(outcome, expect, what) {
      if (hasOwn(outcome, 'rejected')) {
        throw new StepFailure(what + ' rejected with an error that is not a BridgeError: ' + describe(outcome.rejected));
      }
      var found = match(expect, outcome, [], captures);
      if (found) {
        throw new StepFailure(what + ' settled differently: ' + found.message, found);
      }
    }

    function startCall(step) {
      var options = step.timeoutMs !== undefined ? { timeout: step.timeoutMs } : undefined;
      var promise;
      try {
        promise = step.params !== undefined ? bridge.call(step.method, step.params, options) : bridge.call(step.method, undefined, options);
      } catch (error) {
        promise = Promise.reject(error);
      }
      var record = { settled: false, order: 0, outcome: undefined, expect: step.expect };
      record.promise = settleOutcome(promise).then(function (outcome) {
        record.settled = true;
        record.order = ++settleCounter;
        record.outcome = outcome;
        return outcome;
      });
      return record;
    }

    function takeWire(direction, withinMs) {
      var queue = caseTransport.log[direction];
      function next() {
        for (var i = 0; i < queue.length; i++) if (!queue[i].consumed) return queue[i];
        return undefined;
      }
      return waitFor(function () {
        return next() !== undefined;
      }, withinMs).then(function () {
        var entry = next();
        if (entry) entry.consumed = true;
        return entry;
      });
    }

    var ops = {
      call: function (step) {
        var record = startCall(step);
        if (step.as !== undefined) {
          calls[step.as] = record;
          return undefined;
        }
        return record.promise.then(function (outcome) {
          checkAborted();
          checkOutcome(outcome, step.expect, 'The call to ' + step.method);
        });
      },
      await: function (step) {
        var records = step.calls.map(function (label) {
          var record = calls[label];
          if (!record) throw new StepFailure('No call was started as ' + label);
          return record;
        });
        return Promise.all(
          records.map(function (record) {
            return record.promise;
          }),
        ).then(function () {
          checkAborted();
          records.forEach(function (record, index) {
            checkOutcome(record.outcome, record.expect, 'The call ' + step.calls[index]);
          });
          if (step.inOrder) {
            for (var i = 1; i < records.length; i++) {
              if (records[i].order < records[i - 1].order) {
                throw new StepFailure('The call ' + step.calls[i] + ' settled before ' + step.calls[i - 1], {
                  expected: step.calls,
                });
              }
            }
          }
        });
      },
      handle: function (step) {
        var reply = step.reply;
        bridge.handle(step.method, function () {
          return delay(step.delayMs || 0).then(function () {
            if (hasOwn(reply, 'result')) return reply.result;
            if (hasOwn(reply, 'error')) {
              var error = reply.error;
              var options = hasOwn(error, 'data') ? { data: error.data } : undefined;
              throw new root.SlimBridge.BridgeError(error.code, error.message, options);
            }
            throw new Error('The case asked this handler to throw');
          });
        });
      },
      on: function (step) {
        var deliveries = [];
        listeners[step.as] = deliveries;
        bridge.on(step.event, function (data) {
          deliveries.push(data === undefined ? {} : { data: data });
        });
      },
      emit: function (step) {
        if (hasOwn(step, 'data')) bridge.emit(step.event, step.data);
        else bridge.emit(step.event);
      },
      send: function (step) {
        caseTransport.sendRaw(hasOwn(step, 'text') ? step.text : JSON.stringify(step.message));
      },
      expectWire: function (step) {
        var withinMs = step.withinMs !== undefined ? step.withinMs : DEFAULT_WITHIN_MS;
        return takeWire(step.direction, withinMs).then(function (entry) {
          if (!entry) throw new StepFailure('No ' + step.direction + ' message arrived within ' + withinMs + ' ms');
          if (hasOwn(step, 'text')) {
            if (entry.text !== step.text) {
              throw new StepFailure('The wire text does not match', { expected: step.text, actual: entry.text });
            }
            return;
          }
          if (!entry.json) throw new StepFailure('The wire message is not valid JSON', { actual: entry.text });
          var found = match(step.message, entry.value, [], captures);
          if (found) throw new StepFailure('The wire message does not match: ' + found.message, found);
        });
      },
      expectNoWire: function (step) {
        var directions = step.direction ? [step.direction] : ['toNative', 'toJs'];
        var before = directions.map(function (direction) {
          return caseTransport.log[direction].length;
        });
        return sleep(step.forMs).then(function () {
          directions.forEach(function (direction, index) {
            var queue = caseTransport.log[direction];
            if (queue.length > before[index]) {
              throw new StepFailure('A ' + direction + ' message arrived', { actual: queue[before[index]].value !== undefined ? queue[before[index]].value : queue[before[index]].text });
            }
          });
        });
      },
      expectEvent: function (step) {
        var deliveries = listeners[step.listener];
        if (!deliveries) throw new StepFailure('No listener was registered as ' + step.listener);
        var withinMs = step.withinMs !== undefined ? step.withinMs : DEFAULT_WITHIN_MS;
        return waitFor(function () {
          return deliveries.length >= step.deliveries.length;
        }, withinMs).then(function () {
          var found = match(step.deliveries, deliveries.slice(), [], captures);
          if (found) throw new StepFailure('The listener recorded other deliveries: ' + found.message, found);
        });
      },
      expectState: function (step) {
        var withinMs = step.withinMs !== undefined ? step.withinMs : DEFAULT_WITHIN_MS;
        return waitFor(function () {
          return bridge.state === step.state;
        }, withinMs).then(function (ok) {
          if (!ok) throw new StepFailure('The bridge is ' + bridge.state + ', not ' + step.state, { expected: step.state, actual: bridge.state });
        });
      },
      wait: function (step) {
        return sleep(step.ms);
      },
    };

    function runSteps() {
      var index = 0;
      function next() {
        checkAborted();
        if (index >= testCase.steps.length) return Promise.resolve();
        var step = testCase.steps[index];
        currentStep = index;
        index++;
        var op = ops[step.op];
        if (!op) return Promise.reject(new StepFailure('Unknown op ' + step.op));
        return Promise.resolve()
          .then(function () {
            return op(step);
          })
          .then(next);
      }
      return next();
    }

    function failureFrom(error) {
      if (error instanceof StepFailure) {
        var failure = { step: currentStep, message: error.message };
        var details = error.details;
        if (details.path !== undefined) failure.path = details.path;
        if (details.expected !== undefined) failure.expected = details.expected;
        if (details.actual !== undefined) failure.actual = details.actual;
        return failure;
      }
      return { step: currentStep, message: 'The step threw: ' + describe(error) };
    }

    var failure;
    // A case that sets bridge.queueLimitBytes builds its bridge through the
    // shim's internal test factory, which takes the bound as a parameter. The
    // shipped createBridge always uses the spec §13.6 default: the bound is
    // not configurable in v1, so the factory is the only way a case gets a
    // small bound to fill.
    var queueLimitBytes = setup.bridge ? setup.bridge.queueLimitBytes : undefined;
    if (queueLimitBytes !== undefined && typeof root.SlimBridge.__createBridgeForTesting !== 'function') {
      failure = { step: null, message: 'The shim exposes no __createBridgeForTesting, so the case cannot set the queue bound' };
    }
    if (!failure) {
      try {
        bridge =
          queueLimitBytes === undefined
            ? root.SlimBridge.createBridge(bridgeOptions)
            : root.SlimBridge.__createBridgeForTesting(bridgeOptions, queueLimitBytes);
      } catch (error) {
        failure = { step: null, message: 'Could not create the bridge: ' + describe(error) };
      }
    }

    var outcome = failure
      ? Promise.resolve()
      : new Promise(function (resolve) {
          var timer = setTimeout(function () {
            aborted = true;
            failure = { step: null, message: 'The case did not finish within ' + timeoutMs + ' ms' };
            resolve();
          }, timeoutMs);
          runSteps().then(
            function () {
              clearTimeout(timer);
              resolve();
            },
            function (error) {
              clearTimeout(timer);
              if (!(error instanceof CaseAborted) && !failure) failure = failureFrom(error);
              aborted = true;
              resolve();
            },
          );
        });

    return outcome.then(function () {
      aborted = true;
      if (!failure && strict) {
        var left = [];
        ['toNative', 'toJs'].forEach(function (direction) {
          caseTransport.log[direction].forEach(function (entry) {
            if (!entry.consumed) left.push({ direction: direction, message: entry.json ? entry.value : entry.text });
          });
        });
        if (left.length > 0) {
          failure = { step: null, message: left.length + ' wire message(s) were left unconsumed', actual: left };
        }
      }
      // A hello that a connection check caused is no work of the case. The
      // drain below still waits for its answer.
      var outstanding = (shared ? caseTransport.outstanding() : []).filter(function (id) {
        return !caseTransport.isCheckHello(id);
      });
      if (!failure && outstanding.length > 0) {
        failure = {
          step: null,
          message: 'The case left requests outstanding on the native side: ' + outstanding.join(', '),
        };
      }
      if (bridge) bridge.close();
      var result = { id: testCase.id, status: failure ? 'fail' : 'pass', durationMs: Math.round(now() - started) };
      if (failure) result.failure = failure;
      if (!shared) {
        caseTransport.dispose();
        return { result: result, clean: true };
      }
      // Drain: keep the transport subscribed until nothing is outstanding.
      var deadline = now() + DRAIN_MS;
      return new Promise(function (resolve) {
        (function poll() {
          var left = caseTransport.outstanding();
          if (left.length === 0 || now() >= deadline) {
            caseTransport.dispose();
            return resolve({ result: result, clean: left.length === 0 });
          }
          setTimeout(poll, POLL_MS);
        })();
      });
    });
  }

  // ---------------------------------------------------------------------
  // The page

  /**
   * Closes the shim's own bridge, and lets a late answer to its hello pass
   * before the first case listens: until the platform channel has been quiet
   * for a moment (only when the native side is already there). Best effort:
   * the case wire logs do not depend on this. A case transport keeps a
   * response that answers no message it sent itself out of its log, whatever
   * its timing (`record`, #133).
   */
  function closeShimBridge() {
    if (root.SlimBridge.bridge) root.SlimBridge.bridge.close();
    var platform;
    try {
      platform = root.SlimBridge.detectTransport();
    } catch (e) {
      platform = undefined;
    }
    if (!platform) return Promise.resolve();
    var last = now();
    var unsubscribe;
    try {
      unsubscribe = platform.onMessage(function () {
        last = now();
      });
    } catch (e) {
      return Promise.resolve();
    }
    var deadline = now() + SETTLE_MAX_MS;
    return new Promise(function (resolve) {
      (function poll() {
        if (now() - last >= SETTLE_QUIET_MS || now() >= deadline) {
          unsubscribe();
          return resolve();
        }
        setTimeout(poll, POLL_MS);
      })();
    });
  }

  function freshEntry(testCase) {
    return {
      id: testCase.id,
      setup: testCase.setup || {},
      timeoutMs: testCase.timeoutMs !== undefined ? testCase.timeoutMs : DEFAULT_CASE_TIMEOUT_MS,
    };
  }

  function missingCapability(testCase, capabilities) {
    var requires = testCase.requires || [];
    for (var i = 0; i < requires.length; i++) if (capabilities.indexOf(requires[i]) < 0) return requires[i];
    return undefined;
  }

  function main() {
    var query = parseQuery(root.location && root.location.search);
    var capabilities = query.capabilities ? query.capabilities.split(',').filter(Boolean) : [];
    var report = {
      format: 1,
      platform: query.platform || 'unknown',
      capabilities: capabilities,
      startedAt: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
      results: [],
    };
    var cases = (root.__slimbridgeConformanceCases || []).slice();
    var fresh = [];
    var only = query['case'];

    function finish() {
      state.report = report;
      state.fresh = fresh;
      state.done = true;
    }

    function skip(testCase, capability) {
      report.results.push({
        id: testCase.id,
        status: 'skipped',
        durationMs: 0,
        reason: 'The runner lacks the ' + capability + ' capability',
      });
    }

    if (!root.SlimBridge || typeof root.SlimBridge.createBridge !== 'function') {
      // Without the shim no case can run; fail them all so the gap shows.
      cases.forEach(function (testCase) {
        if (only !== undefined && testCase.id !== only) return;
        report.results.push({
          id: testCase.id,
          status: 'fail',
          durationMs: 0,
          failure: { step: null, message: 'globalThis.SlimBridge is missing: the shim was not injected' },
        });
      });
      return finish();
    }

    if (only !== undefined) {
      var target = cases.filter(function (testCase) {
        return testCase.id === only;
      })[0];
      if (!target) {
        report.results.push({
          id: only,
          status: 'fail',
          durationMs: 0,
          failure: { step: null, message: 'No case has the id ' + only },
        });
        return finish();
      }
      var lacking = missingCapability(target, capabilities);
      if (lacking) {
        skip(target, lacking);
        return finish();
      }
      var attach = ((target.setup || {}).native || {}).attach || 'beforeLoad';
      var ready = attach === 'beforeLoad' ? closeShimBridge() : Promise.resolve(root.SlimBridge.bridge && root.SlimBridge.bridge.close());
      return ready
        .then(function () {
          return runCase(target, false);
        })
        .then(function (ran) {
          report.results.push(ran.result);
          finish();
        });
    }

    var sharedCases = [];
    cases.forEach(function (testCase) {
      var lacking = missingCapability(testCase, capabilities);
      if (lacking) return skip(testCase, lacking);
      if ((testCase.setup || {}).page === 'fresh') fresh.push(freshEntry(testCase));
      else sharedCases.push(testCase);
    });

    var dirty = false;
    return closeShimBridge()
      .then(function () {
        return sharedCases.reduce(function (previous, testCase) {
          return previous.then(function () {
            if (dirty) {
              fresh.push(freshEntry(testCase));
              return undefined;
            }
            return runCase(testCase, true).then(function (ran) {
              report.results.push(ran.result);
              if (!ran.clean) dirty = true;
            });
          });
        }, Promise.resolve());
      })
      .then(finish);
  }

  Promise.resolve()
    .then(main)
    .catch(function (error) {
      state.error = describe(error);
      state.done = true;
    });
})();
