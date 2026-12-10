/**
 * Runs the conformance suite against the Node reference native side, writes
 * the report, and exits with status 1 if any case failed.
 *
 *   node conformance/reference/run.ts [--out conformance-report-node-reference.json]
 */

import { writeFile } from 'node:fs/promises';

import { PLATFORM, runSuite } from './harness.ts';

const outAt = process.argv.indexOf('--out');
const out = outAt >= 0 ? process.argv[outAt + 1] : `conformance-report-${PLATFORM}.json`;
if (out === undefined) {
  console.error('--out needs a path');
  process.exit(2);
}

const report = await runSuite();
await writeFile(out, `${JSON.stringify(report, null, 2)}\n`);

let failures = 0;
for (const result of report.results) {
  console.log(`${result.status.padEnd(7)} ${result.id} (${result.durationMs} ms)`);
  if (result.status === 'fail') {
    failures++;
    console.log(`        ${JSON.stringify(result.failure)}`);
  }
}
console.log(`${report.results.length} cases, ${failures} failed. Report: ${out}`);
process.exit(failures > 0 ? 1 : 0);
