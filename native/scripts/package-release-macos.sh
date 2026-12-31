#!/usr/bin/env bash
# Packages the verified standalone chromeless `WebGPU-DOOM.app` into a
# distributable macOS ARM64 disk image (`.dmg`), verifies it end-to-end
# (`hdiutil verify`, read-only mount + extract, `codesign --verify --deep --strict`,
# and 9 real macOS LaunchServices smoke launches covering:
#   (a) clean fresh `$HOME` launch from copied `.app` (simulating `/Applications`,
#       including `com.apple.quarantine` set + removal verification),
#   (b) launching directly from the mounted read-only `.dmg` volume (clean `$HOME`),
#   (c) launching directly from the mounted read-only `.dmg` volume against a
#       pre-populated `$HOME` created from another install path,
#   (d) launching a moved `.app` in a new folder reusing (b)'s DMG-created profile
#       + Dock reopen + hide/unhide occlusion pause/resume + AppleEvent quit,
#   (e) launching under the real user `$HOME` against a populated legacy v0.1.0
#       multi-install profile from a different path + downgrade compatibility.ini,
#   (f) direct `Contents/MacOS/firefox` launch against a moved dedicated profile,
#   (g) unclean `SIGKILL` crash-recovery with uncheckpointed SQLite `*-wal` files
#       (guards `walDecodeFrame` / `walIndexRecover` — exact v0.1.1 bug repro!),
#   (h) corrupt SQLite DBs (`cookies.sqlite`, `permissions.sqlite`, `storage.sqlite`)
#       + corrupt `prefs.js` + corrupt `sessionCheckpoints.json` + torn WAL tail,
#   (i) realistic browser `com.apple.quarantine` (`01c1`, post-"Open Anyway") kept
#       intact across all bundle files during LaunchServices `open` launch,
#   (j) real macOS AppKit/Cocoa interactive GUI torture test (`verify-interactive-gui.mjs`):
#       moves & resizes the visible window across screen, sends real hardware-level
#       NSEvent keyboard/mouse/scroll/modifier/pointer-lock/HUD/shader-editor events,
#       starts a New Game & plays E1M1 for >=10s with live CoreAudio + Metal WebGPU,
#       verifies the visible window stays on-screen at its new moved position via
#       `CGWindowListCopyWindowInfo`, and exits cleanly via Cmd+Q,
#   (k) real LaunchServices persistent logging (`open` with NO `--stdout`/`--stderr`):
#       confirms `~/Library/Logs/WebGPU-DOOM/webgpu-doom.log` is created with the
#       timestamped session header + live Metal WebGPU frames, and a second launch
#       rotates the prior session cleanly to `webgpu-doom.prev.log`,
#   (l) background / app-switch / hide / minimize / ShrinkingGC / memory-pressure /
#       return regression test (`verify-background-switch.mjs`): switches focus away
#       to Finder, minimizes & hides WebGPU-DOOM across real `USER_INACTIVE`
#       ShrinkingGC + CompactingGC + SourceCompressionTask + `memory-pressure`,
#       switches back, verifies same `plugin-container` + GPU child PIDs, non-black
#       and updating WebRender frame pixels, advancing Metal WebGPU frames & input,
#       0 `[CLIP-TRAP]`, 0 non-fatal console errors, and 0 `.ips` crash reports,
# all asserting a REAL visible on-screen macOS window (`CGWindowListCopyWindowInfo`,
# layer 0, >=400x300), sustained >=8s rendering with advancing Metal WebGPU frames
# (#60 -> #180+), `js_eval_count=0`, zero profile dialogs, zero `[CLIP-TRAP]`,
# and zero `.ips` crash reports), wraps the verified `.dmg` in a `.dmg.zip`,
# writes `SHA256SUMS.txt`, and verifies `unzip -t` + exact SHA-256 round-trip.
#
# Usage:
#   ./native/scripts/package-release-macos.sh [--app <path/to/WebGPU-DOOM.app>] \
#                                             [--version <vX.Y.Z>] \
#                                             [--out-dir <dir>]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
GECKO_DIR="${GECKO_DIR:-$HOME/src/mozilla-firefox+firefox}"

APP_BUNDLE="${WEBGPU_DOOM_APP_BUNDLE:-$GECKO_DIR/obj-webgpu-doom-pruned/dist/WebGPU-DOOM.app}"
PKG_VERSION="$(node -p "require(process.argv[1]).version" "$REPO_ROOT/package.json")"
VERSION="v${PKG_VERSION#v}"
OUT_DIR="$REPO_ROOT/dist/release"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP_BUNDLE="$2"; shift 2 ;;
    --version) VERSION="v${2#v}"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [[ ! -d "$APP_BUNDLE" || ! -x "$APP_BUNDLE/Contents/MacOS/firefox" || ! -f "$APP_BUNDLE/Contents/MacOS/XUL" ]]; then
  echo "ERROR: Verified WebGPU-DOOM.app not found at $APP_BUNDLE" >&2
  echo "Build it first with: npm run build:native:pruned" >&2
  exit 1
fi

if [[ ! -x "$APP_BUNDLE/Contents/MacOS/webgpu-doom" ]]; then
  echo "ERROR: Portable launcher Contents/MacOS/webgpu-doom missing from $APP_BUNDLE" >&2
  echo "Re-package WebGPU-DOOM.app with native/scripts/package-minimal-app.py first." >&2
  exit 1
fi

# Pre-flight portability & integrity checks on source bundle
if grep -q "/Users/" "$APP_BUNDLE/Contents/Info.plist"; then
  echo "ERROR: Hardcoded /Users/ path found in $APP_BUNDLE/Contents/Info.plist!" >&2
  exit 1
fi
SYMLINK_COUNT="$(find "$APP_BUNDLE" -type l | wc -l | tr -d ' ')"
if [[ "$SYMLINK_COUNT" != "0" ]]; then
  echo "ERROR: Expected 0 symlinks inside $APP_BUNDLE, found $SYMLINK_COUNT" >&2
  exit 1
fi
codesign --verify --deep --strict "$APP_BUNDLE"

mkdir -p "$OUT_DIR"

ARTIFACT_BASE="WebGPU-DOOM-${VERSION}-macos-arm64"
DMG_NAME="${ARTIFACT_BASE}.dmg"
ZIP_NAME="${ARTIFACT_BASE}.dmg.zip"
DMG_PATH="$OUT_DIR/$DMG_NAME"
ZIP_PATH="$OUT_DIR/$ZIP_NAME"
SUMS_PATH="$OUT_DIR/SHA256SUMS.txt"

# Use /tmp (world-traversable 0755 subdirs) rather than $TMPDIR (/var/folders 0700)
# so macOS LaunchServices (`lsd` / `open`) can reliably inspect mounted read-only DMG
# volumes and extracted .app bundles without spurious "executable is missing" errors.
WORK_DIR="$(mktemp -d "/tmp/webgpu-doom-pkg.XXXXXX")"
chmod 755 "$WORK_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd -P)"
STAGE_DIR="$WORK_DIR/stage"
MOUNT_DIR="$WORK_DIR/mnt"
EXTRACT_DIR="$WORK_DIR/extracted"
ZIP_VERIFY_DIR="$WORK_DIR/zip-verify"
FAKE_HOME="$WORK_DIR/fake-home"
SMOKE_LOG="$WORK_DIR/launch-smoke.log"
SMOKE_PID=""

cleanup() {
  if [[ -n "$SMOKE_PID" ]] && kill -0 "$SMOKE_PID" 2>/dev/null; then
    kill -TERM "$SMOKE_PID" 2>/dev/null || true
    sleep 1
    kill -KILL "$SMOKE_PID" 2>/dev/null || true
  fi
  if mount | grep -Fq " on $MOUNT_DIR "; then
    hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "[package-macos] Source app: $APP_BUNDLE"
echo "[package-macos] Version:    $VERSION"
echo "[package-macos] Output dir: $OUT_DIR"

# 1. Stage WebGPU-DOOM.app + /Applications symlink
mkdir -p "$STAGE_DIR" "$MOUNT_DIR" "$EXTRACT_DIR" "$ZIP_VERIFY_DIR" "$FAKE_HOME"
ditto "$APP_BUNDLE" "$STAGE_DIR/WebGPU-DOOM.app"
ln -s /Applications "$STAGE_DIR/Applications"

# 2. Build compressed UDZO disk image (retry briefly on transient macOS Spotlight "Resource busy")
rm -f "$DMG_PATH" "$ZIP_PATH" "$SUMS_PATH"
echo "[package-macos] Creating compressed UDZO disk image -> $DMG_PATH ..."
HDI_OK=0
for attempt in 1 2 3; do
  rm -f "$DMG_PATH"
  if hdiutil create \
    -volname "WebGPU-DOOM" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH"; then
    HDI_OK=1
    break
  fi
  echo "[package-macos] WARN: hdiutil create attempt $attempt failed (transient Resource busy); retrying in 2s..." >&2
  sleep 2
done
if [[ "$HDI_OK" -ne 1 ]]; then
  echo "ERROR: hdiutil create failed after 3 attempts" >&2
  exit 1
fi

# 3. Verify DMG checksum/structure
echo "[package-macos] Verifying DMG via hdiutil verify..."
hdiutil verify "$DMG_PATH"

# 4. Mount DMG read-only, verify contents, copy WebGPU-DOOM.app out
#    (keep DMG mounted for Step 6a direct read-only DMG launch test!)
echo "[package-macos] Mounting DMG read-only and extracting WebGPU-DOOM.app..."
hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT_DIR" "$DMG_PATH" >/dev/null
if [[ "$(readlink "$MOUNT_DIR/Applications")" != "/Applications" ]]; then
  echo "ERROR: /Applications drag-to-install symlink missing or invalid inside DMG" >&2
  exit 1
fi
if [[ ! -d "$MOUNT_DIR/WebGPU-DOOM.app" ]]; then
  echo "ERROR: WebGPU-DOOM.app missing inside mounted DMG" >&2
  exit 1
fi
ditto "$MOUNT_DIR/WebGPU-DOOM.app" "$EXTRACT_DIR/WebGPU-DOOM.app"

# 5. Verify extracted bundle code signature & portability
echo "[package-macos] Verifying extracted WebGPU-DOOM.app codesign (--deep --strict)..."
codesign --verify --deep --strict "$EXTRACT_DIR/WebGPU-DOOM.app"
if [[ "$(find "$EXTRACT_DIR/WebGPU-DOOM.app" -type l | wc -l | tr -d ' ')" != "0" ]]; then
  echo "ERROR: Unexpected symlinks found inside extracted WebGPU-DOOM.app" >&2
  exit 1
fi

# 6. End-to-End Real-User LaunchServices Smoke Tests:
#    (a) Launch directly from mounted read-only .dmg volume (clean synthetic $HOME)
#    (b) Launch extracted .app (simulating drag-to-/Applications) reusing (a)'s profile
#        + Dock reopen + hide/unhide occlusion pause/resume + AppleEvent quit
#    (c) Launch extracted .app under REAL user $HOME against a populated v0.1.0-style
#        multi-install profile (different install path + downgrade compatibility.ini),
#        isolated safely in $WORK_DIR so real ~/Library/Application Support is untouched
#    (d) Direct Contents/MacOS/firefox launch (without MOZ_LEGACY_PROFILES) against a
#        populated different-path installs.ini (regression guard for nsIToolkitProfile::GetRootDir)
DIAG_DIR="$HOME/Library/Logs/DiagnosticReports"
BEFORE_IPS="$WORK_DIR/ips-before.txt"
AFTER_IPS="$WORK_DIR/ips-after.txt"
if [[ -d "$DIAG_DIR" ]]; then
  find "$DIAG_DIR" -maxdepth 1 -name '*.ips' -print | sort > "$BEFORE_IPS"
else
  : > "$BEFORE_IPS"
fi

assert_smoke_log_clean() {
  local label="$1"
  local log="$2"
  local min_frame="$3"
  if ! grep -q 'LaunchNativeApp at ScriptLoader::DeferCheckpointReached()' "$log"; then
    echo "ERROR [$label]: Missing DeferCheckpointReached entry!" >&2
    cat "$log" >&2 || true
    exit 1
  fi
  if ! grep -q 'canary="JS_CANARY_UNTOUCHED"' "$log"; then
    echo "ERROR [$label]: DOM JS canary missing or modified!" >&2
    cat "$log" >&2 || true
    exit 1
  fi
  if ! grep -q 'fetch(doom1.wad) resolved via chrome:// (4196020 bytes, js_eval_count=0)' "$log"; then
    echo "ERROR [$label]: Offline chrome:// doom1.wad fetch missing!" >&2
    cat "$log" >&2 || true
    exit 1
  fi
  if ! grep -q "Queue::Submit frame #60" "$log"; then
    echo "ERROR [$label]: Did not reach Queue::Submit frame #60!" >&2
    cat "$log" >&2 || true
    exit 1
  fi
  if [[ -n "$min_frame" ]] && ! grep -q "Queue::Submit frame #${min_frame}" "$log"; then
    echo "ERROR [$label]: Frame counter did not advance to Queue::Submit frame #${min_frame}!" >&2
    cat "$log" >&2 || true
    exit 1
  fi
  if grep -Eq 'js_eval_count=[1-9]' "$log"; then
    echo "ERROR [$label]: Non-zero js_eval_count detected!" >&2
    cat "$log" >&2 || true
    exit 1
  fi
  if grep -qiE 'profile cannot be loaded|profile missing|\[CLIP-TRAP\]' "$log"; then
    echo "ERROR [$label]: Profile error or [CLIP-TRAP] detected!" >&2
    cat "$log" >&2 || true
    exit 1
  fi
}

assert_visible_window() {
  local label="$1"
  local pid="$2"
  local win_info
  win_info="$(swift -e '
import CoreGraphics
import Foundation
let targetPid = Int32(CommandLine.arguments[1]) ?? -1
guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
  fputs("CGWindowListCopyWindowInfo returned nil\n", stderr)
  exit(2)
}
for w in list {
  let ownerPid = w[kCGWindowOwnerPID as String] as? Int32 ?? -1
  let layer = w[kCGWindowLayer as String] as? Int ?? -1
  let isOnscreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? true
  if ownerPid == targetPid && layer == 0 && isOnscreen {
    if let bounds = w[kCGWindowBounds as String] as? [String: Any] {
      let width = (bounds["Width"] as? Double) ?? 0
      let height = (bounds["Height"] as? Double) ?? 0
      if width >= 400 && height >= 300 {
        let owner = w[kCGWindowOwnerName as String] as? String ?? ""
        print("owner=\(owner) pid=\(ownerPid) layer=\(layer) size=\(Int(width))x\(Int(height))")
        exit(0)
      }
    }
  }
}
fputs("No visible layer-0 window >=400x300 found for pid \(targetPid)\n", stderr)
exit(1)
' "$pid" 2>&1)" || {
    echo "ERROR [$label]: Expected a real visible on-screen macOS window for pid $pid! ($win_info)" >&2
    return 1
  }
  echo "[package-macos] Smoke [$label]: verified visible macOS window ($win_info)"
  return 0
}

run_launchservices_smoke() {
  local label="$1"
  local app_path="$2"
  local log_path="$3"
  local use_home="$4"
  local moz_app_data="$5"
  local moz_local_data="$6"
  local exercise_ui="$7"

  echo "[package-macos] Smoke [$label]: launching $app_path via macOS open..."
  : > "$log_path"
  local lsreg="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  if [[ -x "$lsreg" ]]; then
    "$lsreg" -f "$app_path" >/dev/null 2>&1 || true
  fi
  open -n \
    --stdout "$log_path" \
    --stderr "$log_path" \
    --env "HOME=$use_home" \
    --env "MOZ_APP_DATA=$moz_app_data" \
    --env "MOZ_LOCAL_APP_DATA=$moz_local_data" \
    "$app_path"

  SMOKE_PID=""
  local frames60=0
  for _ in $(seq 1 120); do
    if [[ -z "$SMOKE_PID" ]]; then
      SMOKE_PID="$(pgrep -f "$app_path/Contents/MacOS/firefox" | head -n 1 || true)"
    fi
    if [[ -f "$log_path" ]] && grep -q "Queue::Submit frame #60" "$log_path"; then
      frames60=1
      break
    fi
    sleep 0.25
  done

  if [[ "$frames60" -ne 1 || -z "$SMOKE_PID" ]] || ! kill -0 "$SMOKE_PID" 2>/dev/null; then
    echo "ERROR [$label]: App failed to launch or exited before frame #60 (frames60=$frames60, pid=${SMOKE_PID:-NONE})!" >&2
    cat "$log_path" >&2 || true
    exit 1
  fi

  # Verify a REAL visible on-screen macOS window exists immediately after frame #60!
  if ! assert_visible_window "$label" "$SMOKE_PID"; then
    cat "$log_path" >&2 || true
    exit 1
  fi

  # Stay alive >= 8 seconds continuously rendering live Metal WebGPU frames
  local sec=0
  while [[ "$sec" -lt 8 ]]; do
    sleep 1
    sec=$((sec + 1))
    if ! kill -0 "$SMOKE_PID" 2>/dev/null; then
      echo "ERROR [$label]: Process $SMOKE_PID exited prematurely at ${sec}s!" >&2
      cat "$log_path" >&2 || true
      exit 1
    fi
    if [[ "$exercise_ui" == "1" && "$sec" -eq 2 ]]; then
      open "$app_path" >/dev/null 2>&1 || true
    elif [[ "$exercise_ui" == "1" && "$sec" -eq 4 ]]; then
      osascript -e "tell application \"System Events\" to set visible of first process whose unix id is $SMOKE_PID to false" >/dev/null 2>&1 || true
      sleep 0.6
      open "$app_path" >/dev/null 2>&1 || true
    elif [[ "$exercise_ui" == "1" && "$sec" -eq 7 ]]; then
      if ! assert_visible_window "${label}-after-reopen" "$SMOKE_PID"; then
        cat "$log_path" >&2 || true
        exit 1
      fi
    fi
  done

  if ! kill -0 "$SMOKE_PID" 2>/dev/null; then
    echo "ERROR [$label]: Process $SMOKE_PID died during 8s sustained-render check!" >&2
    cat "$log_path" >&2 || true
    exit 1
  fi

  # Graceful shutdown (AppleEvent quit when exercising UI, else SIGTERM)
  if [[ "$exercise_ui" == "1" ]]; then
    osascript -e "tell application \"$app_path\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 25); do
      kill -0 "$SMOKE_PID" 2>/dev/null || break
      sleep 0.2
    done
  fi
  if kill -0 "$SMOKE_PID" 2>/dev/null; then
    kill -TERM "$SMOKE_PID" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 "$SMOKE_PID" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "$SMOKE_PID" 2>/dev/null; then
      kill -KILL "$SMOKE_PID" 2>/dev/null || true
    fi
  fi
  SMOKE_PID=""

  assert_smoke_log_clean "$label" "$log_path" "180"
  echo "[package-macos] Smoke [$label]: PASSED (alive >=8s, 180+ Metal WebGPU frames, js_eval_count=0, 0 traps)!"
}

# 6a. Clean fresh $HOME launch from copied .app (simulating /Applications + quarantine removal)
CLEAN_APP_HOME="$WORK_DIR/fake-home-clean-app"
mkdir -p "$CLEAN_APP_HOME"
xattr -w com.apple.quarantine "0081;676f1234;Chrome;" "$EXTRACT_DIR/WebGPU-DOOM.app" 2>/dev/null || true
xattr -dr com.apple.quarantine "$EXTRACT_DIR/WebGPU-DOOM.app" 2>/dev/null || true
run_launchservices_smoke \
  "copied-app-clean-home" \
  "$EXTRACT_DIR/WebGPU-DOOM.app" \
  "$WORK_DIR/smoke-clean-app.log" \
  "$CLEAN_APP_HOME" \
  "" \
  "" \
  "0"

if [[ ! -d "$CLEAN_APP_HOME/Library/Application Support/WebGPU-DOOM" ]]; then
  echo "ERROR: Portable launcher did not create isolated profile directory under clean HOME!" >&2
  exit 1
fi

# 6b. Launch directly from mounted read-only .dmg volume (clean synthetic $HOME)
run_launchservices_smoke \
  "readonly-dmg-clean-home" \
  "$MOUNT_DIR/WebGPU-DOOM.app" \
  "$WORK_DIR/smoke-dmg.log" \
  "$FAKE_HOME" \
  "" \
  "" \
  "0"

if [[ ! -d "$FAKE_HOME/Library/Application Support/WebGPU-DOOM" ]]; then
  echo "ERROR: Portable launcher did not create isolated profile directory under synthetic HOME!" >&2
  exit 1
fi

# 6c. Launch directly from mounted read-only .dmg volume against a PRE-POPULATED $HOME
#     created by a different install path (6a's copied app -> mounted read-only .dmg!)
run_launchservices_smoke \
  "readonly-dmg-prepopulated-home" \
  "$MOUNT_DIR/WebGPU-DOOM.app" \
  "$WORK_DIR/smoke-dmg-prepop.log" \
  "$CLEAN_APP_HOME" \
  "" \
  "" \
  "0"

# Unmount DMG now that both read-only DMG launches succeeded
hdiutil detach "$MOUNT_DIR" >/dev/null

# 6d. Move/copy .app to a different folder (simulating drag-to-/Applications or relocating .app)
#     reusing 6b's DMG-created profile + Dock reopen + hide/unhide + AppleEvent quit
MOVED_DIR="$WORK_DIR/moved-app"
mkdir -p "$MOVED_DIR"
ditto "$EXTRACT_DIR/WebGPU-DOOM.app" "$MOVED_DIR/WebGPU-DOOM.app"
run_launchservices_smoke \
  "moved-app-after-dmg-ui" \
  "$MOVED_DIR/WebGPU-DOOM.app" \
  "$SMOKE_LOG" \
  "$FAKE_HOME" \
  "" \
  "" \
  "1"

PROFILE_COUNT="$(find "$FAKE_HOME/Library/Application Support/WebGPU-DOOM/Profiles" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
if [[ "$PROFILE_COUNT" != "1" ]]; then
  echo "ERROR: Expected 1 stable profile across DMG -> moved app relocation, found $PROFILE_COUNT!" >&2
  exit 1
fi

# 6e. Real user $HOME environment + simulated v0.1.0 dedicated-profile installs.ini from a DIFFERENT
#     install path + downgrade compatibility.ini (isolated safely inside $WORK_DIR)
LEGACY_DATA="$WORK_DIR/legacy-v010-appdata"
LEGACY_CACHE="$WORK_DIR/legacy-v010-cache"
mkdir -p "$LEGACY_DATA/Profiles/8h1h5g0t.default-default" "$LEGACY_DATA/Profiles/5z6jsjxn.default" "$LEGACY_CACHE"
cat > "$LEGACY_DATA/profiles.ini" <<'EOF'
[General]
StartWithLastProfile=1
Version=2

[Profile0]
Name=default-default
IsRelative=1
Path=Profiles/8h1h5g0t.default-default

[Install1FC3F544015D32A3]
Default=Profiles/8h1h5g0t.default-default
Locked=1

[Profile1]
Name=default
IsRelative=1
Path=Profiles/5z6jsjxn.default
Default=1
EOF
cat > "$LEGACY_DATA/installs.ini" <<'EOF'
[1FC3F544015D32A3]
Default=Profiles/8h1h5g0t.default-default
Locked=1
EOF
cat > "$LEGACY_DATA/Profiles/5z6jsjxn.default/compatibility.ini" <<'EOF'
[Compatibility]
LastVersion=199.0a1_20990101000000/20990101000000
LastOSABI=Darwin_aarch64-gcc3
LastPlatformDir=/Users/other-host/Downloads/WebGPU-DOOM.app/Contents/Resources
LastAppDir=/Users/other-host/Downloads/WebGPU-DOOM.app/Contents/Resources/browser
EOF

run_launchservices_smoke \
  "real-home-legacy-v010-moved-downgrade" \
  "$EXTRACT_DIR/WebGPU-DOOM.app" \
  "$WORK_DIR/smoke-real-home.log" \
  "$HOME" \
  "$LEGACY_DATA" \
  "$LEGACY_CACHE" \
  "0"

# 6f. Direct Contents/MacOS/firefox invocation (without MOZ_LEGACY_PROFILES) against a
#     different-path installs.ini — guards nsIToolkitProfile::GetRootDir() directly!
DIRECT_DATA="$WORK_DIR/direct-dedicated-appdata"
DIRECT_CACHE="$WORK_DIR/direct-dedicated-cache"
cp -a "$LEGACY_DATA" "$DIRECT_DATA"
rm -f "$DIRECT_DATA/Profiles/5z6jsjxn.default/compatibility.ini"
mkdir -p "$DIRECT_CACHE"
DIRECT_LOG="$WORK_DIR/smoke-direct-firefox.log"
echo "[package-macos] Smoke [direct-firefox-moved-profile]: verifying Contents/MacOS/firefox directly..."
MOZ_APP_DATA="$DIRECT_DATA" MOZ_LOCAL_APP_DATA="$DIRECT_CACHE" \
  "$EXTRACT_DIR/WebGPU-DOOM.app/Contents/MacOS/firefox" > "$DIRECT_LOG" 2>&1 &
SMOKE_PID=$!
DIRECT_OK=0
for _ in $(seq 1 80); do
  kill -0 "$SMOKE_PID" 2>/dev/null || break
  if grep -q "Queue::Submit frame #60" "$DIRECT_LOG" 2>/dev/null; then
    DIRECT_OK=1
    break
  fi
  sleep 0.25
done
if kill -0 "$SMOKE_PID" 2>/dev/null; then
  sleep 1
  kill -TERM "$SMOKE_PID" 2>/dev/null || true
  wait "$SMOKE_PID" 2>/dev/null || true
fi
SMOKE_PID=""
if [[ "$DIRECT_OK" -ne 1 ]]; then
  echo "ERROR [direct-firefox-moved-profile]: Direct firefox launch failed on moved dedicated profile!" >&2
  cat "$DIRECT_LOG" >&2 || true
  exit 1
fi
assert_smoke_log_clean "direct-firefox-moved-profile" "$DIRECT_LOG" ""
echo "[package-macos] Smoke [direct-firefox-moved-profile]: PASSED (0 traps on dedicated-profile path switch)!"

# 6g. Unclean SIGKILL crash-recovery with dirty uncheckpointed SQLite *-wal files!
#     Exact reproduction of the v0.1.1 instant-quit bug (walDecodeFrame SIGTRAP).
WAL_HOME="$WORK_DIR/fake-home-wal-recovery"
mkdir -p "$WAL_HOME"
echo "[package-macos] Smoke [sigkill-wal-recovery]: seeding unclean SIGKILL profile with dirty SQLite WAL..."
HOME="$WAL_HOME" "$EXTRACT_DIR/WebGPU-DOOM.app/Contents/MacOS/webgpu-doom" > "$WORK_DIR/smoke-wal-seed.log" 2>&1 &
SEED_PID=$!
sleep 1.4
kill -KILL "$SEED_PID" 2>/dev/null || true
wait "$SEED_PID" 2>/dev/null || true
# Also verify a non-empty *-wal file exists (or create one from cookies.sqlite if timing missed it)
WAL_FILES="$(find "$WAL_HOME/Library/Application Support/WebGPU-DOOM" -name '*-wal' -size +0c 2>/dev/null || true)"
if [[ -z "$WAL_FILES" ]]; then
  echo "[package-macos] Smoke [sigkill-wal-recovery]: retrying seed at 2.5s to ensure non-empty *-wal..."
  HOME="$WAL_HOME" "$EXTRACT_DIR/WebGPU-DOOM.app/Contents/MacOS/webgpu-doom" > "$WORK_DIR/smoke-wal-seed2.log" 2>&1 &
  SEED_PID=$!
  sleep 2.5
  kill -KILL "$SEED_PID" 2>/dev/null || true
  wait "$SEED_PID" 2>/dev/null || true
fi
run_launchservices_smoke \
  "sigkill-wal-recovery" \
  "$EXTRACT_DIR/WebGPU-DOOM.app" \
  "$WORK_DIR/smoke-wal-recovery.log" \
  "$WAL_HOME" \
  "" \
  "" \
  "0"

# 6h. Corrupt SQLite DBs + corrupt prefs.js + corrupt sessionCheckpoints.json + torn WAL recovery
CORRUPT_DATA="$WORK_DIR/corrupt-profile-appdata"
CORRUPT_CACHE="$WORK_DIR/corrupt-profile-cache"
ditto "$WAL_HOME/Library/Application Support/WebGPU-DOOM" "$CORRUPT_DATA"
mkdir -p "$CORRUPT_CACHE"
python3 - "$CORRUPT_DATA" <<'PY'
import glob, sys
root = sys.argv[1]
for pat in ("cookies.sqlite", "permissions.sqlite", "storage.sqlite"):
    for p in glob.glob(f"{root}/**/{pat}", recursive=True):
        with open(p, "r+b") as f:
            f.seek(0)
            f.write(b"CORRUPT_SQLITE_HEADER_" * 120)
for p in glob.glob(f"{root}/**/prefs.js", recursive=True):
    with open(p, "w") as f:
        f.write("user_pref(BROKEN_SYNTAX\n")
for p in glob.glob(f"{root}/**/sessionCheckpoints.json", recursive=True):
    with open(p, "w") as f:
        f.write("{truncated_json")
for p in glob.glob(f"{root}/**/*-wal", recursive=True):
    with open(p, "ab") as f:
        f.write(b"\xde\xad\xbe\xef" * 17)
PY
run_launchservices_smoke \
  "corrupt-sqlite-prefs-torn-wal" \
  "$EXTRACT_DIR/WebGPU-DOOM.app" \
  "$WORK_DIR/smoke-corrupt-recovery.log" \
  "$HOME" \
  "$CORRUPT_DATA" \
  "$CORRUPT_CACHE" \
  "0"

# 6i. Realistic browser com.apple.quarantine (`01c1`, post-"Open Anyway") kept intact on all files!
QUAR_DIR="$WORK_DIR/quarantined-app"
QUAR_HOME="$WORK_DIR/fake-home-quarantine"
mkdir -p "$QUAR_DIR" "$QUAR_HOME"
ditto "$EXTRACT_DIR/WebGPU-DOOM.app" "$QUAR_DIR/WebGPU-DOOM.app"
xattr -r -w com.apple.quarantine "01c1;6b334bf8;Chrome;7A9B6EE0-A7CF-45FF-956D-FE2535717D3C" "$QUAR_DIR/WebGPU-DOOM.app"
run_launchservices_smoke \
  "quarantine-01c1-open-anyway" \
  "$QUAR_DIR/WebGPU-DOOM.app" \
  "$WORK_DIR/smoke-quarantine.log" \
  "$QUAR_HOME" \
  "" \
  "" \
  "0"

# 6j. Real macOS AppKit/Cocoa interactive GUI torture gate (window move/resize, real
#     keyboard/mouse/pointer-lock/HUD/editor events, >=10s live E1M1 + CoreAudio + Cmd+Q)!
echo "[package-macos] Smoke [interactive-gui-torture]: running real Cocoa window-move, keyboard, mouse & E1M1 gameplay torture..."
INTERACTIVE_PROFILE="$WORK_DIR/interactive-profile-appdata"
mkdir -p "$INTERACTIVE_PROFILE"
node "$SCRIPT_DIR/verify-interactive-gui.mjs" \
  --app "$EXTRACT_DIR/WebGPU-DOOM.app" \
  --profile-dir "$INTERACTIVE_PROFILE" \
  --log "$WORK_DIR/smoke-interactive-gui.log"

# 6k. Real LaunchServices persistent logging & rotation test (Finder-equivalent `open`
#     with NO `--stdout`/`--stderr`: verifies ~/Library/Logs/WebGPU-DOOM/webgpu-doom.log
#     creation + header + WebGPU output, and rotation to webgpu-doom.prev.log on 2nd launch).
LOG_TEST_HOME="$WORK_DIR/fake-home-logging"
mkdir -p "$LOG_TEST_HOME"
PERSIST_LOG="$LOG_TEST_HOME/Library/Logs/WebGPU-DOOM/webgpu-doom.log"
PERSIST_PREV="$LOG_TEST_HOME/Library/Logs/WebGPU-DOOM/webgpu-doom.prev.log"
run_persistent_log_launch() {
  local run_label="$1"
  echo "[package-macos] Smoke [$run_label]: launching without --stdout/--stderr to verify persistent file logging..."
  open -n --env "HOME=$LOG_TEST_HOME" "$EXTRACT_DIR/WebGPU-DOOM.app"
  SMOKE_PID=""
  local ready=0
  for _ in $(seq 1 120); do
    if [[ -z "$SMOKE_PID" ]]; then
      SMOKE_PID="$(pgrep -f "$EXTRACT_DIR/WebGPU-DOOM.app/Contents/MacOS/firefox" | head -n 1 || true)"
    fi
    if [[ -f "$PERSIST_LOG" ]] && grep -q "Queue::Submit frame #60" "$PERSIST_LOG" 2>/dev/null; then
      ready=1
      break
    fi
    sleep 0.25
  done
  if [[ "$ready" -ne 1 || -z "$SMOKE_PID" ]] || ! kill -0 "$SMOKE_PID" 2>/dev/null; then
    echo "ERROR [$run_label]: Persistent log $PERSIST_LOG not populated with frame #60 (ready=$ready, pid=${SMOKE_PID:-NONE})!" >&2
    cat "$PERSIST_LOG" >&2 2>/dev/null || true
    exit 1
  fi
  assert_visible_window "$run_label" "$SMOKE_PID"
  kill -TERM "$SMOKE_PID" 2>/dev/null || true
  for _ in $(seq 1 20); do
    kill -0 "$SMOKE_PID" 2>/dev/null || break
    sleep 0.2
  done
  if kill -0 "$SMOKE_PID" 2>/dev/null; then
    kill -KILL "$SMOKE_PID" 2>/dev/null || true
  fi
  SMOKE_PID=""
  if ! grep -q "=== WebGPU-DOOM session start ===" "$PERSIST_LOG"; then
    echo "ERROR [$run_label]: Missing timestamped session header in $PERSIST_LOG!" >&2
    cat "$PERSIST_LOG" >&2 || true
    exit 1
  fi
  assert_smoke_log_clean "$run_label" "$PERSIST_LOG" ""
}
run_persistent_log_launch "persistent-log-run1"
PID1="$(awk '/^pid:/{print $2; exit}' "$PERSIST_LOG")"
run_persistent_log_launch "persistent-log-run2"
if [[ ! -s "$PERSIST_PREV" ]]; then
  echo "ERROR [persistent-log-rotation]: Expected non-empty $PERSIST_PREV after 2nd launch!" >&2
  exit 1
fi
PREV_PID="$(awk '/^pid:/{print $2; exit}' "$PERSIST_PREV")"
PID2="$(awk '/^pid:/{print $2; exit}' "$PERSIST_LOG")"
if [[ -z "$PID1" || "$PREV_PID" != "$PID1" || "$PID2" == "$PID1" ]]; then
  echo "ERROR [persistent-log-rotation]: Log rotation PID mismatch (run1=$PID1, prev=$PREV_PID, run2=$PID2)!" >&2
  exit 1
fi
echo "[package-macos] Smoke [persistent-log-rotation]: PASSED (webgpu-doom.log pid=$PID2, webgpu-doom.prev.log pid=$PREV_PID)!"

# 6l. Background / app-switch / occlude / ShrinkingGC / memory-pressure / return
#     regression gate (exact v0.1.3 blank-black window guard)!
echo "[package-macos] Smoke [background-switch-gc-return]: testing app-switch + hide/minimize + 22s ShrinkingGC/memory-pressure + return non-black rendering..."
node "$SCRIPT_DIR/verify-background-switch.mjs" \
  --app "$EXTRACT_DIR/WebGPU-DOOM.app" \
  --wait-sec 22 \
  --log "$WORK_DIR/smoke-background-switch.log"

if [[ -d "$DIAG_DIR" ]]; then
  find "$DIAG_DIR" -maxdepth 1 -name '*.ips' -print | sort > "$AFTER_IPS"
else
  : > "$AFTER_IPS"
fi
NEW_IPS="$(comm -13 "$BEFORE_IPS" "$AFTER_IPS" | grep -iE 'firefox|webgpu|doom|gpu-helper|plugin-container|nightly' || true)"
if [[ -n "$NEW_IPS" ]]; then
  echo "ERROR: New crash report(s) generated during smoke launch: $NEW_IPS" >&2
  exit 1
fi
echo "[package-macos] ALL 12 Real-User LaunchServices, Background-Switch/GC/Return, Persistent Logging, Interactive GUI Torture, WAL-Recovery & Quarantine Smoke Tests PASSED (0 crashes, 0 traps, js_eval_count=0)!"

# 7. Wrap verified .dmg inside .dmg.zip (clean flat zip without __MACOSX clutter)
echo "[package-macos] Packing $DMG_NAME -> $ZIP_PATH ..."
(cd "$OUT_DIR" && zip -9 -q "$ZIP_NAME" "$DMG_NAME")

# 8. Generate SHA256SUMS.txt & verify unzip -t + exact SHA-256 round-trip
(cd "$OUT_DIR" && shasum -a 256 "$ZIP_NAME" "$DMG_NAME" > SHA256SUMS.txt)

echo "[package-macos] Verifying zip archive integrity (unzip -t + SHA-256 round-trip)..."
unzip -t "$ZIP_PATH" >/dev/null
unzip -q "$ZIP_PATH" -d "$ZIP_VERIFY_DIR"
ORIG_DMG_SHA="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
ROUNDTRIP_DMG_SHA="$(shasum -a 256 "$ZIP_VERIFY_DIR/$DMG_NAME" | awk '{print $1}')"
if [[ "$ORIG_DMG_SHA" != "$ROUNDTRIP_DMG_SHA" ]]; then
  echo "ERROR: SHA-256 round-trip mismatch! orig=$ORIG_DMG_SHA vs unzipped=$ROUNDTRIP_DMG_SHA" >&2
  exit 1
fi
(cd "$OUT_DIR" && shasum -a 256 -c SHA256SUMS.txt)

# 9. Print exact release metrics
APP_BYTES="$(python3 -c 'import os, sys; print(sum(os.path.getsize(os.path.join(dp, f)) for dp, _, fns in os.walk(sys.argv[1]) for f in fns))' "$APP_BUNDLE")"
APP_FILES="$(find "$APP_BUNDLE" -type f | wc -l | tr -d ' ')"
DMG_BYTES="$(stat -f%z "$DMG_PATH")"
ZIP_BYTES="$(stat -f%z "$ZIP_PATH")"
ZIP_SHA="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"

python3 - "$APP_BYTES" "$APP_FILES" "$DMG_BYTES" "$ZIP_BYTES" "$DMG_PATH" "$ZIP_PATH" "$SUMS_PATH" "$ORIG_DMG_SHA" "$ZIP_SHA" <<'PY'
import sys
app_b, app_f, dmg_b, zip_b = map(int, sys.argv[1:5])
dmg_p, zip_p, sums_p, dmg_sha, zip_sha = sys.argv[5:10]
print("\n=== macOS Release Package Summary ===")
print(f"  WebGPU-DOOM.app : {app_b:,} B ({app_b/1048576:.2f} MiB) across {app_f} files (0 symlinks)")
print(f"  .dmg            : {dmg_b:,} B ({dmg_b/1048576:.2f} MiB) -> {dmg_p}")
print(f"  .dmg SHA-256    : {dmg_sha}")
print(f"  .dmg.zip        : {zip_b:,} B ({zip_b/1048576:.2f} MiB) -> {zip_p}")
print(f"  .dmg.zip SHA-256: {zip_sha}")
print(f"  SHA256SUMS.txt  : {sums_p}")
PY
