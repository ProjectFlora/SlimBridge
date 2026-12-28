/**
 * The sample page of the generated types (issue #56): it uses the wrappers
 * generated from the definition files that mirror the example apps' surfaces,
 * and `npm run typecheck` checks it. It is never run.
 */
import type { Bridge } from '../../src/index.ts';

import { createDemo as createAndroidDemo } from './generated/android/demo.ts';
import { createDemo as createAppleDemo } from './generated/apple/demo.ts';
import { createSecret } from './generated/apple/secret.ts';

declare const bridge: Bridge;

const appleDemo = createAppleDemo(bridge);
const appleSecret = createSecret(bridge);
const androidDemo = createAndroidDemo(bridge);

/** Typed calls: params in, result out, with and without CallOptions. */
export async function calls(): Promise<void> {
  const sum: number = await appleDemo.add({ a: 1, b: 2 });
  const status = await appleDemo.status();
  const platform: string = status.platform;
  const time: string = status.time;
  const key: string = await appleSecret.key();
  const androidStatus = await androidDemo.status();
  const model: string = androidStatus.model;
  const androidSum: number = await androidDemo.add({ a: 1, b: 2 }, { timeout: 5000 });
  console.log(sum, platform, time, key, model, androidSum);
}

/** Typed listeners: the event data is typed; the removal function stops the listener. */
export function listen(): () => void {
  return appleDemo.onTick((data) => {
    const count: number = data.count;
    const at: string = data.at;
    console.log(count, at);
  });
}