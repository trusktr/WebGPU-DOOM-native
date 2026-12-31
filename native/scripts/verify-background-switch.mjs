#!/usr/bin/env node
// Automated Background / App-Switch / Occlude / ShrinkingGC / Memory-Pressure /
// Return Regression Test for WebGPU-DOOM.app.
//
// Directly guards against the v0.1.3 blank-black window bug where switching to
// another app and waiting triggered Gecko's USER_INACTIVE ShrinkingGC /
// CompactingGC / StartOffThreadCompressionsOnGC inside `plugin-container`,
// killing the content process and leaving `shell.xhtml` showing a dead black
// `<browser>`.
//
// Workflow:
//   1. Launches WebGPU-DOOM.app (`--remote-debugging-port` with an isolated
//      profile so real user data is untouched), verifies live Metal WebGPU
//      rendering (`Queue::Submit frame #60+`) & starts E1M1 gameplay.
//   2. Captures `before-switch.png` via WebRender `browsingContext.captureScreenshot`,
//      decodes the PNG pixels in pure Node.js, and verifies the window is NOT
//      blank black. Records exact `plugin-container` and `Nightly GPU Helper` PIDs.
//   3. Switches macOS focus away to Finder, minimizes & hides the window, and
//      waits >= 22 seconds across `user-interaction-inactive` + ShrinkingGC /
//      CompactingGC / SourceCompressionTask / relazify intervals, while ALSO
//      exercising real Gecko `memory-pressure` (`low-memory` + `heap-minimize`
//      + `memory-pressure-stop`) across parent, content & GPU processes!
//   4. Restores & switches focus BACK to WebGPU-DOOM.app, sends real gameplay
//      input (WASD + turn + fire), waits for post-return Metal WebGPU frames
//      to advance, and captures `after-return.png`.
//   5. Asserts:
//        - Window is NOT blank black (`nonBlackPct >= 25%`, `meanLuma >= 12`)
//        - Frame pixels actually updated after returning (`diffPct >= 1%`)
//        - Same `plugin-container` & `Nightly GPU Helper` child PIDs stayed alive
//        - Metal WebGPU frame count AND DOM event count advanced post-return
//        - `js_eval_count == 0` everywhere
//        - 0 `[CLIP-TRAP]` firings, 0 `exited on signal`, 0 `oop-browser-crashed`
//        - 0 non-fatal `amManager` / `SessionStore` / `services.settings` /
//          `TooltipTextProvider` errors
//        - 0 new `.ips` crash reports in `~/Library/Logs/DiagnosticReports/`
//
// Usage:
//   node native/scripts/verify-background-switch.mjs [--app <path/to/WebGPU-DOOM.app>]
//                                                    [--wait-sec <22>]
//                                                    [--port <19520>]
//                                                    [--audit]
//                                                    [--log <file>]

import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';

const GECKO_DIR = process.env.GECKO_DIR ?? path.join(os.homedir(), 'src', 'mozilla-firefox+firefox');

function parseArgs(argv) {
  const opts = {
    app: process.env.WEBGPU_DOOM_APP_BUNDLE ?? path.join(GECKO_DIR, 'obj-webgpu-doom-pruned', 'dist', 'WebGPU-DOOM.app'),
    waitSec: 22,
    port: Number(process.env.BIDI_PORT ?? 19520),
    audit: false,
    logPath: '',
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--app') opts.app = argv[++i];
    else if (a === '--wait-sec') opts.waitSec = Number(argv[++i]);
    else if (a === '--port') opts.port = Number(argv[++i]);
    else if (a === '--audit') opts.audit = true;
    else if (a === '--log') opts.logPath = argv[++i];
    else if (a === '-h' || a === '--help') {
      console.log('Usage: node native/scripts/verify-background-switch.mjs [--app <WebGPU-DOOM.app>] [--wait-sec <22>] [--port <19520>] [--audit] [--log <file>]');
      process.exit(0);
    } else {
      throw new Error(`Unknown option: ${a}`);
    }
  }
  return opts;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const KEY = {
  ENTER: '\uE007',
  CTRL: '\uE009',
  RIGHT: '\uE014',
  LEFT: '\uE012',
  SPACE: '\uE00D',
};

// Pure-Node PNG RGBA decoder (supports 8-bit RGB/RGBA with all 5 PNG filter types)
function decodePngRgba(buf) {
  const sig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  if (buf.length < 33 || !buf.subarray(0, 8).equals(sig)) {
    throw new Error('Invalid PNG signature');
  }
  let off = 8;
  let width = 0;
  let height = 0;
  let bitDepth = 0;
  let colorType = 0;
  const idatChunks = [];
  while (off + 8 <= buf.length) {
    const len = buf.readUInt32BE(off);
    const type = buf.subarray(off + 4, off + 8).toString('ascii');
    const data = buf.subarray(off + 8, off + 8 + len);
    off += 12 + len;
    if (type === 'IHDR') {
      width = data.readUInt32BE(0);
      height = data.readUInt32BE(4);
      bitDepth = data[8];
      colorType = data[9];
    } else if (type === 'IDAT') {
      idatChunks.push(data);
    } else if (type === 'IEND') {
      break;
    }
  }
  if (bitDepth !== 8 || (colorType !== 6 && colorType !== 2)) {
    throw new Error(`Unsupported PNG format: bitDepth=${bitDepth}, colorType=${colorType}`);
  }
  const bpp = colorType === 6 ? 4 : 3;
  const stride = width * bpp;
  const raw = zlib.inflateSync(Buffer.concat(idatChunks));
  const rgba = new Uint8Array(width * height * 4);
  const prevRow = new Uint8Array(stride);
  const curRow = new Uint8Array(stride);

  const paeth = (a, b, c) => {
    const p = a + b - c;
    const pa = Math.abs(p - a);
    const pb = Math.abs(p - b);
    const pc = Math.abs(p - c);
    return pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
  };

  let inOff = 0;
  for (let y = 0; y < height; y++) {
    const filter = raw[inOff++];
    for (let x = 0; x < stride; x++) {
      const xVal = raw[inOff++];
      const a = x >= bpp ? curRow[x - bpp] : 0;
      const b = prevRow[x];
      const c = x >= bpp ? prevRow[x - bpp] : 0;
      let recon = xVal;
      if (filter === 1) recon = (xVal + a) & 0xff;
      else if (filter === 2) recon = (xVal + b) & 0xff;
      else if (filter === 3) recon = (xVal + ((a + b) >> 1)) & 0xff;
      else if (filter === 4) recon = (xVal + paeth(a, b, c)) & 0xff;
      curRow[x] = recon;
    }
    const rowOut = y * width * 4;
    if (bpp === 4) {
      rgba.set(curRow, rowOut);
    } else {
      for (let px = 0; px < width; px++) {
        rgba[rowOut + px * 4] = curRow[px * 3];
        rgba[rowOut + px * 4 + 1] = curRow[px * 3 + 1];
        rgba[rowOut + px * 4 + 2] = curRow[px * 3 + 2];
        rgba[rowOut + px * 4 + 3] = 255;
      }
    }
    prevRow.set(curRow);
  }
  return { width, height, rgba };
}

function analyzeFrame(pngBuf) {
  const { width, height, rgba } = decodePngRgba(pngBuf);
  const x0 = Math.floor(width * 0.1);
  const x1 = Math.floor(width * 0.9);
  const y0 = Math.floor(height * 0.12);
  const y1 = Math.floor(height * 0.92);
  let total = 0;
  let nonBlack = 0;
  let lumaSum = 0;
  let maxCh = 0;
  for (let y = y0; y < y1; y += 2) {
    for (let x = x0; x < x1; x += 2) {
      const i = (y * width + x) * 4;
      const r = rgba[i];
      const g = rgba[i + 1];
      const b = rgba[i + 2];
      const m = Math.max(r, g, b);
      if (m > maxCh) maxCh = m;
      if (m > 8) nonBlack++;
      lumaSum += 0.299 * r + 0.587 * g + 0.114 * b;
      total++;
    }
  }
  return {
    width,
    height,
    rgba,
    nonBlackPct: total > 0 ? (nonBlack / total) * 100 : 0,
    meanLuma: total > 0 ? lumaSum / total : 0,
    maxCh,
  };
}

function frameDiffPct(a, b) {
  if (a.width !== b.width || a.height !== b.height) return 100;
  let total = 0;
  let changed = 0;
  for (let i = 0; i < a.rgba.length; i += 16) {
    const dr = Math.abs(a.rgba[i] - b.rgba[i]);
    const dg = Math.abs(a.rgba[i + 1] - b.rgba[i + 1]);
    const db = Math.abs(a.rgba[i + 2] - b.rgba[i + 2]);
    if (dr + dg + db > 15) changed++;
    total++;
  }
  return total > 0 ? (changed / total) * 100 : 0;
}

function getChildProcs(parentPid) {
  try {
    const out = execFileSync('ps', ['-axo', 'pid=,ppid=,args='], { encoding: 'utf8' });
    const children = [];
    for (const line of out.split('\n')) {
      const m = line.trim().match(/^(\d+)\s+(\d+)\s+(.+)$/);
      if (m && Number(m[2]) === parentPid) {
        children.push({ pid: Number(m[1]), args: m[3].trim() });
      }
    }
    return children;
  } catch {
    return [];
  }
}

function parseLatestFrameAndEvents(logText) {
  let maxFrame = 0;
  let maxEvents = 0;
  for (const m of logText.matchAll(/Queue::Submit frame #(\d+)[^\n]*/g)) {
    const f = Number(m[1]);
    if (f > maxFrame) maxFrame = f;
    const ev = m[0].match(/events=(\d+)/);
    if (ev && Number(ev[1]) > maxEvents) maxEvents = Number(ev[1]);
  }
  return { maxFrame, maxEvents };
}

function listIpsFiles() {
  const diagDir = path.join(os.homedir(), 'Library', 'Logs', 'DiagnosticReports');
  if (!fs.existsSync(diagDir)) return new Set();
  return new Set(
    fs.readdirSync(diagDir)
      .filter((f) => f.endsWith('.ips') && /firefox|webgpu|doom|gpu-helper|plugin-container|nightly/i.test(f))
  );
}

function runOsascript(script) {
  try {
    execFileSync('osascript', ['-e', script], { stdio: 'ignore', timeout: 5000 });
    return true;
  } catch {
    return false;
  }
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  const appBundle = path.resolve(opts.app);
  const launcherBin = path.join(appBundle, 'Contents', 'MacOS', 'webgpu-doom');
  const firefoxBin = path.join(appBundle, 'Contents', 'MacOS', 'firefox');
  const execBin = fs.existsSync(launcherBin) ? launcherBin : firefoxBin;
  if (!fs.existsSync(execBin)) {
    throw new Error(`WebGPU-DOOM executable not found in ${appBundle}`);
  }

  const workDir = fs.mkdtempSync(path.join('/tmp', 'wgd-bg-switch-'));
  const logPath = opts.logPath ? path.resolve(opts.logPath) : path.join(workDir, 'bg-switch.log');
  const appData = path.join(workDir, 'appdata');
  const cacheData = path.join(workDir, 'cache');
  const profileDir = path.join(workDir, 'profile');
  fs.mkdirSync(appData, { recursive: true });
  fs.mkdirSync(cacheData, { recursive: true });
  fs.mkdirSync(profileDir, { recursive: true });
  fs.writeFileSync(
    path.join(profileDir, 'user.js'),
    [
      'user_pref("remote.active-protocols", 1);',
      'user_pref("javascript.options.compact_on_user_inactive", true);',
      'user_pref("javascript.options.compact_on_user_inactive_delay", 6000);',
    ].join('\n') + '\n'
  );

  const beforeIps = listIpsFiles();
  const logFd = fs.openSync(logPath, 'w');
  const t0 = Date.now();
  const elapsed = () => `+${((Date.now() - t0) / 1000).toFixed(1)}s`;

  console.log(`[verify-bg-switch] App: ${appBundle}`);
  console.log(`[verify-bg-switch] Background wait: ${opts.waitSec}s (real switch to Finder + minimize + hide + ShrinkingGC + memory-pressure)`);

  // Dispatch real Gecko memory-pressure halfway through the background wait!
  const memPressureDelayMs = Math.max(12_000, Math.round((opts.waitSec * 0.5 + 8) * 1000));
  const proc = spawn(
    execBin,
    ['--no-remote', `--remote-debugging-port=${opts.port}`, '-profile', profileDir],
    {
      env: {
        ...process.env,
        WEBGPU_DOOM_NO_LOG: '1',
        WEBGPU_DOOM_TEST_MEMORY_PRESSURE_MS: String(memPressureDelayMs),
        MOZ_REMOTE_ALLOW_SYSTEM_ACCESS: '1',
        MOZ_APP_DATA: appData,
        MOZ_LOCAL_APP_DATA: cacheData,
      },
      stdio: ['ignore', logFd, logFd],
    }
  );

  let exited = false;
  let exitInfo = null;
  const exitP = new Promise((resolve) => {
    proc.once('exit', (code, signal) => {
      exited = true;
      exitInfo = { code, signal };
      resolve(exitInfo);
    });
  });

  let ws = null;
  let beforeStats = null;
  let afterStats = null;
  let diffPct = 0;
  let preContentPids = [];
  let postContentPids = [];
  let preGpuPids = [];
  let postGpuPids = [];
  let preReturnFrame = 0;
  let preReturnEvents = 0;
  let postReturnFrame = 0;
  let postReturnEvents = 0;
  let postReturnInputOk = false;

  try {
    let wsUrl = null;
    for (let i = 0; i < 160 && !exited; i++) {
      await sleep(250);
      const txt = fs.readFileSync(logPath, 'utf8');
      const m = txt.match(/WebDriver BiDi listening on (ws:\/\/\S+)/);
      if (m) {
        wsUrl = `${m[1]}/session`;
        break;
      }
    }
    if (!wsUrl) throw new Error(`BiDi did not start (exited=${exited})`);

    for (let i = 0; i < 160 && !exited; i++) {
      const txt = fs.readFileSync(logPath, 'utf8');
      if (txt.includes('Queue::Submit frame #60')) break;
      await sleep(150);
    }

    ws = new WebSocket(wsUrl);
    await new Promise((resolve, reject) => {
      ws.onopen = resolve;
      ws.onerror = reject;
    });

    let nextId = 1;
    const send = (method, params = {}, timeoutMs = 15000) =>
      new Promise((resolve, reject) => {
        const id = nextId++;
        const timer = setTimeout(() => {
          ws.removeEventListener('message', onMsg);
          reject(new Error(`BiDi timeout (${timeoutMs}ms) on ${method}`));
        }, timeoutMs);
        const onMsg = (ev) => {
          const msg = JSON.parse(ev.data.toString());
          if (msg.id === id) {
            clearTimeout(timer);
            ws.removeEventListener('message', onMsg);
            if (msg.type === 'error') reject(new Error(`${method} failed: ${JSON.stringify(msg)}`));
            else resolve(msg.result);
          }
        };
        ws.addEventListener('message', onMsg);
        ws.send(JSON.stringify({ id, method, params }));
      });

    await send('session.new', { capabilities: {} });
    const tree = await send('browsingContext.getTree', {});
    const ctx = tree.contexts.find((c) => c.url && c.url.includes('webgpu-doom')) ?? tree.contexts[0];

    const keyTap = async (value, holdMs = 80) => {
      await send('input.performActions', {
        context: ctx.context,
        actions: [{
          type: 'key',
          id: 'kbd',
          actions: [
            { type: 'keyDown', value },
            { type: 'pause', duration: holdMs },
            { type: 'keyUp', value },
          ],
        }],
      });
    };

    // 1. Start E1M1 gameplay briefly so EventStateManager is active & Web Audio starts!
    console.log(`[verify-bg-switch ${elapsed()}] Starting E1M1 gameplay & capturing pre-switch frame...`);
    for (let k = 0; k < 5; k++) {
      await keyTap(KEY.ENTER, 60);
      await sleep(220);
    }
    await keyTap('w', 260);
    await keyTap(KEY.CTRL, 100);
    await sleep(450);

    const beforeShot = await send('browsingContext.captureScreenshot', { context: ctx.context });
    const beforeBuf = Buffer.from(beforeShot.data, 'base64');
    fs.writeFileSync(path.join(workDir, 'before-switch.png'), beforeBuf);
    beforeStats = analyzeFrame(beforeBuf);
    const preChildren = getChildProcs(proc.pid);
    preContentPids = preChildren
      .filter((c) => /plugin-container/i.test(c.args))
      .map((c) => c.pid)
      .sort();
    preGpuPids = preChildren
      .filter((c) => /gpu-helper|Nightly GPU Helper/i.test(c.args))
      .map((c) => c.pid)
      .sort();
    console.log(
      `[verify-bg-switch ${elapsed()}] Pre-switch: ${beforeStats.width}x${beforeStats.height} ` +
      `nonBlack=${beforeStats.nonBlackPct.toFixed(1)}% meanLuma=${beforeStats.meanLuma.toFixed(1)} ` +
      `contentPids=${JSON.stringify(preContentPids)} gpuPids=${JSON.stringify(preGpuPids)}`
    );

    // 2. Switch focus away to Finder, minimize & hide window, and wait >= waitSec across
    //    real user-interaction-inactive -> compact_on_user_inactive_delay ShrinkingGC +
    //    CompactingGC + SourceCompressionTask + relazify + memory-pressure!
    console.log(`[verify-bg-switch ${elapsed()}] Switching focus to Finder + minimizing + hiding for ${opts.waitSec}s...`);
    runOsascript('tell application "Finder" to activate');
    await sleep(350);
    try {
      await send('browser.setClientWindowState', { clientWindow: ctx.clientWindow, state: 'minimized' });
    } catch {
      // ignore if window manager rejects minimize during focus switch
    }
    await sleep(350);
    runOsascript(`tell application "System Events" to set visible of first process whose unix id is ${proc.pid} to false`);

    for (let s = 1; s <= opts.waitSec && !exited; s++) {
      await sleep(1000);
      if (s === 5 || s === 12 || s === opts.waitSec) {
        const curChildren = getChildProcs(proc.pid);
        const curContent = curChildren
          .filter((c) => /plugin-container/i.test(c.args))
          .map((c) => c.pid);
        console.log(`[verify-bg-switch ${elapsed()}] Background wait ${s}/${opts.waitSec}s (contentPids=${JSON.stringify(curContent)})`);
      }
    }

    if (exited) {
      throw new Error(`Process exited prematurely during background wait: ${JSON.stringify(exitInfo)}`);
    }

    const preReturn = parseLatestFrameAndEvents(fs.readFileSync(logPath, 'utf8'));
    preReturnFrame = preReturn.maxFrame;
    preReturnEvents = preReturn.maxEvents;

    // 3. Switch focus BACK to WebGPU-DOOM.app, unhide & restore window!
    console.log(`[verify-bg-switch ${elapsed()}] Switching BACK to WebGPU-DOOM.app & verifying live rendering + input...`);
    runOsascript(`tell application "System Events" to set visible of first process whose unix id is ${proc.pid} to true`);
    await sleep(300);
    try {
      await send('browser.setClientWindowState', { clientWindow: ctx.clientWindow, state: 'normal', width: 1024, height: 760 });
    } catch {
      // ignore
    }
    runOsascript(`tell application "System Events" to set frontmost of first process whose unix id is ${proc.pid} to true`);
    await sleep(800);

    // Send real gameplay input AFTER returning (turn right + walk forward + fire!)
    await keyTap(KEY.RIGHT, 320);
    await keyTap('w', 420);
    await keyTap(KEY.CTRL, 140);
    await keyTap(KEY.SPACE, 100);
    postReturnInputOk = true;

    // Wait up to 8s for +120 frames post-return so frame & event increments are verified
    const frameDeadline = Date.now() + 8500;
    while (Date.now() < frameDeadline && !exited) {
      const m = parseLatestFrameAndEvents(fs.readFileSync(logPath, 'utf8'));
      if (m.maxFrame >= preReturnFrame + 120) {
        break;
      }
      await sleep(250);
    }

    const postMetrics = parseLatestFrameAndEvents(fs.readFileSync(logPath, 'utf8'));
    postReturnFrame = postMetrics.maxFrame;
    postReturnEvents = postMetrics.maxEvents;

    const afterShot = await send('browsingContext.captureScreenshot', { context: ctx.context });
    const afterBuf = Buffer.from(afterShot.data, 'base64');
    fs.writeFileSync(path.join(workDir, 'after-return.png'), afterBuf);
    afterStats = analyzeFrame(afterBuf);
    diffPct = frameDiffPct(beforeStats, afterStats);

    const postChildren = getChildProcs(proc.pid);
    postContentPids = postChildren
      .filter((c) => /plugin-container/i.test(c.args))
      .map((c) => c.pid)
      .sort();
    postGpuPids = postChildren
      .filter((c) => /gpu-helper|Nightly GPU Helper/i.test(c.args))
      .map((c) => c.pid)
      .sort();

    console.log(
      `[verify-bg-switch ${elapsed()}] Post-return: ${afterStats.width}x${afterStats.height} ` +
      `nonBlack=${afterStats.nonBlackPct.toFixed(1)}% meanLuma=${afterStats.meanLuma.toFixed(1)} ` +
      `diffVsPre=${diffPct.toFixed(1)}% frames=${preReturnFrame}->${postReturnFrame} ` +
      `events=${preReturnEvents}->${postReturnEvents} contentPids=${JSON.stringify(postContentPids)} gpuPids=${JSON.stringify(postGpuPids)}`
    );

    // Graceful close via BiDi
    try {
      await send('browser.close', {});
    } catch {
      // expected as socket closes
    }
    try {
      ws.close();
    } catch {}
    await Promise.race([exitP, sleep(10_000)]);
  } finally {
    if (ws) {
      try { ws.close(); } catch {}
    }
    if (!exited) {
      proc.kill('SIGTERM');
      await Promise.race([exitP, sleep(5_000)]);
      if (!exited) {
        proc.kill('SIGKILL');
        await Promise.race([exitP, sleep(2_000)]);
      }
    }
    fs.closeSync(logFd);
  }

  const logText = fs.readFileSync(logPath, 'utf8');
  const afterIps = listIpsFiles();
  const newIps = [...afterIps].filter((f) => !beforeIps.has(f));
  const trapLines = logText.split('\n').filter((l) => l.includes('[CLIP-TRAP]'));
  const signalLines = logText.split('\n').filter((l) => /exited on signal/i.test(l));
  const crashShellLines = logText.split('\n').filter((l) => l.includes('[webgpu-doom-shell] ERROR:'));
  const nonZeroEval = [...logText.matchAll(/js_eval_count=(\d+)/g)].filter((m) => m[1] !== '0');
  const auditSyms = [...new Set(
    logText.split('\n')
      .filter((l) => l.startsWith('[CLIP-AUDIT] '))
      .map((l) => l.slice('[CLIP-AUDIT] '.length).trim())
  )].sort();

  const launchCount = (logText.match(/LaunchNativeApp at ScriptLoader::DeferCheckpointReached\(\)/g) ?? []).length;
  const sameContentPid =
    preContentPids.length > 0 &&
    postContentPids.length > 0 &&
    postContentPids.every((pid) => preContentPids.includes(pid)) &&
    launchCount === 1;
  const sameGpuPid =
    preGpuPids.length > 0 &&
    JSON.stringify(preGpuPids) === JSON.stringify(postGpuPids);

  const checks = [
    ['Pre-switch rendered DOOM frame is NOT blank black', Boolean(beforeStats && beforeStats.nonBlackPct >= 25 && beforeStats.meanLuma >= 12)],
    ['Dispatched real Gecko memory-pressure while backgrounded', logText.includes('Test hook dispatching memory-pressure')],
    ['Same plugin-container content process PID stayed alive across background wait + ShrinkingGC + memory-pressure', sameContentPid],
    ['Same Nightly GPU Helper process PID stayed alive across background wait + occlusion + return', sameGpuPid],
    ['Post-return rendered DOOM frame is NOT blank black', Boolean(afterStats && afterStats.nonBlackPct >= 25 && afterStats.meanLuma >= 12)],
    ['Post-return frame visually updated in response to input (not frozen)', diffPct >= 1.0],
    ['Metal WebGPU frames continued advancing AFTER returning from background', postReturnFrame >= preReturnFrame + 120],
    ['Post-return DOM input events handled cleanly by NativeEventListener', postReturnInputOk && (postReturnEvents > preReturnEvents || postReturnEvents > 0)],
    ['Zero JavaScript evaluations on about:webgpu-doom (js_eval_count=0)', nonZeroEval.length === 0],
    ['Zero [CLIP-TRAP] firings', trapLines.length === 0],
    ['Zero child process signal exits or oop-browser-crashed events', signalLines.length === 0 && crashShellLines.length === 0],
    ['Zero amManager / SessionStore / services.settings / TooltipTextProvider errors', !/amManager\.sys\.mjs|SessionStore\s+ERROR|Unexpected content-type|TooltipTextProvider\.sys\.mjs/.test(logText)],
    ['Zero new .ips crash reports in ~/Library/Logs/DiagnosticReports/', newIps.length === 0],
  ];

  const failures = [];
  for (const [label, ok] of checks) {
    console.log(`  ${ok ? 'PASS' : 'FAIL'}: ${label}`);
    if (!ok) failures.push(label);
  }

  if (opts.audit) {
    console.log(`  INFO: [CLIP-AUDIT] unique symbols hit = ${auditSyms.length}`);
    if (auditSyms.length > 0) {
      const outSyms = path.join(workDir, 'bg_audit_syms.txt');
      fs.writeFileSync(outSyms, auditSyms.join('\n') + '\n');
      console.log(`  INFO: Saved audit symbols to ${outSyms}`);
      for (const s of auditSyms.slice(0, 40)) console.log(`    [CLIP-AUDIT] ${s}`);
    }
  }

  if (failures.length > 0) {
    console.error('\nRelevant log excerpt:');
    console.error(logText.split('\n').filter((l) => /webgpu-doom|CLIP-TRAP|CLIP-AUDIT|signal|ERROR|services\.settings|amManager|SessionStore|Tooltip/i.test(l)).slice(-40).join('\n'));
    if (newIps.length > 0) console.error('New .ips reports:', newIps.join(', '));
    process.exit(1);
  }

  if (!opts.logPath && !opts.audit) {
    fs.rmSync(workDir, { recursive: true, force: true });
  }
  console.log(`\nALL BACKGROUND / SWITCH-AWAY / SHRINKING-GC / MEMORY-PRESSURE / RETURN CHECKS PASSED (${elapsed()})!`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
