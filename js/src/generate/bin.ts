#!/usr/bin/env node
/**
 * The `slimbridge-generate` command (package.json, "bin"). It always runs the
 * CLI: npm starts it through a symlink in node_modules/.bin on Linux and
 * macOS, so comparing process.argv[1] with this file's path would not tell
 * whether it is the program being run.
 */

import { main } from './cli.ts';

process.exitCode = await main(process.argv.slice(2));
