#!/usr/bin/env bash
# Packages the verified standalone chromeless `WebGPU-DOOM.app` into a
# distributable macOS ARM64 disk image (`.dmg`), verifies it end-to-end
# (`hdiutil verify`, read-only mount + extract, `codesign --verify --deep --strict`,
# and a real macOS LaunchServices smoke launch in a clean synthetic `$HOME`
# asserting Metal WebGPU rendering, `js_eval_count=0`, zero profile error dialogs,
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
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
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

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/webgpu-doom-pkg.XXXXXX")"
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

# 2. Build compressed UDZO disk image
rm -f "$DMG_PATH" "$ZIP_PATH" "$SUMS_PATH"
echo "[package-macos] Creating compressed UDZO disk image -> $DMG_PATH ..."
hdiutil create \
  -volname "WebGPU-DOOM" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH"

# 3. Verify DMG checksum/structure
echo "[package-macos] Verifying DMG via hdiutil verify..."
hdiutil verify "$DMG_PATH"

# 4. Mount DMG read-only, verify contents, copy WebGPU-DOOM.app out, unmount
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
hdiutil detach "$MOUNT_DIR" >/dev/null

# 5. Verify extracted bundle code signature & portability
echo "[package-macos] Verifying extracted WebGPU-DOOM.app codesign (--deep --strict)..."
codesign --verify --deep --strict "$EXTRACT_DIR/WebGPU-DOOM.app"
if [[ "$(find "$EXTRACT_DIR/WebGPU-DOOM.app" -type l | wc -l | tr -d ' ')" != "0" ]]; then
  echo "ERROR: Unexpected symlinks found inside extracted WebGPU-DOOM.app" >&2
  exit 1
fi

# 6. Real macOS LaunchServices smoke launch from extracted DMG copy in a clean synthetic $HOME
echo "[package-macos] Running macOS LaunchServices smoke launch on extracted WebGPU-DOOM.app (clean HOME)..."
DIAG_DIR="$HOME/Library/Logs/DiagnosticReports"
BEFORE_IPS="$WORK_DIR/ips-before.txt"
AFTER_IPS="$WORK_DIR/ips-after.txt"
if [[ -d "$DIAG_DIR" ]]; then
  find "$DIAG_DIR" -maxdepth 1 -name '*.ips' -print | sort > "$BEFORE_IPS"
else
  : > "$BEFORE_IPS"
fi

# Snapshot PIDs matching extracted app path before launch
open -n \
  --stdout "$SMOKE_LOG" \
  --stderr "$SMOKE_LOG" \
  --env "HOME=$FAKE_HOME" \
  --env "MOZ_APP_DATA=" \
  --env "MOZ_LOCAL_APP_DATA=" \
  "$EXTRACT_DIR/WebGPU-DOOM.app"

FRAMES_OK=0
for _ in $(seq 1 120); do
  if [[ -z "$SMOKE_PID" ]]; then
    SMOKE_PID="$(pgrep -f "$EXTRACT_DIR/WebGPU-DOOM.app/Contents/MacOS/firefox" | head -n 1 || true)"
  fi
  if [[ -f "$SMOKE_LOG" ]] && grep -q "Queue::Submit frame #60" "$SMOKE_LOG"; then
    FRAMES_OK=1
    break
  fi
  sleep 0.25
done

# Give it one extra moment to confirm steady-state rendering with no crash
if [[ "$FRAMES_OK" -eq 1 ]]; then
  sleep 0.5
fi

# Verify process is still alive before graceful shutdown
if [[ -z "$SMOKE_PID" ]]; then
  SMOKE_PID="$(pgrep -f "$EXTRACT_DIR/WebGPU-DOOM.app/Contents/MacOS/firefox" | head -n 1 || true)"
fi
ALIVE_OK=0
if [[ -n "$SMOKE_PID" ]] && kill -0 "$SMOKE_PID" 2>/dev/null; then
  ALIVE_OK=1
  kill -TERM "$SMOKE_PID" 2>/dev/null || true
  for _ in $(seq 1 20); do
    kill -0 "$SMOKE_PID" 2>/dev/null || break
    sleep 0.2
  done
  if kill -0 "$SMOKE_PID" 2>/dev/null; then
    kill -KILL "$SMOKE_PID" 2>/dev/null || true
  fi
  SMOKE_PID=""
fi

if [[ "$FRAMES_OK" -ne 1 || "$ALIVE_OK" -ne 1 ]]; then
  echo "ERROR: LaunchServices smoke test failed (FRAMES_OK=$FRAMES_OK, ALIVE_OK=$ALIVE_OK)" >&2
  echo "--- smoke log ---" >&2
  cat "$SMOKE_LOG" >&2 || true
  exit 1
fi

# Assert zero JS evals, intact canary, WAD loaded, and isolated profile created in synthetic $HOME
grep -q 'LaunchNativeApp at ScriptLoader::DeferCheckpointReached()' "$SMOKE_LOG"
grep -q 'canary="JS_CANARY_UNTOUCHED"' "$SMOKE_LOG"
grep -q 'fetch(doom1.wad) resolved via chrome:// (4196020 bytes, js_eval_count=0)' "$SMOKE_LOG"
grep -q 'Queue::Submit frame #60' "$SMOKE_LOG"
if grep -Eq 'js_eval_count=[1-9]' "$SMOKE_LOG"; then
  echo "ERROR: Non-zero js_eval_count detected during LaunchServices smoke test!" >&2
  exit 1
fi
if grep -qiE 'profile cannot be loaded|profile missing|CLIP-TRAP' "$SMOKE_LOG"; then
  echo "ERROR: Profile error or CLIP-TRAP detected in LaunchServices smoke test!" >&2
  cat "$SMOKE_LOG" >&2
  exit 1
fi
if [[ ! -d "$FAKE_HOME/Library/Application Support/WebGPU-DOOM" ]]; then
  echo "ERROR: Portable launcher did not create isolated profile directory under synthetic HOME!" >&2
  exit 1
fi

if [[ -d "$DIAG_DIR" ]]; then
  find "$DIAG_DIR" -maxdepth 1 -name '*.ips' -print | sort > "$AFTER_IPS"
else
  : > "$AFTER_IPS"
fi
NEW_IPS="$(comm -13 "$BEFORE_IPS" "$AFTER_IPS" | grep -iE 'firefox|webgpu|doom|gpu-helper|plugin-container' || true)"
if [[ -n "$NEW_IPS" ]]; then
  echo "ERROR: New crash report(s) generated during smoke launch: $NEW_IPS" >&2
  exit 1
fi
echo "[package-macos] LaunchServices smoke launch PASSED (60+ Metal WebGPU frames, js_eval_count=0, isolated \$HOME profile created, 0 crashes)!"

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
