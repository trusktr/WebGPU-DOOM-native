#!/usr/bin/env node
// Generate Gecko's zero-JS `about:webgpu-doom` HTML directly from the
// `WebGPU-DOOM` submodule's `index.html` (no duplicated HTML entry point to drift!).
//
// Transformations applied:
//   1. Injects the offline zero-JS Content-Security-Policy (`script-src 'none'`).
//   2. Rewrites `style.css` -> `chrome://global/content/webgpu-doom/style.css`.
//   3. Replaces the web `<script type="module">` tags with the `#canary` element
//      and 2 canary `<script>` traps that prove SpiderMonkey never executes JS.
//
// Usage:
//   node native/scripts/stage-about-html.mjs <src-index.html> <dst-about-index.html>

import fs from 'node:fs';
import path from 'node:path';

const [srcArg, dstArg] = process.argv.slice(2);
if (!srcArg || !dstArg) {
  console.error('Usage: node native/scripts/stage-about-html.mjs <src-index.html> <dst-about-index.html>');
  process.exit(1);
}

const srcPath = path.resolve(srcArg);
const dstPath = path.resolve(dstArg);
const raw = fs.readFileSync(srcPath, 'utf8');

const CSP_META =
  '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; script-src \'none\'; style-src chrome: \'unsafe-inline\'; object-src \'none\'">';

// Keep every toolbar control visible inside the standalone 1024px desktop window
// (even when Render Pack / WGSL select labels are wide) with zero edits to the
// WebGPU-DOOM submodule's style.css.
const NATIVE_TOOLBAR_STYLE = `<style>
#toolbar { flex-wrap: wrap; row-gap: 4px; column-gap: 0.45em; padding: 5px 10px; font-size: 12px; }
#toolbar .c-pack { white-space: nowrap; }
#toolbar select { max-width: 11ch; padding: 3px 6px; }
#toolbar button { padding: 3px 7px; }
</style>`;

const CANARY_BLOCK = `<div id="canary" hidden>JS_CANARY_UNTOUCHED</div>
<!-- Canary scripts: MUST NEVER EXECUTE in about:webgpu-doom zero-JS mode -->
<script>
  document.getElementById("canary").textContent = "FAIL: CLASSIC SCRIPT EXECUTED!";
  throw new Error("FATAL: SpiderMonkey executed classic script on about:webgpu-doom");
</script>
<script type="module">
  document.getElementById("canary").textContent = "FAIL: MODULE SCRIPT EXECUTED!";
  throw new Error("FATAL: SpiderMonkey executed module script on about:webgpu-doom");
</script>`;

let html = raw;

if (!html.includes('<head>')) {
  throw new Error(`Unexpected index.html format (missing <head>): ${srcPath}`);
}
html = html.replace('<head>', `<head>\n${CSP_META}`);

if (!html.includes('href="style.css"')) {
  throw new Error(`Unexpected index.html format (missing href="style.css"): ${srcPath}`);
}
html = html.replace(
  'href="style.css"',
  'href="chrome://global/content/webgpu-doom/style.css"',
);
html = html.replace('</head>', `${NATIVE_TOOLBAR_STYLE}\n</head>`);

// Strip all web <script>...</script> tags and insert the 2 zero-JS canary traps.
const withoutScripts = html.replace(/\s*<script\b[^>]*>[\s\S]*?<\/script>/gi, '');
if (!withoutScripts.includes('</body>')) {
  throw new Error(`Unexpected index.html format (missing </body>): ${srcPath}`);
}
html = withoutScripts.replace('</body>', `\n${CANARY_BLOCK}\n</body>`);

fs.mkdirSync(path.dirname(dstPath), { recursive: true });
fs.writeFileSync(dstPath, html, 'utf8');
console.log(`[stage-about-html] Generated ${dstPath} from ${srcArg} (${html.length} bytes)`);
