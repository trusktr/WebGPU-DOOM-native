// Real macOS AppKit / Cocoa Interactive GUI Torture Driver for WebGPU-DOOM.app.
//
// Injected via DYLD_INSERT_LIBRARIES into the parent `firefox` process only
// (never child GPU/content helpers) during automated interactive verification
// (`native/scripts/verify-interactive-gui.mjs` & `package-release-macos.sh`).
//
// Drives REAL AppKit NSWindow moves/resizes/focus/minimize/hide and REAL
// hardware-level NSEvent keyboard/mouse/scroll/modifier events through
// [NSApp sendEvent:] — exercising the exact Cocoa -> ChildView -> TextInputHandler
// -> AppWindow -> APZCTreeManager -> BrowserParent/Child IPC -> PointerLock ->
// CoreAudio -> Metal WebGPU code paths that headless WebDriver BiDi bypasses!

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int is_parent_browser_process(void) {
  NSString *execPath = [[NSBundle mainBundle] executablePath];
  NSString *name = [execPath lastPathComponent];
  if (!name) return 0;
  return [name isEqualToString:@"firefox"] ? 1 : 0;
}

static NSWindow *find_main_doom_window(void) {
  for (NSWindow *w in [NSApp windows]) {
    if ([w isVisible] && w.frame.size.width >= 400 && w.frame.size.height >= 300) {
      return w;
    }
  }
  return [NSApp mainWindow];
}

static double g_t = 0.0;
static void schedule_after(double deltaSec, dispatch_block_t blk) {
  g_t += deltaSec;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(g_t * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), blk);
}

static void post_key_down(NSWindow *win, unsigned short keyCode, NSString *chars,
                          NSString *charsNoMod, NSEventModifierFlags mods, BOOL isRepeat) {
  NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
  NSEvent *ev = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                 location:NSMakePoint(400, 400)
                            modifierFlags:mods
                                timestamp:now
                             windowNumber:[win windowNumber]
                                  context:nil
                               characters:chars
              charactersIgnoringModifiers:charsNoMod
                                isARepeat:isRepeat
                                  keyCode:keyCode];
  [NSApp sendEvent:ev];
}

static void post_key_up(NSWindow *win, unsigned short keyCode, NSString *chars,
                        NSString *charsNoMod, NSEventModifierFlags mods) {
  NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
  NSEvent *ev = [NSEvent keyEventWithType:NSEventTypeKeyUp
                                 location:NSMakePoint(400, 400)
                            modifierFlags:mods
                                timestamp:now
                             windowNumber:[win windowNumber]
                                  context:nil
                               characters:chars
              charactersIgnoringModifiers:charsNoMod
                                isARepeat:NO
                                  keyCode:keyCode];
  [NSApp sendEvent:ev];
}

static void post_flags(NSWindow *win, unsigned short keyCode, NSEventModifierFlags mods) {
  NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
  NSEvent *ev = [NSEvent keyEventWithType:NSEventTypeFlagsChanged
                                 location:NSMakePoint(400, 400)
                            modifierFlags:mods
                                timestamp:now
                             windowNumber:[win windowNumber]
                                  context:nil
                               characters:@""
              charactersIgnoringModifiers:@""
                                isARepeat:NO
                                  keyCode:keyCode];
  [NSApp sendEvent:ev];
}

static void tap_key(NSWindow *win, unsigned short keyCode, NSString *chars,
                    NSEventModifierFlags mods, double holdSec) {
  post_key_down(win, keyCode, chars, chars, mods, NO);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(holdSec * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
    post_key_up(win, keyCode, chars, chars, mods);
  });
}

static void post_mouse(NSWindow *win, NSEventType type, NSPoint loc,
                       NSInteger clickCount, NSEventModifierFlags mods) {
  NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
  float pressure = (type == NSEventTypeLeftMouseDown || type == NSEventTypeLeftMouseDragged ||
                    type == NSEventTypeRightMouseDown || type == NSEventTypeRightMouseDragged) ? 1.0f : 0.0f;
  NSEvent *ev = [NSEvent mouseEventWithType:type
                                   location:loc
                              modifierFlags:mods
                                  timestamp:now
                               windowNumber:[win windowNumber]
                                    context:nil
                                eventNumber:1
                                 clickCount:clickCount
                                   pressure:pressure];
  [NSApp sendEvent:ev];
}

static void click_point(NSWindow *win, NSPoint loc) {
  post_mouse(win, NSEventTypeMouseMoved, loc, 0, 0);
  post_mouse(win, NSEventTypeLeftMouseDown, loc, 1, 0);
  post_mouse(win, NSEventTypeLeftMouseUp, loc, 1, 0);
}

static void post_scroll(NSWindow *win, NSPoint loc, double dy) {
  CGEventRef cg = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 1, (int32_t)dy);
  if (!cg) return;
  NSEvent *ev = [NSEvent eventWithCGEvent:cg];
  CFRelease(cg);
  if (ev) {
    NSView *hit = [[win contentView] hitTest:loc];
    if (hit) {
      [hit scrollWheel:ev];
    } else {
      [NSApp sendEvent:ev];
    }
  }
}

static void run_interactive_torture(void) {
  NSWindow *win = find_main_doom_window();
  if (!win) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ run_interactive_torture(); });
    return;
  }

  NSRect origFrame = win.frame;
  fprintf(stderr, "[interactive-gui] START title='%s' frame=(%.0f,%.0f %.0fx%.0f)\n",
          [[win title] UTF8String], origFrame.origin.x, origFrame.origin.y,
          origFrame.size.width, origFrame.size.height);
  [NSApp activateIgnoringOtherApps:YES];
  [win makeKeyAndOrderFront:nil];

  g_t = 0.0;

  // Phase 1: Real window move across screen, titlebar drag events, resize, focus/unfocus, minimize/restore
  schedule_after(0.3, ^{
    fprintf(stderr, "[interactive-gui] Phase 1: Window move + drag + resize + focus/minimize\n");
    NSRect f = win.frame;
    // Simulate titlebar press/drag + real NSWindow frame moves
    NSPoint tb = NSMakePoint(f.size.width * 0.5, f.size.height - 10);
    post_mouse(win, NSEventTypeLeftMouseDown, tb, 1, 0);
    [win setFrame:NSMakeRect(f.origin.x + 80, f.origin.y - 25, f.size.width, f.size.height) display:YES animate:NO];
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowWillMoveNotification object:win];
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidMoveNotification object:win];
    post_mouse(win, NSEventTypeLeftMouseUp, tb, 1, 0);
  });
  schedule_after(0.4, ^{
    NSRect f = win.frame;
    [win setFrame:NSMakeRect(f.origin.x + 60, f.origin.y - 20, f.size.width, f.size.height) display:YES animate:NO];
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidMoveNotification object:win];
    fprintf(stderr, "[interactive-gui] MOVED frame=(%.0f,%.0f %.0fx%.0f)\n",
            win.frame.origin.x, win.frame.origin.y, win.frame.size.width, win.frame.size.height);
  });
  schedule_after(0.4, ^{
    // Resize smaller (crosses @media max-width: 760px) -> larger -> standard 1024x792
    NSRect f = win.frame;
    [win setFrame:NSMakeRect(f.origin.x, f.origin.y, 700, 520) display:YES animate:NO];
  });
  schedule_after(0.45, ^{
    NSRect f = win.frame;
    [win setFrame:NSMakeRect(f.origin.x, f.origin.y, 1100, 800) display:YES animate:NO];
  });
  schedule_after(0.45, ^{
    NSRect f = win.frame;
    [win setFrame:NSMakeRect(f.origin.x, f.origin.y, 1024, 792) display:YES animate:NO];
  });
  schedule_after(0.35, ^{
    // Unfocus / refocus
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidResignKeyNotification object:win];
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidResignMainNotification object:win];
  });
  schedule_after(0.3, ^{
    [win makeKeyAndOrderFront:nil];
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidBecomeKeyNotification object:win];
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidBecomeMainNotification object:win];
  });
  schedule_after(0.3, ^{
    [win miniaturize:nil];
  });
  schedule_after(0.6, ^{
    [win deminiaturize:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [win makeKeyAndOrderFront:nil];
  });

  // Phase 2: Real mouse hover, enter/exit, clicks, right-click, scroll wheel, and canvas focus
  schedule_after(0.45, ^{
    fprintf(stderr, "[interactive-gui] Phase 2: Mouse hover, click, right-click, scroll\n");
    post_mouse(win, NSEventTypeMouseMoved, NSMakePoint(512, 380), 0, 0);
    post_mouse(win, NSEventTypeMouseMoved, NSMakePoint(560, 410), 0, 0);
    click_point(win, NSMakePoint(512, 380));
  });
  schedule_after(0.35, ^{
    post_mouse(win, NSEventTypeRightMouseDown, NSMakePoint(512, 380), 1, 0);
    post_mouse(win, NSEventTypeRightMouseUp, NSMakePoint(512, 380), 1, 0);
    post_scroll(win, NSMakePoint(512, 380), -24);
    post_scroll(win, NSMakePoint(512, 380), 24);
  });
  schedule_after(0.3, ^{
    // Escape pointer lock cleanly if click engaged it
    tap_key(win, 53, @"\x1b", 0, 0.06);
  });

  // Phase 3: Start New Game via real Cocoa keyboard events (Enter x4 -> E1M1!)
  schedule_after(0.35, ^{
    fprintf(stderr, "[interactive-gui] Phase 3: Starting New Game (E1M1) via real keyboard\n");
    tap_key(win, 36, @"\r", 0, 0.06);
  });
  schedule_after(0.3, ^{ tap_key(win, 36, @"\r", 0, 0.06); });
  schedule_after(0.3, ^{ tap_key(win, 36, @"\r", 0, 0.06); });
  schedule_after(0.3, ^{ tap_key(win, 36, @"\r", 0, 0.06); });
  schedule_after(0.3, ^{ tap_key(win, 36, @"\r", 0, 0.06); });

  // Phase 4: >= 10 seconds of live E1M1 gameplay (WASD, arrows, modifiers, weapons 1-7, fire, audio, pointer lock, mouselook, automap, F-keys)
  schedule_after(0.8, ^{
    fprintf(stderr, "[interactive-gui] Phase 4: Live E1M1 gameplay (>=10s) with audio, weapons, movement, mouselook\n");
    post_key_down(win, 13, @"w", @"w", 0, NO);
  });
  schedule_after(0.2, ^{ post_key_down(win, 13, @"w", @"w", 0, YES); });
  schedule_after(0.2, ^{ post_key_down(win, 13, @"w", @"w", 0, YES); });
  schedule_after(0.3, ^{ post_key_up(win, 13, @"w", @"w", 0); });

  schedule_after(0.25, ^{ tap_key(win, 0, @"a", 0, 0.3); });
  schedule_after(0.35, ^{ tap_key(win, 2, @"d", 0, 0.3); });
  schedule_after(0.35, ^{ tap_key(win, 1, @"s", 0, 0.3); });
  schedule_after(0.35, ^{ tap_key(win, 49, @" ", 0, 0.12); }); // Use

  // Hardware modifier flags (Control = fire, Shift = run, Option = strafe)
  schedule_after(0.3, ^{ post_flags(win, 59, NSEventModifierFlagControl); });
  schedule_after(0.25, ^{
    post_flags(win, 59, 0);
    post_flags(win, 56, NSEventModifierFlagShift);
    post_key_down(win, 13, @"W", @"w", NSEventModifierFlagShift, NO);
  });
  schedule_after(0.4, ^{
    post_key_up(win, 13, @"W", @"w", NSEventModifierFlagShift);
    post_flags(win, 56, 0);
    post_flags(win, 58, NSEventModifierFlagOption);
    tap_key(win, 123, @"\xef\x9c\x82", NSEventModifierFlagOption | NSEventModifierFlagFunction, 0.2);
  });
  schedule_after(0.3, ^{
    post_flags(win, 58, 0);
    tap_key(win, 124, @"\xef\x9c\x83", NSEventModifierFlagFunction, 0.25); // ArrowRight
  });
  schedule_after(0.35, ^{ tap_key(win, 126, @"\xef\x9c\x80", NSEventModifierFlagFunction, 0.3); }); // ArrowUp
  schedule_after(0.35, ^{ tap_key(win, 125, @"\xef\x9c\x81", NSEventModifierFlagFunction, 0.25); }); // ArrowDown

  // Weapons 1..7 + Tab automap + F1/F5/F8/F11 + +/- viewport
  schedule_after(0.3, ^{ tap_key(win, 18, @"1", 0, 0.06); });
  schedule_after(0.2, ^{ tap_key(win, 19, @"2", 0, 0.06); });
  schedule_after(0.2, ^{ tap_key(win, 20, @"3", 0, 0.06); });
  schedule_after(0.2, ^{ tap_key(win, 21, @"4", 0, 0.06); });
  schedule_after(0.2, ^{ tap_key(win, 23, @"5", 0, 0.06); });
  schedule_after(0.2, ^{ tap_key(win, 22, @"6", 0, 0.06); });
  schedule_after(0.2, ^{ tap_key(win, 26, @"7", 0, 0.06); });
  schedule_after(0.25, ^{ tap_key(win, 48, @"\t", 0, 0.08); }); // Automap ON
  schedule_after(0.5,  ^{ tap_key(win, 48, @"\t", 0, 0.08); }); // Automap OFF
  schedule_after(0.25, ^{ tap_key(win, 27, @"-", 0, 0.06); });
  schedule_after(0.25, ^{ tap_key(win, 24, @"=", 0, 0.06); });
  schedule_after(0.25, ^{ tap_key(win, 122, @"\xef\x9c\x84", NSEventModifierFlagFunction, 0.06); }); // F1 help
  schedule_after(0.35, ^{ tap_key(win, 53, @"\x1b", 0, 0.06); }); // Esc help
  schedule_after(0.25, ^{ tap_key(win, 96, @"\xef\x9c\x88", NSEventModifierFlagFunction, 0.06); }); // F5 detail
  schedule_after(0.2,  ^{ tap_key(win, 100, @"\xef\x9c\x8b", NSEventModifierFlagFunction, 0.06); }); // F8 messages
  schedule_after(0.2,  ^{ tap_key(win, 103, @"\xef\x9c\x8e", NSEventModifierFlagFunction, 0.06); }); // F11 gamma

  // Pointer lock + mouse look + fire + Esc unlock
  schedule_after(0.3, ^{
    fprintf(stderr, "[interactive-gui] Phase 5: Pointer lock + mouselook + fire + toolbar UI (filters/controls/help)\n");
    click_point(win, NSMakePoint(512, 380));
  });
  schedule_after(0.3, ^{
    post_mouse(win, NSEventTypeMouseMoved, NSMakePoint(610, 380), 0, 0);
    post_mouse(win, NSEventTypeMouseMoved, NSMakePoint(420, 360), 0, 0);
    click_point(win, NSMakePoint(420, 360)); // Shoot!
  });
  schedule_after(0.35, ^{
    post_mouse(win, NSEventTypeMouseMoved, NSMakePoint(520, 390), 0, 0);
    click_point(win, NSMakePoint(520, 390)); // Shoot again!
  });
  schedule_after(0.35, ^{
    tap_key(win, 53, @"\x1b", 0, 0.06); // Unlock pointer
  });

  // Exercise top toolbar buttons via real Cocoa clicks (AppKit Y = contentHeight - 18)
  schedule_after(0.35, ^{
    NSRect cr = [[win contentView] bounds];
    CGFloat barY = cr.size.height - 18;
    // Open #controls-panel (near right side, left of ? and edit)
    click_point(win, NSMakePoint(cr.size.width - 135, barY));
  });
  schedule_after(0.45, ^{
    // Close panel via Esc
    tap_key(win, 53, @"\x1b", 0, 0.06);
  });
  schedule_after(0.35, ^{
    NSRect cr = [[win contentView] bounds];
    CGFloat barY = cr.size.height - 18;
    // Click #editbtn (far right) -> opens WGSL editor, click textarea & type, then close
    click_point(win, NSMakePoint(cr.size.width - 30, barY));
  });
  schedule_after(0.45, ^{
    NSRect cr = [[win contentView] bounds];
    click_point(win, NSMakePoint(cr.size.width * 0.75, cr.size.height * 0.5));
    tap_key(win, 44, @"/", 0, 0.04); // '/'
    tap_key(win, 44, @"/", 0, 0.04); // '/'
    tap_key(win, 49, @" ", 0, 0.04); // ' '
    tap_key(win, 51, @"\x7f", 0, 0.04); // Backspace
  });
  schedule_after(0.35, ^{
    NSRect cr = [[win contentView] bounds];
    CGFloat barY = cr.size.height - 18;
    click_point(win, NSMakePoint(cr.size.width - 30, barY));
  });
  schedule_after(0.35, ^{
    NSRect cr = [[win contentView] bounds];
    CGFloat barY = cr.size.height - 18;
    // Open #filters-btn (left side of toolbar) then close via Esc
    click_point(win, NSMakePoint(360, barY));
  });
  schedule_after(0.35, ^{
    tap_key(win, 53, @"\x1b", 0, 0.06);
  });
  schedule_after(0.35, ^{
    NSRect cr = [[win contentView] bounds];
    CGFloat barY = cr.size.height - 18;
    // Click ? help link (must be cleanly blocked by lockedBrowserDOMWindow with 0 crashes!)
    click_point(win, NSMakePoint(cr.size.width - 68, barY));
  });
  schedule_after(0.35, ^{
    // Move window AGAIN mid-gameplay!
    NSRect f = win.frame;
    [win setFrame:NSMakeRect(f.origin.x - 30, f.origin.y + 15, f.size.width, f.size.height) display:YES animate:NO];
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidMoveNotification object:win];
  });

  // Phase 6: Blocked Cmd shortcuts (Cmd+T/L/N/R) + Cmd+M minimize + Cmd+H hide/unhide + final E1M1 walk
  schedule_after(0.4, ^{
    fprintf(stderr, "[interactive-gui] Phase 6: Blocked Cmd shortcuts + Cmd+M + Hide/Unhide + final play\n");
    tap_key(win, 17, @"t", NSEventModifierFlagCommand, 0.06);
  });
  schedule_after(0.2, ^{ tap_key(win, 37, @"l", NSEventModifierFlagCommand, 0.06); });
  schedule_after(0.2, ^{ tap_key(win, 45, @"n", NSEventModifierFlagCommand, 0.06); });
  schedule_after(0.2, ^{ tap_key(win, 15, @"r", NSEventModifierFlagCommand, 0.06); });
  schedule_after(0.25, ^{ tap_key(win, 46, @"m", NSEventModifierFlagCommand, 0.06); }); // Cmd+M minimize
  schedule_after(0.6, ^{
    [win deminiaturize:nil];
    [win makeKeyAndOrderFront:nil];
  });
  schedule_after(0.35, ^{ [NSApp hide:nil]; });
  schedule_after(0.6, ^{
    // Exercise occlusion & sleep/wake notification observers while hidden
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidChangeOcclusionStateNotification object:win];
    [[[NSWorkspace sharedWorkspace] notificationCenter] postNotificationName:NSWorkspaceWillSleepNotification object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] postNotificationName:NSWorkspaceDidWakeNotification object:nil];
  });
  schedule_after(0.6, ^{
    [NSApp unhide:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [win makeKeyAndOrderFront:nil];
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidChangeOcclusionStateNotification object:win];
  });
  schedule_after(0.8, ^{
    // Final sustained gameplay burst so total gameplay >= 10s
    tap_key(win, 13, @"w", 0, 0.5);
    click_point(win, NSMakePoint(512, 380));
  });
  schedule_after(1.2, ^{
    NSRect cur = win.frame;
    int moved = ((int)cur.origin.x != (int)origFrame.origin.x || (int)cur.origin.y != (int)origFrame.origin.y) ? 1 : 0;
    fprintf(stderr, "[interactive-gui] FINAL frame=(%.0f,%.0f %.0fx%.0f) orig=(%.0f,%.0f) moved=%d visible=%d\n",
            cur.origin.x, cur.origin.y, cur.size.width, cur.size.height,
            origFrame.origin.x, origFrame.origin.y, moved, [win isVisible] ? 1 : 0);
    fprintf(stderr, "[interactive-gui] ALL PHASES COMPLETED ALIVE!\n");
    if (getenv("WGD_INTERACTIVE_AUTOQUIT")) {
      // Trigger real Cmd+Q shortcut (exercises shell.js quitApp() -> Services.startup.quit!)
      fprintf(stderr, "[interactive-gui] Sending Cmd+Q graceful quit\n");
      tap_key(win, 12, @"q", NSEventModifierFlagCommand, 0.06);
    }
  });
}

__attribute__((constructor))
static void interactive_driver_init(void) {
  if (!getenv("WGD_INTERACTIVE_GUI")) return;
  if (!is_parent_browser_process()) return;
  fprintf(stderr, "[interactive-gui] Driver armed in parent pid=%d\n", getpid());
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
    run_interactive_torture();
  });
}
