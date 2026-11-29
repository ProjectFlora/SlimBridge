#!/usr/bin/env node

/**
 * Script for copying the SlimBridge shim to a native adapter's resources directory.
 * 
 * Usage: node scripts/copy-shim.js <platform> <source-root>
 *   platform: apple | android | windows | linux
 *   source-root: Root of the repository (same as process.cwd() if not specified)
 */

const fs = require('fs');
const path = require('path');

const platforms = {
  'apple': { 
    dest: 'Resources/Bundle.framework/Frameworks/SlimBridge/Resources', 
    suffix: '.framework' 
  },
  'android': { 
    dest: 'app/src/main/assets/slimbridge', 
    suffix: '' 
  },
  'windows': { 
    dest: 'WebView2Adapter/Resources/slimbridge', 
    suffix: '' 
  },
  'linux': { 
    dest: 'WebKitGTKAdapter/resources/slimbridge', 
    suffix: '' 
  }
};

function copyShim(platform, sourceRoot = process.cwd()) {
  const shimDir = path.join(sourceRoot, 'js', 'build');
  const shimSrc = path.join(shimDir, 'shim.js');
  const platInfo = platforms[platform];
  
  if (!platInfo) {
    console.error(`Unknown platform: ${platform}`);
    process.exit(1);
  }

  const destDir = path.join(sourceRoot, platInfo.dest);
  const shimDest = path.join(destDir, 'shim.js');

  // Ensure destination directory exists
  fs.mkdirSync(destDir, { recursive: true });

  // Copy the shim
  fs.copyFileSync(shimSrc, shimDest);

  console.log(`Copied shim to ${destDir}`);
}

if (require.main === module) {
  const platform = process.argv[2];
  const sourceRoot = process.argv[3] || '.';
  
  if (!platform || !['apple', 'android', 'windows', 'linux'].includes(platform)) {
    console.error('Usage: node scripts/copy-shim.js <platform> [source-root]');
    console.error('platform: apple | android | windows | linux');
    process.exit(1);
  }
  
  copyShim(platform, sourceRoot);
}
