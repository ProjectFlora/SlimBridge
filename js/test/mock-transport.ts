import type { Transport } from '../src/index.ts';

/**
 * An in-memory transport for tests. It plays the native side: it records what
 * the bridge sends and delivers messages to the bridge on request.
 */
export class MockTransport implements Transport {
  /** The JSON text of every message the bridge sent, in order. */
  readonly sent: string[] = [];
  /** When set, the next `send` throws this value instead of recording the message. */
  failNextSend: unknown = undefined;
  readonly #listeners = new Set<(message: string) => void>();

  send(message: string): void {
    if (this.failNextSend !== undefined) {
      const error = this.failNextSend;
      this.failNextSend = undefined;
      throw error;
    }
    this.sent.push(message);
  }

  onMessage(listener: (message: string) => void): () => void {
    this.#listeners.add(listener);
    return () => {
      this.#listeners.delete(listener);
    };
  }

  /** The number of listeners the bridge registered and has not removed. */
  get listenerCount(): number {
    return this.#listeners.size;
  }

  /** Delivers raw message text (or any value, to test non-string input) to the bridge. */
  deliver(message: unknown): void {
    for (const listener of [...this.#listeners]) listener(message as string);
  }

  /** Delivers `value` serialized as JSON. */
  deliverJson(value: unknown): void {
    this.deliver(JSON.stringify(value));
  }

  /** The messages the bridge sent, parsed. */
  sentMessages(): Record<string, unknown>[] {
    return this.sent.map((text) => JSON.parse(text) as Record<string, unknown>);
  }

  /** The last message the bridge sent, parsed. */
  lastSent(): Record<string, unknown> {
    const text = this.sent[this.sent.length - 1];
    if (text === undefined) throw new Error('Nothing was sent');
    return JSON.parse(text) as Record<string, unknown>;
  }
}

/** Waits until pending promise callbacks and handler continuations have run. */
export function flush(): Promise<void> {
  return new Promise((resolve) => setImmediate(resolve));
}
