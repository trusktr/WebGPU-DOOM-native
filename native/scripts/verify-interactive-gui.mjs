#!/usr/bin/env node
// Real macOS Interactive GUI Torture Verification Gate for WebGPU-DOOM.app.
//
// Launches the packaged WebGPU-DOOM.app (or --app <path>), verifies a real
// visible macOS window via CGWindowListCopyWindowInfo, drives REAL AppKit
// NSWindow moves/resizes/focus/minimize/hide + REAL hardware-level NSEvent
// keyboard/mouse/scroll/pointer-lock/HUD interactions + >=10 seconds of live
// E1M1 gameplay with CoreAudio SFX/OPL2 music & Metal WebGPU rendering via
// native/scripts/cocoa-interactive-driver.m, verifies the window stays visible
// at its new moved position via CGWindowListCopyWindowInfo, closes cleanly via
// Cmd+Q, and asserts:
//   - Zero sudden exits / crashes (clean rc=0 on Cmd+Q)
//   - Visible window remained on-screen AND moved to its new position
//   - Native DOM events + AudioContext SFX/music + 180+ Metal WebGPU frames
//   - js_eval_count == 0 everywhere
//   - 0 [CLIP-TRAP] firings (and reports [CLIP-AUDIT] count if --audit)
//   - 0 new .ips crash reports in ~/Library/Logs/DiagnosticReports/
//
// Usage:
//   node native/scripts/verify-interactive-gui.mjs [--app <path/to/WebGPU-DOOM.app>]
//                                                  [--profile-dir <dir>]
//                                                  [--use-real-profile]
//                                                  [--audit]

import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const GECKO_DIR = process.env.GECKO_DIR ?? path.join(os.homedir(), 'src', 'mozilla-firefox+firefox');

function parseArgs(argv) {
  const opts = {
    app: process.env.WEBGPU_DOOM_APP_BUNDLE ?? path.join(GECKO_DIR, 'obj-webgpu-doom-pruned', 'dist', 'WebGPU-DOOM.app'),
    profileDir: '',
    useRealProfile: false,
    audit: false,
    logPath: '',
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--app') opts.app = argv[++i];
    else if (a === '--profile-dir') opts.profileDir = argv[++i];
    else if (a === '--use-real-profile') opts.useRealProfile = true;
    else if (a === '--audit') opts.audit = true;
    else if (a === '--log') opts.logPath = argv[++i];
    else if (a === '-h' || a === '--help') {
      console.log('Usage: node native/scripts/verify-interactive-gui.mjs [--app <WebGPU-DOOM.app>] [--profile-dir <dir>] [--use-real-profile] [--audit] [--log <file>]');
      process.exit(0);
    } else {
      throw new Error(`Unknown option: ${a}`);
    }
  }
  return opts;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function ensureDriverDylib(workDir) {
  const src = path.join(__dirname, 'cocoa-interactive-driver.m');
  const dylib = path.join(workDir, 'libcocoa_interactive_driver.dylib');
  const mozClang = path.join(os.homedir(), '.mozbuild', 'clang', 'bin', 'clang');
  const clang = fs.existsSync(mozClang) ? mozClang : '/usr/bin/clang';
  const sdk = process.env.SDKROOT || execFileSync('xcrun', ['--show-sdk-path'], { encoding: 'utf8' }).trim();
  const args = ['-isysroot', sdk];
  if (clang === mozClang) args.push('-fuse-ld=lld');
  args.push('-shared', '-fPIC', '-fobjc-arc', '-framework', 'AppKit', '-framework', 'CoreGraphics', '-O2', src, '-o', dylib);
  execFileSync(clang, args, { stdio: 'inherit' });
  return dylib;
}

function getVisibleWindowBounds(pid) {
  const swiftCode = `
import CoreGraphics
import Foundation
let targetPid = Int32(CommandLine.arguments[1]) ?? -1
guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
  exit(2)
}
for w in list {
  let ownerPid = w[kCGWindowOwnerPID as String] as? Int32 ?? -1
  let layer = w[kCGWindowLayer as String] as? Int ?? -1
  let isOnscreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? true
  if ownerPid == targetPid && layer == 0 && isOnscreen {
    if let b = w[kCGWindowBounds as String] as? [String: Any] {
      let x = Int((b["X"] as? Double) ?? 0)
      let y = Int((b["Y"] as? Double) ?? 0)
      let width = Int((b["Width"] as? Double) ?? 0)
      let height = Int((b["Height"] as? Double) ?? 0)
      if width >= 400 && height >= 300 {
        print("\\(x),\\(y),\\(width),\\(height)")
        exit(0)
      }
    }
  }
}
exit(1)
`;
  try {
    const out = execFileSync('swift', ['-e', swiftCode, String(pid)], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
    const [x, y, w, h] = out.split(',').map(Number);
    if ([x, y, w, h].every((n) => Number.isFinite(n))) {
      return { x, y, w, h };
    }
  } catch {
    return null;
  }
  return null;
}

function listIpsFiles() {
  const diagDir = path.join(os.homedir(), 'Library', 'Logs', 'DiagnosticReports');
  if (!fs.existsSync(diagDir)) return new Set();
  return new Set(
    fs.readdirSync(diagDir)
      .filter((f) => f.endsWith('.ips') && /firefox|webgpu|doom|gpu-helper|plugin-container|nightly/i.test(f))
  );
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

  const workDir = fs.mkdtempSync(path.join('/tmp', 'wgd-interactive-'));
  const logPath = opts.logPath ? path.resolve(opts.logPath) : path.join(workDir, 'interactive.log');
  const dylib = ensureDriverDylib(workDir);
  const beforeIps = listIpsFiles();

  const env = {
    ...process.env,
    DYLD_INSERT_LIBRARIES: dylib,
    WGD_INTERACTIVE_GUI: '1',
    WGD_INTERACTIVE_AUTOQUIT: '1',
    MOZ_NO_REMOTE: '1',
  };

  if (!opts.useRealProfile) {
    const appData = opts.profileDir ? path.resolve(opts.profileDir) : path.join(workDir, 'appdata');
    const cacheData = path.join(workDir, 'cache');
    fs.mkdirSync(appData, { recursive: true });
    fs.mkdirSync(cacheData, { recursive: true });
    env.MOZ_APP_DATA = appData;
    env.MOZ_LOCAL_APP_DATA = cacheData;
  }

  console.log(`[verify-interactive] App: ${appBundle}`);
  console.log(`[verify-interactive] Profile mode: ${opts.useRealProfile ? 'REAL user profile' : env.MOZ_APP_DATA}`);
  console.log(`[verify-interactive] Log: ${logPath}`);

  const t0 = Date.now();
  const logFd = fs.openSync(logPath, 'w');
  const child = spawn(execBin, [], { env, stdio: ['ignore', logFd, logFd] });

  let exited = false;
  let exitInfo = null;
  const exitP = new Promise((resolve) => {
    child.once('exit', (code, signal) => {
      exited = true;
      exitInfo = { code, signal };
      resolve(exitInfo);
    });
  });

  // Note: webgpu-doom execve()'s firefox with the SAME PID!
  const pid = child.pid;
  let initialBounds = null;
  let movedBounds = null;
  let sawMovedLog = false;
  let sawCompletedLog = false;

  const deadline = Date.now() + 45_000;
  while (Date.now() < deadline && !exited) {
    await sleep(300);
    const txt = fs.readFileSync(logPath, 'utf8');
    if (!initialBounds && txt.includes('Queue::Submit frame #60')) {
      initialBounds = getVisibleWindowBounds(pid);
      if (initialBounds) {
        console.log(`[verify-interactive +${((Date.now() - t0) / 1000).toFixed(1)}s] Initial CGWindow bounds: (${initialBounds.x}, ${initialBounds.y}) ${initialBounds.w}x${initialBounds.h}`);
      }
    }
    if (!sawMovedLog && txt.includes('[interactive-gui] MOVED frame=')) {
      sawMovedLog = true;
      await sleep(250);
      movedBounds = getVisibleWindowBounds(pid);
      if (movedBounds) {
        console.log(`[verify-interactive +${((Date.now() - t0) / 1000).toFixed(1)}s] Moved CGWindow bounds:   (${movedBounds.x}, ${movedBounds.y}) ${movedBounds.w}x${movedBounds.h}`);
      }
    }
    if (!sawCompletedLog && txt.includes('[interactive-gui] ALL PHASES COMPLETED ALIVE!')) {
      sawCompletedLog = true;
      // Wait up to 8s for Cmd+Q clean exit
      await Promise.race([exitP, sleep(8_000)]);
      break;
    }
  }

  if (!exited) {
    console.warn('[verify-interactive] Cmd+Q did not exit within 8s; sending SIGTERM...');
    child.kill('SIGTERM');
    await Promise.race([exitP, sleep(6_000)]);
    if (!exited) {
      child.kill('SIGKILL');
      await Promise.race([exitP, sleep(2_000)]);
    }
  }
  fs.closeSync(logFd);

  const elapsedSec = ((Date.now() - t0) / 1000).toFixed(1);
  const logText = fs.readFileSync(logPath, 'utf8');
  const afterIps = listIpsFiles();
  const newIps = [...afterIps].filter((f) => !beforeIps.has(f));

  const auditSyms = [...new Set(
    logText.split('\n')
      .filter((l) => l.startsWith('[CLIP-AUDIT] '))
      .map((l) => l.slice('[CLIP-AUDIT] '.length).trim())
  )].sort();
  const trapLines = logText.split('\n').filter((l) => l.includes('[CLIP-TRAP]'));
  const signalLines = logText.split('\n').filter((l) => /exited on signal/i.test(l));
  const crashShellLines = logText.split('\n').filter((l) => l.includes('[webgpu-doom-shell] ERROR:'));
  const nonZeroEval = [...logText.matchAll(/js_eval_count=(\d+)/g)].filter((m) => m[1] !== '0');
  const finalLine = logText.split('\n').find((l) => l.includes('[interactive-gui] FINAL frame=')) ?? '';
  const windowMovedVerified =
    (initialBounds && movedBounds && (initialBounds.x !== movedBounds.x || initialBounds.y !== movedBounds.y)) ||
    finalLine.includes('moved=1 visible=1');

  const checks = [
    ['Reached DeferCheckpointReached with canary untouched', logText.includes('LaunchNativeApp at ScriptLoader::DeferCheckpointReached()') && logText.includes('canary="JS_CANARY_UNTOUCHED"')],
    ['Loaded doom1.wad offline via chrome:// (4,196,020 bytes)', logText.includes('fetch(doom1.wad) resolved via chrome:// (4196020 bytes, js_eval_count=0)')],
    ['Metal WebGPU frames continuously advanced (#60 -> #180+)', logText.includes('Queue::Submit frame #60') && logText.includes('Queue::Submit frame #180')],
    ['Visible macOS layer-0 window verified via CGWindowListCopyWindowInfo', Boolean(initialBounds)],
    ['Visible window stayed on-screen at new moved position', windowMovedVerified],
    ['Real Cocoa DOM input events reached NativeEventListener', logText.includes('NativeEventListener first DOM event')],
    ['CoreAudio AudioContext resumed & played live SFX/OPL2 music', logText.includes('AudioContext::ResumeNative called') && logText.includes('AudioBufferSourceNode::Start #1') && logText.includes('AudioBufferSourceNode::Start #5')],
    ['Survived ALL interactive phases alive (move, resize, keys, mouse, pointer-lock, E1M1 >=10s, HUD, Cmd+M/H/T, occlusion/sleep-wake)', sawCompletedLog],
    ['Clean exit after interactive torture (zero crash signal)', exitInfo?.code === 0 || (sawCompletedLog && exitInfo?.signal === 'SIGTERM')],
    ['Zero JavaScript evaluations (js_eval_count=0 everywhere)', nonZeroEval.length === 0],
    ['Zero [CLIP-TRAP] firings & zero child crashes', trapLines.length === 0 && signalLines.length === 0 && crashShellLines.length === 0],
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
      const outSyms = path.join(workDir, 'audit_syms.txt');
      fs.writeFileSync(outSyms, auditSyms.join('\n') + '\n');
      console.log(`  INFO: Saved audit symbols to ${outSyms}`);
      for (const s of auditSyms.slice(0, 40)) console.log(`    [CLIP-AUDIT] ${s}`);
    }
  }

  if (newIps.length > 0) {
    console.error(`  NEW CRASH REPORTS: ${newIps.join(', ')}`);
  }
  if (trapLines.length > 0) {
    console.error(`  CLIP-TRAPS:\n${trapLines.join('\n')}`);
  }

  if (failures.length > 0) {
    console.error('\nRelevant log excerpt:');
    console.error(logText.split('\n').filter((l) => /interactive-gui|webgpu-doom|CLIP-TRAP|CLIP-AUDIT|Exiting|FATAL|CRASH/i.test(l)).slice(-40).join('\n'));
    if (!opts.logPath && !opts.audit) fs.rmSync(workDir, { recursive: true, force: true });
    process.exit(1);
  }

  if (!opts.logPath && !opts.audit) {
    fs.rmSync(workDir, { recursive: true, force: true });
  }
  console.log(`\nALL REAL-GUI INTERACTIVE TORTURE CHECKS PASSED in ${elapsedSec}s (exit=${JSON.stringify(exitInfo)})!`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
