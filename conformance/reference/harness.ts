/**
 * The Node harness of the conformance suite: loads the runner page into
 * `node:vm` contexts with the SlimBridge shim and a WebKit-style channel to
 * the reference native side (native.ts), and collects the report, as a
 * platform harness does with a real WebView (conformance/README.md, "How the
 * harness reads results").
 *
 * The channel behaves like WKWebView's: the page sends with
 * `webkit.messageHandlers.slimbridge.postMessage(text)`, the native side
 * delivers with `__slimbridgeReceive(text)`, and both are asynchronous.
 */

import { readFile } from 'node:fs/promises';
import vm from 'node:vm';

import { buildShim } from '../../js/scripts/shim-build.ts';
import { CASES_JS, readCases } from './build-cases.ts';
import { IMPLEMENTATION_NAME, ReferenceNative, type Fault } from './native.ts';

export type Capability = 'nativeEvents' | 'nativeVersions';

export const PLATFORM = 'node-reference';
export const CAPABILITIES: readonly Capability[] = ['nativeEvents', 'nativeVersions'];
export const PROTOCOL_VERSIONS: readonly number[] = [1];

const DEFAULT_CASE_TIMEOUT_MS = 15000;
const DRAIN_MS = 2000;
const POLL_MS = 10;
/** How long a page may take to load (conformance/README.md, "Page load"). */
const LOAD_TIMEOUT_MS = 60000;

const RUNNER_JS = new URL('../runner/runner.js', import.meta.url);

export interface Failure {
  step: number | null;
  message: string;
  path?: string;
  expected?: unknown;
  actual?: unknown;
}

export interface CaseResult {
  id: string;
  status: 'pass' | 'fail' | 'skipped';
  durationMs: number;
  failure?: Failure;
  reason?: string;
}

export interface Report {
  format: 1;
  platform: string;
  implementation?: { name: string; version?: string };
  protocolVersions: number[];
  capabilities: string[];
  startedAt: string;
  results: CaseResult[];
}

interface Setup {
  page?: 'shared' | 'fresh';
  native?: { versions?: number[]; attach?: 'beforeLoad' | 'afterLoad' | 'never'; attachDelayMs?: number };
}

interface FreshEntry {
  id: string;
  setup: Setup;
  timeoutMs: number;
}

interface PageState {
  done: boolean;
  transport: 'waiting' | 'found';
  report: Report | null;
  fresh: FreshEntry[];
  error?: string;
}

export interface SuiteOptions {
  /** The cases to run. Default: every case in conformance/cases/. */
  cases?: readonly Record<string, unknown>[];
  /** The capabilities to give the runner. Default: both. */
  capabilities?: readonly Capability[];
  /** Bugs the reference native side introduces. */
  faults?: readonly Fault[];
  /** See `ReferenceNativeOptions.malformedReplyDelayMs`. */
  malformedReplyDelayMs?: number;
  /** See `ReferenceNativeOptions.helloResponseDelayMs`. For tests of the runner. */
  helloResponseDelayMs?: number;
  /** How long a page may take to load. Default: 60000 ms (conformance/README.md, "Page load"). For tests. */
  loadTimeoutMs?: number;
  /** A script the page runs before the shim, for tests of the harness (for example, one that never returns). */
  pageStartupScript?: string;
}

let shimText: Promise<string> | undefined;

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function timeoutOf(testCase: Record<string, unknown>): number {
  const timeoutMs = testCase['timeoutMs'];
  return typeof timeoutMs === 'number' ? timeoutMs : DEFAULT_CASE_TIMEOUT_MS;
}

interface PageOptions {
  query: string;
  setup: Setup;
  casesJs: string;
  /** How long the page may take to report, from the end of the load. */
  deadlineMs: number;
  /** For `afterLoad`: how long the case transport may take to find the channel, from the end of the load. */
  attachDeadlineMs: number;
  suite: SuiteOptions;
}

type PageOutcome = { kind: 'report'; state: PageState } | { kind: 'failed'; message: string };

/** Loads the runner page once, with the native side attached as `setup.native` says. */
async function runPage(options: PageOptions): Promise<PageOutcome> {
  const shim = await (shimText ??= buildShim());
  const runner = await readFile(RUNNER_JS, 'utf8');
  const native = options.setup.native ?? {};
  const attach = native.attach ?? 'beforeLoad';
  const loadStarted = Date.now();

  const context = vm.createContext({
    setTimeout,
    clearTimeout,
    console,
    location: { search: options.query },
  }) as Record<string, unknown>;

  let pageGone = false;
  const reference = new ReferenceNative({
    versions: native.versions ?? [...PROTOCOL_VERSIONS],
    ...(options.suite.faults ? { faults: options.suite.faults } : {}),
    ...(options.suite.malformedReplyDelayMs !== undefined ? { malformedReplyDelayMs: options.suite.malformedReplyDelayMs } : {}),
    ...(options.suite.helloResponseDelayMs !== undefined ? { helloResponseDelayMs: options.suite.helloResponseDelayMs } : {}),
    send(text) {
      setImmediate(() => {
        if (pageGone) return;
        const receive = context['__slimbridgeReceive'];
        // Like WKWebView's callAsyncJavaScript: nothing happens while the page has no receiver.
        if (typeof receive === 'function') receive(text);
      });
    },
  });
  const handler = {
    postMessage(text: unknown): void {
      setImmediate(() => {
        if (!pageGone) reference.receive(text);
      });
    },
  };
  const attachChannel = (): void => {
    context['webkit'] = { messageHandlers: { slimbridge: handler } };
  };

  const loadTimeoutMs = options.suite.loadTimeoutMs ?? LOAD_TIMEOUT_MS;
  const loadFailure = `The runner page did not load within ${loadTimeoutMs} ms`;
  /**
   * Runs one of the page's startup scripts within what is left of the load
   * budget. Returns false when the budget ran out, even inside a script that
   * never returns.
   */
  const load = (code: string, filename: string): boolean => {
    const remaining = loadTimeoutMs - (Date.now() - loadStarted);
    if (remaining <= 0) return false;
    try {
      vm.runInContext(code, context, { filename, timeout: Math.ceil(remaining) });
    } catch (error) {
      if ((error as { code?: unknown }).code === 'ERR_SCRIPT_EXECUTION_TIMEOUT') return false;
      throw error;
    }
    return true;
  };

  try {
    if (attach === 'beforeLoad') {
      // Attached before the page loads: the channel exists, and ready is sent at once.
      attachChannel();
      reference.sendReady();
    }
    const scripts: [string, string][] = [
      ...(options.suite.pageStartupScript !== undefined ? [[options.suite.pageStartupScript, 'startup.js'] as [string, string]] : []),
      [shim, 'slimbridge.js'],
      [options.casesJs, 'cases.js'],
      [runner, 'runner.js'],
    ];
    for (const [code, filename] of scripts) {
      if (!load(code, filename)) return { kind: 'failed', message: loadFailure };
    }
    // The page has loaded: every other deadline counts from here.
    const loaded = Date.now();
    if (loaded - loadStarted >= loadTimeoutMs) return { kind: 'failed', message: loadFailure };

    const state = (): PageState => context['__slimbridgeConformance'] as PageState;

    if (attach === 'afterLoad') {
      await delay(native.attachDelayMs ?? 0);
      // Attach with ready held back: the channel appears, and the adapter injects the shim again.
      attachChannel();
      vm.runInContext(shim, context, { filename: 'slimbridge.js' });
      while (state().transport !== 'found') {
        if (Date.now() - loaded >= options.attachDeadlineMs) {
          return { kind: 'failed', message: 'The case transport never found the platform transport' };
        }
        await delay(POLL_MS);
      }
      reference.sendReady();
    }

    while (!state().done) {
      if (Date.now() - loaded >= options.deadlineMs) {
        return { kind: 'failed', message: `The page did not report within ${options.deadlineMs} ms` };
      }
      await delay(POLL_MS);
    }
    // Copy the state out of the page's realm.
    return { kind: 'report', state: JSON.parse(JSON.stringify(state())) as PageState };
  } finally {
    pageGone = true;
    reference.close();
  }
}

function failed(id: string, message: string, durationMs = 0): CaseResult {
  return { id, status: 'fail', durationMs, failure: { step: null, message } };
}

/** Runs the whole suite against the reference native side, and returns the report. */
export async function runSuite(options: SuiteOptions = {}): Promise<Report> {
  const cases = options.cases ?? (await readCases());
  const capabilities = options.capabilities ?? CAPABILITIES;
  // The page's own cases.js, unless the caller gives other cases.
  const casesJs =
    options.cases === undefined
      ? await readFile(CASES_JS, 'utf8')
      : `globalThis.__slimbridgeConformanceCases = ${JSON.stringify(cases)};\n`;
  const baseQuery =
    `?platform=${encodeURIComponent(PLATFORM)}&capabilities=${encodeURIComponent(capabilities.join(','))}`;
  const startedAt = new Date().toISOString().replace(/\.\d{3}Z$/, 'Z');
  const report: Report = {
    format: 1,
    platform: PLATFORM,
    implementation: { name: IMPLEMENTATION_NAME },
    protocolVersions: [...PROTOCOL_VERSIONS],
    capabilities: [...capabilities],
    startedAt,
    results: [],
  };

  const sharedDeadline = cases.reduce((total, testCase) => total + timeoutOf(testCase) + DRAIN_MS, 5000);
  const shared = await runPage({
    query: baseQuery,
    setup: {},
    casesJs,
    deadlineMs: sharedDeadline,
    attachDeadlineMs: sharedDeadline,
    suite: options,
  });
  if (shared.kind === 'failed' || shared.state.report === null) {
    const message = shared.kind === 'failed' ? shared.message : `The page failed: ${shared.state.error ?? 'no report'}`;
    report.results = cases.map((testCase) => failed(String(testCase['id']), message));
    return report;
  }
  report.startedAt = shared.state.report.startedAt;
  report.results.push(...shared.state.report.results);

  for (const entry of shared.state.fresh) {
    const started = Date.now();
    const page = await runPage({
      query: `${baseQuery}&case=${encodeURIComponent(entry.id)}`,
      setup: entry.setup,
      casesJs,
      // The case's own timeout, plus time to report. The load has its own bound.
      deadlineMs: entry.timeoutMs + 5000,
      attachDeadlineMs: entry.timeoutMs,
      suite: options,
    });
    const result = page.kind === 'report' ? page.state.report?.results[0] : undefined;
    if (page.kind === 'failed') report.results.push(failed(entry.id, page.message, Date.now() - started));
    else if (result === undefined) report.results.push(failed(entry.id, `The page failed: ${page.state.error ?? 'no result'}`));
    else report.results.push(result);
  }
  return report;
}
