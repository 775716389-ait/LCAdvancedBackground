// LCAdvancedBackground.dylib
// LiveContainer host-side tweak: fullscreen guest apps, no Dock, no window bar.
// v78: launch cover -- picker launch used to remove the
// overlay + hide the switcher window BEFORE calling LC's
// launcher, so LC's native multitask scene (windowed guest,
// Dock, window bar) flashed for the frames until the new
// guest's first fullscreen frame. An opaque cover in the
// switcher window now goes up BEFORE the picker comes down
// and fades only once the guest window is fullscreen.
// Floating button (v76 phone horizontal back to native:
// card ~68% width (native +10%), overlapping neighbours peek, centred;
// v70 iPad: tasks top row edge-to-edge
// enlarged, plus card own row below same width left-aligned,
// gear brought to front in bottom row; v69 grid edge-to-edge, bottom row
// reallocated no overlap, cards top under Dynamic Island;
// v68 bottom one-row;
// v66: phone landscape switch + game mode REMOVED
// (aspect ratio was wrong, revisit later); stored gameMode
// cleared at load, phone back to portrait/user layout.
// v65: iPad grid adapts to task count
// (1 full / 2 side-by-side / 3 row / 4 2x2 / 5-6 3x2 /
// 7-9 3x3 / more shrink, incl. + card). v63: phone game
// mode in SETTINGS = forced
// grid + all tasks landscape; per-app long-press orientation
// switch coexists, game mode wins while on, off restores each
// app's own stored direction; new apps launch landscape in
// game mode. v62: phone game mode = all tasks landscape
// wide cards in forced grid; iPad forced native 3-column grid;
// also on LC home; tap with tasks = switcher,
// tap with no tasks = new-window picker; draggable). Settings have
// ONE floating switch: LC home floating. In-app floating is always
// on, so turning the home one off can never lock the user out.
// No bottom/side gesture zones,
// so system gestures are never stolen.
// Swipe card up = close app. Switcher order is fixed by open order:
// switching apps never reorders cards; a newly opened app appends at
// the end (before the + card), closing one keeps the rest in place.
// Only activates when DecoratedAppSceneViewController exists (i.e. inside
// LiveContainer itself). In guest apps the class is absent and this is a no-op.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <fcntl.h>
#import <unistd.h>
#import <dlfcn.h>
#import <errno.h>
#import <string.h>
#import <mach/mach.h>

static NSMutableArray *gWindows; // strong refs, pruned when view leaves hierarchy
// Fixed open order. NSHashTable.allObjects order is hash order, not
// insertion order, so cards used to shuffle between switcher opens.
// Keep an ordered list of zeroing-weak wrappers instead: a window is
// appended once when it opens and never moves on switch/bring-front.
@interface LCABWeakWindowRef : NSObject
// STRONG on purpose (v11): with weak refs, opening a second app let
// LiveContainer deallocate the first window VC (removed as child),
// so multitask lost every previous app. We retain windows ourselves
// and prune only when their view has left the hierarchy (closed).
@property (nonatomic, strong) id object;
@end
@implementation LCABWeakWindowRef
@end
static NSMutableArray *gWindowOrder; // LCABWeakWindowRef, in open order
static Class gDecoratedCls;
static Class gDockCls;
static UIButton *gFloatingButton;
static BOOL gSwitcherShown;
static BOOL gSwitcherFading; // v24: switcher overlay fading out over target
static BOOL gFloatingDragMoved;
static NSTimeInterval gFloatingDragEndedAt;
static NSUInteger gFloatingFadeGen;
static NSTimeInterval gFloatingHiddenUntil; // long-press hide expiry
static BOOL gFloatingTucked; // v28: slid half off its edge (idle)
static CGPoint gFloatingPreTuckCenter; // v34: where user left it
static BOOL gFloatingPreTuckValid;
static NSTimeInterval gFloatingLongPressedAt;
@class LCABHelper;
static LCABHelper *LCABHelperFor(id vc);
static BOOL LCABLaunchBuiltinNative(NSString *rel); // v95
static void LCABSetCurrentWindow(id vc, NSTimeInterval enforceSeconds);
static LCABHelper *gHelper; // strong, never deallocs: floating button target
static const void *kWindowNameKey = &kWindowNameKey;
static const void *kWindowBundleKey = &kWindowBundleKey;
static const void *kWindowUUIDKey = &kWindowUUIDKey;
static const void *kWindowOpenedAtKey = &kWindowOpenedAtKey;
static const void *kWindowDeadSinceKey = &kWindowDeadSinceKey;
static NSMutableDictionary *gRestartHistory; // uuid -> [timestamps]
static NSMutableSet *gRestartingUUIDs;
static UIBackgroundTaskIdentifier gBGTask;
static BOOL gBGTaskActive;
static BOOL gSweeperRunning;
static NSUInteger gZoomHandoffGen;
static const void *kConfirmWindowKey = &kConfirmWindowKey;
static const void *kConfirmCardKey = &kConfirmCardKey;
static const void *kWindowOrientationKey = &kWindowOrientationKey;
static __weak id gCurrentWindow; // last opened/switched-to window
static NSTimeInterval gEnforceUntil;
static NSUInteger gEnforceGen;
static UIWindow *gFloatingWindow;
static UIWindow *gSwitcherWindow; // own window above guest scenes (v17)
static UIView *gLaunchCoverView; // v78 opaque launch cover
static NSUInteger gLaunchCoverGen;
static UIWindow *gAlertWindow;
static BOOL gSettingsShown;
static BOOL gSettingsFromSwitcher; // v27: settings opened over switcher
static BOOL gSettingsSwitcherDirty; // layout/operate/card-size changed
static NSTimeInterval gLastBackgroundAt; // v29 lifecycle dedupe
static NSTimeInterval gLastForegroundLogAt;
static NSUInteger gForegroundGen;
static UIColor *gHostingOriginalBG; // v29 guest backdrop restore
static UIColor *gMainWindowOriginalBG;
static BOOL gBackdropOriginalsStored;

// ---- In-module log: recorded to Documents/LCAdvancedBackground.log
// inside LiveContainer, viewable/copyable/clearable in the settings
// menu (long-press floating button, or gear in the switcher). Picker
// launches used to fail silently with no popup and no trace; every
// launch step now leaves a timestamped line here.
static NSString *LCABLogPath(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return docs ? [docs stringByAppendingPathComponent:
        @"LCAdvancedBackground.log"] : nil;
}
static void LCABLog(NSString *fmt, ...) {
    // v28 perf: this runs on the main thread inside switcher open /
    // app switch (several lines per window). The old version created
    // an NSDateFormatter, open/write/fsync/close and stat'ed the file
    // on EVERY line, plus NSLog -- fsync alone is a visible hitch
    // when multiplied by preview attach/restore lines (user: 打开
    // 多任务卡一下，切换卡一下). Now: cached formatter + cached path,
    // one persistent O_APPEND fd, plain write() (page cache survives
    // an app crash, so the trace is still there; only power loss
    // could drop the last lines), size check every 128 writes.
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    @try {
        static NSDateFormatter *df;
        static NSString *path;
        static int fd = -1;
        static NSUInteger writes;
        if (!df) {
            df = [NSDateFormatter new];
            df.dateFormat = @"MM-dd HH:mm:ss";
            path = LCABLogPath();
        }
        if (!path) return;
        if (fd < 0)
            fd = open(path.fileSystemRepresentation,
                      O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd < 0) return;
        NSString *line = [NSString stringWithFormat:@"%@ %@\n",
            [df stringFromDate:[NSDate date]], msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        const uint8_t *bytes = data.bytes;
        NSUInteger left = data.length;
        while (left > 0) {
            ssize_t n = write(fd, bytes, left);
            if (n <= 0) { close(fd); fd = -1; return; }
            bytes += n; left -= (NSUInteger)n;
        }
        if (++writes % 128 == 0) {
            off_t size = lseek(fd, 0, SEEK_END);
            if (size > 256 * 1024) {
                NSString *all = [NSString stringWithContentsOfFile:path
                    encoding:NSUTF8StringEncoding error:nil] ?: @"";
                if (all.length > 128 * 1024)
                    all = [all substringFromIndex:all.length - 128 * 1024];
                close(fd); fd = -1;
                [all writeToFile:path atomically:YES
                        encoding:NSUTF8StringEncoding error:nil];
            }
        }
    } @catch (__unused NSException *e) {}
}
static NSString *LCABReadLog(void) {
    NSString *path = LCABLogPath();
    NSString *txt = path ? [NSString stringWithContentsOfFile:path
        encoding:NSUTF8StringEncoding error:nil] : nil;
    return txt.length ? txt : @"（暂无日志）";
}

// ---- Settings (persisted in LC's own defaults) ----
static CGFloat LCABFloatSize(void) {
    CGFloat v = [[NSUserDefaults standardUserDefaults]
        floatForKey:@"LCABFloatSize"];
    return (v >= 36 && v <= 80) ? v : 54;
}
// v28/v34 edge-tuck: seconds of idle before the floating button
// slides half off its edge (AssistiveTouch style) -- but ONLY when
// the user deliberately left it next to a side edge. Dropped in
// the middle it stays exactly there (停哪算哪, no forced snap).
// -1 = off in settings. Default 3s.
static NSTimeInterval LCABFloatTuckDelay(void) {
    id v = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"LCABFloatTuckDelay"];
    if (!v) return 3;
    NSTimeInterval d = [v doubleValue];
    return d <= 0 ? -1 : d;
}
static BOOL LCABFloatFadeEnabled(void) {
    id v = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"LCABFloatFade"];
    return v ? [v boolValue] : YES;
}
// v55: ONE floating switch -- LC home floating, default ON.
// Home = no guest view visible (incl. all tasks closed/minimized).
// In-app floating is forced ON (no switch): with the home switch
// off, opening any app still shows the button, and long-pressing
// it reaches settings to turn the home one back on.
static BOOL LCABHomeFloatingEnabled(void) {
    id v = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"LCABHomeFloating"];
    return v ? [v boolValue] : YES;
}
static CGFloat LCABCardScale(void) {
    CGFloat v = [[NSUserDefaults standardUserDefaults]
        floatForKey:@"LCABCardScale"];
    return (v >= 0.8 && v <= 1.2) ? v : 1.0;
}
// v25 switcher layout: 0 = horizontal overlapping cards (native
// style), 1 = grid: every app (+ the + card) on one screen,
// side by side and stacked, no scrolling.
static BOOL LCABSwitcherGridEnabled(void) {
    return [[NSUserDefaults standardUserDefaults]
        integerForKey:@"LCABSwitcherLayout"] == 1;
}
// v59: iPad is forced to grid (native iPad switcher style),
// whatever the stored phone layout setting says. Phone keeps
// its horizontal/grid choice untouched.
static BOOL LCABIsPadSize(CGSize size) {
    return [UIDevice currentDevice].userInterfaceIdiom ==
               UIUserInterfaceIdiomPad ||
           MIN(size.width, size.height) >= 600;
}
// v60 iPad left-shift fix: first/second app rendered ~834 wide
// (square) with the right ~30% black. Root cause: every size
// source was the decorated view / its superview, which at first
// open is still LC's initial windowed rect (~834x834), so
// geometry compared against itself (ok=1, no landing fix) and
// the scene-settings frame long side came out 834, not 1210.
// Pad target must come from the window/scene/screen, never from
// the guest container. Returns long x short (landscape).
static BOOL LCABIsPad(void) {
    return [UIDevice currentDevice].userInterfaceIdiom ==
               UIUserInterfaceIdiomPad;
}
static CGSize LCABPadFullscreenSize(UIView *ref) {
    // v61: host CURRENT bounds as-is (1210x834 in landscape).
    // v60 returned long x short and wrote that as the scene
    // frame; if LC/the guest interprets the frame in portrait
    // coordinates it gets cropped back to ~834 wide, right
    // side black. Never swap: scene frame, decorated and
    // content all use the host bounds exactly as they are,
    // only interface/deviceOrientation say landscape.
    NSMutableArray *cands = [NSMutableArray array];
    UIWindow *win = ref.window;
    if (win && win.windowScene)
        [cands addObject:[NSValue valueWithCGSize:
            win.windowScene.coordinateSpace.bounds.size]];
    if (win)
        [cands addObject:[NSValue valueWithCGSize:win.bounds.size]];
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)sc;
        [cands addObject:[NSValue valueWithCGSize:
            ws.coordinateSpace.bounds.size]];
        if (ws.keyWindow)
            [cands addObject:[NSValue valueWithCGSize:
                ws.keyWindow.bounds.size]];
    }
    [cands addObject:[NSValue valueWithCGSize:
        [UIScreen mainScreen].bounds.size]];
    for (NSValue *v in cands) {
        CGSize z = v.CGSizeValue;
        if (MIN(z.width, z.height) >= 600) return z; // as-is
    }
    return CGSizeZero;
}
static BOOL LCABEffectiveGridEnabled(CGSize size) {
    return LCABIsPadSize(size) || LCABSwitcherGridEnabled();
}
// v25 simultaneous operation: when ON, card previews are operable
// in place (touch shield covers only the header, preview subtree
// interaction stays enabled); tap header = fullscreen, swipe up
// from header = close. Default OFF: preview-only, fullscreen to
// operate (the v17-v24 behavior).
static BOOL LCABSwitcherOperateEnabled(void) {
    return [[NSUserDefaults standardUserDefaults]
        boolForKey:@"LCABSwitcherOperate"];
}
// v37 long-press close confirm prompt: default ON (long-press
// shows 取消/关闭 prompt); user can turn it off in settings to
// close directly on long-press.
static BOOL LCABCloseConfirmEnabled(void) {
    id v = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"LCABCloseConfirm"];
    return v ? [v boolValue] : YES;
}
// v42 pure frosted (user: no lighting/highlight at all):
// flat dark-grey frosted blur like a chat input box. NO
// UIGlassEffect (its system specular rim reads as lighting),
// NO gradient highlight layer, NO bright border -- just a
// uniform dark blur + flat tint + faint neutral hairline.
static UIVisualEffectView *LCABGlassView(CGRect frame, CGFloat radius,
                                         UIColor *tint) {
    UIVisualEffectView *v = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:
            UIBlurEffectStyleSystemMaterialDark]];
    v.frame = frame;
    v.userInteractionEnabled = NO;
    v.layer.cornerRadius = radius;
    v.layer.masksToBounds = YES;
    v.layer.borderWidth = 0.5;
    v.layer.borderColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.12].CGColor;
    // Flat uniform tint only (no gradient): deepens the frosted
    // grey evenly across the whole surface.
    UIView *tintView = [[UIView alloc] initWithFrame:v.bounds];
    tintView.backgroundColor = tint ?:
        [[UIColor blackColor] colorWithAlphaComponent:0.18];
    tintView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                UIViewAutoresizingFlexibleHeight;
    [v.contentView addSubview:tintView];
    return v;
}
static const void *kCardHeaderHKey = &kCardHeaderHKey;
static const void *kCardWindowKey = &kCardWindowKey;
static const void *kCardMemoryLabelKey = &kCardMemoryLabelKey;
static void LCABSetCurrentWindow(id vc, NSTimeInterval enforceSeconds);

// Passthrough window for the floating button: sits above every app
// view (new windows are added to LC's windowHostingView and used to
// bury the button when it lived in the keyWindow), but only the
// button itself receives touches.
@interface LCABPassthroughWindow : UIWindow
@end
@implementation LCABPassthroughWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (gSettingsShown) return [super hitTest:point withEvent:event];
    if (!gFloatingButton || gFloatingButton.hidden ||
        gFloatingButton.alpha < 0.05 ||
        !gFloatingButton.userInteractionEnabled) return nil;
    CGPoint p = [self convertPoint:point toView:gFloatingButton];
    CGRect hit = CGRectInset(gFloatingButton.bounds, -8, -8);
    return CGRectContainsPoint(hit, p) ? gFloatingButton : nil;
}
@end


// Safe property access for LiveContainer's Swift objects.
// NEVER use KVC (valueForKey:/setValue:forKey:) on them: for a Swift
// property with no @objc getter, KVC falls back to direct ivar access
// (NSKeyValueIvarGetter) and segfaults at 0x0 -- @try/@catch cannot
// catch SIGSEGV. Crash 2026-12-26 03:33:18: iconForWindow: ->
// [dock valueForKey:@"apps"] -> EXC_BAD_ACCESS in NSKeyValueIvarGetter.
// These helpers only call a real ObjC getter/setter whose type
// encoding matches; otherwise they return nil/NO and do nothing.
static id LCABGetObj(id obj, NSString *key) {
    if (!obj || !key.length) return nil;
    SEL sel = NSSelectorFromString(key);
    if (![obj respondsToSelector:sel]) return nil;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m) return nil;
    char *rt = method_copyReturnType(m);
    BOOL ok = rt && rt[0] == '@';
    if (rt) free(rt);
    if (!ok) return nil;
    @try { return ((id (*)(id, SEL))objc_msgSend)(obj, sel); }
    @catch (__unused NSException *e) { return nil; }
}
// v79: the guest's ACTUAL content rect in decorated-view
// coordinates. Portrait guest = portrait rect, landscape =
// landscape rect, even when the decorated view itself is
// fullscreen landscape with the content narrower / offset
// inside it. Measures presentation + content views by
// converting their BOUNDS (bounds-origin + transforms
// accounted) and takes the smaller valid rect -- the rect
// actually rendering pixels. Falls back to decorated bounds.
static CGRect LCABGuestContentRect(id vc) {
    if (![vc isKindOfClass:[UIViewController class]])
        return CGRectZero;
    UIView *view = [(UIViewController *)vc view];
    CGSize orig = view.bounds.size;
    CGRect best = CGRectZero;
    @try {
        id sceneVC = LCABGetObj(vc, @"appSceneVC");
        id cvObj = LCABGetObj(sceneVC, @"contentView");
        id presObj = LCABGetObj(LCABGetObj(sceneVC, @"presenter"),
                                @"presentationView");
        for (id cand in @[presObj ?: [NSNull null],
                          cvObj ?: [NSNull null]]) {
            if (![cand isKindOfClass:[UIView class]]) continue;
            UIView *inner = (UIView *)cand;
            if (inner.bounds.size.width <= 10 ||
                inner.bounds.size.height <= 10) continue;
            CGRect r = [inner convertRect:inner.bounds toView:view];
            if (r.size.width <= 10 || r.size.height <= 10 ||
                r.size.width > orig.width * 1.05 ||
                r.size.height > orig.height * 1.05) continue;
            if (CGRectIsEmpty(best) ||
                r.size.width * r.size.height <
                    best.size.width * best.size.height)
                best = r;
        }
    } @catch (__unused NSException *e) {}
    if (CGRectIsEmpty(best))
        best = CGRectMake(0, 0, orig.width, orig.height);
    return best;
}
static BOOL LCABGetBool(id obj, NSString *key) {
    if (!obj || !key.length) return NO;
    SEL sel = NSSelectorFromString(key);
    if (![obj respondsToSelector:sel]) return NO;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m) return NO;
    char *rt = method_copyReturnType(m);
    BOOL ok = rt && (rt[0] == 'B' || rt[0] == 'c');
    if (rt) free(rt);
    if (!ok) return NO;
    @try { return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel); }
    @catch (__unused NSException *e) { return NO; }
}
// Tri-state bool: nil = property absent/unreadable (unknown), so
// dead-window detection never treats "cannot read isAppRunning"
// as "app terminated".
static NSNumber *LCABGetBoolState(id obj, NSString *key) {
    if (!obj || !key.length) return nil;
    SEL sel = NSSelectorFromString(key);
    if (![obj respondsToSelector:sel]) return nil;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m) return nil;
    char *rt = method_copyReturnType(m);
    BOOL ok = rt && (rt[0] == 'B' || rt[0] == 'c');
    if (rt) free(rt);
    if (!ok) return nil;
    @try { return @(((BOOL (*)(id, SEL))objc_msgSend)(obj, sel)); }
    @catch (__unused NSException *e) { return nil; }
}
// 1 = guest process running, 0 = terminated, -1 = unknown.
static NSInteger LCABWindowRunningState(id vc) {
    id sceneVC = LCABGetObj(vc, @"appSceneVC");
    if (!sceneVC) return -1;
    NSNumber *running = LCABGetBoolState(sceneVC, @"isAppRunning");
    if (!running) return -1;
    return running.boolValue ? 1 : 0;
}
static void LCABSetBool(id obj, NSString *key, BOOL val);
static void LCABSetInteger(id obj, NSString *key, NSInteger val);
// v49 realtime memory. Guest pid comes from LC's own
// AppSceneViewController.pid (int property, checked return type
// like every other LC getter -- never KVC). Footprint is read
// with proc_pid_rusage(RUSAGE_INFO_V6).ri_phys_footprint via
// dlsym (libproc.h is not in the iPhoneOS SDK; the symbol lives
// in libSystem). ri_phys_footprint sits at offset 72 in every
// rusage_info_vN (uuid[16] + 7 x uint64 before it). If the
// sandbox denies other-process rusage this returns nil and the
// UI degrades explicitly (card: 读不到, summary: LC host
// footprint + system available) -- never a made-up number.
static NSNumber *LCABGetIntState(id obj, NSString *key) {
    if (!obj || !key.length) return nil;
    SEL sel = NSSelectorFromString(key);
    if (![obj respondsToSelector:sel]) return nil;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m) return nil;
    char *rt = method_copyReturnType(m);
    BOOL ok = rt && strchr("iIlLqQ", rt[0]) != NULL;
    char t = ok ? rt[0] : 0;
    if (rt) free(rt);
    if (!ok) return nil;
    @try {
        if (t == 'i' || t == 'I')
            return @(((int (*)(id, SEL))objc_msgSend)(obj, sel));
        return @(((long long (*)(id, SEL))objc_msgSend)(obj, sel));
    } @catch (__unused NSException *e) { return nil; }
}
static NSNumber *LCABReporterFootprintForWindow(id win, pid_t pid);
static NSString *LCABReporterDiagnostic(void);
static NSNumber *LCABGuestPID(id vc) {
    id sceneVC = LCABGetObj(vc, @"appSceneVC");
    NSNumber *pid = LCABGetIntState(sceneVC, @"pid");
    if (!pid || pid.intValue <= 0)
        pid = LCABGetIntState(sceneVC, @"processIdentifier");
    if (!pid || pid.intValue <= 0)
        pid = LCABGetIntState(vc, @"pid");
    return (pid && pid.intValue > 0) ? pid : nil;
}
static NSNumber *LCABFootprintForPID(pid_t pid, int *errOut) {
    if (errOut) *errOut = 0;
    if (pid <= 0) { if (errOut) *errOut = EINVAL; return nil; }
    typedef int (*LCABRusageFn)(int, int, void *);
    static LCABRusageFn fn;
    static BOOL lookedUp;
    if (!lookedUp) {
        lookedUp = YES;
        fn = (LCABRusageFn)dlsym(RTLD_DEFAULT, "proc_pid_rusage");
    }
    if (!fn) { if (errOut) *errOut = ENOSYS; return nil; }
    uint8_t buf[512];
    memset(buf, 0, sizeof(buf));
    errno = 0;
    int rc = fn((int)pid, 6 /* RUSAGE_INFO_V6 */, buf);
    if (rc != 0) { if (errOut) *errOut = errno ?: rc; return nil; }
    uint64_t footprint = 0;
    memcpy(&footprint, buf + 72, sizeof(footprint));
    return footprint > 0 ? @(footprint) : nil;
}
static NSNumber *LCABHostFootprint(void) {
    NSNumber *n = LCABFootprintForPID(getpid(), NULL);
    if (n) return n;
    // Own-process fallback: task_vm_info.phys_footprint.
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO,
                  (task_info_t)&info, &count) == KERN_SUCCESS &&
        info.phys_footprint > 0)
        return @(info.phys_footprint);
    return nil;
}
// System available approx: free + inactive + speculative +
// purgeable pages. Labelled 约 in the UI; it is an estimate,
// not a jetsam limit (os_proc_available_memory is per-process
// headroom for LC itself, so it is NOT shown as system free).
static NSNumber *LCABSystemAvailable(void) {
    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64,
                          (host_info64_t)&vm, &count) != KERN_SUCCESS)
        return nil;
    vm_size_t page = 0;
    if (host_page_size(mach_host_self(), &page) != KERN_SUCCESS || !page)
        page = 16384;
    uint64_t pages = (uint64_t)vm.free_count + vm.inactive_count +
                     vm.speculative_count + vm.purgeable_count;
    return pages ? @(pages * (uint64_t)page) : nil;
}
static NSString *LCABFormatMB(uint64_t bytes) {
    return [NSString stringWithFormat:@"%lluMB",
        (unsigned long long)llround((double)bytes / 1048576.0)];
}
static NSString *LCABFormatMem(uint64_t bytes) {
    if (bytes >= 1073741824ULL)
        return [NSString stringWithFormat:@"%.1fGB",
            (double)bytes / 1073741824.0];
    return LCABFormatMB(bytes);
}
// v50 manual per-task orientation. LC's own scene path:
// AppSceneViewController.updateFrameWithSettingsBlock: computes
// settings.frame (swapping w/h for landscape) then runs the
// caller's block, then presenter.scene updateSettingsWithBlock:.
// Our block therefore overrides interfaceOrientation + frame
// AFTER LC's host-orientation calculation. Desired orientation
// is stored per window and re-applied in every nudge/fullscreen
// pass so LC layout cannot silently revert it.
static BOOL LCABSetRect(id obj, NSString *key, CGRect rect) {
    if (!obj || !key.length) return NO;
    NSString *cap = [[[key substringToIndex:1] uppercaseString]
        stringByAppendingString:[key substringFromIndex:1]];
    SEL sel = NSSelectorFromString([NSString stringWithFormat:@"set%@:", cap]);
    if (![obj respondsToSelector:sel]) return NO;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m || method_getNumberOfArguments(m) != 3) return NO;
    char *at = method_copyArgumentType(m, 2);
    BOOL ok = at && at[0] == '{';
    if (at) free(at);
    if (!ok) return NO;
    @try { ((void (*)(id, SEL, CGRect))objc_msgSend)(obj, sel, rect); return YES; }
    @catch (__unused NSException *e) { return NO; }
}
static NSValue *LCABGetRectState(id obj, NSString *key) {
    if (!obj || !key.length) return nil;
    SEL sel = NSSelectorFromString(key);
    if (![obj respondsToSelector:sel]) return nil;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m) return nil;
    char *rt = method_copyReturnType(m);
    BOOL ok = rt && rt[0] == '{';
    if (rt) free(rt);
    if (!ok) return nil;
    @try {
        CGRect r = ((CGRect (*)(id, SEL))objc_msgSend)(obj, sel);
        return [NSValue valueWithCGRect:r];
    } @catch (__unused NSException *e) { return nil; }
}
// v63 game mode (phone, GLOBAL, SETTINGS switch -- home
// long-press floating -> settings works too, so it can be
// turned on BEFORE opening the game; new apps then launch
// landscape). ON = every task forced landscape + switcher
// forced grid of wide cards. OFF = each task back to its OWN
// stored direction (per-app long-press 切横屏/竖屏) + the
// user's layout choice. Game mode is an override only: it
// never overwrites the per-app stored orientation, so turning
// it off restores exactly what each app had. Persisted so a
// reopened LC keeps the mode until the user turns it off.
static BOOL LCABWindowIsLandscape(id win) {
    if ([win isKindOfClass:[UIViewController class]]) {
        CGSize z = [(UIViewController *)win view].bounds.size;
        return z.width > z.height;
    }
    return NO;
}
static NSNumber *LCABDesiredOrientation(id win) {
    // v66: no forced orientation anywhere. Phone landscape
    // switch + game mode deleted; iPad natural as before.
    (void)win;
    return nil;
}
// v60: is the guest scene settings frame already pad-landscape
// full size? Geometry can read ok while the scene frame is
// still 834 wide (guest renders square, right side black), so
// the landing-fix chain must also key off this.
static BOOL LCABPadSceneFrameOK(id win) {
    // v61 iPad: no forced orientation/frame, nothing to check;
    // LC native scene frame stands. Phone: a window with a
    // desired orientation (game mode landscape, or portrait
    // after game mode off) must hold that scene frame,
    // otherwise landing-fix reapplies its own orientation.
    if (LCABIsPad()) return YES;
    NSNumber *desired = LCABDesiredOrientation(win);
    if (!desired) return YES;
    @try {
        id sceneVC = LCABGetObj(win, @"appSceneVC");
        id presenter = LCABGetObj(sceneVC, @"presenter");
        id scene = LCABGetObj(presenter, @"scene");
        id settings = LCABGetObj(scene, @"settings");
        NSValue *f = LCABGetRectState(settings, @"frame");
        if (!f) return NO;
        CGRect fr = f.CGRectValue;
        BOOL land = UIInterfaceOrientationIsLandscape(
            desired.integerValue);
        return land ? fr.size.width > fr.size.height
                    : fr.size.height >= fr.size.width;
    } @catch (__unused NSException *e) { return NO; }
}
static void LCABApplyOrientationToSettings(id settings, id win,
                                           CGSize baseSize) {
    // v61 iPad: never override orientation/frame.
    if (LCABIsPad()) return;
    NSNumber *desired = LCABDesiredOrientation(win);
    if (!desired || !settings) return;
    BOOL landscape =
        UIInterfaceOrientationIsLandscape(desired.integerValue);
    CGFloat longSide = MAX(baseSize.width, baseSize.height);
    CGFloat shortSide = MIN(baseSize.width, baseSize.height);
    if (longSide < 10) return;
    LCABSetInteger(settings, @"interfaceOrientation", desired.integerValue);
    LCABSetInteger(settings, @"deviceOrientation",
        landscape ? UIDeviceOrientationLandscapeLeft
                  : UIDeviceOrientationPortrait);
    LCABSetRect(settings, @"frame", landscape
        ? CGRectMake(0, 0, longSide, shortSide)
        : CGRectMake(0, 0, shortSide, longSide));
    LCABSetBool(settings, @"foreground", YES);
    LCABSetInteger(settings, @"deactivationReasons", 0);
}
static void LCABSetBool(id obj, NSString *key, BOOL val) {
    if (!obj || !key.length) return;
    NSString *cap = [[[key substringToIndex:1] uppercaseString]
        stringByAppendingString:[key substringFromIndex:1]];
    SEL sel = NSSelectorFromString([NSString stringWithFormat:@"set%@:", cap]);
    if (![obj respondsToSelector:sel]) return;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m || method_getNumberOfArguments(m) != 3) return;
    char *at = method_copyArgumentType(m, 2);
    BOOL ok = at && (at[0] == 'B' || at[0] == 'c');
    if (at) free(at);
    if (!ok) return;
    @try { ((void (*)(id, SEL, BOOL))objc_msgSend)(obj, sel, val); }
    @catch (__unused NSException *e) {}
}
static BOOL LCABSetObj(id obj, NSString *key, id val) {
    if (!obj || !key.length) return NO;
    NSString *cap = [[[key substringToIndex:1] uppercaseString]
        stringByAppendingString:[key substringFromIndex:1]];
    SEL sel = NSSelectorFromString([NSString stringWithFormat:@"set%@:", cap]);
    if (![obj respondsToSelector:sel]) return NO;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m || method_getNumberOfArguments(m) != 3) return NO;
    char *at = method_copyArgumentType(m, 2);
    BOOL ok = at && at[0] == '@';
    if (at) free(at);
    if (!ok) return NO;
    @try { ((void (*)(id, SEL, id))objc_msgSend)(obj, sel, val); return YES; }
    @catch (__unused NSException *e) { return NO; }
}
static void LCABSetInteger(id obj, NSString *key, NSInteger val) {
    if (!obj || !key.length) return;
    NSString *cap = [[[key substringToIndex:1] uppercaseString]
        stringByAppendingString:[key substringFromIndex:1]];
    SEL sel = NSSelectorFromString([NSString stringWithFormat:@"set%@:", cap]);
    if (![obj respondsToSelector:sel]) return;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m || method_getNumberOfArguments(m) != 3) return;
    char *at = method_copyArgumentType(m, 2);
    BOOL ok = at && strchr("qQiIlLsS", at[0]) != NULL;
    if (at) free(at);
    if (!ok) return;
    @try { ((void (*)(id, SEL, NSInteger))objc_msgSend)(obj, sel, val); }
    @catch (__unused NSException *e) {}
}
static NSString *LCABGetStr(id obj, NSString *key) {
    id v = LCABGetObj(obj, key);
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

static Class LCABFindClass(NSString *suffix) {
    Class c = NSClassFromString(suffix);
    if (c) return c;
    int n = objc_getClassList(NULL, 0);
    Class *buf = (__unsafe_unretained Class *)malloc(sizeof(Class) * n);
    n = objc_getClassList(buf, n);
    Class found = Nil;
    for (int i = 0; i < n; i++) {
        NSString *name = NSStringFromClass(buf[i]);
        if ([name hasSuffix:[@"." stringByAppendingString:suffix]]) { found = buf[i]; break; }
    }
    free(buf);
    return found;
}

static id LCABDock(void) {
    if (!gDockCls) gDockCls = LCABFindClass(@"MultitaskDockManager");
    if (!gDockCls) return nil;
    SEL sel = NSSelectorFromString(@"shared");
    if (![gDockCls respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(gDockCls, sel);
}

static void LCABRestoreMainKeyWindow(NSString *reason);
static UIViewController *LCABCorrectRootVC(id passed);

// Visible failure report: picker launches used to fail silently and
// just drop back to the first app, with no way to tell why.
static void LCABShowAlert(NSString *title, NSString *msg) {
    // v24: log only, no popup. The 6s launch watchdog false-positived
    // whenever the new app opened but was then hidden behind a newer
    // app / switcher (04:22/04:27 logs: window exists hidden=1, then
    // "NO window" alert over a working app). User asked to drop the
    // launch-failure popup entirely; every failure path already logs
    // its step (picker/sign/launch/window) for the settings log view.
    LCABLog(@"ALERT(suppressed) %@ | %@", title, msg);
}
static void LCABForceCollapsed(void) {
    id dock = LCABDock();
    if (!dock) return;
    LCABSetBool(dock, @"isCollapsed", YES);
    SEL hide = NSSelectorFromString(@"hideDock");
    if ([dock respondsToSelector:hide])
        ((void (*)(id, SEL))objc_msgSend)(dock, hide);
}

static void LCABPruneWindowOrder(void) {
    if (!gWindowOrder) gWindowOrder = [NSMutableArray array];
    for (NSInteger i = (NSInteger)gWindowOrder.count - 1; i >= 0; i--) {
        LCABWeakWindowRef *ref = gWindowOrder[i];
        if (!ref.object) [gWindowOrder removeObjectAtIndex:i];
    }
}

// Called once when a window opens (init hook). Appends at the end;
// re-opening the same object moves it to the end as a fresh open.
// Nothing on the switch/bring-front path calls this, so card order
// stays fixed by open order no matter how often apps are switched.
static void LCABRegisterWindow(id vc) {
    if (!vc) return;
    if (!gWindows) gWindows = [NSMutableArray array];
    if (![gWindows containsObject:vc]) [gWindows addObject:vc];
    LCABPruneWindowOrder();
    for (NSInteger i = (NSInteger)gWindowOrder.count - 1; i >= 0; i--) {
        LCABWeakWindowRef *ref = gWindowOrder[i];
        if (ref.object == vc) [gWindowOrder removeObjectAtIndex:i];
    }
    LCABWeakWindowRef *ref = [LCABWeakWindowRef new];
    ref.object = vc;
    [gWindowOrder addObject:ref];
}

// v22: explicit close must unregister immediately. The swipe-close
// path used to rely on LCABLiveWindows pruning ("view left the
// hierarchy"), but dismissSwitcher/restoreLivePreviews put the dead
// window's view back into windowHostingView first, so it had a
// superview again, was never pruned, and stayed as a black frame /
// black card. Removing both registries here also stops the
// fallback in LCABLiveWindows from re-adding it, and clearing the
// current-window watchdog stops it being re-fronted.
static void LCABUnregisterWindow(id vc) {
    if (!vc) return;
    [gWindows removeObject:vc];
    for (NSInteger i = (NSInteger)gWindowOrder.count - 1; i >= 0; i--) {
        LCABWeakWindowRef *ref = gWindowOrder[i];
        if (ref.object == vc) [gWindowOrder removeObjectAtIndex:i];
    }
    if (gCurrentWindow == vc) {
        gCurrentWindow = nil;
        gEnforceGen++; // stop any enforce chain for the closed app
    }
}

static NSArray *LCABLiveWindows(void) {
    LCABPruneWindowOrder();
    NSMutableArray *out = [NSMutableArray array];
    for (LCABWeakWindowRef *ref in gWindowOrder) {
        id vc = ref.object;
        if ([vc isKindOfClass:[UIViewController class]] &&
            ![out containsObject:vc])
            [out addObject:vc];
    }
    // Prune closed windows: view removed from hierarchy and switcher
    // closed (during switcher views live inside cards, still in tree).
    if (!gSwitcherShown && gWindows) {
        for (NSInteger i = (NSInteger)gWindows.count - 1; i >= 0; i--) {
            id vc = gWindows[i];
            UIView *v = [vc isKindOfClass:[UIViewController class]]
                ? [(UIViewController *)vc view] : nil;
            // v28: only ask isAppRunning when actually detached --
            // this ran (two runtime-checked getter calls per window)
            // on every LCABLiveWindows() call, i.e. constantly.
            BOOL detached = (!v || !v.superview);
            BOOL running = detached && LCABGetBool(
                LCABGetObj(vc, @"appSceneVC"), @"isAppRunning");
            if (detached && !running) {
                [gWindows removeObjectAtIndex:i];
                for (NSInteger j = (NSInteger)gWindowOrder.count - 1; j >= 0; j--)
                    if (((LCABWeakWindowRef *)gWindowOrder[j]).object == vc)
                        [gWindowOrder removeObjectAtIndex:j];
            }
        }
        [out removeAllObjects];
        for (LCABWeakWindowRef *ref in gWindowOrder)
            if (ref.object && ![out containsObject:ref.object])
                [out addObject:ref.object];
    }
    // Fallback: a window that somehow missed the init hook joins at
    // the end once, then keeps that fixed slot like the others.
    if (gWindows) {
        for (id vc in [gWindows copy]) {
            if ([vc isKindOfClass:[UIViewController class]] &&
                ![out containsObject:vc]) {
                LCABWeakWindowRef *ref = [LCABWeakWindowRef new];
                ref.object = vc;
                [gWindowOrder addObject:ref];
                [out addObject:vc];
            }
        }
    }
    return out;
}


static BOOL LCABAnyGuestVisible(void) {
    for (id win in LCABLiveWindows()) {
        UIView *v = [(UIViewController *)win view];
        // v58: direct-launch on iPad can land the guest view at
        // reduced alpha during LC's window animation; 0.5 read
        // that as "LC home" and the home switch hid the button.
        if (v && v.superview && !v.hidden && v.alpha > 0.05) return YES;
    }
    return NO;
}
static BOOL LCABFloatingAllowedHere(void) {
    // Guest fullscreen visible = in-app: always allowed (v55).
    // Otherwise LC home: follows the single home switch.
    return LCABAnyGuestVisible() ? YES : LCABHomeFloatingEnabled();
}

// ---- v21 rootVC / keyWindow fix ----
// LCUtils.launchMultitaskGuestApp builds the new window with
//   rootVC = connectedScenes.anyObject.keyWindow.rootViewController
// and Decorated init does, in this order:
//   [windowHostingView addSubview:self.view];  // under LC's
//                                              // UIHostingController
//   [rootVC addChildViewController:self];
// Adding the view under the hosting controller makes UIKit infer it
// as the parent, so addChild only succeeds when rootVC IS that
// UIHostingController. Our alert window is makeKeyAndVisible'd and
// stayed key after being hidden, so the second launch got our plain
// UIViewController root and init threw "should have parent
// <UIHostingController> but requested parent is <UIViewController>"
// (2026-12-26 04:17, stack: initWindowName -> lcab_init -> LCUtils).
// Fix both ends: give the key window back to LC's main window
// whenever our windows took it, and sanitize rootVC in the init hook.
static BOOL LCABIsOurWindow(UIWindow *w) {
    return w && (w == gFloatingWindow || w == gSwitcherWindow ||
                 w == gAlertWindow);
}
static UIWindow *LCABMainWindow(void) {
    UIView *hosting = LCABGetObj(LCABDock(), @"windowHostingView");
    if ([hosting isKindOfClass:[UIView class]] && hosting.window &&
        !LCABIsOurWindow(hosting.window))
        return hosting.window;
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in [(UIWindowScene *)sc windows])
            if (!LCABIsOurWindow(w) &&
                w.windowLevel == UIWindowLevelNormal &&
                w.rootViewController)
                return w;
    }
    return nil;
}
static void LCABRestoreMainKeyWindow(NSString *reason) {
    UIWindow *mainWin = LCABMainWindow();
    if (!mainWin) return;
    UIWindowScene *scene = mainWin.windowScene;
    UIWindow *key = scene.keyWindow;
    if (key == mainWin) return;
    if (key && !LCABIsOurWindow(key) && !key.hidden) return;
    [mainWin makeKeyWindow];
    LCABLog(@"keyWindow restored to LC main (%@), was %@ level=%.0f hidden=%d",
        reason, key ? NSStringFromClass([key class]) : @"nil",
        key.windowLevel, key.hidden);
}
// v29 switch-flash fix: while any guest app is fullscreen, paint an
// opaque dark backdrop UNDER the guest windows (windowHostingView
// background + main window background). The remote guest layer
// blanks for a frame or two whenever it re-hosts (card-zoom
// handoff, switcher dismiss, foreground return); with a clear
// hosting view that blank frame showed LiveContainer's own home
// screen underneath -- the 切换闪一下LC主页 the user kept seeing,
// and part of the all-black return from background. Dark backdrop
// = blank frames read as a dark app frame, never LC home. Turned
// off again whenever no guest is fullscreen (clear-all, last app
// closed, minimize/go-home, native close) so LC home is untouched.
static void LCABSetGuestBackdrop(BOOL on) {
    UIView *hosting = LCABGetObj(LCABDock(), @"windowHostingView");
    UIWindow *mainWin = LCABMainWindow();
    if (!gBackdropOriginalsStored) {
        gBackdropOriginalsStored = YES;
        if ([hosting isKindOfClass:[UIView class]])
            gHostingOriginalBG = hosting.backgroundColor;
        gMainWindowOriginalBG = mainWin.backgroundColor;
    }
    UIColor *dark = [UIColor colorWithWhite:0.04 alpha:1];
    if ([hosting isKindOfClass:[UIView class]]) {
        UIColor *want = on ? dark : gHostingOriginalBG;
        if (hosting.backgroundColor != want)
            hosting.backgroundColor = want;
    }
    if (mainWin) {
        UIColor *want = on ? dark : gMainWindowOriginalBG;
        if (mainWin.backgroundColor != want)
            mainWin.backgroundColor = want;
    }
}
// The parent a new Decorated window must get: owner of
// windowHostingView. Prefer an existing window's parent (exact),
// else walk the hosting view's responder chain, else main root.
static UIViewController *LCABCorrectRootVC(id passed) {
    UIViewController *passedVC =
        [passed isKindOfClass:[UIViewController class]] ? passed : nil;
    UIView *hosting = LCABGetObj(LCABDock(), @"windowHostingView");
    BOOL bad = !passedVC ||
        [passedVC class] == [UIViewController class] ||
        ![NSStringFromClass([passedVC class]) containsString:@"Hosting"] ||
        LCABIsOurWindow(passedVC.view.window) ||
        ([hosting isKindOfClass:[UIView class]] && hosting.window &&
         passedVC.view.window != hosting.window);
    if (!bad) return passedVC;
    for (id win in LCABLiveWindows()) {
        UIViewController *parent =
            [(UIViewController *)win parentViewController];
        if (parent && [parent class] != [UIViewController class] &&
            !LCABIsOurWindow(parent.view.window)) {
            LCABLog(@"init rootVC corrected %@ -> %@ (existing window parent)",
                passedVC ? NSStringFromClass([passedVC class]) : @"nil",
                NSStringFromClass([parent class]));
            return parent;
        }
    }
    if ([hosting isKindOfClass:[UIView class]]) {
        UIResponder *r = hosting;
        while (r) {
            if ([r isKindOfClass:[UIViewController class]] &&
                [r class] != [UIViewController class]) {
                LCABLog(@"init rootVC corrected %@ -> %@ (hosting owner)",
                    passedVC ? NSStringFromClass([passedVC class]) : @"nil",
                    NSStringFromClass([r class]));
                return (UIViewController *)r;
            }
            r = r.nextResponder;
        }
    }
    UIViewController *mainRoot = LCABMainWindow().rootViewController;
    if (mainRoot) {
        LCABLog(@"init rootVC corrected %@ -> %@ (main window root)",
            passedVC ? NSStringFromClass([passedVC class]) : @"nil",
            NSStringFromClass([mainRoot class]));
        return mainRoot;
    }
    // v91: NEVER return nil -- 2026-12-26 23:42 iPad crash:
    // __NSPlaceholderDictionary insert nil objects[2] inside
    // AppSceneViewController init, reached via Decorated init
    // from launchMultitaskGuestApp. A nil arg (rootVC when no
    // correct parent was found, or dataUUID for an app whose
    // container was never created) lands in LC's settings
    // dictionary and throws. Last resorts, in order: any
    // non-ours window root at any level, then a plain VC
    // (parent-mismatch risk beats a guaranteed nil crash).
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in [(UIWindowScene *)sc windows])
            if (!LCABIsOurWindow(w) && w.rootViewController) {
                LCABLog(@"init rootVC corrected %@ -> %@ (any window root)",
                    passedVC ? NSStringFromClass([passedVC class]) : @"nil",
                    NSStringFromClass([w.rootViewController class]));
                return w.rootViewController;
            }
    }
    if (passedVC) {
        LCABLog(@"init rootVC %@ kept: no correct parent found",
            NSStringFromClass([passedVC class]));
        return passedVC;
    }
    LCABLog(@"init rootVC nil -> plain VC last resort");
    return [[UIViewController alloc] init];
}

static BOOL LCABIsMaximized(id vc) {
    return LCABGetBool(vc, @"isMaximized");
}

static void LCABBringFront(id vc, BOOL minimizeOthers) {
    if (![vc isKindOfClass:[UIViewController class]]) return;
    LCABSetGuestBackdrop(YES); // v29: no LC-home flash under guest
    UIView *view = [(UIViewController *)vc view];
    if (minimizeOthers) {
        for (id other in LCABLiveWindows()) {
            if (other == vc) continue;
            UIView *ov = [(UIViewController *)other view];
            if (!ov.hidden) { ov.hidden = YES; ov.alpha = 1; ov.transform = CGAffineTransformIdentity; }
        }
    }
    // v24: only touch properties that actually differ -- this runs on
    // every switch and every enforce tick, and unconditional
    // alpha/transform/cornerRadius sets invalidate the remote guest
    // scene's rendering (black flash / hitch while switching).
    if (view.hidden) view.hidden = NO;
    if (view.alpha != 1) view.alpha = 1;
    if (!CGAffineTransformIsIdentity(view.transform))
        view.transform = CGAffineTransformIdentity;
    if (view.layer.cornerRadius != 0) view.layer.cornerRadius = 0;
    if (view.superview && view.superview.subviews.lastObject != view)
        [view.superview bringSubviewToFront:view];
    LCABForceCollapsed();
    // The fullscreen target view was just brought to front and would
    // cover the floating button (second-switch disappearance). Always
    // re-assert the button above it, unless switcher/long-press-hide.
    if (gFloatingButton && gFloatingButton.superview && !gSwitcherShown &&
        [NSDate timeIntervalSinceReferenceDate] >= gFloatingHiddenUntil) {
        gFloatingButton.hidden = NO;
        if (gFloatingButton.alpha < 0.5) gFloatingButton.alpha = 0.92;
        [gFloatingButton.superview bringSubviewToFront:gFloatingButton];
    }
}

// v41 floating glyph: three enlarged concentric rings with balanced
// (equal) spacing inside the frosted-glass disc. Outer ring diameter
// is 82% of the button; each inner ring steps in by the same 24% of
// the button diameter (12% radial gap), same stroke width for all
// three, centered. Container is returned so touch/reassert transforms
// keep working on one view; layout again on size changes.
static UIView *LCABMakeTripleRing(CGFloat bs, NSInteger tag) {
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, bs, bs)];
    box.tag = tag;
    box.userInteractionEnabled = NO;
    box.backgroundColor = [UIColor clearColor];
    static const CGFloat fracs[3] = {0.82, 0.58, 0.34};
    for (int i = 0; i < 3; i++) {
        CGFloat d = bs * fracs[i];
        UIView *ring = [[UIView alloc] initWithFrame:CGRectMake(
            (bs - d) / 2, (bs - d) / 2, d, d)];
        ring.tag = 8831 + i;
        ring.userInteractionEnabled = NO;
        ring.backgroundColor = [UIColor clearColor];
        ring.layer.cornerRadius = d / 2;
        ring.layer.borderWidth = MAX(1.8, bs * 0.04);
        ring.layer.borderColor = [[UIColor whiteColor]
            colorWithAlphaComponent:0.75].CGColor;
        [box addSubview:ring];
    }
    return box;
}
static void LCABLayoutTripleRing(UIView *box, CGFloat bs) {
    if (!box) return;
    box.frame = CGRectMake(0, 0, bs, bs);
    static const CGFloat fracs[3] = {0.82, 0.58, 0.34};
    for (int i = 0; i < 3; i++) {
        CGFloat d = bs * fracs[i];
        UIView *ring = [box viewWithTag:8831 + i];
        ring.frame = CGRectMake((bs - d) / 2, (bs - d) / 2, d, d);
        ring.layer.cornerRadius = d / 2;
        ring.layer.borderWidth = MAX(1.8, bs * 0.04);
    }
}

#pragma mark - Gesture helper (one per window)

@interface LCABHelper : NSObject <UIGestureRecognizerDelegate, UIScrollViewDelegate>
@property (nonatomic, weak) UIViewController *vc;
@property (nonatomic, assign) BOOL switcherShown;
@property (nonatomic, strong) UIView *overlay;
@property (nonatomic, assign) CGPoint dragStartCenter;
@property (nonatomic, strong) NSArray *pickerApps;
@property (nonatomic, strong) NSMutableArray *cards;
@property (nonatomic, strong) NSMutableArray *previewRecords; // live-preview restore info
@property (nonatomic, strong) NSTimer *memoryTimer; // v49 1s memory refresh
@property (nonatomic, strong) UIView *memorySummaryBox;
@property (nonatomic, strong) UILabel *memorySummaryLabel;
@property (nonatomic, strong) UILabel *memoryWarningLabel;
@property (nonatomic, assign) BOOL memoryModeLogged;
- (void)showSwitcher;
- (void)plusCardTapped;
- (void)dismissSwitcher;
- (NSArray *)scanInstalledApps;
- (UIImage *)iconForAppName:(NSString *)name relativePath:(NSString *)rel;
- (void)cardCloseTapped:(UIButton *)btn;
- (void)cardLongPressed:(UILongPressGestureRecognizer *)lp;
- (void)floatingLongPressed:(UILongPressGestureRecognizer *)gr;
- (void)floatingTouchDown:(UIButton *)btn;
- (void)floatingTouchReleased:(UIButton *)btn;
- (void)animateFloatingTouchPressed:(BOOL)pressed;
- (void)orientationChanged;
- (void)reassertFloatingButton;
- (void)forceFloatingButtonOnTopAfterLaunchCover;
- (void)applyFloatingButtonSize:(CGFloat)bs;
- (void)restoreGuestSceneDelegateForWindow:(id)win;
- (void)showSettings;
- (void)closeSettings;
- (BOOL)attachLivePreviewOfWindow:(id)vc intoCard:(UIView *)card size:(CGSize)size;
- (void)restoreLivePreviews;
- (void)discardPreviewForWindow:(id)vc;
- (void)closeWindowAndReturnToRecent:(id)win;
- (void)applyFullscreen;
- (void)appDidEnterBackground:(NSNotification *)note;
- (void)appWillEnterForeground:(NSNotification *)note;
- (void)nudgeGuestSceneForWindow:(id)win;
- (BOOL)geometryIsFullscreenForWindow:(id)win;
- (void)forceFullscreenGeometryForWindow:(id)win reason:(NSString *)reason;
- (void)clearAllPressed:(UIButton *)btn;
- (void)clearAllReleased:(UIButton *)btn;
- (BOOL)sweepDeadWindows:(NSString *)reason;
- (void)startDeadWindowSweeper;
- (void)scheduleSweeperTick;
- (void)handleDeadWindow:(id)win;
- (void)cleanupDeadWindow:(id)win;
- (void)settleAfterWindowRemoval:(BOOL)wasSwitcher removed:(id)removed;
- (void)dismissSwitcherMasked:(BOOL)masked;
- (void)dismissSwitcherFromBackgroundTap;
- (void)refreshMemoryLabels;
- (void)stopMemoryTimer;
- (void)applyOrientationForWindow:(id)win landscape:(BOOL)landscape;
- (NSUInteger)showLaunchCoverForName:(NSString *)name icon:(UIImage *)icon;
- (void)hideLaunchCoverGen:(NSUInteger)gen reason:(NSString *)reason;
- (void)waitLaunchCoverGen:(NSUInteger)gen uuid:(NSString *)uuid
                      name:(NSString *)name started:(NSTimeInterval)started;
@end

@implementation LCABHelper

+ (instancetype)sharedHelper {
    if (!gHelper) gHelper = [LCABHelper new];
    return gHelper;
}

// v28/v34 edge-tuck helpers. The button stays wherever the user
// drops it (no forced snap to an edge on pan end). Edge-hide is
// opt-in by placement: only if the user deliberately left it next
// to the left/right edge (button edge within ~24pt of the safe
// edge) does it slide half off after the configured idle seconds
// (settings can also turn it off / change the delay). Untucking
// returns it to the exact pre-tuck spot the user chose.
- (CGFloat)floatingFullCenterXInHost:(UIView *)host {
    CGFloat half = LCABFloatSize() / 2;
    UIEdgeInsets ins = host.safeAreaInsets;
    return gFloatingButton.center.x < host.bounds.size.width / 2
        ? ins.left + half + 8
        : host.bounds.size.width - ins.right - half - 8;
}
- (BOOL)floatingNearSideEdgeInHost:(UIView *)host center:(CGPoint)c {
    if (!host) return NO;
    CGFloat half = LCABFloatSize() / 2;
    UIEdgeInsets ins = host.safeAreaInsets;
    CGFloat leftGap = (c.x - half) - ins.left;
    CGFloat rightGap = (host.bounds.size.width - ins.right) - (c.x + half);
    return leftGap <= 24 || rightGap <= 24;
}
- (void)untuckFloatingAnimated:(BOOL)animated {
    if (!gFloatingTucked || !gFloatingButton) return;
    gFloatingTucked = NO;
    UIView *host = gFloatingButton.superview;
    if (!host) return;
    CGPoint c = gFloatingPreTuckValid ? gFloatingPreTuckCenter
                                      : gFloatingButton.center;
    if (!gFloatingPreTuckValid)
        c.x = [self floatingFullCenterXInHost:host];
    c = [self clampedFloatingCenter:c inHost:host];
    if (animated)
        [UIView animateWithDuration:0.28 delay:0
            usingSpringWithDamping:0.85 initialSpringVelocity:0.4
            options:UIViewAnimationOptionAllowUserInteraction
            animations:^{ gFloatingButton.center = c;
                          gFloatingButton.alpha = 0.95; }
            completion:nil];
    else { gFloatingButton.center = c; gFloatingButton.alpha = 0.95; }
}
- (void)scheduleFloatingFade {
    NSTimeInterval tuckDelay = LCABFloatTuckDelay();
    BOOL fade = LCABFloatFadeEnabled();
    if (tuckDelay < 0 && !fade) {
        if (gFloatingButton && !gFloatingButton.hidden)
            gFloatingButton.alpha = 0.95;
        return;
    }
    NSUInteger gen = ++gFloatingFadeGen;
    if (fade) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(2.5 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            if (gen != gFloatingFadeGen || !gFloatingButton ||
                gFloatingButton.hidden || gSwitcherShown ||
                gSettingsShown || gFloatingTucked) return;
            [UIView animateWithDuration:0.38 delay:0
                options:UIViewAnimationOptionAllowUserInteraction
                animations:^{ gFloatingButton.alpha = 0.55; }
                completion:nil];
        });
    }
    if (tuckDelay < 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(tuckDelay * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
        if (gen != gFloatingFadeGen || !gFloatingButton ||
            gFloatingButton.hidden || gSwitcherShown ||
            gSettingsShown || gFloatingTucked) return;
        UIView *host = gFloatingButton.superview;
        if (!host) return;
        CGPoint c = gFloatingButton.center;
        // Only edge-placed buttons tuck. Left in the middle of the
        // screen it stays put -- no forced snap, ever.
        if (![self floatingNearSideEdgeInHost:host center:c]) return;
        gFloatingPreTuckCenter = c;
        gFloatingPreTuckValid = YES;
        CGFloat half = LCABFloatSize() / 2;
        BOOL left = c.x < host.bounds.size.width / 2;
        c.x = left ? host.safeAreaInsets.left - half * 0.1
                   : host.bounds.size.width -
                         host.safeAreaInsets.right + half * 0.1;
        gFloatingTucked = YES;
        CGFloat targetAlpha = fade ? 0.55 : 0.92;
        [UIView animateWithDuration:0.38 delay:0
            usingSpringWithDamping:0.88 initialSpringVelocity:0.3
            options:UIViewAnimationOptionAllowUserInteraction
            animations:^{ gFloatingButton.center = c;
                          gFloatingButton.alpha = targetAlpha; }
            completion:nil];
    });
}

- (CGPoint)clampedFloatingCenter:(CGPoint)c inHost:(UIView *)host {
    CGFloat half = LCABFloatSize() / 2;
    UIEdgeInsets ins = host.safeAreaInsets;
    CGFloat minX = ins.left + half + 6, maxX = host.bounds.size.width - ins.right - half - 6;
    CGFloat minY = ins.top + half + 6, maxY = host.bounds.size.height - ins.bottom - half - 6;
    if (maxX < minX) maxX = minX;
    if (maxY < minY) maxY = minY;
    return CGPointMake(MIN(MAX(c.x, minX), maxX), MIN(MAX(c.y, minY), maxY));
}

// v34: single resize path for install + settings slider. Keeps the
// chosen center (clamped on screen; tucked buttons stay tucked at
// their edge with the new radius), cards/glass follow the size.
- (void)applyFloatingButtonSize:(CGFloat)bs {
    if (!gFloatingButton) return;
    bs = MIN(MAX(bs, 36), 80);
    if (fabs(gFloatingButton.bounds.size.width - bs) <= 0.5) return;
    CGPoint c = gFloatingButton.center;
    gFloatingButton.bounds = CGRectMake(0, 0, bs, bs);
    gFloatingButton.center = c;
    gFloatingButton.layer.cornerRadius = bs / 2;
    gFloatingButton.layer.shadowPath =
        [UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(0, 0, bs, bs)].CGPath;
    UIView *glass = [gFloatingButton viewWithTag:8806];
    glass.frame = CGRectMake(0, 0, bs, bs);
    glass.layer.cornerRadius = bs / 2;
    UIView *bright = [gFloatingButton viewWithTag:8810];
    bright.frame = CGRectMake(0, 0, bs, bs);
    bright.layer.cornerRadius = bs / 2;
    // v41 triple-ring glyph: three enlarged concentric rings,
    // balanced spacing, inside the frosted disc.
    LCABLayoutTripleRing([gFloatingButton viewWithTag:8807], bs);
    UIView *host = gFloatingButton.superview;
    if (host) {
        if (gFloatingPreTuckValid)
            gFloatingPreTuckCenter =
                [self clampedFloatingCenter:gFloatingPreTuckCenter inHost:host];
        if (gFloatingTucked) {
            CGPoint tc = gFloatingButton.center;
            CGFloat half = bs / 2;
            BOOL left = tc.x < host.bounds.size.width / 2;
            tc.x = left ? host.safeAreaInsets.left - half * 0.1
                        : host.bounds.size.width -
                              host.safeAreaInsets.right + half * 0.1;
            gFloatingButton.center = tc;
        } else {
            gFloatingButton.center =
                [self clampedFloatingCenter:c inHost:host];
        }
    }
}

// v53: also called on LC home (constructor retries, foreground,
// sweeper ensure) so the button is there before any app opens,
// subject to the home/in-app visibility switches.
- (void)install {
    // Floating button is owned by the immortal shared helper so its
    // target can never be a deallocated per-window helper.
    LCABHelper *shared = [LCABHelper sharedHelper];
    if (self != shared) {
        if (self.vc) shared.vc = self.vc;
        [shared install];
        return;
    }
    // Host in the window, not the window-view's superview: switching
    // apps brings a fullscreen view to front inside that superview and
    // covered the button; the window level stays above every app view.
    // Always the scene keyWindow (v11): a newly opened app can land in
    // a different window/hosting view than the first, leaving the
    // button behind/under it. Reparent to keyWindow and front it.
    // Own passthrough window above everything (v12): hosting the
    // button in the keyWindow let a newly opened app's window (added
    // to LC's windowHostingView, then maximized/fronted by LC and by
    // us) bury it -- second multi-open lost the button entirely.
    UIView *host = nil;
    // v58 direct-launch fix: iPad can have several scenes and the
    // first keyWindow scene may be the LC-home scene while the
    // directly-opened guest lives in the foreground scene, so the
    // button was installed where nobody could see it. Prefer the
    // scene hosting a visible guest, then a foreground-active
    // scene, then any keyWindow scene.
    UIWindowScene *scene = nil;
    for (id win in LCABLiveWindows()) {
        UIView *gv = [(UIViewController *)win view];
        if (gv && gv.superview && !gv.hidden && gv.window &&
            !LCABIsOurWindow(gv.window)) {
            scene = gv.window.windowScene;
            break;
        }
    }
    if (!scene) {
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)sc;
            if (ws.activationState == UISceneActivationStateForegroundActive &&
                ws.keyWindow && !LCABIsOurWindow(ws.keyWindow)) {
                scene = ws; break;
            }
            if (!scene && ws.keyWindow) scene = ws;
        }
    }
    if (scene) {
        if (!gFloatingWindow || gFloatingWindow.windowScene != scene) {
            gFloatingWindow = [[LCABPassthroughWindow alloc] initWithWindowScene:scene];
            gFloatingWindow.backgroundColor = [UIColor clearColor];
            UIViewController *root = [UIViewController new];
            root.view.backgroundColor = [UIColor clearColor];
            gFloatingWindow.rootViewController = root;
        }
        gFloatingWindow.windowLevel = UIWindowLevelAlert + 15;
        // v58: scene coordinate space, not keyWindow.bounds --
        // on iPad keyWindow can be a guest window whose bounds
        // are wider than the visible scene, shifting every
        // centred element right.
        gFloatingWindow.frame = scene.coordinateSpace.bounds;
        gFloatingWindow.rootViewController.view.frame =
            gFloatingWindow.bounds;
        gFloatingWindow.hidden = NO;
        // Self-heal (v18): a leftover fullscreen switcher window must
        // never cover the button. Picker-launch and crash-cleanup
        // paths removed the overlay but left gSwitcherWindow visible;
        // it then intercepted touches over the whole screen and the
        // floating button looked dead. Switcher not shown => hide it.
        if (!gSwitcherShown && !gSwitcherFading && !gLaunchCoverView && gSwitcherWindow && !gSwitcherWindow.hidden) {
            LCABLog(@"healing leftover switcher window (level %.0f)",
                    gSwitcherWindow.windowLevel);
            gSwitcherWindow.hidden = YES;
        }
        host = gFloatingWindow.rootViewController.view;
    }
    if (!host) host = self.vc.view.window ?: self.vc.view.superview
        ?: gFloatingButton.superview;
    if (!host) return;
    BOOL isNew = NO;
    if (!gFloatingButton) {
        isNew = YES;
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        CGFloat bs = LCABFloatSize();
        b.frame = CGRectMake(0, 0, bs, bs);
        // v41 design: semi-transparent frosted-glass circle
        // with three enlarged, evenly spaced concentric rings
        // inside. NO glow/light effects:
        // no specular highlight, no brighten-on-touch, no ripple.
        // Touch only enlarges a bit.
        b.backgroundColor = [UIColor clearColor];
        b.layer.cornerRadius = bs / 2;
        b.layer.borderWidth = 0;
        b.layer.shadowOpacity = 0; // v42: no shadow/light effect
        b.layer.shadowPath = [UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(0, 0, bs, bs)].CGPath;
        UIVisualEffectView *glass = LCABGlassView(
            CGRectMake(0, 0, bs, bs), bs / 2,
            [[UIColor blackColor] colorWithAlphaComponent:0.16]);
        glass.tag = 8806;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                 UIViewAutoresizingFlexibleHeight;
        [b insertSubview:glass atIndex:0];
        // Former brighten layer (tag kept for resize code): stays
        // fully transparent -- no light effect on touch.
        UIView *bright = [[UIView alloc] initWithFrame:
            CGRectMake(0, 0, bs, bs)];
        bright.tag = 8810;
        bright.userInteractionEnabled = NO;
        bright.backgroundColor = [UIColor whiteColor];
        bright.alpha = 0;
        bright.layer.cornerRadius = bs / 2;
        bright.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                  UIViewAutoresizingFlexibleHeight;
        [b addSubview:bright];
        // Triple-ring glyph, container tag 8807, laid out again
        // on size changes in applyFloatingButtonSize:. Soft white
        // rings, no glow.
        [b addSubview:LCABMakeTripleRing(bs, 8807)];
        b.tintColor = [UIColor whiteColor];
        b.accessibilityLabel = @"多任务";
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(floatingPanned:)];
        pan.maximumNumberOfTouches = 1;
        [b addGestureRecognizer:pan];
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(floatingLongPressed:)];
        lp.minimumPressDuration = 0.5;
        [b addGestureRecognizer:lp];
        // v32 touch effect (user request):
        // press = enlarge a bit (no light effect), release =
        // springy bounce back. Registered before floatingTapped
        // so the bounce starts even as the switcher opens.
        [b addTarget:self action:@selector(floatingTouchDown:)
            forControlEvents:UIControlEventTouchDown];
        [b addTarget:self action:@selector(floatingTouchReleased:)
            forControlEvents:UIControlEventTouchUpInside |
                             UIControlEventTouchUpOutside |
                             UIControlEventTouchCancel];
        [b addTarget:self action:@selector(floatingTapped)
            forControlEvents:UIControlEventTouchUpInside];
        gFloatingButton = b;
    }
    [self applyFloatingButtonSize:LCABFloatSize()];
    if (gFloatingButton.superview != host) {
        // Preserve on-screen position across reparenting.
        CGPoint oldCenter = gFloatingButton.superview
            ? [gFloatingButton.superview convertPoint:gFloatingButton.center toView:host]
            : CGPointZero;
        [host addSubview:gFloatingButton];
        CGPoint c = oldCenter;
        if (c.x <= 0 || c.y <= 0) {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            CGFloat fx = [ud floatForKey:@"LCABFloatXFraction"];
            CGFloat fy = [ud floatForKey:@"LCABFloatYFraction"];
            c = (fx > 0 && fy > 0)
                ? CGPointMake(host.bounds.size.width * fx, host.bounds.size.height * fy)
                : CGPointMake(host.bounds.size.width - 43, host.bounds.size.height * 0.62);
        }
        gFloatingButton.center = [self clampedFloatingCenter:c inHost:host];
        gFloatingButton.alpha = 0.92;
        [self scheduleFloatingFade];
    } else if (isNew) {
        [self scheduleFloatingFade];
    }
    // v58: a centre saved in another orientation/scene can sit
    // fully off-host after a direct launch; clamp it back in
    // (tucked half-off-edge positions are inside this margin).
    if (gFloatingButton.superview == host) {
        CGFloat bs2 = gFloatingButton.bounds.size.width;
        CGPoint cc = gFloatingButton.center;
        if (cc.x < -bs2 * 0.4 || cc.y < -bs2 * 0.4 ||
            cc.x > host.bounds.size.width + bs2 * 0.4 ||
            cc.y > host.bounds.size.height + bs2 * 0.4)
            gFloatingButton.center =
                [self clampedFloatingCenter:cc inHost:host];
    }
    gFloatingButton.userInteractionEnabled = YES;
    gFloatingButton.layer.borderWidth = 0;
    for (UIGestureRecognizer *gr in gFloatingButton.gestureRecognizers)
        gr.enabled = YES;
    // v90: iPad switcher keeps the floating ball visible
    // (tap = new-window picker); picker/settings still hide it.
    gFloatingButton.hidden =
        (gSwitcherShown &&
         !(LCABIsPad() && self.overlay.tag == 9771)) ||
        gSettingsShown ||
        !LCABFloatingAllowedHere() ||
        [NSDate timeIntervalSinceReferenceDate] < gFloatingHiddenUntil;
    if (!gFloatingButton.hidden) [host bringSubviewToFront:gFloatingButton];
}

- (void)bringStripsFront {
    [self install];
}

// After any app switch: button back on top, bright, fade rescheduled.
- (void)reassertFloatingButton {
    LCABHelper *shared = [LCABHelper sharedHelper];
    if (self != shared) { [shared reassertFloatingButton]; return; }
    if (!LCABFloatingAllowedHere()) {
        gFloatingButton.hidden = YES;
        return;
    }
    [self install];
    if (gFloatingButton && !gSwitcherShown &&
        [NSDate timeIntervalSinceReferenceDate] >= gFloatingHiddenUntil) {
        gFloatingButton.hidden = NO;
        [self untuckFloatingAnimated:NO];
        gFloatingButton.alpha = 0.95;
        gFloatingButton.transform = CGAffineTransformIdentity;
        [gFloatingButton viewWithTag:8807].transform =
            CGAffineTransformIdentity;
        gFloatingButton.layer.shadowOpacity = 0;
        [gFloatingButton viewWithTag:8810].alpha = 0;
        [gFloatingButton.superview bringSubviewToFront:gFloatingButton];
        [self scheduleFloatingFade];
    }
}

// v84: first-app launch entered the app but the floating ball
// was gone (user 07:23, NOT a crash). One reassert in the cover
// fade completion was not enough: LC maximises/fronts the guest
// and can switch scene/key window AFTER that, burying or
// stranding the button in the old scene, and the sweeper only
// healed hidden/detached buttons. Force it back on top of the
// guest scene, untucked, opaque, centre clamped on screen.
// Only when a guest is actually visible (in-app floating is
// forced on); on LC home the home switch still rules.
- (void)forceFloatingButtonOnTopAfterLaunchCover {
    LCABHelper *shared = [LCABHelper sharedHelper];
    if (self != shared) { [shared forceFloatingButtonOnTopAfterLaunchCover]; return; }
    if (gSwitcherShown || gSettingsShown || gLaunchCoverView) return;
    if (!LCABAnyGuestVisible()) { [self reassertFloatingButton]; return; }
    gFloatingHiddenUntil = 0;
    [self untuckFloatingAnimated:NO];
    gFloatingTucked = NO;
    [self install]; // reparents to guest scene, level Alert+15
    if (gFloatingWindow) {
        gFloatingWindow.windowLevel = UIWindowLevelAlert + 15;
        gFloatingWindow.hidden = NO;
    }
    if (gFloatingButton) {
        UIView *host = gFloatingButton.superview;
        if (host) gFloatingButton.center =
            [self clampedFloatingCenter:gFloatingButton.center inHost:host];
        gFloatingButton.hidden = NO;
        gFloatingButton.alpha = 0.95;
        gFloatingButton.transform = CGAffineTransformIdentity;
        gFloatingButton.userInteractionEnabled = YES;
        [host bringSubviewToFront:gFloatingButton];
        [self scheduleFloatingFade];
    }
    LCABLog(@"floating forced on top after launch cover btnHidden=%d "
            @"alpha=%.2f center=%.0f,%.0f winHidden=%d level=%.0f",
        gFloatingButton ? gFloatingButton.hidden : -1,
        gFloatingButton ? gFloatingButton.alpha : 0,
        gFloatingButton.center.x, gFloatingButton.center.y,
        gFloatingWindow ? gFloatingWindow.hidden : -1,
        gFloatingWindow ? gFloatingWindow.windowLevel : 0);
}

// v33/v41 touch effect for the frosted circle. Pressed: whole
// disc springs a little larger to 1.12 (user: touch = enlarge a
// bit, not shrink), ring grows with it. No brighten, no
// ripple, no shadow glow. Released: springs back with a soft
// overshoot bounce, like AssistiveTouch. Transform-only, so it
// never fights tuck/untuck (center+alpha) or the pan drag (pan
// began re-targets scale to 1.08, pan end back to identity).
- (void)animateFloatingTouchPressed:(BOOL)pressed {
    UIButton *b = gFloatingButton;
    if (!b) return;
    UIView *bright = [b viewWithTag:8810];
    UIView *ringView = [b viewWithTag:8807];
    [UIView animateWithDuration:pressed ? 0.18 : 0.42 delay:0
        usingSpringWithDamping:pressed ? 0.72 : 0.52
        initialSpringVelocity:pressed ? 0.6 : 0.9
        options:UIViewAnimationOptionAllowUserInteraction |
                UIViewAnimationOptionBeginFromCurrentState
        animations:^{
            b.transform = pressed
                ? CGAffineTransformMakeScale(1.12, 1.12)
                : CGAffineTransformIdentity;
            b.alpha = pressed ? 1.0 : 0.95;
            bright.alpha = 0;
            ringView.transform = pressed
                ? CGAffineTransformMakeScale(1.08, 1.08)
                : CGAffineTransformIdentity;
            b.layer.shadowOpacity = 0;
        } completion:nil];
}
- (void)floatingTouchDown:(UIButton *)btn {
    gFloatingFadeGen++; // don't tuck/fade mid-press
    [self animateFloatingTouchPressed:YES];
}
- (void)floatingTouchReleased:(UIButton *)btn {
    [self animateFloatingTouchPressed:NO];
    [self scheduleFloatingFade];
}

- (void)floatingTapped {
    // Suppress the tap that fires right after a drag ends.
    if (gFloatingDragMoved &&
        [NSDate timeIntervalSinceReferenceDate] - gFloatingDragEndedAt < 0.3) return;
    if (gSwitcherShown && (!self.overlay || !gSwitcherWindow ||
                           gSwitcherWindow.hidden)) {
        // Flag stuck with no switcher on screen: tap used to do
        // nothing forever (button looked dead). Heal and proceed.
        LCABLog(@"healing stuck switcherShown flag on tap");
        self.switcherShown = NO; gSwitcherShown = NO;
        gSwitcherWindow.hidden = YES;
    }
    if (gSwitcherShown) {
        // v90 iPad: no plus ball in the switcher; the floating
        // ball stays visible there and tapping it opens the
        // new-window picker. Phone switcher unchanged (ball
        // hidden, tap is a no-op). Picker overlay tag != 9771,
        // so a tap while the picker is up does nothing.
        if (LCABIsPad() && self.overlay.tag == 9771 &&
            [NSDate timeIntervalSinceReferenceDate] -
                gFloatingLongPressedAt >= 0.6) {
            LCABLog(@"floating tapped in pad switcher: picker");
            gFloatingButton.hidden = YES;
            @try { [self plusCardTapped]; }
            @catch (NSException *e) {
                LCABLog(@"pad switcher picker failed: %@", e);
                [self dismissSwitcher];
            }
        }
        return;
    }
    if ([NSDate timeIntervalSinceReferenceDate] - gFloatingLongPressedAt < 0.6) return;
    LCABLog(@"floating tapped windows=%lu",
            (unsigned long)LCABLiveWindows().count);
    gFloatingFadeGen++;
    gFloatingButton.alpha = 0.92;
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];
    // Open from the currently visible app if there is one.
    for (id win in LCABLiveWindows()) {
        UIView *v = [(UIViewController *)win view];
        if (v && !v.hidden && v.alpha > 0.5) { self.vc = win; break; }
    }
    if (LCABLiveWindows().count == 0) {
        // v53 home tap with no tasks: straight to the new-window
        // picker (plusCardTapped builds its own switcher-window
        // host when there is no switcher overlay yet).
        LCABLog(@"floating tapped on home, no tasks: picker");
        @try { [self plusCardTapped]; }
        @catch (NSException *e) {
            LCABLog(@"home picker failed: %@", e);
            [self.overlay removeFromSuperview];
            self.overlay = nil; self.cards = nil;
            self.switcherShown = NO; gSwitcherShown = NO;
            gSwitcherWindow.hidden = YES;
            [self reassertFloatingButton];
        }
        return;
    }
    if (!self.vc) self.vc = LCABLiveWindows().lastObject;
    // v37: dead residual? Restart/clean it instead of opening a
    // switcher full of black cards.
    if ([self sweepDeadWindows:@"floating tap"]) return;
    @try { [self showSwitcher]; }
    @catch (NSException *e) {
        LCABLog(@"showSwitcher failed: %@", e);
        [self restoreLivePreviews];
        [self.overlay removeFromSuperview];
        self.overlay = nil; self.cards = nil;         self.switcherShown = NO; gSwitcherShown = NO;
        gSwitcherWindow.hidden = YES;
        [self reassertFloatingButton];
    }
}

// Long-press the floating button to hide it for a clean screen;
// it comes back on its own after 20 seconds.
- (void)floatingLongPressed:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;
    gFloatingLongPressedAt = [NSDate timeIntervalSinceReferenceDate];
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];
    // v32: long-press pulse -- quick swell, then settle back
    // while the settings panel opens.
    [UIView animateWithDuration:0.16 delay:0
        usingSpringWithDamping:0.6 initialSpringVelocity:0.8
        options:UIViewAnimationOptionAllowUserInteraction |
                UIViewAnimationOptionBeginFromCurrentState
        animations:^{
            gFloatingButton.transform =
                CGAffineTransformMakeScale(1.14, 1.14);
        } completion:^(__unused BOOL finished) {
            [self animateFloatingTouchPressed:NO];
        }];
    [self showSettings];
}

#pragma mark Settings menu

// Settings panel lives in the floating passthrough window (hitTest
// opens up while gSettingsShown). Long-press the floating button or
// tap the gear in the switcher. Everything here is real: button
// size/fade and card size apply immediately and persist; the log
// viewer reads the recorded launch log.
- (UILabel *)settingsLabel:(NSString *)text frame:(CGRect)f
                      size:(CGFloat)size bold:(BOOL)bold {
    UILabel *l = [[UILabel alloc] initWithFrame:f];
    l.text = text;
    l.textColor = [UIColor whiteColor];
    l.font = bold ? [UIFont systemFontOfSize:size weight:UIFontWeightBold]
                  : [UIFont systemFontOfSize:size];
    return l;
}
// v47: switches rendered as a white blob / invisible on the dark
// panel (no colors were set, iOS 27 glass switch inherits the
// window tint). Pin every state explicitly: on = green track +
// white thumb, off = dark-gray pill track + light thumb, so the
// knob position is readable at a glance. No glow/highlight.
- (void)styleSettingsSwitch:(UISwitch *)sw {
    sw.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    sw.onTintColor = [UIColor colorWithRed:0.16 green:0.72 blue:0.32 alpha:1];
    sw.thumbTintColor = [UIColor whiteColor];
    sw.tintColor = [UIColor colorWithWhite:0.35 alpha:1];
    sw.backgroundColor = [UIColor colorWithWhite:0.28 alpha:1];
    sw.layer.cornerRadius = 16;
    sw.layer.borderWidth = 0.5;
    sw.layer.borderColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.22].CGColor;
    sw.clipsToBounds = YES;
}
- (UIButton *)settingsButton:(NSString *)title frame:(CGRect)f
                      action:(SEL)action danger:(BOOL)danger {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = f;
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:16];
    [b setTitleColor:danger ? [UIColor systemRedColor] : [UIColor whiteColor]
            forState:UIControlStateNormal];
    b.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
    b.layer.cornerRadius = 12;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (void)showSettings {
    LCABHelper *shared = [LCABHelper sharedHelper];
    if (self != shared) { [shared showSettings]; return; }
    if (gSettingsShown) return;
    [self install]; // ensures floating window exists
    UIView *host = gFloatingWindow.rootViewController.view;
    if (!host) return;
    gSettingsShown = YES;
    // v27: remember whether we opened over the switcher (gear tap).
    // The settings panel lives in the floating window (Alert+15),
    // already ABOVE the switcher window (Alert+5), so it can float
    // over the cards; closing it must return to the switcher, not
    // dump the user into a single app.
    gSettingsFromSwitcher = gSwitcherShown;
    gSettingsSwitcherDirty = NO;
    gFloatingButton.hidden = YES;
    LCABLog(@"settings opened fromSwitcher=%d",
        gSettingsFromSwitcher);
    UIView *dim = [[UIView alloc] initWithFrame:host.bounds];
    dim.tag = 8801;
    dim.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                           UIViewAutoresizingFlexibleHeight;
    [host addSubview:dim];
    // v49: panel centered + width-capped on iPad (420), phone 360.
    BOOL padPanel = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad ||
        MIN(host.bounds.size.width, host.bounds.size.height) >= 600;
    CGFloat W = MIN(host.bounds.size.width - 32, padPanel ? 420 : 360);
    CGFloat H = MIN(host.bounds.size.height - 80, 680);
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(
        (host.bounds.size.width - W) / 2, (host.bounds.size.height - H) / 2, W, H)];
    panel.backgroundColor = [UIColor colorWithWhite:0.11 alpha:1];
    panel.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    panel.clipsToBounds = YES;
    panel.layer.cornerRadius = 24;
    panel.layer.borderWidth = 0.5;
    panel.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.18].CGColor;
    [dim addSubview:panel];
    [panel addSubview:[self settingsLabel:@"多任务设置"
        frame:CGRectMake(20, 16, W - 80, 30) size:20 bold:YES]];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
           forState:UIControlStateNormal];
    close.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.7];
    close.frame = CGRectMake(W - 52, 12, 40, 40);
    [close addTarget:self action:@selector(closeSettings)
        forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:close];
    UIScrollView *scroll = [[UIScrollView alloc]
        initWithFrame:CGRectMake(0, 56, W, H - 56)];
    [panel addSubview:scroll];
    CGFloat y = 6, x = 20, cw = W - 40;
    [scroll addSubview:[self settingsLabel:@"悬浮按钮大小"
        frame:CGRectMake(x, y, cw - 70, 22) size:15 bold:NO]];
    CGFloat bs = LCABFloatSize();
    UILabel *sizeVal = [self settingsLabel:
        [NSString stringWithFormat:@"%.0f pt", bs]
        frame:CGRectMake(x + cw - 70, y, 70, 22) size:15 bold:NO];
    sizeVal.tag = 8824;
    sizeVal.textAlignment = NSTextAlignmentRight;
    sizeVal.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.7];
    [scroll addSubview:sizeVal];
    y += 28;
    // v34/v41: continuous size slider (36-80pt) with a live preview
    // of the frosted triple-ring disc on the right; the real
    // button resizes as you drag.
    UISlider *sizeSlider = [[UISlider alloc]
        initWithFrame:CGRectMake(x, y + 22, cw - 104, 34)];
    sizeSlider.minimumValue = 36;
    sizeSlider.maximumValue = 80;
    sizeSlider.value = bs;
    sizeSlider.minimumTrackTintColor = [UIColor systemBlueColor];
    sizeSlider.maximumTrackTintColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.25];
    [sizeSlider addTarget:self action:@selector(settingsSizeSliderChanged:)
        forControlEvents:UIControlEventValueChanged];
    [sizeSlider addTarget:self action:@selector(settingsSizeSliderEnded:)
        forControlEvents:UIControlEventTouchUpInside |
                         UIControlEventTouchUpOutside |
                         UIControlEventTouchCancel];
    [scroll addSubview:sizeSlider];
    UIView *previewBox = [[UIView alloc]
        initWithFrame:CGRectMake(x + cw - 88, y, 88, 80)];
    previewBox.userInteractionEnabled = NO;
    [scroll addSubview:previewBox];
    UIView *disc = [[UIView alloc] initWithFrame:
        CGRectMake((88 - bs) / 2, (80 - bs) / 2, bs, bs)];
    disc.tag = 8820;
    disc.backgroundColor = [[UIColor whiteColor]
        colorWithAlphaComponent:0.12];
    disc.layer.cornerRadius = bs / 2;
    disc.layer.borderWidth = 0.7;
    disc.layer.borderColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.12].CGColor;
    [previewBox addSubview:disc];
    [disc addSubview:LCABMakeTripleRing(bs, 8821)];
    UILabel *sizeMin = [self settingsLabel:@"小"
        frame:CGRectMake(x, y + 56, 30, 18) size:12 bold:NO];
    sizeMin.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    [scroll addSubview:sizeMin];
    UILabel *sizeMax = [self settingsLabel:@"大"
        frame:CGRectMake(x + cw - 134, y + 56, 30, 18) size:12 bold:NO];
    sizeMax.textAlignment = NSTextAlignmentRight;
    sizeMax.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    [scroll addSubview:sizeMax];
    y += 88;
    [scroll addSubview:[self settingsLabel:@"自动变淡"
        frame:CGRectMake(x, y + 4, cw - 70, 24) size:15 bold:NO]];
    UISwitch *fadeSw = [[UISwitch alloc]
        initWithFrame:CGRectMake(W - x - 52, y, 52, 32)];
    [self styleSettingsSwitch:fadeSw];
    fadeSw.on = LCABFloatFadeEnabled();
    [fadeSw addTarget:self action:@selector(settingsFadeChanged:)
        forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:fadeSw];
    y += 48;
    // v55: the only floating switch. In-app floating is forced
    // on, so this one may be turned off freely -- open any app,
    // long-press the button, and settings can turn it back on.
    [scroll addSubview:[self settingsLabel:@"LC主页悬浮窗"
        frame:CGRectMake(x, y + 4, cw - 70, 24) size:15 bold:NO]];
    UISwitch *homeSw = [[UISwitch alloc]
        initWithFrame:CGRectMake(W - x - 52, y, 52, 32)];
    [self styleSettingsSwitch:homeSw];
    homeSw.on = LCABHomeFloatingEnabled();
    [homeSw addTarget:self action:@selector(settingsHomeFloatingChanged:)
        forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:homeSw];
    y += 40;
    UILabel *floatHint = [self settingsLabel:
        @"主页点悬浮：有任务进多任务，没任务选应用新开。\n"
        @"应用内悬浮窗强制开启；主页关掉后，开应用长按悬浮即可进设置改回。"
        frame:CGRectMake(x, y, cw, 36) size:12 bold:NO];
    floatHint.numberOfLines = 2;
    floatHint.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    [scroll addSubview:floatHint];
    y += 48;
    [scroll addSubview:[self settingsLabel:@"贴边隐藏（放边上才隐藏，秒）"
        frame:CGRectMake(x, y, cw, 22) size:15 bold:NO]];
    y += 28;
    UISegmentedControl *tuckSeg = [[UISegmentedControl alloc]
        initWithItems:@[@"关闭", @"2秒", @"3秒", @"5秒", @"10秒"]];
    tuckSeg.frame = CGRectMake(x, y, cw, 34);
    NSTimeInterval td = LCABFloatTuckDelay();
    tuckSeg.selectedSegmentIndex =
        td < 0 ? 0 : td <= 2 ? 1 : td <= 3 ? 2 : td <= 5 ? 3 : 4;
    [tuckSeg addTarget:self action:@selector(settingsTuckChanged:)
        forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:tuckSeg];
    y += 50;
    [scroll addSubview:[self settingsLabel:@"多任务卡片大小"
        frame:CGRectMake(x, y, cw - 70, 22) size:15 bold:NO]];
    CGFloat cs = LCABCardScale();
    UILabel *cardVal = [self settingsLabel:
        [NSString stringWithFormat:@"%.0f%%", cs * 100]
        frame:CGRectMake(x + cw - 70, y, 70, 22) size:15 bold:NO];
    cardVal.tag = 8825;
    cardVal.textAlignment = NSTextAlignmentRight;
    cardVal.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.7];
    [scroll addSubview:cardVal];
    y += 28;
    // v35: card size is a slider too (80%-120%), no 小/中/大 segments
    // anywhere for sizes -- same as the floating-button slider.
    UISlider *cardSlider = [[UISlider alloc]
        initWithFrame:CGRectMake(x, y, cw, 34)];
    cardSlider.minimumValue = 80;
    cardSlider.maximumValue = 120;
    cardSlider.value = cs * 100;
    cardSlider.minimumTrackTintColor = [UIColor systemBlueColor];
    cardSlider.maximumTrackTintColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.25];
    [cardSlider addTarget:self
        action:@selector(settingsCardScaleSliderChanged:)
        forControlEvents:UIControlEventValueChanged];
    [cardSlider addTarget:self
        action:@selector(settingsCardScaleSliderEnded:)
        forControlEvents:UIControlEventTouchUpInside |
                         UIControlEventTouchUpOutside |
                         UIControlEventTouchCancel];
    [scroll addSubview:cardSlider];
    UILabel *cardMin = [self settingsLabel:@"80%"
        frame:CGRectMake(x, y + 34, 50, 18) size:12 bold:NO];
    cardMin.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    [scroll addSubview:cardMin];
    UILabel *cardMax = [self settingsLabel:@"120%"
        frame:CGRectMake(x + cw - 50, y + 34, 50, 18) size:12 bold:NO];
    cardMax.textAlignment = NSTextAlignmentRight;
    cardMax.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    [scroll addSubview:cardMax];
    y += 62;
    [scroll addSubview:[self settingsLabel:@"多任务布局"
        frame:CGRectMake(x, y, cw, 22) size:15 bold:NO]];
    y += 28;
    UISegmentedControl *layoutSeg = [[UISegmentedControl alloc]
        initWithItems:@[@"横向卡片", @"网格全部"]];
    layoutSeg.tag = 8837;
    layoutSeg.frame = CGRectMake(x, y, cw, 34);
    BOOL padSettings = [UIDevice currentDevice].userInterfaceIdiom ==
        UIUserInterfaceIdiomPad;
    layoutSeg.selectedSegmentIndex =
        (padSettings || LCABSwitcherGridEnabled()) ? 1 : 0;
    [layoutSeg addTarget:self action:@selector(settingsLayoutChanged:)
        forControlEvents:UIControlEventValueChanged];
    if (padSettings) {
        // iPad: horizontal option disabled, grid is forced.
        layoutSeg.enabled = NO;
        layoutSeg.alpha = 0.55;
    }
    [scroll addSubview:layoutSeg];
    y += 50;
    if (padSettings) {
        UILabel *padHint = [self settingsLabel:
            @"iPad 固定网格，卡片按任务数自适应大小（少任务大卡），横向卡片仅手机可用。"
            frame:CGRectMake(x, y - 8, cw, 20) size:12 bold:NO];
        padHint.textColor =
            [[UIColor whiteColor] colorWithAlphaComponent:0.55];
        [scroll addSubview:padHint];
        y += 20;
    }
    // v45: 长按关闭确认提示 sits right under 多任务布局 and is
    // only visible when 网格全部 is selected (user: 打开网格全部
    // 才能看见). Switching layout shows/hides it live and shifts
    // rows below. Confirm behavior itself stays in both layouts
    // (不误关). No top-label note here -- that lives under the
    // 同时操作 switch.
    UIView *confirmBox = [[UIView alloc]
        initWithFrame:CGRectMake(x, y, cw, 72)];
    confirmBox.tag = 8835;
    confirmBox.hidden = !(padSettings || LCABSwitcherGridEnabled());
    [scroll addSubview:confirmBox];
    [confirmBox addSubview:[self settingsLabel:@"长按关闭确认提示"
        frame:CGRectMake(0, 4, cw - 70, 24) size:15 bold:NO]];
    UISwitch *confirmSw = [[UISwitch alloc]
        initWithFrame:CGRectMake(cw - 52, 0, 52, 32)];
    [self styleSettingsSwitch:confirmSw];
    confirmSw.on = LCABCloseConfirmEnabled();
    [confirmSw addTarget:self action:@selector(settingsCloseConfirmChanged:)
        forControlEvents:UIControlEventValueChanged];
    [confirmBox addSubview:confirmSw];
    UILabel *confirmHint = [self settingsLabel:
        @"开启时长按卡片先弹出确认框；关闭后长按直接结束任务。"
        frame:CGRectMake(0, 40, cw, 20) size:12 bold:NO];
    confirmHint.textColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    [confirmBox addSubview:confirmHint];
    if (!confirmBox.hidden) y += 72;
    [scroll addSubview:[self settingsLabel:@"多任务同时操作"
        frame:CGRectMake(x, y + 4, cw - 70, 24) size:15 bold:NO]];
    UISwitch *operateSw = [[UISwitch alloc]
        initWithFrame:CGRectMake(W - x - 52, y, 52, 32)];
    [self styleSettingsSwitch:operateSw];
    operateSw.on = LCABSwitcherOperateEnabled();
    [operateSw addTarget:self action:@selector(settingsOperateChanged:)
        forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:operateSw];
    y += 40;
    UILabel *operateHint = [self settingsLabel:
        padSettings
            ? @"开启后可在卡片里直接操作；点顶部标签全屏。\n长按标题弹菜单：关闭任务。iPad 应用自然方向，不强制横屏。"
            : @"开启后可在卡片里直接操作；点顶部标签全屏。\n长按标题弹菜单：关闭任务。"
        frame:CGRectMake(x, y, cw, 36) size:12 bold:NO];
    operateHint.numberOfLines = 2;
    operateHint.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    [scroll addSubview:operateHint];
    y += 48;
    // v49 memory display explanation (user: 在说明界面讲清).
    [scroll addSubview:[self settingsLabel:@"内存显示说明"
        frame:CGRectMake(x, y, cw, 22) size:15 bold:NO]];
    y += 26;
    UILabel *memHint = [self settingsLabel:
        @"卡片左下角数字是这个任务进程的真实内存占用，每秒刷新；-- 是没读到。\n"
        @"系统不让 LC 直接读其他任务的内存，所以每个任务自己上报（全局 Tweak 注入，不用逐个 App 开）。\n"
        @"底部左侧：总计是能读到的任务相加（带 ~ 表示有任务没读到）；读不到时显示宿主占用。可用是空闲加可回收内存的约数。\n"
        @"上报超过 10 秒没更新（任务被挂起/杀掉）就显示 --，不凑假数字。\n"
        @"多开内存过高（总计≥1.5GB、单个≥700MB 或可用<1GB）会提醒：切后台可能被系统杀，回来需自动重启，应用内状态可能丢。"
        frame:CGRectMake(x, y, cw, 128) size:12 bold:NO];
    memHint.numberOfLines = 0;
    memHint.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    [scroll addSubview:memHint];
    y += 136;
    [scroll addSubview:[self settingsButton:@"查看日志"
        frame:CGRectMake(x, y, cw, 46) action:@selector(showLog) danger:NO]];
    y += 58;
    [scroll addSubview:[self settingsButton:@"隐藏悬浮窗 20 秒"
        frame:CGRectMake(x, y, cw, 46)
        action:@selector(hideFloating20) danger:NO]];
    y += 58;
    [scroll addSubview:[self settingsButton:@"重置悬浮窗位置"
        frame:CGRectMake(x, y, cw, 46)
        action:@selector(resetFloatingPosition) danger:NO]];
    y += 66;
    UILabel *ver = [self settingsLabel:@"LCAdvancedBackground v96\n长按悬浮窗打开设置"
        frame:CGRectMake(x, y, cw, 44) size:13 bold:NO];
    ver.numberOfLines = 2;
    ver.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    ver.textAlignment = NSTextAlignmentCenter;
    [scroll addSubview:ver];
    scroll.contentSize = CGSizeMake(W, y + 60);
    dim.alpha = 0;
    [UIView animateWithDuration:0.25 animations:^{ dim.alpha = 1; }];
}
- (void)closeSettings {
    UIView *host = gFloatingWindow.rootViewController.view;
    [[host viewWithTag:8801] removeFromSuperview];
    [[host viewWithTag:8802] removeFromSuperview];
    gSettingsShown = NO;
    BOOL fromSwitcher = gSettingsFromSwitcher;
    BOOL dirty = gSettingsSwitcherDirty;
    gSettingsFromSwitcher = NO;
    gSettingsSwitcherDirty = NO;
    if (fromSwitcher && gSwitcherShown) {
        // v27: back to the multitask cards underneath, NOT into a
        // single app. Floating button stays hidden (switcher open).
        gFloatingButton.hidden = YES;
        if (dirty) {
            // Layout / simultaneous-operation / card size changed:
            // rebuild the switcher so it applies right away instead
            // of on next open. dismiss+show run synchronously in
            // this same turn, so no single-app frame is presented
            // in between (previews restore home and re-attach
            // before the next render).
            LCABLog(@"settings closed, rebuilding switcher (changed)");
            [self dismissSwitcher];
            @try { [self showSwitcher]; }
            @catch (NSException *e) {
                LCABLog(@"switcher rebuild failed: %@", e);
                [self restoreLivePreviews];
                [self.overlay removeFromSuperview];
                self.overlay = nil; self.cards = nil;
                self.switcherShown = NO; gSwitcherShown = NO;
                gSwitcherWindow.hidden = YES;
                [self reassertFloatingButton];
            }
        } else {
            LCABLog(@"settings closed, back to switcher");
        }
        return;
    }
    [self reassertFloatingButton];
}
- (void)settingsSizeSliderChanged:(UISlider *)slider {
    CGFloat v = roundf(slider.value);
    [[NSUserDefaults standardUserDefaults] setFloat:v forKey:@"LCABFloatSize"];
    [self applyFloatingButtonSize:v]; // real button, live
    UIView *scroll = slider.superview;
    UILabel *val = (UILabel *)[scroll viewWithTag:8824];
    if ([val isKindOfClass:[UILabel class]])
        val.text = [NSString stringWithFormat:@"%.0f pt", v];
    UIView *disc = [scroll viewWithTag:8820];
    if (disc) {
        disc.frame = CGRectMake((88 - v) / 2, (80 - v) / 2, v, v);
        disc.layer.cornerRadius = v / 2;
        LCABLayoutTripleRing([disc viewWithTag:8821], v);
    }
}
- (void)settingsSizeSliderEnded:(UISlider *)slider {
    LCABLog(@"settings float size %.0f (slider)", roundf(slider.value));
}
- (void)settingsTuckChanged:(UISegmentedControl *)seg {
    static const NSTimeInterval vals[] = {0, 2, 3, 5, 10};
    NSTimeInterval v = vals[MIN(seg.selectedSegmentIndex, 4)];
    [[NSUserDefaults standardUserDefaults] setDouble:v
        forKey:@"LCABFloatTuckDelay"];
    LCABLog(@"settings float tuck delay %.0fs", v);
    if (v <= 0) [self untuckFloatingAnimated:YES];
}
- (void)settingsHomeFloatingChanged:(UISwitch *)sw {
    // v55: no anti-lockout refusal needed. In-app floating is
    // forced on, so even with the home switch off the button is
    // reachable inside any app (long-press -> settings).
    [[NSUserDefaults standardUserDefaults]
        setBool:sw.on forKey:@"LCABHomeFloating"];
    LCABLog(@"settings home floating %@", sw.on ? @"on" : @"off");
}
- (void)settingsFadeChanged:(UISwitch *)sw {
    [[NSUserDefaults standardUserDefaults] setBool:sw.on forKey:@"LCABFloatFade"];
    LCABLog(@"settings fade %@", sw.on ? @"on" : @"off");
}
- (void)settingsCardScaleSliderChanged:(UISlider *)slider {
    CGFloat pct = roundf(slider.value);
    CGFloat v = pct / 100.0;
    [[NSUserDefaults standardUserDefaults] setFloat:v forKey:@"LCABCardScale"];
    if (gSettingsFromSwitcher) gSettingsSwitcherDirty = YES;
    UILabel *val = (UILabel *)[slider.superview viewWithTag:8825];
    if ([val isKindOfClass:[UILabel class]])
        val.text = [NSString stringWithFormat:@"%.0f%%", pct];
}
- (void)settingsCardScaleSliderEnded:(UISlider *)slider {
    LCABLog(@"settings card scale %.0f%% (slider)", roundf(slider.value));
}
// Show/hide the 长按关闭确认 box, shifting rows below it.
- (void)adjustConfirmBoxInScroll:(UIScrollView *)scroll
                        wantGrid:(BOOL)wantGrid {
    UIView *confirmBox = [scroll viewWithTag:8835];
    if (!confirmBox || confirmBox.hidden == !wantGrid) return;
    CGFloat dy = wantGrid ? 72 : -72;
    for (UIView *v in scroll.subviews) {
        if (v == confirmBox) continue;
        if (v.frame.origin.y > confirmBox.frame.origin.y) {
            CGRect f = v.frame; f.origin.y += dy; v.frame = f;
        }
    }
    CGSize cs = scroll.contentSize; cs.height += dy;
    scroll.contentSize = cs;
    confirmBox.hidden = !wantGrid;
}
- (void)settingsLayoutChanged:(UISegmentedControl *)seg {
    if ([UIDevice currentDevice].userInterfaceIdiom ==
            UIUserInterfaceIdiomPad) {
        seg.selectedSegmentIndex = 1; // forced grid, never stored
        return;
    }
    [[NSUserDefaults standardUserDefaults]
        setInteger:seg.selectedSegmentIndex forKey:@"LCABSwitcherLayout"];
    if (gSettingsFromSwitcher) gSettingsSwitcherDirty = YES;
    UIScrollView *scroll = (UIScrollView *)seg.superview;
    [self adjustConfirmBoxInScroll:scroll
        wantGrid:seg.selectedSegmentIndex == 1];
    LCABLog(@"settings switcher layout %@",
        seg.selectedSegmentIndex == 1 ? @"grid" : @"horizontal");
}
- (void)settingsCloseConfirmChanged:(UISwitch *)sw {
    [[NSUserDefaults standardUserDefaults]
        setBool:sw.on forKey:@"LCABCloseConfirm"];
    LCABLog(@"settings close confirm %@", sw.on ? @"on" : @"off");
}
- (void)settingsOperateChanged:(UISwitch *)sw {
    [[NSUserDefaults standardUserDefaults]
        setBool:sw.on forKey:@"LCABSwitcherOperate"];
    if (gSettingsFromSwitcher) gSettingsSwitcherDirty = YES;
    LCABLog(@"settings switcher operate %@", sw.on ? @"on" : @"off");
}
- (void)hideFloating20 {
    [self closeSettings];
    gFloatingHiddenUntil = [NSDate timeIntervalSinceReferenceDate] + 20;
    gFloatingButton.hidden = YES;
    LCABLog(@"floating hidden 20s");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if ([NSDate timeIntervalSinceReferenceDate] < gFloatingHiddenUntil) return;
        if (gSwitcherShown || gSettingsShown) return;
        [[LCABHelper sharedHelper] reassertFloatingButton];
    });
}
- (void)resetFloatingPosition {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud removeObjectForKey:@"LCABFloatXFraction"];
    [ud removeObjectForKey:@"LCABFloatYFraction"];
    gFloatingTucked = NO;
    gFloatingPreTuckValid = NO;
    UIView *host = gFloatingButton.superview;
    if (host) gFloatingButton.center = [self clampedFloatingCenter:
        CGPointMake(host.bounds.size.width - 43, host.bounds.size.height * 0.62)
        inHost:host];
    LCABLog(@"floating position reset");
    [self closeSettings];
}
- (void)showLog {
    UIView *host = gFloatingWindow.rootViewController.view;
    if (!host || [host viewWithTag:8802]) return;
    UIView *dim = [[UIView alloc] initWithFrame:host.bounds];
    dim.tag = 8802;
    dim.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                           UIViewAutoresizingFlexibleHeight;
    [host addSubview:dim];
    CGFloat W = host.bounds.size.width - 24;
    CGFloat H = host.bounds.size.height - 140;
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(
        12, 70, W, H)];
    panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.99];
    panel.layer.cornerRadius = 20;
    [dim addSubview:panel];
    [panel addSubview:[self settingsLabel:@"运行日志"
        frame:CGRectMake(16, 12, W - 80, 28) size:18 bold:YES]];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
           forState:UIControlStateNormal];
    close.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.7];
    close.frame = CGRectMake(W - 52, 8, 40, 40);
    [close addTarget:self action:@selector(closeLog)
        forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:close];
    UITextView *tv = [[UITextView alloc]
        initWithFrame:CGRectMake(12, 52, W - 24, H - 124)];
    tv.tag = 8803;
    tv.editable = NO;
    tv.backgroundColor = [UIColor clearColor];
    tv.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.9];
    tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    tv.text = LCABReadLog();
    [panel addSubview:tv];
    dispatch_async(dispatch_get_main_queue(), ^{
        [tv scrollRangeToVisible:NSMakeRange(tv.text.length, 0)];
    });
    CGFloat bw = (W - 40) / 2;
    [panel addSubview:[self settingsButton:@"复制日志"
        frame:CGRectMake(12, H - 62, bw, 46)
        action:@selector(copyLog) danger:NO]];
    [panel addSubview:[self settingsButton:@"清空日志"
        frame:CGRectMake(20 + bw, H - 62, bw, 46)
        action:@selector(clearLog) danger:YES]];
}
- (void)closeLog {
    UIView *host = gFloatingWindow.rootViewController.view;
    [[host viewWithTag:8802] removeFromSuperview];
}
- (void)copyLog {
    [UIPasteboard generalPasteboard].string = LCABReadLog();
    LCABLog(@"log copied");
}
- (void)clearLog {
    NSString *path = LCABLogPath();
    // Truncate in place (v28 persistent log fd is O_APPEND; removing
    // the file would leave it writing to an unlinked inode).
    if (path) [@"" writeToFile:path atomically:NO
                       encoding:NSUTF8StringEncoding error:nil];
    LCABLog(@"log cleared");
    UIView *host = gFloatingWindow.rootViewController.view;
    UITextView *tv = (UITextView *)[host viewWithTag:8803];
    if ([tv isKindOfClass:[UITextView class]]) tv.text = LCABReadLog();
}
- (void)settingsFromSwitcher {
    // v27: do NOT dismiss the switcher. The old code dismissed it
    // first, which restored the current app fullscreen -- tapping
    // the gear forcibly switched the user into a single app and
    // closing settings left them there. Settings already live in
    // the floating window (Alert+15) above the switcher window
    // (Alert+5) with a fullscreen dim capturing every touch, so
    // just show the panel over the cards; closeSettings returns
    // to the switcher (rebuilding it if layout/operate changed).
    LCABLog(@"settings from switcher (switcher stays open)");
    [self showSettings];
}

- (void)orientationChanged {
    // Card frames are fixed at build time; rotating with the switcher
    // open would leave a broken layout, so close it and re-clamp the
    // floating button into the new bounds. v49 iPad rotation also
    // closes settings (fixed panel frame) -- reopening rebuilds
    // centered for the new orientation, portrait or landscape.
    if (gSettingsShown) [self closeSettings];
    if (gSwitcherShown) [self dismissSwitcher];
    UIView *host = gFloatingButton.superview;
    if (host) {
        gFloatingButton.center = [self clampedFloatingCenter:gFloatingButton.center
                                                       inHost:host];
    }
    [self install]; // visibility per home switch (in-app always on), new bounds
}

#pragma mark - Background / foreground recovery (v29)

// User report: leave LiveContainer without closing it (switch to
// another app to chat), come back and everything is black. We had
// NO lifecycle handling at all: guest views could be left inside
// switcher cards / under our extra windows, the key window could
// stay one of ours, and the remote guest scene -- suspended with
// the host -- never got told to come foreground again, so its
// layer stayed black over a dark hosting view.
// Fix both ends:
//  * Entering background: tear the switcher/settings/cover down
//    synchronously so every guest view is home in LC's window
//    before suspension, and hand the key window back to LC.
//  * Entering foreground / becoming active: re-assert the current
//    app fullscreen + front + floating button, restore the key
//    window, and explicitly re-foreground the guest scene via
//    LC's own setBackgroundNotificationEnabled: (hosting-API path
//    sets scene foreground=YES, deactivationReasons=0) plus an LC
//    layout pass. Retried at 0 / 0.2 / 0.6 / 1.2 / 2.5s because scene
//    reactivation is asynchronous after a background return.
- (void)appDidEnterBackground:(NSNotification *)note {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - gLastBackgroundAt < 0.8) return; // app+scene both post
    gLastBackgroundAt = now;
    gForegroundGen++; // cancel any pending foreground chain
    gFloatingFadeGen++; // no tuck/fade timers firing while suspended
    LCABLog(@"did enter background windows=%lu switcher=%d settings=%d",
        (unsigned long)LCABLiveWindows().count,
        gSwitcherShown, gSettingsShown);
    // Drop any zoom handoff cover still on screen.
    UIView *floatHost = gFloatingWindow.rootViewController.view;
    [[floatHost viewWithTag:8805] removeFromSuperview];
    if (gSettingsShown) {
        [[floatHost viewWithTag:8801] removeFromSuperview];
        [[floatHost viewWithTag:8802] removeFromSuperview];
        gSettingsShown = NO;
        gSettingsFromSwitcher = NO;
        gSettingsSwitcherDirty = NO;
    }
    if (gSwitcherShown || gSwitcherFading) {
        // Restore every guest view home before suspension; leaving
        // them scaled inside cards in our switcher window is how
        // the return came back all black.
        @try { [self dismissSwitcher]; }
        @catch (NSException *e) {
            LCABLog(@"background switcher teardown failed: %@", e);
            [self restoreLivePreviews];
            [self.overlay removeFromSuperview];
            self.overlay = nil; self.cards = nil;
            self.switcherShown = NO; gSwitcherShown = NO;
            gSwitcherWindow.hidden = YES;
        }
        gSwitcherFading = NO;
    }
    if (gLaunchCoverView) { // v78: no stale cover on return
        [gLaunchCoverView removeFromSuperview];
        gLaunchCoverView = nil; gLaunchCoverGen++;
    }
    if (gSwitcherWindow) gSwitcherWindow.hidden = YES;
    for (id win in LCABLiveWindows())
        [self restoreGuestSceneDelegateForWindow:win];
    LCABRestoreMainKeyWindow(@"entered background");
    // v37 keepalive: ask iOS for background runtime for the LC host
    // so it (and the guest scenes it hosts) is not suspended/killed
    // the moment the user switches away to chat. This only extends
    // the host; iOS can still terminate a LiveProcess guest under
    // memory pressure -- that case is caught by the dead-window
    // sweeper on return and auto-restarted (below).
    if (!gBGTaskActive) {
        __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
        task = [[UIApplication sharedApplication]
            beginBackgroundTaskWithName:@"LCABKeepAlive"
            expirationHandler:^{
                LCABLog(@"background keepalive expired");
                if (task != UIBackgroundTaskInvalid)
                    [[UIApplication sharedApplication]
                        endBackgroundTask:task];
                if (gBGTask == task) gBGTaskActive = NO;
            }];
        gBGTask = task;
        gBGTaskActive = (task != UIBackgroundTaskInvalid);
        LCABLog(@"background keepalive started task=%lu remaining=%.0fs",
            (unsigned long)task,
            [UIApplication sharedApplication].backgroundTimeRemaining);
    }
}

// Re-foreground one guest scene + force LC layout so its remote
// layer re-hosts instead of staying black after a background
// return. Used for every live window (v31), and again when the
// switcher opens, in case the foreground chain was missed.
// v34 root-cause fix for 切回去还是黑: LC's AppSceneViewController
// sets self.delegate = nil in viewDidMoveToWindow when its view
// leaves a window. Our live-preview transfer removes the guest
// view from its superview (into a card, then back home), which
// nils the delegate -- after that LC's host-scene settings diffs
// (foreground/frame on return from background) are delivered to
// nobody, so the guest scene never re-foregrounds and stays
// black. Restore delegate = the Decorated window VC whenever it
// is missing: after preview attach/restore, on background entry,
// and on every foreground recovery pass.
- (void)restoreGuestSceneDelegateForWindow:(id)win {
    @try {
        id sceneVC = LCABGetObj(win, @"appSceneVC");
        if (!sceneVC) return;
        id delegate = LCABGetObj(sceneVC, @"delegate");
        if (delegate != win) {
            if (LCABSetObj(sceneVC, @"delegate", win))
                LCABLog(@"restored guest scene delegate %@ (was %@)",
                    objc_getAssociatedObject(win, kWindowNameKey) ?: @"?",
                    delegate ? NSStringFromClass([delegate class]) : @"nil");
        }
        // PiP leftover would make LC ignore every scene update.
        LCABSetBool(sceneVC, @"shouldIgnoreSceneUpdates", NO);
        // v46 切回黑 root cause candidate, from LC source:
        // AppSceneViewController.viewDidMoveToWindow(nil) not only
        // nils delegate, it UNREGISTERS itself as the host scene's
        // settings-diff action -- and nothing in LC re-registers
        // it when the view comes back. Our live-preview transfer
        // moves the guest view out of its window on every switcher
        // open, so after the first preview the guest stops
        // receiving host foreground/background/frame diffs
        // entirely: leave LC, come back, scene stays deactivated
        // black. Re-register whenever the view is in a window.
        // Selector is private; introspect once, call only an
        // exact 2-arg register variant, log what exists.
        static const void *kDiffRegKey = &kDiffRegKey;
        if (delegate != win)
            objc_setAssociatedObject(sceneVC, kDiffRegKey, nil,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIView *sceneView0 = [(UIViewController *)sceneVC view];
        UIWindowScene *ws = sceneView0.window.windowScene;
        NSString *sceneID = LCABGetStr(sceneVC, @"sceneID");
        if (ws && sceneID.length &&
            !objc_getAssociatedObject(sceneVC, kDiffRegKey)) {
            static SEL regSel; static BOOL regSearched;
            if (!regSearched) {
                regSearched = YES;
                NSMutableArray *found = [NSMutableArray array];
                Class c = [ws class];
                while (c && c != [NSObject class]) {
                    unsigned int n = 0;
                    Method *ms = class_copyMethodList(c, &n);
                    for (unsigned int i = 0; i < n; i++) {
                        NSString *name = NSStringFromSelector(
                            method_getName(ms[i]));
                        if ([name containsString:@"SettingsDiffAction"]) {
                            [found addObject:name];
                            if (!regSel &&
                                [name hasPrefix:@"_register"] &&
                                method_getNumberOfArguments(ms[i]) == 4)
                                regSel = method_getName(ms[i]);
                        }
                    }
                    if (ms) free(ms);
                    c = class_getSuperclass(c);
                }
                LCABLog(@"diff-action methods on %@: %@ regSel=%@",
                    NSStringFromClass([ws class]),
                    [found componentsJoinedByString:@","],
                    regSel ? NSStringFromSelector(regSel) : @"none");
            }
            if (regSel && [ws respondsToSelector:regSel]) {
                @try {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(
                        ws, regSel, @[sceneVC], sceneID);
                    objc_setAssociatedObject(sceneVC, kDiffRegKey,
                        @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    LCABLog(@"diff-action re-registered %@", 
                        objc_getAssociatedObject(win, kWindowNameKey)
                            ?: @"?");
                } @catch (NSException *e) {
                    LCABLog(@"diff-action re-register failed %@: %@",
                        objc_getAssociatedObject(win, kWindowNameKey)
                            ?: @"?", e);
                }
            }
        }
    } @catch (__unused NSException *e) {}
}
// v48 black-rectangle fix (long background -> guest killed ->
// auto-restart recovered, outer viewFrame=402x874 full, but a
// centered black rectangle stayed). Root cause chain, from LC
// source (AppSceneViewController.m, iOS 18+ hosting API):
//  * contentView is hostingController.sceneViewController.view,
//    added to appSceneVC.view with NO frame/autoresizing set by
//    LC; its size is driven by updateFrameWithSettingsBlock:,
//    which sets contentView.frame from appSceneVC.view.frame.
//  * viewWillLayoutSubviews only runs that sync when
//    contentView.autoresizingMask != flexibleWidth|flexibleHeight.
//  * v46 force-remount set exactly that flexible mask (and
//    remove/re-added the hosting view), permanently disabling
//    LC's frame sync: contentView froze at the initial windowed
//    size (~320x480) inside the fullscreen decorated view.
// Fix: never remove/re-add a mounted hosting contentView, keep
// its mask non-flexible so LC sync keeps running, pin
// appSceneVC.view and contentView to the decorated bounds with
// edge constraints (LC only anchors leading/trailing + ONE
// vertical edge, so height could stay windowed), and enforce
// frames after every LC layout pass. maximizeWindow is a
// TOGGLE (maximized -> restore windowed), so it must never be
// called to fix inner geometry when isMaximized is already YES.

// v51 offset fix (screenshot 05:33: guest content only in the
// right-bottom half, log geomOK=1 with every bounds 402x874).
// Bounds SIZE alone was checked; frame origin, bounds origin,
// transform, anchorPoint and layer transform were not, so a
// preview-scale/anchor/bounds-origin residue -- or a fresh
// launch whose inner scene had not been re-framed yet (log:
// content=0x0 at applyFullscreen, full only after the next
// foreground nudge) -- passed as "fullscreen" while rendering
// shifted. Every layer must be origin 0, host-size bounds,
// identity transform, centered anchor.
static BOOL LCABViewGeomOK(UIView *v, CGSize target) {
    if (!v || v.hidden || v.alpha < 0.99) return NO;
    if (fabs(v.frame.origin.x) > 2 || fabs(v.frame.origin.y) > 2 ||
        fabs(v.frame.size.width - target.width) > 2 ||
        fabs(v.frame.size.height - target.height) > 2) return NO;
    if (fabs(v.bounds.origin.x) > 2 || fabs(v.bounds.origin.y) > 2 ||
        fabs(v.bounds.size.width - target.width) > 2 ||
        fabs(v.bounds.size.height - target.height) > 2) return NO;
    if (!CGAffineTransformIsIdentity(v.transform)) return NO;
    if (!CATransform3DIsIdentity(v.layer.transform)) return NO;
    if (fabs(v.layer.anchorPoint.x - 0.5) > 0.01 ||
        fabs(v.layer.anchorPoint.y - 0.5) > 0.01) return NO;
    return YES;
}
static void LCABNormalizeViewGeom(UIView *v, CGSize target) {
    if (!v) return;
    // Anchor first: frame setter derives position from anchor,
    // so resetting anchor after frame would shift the view.
    v.layer.anchorPoint = CGPointMake(0.5, 0.5);
    v.layer.transform = CATransform3DIdentity;
    v.transform = CGAffineTransformIdentity;
    v.bounds = CGRectMake(0, 0, target.width, target.height);
    v.frame = CGRectMake(0, 0, target.width, target.height);
    v.hidden = NO; v.alpha = 1;
}
// Drop foreign constraints on v (LC windowed center/size pins,
// hosting pins) that fight our edge pins and leave the view
// offset at a windowed origin; keep only our own pin set.
static void LCABDropForeignConstraints(UIView *v, NSArray *keep) {
    if (!v) return;
    NSMutableArray *drop = [NSMutableArray array];
    for (NSLayoutConstraint *c in v.constraints)
        if (![keep containsObject:c]) [drop addObject:c];
    UIView *sup = v.superview;
    if (sup) for (NSLayoutConstraint *c in sup.constraints)
        if ((c.firstItem == v || c.secondItem == v) &&
            ![keep containsObject:c]) [drop addObject:c];
    if (drop.count) [NSLayoutConstraint deactivateConstraints:drop];
}
static NSArray *LCABPinEdges(UIView *v, UIView *sup) {
    v.translatesAutoresizingMaskIntoConstraints = NO;
    NSArray *pins = @[
        [v.topAnchor constraintEqualToAnchor:sup.topAnchor],
        [v.bottomAnchor constraintEqualToAnchor:sup.bottomAnchor],
        [v.leadingAnchor constraintEqualToAnchor:sup.leadingAnchor],
        [v.trailingAnchor constraintEqualToAnchor:sup.trailingAnchor],
    ];
    [NSLayoutConstraint activateConstraints:pins];
    return pins;
}
- (BOOL)geometryIsFullscreenForWindow:(id)win {
    @try {
        UIView *decorated = [(UIViewController *)win view];
        if (!decorated || decorated.bounds.size.width < 10 ||
            decorated.bounds.size.height < 10) return NO;
        CGSize target = decorated.superview
            ? decorated.superview.bounds.size : decorated.bounds.size;
        if (LCABIsPad()) { // v60: never trust the guest container
            CGSize pad = LCABPadFullscreenSize(decorated);
            if (pad.width > 10) target = pad;
        }
        if (target.width < 10 || target.height < 10) return NO;
        if (!LCABViewGeomOK(decorated, target)) return NO;
        id sceneVC = LCABGetObj(win, @"appSceneVC");
        if (!sceneVC) return NO;
        UIView *sceneView = [(UIViewController *)sceneVC view];
        if (!sceneView || sceneView.superview != decorated ||
            !LCABViewGeomOK(sceneView, target))
            return NO;
        id cvObj = LCABGetObj(sceneVC, @"contentView");
        if (![cvObj isKindOfClass:[UIView class]]) return NO;
        UIView *cv = (UIView *)cvObj;
        if (cv.superview != sceneView ||
            !LCABViewGeomOK(cv, target))
            return NO;
        // Flexible mask = LC frame sync disabled (v46 regression).
        if (cv.autoresizingMask ==
            (UIViewAutoresizingFlexibleWidth |
             UIViewAutoresizingFlexibleHeight)) return NO;
        id presenter = LCABGetObj(sceneVC, @"presenter");
        id presObj = LCABGetObj(presenter, @"presentationView");
        if ([presObj isKindOfClass:[UIView class]] &&
            presObj != cv && [(UIView *)presObj superview] == cv) {
            UIView *pv = (UIView *)presObj;
            BOOL phoneLand = !LCABIsPad() &&
                LCABWindowIsLandscape(win) &&
                LCABDesiredOrientation(win) != nil;
            if (!phoneLand && !LCABViewGeomOK(pv, cv.bounds.size))
                return NO;
        }
        return YES;
    } @catch (__unused NSException *e) { return NO; }
}
- (void)forceFullscreenGeometryForWindow:(id)win
                                  reason:(NSString *)reason {
    if (gSwitcherShown) return; // cards scale the decorated view
    @try {
        UIView *decorated = [(UIViewController *)win view];
        if (!decorated) return;
        UIView *host = decorated.superview;
        CGSize target = host ? host.bounds.size : decorated.bounds.size;
        BOOL padGeom = LCABIsPad();
        if (padGeom) { // v60: 1210x834 from window/scene/screen
            CGSize pad = LCABPadFullscreenSize(decorated);
            if (pad.width > 10) target = pad;
            // A narrow LC container must not clip the expanded
            // guest; overflow renders when clipsToBounds is NO.
            for (UIView *a = host; a && ![a isKindOfClass:[UIWindow class]];
                 a = a.superview)
                a.clipsToBounds = NO;
        }
        if (target.width < 10 || target.height < 10) return;
        BOOL wasOK = [self geometryIsFullscreenForWindow:win];
        id sceneVC = LCABGetObj(win, @"appSceneVC");
        UIView *sceneView = sceneVC
            ? [(UIViewController *)sceneVC view] : nil;
        id cvObj = LCABGetObj(sceneVC, @"contentView");
        UIView *cv = [cvObj isKindOfClass:[UIView class]]
            ? (UIView *)cvObj : nil;
        id presenter = LCABGetObj(sceneVC, @"presenter");
        id presObj = LCABGetObj(presenter, @"presentationView");
        UIView *pv = [presObj isKindOfClass:[UIView class]]
            ? (UIView *)presObj : nil;
        static const void *kGeomLogKey = &kGeomLogKey;
        NSNumber *lastGeomLog =
            objc_getAssociatedObject(win, kGeomLogKey);
        NSTimeInterval nowG = [NSDate timeIntervalSinceReferenceDate];
        BOOL geomLogDue = (!wasOK || !LCABPadSceneFrameOK(win)) &&
            (!lastGeomLog ||
            nowG - lastGeomLog.doubleValue >= 2.0);
        if (geomLogDue)
            objc_setAssociatedObject(win, kGeomLogKey, @(nowG),
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (geomLogDue)
            LCABLog(@"geometry fix %@ (%@) target=%.0fx%.0f host=%.0fx%.0f@%.0f,%.0f win=%.0fx%.0f decorated=%.0fx%.0f@%.0f,%.0f"
                    @"b@%.0f,%.0f scene=%.0fx%.0f@%.0f,%.0fb@%.0f,%.0f "
                    @"content=%.0fx%.0f@%.0f,%.0fb@%.0f,%.0f "
                    @"pres=%.0fx%.0f@%.0f,%.0fb@%.0f,%.0f "
                    @"tf=%.2f/%.2f/%.2f anch=%.2f,%.2f mask=%lu "
                    @"hosting=%d maximized=%d",
                objc_getAssociatedObject(win, kWindowNameKey) ?: @"?",
                reason,
                target.width, target.height,
                host.bounds.size.width, host.bounds.size.height,
                host.frame.origin.x, host.frame.origin.y,
                decorated.window.bounds.size.width,
                decorated.window.bounds.size.height,
                decorated.bounds.size.width, decorated.bounds.size.height,
                decorated.frame.origin.x, decorated.frame.origin.y,
                decorated.bounds.origin.x, decorated.bounds.origin.y,
                sceneView.bounds.size.width, sceneView.bounds.size.height,
                sceneView.frame.origin.x, sceneView.frame.origin.y,
                sceneView.bounds.origin.x, sceneView.bounds.origin.y,
                cv.bounds.size.width, cv.bounds.size.height,
                cv.frame.origin.x, cv.frame.origin.y,
                cv.bounds.origin.x, cv.bounds.origin.y,
                pv.bounds.size.width, pv.bounds.size.height,
                pv.frame.origin.x, pv.frame.origin.y,
                pv.bounds.origin.x, pv.bounds.origin.y,
                decorated.transform.a, sceneView.transform.a,
                cv.transform.a,
                cv.layer.anchorPoint.x, cv.layer.anchorPoint.y,
                (unsigned long)cv.autoresizingMask,
                LCABGetObj(sceneVC, @"hostingController") != nil,
                LCABIsMaximized(win));
        // Outer: origin 0 + host size directly (never
        // maximizeWindow toggle when already maximized, never
        // host.bounds whose origin may itself be offset).
        if (host && !LCABViewGeomOK(decorated, target))
            LCABNormalizeViewGeom(decorated, target);
        static const void *kScenePinnedKey = &kScenePinnedKey;
        static const void *kContentPinnedKey = &kContentPinnedKey;
        if (sceneView && sceneView.superview == decorated) {
            NSArray *pins =
                objc_getAssociatedObject(win, kScenePinnedKey);
            if (![pins isKindOfClass:[NSArray class]] ||
                [(NSLayoutConstraint *)pins.firstObject firstItem]
                    != sceneView) {
                pins = LCABPinEdges(sceneView, decorated);
                objc_setAssociatedObject(win, kScenePinnedKey, pins,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            LCABDropForeignConstraints(sceneView, pins);
            if (!LCABViewGeomOK(sceneView, target))
                LCABNormalizeViewGeom(sceneView, target);
            sceneView.hidden = NO; sceneView.alpha = 1;
        }
        if (cv && sceneView) {
            // Reattach ONLY if detached/wrong parent. Removing a
            // mounted hosting view (v46) breaks its re-host.
            if (cv.superview != sceneView) {
                [cv removeFromSuperview];
                [sceneView addSubview:cv];
                objc_setAssociatedObject(win, kContentPinnedKey, nil,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            NSArray *cvPins =
                objc_getAssociatedObject(win, kContentPinnedKey);
            if (![cvPins isKindOfClass:[NSArray class]] ||
                [(NSLayoutConstraint *)cvPins.firstObject firstItem]
                    != cv) {
                cvPins = LCABPinEdges(cv, sceneView);
                objc_setAssociatedObject(win, kContentPinnedKey,
                    cvPins, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            LCABDropForeignConstraints(cv, cvPins);
            if (!LCABViewGeomOK(cv, target))
                LCABNormalizeViewGeom(cv, target);
            // Keep LC's viewWillLayoutSubviews frame sync alive:
            // mask must NOT be flexibleWidth|flexibleHeight.
            cv.autoresizingMask = UIViewAutoresizingNone;
            cv.hidden = NO; cv.alpha = 1;
            [sceneView bringSubviewToFront:cv];
        }
        [decorated setNeedsLayout];
        [decorated layoutIfNeeded];
        // Frame enforcement AFTER layout (LC/hosting layout may
        // have reset inner frames to the windowed scene frame).
        // LC/hosting layout may have re-offset origins even
        // when sizes stayed fullscreen (the 05:33 half-screen).
        if (host && !LCABViewGeomOK(decorated, target))
            LCABNormalizeViewGeom(decorated, target);
        if (sceneView && sceneView.superview == decorated &&
            !LCABViewGeomOK(sceneView, target))
            LCABNormalizeViewGeom(sceneView, target);
        if (cv && cv.superview == sceneView &&
            !LCABViewGeomOK(cv, target))
            LCABNormalizeViewGeom(cv, target);
        if (pv && pv != cv && cv) {
            BOOL legacy = !LCABGetObj(sceneVC, @"hostingController");
            if (pv.superview != cv && legacy) {
                [pv removeFromSuperview];
                [cv addSubview:pv];
            }
            if (pv.superview == cv) {
                pv.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                      UIViewAutoresizingFlexibleHeight;
                // v61: phone landscape guest (game mode) -- the
                // hosting presentation view may hold swapped
                // 874x402 bounds / a rotation transform. Forcing
                // it to portrait target was the middle-strip
                // preview. Leave its geometry to the hosting
                // layer; outer layers stay portrait fullscreen.
                BOOL phoneLand = !padGeom &&
                    LCABWindowIsLandscape(win) &&
                    LCABDesiredOrientation(win) != nil;
                if (!phoneLand && !LCABViewGeomOK(pv, target))
                    LCABNormalizeViewGeom(pv, target);
                if (padGeom) {
                    // v61: presentation layer must span the
                    // full host bounds, no crop/scale residue.
                    pv.layer.contentsRect = CGRectMake(0, 0, 1, 1);
                    if (pv.bounds.size.width < target.width * 0.9 ||
                        pv.bounds.size.height < target.height * 0.9)
                        LCABNormalizeViewGeom(pv, target);
                }
                pv.hidden = NO; pv.alpha = 1;
                [cv bringSubviewToFront:pv];
            }
        }
        if (geomLogDue)
            LCABLog(@"geometry fixed %@ (%@) ok=%d "
                    @"decorated@%.0f,%.0f scene=%.0fx%.0f@%.0f,%.0f "
                    @"content=%.0fx%.0f@%.0f,%.0f pres=%.0fx%.0f@%.0f,%.0f",
                objc_getAssociatedObject(win, kWindowNameKey) ?: @"?",
                reason, [self geometryIsFullscreenForWindow:win],
                decorated.frame.origin.x, decorated.frame.origin.y,
                sceneView.bounds.size.width, sceneView.bounds.size.height,
                sceneView.frame.origin.x, sceneView.frame.origin.y,
                cv.bounds.size.width, cv.bounds.size.height,
                cv.frame.origin.x, cv.frame.origin.y,
                pv.bounds.size.width, pv.bounds.size.height,
                pv.frame.origin.x, pv.frame.origin.y);
    } @catch (NSException *e) {
        LCABLog(@"geometry fix failed %@: %@",
            objc_getAssociatedObject(win, kWindowNameKey) ?: @"?", e);
    }
}

- (void)nudgeGuestSceneForWindow:(id)win {
    @try {
        [self restoreGuestSceneDelegateForWindow:win];
        id sceneVC = LCABGetObj(win, @"appSceneVC");
        SEL bgSel = NSSelectorFromString(
            @"setBackgroundNotificationEnabled:");
        if (sceneVC && [sceneVC respondsToSelector:bgSel]) {
            Method m = class_getInstanceMethod(
                object_getClass(sceneVC), bgSel);
            char *at = m ? method_copyArgumentType(m, 2) : NULL;
            BOOL ok = at && (at[0] == 'B' || at[0] == 'c');
            if (at) free(at);
            if (ok) ((void (*)(id, SEL, BOOL))objc_msgSend)(
                sceneVC, bgSel, YES);
        }
        // Re-activate the scene presenter if LC exposes it; a
        // deactivated presenter keeps its presentation view black
        // even after the scene settings say foreground.
        id presenter = LCABGetObj(sceneVC, @"presenter");
        SEL actSel = NSSelectorFromString(@"activate");
        if (presenter && [presenter respondsToSelector:actSel])
            ((void (*)(id, SEL))objc_msgSend)(presenter, actSel);
        // Direct scene-settings belt-and-braces (in case
        // setBackgroundNotificationEnabled: is a no-op on this
        // LC build): foreground=YES, deactivationReasons=0 on
        // presenter.scene via its own updateSettingsWithBlock:.
        id scene = LCABGetObj(presenter, @"scene");
        SEL sceneUpd = NSSelectorFromString(@"updateSettingsWithBlock:");
        if (scene && [scene respondsToSelector:sceneUpd]) {
            CGSize baseSize = [(UIViewController *)win view].bounds.size;
            void (^fgBlock)(id) = ^(id settings) {
                LCABSetBool(settings, @"foreground", YES);
                LCABSetInteger(settings, @"deactivationReasons", 0);
                LCABApplyOrientationToSettings(settings, win, baseSize);
            };
            ((void (*)(id, SEL, id))objc_msgSend)(scene, sceneUpd, fgBlock);
        }
        [self forceFullscreenGeometryForWindow:win reason:@"nudge-pre"];
        // LC's own initial-activation path: Decorated
        // appSceneVCWillActivateScene: re-applies foreground +
        // maximized frame + scene frame from current settings.
        // This is what a freshly opened window gets; a black
        // returning window needs exactly the same.
        SEL willAct = NSSelectorFromString(@"appSceneVCWillActivateScene:");
        if (sceneVC && [win respondsToSelector:willAct])
            ((void (*)(id, SEL, id))objc_msgSend)(win, willAct, sceneVC);
        // v48: NO remove/re-add of the mounted hosting
        // contentView and NO flexible autoresizingMask (that
        // disabled LC's frame sync and froze the black
        // rectangle). Geometry is pinned/enforced instead,
        // before and after LC's layout below.
        SEL upd = NSSelectorFromString(@"updateVerticalConstraints");
        if ([win respondsToSelector:upd])
            ((void (*)(id, SEL))objc_msgSend)(win, upd);
        // Force LC frame/settings update (debounced 0.05s inside).
        SEL updFrame = NSSelectorFromString(@"updateFrameWithSettingsBlock:");
        if (sceneVC && [sceneVC respondsToSelector:updFrame]) {
            // LC computes settings.frame from appSceneVC.view.frame
            // (now pinned fullscreen); block only re-asserts
            // foreground, never overrides the frame.
            CGSize baseSize2 = [(UIViewController *)win view].bounds.size;
            void (^frameBlock)(id) = ^(id settings) {
                LCABSetBool(settings, @"foreground", YES);
                LCABSetInteger(settings, @"deactivationReasons", 0);
                LCABApplyOrientationToSettings(settings, win, baseSize2);
            };
            ((void (*)(id, SEL, id))objc_msgSend)(
                sceneVC, updFrame, frameBlock);
        }
        UIView *view = [(UIViewController *)win view];
        [view setNeedsLayout];
        [view layoutIfNeeded];
        [view.layer setNeedsDisplay];
        UIView *sceneView = [(UIViewController *)sceneVC view];
        if (sceneView) {
            [sceneView setNeedsLayout];
            [sceneView layoutIfNeeded];
            [sceneView.layer setNeedsDisplay];
        }
        [self forceFullscreenGeometryForWindow:win reason:@"nudge-post"];
    } @catch (NSException *e) {
        LCABLog(@"scene nudge failed %@: %@", 
            objc_getAssociatedObject(win, kWindowNameKey) ?: @"?", e);
    }
}

- (void)recoverFromForeground:(NSString *)source {
    NSArray *wins = LCABLiveWindows();
    // Switcher genuinely open (only a resign-active peek, we never
    // backgrounded): leave the cards alone, just make sure our
    // window is the one on screen.
    if (gSwitcherShown && self.overlay && gSwitcherWindow &&
        !gSwitcherWindow.hidden) {
        LCABLog(@"foreground (%@): switcher open, left as-is", source);
        return;
    }
    if (gSwitcherShown || gSwitcherFading) {
        // Stale flags with no switcher on screen: heal before the
        // fullscreen recovery below, or applyFullscreen no-ops.
        LCABLog(@"foreground (%@): healing stale switcher state", source);
        [self restoreLivePreviews];
        [self.overlay removeFromSuperview];
        self.overlay = nil; self.cards = nil;
        self.switcherShown = NO; gSwitcherShown = NO;
        gSwitcherFading = NO;
        if (gSwitcherWindow) gSwitcherWindow.hidden = YES;
    }
    if (!wins.count) {
        LCABSetGuestBackdrop(NO);
        if (gSwitcherWindow) gSwitcherWindow.hidden = YES;
        LCABRestoreMainKeyWindow(@"foreground, no apps");
        [self reassertFloatingButton]; // v53: home floating stays
        return;
    }
    id current = nil;
    if (gCurrentWindow && [wins containsObject:gCurrentWindow])
        current = gCurrentWindow;
    if (!current) {
        for (id win in wins) {
            UIView *v = [(UIViewController *)win view];
            if (v && v.superview && !v.hidden && v.alpha > 0.5) {
                current = win; break;
            }
        }
    }
    if (!current) current = wins.lastObject;
    self.vc = current;
    LCABRestoreMainKeyWindow(@"foreground recovery");
    LCABSetGuestBackdrop(YES);
    [LCABHelperFor(current) applyFullscreen];
    LCABBringFront(current, YES);
    // v31: re-foreground EVERY guest scene, not just the current
    // one. v29/v30 only nudged `current`, so after leaving LC to
    // chat and coming back, the current app recovered but the
    // other multitask windows stayed black in the switcher (user:
    // 回去多开的上个任务有两个黑了). Their scenes were deactivated
    // with the host and nobody told them to come foreground again;
    // being hidden behind the current app, LC itself only revives
    // the visible one. setBackgroundNotificationEnabled:YES on the
    // hosting-API path just sets scene foreground=YES /
    // deactivationReasons=0 (verified in LC source), safe for all.
    for (id win in wins) {
        // v46 diagnostic: one line per guest so the next log
        // shows exactly which piece is missing on a black return
        // (process dead vs presenter/hosting torn down vs view
        // detached/zero-frame).
        id svc = LCABGetObj(win, @"appSceneVC");
        UIView *wv = [(UIViewController *)win view];
        id cv = LCABGetObj(svc, @"contentView");
        UIView *sv = svc ? [(UIViewController *)svc view] : nil;
        id pvObj = LCABGetObj(LCABGetObj(svc, @"presenter"),
                              @"presentationView");
        UIView *pv = [pvObj isKindOfClass:[UIView class]]
            ? (UIView *)pvObj : nil;
        UIView *cvv = [cv isKindOfClass:[UIView class]]
            ? (UIView *)cv : nil;
        LCABLog(@"fg state %@ running=%ld presenter=%d hosting=%d "
                @"delegate=%d viewSuper=%d viewHidden=%d "
                @"viewFrame=%.0fx%.0f@%.0f,%.0fb@%.0f,%.0f "
                @"contentSuper=%d "
                @"scene=%.0fx%.0f@%.0f,%.0f content=%.0fx%.0f@%.0f,%.0f "
                @"pres=%.0fx%.0f@%.0f,%.0f tf=%.2f/%.2f/%.2f "
                @"anch=%.2f,%.2f mask=%lu geomOK=%d",
            objc_getAssociatedObject(win, kWindowNameKey) ?: @"?",
            (long)LCABWindowRunningState(win),
            LCABGetObj(svc, @"presenter") != nil,
            LCABGetObj(svc, @"hostingController") != nil,
            LCABGetObj(svc, @"delegate") == win,
            wv.superview != nil, wv.hidden,
            wv.frame.size.width, wv.frame.size.height,
            wv.frame.origin.x, wv.frame.origin.y,
            wv.bounds.origin.x, wv.bounds.origin.y,
            [cv isKindOfClass:[UIView class]] &&
                [(UIView *)cv superview] != nil,
            sv.bounds.size.width, sv.bounds.size.height,
            sv.frame.origin.x, sv.frame.origin.y,
            cvv.bounds.size.width, cvv.bounds.size.height,
            cvv.frame.origin.x, cvv.frame.origin.y,
            pv.bounds.size.width, pv.bounds.size.height,
            pv.frame.origin.x, pv.frame.origin.y,
            wv.transform.a, sv.transform.a, cvv.transform.a,
            cvv.layer.anchorPoint.x, cvv.layer.anchorPoint.y,
            (unsigned long)cvv.autoresizingMask,
            [self geometryIsFullscreenForWindow:win]);
        [self nudgeGuestSceneForWindow:win];
    }
    // v48: nudges/LC layout can shrink inner frames again;
    // final geometry pass + front the current window last.
    for (id win in wins)
        [self forceFullscreenGeometryForWindow:win
                                        reason:@"foreground-final"];
    LCABBringFront(current, YES);
    LCABLog(@"foreground recovery nudged %lu windows current=%@",
        (unsigned long)wins.count,
        objc_getAssociatedObject(current, kWindowNameKey) ?: @"?");
    [self reassertFloatingButton];
}

- (void)appWillEnterForeground:(NSNotification *)note {
    if (gBGTaskActive) {
        [[UIApplication sharedApplication] endBackgroundTask:gBGTask];
        gBGTaskActive = NO;
        LCABLog(@"background keepalive ended (foreground)");
    }
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - gLastForegroundLogAt > 1.0) {
        gLastForegroundLogAt = now;
        LCABLog(@"will enter foreground / did become active (%@) windows=%lu",
            note.name, (unsigned long)LCABLiveWindows().count);
    }
    NSUInteger gen = ++gForegroundGen;
    // First pass right away, then retries while the guest scene
    // reactivates; a newer foreground/background cancels the chain.
    for (NSNumber *delay in @[@0, @0.2, @0.6, @1.2, @2.5, @4.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            if (gen != gForegroundGen) return;
            if ([UIApplication sharedApplication].applicationState ==
                UIApplicationStateBackground) return;
            [self recoverFromForeground:note.name];
            // v37: a guest terminated while LC was backgrounded
            // shows up here as isAppRunning=NO. First pass marks
            // it suspect + nudges (revive attempt); the 1.2s/2.5s
            // passes confirm and auto-restart / clean it up.
            [self sweepDeadWindows:@"foreground"];
            if (delay.doubleValue == 0) {
                id current = gCurrentWindow;
                if (current &&
                    [LCABLiveWindows() containsObject:current])
                    LCABSetCurrentWindow(current, 3);
            }
        });
    }
}

#pragma mark - Dead-window cleanup / auto-restart (v37)

// A guest terminated by the system (memory pressure while LC was
// backgrounded, guest crash) leaves its Decorated window behind:
// view still in the hierarchy, card/fullscreen black forever.
// LCABLiveWindows only pruned DETACHED views, so the residual
// never cleared. Now: a sweeper (2s while active + foreground
// passes + floating tap + card tap) watches appSceneVC
// .isAppRunning. Not-running must persist >=1.2s after a revive
// nudge and the window must be >6s old (launch grace) before it
// counts as dead -- transient scene reactivation on foreground
// return must never kill a live app. Dead windows auto-restart
// the same container (max 2 restarts / uuid / 10 min, one at a
// time); if restart is impossible or fails, the residual is
// cleaned up and, with nothing left, we return to LC home.
- (void)startDeadWindowSweeper {
    if (gSweeperRunning) return;
    gSweeperRunning = YES;
    [self scheduleSweeperTick];
}
- (void)scheduleSweeperTick {
    __weak LCABHelper *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(2.0 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
        LCABHelper *strongSelf = weakSelf;
        if (!strongSelf) return;
        if ([UIApplication sharedApplication].applicationState ==
                UIApplicationStateActive && !gSwitcherFading) {
            if (LCABLiveWindows().count > 0)
                [strongSelf sweepDeadWindows:@"sweeper"];
            // v58: ensure the button on home AND in-app. The old
            // ensure only ran with zero windows, so a direct
            // launch on iPad that hid/buried the button (scene
            // switch, late presentation) never got it back --
            // picker multi-open reasserted on every launch path,
            // direct open did not. Only when missing/hidden and
            // allowed here, so tuck/fade are untouched.
            if (!gSwitcherShown && !gSettingsShown &&
                LCABFloatingAllowedHere() &&
                (!gFloatingButton || gFloatingButton.hidden ||
                 !gFloatingButton.superview ||
                 gFloatingButton.alpha < 0.4 ||
                 gFloatingWindow.hidden) &&
                [NSDate timeIntervalSinceReferenceDate] >=
                    gFloatingHiddenUntil) {
                LCABLog(@"direct launch floating ensure: windows=%lu "
                        @"guestVisible=%d home=%d btnHidden=%d",
                    (unsigned long)LCABLiveWindows().count,
                    LCABAnyGuestVisible(),
                    LCABHomeFloatingEnabled(),
                    gFloatingButton ? gFloatingButton.hidden : -1);
                [strongSelf reassertFloatingButton];
            }
        }
        [strongSelf scheduleSweeperTick];
    });
}

// Returns YES if a dead window was handled (restart/cleanup
// started) so callers like floatingTapped can skip their own UI.
- (BOOL)sweepDeadWindows:(NSString *)reason {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    for (id win in LCABLiveWindows()) {
        NSInteger state = LCABWindowRunningState(win);
        // v46: LC appTerminationCleanUp invalidates the hosting
        // controller and nils presenter. If that ran (guest exit
        // while backgrounded) but getpgid still says alive
        // (zombie / pid reuse), the window is black forever and
        // the old sweeper never touched it. Presenter AND hosting
        // both gone past launch grace = torn down = dead.
        if (state == 1) {
            id svc = LCABGetObj(win, @"appSceneVC");
            NSNumber *openedAt0 =
                objc_getAssociatedObject(win, kWindowOpenedAtKey);
            if (svc && !LCABGetObj(svc, @"presenter") &&
                !LCABGetObj(svc, @"hostingController") &&
                openedAt0 &&
                now - openedAt0.doubleValue >= 6)
                state = 0;
        }
        if (state == 1) {
            objc_setAssociatedObject(win, kWindowDeadSinceKey, nil,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            continue;
        }
        if (state < 0) continue; // unknown: never guess dead
        NSNumber *openedAt =
            objc_getAssociatedObject(win, kWindowOpenedAtKey);
        if (openedAt && now - openedAt.doubleValue < 6) continue;
        NSNumber *deadSince =
            objc_getAssociatedObject(win, kWindowDeadSinceKey);
        NSString *name =
            objc_getAssociatedObject(win, kWindowNameKey) ?: @"?";
        if (!deadSince) {
            objc_setAssociatedObject(win, kWindowDeadSinceKey, @(now),
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            LCABLog(@"dead suspect %@ (%@): isAppRunning=NO, nudging",
                name, reason);
            [self nudgeGuestSceneForWindow:win]; // revive attempt
            continue;
        }
        if (now - deadSince.doubleValue >= 1.2) {
            LCABLog(@"dead confirmed %@ (%@): not running for %.1fs",
                name, reason, now - deadSince.doubleValue);
            [self handleDeadWindow:win];
            return YES; // one at a time: stagger restarts
        }
    }
    return NO;
}

// Remove a dead window's residual completely: LC close, preview
// record discarded (never restored), registries cleared, view
// out of every hierarchy. UI settling is separate.
- (void)cleanupDeadWindow:(id)win {
    SEL closeSel = NSSelectorFromString(@"closeWindow");
    if ([win respondsToSelector:closeSel])
        ((void (*)(id, SEL))objc_msgSend)(win, closeSel);
    // v48: detach the corpse's inner scene views explicitly so
    // no old black content/presentation layer can stay in the
    // hierarchy under (or over) the restarted window.
    @try {
        id svc = LCABGetObj(win, @"appSceneVC");
        id cvObj = LCABGetObj(svc, @"contentView");
        if ([cvObj isKindOfClass:[UIView class]]) {
            [(UIView *)cvObj setHidden:YES];
            [(UIView *)cvObj removeFromSuperview];
        }
        id pvObj = LCABGetObj(LCABGetObj(svc, @"presenter"),
                              @"presentationView");
        if ([pvObj isKindOfClass:[UIView class]] && pvObj != cvObj) {
            [(UIView *)pvObj setHidden:YES];
            [(UIView *)pvObj removeFromSuperview];
        }
        UIView *sv = svc ? [(UIViewController *)svc view] : nil;
        sv.hidden = YES;
        [sv removeFromSuperview];
    } @catch (__unused NSException *e) {}
    [self discardPreviewForWindow:win];
    LCABUnregisterWindow(win);
    UIView *deadView = [(UIViewController *)win view];
    deadView.hidden = YES;
    deadView.alpha = 0;
    deadView.userInteractionEnabled = NO;
    [deadView removeFromSuperview];
}

// After a window was removed (dead cleanup / failed restart):
// nothing left -> LC home; switcher open -> rebuild without the
// dead card; removed was current -> survivor fullscreen.
- (void)settleAfterWindowRemoval:(BOOL)wasSwitcher removed:(id)removed {
    NSArray *left = LCABLiveWindows();
    if (left.count == 0) {
        if (gSwitcherShown) [self dismissSwitcher];
        self.vc = nil;
        gCurrentWindow = nil;
        gEnforceGen++;
        if (!gSwitcherShown && !gLaunchCoverView) gSwitcherWindow.hidden = YES;
        LCABSetGuestBackdrop(NO);
        LCABRestoreMainKeyWindow(@"dead cleanup, no apps left");
        [self reassertFloatingButton]; // v53: home floating stays
        LCABLog(@"dead cleanup: no apps left, back to LC home");
        return;
    }
    if (wasSwitcher && gSwitcherShown) {
        // Rebuild so the dead card disappears and survivors
        // re-layout; stay in the switcher like swipe-close.
        [self dismissSwitcher];
        id survivor = (gCurrentWindow &&
                       [left containsObject:gCurrentWindow])
            ? gCurrentWindow : left.lastObject;
        self.vc = survivor;
        LCABBringFront(survivor, YES);
        LCABSetCurrentWindow(survivor, 3);
        @try { [self showSwitcher]; }
        @catch (NSException *e) {
            LCABLog(@"switcher rebuild after dead cleanup failed: %@", e);
            [self restoreLivePreviews];
            [self.overlay removeFromSuperview];
            self.overlay = nil; self.cards = nil;
            self.switcherShown = NO; gSwitcherShown = NO;
            gSwitcherWindow.hidden = YES;
            [self reassertFloatingButton];
        }
        return;
    }
    if (removed && (gCurrentWindow == removed || self.vc == removed ||
        ![left containsObject:self.vc])) {
        id survivor = left.lastObject;
        self.vc = survivor;
        LCABBringFront(survivor, YES);
        [LCABHelperFor(survivor) applyFullscreen];
        LCABSetCurrentWindow(survivor, 3);
        LCABLog(@"dead cleanup: returned to %@ remaining=%lu",
            objc_getAssociatedObject(survivor, kWindowNameKey) ?: @"?",
            (unsigned long)left.count);
    }
    [self reassertFloatingButton];
}

- (void)handleDeadWindow:(id)win {
    NSString *name = objc_getAssociatedObject(win, kWindowNameKey) ?: @"App";
    NSString *bundle = objc_getAssociatedObject(win, kWindowBundleKey);
    NSString *uuid = objc_getAssociatedObject(win, kWindowUUIDKey);
    BOOL wasSwitcher = gSwitcherShown;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // Restart budget: max 2 auto-restarts per container per 10 min,
    // so a guest that keeps getting killed cannot loop forever;
    // after that the residual is cleaned up instead.
    NSString *histKey = uuid.length ? uuid : (bundle ?: name);
    if (!gRestartHistory) gRestartHistory = [NSMutableDictionary dictionary];
    if (!gRestartingUUIDs) gRestartingUUIDs = [NSMutableSet set];
    NSMutableArray *hist = gRestartHistory[histKey];
    if (!hist) { hist = [NSMutableArray array]; gRestartHistory[histKey] = hist; }
    while (hist.count &&
           now - [hist.firstObject doubleValue] > 600)
        [hist removeObjectAtIndex:0];
    BOOL canRestart = (uuid.length || bundle.length) &&
        hist.count < 2 && ![gRestartingUUIDs containsObject:histKey] &&
        [UIApplication sharedApplication].applicationState ==
            UIApplicationStateActive;
    // Find the installed-app info to relaunch the same container.
    id info = nil;
    if (canRestart) {
        for (id candidate in [self scanInstalledApps]) {
            NSString *rel = LCABGetStr(candidate, @"relativeBundlePath");
            NSString *bid = LCABGetStr(candidate, @"bundleIdentifier");
            NSString *disp = LCABGetStr(candidate, @"displayName");
            if ((bundle.length && ([rel isEqualToString:bundle] ||
                                   [bid isEqualToString:bundle])) ||
                [disp isEqualToString:name]) { info = candidate; break; }
        }
        if (!info) canRestart = NO;
    }
    if (!canRestart) {
        LCABLog(@"dead %@ : no restart (budget=%lu info=%d), cleaning residual",
            name, (unsigned long)hist.count, info != nil);
        [self cleanupDeadWindow:win];
        [self settleAfterWindowRemoval:wasSwitcher removed:win];
        return;
    }
    NSString *rel = LCABGetStr(info, @"relativeBundlePath");
    if (!rel.length) rel = LCABGetStr(info, @"bundlePath").lastPathComponent;
    if (!rel.length) rel = bundle;
    NSString *container = uuid;
    if (!container.length) container = LCABGetStr(info, @"dataUUID");
    if (!container.length) {
        id containersObj = LCABGetObj(info, @"containerInfo");
        if ([containersObj isKindOfClass:[NSArray class]])
            for (id c in containersObj)
                if ([c isKindOfClass:[NSDictionary class]] &&
                    [c[@"folderName"] isKindOfClass:[NSString class]]) {
                    container = c[@"folderName"]; break;
                }
    }
    if (!rel.length || !container.length) {
        LCABLog(@"dead %@: missing rel/container, cleaning residual", name);
        [self cleanupDeadWindow:win];
        [self settleAfterWindowRemoval:wasSwitcher removed:win];
        return;
    }
    [hist addObject:@(now)];
    [gRestartingUUIDs addObject:histKey];
    id previousCurrent = (gCurrentWindow && gCurrentWindow != win &&
        [LCABLiveWindows() containsObject:gCurrentWindow])
        ? gCurrentWindow : nil;
    LCABLog(@"dead %@: auto-restart rel=%@ container=%@ attempt=%lu",
        name, rel, container, (unsigned long)hist.count);
    // Clean the residual first so the fresh window registers
    // cleanly (same container UUID must not match the corpse).
    [self cleanupDeadWindow:win];
    if (gSwitcherShown) [self dismissSwitcher];
    void (^finishFail)(NSString *) = ^(NSString *why) {
        [gRestartingUUIDs removeObject:histKey];
        LCABLog(@"auto-restart %@ failed: %@", name, why);
        [self settleAfterWindowRemoval:NO removed:win];
    };
    void (^launch)(void) = ^{
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setObject:rel forKey:@"selected"];
        [ud setObject:container forKey:@"selectedContainer"];
        [ud synchronize];
        LCABRestoreMainKeyWindow(@"auto-restart launch");
        Class utilsCls = LCABFindClass(@"LCUtils");
        SEL launchSel = NSSelectorFromString(
            @"launchMultitaskGuestApp:completionHandler:");
        if (!utilsCls || ![utilsCls respondsToSelector:launchSel]) {
            finishFail(@"no LCUtils launcher");
            return;
        }
        ((void (*)(id, SEL, id, id))objc_msgSend)(utilsCls, launchSel, name,
            ^(NSNumber *pid, NSError *err) {
                LCABLog(@"auto-restart %@ pid=%@ err=%@", name, pid, err);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (err) { finishFail(err.localizedDescription ?: @"launch error"); return; }
                    [gRestartingUUIDs removeObject:histKey];
                    for (id w in LCABLiveWindows()) {
                        NSString *wu =
                            objc_getAssociatedObject(w, kWindowUUIDKey);
                        if ([wu isEqualToString:container]) {
                            LCABLog(@"auto-restart %@ recovered", name);
                            if (previousCurrent &&
                                [LCABLiveWindows()
                                    containsObject:previousCurrent]) {
                                // Dead task was in background:
                                // recovered, now give the screen
                                // back to what the user was using.
                                self.vc = previousCurrent;
                                LCABBringFront(previousCurrent, YES);
                                LCABSetCurrentWindow(previousCurrent, 3);
                            } else {
                                self.vc = w;
                                LCABBringFront(w, YES);
                                LCABSetCurrentWindow(w, 12);
                            }
                            [self reassertFloatingButton];
                            // v48: presenter/hosting setup is
                            // async after pid callback; the
                            // recovered window used to stay a
                            // centered black rectangle because
                            // inner geometry was never re-fixed
                            // after setup. Delayed geometry+nudge
                            // passes, fronting whoever should be
                            // on screen at the end of each pass.
                            __weak id weakW = w;
                            __weak id weakPrev = previousCurrent;
                            for (NSNumber *d in @[@0.3, @0.8, @1.5, @3.0]) {
                                dispatch_after(dispatch_time(
                                    DISPATCH_TIME_NOW,
                                    (int64_t)(d.doubleValue * NSEC_PER_SEC)),
                                    dispatch_get_main_queue(), ^{
                                    id rw = weakW;
                                    if (!rw || gSwitcherShown ||
                                        ![LCABLiveWindows()
                                            containsObject:rw]) return;
                                    [self forceFullscreenGeometryForWindow:rw
                                        reason:@"auto-restart"];
                                    [self nudgeGuestSceneForWindow:rw];
                                    id prev = weakPrev;
                                    if (prev && [LCABLiveWindows()
                                            containsObject:prev]) {
                                        LCABBringFront(prev, YES);
                                    } else {
                                        [LCABHelperFor(rw)
                                            applyFullscreen];
                                        LCABBringFront(rw, YES);
                                    }
                                    [self reassertFloatingButton];
                                    LCABLog(@"auto-restart %@ geometry "
                                            @"pass %.1fs ok=%d", name,
                                        d.doubleValue,
                                        [self geometryIsFullscreenForWindow:rw]);
                                });
                            }
                            break;
                        }
                    }
                });
            });
        // No window for this container within 6s = restart failed;
        // settle to survivor / LC home instead of black residual.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (![gRestartingUUIDs containsObject:histKey]) return;
            for (id w in LCABLiveWindows()) {
                NSString *wu = objc_getAssociatedObject(w, kWindowUUIDKey);
                if ([wu isEqualToString:container]) {
                    [gRestartingUUIDs removeObject:histKey];
                    LCABLog(@"auto-restart %@ window present", name);
                    return;
                }
            }
            finishFail(@"no window after 6s");
        });
    };
    SEL signSel = NSSelectorFromString(
        @"patchExecAndSignIfNeedWithCompletionHandler:progressHandler:forceSign:");
    if ([info respondsToSelector:signSel]) {
        ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(info, signSel,
            ^(BOOL success, NSString *errInfo) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!success) { finishFail(errInfo ?: @"sign failed"); return; }
                    launch();
                });
            }, ^(NSProgress *progress) {}, NO);
    } else {
        launch();
    }
}

// v22 shared close path (swipe-up and the old X button).
// Bug in v21 swipe-close: closeWindow ran while the guest view
// still lived inside its card, then dismissSwitcher ->
// restoreLivePreviews faithfully put the CLOSED window's view back
// into windowHostingView (original hidden/alpha/bounds), and
// LCABLiveWindows never pruned it because it had a superview
// again. Result: app closed but its black frame stayed, the
// anyVisible check saw that dead view as "visible" so no survivor
// was brought front, and the next switcher showed a black card.
// Fix: close, then discard that window's preview record (never
// restore it home), unregister it from both registries, force its
// view out of the hierarchy, and only then dismiss (which now
// restores survivors only). Afterwards automatically return to
// the most recent remaining app: the previously-current app if
// it survived (closing a background card), otherwise the last
// remaining app in open order (closing the current one).
- (void)closeWindowAndReturnToRecent:(id)win {
    if (!win) { [self dismissSwitcher]; return; }
    BOOL wasSwitcher = gSwitcherShown;
    NSString *name = objc_getAssociatedObject(win, kWindowNameKey) ?: @"?";
    id previousCurrent = nil;
    if (gCurrentWindow && gCurrentWindow != win)
        previousCurrent = gCurrentWindow;
    else if (self.vc && self.vc != win)
        previousCurrent = self.vc;
    LCABLog(@"close %@ windows before=%lu", name,
        (unsigned long)LCABLiveWindows().count);
    SEL closeSel = NSSelectorFromString(@"closeWindow");
    if ([win respondsToSelector:closeSel])
        ((void (*)(id, SEL))objc_msgSend)(win, closeSel);
    [self discardPreviewForWindow:win];
    LCABUnregisterWindow(win);
    UIView *deadView = [(UIViewController *)win view];
    deadView.hidden = YES;
    deadView.alpha = 0;
    deadView.userInteractionEnabled = NO;
    [deadView removeFromSuperview];
    [self dismissSwitcher]; // restores survivors only now
    // Belt and braces: nothing in dismiss may resurrect the dead
    // view; if it somehow reappeared, take it out again.
    deadView.hidden = YES;
    deadView.alpha = 0;
    [deadView removeFromSuperview];
    NSArray *left = LCABLiveWindows();
    if (left.count == 0) {
        // v27: every app swiped closed -> back to LiveContainer's
        // own home. Switcher already dismissed above (overlay gone,
        // switcher window hidden, main key window restored); make
        // the rest explicit so nothing resurrects a dead window:
        // stop the enforce watchdog, drop current, hide the button.
        // With no guest views left in windowHostingView, LC's tab
        // home underneath is what shows.
        self.vc = nil;
        gCurrentWindow = nil;
        gEnforceGen++;
        if (!gSwitcherShown && !gLaunchCoverView) gSwitcherWindow.hidden = YES;
        LCABSetGuestBackdrop(NO); // v29: LC home must show again
        LCABRestoreMainKeyWindow(@"all apps closed");
        [self reassertFloatingButton]; // v53: home floating stays
        LCABLog(@"close %@: no apps left, back to LC home", name);
        return;
    }
    id survivor = (previousCurrent &&
                   [left containsObject:previousCurrent])
        ? previousCurrent : left.lastObject;
    self.vc = survivor;
    LCABBringFront(survivor, YES);
    [LCABHelperFor(survivor) applyFullscreen];
    LCABBringFront(survivor, YES);
    LCABSetCurrentWindow(survivor, 3);
    // v27: swipe-close stays in the multitask switcher (native
    // behavior), even when only ONE app remains (user request);
    // only closing the last app exits. Rebuild synchronously in
    // this same turn (dismiss
    // above + show here, no single-app frame presented) so the
    // remaining cards re-layout with no gap/black card. Survivor
    // was just made current/front above, so tapping blank or the
    // survivor card afterwards lands on a real visible app even
    // when the closed card was the previous current one.
    if (wasSwitcher && left.count >= 1) {
        @try { [self showSwitcher]; }
        @catch (NSException *e) {
            LCABLog(@"switcher rebuild after close failed: %@", e);
            [self restoreLivePreviews];
            [self.overlay removeFromSuperview];
            self.overlay = nil; self.cards = nil;
            self.switcherShown = NO; gSwitcherShown = NO;
            gSwitcherWindow.hidden = YES;
            [self reassertFloatingButton];
            return;
        }
        LCABLog(@"close %@: stay in switcher remaining=%lu current=%@",
            name, (unsigned long)left.count,
            objc_getAssociatedObject(survivor, kWindowNameKey) ?: @"?");
        return;
    }
    [self reassertFloatingButton];
    LCABLog(@"close %@: returned to %@ remaining=%lu", name,
        objc_getAssociatedObject(survivor, kWindowNameKey) ?: @"?",
        (unsigned long)left.count);
}

// v29 clear-all press feedback: gentle scale-down while touched.
- (void)clearAllPressed:(UIButton *)btn {
    [UIView animateWithDuration:0.12 delay:0
        options:UIViewAnimationOptionCurveEaseOut |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{
            btn.transform = CGAffineTransformMakeScale(0.95, 0.95);
            btn.alpha = 0.92;
        } completion:nil];
}
- (void)clearAllReleased:(UIButton *)btn {
    [UIView animateWithDuration:0.18 delay:0
        usingSpringWithDamping:0.7 initialSpringVelocity:0.4
        options:UIViewAnimationOptionAllowUserInteraction
        animations:^{
            btn.transform = CGAffineTransformIdentity;
            btn.alpha = 1;
        } completion:nil];
}

// v27 one-tap clear-all (bottom button in the switcher): close
// every open app, discard every preview (nothing restored home,
// no black frames), exit the switcher to LiveContainer home.
- (void)clearAllTapped {
    NSArray *wins = LCABLiveWindows();
    if (!wins.count) return;
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];
    LCABLog(@"clear all tapped windows=%lu", (unsigned long)wins.count);
    self.overlay.userInteractionEnabled = NO;
    [UIView animateWithDuration:0.22 animations:^{
        for (UIView *card in self.cards) {
            card.transform = CGAffineTransformTranslate(
                card.transform, 0, -60);
            card.alpha = 0;
        }
    } completion:^(__unused BOOL f) {
        for (id win in wins) {
            SEL closeSel = NSSelectorFromString(@"closeWindow");
            if ([win respondsToSelector:closeSel])
                ((void (*)(id, SEL))objc_msgSend)(win, closeSel);
            [self discardPreviewForWindow:win];
            LCABUnregisterWindow(win);
            UIView *deadView = [(UIViewController *)win view];
            deadView.hidden = YES;
            deadView.alpha = 0;
            deadView.userInteractionEnabled = NO;
            [deadView removeFromSuperview];
        }
        [self dismissSwitcher];
        self.vc = nil;
        gCurrentWindow = nil;
        gEnforceGen++;
        if (!gSwitcherShown && !gLaunchCoverView) gSwitcherWindow.hidden = YES;
        LCABSetGuestBackdrop(NO); // v29: LC home must show again
        LCABRestoreMainKeyWindow(@"clear all");
        [self reassertFloatingButton]; // v53: home floating stays
        LCABLog(@"clear all done, back to LC home");
    }];
}

- (void)cardCloseTapped:(UIButton *)btn {
    NSArray *wins = LCABLiveWindows();
    NSInteger idx = btn.tag;
    if (idx < 0 || idx >= (NSInteger)wins.count) return;
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];
    [self closeWindowAndReturnToRecent:wins[idx]];
}

- (void)floatingPanned:(UIPanGestureRecognizer *)pan {
    UIView *host = gFloatingButton.superview;
    if (!host) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        gFloatingFadeGen++;
        gFloatingDragMoved = NO;
        if (gFloatingTucked) {
            // Expand in place at its edge to drag from there; do
            // not jump back to the pre-tuck spot mid-gesture.
            gFloatingTucked = NO;
            CGPoint c = gFloatingButton.center;
            c.x = [self floatingFullCenterXInHost:host];
            gFloatingButton.center =
                [self clampedFloatingCenter:c inHost:host];
        }
        self.dragStartCenter = gFloatingButton.center;
        [UIView animateWithDuration:0.15 animations:^{
            gFloatingButton.alpha = 0.95;
            gFloatingButton.transform = CGAffineTransformMakeScale(1.08, 1.08);
        }];
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [pan translationInView:host];
        if (hypot(t.x, t.y) > 6) gFloatingDragMoved = YES;
        gFloatingButton.center = [self clampedFloatingCenter:
            CGPointMake(self.dragStartCenter.x + t.x, self.dragStartCenter.y + t.y)
            inHost:host];
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled) {
        gFloatingDragEndedAt = [NSDate timeIntervalSinceReferenceDate];
        // v34: stay exactly where dropped (停哪算哪) -- no forced
        // snap to an edge. Only the press/drag scale springs back.
        // If the user deliberately left it next to a side edge,
        // scheduleFloatingFade tucks it after the idle delay;
        // dropped in the middle it never moves on its own.
        CGPoint c = [self clampedFloatingCenter:gFloatingButton.center
                                         inHost:host];
        gFloatingButton.center = c;
        gFloatingPreTuckCenter = c;
        gFloatingPreTuckValid = YES;
        [UIView animateWithDuration:0.35 delay:0
            usingSpringWithDamping:0.72 initialSpringVelocity:0.6
            options:UIViewAnimationOptionAllowUserInteraction
            animations:^{
                gFloatingButton.transform = CGAffineTransformIdentity;
            } completion:nil];
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        if (host.bounds.size.width > 0 && host.bounds.size.height > 0) {
            [ud setFloat:c.x / host.bounds.size.width forKey:@"LCABFloatXFraction"];
            [ud setFloat:c.y / host.bounds.size.height forKey:@"LCABFloatYFraction"];
        }
        [self scheduleFloatingFade];
    }
}

- (void)applyFullscreen {
    if (gSwitcherShown) return; // window views live inside cards now
    UIViewController *vc = self.vc;
    if (!vc) return;
    LCABForceCollapsed();
    UIView *view = vc.view;
    view.layer.cornerRadius = 0;
    view.layer.borderWidth = 0;
    id resize = LCABGetObj(vc, @"resizeHandle");
    if ([resize isKindOfClass:[UIView class]]) { [(UIView *)resize setHidden:YES]; [(UIView *)resize setAlpha:0]; }
    id nav = LCABGetObj(vc, @"navigationBar");
    if ([nav isKindOfClass:[UIView class]]) { [(UIView *)nav setHidden:YES]; [(UIView *)nav setAlpha:0]; }
    // v37 flash: maximizeWindow diffs the guest scene frame even
    // when the view is already fullscreen-size (isMaximized can
    // read NO after a card round-trip), blacking the guest for
    // ~200ms on every switch landing. Only maximize when the
    // view really is smaller than its host.
    CGSize hostSize = view.superview ? view.superview.bounds.size
        : (view.window ? view.window.bounds.size : CGSizeZero);
    if (LCABIsPad()) { // v60: superview may be the 834 container
        CGSize pad = LCABPadFullscreenSize(view);
        if (pad.width > 10) hostSize = pad;
    }
    BOOL fullscreenSize = hostSize.width > 10 &&
        fabs(view.bounds.size.width - hostSize.width) < 2 &&
        fabs(view.bounds.size.height - hostSize.height) < 2;
    if (!LCABIsMaximized(vc) && !fullscreenSize) {
        SEL maxSel = NSSelectorFromString(@"maximizeWindow");
        if ([vc respondsToSelector:maxSel])
            ((void (*)(id, SEL))objc_msgSend)(vc, maxSel);
    }
    // v48: outer fullscreen is not enough (log: viewFrame full,
    // inner black rectangle). Pin/enforce inner geometry too.
    // Never call maximizeWindow for this: it toggles back to
    // the windowed frame when isMaximized is already YES.
    [[LCABHelper sharedHelper] forceFullscreenGeometryForWindow:vc
                                                         reason:@"applyFullscreen"];
    NSNumber *desired = LCABDesiredOrientation(vc);
    if (desired)
        [[LCABHelper sharedHelper] applyOrientationForWindow:vc
            landscape:UIInterfaceOrientationIsLandscape(
                desired.integerValue)];
    // v51 launch landing: a freshly opened guest reaches here
    // with content/pres still 0x0 (05:33 log) and its scene
    // frame still the initial windowed rect, so it rendered
    // right-bottom half-screen until the next foreground
    // nudge. If geometry is not truly fullscreen, run delayed
    // geometry+nudge passes (nudge re-frames the guest scene
    // via LC updateFrameWithSettingsBlock:) until it is.
    // Guarded per window so enforce ticks don't stack chains;
    // geomOK landings (normal switch) never nudge, no flash.
    if (![[LCABHelper sharedHelper]
            geometryIsFullscreenForWindow:vc] ||
        !LCABPadSceneFrameOK(vc)) {
        static const void *kLandingFixKey = &kLandingFixKey;
        NSNumber *lastFix =
            objc_getAssociatedObject(vc, kLandingFixKey);
        NSTimeInterval nowL =
            [NSDate timeIntervalSinceReferenceDate];
        if (!lastFix || nowL - lastFix.doubleValue > 4.0) {
            objc_setAssociatedObject(vc, kLandingFixKey, @(nowL),
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            __weak id weakVC = vc;
            for (NSNumber *delay in @[@0.3, @0.8, @1.5, @3.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                    id win = weakVC;
                    if (!win || gSwitcherShown || gSwitcherFading)
                        return;
                    if (![LCABLiveWindows() containsObject:win])
                        return;
                    LCABHelper *sh = [LCABHelper sharedHelper];
                    [sh forceFullscreenGeometryForWindow:win
                        reason:@"landing-fix"];
                    // v60: push scene frame width to the long
                    // side (1210) even if view geometry already
                    // reads full; nudge re-frames via LC too.
                    if (!LCABPadSceneFrameOK(win)) {
                        NSNumber *des = LCABDesiredOrientation(win);
                        if (des)
                            [sh applyOrientationForWindow:win
                                landscape:
                                    UIInterfaceOrientationIsLandscape(
                                        des.integerValue)];
                    }
                    if (![sh geometryIsFullscreenForWindow:win] ||
                        !LCABPadSceneFrameOK(win))
                        [sh nudgeGuestSceneForWindow:win];
                    [sh forceFullscreenGeometryForWindow:win
                        reason:@"landing-fix-post"];
                    LCABLog(@"landing-fix %@ delay=%.1f ok=%d sceneFrameOK=%d",
                        objc_getAssociatedObject(win,
                            kWindowNameKey) ?: @"?",
                        delay.doubleValue,
                        [sh geometryIsFullscreenForWindow:win],
                        LCABPadSceneFrameOK(win));
                });
            }
        }
    }
    [self install];
    [self bringStripsFront];
}

- (void)resetViewAnimated:(BOOL)animated {
    UIView *view = self.vc.view;
    // v24: already identity/full-alpha (the normal case) -- a 0.45s
    // spring transaction on the guest view only adds hitch.
    if (CGAffineTransformIsIdentity(view.transform) && view.alpha == 1 &&
        view.layer.cornerRadius == 0)
        return;
    void (^block)(void) = ^{
        view.transform = CGAffineTransformIdentity;
        view.alpha = 1;
        view.layer.cornerRadius = 0;
    };
    if (animated) [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.6 options:UIViewAnimationOptionAllowUserInteraction animations:block completion:nil];
    else block();
}

- (void)goHome {
    LCABSetGuestBackdrop(NO); // v29: going home, LC home must show
    [self resetViewAnimated:NO];
    SEL minSel = NSSelectorFromString(@"minimizeWindow");
    if ([self.vc respondsToSelector:minSel])
        ((void (*)(id, SEL))objc_msgSend)(self.vc, minSel);
    else self.vc.view.hidden = YES;
    LCABForceCollapsed();
    [self reassertFloatingButton];
}

- (void)switchBy:(NSInteger)dir {
    NSArray *wins = LCABLiveWindows();
    if (wins.count < 2) { [self resetViewAnimated:YES]; return; }
    NSUInteger idx = [wins indexOfObject:self.vc];
    if (idx == NSNotFound) idx = 0;
    NSInteger next = ((NSInteger)idx + dir + (NSInteger)wins.count) % (NSInteger)wins.count;
    id target = wins[next];
    UIView *cur = self.vc.view;
    UIView *tgt = [(UIViewController *)target view];
    tgt.hidden = NO; tgt.alpha = 1;
    tgt.transform = CGAffineTransformMakeTranslation(dir > 0 ? tgt.bounds.size.width : -tgt.bounds.size.width, 0);
    [tgt.superview bringSubviewToFront:tgt];
    [UIView animateWithDuration:0.42 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0.8 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        tgt.transform = CGAffineTransformIdentity;
        cur.transform = CGAffineTransformMakeTranslation(dir > 0 ? -cur.bounds.size.width : cur.bounds.size.width, 0);
    } completion:^(BOOL finished) {
        cur.hidden = YES;
        cur.transform = CGAffineTransformIdentity;
        cur.alpha = 1;
        LCABForceCollapsed();
        self.vc = target;
        [self reassertFloatingButton];
    }];
}

#pragma mark App switcher cards

// Realtime preview, not a snapshot: the guest window's real view is
// moved into its card and scaled down with a transform. Bounds stay
// fullscreen-size, so the guest scene does not resize/re-layout; the
// remote scene keeps rendering live inside the card. Every original
// value is recorded first and restoreLivePreviews puts each view back
// exactly (superview, z-index, bounds/center, transform, hidden,
// alpha, interaction) on every exit path: tap card, tap background,
// swipe-close, + picker, rotation, crash cleanup.
// v17: disabling only the preview root view was NOT enough -- the
// remote guest scene kept receiving touches (app operable inside its
// card) and card gestures never fired. Disable interaction on the
// whole subtree, recording every original value for exact restore.
- (void)disableInteractionRecursively:(UIView *)view into:(NSMutableArray *)records {
    if (!view) return;
    LCABWeakWindowRef *ref = [LCABWeakWindowRef new];
    ref.object = view;
    [records addObject:@{@"ref": ref,
                         @"enabled": @(view.userInteractionEnabled)}];
    view.userInteractionEnabled = NO;
    // v28: shallow only (root + direct subviews). The full-subtree
    // walk allocated a record dict + wrapper per view in every
    // guest hierarchy on switcher open and restore. It is also
    // redundant now: the switcher lives in its own window above the
    // guest scenes and the card shield is the topmost hit target,
    // so touches cannot reach the preview subtree at all.
    for (UIView *sub in view.subviews) {
        LCABWeakWindowRef *subRef = [LCABWeakWindowRef new];
        subRef.object = sub;
        [records addObject:@{@"ref": subRef,
                             @"enabled": @(sub.userInteractionEnabled)}];
        sub.userInteractionEnabled = NO;
    }
    for (UIGestureRecognizer *gr in view.gestureRecognizers)
        gr.enabled = NO;
}

- (BOOL)attachLivePreviewOfWindow:(id)vc intoCard:(UIView *)card size:(CGSize)size {
    UIView *view = [(UIViewController *)vc view];
    if (!view || !view.superview) return NO;
    CGSize origSize = view.bounds.size;
    if (origSize.width < 10 || origSize.height < 10) return NO;
    if (!self.previewRecords) self.previewRecords = [NSMutableArray array];
    for (NSDictionary *rec in self.previewRecords)
        if (rec[@"vc"] == vc) return YES; // already attached
    LCABWeakWindowRef *superRef = [LCABWeakWindowRef new];
    superRef.object = view.superview;
    // v19 parent fix: v17 moved the guest VC's view into the switcher
    // window, whose root is a plain UIViewController, while the VC's
    // parent stayed LC's UIHostingController. UIKit containment
    // validation then threw on every floating tap ("child view
    // controller should have parent <UIViewController> but actual
    // parent is <UIHostingController>"), caught as showSwitcher
    // failed, so the switcher never opened. Do a proper containment
    // transfer: detach from the original parent, become a child of
    // the switcher root while the view lives in the card, and
    // restoreLivePreviews transfers back to the original parent.
    UIViewController *guestVC = (UIViewController *)vc;
    UIViewController *origParent = guestVC.parentViewController;
    UIViewController *switcherRoot =
        (gSwitcherWindow && !gSwitcherWindow.hidden)
            ? gSwitcherWindow.rootViewController : nil;
    BOOL transferParent = switcherRoot && origParent != switcherRoot;
    LCABWeakWindowRef *parentRef = [LCABWeakWindowRef new];
    parentRef.object = origParent;
    NSMutableArray *disabledViews = [NSMutableArray array];
    // v25 simultaneous operation: leave the whole preview subtree
    // operable inside its card; otherwise disable as before.
    if (!LCABSwitcherOperateEnabled())
        [self disableInteractionRecursively:view into:disabledViews];
    NSDictionary *previewRecord = @{
        @"vc": vc,
        @"superviewRef": superRef,
        @"parentRef": parentRef,
        @"transferParent": @(transferParent),
        @"index": @([view.superview.subviews indexOfObject:view]),
        @"bounds": [NSValue valueWithCGRect:view.bounds],
        @"center": [NSValue valueWithCGPoint:view.center],
        @"transform": [NSValue valueWithCGAffineTransform:view.transform],
        @"hidden": @(view.hidden),
        @"alpha": @(view.alpha),
        @"autoresizingMask": @(view.autoresizingMask),
        @"tamic": @(view.translatesAutoresizingMaskIntoConstraints),
        @"userInteractionEnabled": @(view.userInteractionEnabled),
        @"cornerRadius": @(view.layer.cornerRadius),
        @"anchorPoint": [NSValue valueWithCGPoint:
            view.layer.anchorPoint],
        @"disabledViews": disabledViews,
    };
    [self.previewRecords addObject:previewRecord];
    if (transferParent) {
        // v20 order fix: v19 called removeFromParentViewController
        // while the guest view was STILL in the original hierarchy
        // (windowHostingView under LC's UIHostingController), so
        // UIKit never cleared the parent; the following
        // addChildViewController: then threw "should have parent
        // <UIHostingController> but requested parent is
        // <UIViewController>" on every tap (2026-12-26 04:15 log).
        // Canonical removal order: willMove nil, remove the VIEW
        // from its superview, THEN removeFromParentViewController.
        NSString *winName =
            objc_getAssociatedObject(vc, kWindowNameKey) ?: @"?";
        [guestVC willMoveToParentViewController:nil];
        [view removeFromSuperview];
        [guestVC removeFromParentViewController];
        if (guestVC.parentViewController) {
            // Parent still stuck: addChild would throw and kill the
            // whole switcher. Abort this preview instead (icon
            // placeholder card), put the view back exactly where it
            // was, restore interaction, drop the record.
            LCABLog(@"preview parent transfer stuck %@, aborting preview",
                winName);
            [self.previewRecords removeObject:previewRecord];
            UIView *origSuper =
                [(LCABWeakWindowRef *)previewRecord[@"superviewRef"] object];
            if (origSuper) {
                NSUInteger idx = MIN(
                    [previewRecord[@"index"] unsignedIntegerValue],
                    origSuper.subviews.count);
                [origSuper insertSubview:view atIndex:idx];
            }
            for (NSDictionary *d in disabledViews) {
                UIView *dv = [(LCABWeakWindowRef *)d[@"ref"] object];
                if (!dv) continue;
                dv.userInteractionEnabled = [d[@"enabled"] boolValue];
                for (UIGestureRecognizer *gr in dv.gestureRecognizers)
                    gr.enabled = YES;
            }
            return NO;
        }
        [switcherRoot addChildViewController:guestVC];
        
    }
    [card addSubview:view];
    if (transferParent)
        [guestVC didMoveToParentViewController:switcherRoot];
    view.autoresizingMask = UIViewAutoresizingNone;
    // Operate mode: touches reach the app inside its card (header
    // shield + gesture gating keep switch/close on the header).
    view.userInteractionEnabled = LCABSwitcherOperateEnabled();
    view.hidden = NO;                // background apps render live too
    view.alpha = 1;
    // v51: scale around center with zero bounds origin, or a
    // stale anchor/bounds-origin residue shifts the preview
    // and the restored fullscreen view alike.
    view.layer.anchorPoint = CGPointMake(0.5, 0.5);
    view.layer.transform = CATransform3DIdentity;
    view.transform = CGAffineTransformIdentity;
    // v61: preview by the guest's EFFECTIVE orientation bounds.
    // A landscape task (game mode) whose decorated view still
    // reads portrait 402x874 scaled into a wide card as a tiny
    // vertical strip in the middle (06:08 screenshot). Swap to
    // 874x402 so the scale fills the wide card, origin 0,
    // centred; inner pinned layers follow the bounds change
    // and the guest re-lays-out landscape. Portrait tasks and
    // iPad keep their real bounds.
    // v62: some guests do NOT adapt to landscape (06:14
    // screenshot: 番茄小说 fills the wide card, 3uFPSync stays
    // a small portrait block at the top-left with big black
    // right/bottom). Their presentation view bounds are still
    // portrait while the desired orientation is landscape.
    // Swapping the decorated bounds then scales that portrait
    // content by cardW/874 and pins it top-left. Detect the
    // guest's ACTUAL content orientation from the presentation
    // view bounds (fallback: scene settings frame); on
    // mismatch keep the real portrait bounds and aspect-fit
    // centred, so the preview fills the card HEIGHT at its
    // true portrait ratio instead of a small top-left block.
    // v66 iPad preview (06:31 screenshot: 3 tasks + plus,
    // 2x2, preview small at left, card right side black):
    // decorated bounds read fullscreen landscape, but the
    // guest's actual content (presentation/content view) can
    // be narrower / portrait and pinned left inside it.
    // Scaling the whole decorated view then shrinks that
    // content and leaves it off-centre. Measure the actual
    // content rect in decorated coordinates, aspect-fit
    // THAT rect centred in the card (fills card height or
    // width, whichever binds; portrait guest centred in a
    // landscape card), and offset the view centre so the
    // content rect -- not the decorated frame -- is centred.
    CGSize effSize = origSize;
    CGRect contentRect = CGRectMake(0, 0, origSize.width, origSize.height);
    if (LCABIsPad()) {
        // v79: actual content rect (portrait guest stays
        // portrait inside a landscape decorated view);
        // centre THAT rect in the card, complete, no crop,
        // no offset. Card ratio follows the same rect in
        // the grid layout, so the preview fills the card.
        contentRect = LCABGuestContentRect(vc);
        effSize = contentRect.size;
    }
    // v82: aspect-FIT everywhere (user 07:16: v80 fill
    // cropped too much; every picture must be complete --
    // equal ratio, no stretch, no crop, centred). Scale by
    // MIN so the whole content rect fits inside the card;
    // the card itself follows the guest ratio on iPad, so
    // the complete preview fills it. Phone unchanged.
    CGFloat scale = MIN(size.width / MAX(effSize.width, 1),
                        size.height / MAX(effSize.height, 1));
    view.bounds = CGRectMake(0, 0, origSize.width, origSize.height);
    CGPoint contentCenter = CGPointMake(
        CGRectGetMidX(contentRect), CGRectGetMidY(contentRect));
    view.center = CGPointMake(
        size.width / 2 - scale * (contentCenter.x - origSize.width / 2),
        size.height / 2 - scale * (contentCenter.y - origSize.height / 2));
    if (LCABIsPad())
        LCABLog(@"preview pad %@ orig=%.0fx%.0f content=%.0fx%.0f@%.0f,%.0f "
                @"card=%.0fx%.0f scale=%.3f",
            objc_getAssociatedObject(vc, kWindowNameKey) ?: @"?",
            origSize.width, origSize.height,
            contentRect.size.width, contentRect.size.height,
            contentRect.origin.x, contentRect.origin.y,
            size.width, size.height, scale);
    view.transform = CGAffineTransformMakeScale(scale, scale);
    view.layer.cornerRadius = 0; // card clips to its rounded corners
    // Moving the view nilled LC's scene delegate (v34); put it back
    // so host-scene diffs keep reaching this guest in the card too.
    [self restoreGuestSceneDelegateForWindow:vc];
    return YES;
}

// v22: a closed window's preview must NOT be restored home.
// Drop its record, detach view + parent (canonical order), and
// leave the dead view hidden and out of every hierarchy.
- (void)discardPreviewForWindow:(id)vc {
    if (![vc isKindOfClass:[UIViewController class]]) return;
    NSDictionary *found = nil;
    for (NSDictionary *rec in self.previewRecords)
        if (rec[@"vc"] == vc) { found = rec; break; }
    if (found) [self.previewRecords removeObject:found];
    UIViewController *guestVC = (UIViewController *)vc;
    UIView *view = guestVC.view;
    [guestVC willMoveToParentViewController:nil];
    [view removeFromSuperview];
    if (guestVC.parentViewController)
        [guestVC removeFromParentViewController];
    view.hidden = YES;
    view.alpha = 0;
    view.userInteractionEnabled = NO;
    LCABLog(@"discard preview %@ record=%d parent=%@",
        objc_getAssociatedObject(vc, kWindowNameKey) ?: @"?",
        found != nil,
        guestVC.parentViewController
            ? NSStringFromClass([guestVC.parentViewController class])
            : @"nil");
}

- (void)restoreLivePreviews {
    if (!self.previewRecords.count) return;
    NSArray *records = [self.previewRecords copy];
    self.previewRecords = nil; // clear first: idempotent, no re-entry
    // Re-insert in original z-order so stacking is unchanged.
    records = [records sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        return [a[@"index"] compare:b[@"index"]];
    }];
    for (NSDictionary *rec in records) {
        id vc = rec[@"vc"];
        UIView *view = [(UIViewController *)vc view];
        if (!view) continue;
        UIView *superview = [(LCABWeakWindowRef *)rec[@"superviewRef"] object]
            ?: gFloatingButton.superview;
        // v19: undo the containment transfer before the view goes
        // home, so parent and view hierarchy agree again (original
        // parent is LC's UIHostingController). addChild first, then
        // insert the view, then didMove -- same order as attach.
        UIViewController *guestVC = (UIViewController *)vc;
        UIViewController *origParent =
            [(LCABWeakWindowRef *)rec[@"parentRef"] object];
        BOOL transferParent = [rec[@"transferParent"] boolValue] &&
            guestVC.parentViewController &&
            guestVC.parentViewController != origParent;
        if (transferParent) {
            // v20: same canonical order as attach -- view out of the
            // card FIRST, then removeFromParentViewController, or
            // the parent (switcher root) never clears and addChild
            // back to LC's UIHostingController throws the mirrored
            // requested-parent mismatch.
            NSString *winName =
                objc_getAssociatedObject(vc, kWindowNameKey) ?: @"?";
            [guestVC willMoveToParentViewController:nil];
            [view removeFromSuperview];
            [guestVC removeFromParentViewController];
            if (!guestVC.parentViewController && origParent)
                [origParent addChildViewController:guestVC];
            else if (guestVC.parentViewController)
                LCABLog(@"preview parent restore stuck %@ parent=%@",
                    winName,
                    NSStringFromClass(
                        [guestVC.parentViewController class]));
        }
        if (superview) {
            NSUInteger idx = MIN([rec[@"index"] unsignedIntegerValue],
                                 superview.subviews.count);
            [superview insertSubview:view atIndex:idx];
        } else {
            [view removeFromSuperview];
        }
        if (transferParent && origParent &&
            guestVC.parentViewController == origParent)
            [guestVC didMoveToParentViewController:origParent];
        view.autoresizingMask = [rec[@"autoresizingMask"] unsignedIntegerValue];
        view.translatesAutoresizingMaskIntoConstraints = [rec[@"tamic"] boolValue];
        // v51: do NOT faithfully restore a recorded transform/
        // bounds/center -- if attach captured an offset or
        // preview-scaled state, exact restore put the guest
        // back right-bottom half-screen with geomOK=1 (bounds
        // size was fullscreen). Windows are fullscreen by
        // design: origin 0, host size, identity, anchor .5.
        view.layer.anchorPoint = CGPointMake(0.5, 0.5);
        view.layer.transform = CATransform3DIdentity;
        view.transform = CGAffineTransformIdentity;
        CGSize hostSz = superview ? superview.bounds.size
                                  : [rec[@"bounds"] CGRectValue].size;
        if (hostSz.width > 10 && hostSz.height > 10) {
            view.bounds = CGRectMake(0, 0,
                hostSz.width, hostSz.height);
            view.frame = CGRectMake(0, 0,
                hostSz.width, hostSz.height);
        } else {
            view.bounds = [rec[@"bounds"] CGRectValue];
            view.center = [rec[@"center"] CGPointValue];
        }
        view.alpha = [rec[@"alpha"] doubleValue];
        view.hidden = [rec[@"hidden"] boolValue];
        view.userInteractionEnabled = [rec[@"userInteractionEnabled"] boolValue];
        for (NSDictionary *d in rec[@"disabledViews"]) {
            UIView *dv = [(LCABWeakWindowRef *)d[@"ref"] object];
            if (!dv) continue;
            // v24: skip same-value sets over the whole subtree.
            BOOL en = [d[@"enabled"] boolValue];
            if (dv.userInteractionEnabled != en)
                dv.userInteractionEnabled = en;
            for (UIGestureRecognizer *gr in dv.gestureRecognizers)
                if (!gr.enabled) gr.enabled = YES;
        }
        view.layer.cornerRadius = [rec[@"cornerRadius"] doubleValue];
        // Let LC re-run its own layout now the view is home again
        // (it was suppressed while the view lived inside a card).
        // v28: only the visible window needs LC's layout pass now;
        // background windows keep their exact restored bounds and
        // get laid out when they next come front. Running it for
        // every window stacked layout work into the switch frame.
        [self restoreGuestSceneDelegateForWindow:vc];
        // v37 flash: updateVerticalConstraints makes LC diff the
        // guest scene frame/settings, and a re-diffed remote scene
        // renders black ~200ms (the landing black frames). The
        // restored bounds/center are already exact; only ask LC
        // to lay out when the view is NOT fullscreen-size.
        CGSize hostSize = superview ? superview.bounds.size
                                    : CGSizeZero;
        BOOL fullscreenSize = hostSize.width > 10 &&
            fabs(view.bounds.size.width - hostSize.width) < 2 &&
            fabs(view.bounds.size.height - hostSize.height) < 2;
        if (!view.hidden && !fullscreenSize) {
            SEL upd = NSSelectorFromString(@"updateVerticalConstraints");
            if ([vc respondsToSelector:upd])
                ((void (*)(id, SEL))objc_msgSend)(vc, upd);
        }
    }
}

- (UIImage *)iconForWindow:(id)vc {
    // Was: [dock valueForKey:@"apps"] -- MultitaskDockManager.apps is a
    // Swift property with no @objc getter, so KVC ivar access segfaulted
    // (2026-12-26 03:33:18). Look the icon up from installed-app info
    // matched by the window name captured at init instead; every step
    // is a checked ObjC selector call, failure = letter placeholder.
    @try {
        NSString *name = objc_getAssociatedObject(vc, kWindowNameKey);
        if (![name isKindOfClass:[NSString class]] || !name.length)
            name = [(UIViewController *)vc title];
        if (!name.length) return nil;
        // v28: icon cache. scanInstalledApps has only a 5s cache, so
        // opening the switcher usually re-scanned the Applications
        // folders and re-initialized every LCAppInfo (20+ apps) on
        // the main thread before the first card could render --
        // the open-switcher hitch. Icons don't change; cache them
        // by name for the life of the process.
        static NSMutableDictionary *iconCache;
        if (!iconCache) iconCache = [NSMutableDictionary dictionary];
        UIImage *cached = iconCache[name];
        if (cached) return cached;
        for (id info in [self scanInstalledApps]) {
            if (![LCABGetStr(info, @"displayName") isEqualToString:name]) continue;
            SEL sel = NSSelectorFromString(@"iconIsDarkIcon:");
            if ([info respondsToSelector:sel]) {
                UIImage *img = ((id (*)(id, SEL, BOOL))objc_msgSend)(info, sel, NO);
                if ([img isKindOfClass:[UIImage class]]) {
                    iconCache[name] = img;
                    return img;
                }
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

- (UIView *)cardForWindow:(id)vc size:(CGSize)size {
    return [self cardForWindow:vc size:size headerHeight:44];
}
- (UIView *)cardForWindow:(id)vc size:(CGSize)size
             headerHeight:(CGFloat)headerH {
    // container: header (icon+name) on top, rounded snapshot card below
    // Grid cards are smaller, so the header shrinks with them.
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size.width, size.height + headerH)];
    objc_setAssociatedObject(container, kCardHeaderHKey, @(headerH),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGFloat iconSize = MAX(headerH - 14, 18);
    BOOL padCard = [UIDevice currentDevice].userInterfaceIdiom ==
        UIUserInterfaceIdiomPad;
    // Native iPad switcher: modest corner radius, not phone-pill.
    CGFloat radius = padCard ? MIN(18, MAX(12, size.width * 0.045))
                             : MIN(30, MAX(14, size.width * 0.16));
    NSString *title = objc_getAssociatedObject(vc, kWindowNameKey);
    if (![title isKindOfClass:[NSString class]] || !title.length)
        title = [(UIViewController *)vc title];
    if (![title isKindOfClass:[NSString class]] || !title.length) title = @"App";
    UIImage *icon = [self iconForWindow:vc];
    UIView *iconView;
    if (icon) {
        // LC icons carry a white border: oversize the image inside a
        // clipping container so the border is cropped off (v19).
        UIView *wrap = [[UIView alloc] initWithFrame:
            CGRectMake(2, (headerH - iconSize) / 2, iconSize, iconSize)];
        wrap.layer.cornerRadius = iconSize * 0.27;
        wrap.layer.masksToBounds = YES;
        UIImageView *iv = [[UIImageView alloc] initWithImage:icon];
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.frame = CGRectInset(wrap.bounds, -2.5, -2.5);
        [wrap addSubview:iv];
        iconView = wrap;
    } else {
        UILabel *l = [[UILabel alloc] init];
        l.text = title.length ? [title substringToIndex:1] : @"A";
        l.textColor = [UIColor whiteColor];
        l.textAlignment = NSTextAlignmentCenter;
        l.font = [UIFont boldSystemFontOfSize:iconSize * 0.53];
        l.backgroundColor = [UIColor systemBlueColor];
        iconView = l;
    }
    if (!icon) {
        iconView.frame = CGRectMake(2, (headerH - iconSize) / 2,
                                    iconSize, iconSize);
        iconView.layer.cornerRadius = iconSize * 0.27;
        iconView.layer.masksToBounds = YES;
    }
    iconView.userInteractionEnabled = NO;
    [container addSubview:iconView];
    // v56 memory pill at the preview's bottom-left corner: the
    // header is icon+name only (v55 pill pressed on the title of
    // the next overlapped card). Dark-grey, no lighting, touches
    // pass through (never blocks tap/long-press/operate).
    CGFloat pillW = 58;
    CGFloat pillH = headerH >= 44 ? 22 : 19;
    UILabel *name = [[UILabel alloc] initWithFrame:
        CGRectMake(iconSize + 10, (headerH - 30) / 2,
                   MAX(size.width - iconSize - 14, 30), 30)];
    name.text = title;
    name.textColor = [UIColor whiteColor];
    name.font = [UIFont systemFontOfSize:headerH >= 44 ? 16 : 13.5
                                  weight:UIFontWeightMedium];
    name.lineBreakMode = NSLineBreakByTruncatingTail;
    name.userInteractionEnabled = NO;
    [container addSubview:name];
    UIView *memPill = [[UIView alloc] initWithFrame:
        CGRectMake(8, headerH + size.height - pillH - 8, pillW, pillH)];
    memPill.userInteractionEnabled = NO;
    memPill.backgroundColor = [UIColor colorWithWhite:0.16 alpha:0.92];
    memPill.layer.cornerRadius = pillH / 2;
    memPill.layer.borderWidth = 0.5;
    memPill.layer.borderColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.14].CGColor;
    UILabel *memLabel = [[UILabel alloc] initWithFrame:memPill.bounds];
    memLabel.text = @"--";
    memLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.88];
    memLabel.font = [UIFont monospacedDigitSystemFontOfSize:
        headerH >= 44 ? 11.5 : 10.5 weight:UIFontWeightMedium];
    memLabel.textAlignment = NSTextAlignmentCenter;
    memLabel.userInteractionEnabled = NO;
    [memPill addSubview:memLabel];
    [container addSubview:memPill];
    objc_setAssociatedObject(container, kCardWindowKey, vc,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(container, kCardMemoryLabelKey, memLabel,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, headerH, size.width, size.height)];
    card.tag = 9774; // v26: inner live card, zoomed to fullscreen on tap
    card.backgroundColor = [UIColor colorWithWhite:0.12 alpha:1];
    card.layer.cornerRadius = radius;
    card.layer.masksToBounds = YES;
    card.layer.borderWidth = 0.5;
    card.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.18].CGColor;
    // Realtime preview: move the real window view into the card,
    // transform-scaled (no snapshot, no guest resize). Big-icon
    // placeholder only if the view cannot be attached.
    if (![self attachLivePreviewOfWindow:vc intoCard:card size:size] && icon) {
        UIImageView *big = [[UIImageView alloc] initWithImage:icon];
        big.contentMode = UIViewContentModeScaleAspectFit;
        CGFloat s = MIN(size.width, size.height) * 0.32;
        big.frame = CGRectMake((size.width - s) / 2, (size.height - s) / 2, s, s);
        big.layer.cornerRadius = s * 0.22;
        big.layer.masksToBounds = YES;
        big.layer.contentsRect = CGRectMake(0.07, 0.07, 0.86, 0.86);
        big.userInteractionEnabled = NO;
        [card addSubview:big];
    }
    // Touch shield: card preview is view-only, never operable.
    // Root view interaction is already NO, but the remote guest
    // scene can still receive touches through the hosting
    // controller; a clear shield on top absorbs them (container
    // tap/pan gestures still fire from ancestor recognizers).
    [container addSubview:card];
    // Shield over the WHOLE container (header + card), topmost:
    // absorbs every touch so nothing reaches the guest scene;
    // container tap/pan ancestor recognizers still fire.
    // v25 operate mode: shield covers ONLY the header, so the card
    // body operates the app while header tap/pan still switch/close.
    BOOL operate = LCABSwitcherOperateEnabled();
    UIView *shield = [[UIView alloc] initWithFrame:operate
        ? CGRectMake(0, 0, size.width, headerH) : container.bounds];
    shield.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.01];
    shield.autoresizingMask = operate
        ? UIViewAutoresizingFlexibleWidth
        : (UIViewAutoresizingFlexibleWidth |
           UIViewAutoresizingFlexibleHeight);
    shield.userInteractionEnabled = YES;
    // v23: exclusiveTouch=YES blocks touch delivery to other views
    // in the window -- including the switcher scroll view's pan --
    // so horizontal card scrolling died (左右滑动没了). The shield
    // only needs to be the hit-test target; ancestor recognizers
    // (card tap/pan, scroll pan) still receive the touch.
    shield.exclusiveTouch = NO;
    [container addSubview:shield];
    // v57 iPad: memory pill was added before the card, so the
    // card covered it; bring it front (touch-transparent).
    // Phone z-order unchanged.
    [container bringSubviewToFront:memPill]; // v61: phone too
    container.layer.shadowColor = [UIColor blackColor].CGColor;
    container.layer.shadowOpacity = 0.32;
    container.layer.shadowRadius = 10;
    container.layer.shadowOffset = CGSizeMake(0, 8);
    // Explicit shadowPath avoids expensive offscreen shadow rendering
    // on every scroll frame (main cause of switcher scroll jank).
    container.layer.shadowPath = [UIBezierPath
        bezierPathWithRoundedRect:CGRectMake(0, headerH, size.width, size.height)
                     cornerRadius:radius].CGPath;
    return container;
}

- (void)showSwitcher {
    if (self.switcherShown || gSwitcherShown) return;
    self.switcherShown = YES;
    gSwitcherShown = YES;
    // v90 iPad: floating ball stays up in the switcher
    // (tap opens the picker); phone hides it as before.
    if (LCABIsPad()) {
        [self untuckFloatingAnimated:NO];
        gFloatingButton.hidden = NO;
        gFloatingButton.alpha = 0.95;
        if (gFloatingWindow) gFloatingWindow.hidden = NO;
    } else {
        gFloatingButton.hidden = YES;
    }
    [self resetViewAnimated:NO];
    // v17: switcher lives in its OWN window above the guest scene
    // windows. Inside LC's hosting view the remote guest scene still
    // received touches through the card (app operable, swipe-up dead).
    // A window at Alert+5 (below floating/settings +10) intercepts
    // every touch first; preview views move into it and restore home.
    UIView *host = nil;
    UIWindowScene *scene = self.vc.view.window.windowScene;
    if (!scene) {
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes)
            if ([sc isKindOfClass:[UIWindowScene class]]) {
                scene = (UIWindowScene *)sc;
                if (scene.keyWindow) break;
            }
    }
    if (scene) {
        if (!gSwitcherWindow || gSwitcherWindow.windowScene != scene) {
            gSwitcherWindow = [[UIWindow alloc] initWithWindowScene:scene];
            gSwitcherWindow.windowLevel = UIWindowLevelAlert + 5;
            gSwitcherWindow.backgroundColor = [UIColor clearColor];
            UIViewController *root = [UIViewController new];
            root.view.backgroundColor = [UIColor clearColor];
            gSwitcherWindow.rootViewController = root;
        }
        // v58: scene coordinate space (see floating install):
        // keyWindow.bounds on iPad can exceed the visible
        // scene, pushing the card group / hint / clear button
        // right with a big empty band on the left.
        gSwitcherWindow.frame = scene.coordinateSpace.bounds;
        gSwitcherWindow.rootViewController.view.frame =
            gSwitcherWindow.bounds;
        gSwitcherWindow.hidden = NO;
        host = gSwitcherWindow.rootViewController.view;
    }
    if (!host) host = self.vc.view.superview ?: self.vc.view.window;
    if (!host || host.bounds.size.width < 10 || host.bounds.size.height < 10) {
        self.switcherShown = NO; gSwitcherShown = NO;
        gSwitcherWindow.hidden = YES;
        [self reassertFloatingButton];
        return;
    }
    UIView *overlay = [[UIView alloc] initWithFrame:host.bounds];
    overlay.tag = 9771; // v90: pad floating-ball visibility key
    self.overlay = overlay; // tracked early so crash-cleanup can remove it
    self.cards = [NSMutableArray array];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // v37: opaque from the first frame. The old alpha=0 -> 0.24s
    // fade-in ran over the black guest backdrop (guest views had
    // already been extracted into cards), i.e. fade FROM black --
    // half of the 切换闪一下. No fade-in at all now.
    overlay.backgroundColor = [UIColor colorWithWhite:0.05 alpha:1];
    overlay.opaque = YES;
    overlay.alpha = 1;
    UIVisualEffectView *blur = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    blur.frame = overlay.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [overlay addSubview:blur];
    UIView *dim = [[UIView alloc] initWithFrame:overlay.bounds];
    dim.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.28];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    dim.userInteractionEnabled = NO;
    [overlay addSubview:dim];
    UITapGestureRecognizer *tapBg = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissSwitcherFromBackgroundTap)];
    tapBg.delegate = self;
    overlay.tag = 9771;
    blur.tag = 9772;
    [overlay addGestureRecognizer:tapBg];
    // Present the opaque backdrop BEFORE extracting guest views
    // into cards: if any synchronous step commits a frame
    // mid-build, it presents the switcher backdrop, never the
    // black hosting view with the app already extracted.
    [host addSubview:overlay];
    gZoomHandoffGen++; // cancel any pending zoom/dismiss mask fade

    NSArray *wins = LCABLiveWindows();
    // v37 FLASH ROOT CAUSE (frame analysis 2026-12-26 05:01 video:
    // exactly 6 black frames @30fps + fade ramp, every open and
    // every switch landing): v31 nudged EVERY guest scene here --
    // willActivate + scene-settings diff + layoutIfNeeded per
    // window. That re-activates each guest scene, and a
    // re-activating remote scene renders black for ~200ms. The
    // current app blacked fullscreen before the switcher faded
    // in. Foreground recovery already nudges all windows; opening
    // the switcher must not touch guest scenes at all. Dead/black
    // windows are handled by the sweeper, not by blanket nudges.
    // iOS native app-switcher: smaller cards, screen aspect ratio,
    // heavily overlapped like the system switcher (step << cardW).
    // v25 grid layout (settings): every app plus the + card on ONE
    // screen, side by side and stacked, sized to fit, no scrolling.
    BOOL pad = LCABIsPadSize(host.bounds.size);
    // v61 game mode (phone): GLOBAL. ON = every task landscape,
    // switcher forced grid of wide cards, switcher itself stays
    // portrait (host interface bounds). OFF = all portrait +
    // user layout. A legacy single landscape task (pre-v61
    // stored orientation) also forces grid so its wide card
    // never sits in the horizontal row (06:08 screenshot).
    BOOL gameMode = NO; // v66 deleted
    BOOL anyLandscape = NO; // v66: phone cards always portrait
    BOOL grid = LCABEffectiveGridEnabled(host.bounds.size) ||
                gameMode || (!pad && anyLandscape);
    CGFloat headerH = 44;
    CGFloat aspect = host.bounds.size.height / MAX(host.bounds.size.width, 1);
    CGFloat cardW, cardH;
    NSInteger gridCols = 1, gridRows = 1;
    CGFloat gridGap = 12, gridOriginY = 0;
    CGFloat padCellW = 0, padCellH = 0, padBottomRowH = 0;
    BOOL padRow = NO;
    CGFloat step = 0, sideInset = 0;
    CGFloat leftInset = 0, rightInset = 0, totalContentW = 0;
    NSMutableArray *cardSizes = [NSMutableArray array];
    NSMutableArray *cardFrames = [NSMutableArray array];
    NSMutableArray *padSizes = nil; // v79 per-card iPad sizes
    NSUInteger totalCells = wins.count + 1; // apps + plus card
    if (pad) {
        // v58: card ratio = guest REAL ratio. Current guest
        // first, then any guest; wide clamp only against
        // degenerate mid-animation sizes. (v60 pad unchanged)
        aspect = 874.0 / 402.0;
        NSMutableArray *ordered = [NSMutableArray array];
        if (self.vc && [wins containsObject:self.vc])
            [ordered addObject:self.vc];
        [ordered addObjectsFromArray:wins];
        for (id win in ordered) {
            CGSize gs = [(UIViewController *)win view].bounds.size;
            // Actual guest content ratio (presentation/content
            // view), not just decorated fullscreen bounds.
            @try {
                id sceneVC = LCABGetObj(win, @"appSceneVC");
                id cvObj = LCABGetObj(sceneVC, @"contentView");
                id presObj = LCABGetObj(
                    LCABGetObj(sceneVC, @"presenter"),
                    @"presentationView");
                UIView *inner = nil;
                if ([presObj isKindOfClass:[UIView class]] &&
                    presObj != cvObj)
                    inner = (UIView *)presObj;
                else if ([cvObj isKindOfClass:[UIView class]])
                    inner = (UIView *)cvObj;
                if (inner && inner.bounds.size.width > 10 &&
                    inner.bounds.size.height > 10)
                    gs = inner.bounds.size;
            } @catch (__unused NSException *e) {}
            if (gs.width > 10 && gs.height > 10) {
                aspect = MIN(MAX(gs.height / gs.width, 0.42), 2.4);
                break;
            }
        }
        if (!grid) {
            CGFloat roomH = host.bounds.size.height -
                host.safeAreaInsets.top - host.safeAreaInsets.bottom -
                56 - 76 - headerH;
            cardH = MAX(roomH, 200) * MIN(LCABCardScale(), 1.0);
            if (wins.count < 4) {
                CGFloat cells = wins.count + 1;
                CGFloat gap = 14;
                CGFloat wByWidth = (host.bounds.size.width - 24 -
                    (cells - 1) * gap) / cells;
                cardH = MIN(cardH, MAX(wByWidth, 80) * aspect);
            }
            cardW = cardH / aspect;
            CGFloat maxW = host.bounds.size.width * 0.92;
            if (cardW > maxW) { cardW = maxW; cardH = cardW * aspect; }
        } else {
            // v79 iPad ratio rule (user 07:09): portrait
            // guest = portrait card, landscape guest =
            // landscape card. Card follows THAT guest's
            // actual content ratio, aspect-fit inside its
            // grid cell and centred; preview complete,
            // centred, no crop, no offset (1/2/4 tasks
            // alike). Plus occupies the next grid cell,
            // same size as the first task card, never a
            // wide strip. Few tasks = big cells.
            // v87: 3+ tasks贴边, gap 2; 1-2 tasks定版不动
            // v88: plus = small round ball bottom-left, no
            // grid cell; tasks alone fill the grid edge to edge.
            totalCells = MAX(wins.count, 1);
            gridGap = 2;
            CGFloat availW = MAX(host.bounds.size.width, 100);
            CGFloat availTop = host.safeAreaInsets.top + 2;
            CGFloat availH = MAX(host.bounds.size.height - availTop -
                host.safeAreaInsets.bottom - 62, 200);
            // v83: slimmer header so cards take the height.
            // v89: 2x2 (3-4 tasks) header 20, cards taller.
            headerH = (totalCells >= 3 && totalCells <= 4)
                ? 20 : 24;
            // v81: 1 task (2 cells) follows the 2-task rule --
            // task fills the top row full-width, plus shrinks
            // and centres on the row below; never side-by-side
            // with a big plus card (user 07:14 screenshot).
            if (totalCells <= 2) gridCols = (NSInteger)totalCells;
            else if (totalCells <= 4) gridCols = 2;
            else if (totalCells <= 9) gridCols = 3;
            else gridCols = 4;
            gridRows = ((NSInteger)totalCells + gridCols - 1) /
                       gridCols;
            padCellW = MAX((availW -
                (gridCols - 1) * gridGap) / gridCols, 60);
            // v83 (user 07:20: 2 tasks, cards small, big empty
            // middle): 1-2 tasks no longer split the height
            // evenly with the plus row. Task cards grow to the
            // full cell width / ~60%+ screen height (complete,
            // equal ratio, no crop), the plus row sits tight
            // under them and takes ALL remaining height, so the
            // whole block fills availH with no empty band.
            // 3+ tasks: equal rows already fill availH.
            BOOL padFewTasks = NO; // v88 plus ball, no plus row
            CGFloat cellH;
            if (padFewTasks) {
                // Provisional: reserve only a short plus row;
                // final row heights are set from the actual
                // fitted card height below.
                cellH = MAX(availH - 150 - gridGap, 200);
            } else {
                cellH = MAX((availH -
                    (gridRows - 1) * gridGap) / gridRows, 80);
            }
            padCellH = cellH;
            gridOriginY = availTop;
            padSizes = [NSMutableArray array];
            // v82: card follows THAT guest's actual content
            // ratio, aspect-fit inside its cell and centred
            // (frame below centres both axes); preview
            // aspect-fits complete -- no stretch, no crop
            // (user 07:16, reverting v80 fill-the-cell).
            // Layouts: 1 task = big card top row, plus
            // shrunk centred below; 2 tasks = top row, plus
            // shrunk centred below; 3+ tasks = plus follows
            // the grid in the next cell, first-card size.
            for (NSUInteger i = 0; i < totalCells; i++) {
                CGFloat cellCardH = MAX(cellH - headerH, 60);
                CGSize f = CGSizeMake(padCellW, cellCardH);
                if (i < wins.count) {
                    CGRect cr = LCABGuestContentRect(wins[i]);
                    if (cr.size.width > 10 &&
                        cr.size.height > 10) {
                        CGFloat fit = MIN(
                            padCellW / cr.size.width,
                            cellCardH / cr.size.height);
                        f = CGSizeMake(cr.size.width * fit,
                                       cr.size.height * fit);
                    }
                } else if (padFewTasks) {
                    // v83: plus fills the remaining row height
                    // (set below from actual task card height),
                    // centred; provisional size replaced there.
                    f = CGSizeMake(availW * 0.4, 150);
                } else if (padSizes.count) {
                    // 3+ tasks: plus = next grid cell,
                    // same size as the first task card.
                    f = [padSizes[0] CGSizeValue];
                }
                [padSizes addObject:
                    [NSValue valueWithCGSize:f]];
            }
            if (padFewTasks) {
                CGFloat maxTaskH = 0;
                for (NSUInteger i = 0; i < wins.count; i++)
                    maxTaskH = MAX(maxTaskH,
                        [padSizes[i] CGSizeValue].height);
                // Task row = actual card + header, tight.
                padCellH = maxTaskH + headerH;
                // Plus row takes every remaining point.
                padBottomRowH = MAX(availH - padCellH - gridGap,
                                    100);
                CGFloat plusH = MAX(padBottomRowH - headerH, 60);
                CGFloat plusW = MIN(availW * 0.42,
                                    MAX(plusH * 1.8, 280));
                padSizes[totalCells - 1] = [NSValue
                    valueWithCGSize:CGSizeMake(plusW, plusH)];
                LCABLog(@"pad few-tasks cells=%lu taskRow=%.0f "
                        @"plusRow=%.0f plus=%.0fx%.0f availH=%.0f",
                    (unsigned long)totalCells, padCellH,
                    padBottomRowH, plusW, plusH, availH);
            }
            CGSize first = [padSizes[0] CGSizeValue];
            cardW = first.width; cardH = first.height;
        }
        padRow = !grid && wins.count < 4;
        step = padRow ? cardW + 14 : cardW * 0.94;
        if (grid) sideInset = 0;
        else if (padRow) {
            CGFloat rowW = (wins.count + 1) * cardW + wins.count * 14;
            sideInset = MAX((host.bounds.size.width - rowW) / 2, 0);
        } else sideInset = MAX((host.bounds.size.width - cardW) / 2, 0);
        leftInset = rightInset = sideInset;
        CGFloat y;
        if (!grid) {
            CGFloat topLim = host.safeAreaInsets.top + 2;
            CGFloat botLim = host.bounds.size.height -
                host.safeAreaInsets.bottom - 118;
            y = topLim + MAX((botLim - topLim - cardH - headerH) / 2, 0);
        } else {
            y = MAX(host.safeAreaInsets.top + 16,
                (host.bounds.size.height - cardH - headerH) / 2 - 42);
        }
        // v89 (user 07:33 screenshot, 4 tasks): cards are
        // height-bound by complete ratio, narrower than
        // their half-screen cells; anchoring outer columns
        // to the screen edges left a huge middle seam.
        // 2x2: columns靠拢 -- column width = widest card
        // in that column, the two columns sit gridGap
        // apart as one group centred on screen. Cards
        // keep max height (header slimmed above), ratio
        // complete, plus ball bottom-left unchanged.
        BOOL padGroupCenter = grid && gridCols == 2 &&
            gridRows == 2 && padSizes &&
            padSizes.count == totalCells;
        CGFloat padColW[2] = {0, 0};
        CGFloat padGroupStartX = 0;
        if (padGroupCenter) {
            for (NSUInteger i = 0; i < totalCells; i++) {
                CGFloat w = [padSizes[i] CGSizeValue].width;
                padColW[i % 2] = MAX(padColW[i % 2], w);
            }
            CGFloat groupW = padColW[0] + gridGap + padColW[1];
            padGroupStartX = MAX(
                (host.bounds.size.width - groupW) / 2, 0);
            LCABLog(@"pad 2x2 group colW=%.0f/%.0f gap=%.0f "
                    @"groupW=%.0f startX=%.0f",
                padColW[0], padColW[1], gridGap, groupW,
                padGroupStartX);
        }
        for (NSUInteger i = 0; i < totalCells; i++) {
            CGSize sz = (grid && padSizes && i < padSizes.count)
                ? [padSizes[i] CGSizeValue]
                : CGSizeMake(cardW, cardH);
            [cardSizes addObject:[NSValue valueWithCGSize:sz]];
            CGRect fr;
            if (!grid) {
                fr = CGRectMake((padRow ? sideInset : 0) + i * step,
                                y, sz.width, sz.height + headerH);
            } else {
                // v79: card centred in its cell (both axes),
                // ratio = guest ratio, plus = next cell.
                NSInteger col = i % gridCols;
                NSInteger row = i / gridCols;
                CGFloat cellX = col * (padCellW + gridGap);
                // v81: 1-task layout has a tall task row and
                // a short plus row below it.
                BOOL padShortRow = NO; // v88
                CGFloat rowH = padShortRow ? padBottomRowH
                                           : padCellH;
                CGFloat cellY = padShortRow
                    ? gridOriginY + padCellH + gridGap
                    : gridOriginY + row * (padCellH + gridGap);
                // v87: 3/4 tasks贴边填满 -- outer columns
                // anchor to screen edges (x=0 / right edge),
                // outer rows anchor top/bottom; complete
                // ratio, no crop. 1-2 tasks定版 centred.
                CGFloat fx = cellX + (padCellW - sz.width) / 2;
                CGFloat fy = cellY + MAX((rowH - sz.height -
                                 headerH) / 2, 0);
                if (padGroupCenter) {
                    // v89:靠拢居中, no outer-edge anchor.
                    fx = padGroupStartX +
                        (col ? padColW[0] + gridGap : 0) +
                        (padColW[col] - sz.width) / 2;
                } else if (gridCols > 1) {
                    if (col == 0) fx = 0;
                    else if (col == gridCols - 1)
                        fx = host.bounds.size.width - sz.width;
                }
                if (row == 0) fy = cellY;
                else if (row == gridRows - 1)
                    fy = cellY + MAX(rowH - sz.height -
                                     headerH, 0);
                fr = CGRectMake(fx, fy,
                    sz.width, sz.height + headerH);
                if (NO) { // v88 plus ball, not in grid
                    // v80/v81: plus shrunk, centred across the
                    // whole bottom row, not in the left cell.
                    fr.origin.x = (host.bounds.size.width -
                                   sz.width) / 2;
                }
            }
            [cardFrames addObject:[NSValue valueWithCGRect:fr]];
        }
        totalContentW = wins.count * step + cardW;
    } else {
        // Phone v61: per-card size by THAT window's orientation.
        // Game mode: all landscape wide cards, forced grid.
        // Normal: portrait cards; a landscape task gets a wide
        // card occupying its own grid row, others grid normally.
        CGFloat W = host.bounds.size.width;
        CGFloat H = host.bounds.size.height;
        CGFloat sht = MIN(W, H), lng = MAX(W, H);
        CGFloat aspectP = lng / MAX(sht, 1); // 874/402
        CGFloat aspectL = sht / MAX(lng, 1); // 402/874
        aspect = gameMode ? aspectL : aspectP;
        headerH = grid ? (totalCells <= 4 ? 40 : 34) : 44;
        NSMutableArray *landFlags = [NSMutableArray array];
        for (NSUInteger i = 0; i < wins.count; i++)
            [landFlags addObject:@NO];
        [landFlags addObject:@(gameMode)]; // plus card
        if (grid) {
            // v67 phone grid adaptive (user 06:35: 网格也不行,
            // 任务少画面大一点尽量铺满; screenshot 4 tasks +
            // plus was 3 cols with a big empty top). Tiers by
            // TOTAL cells incl. plus card:
            //   1-2: big cards (1 task: task row, plus below)
            //   3-4: 2x2 (2 tasks: tasks row, plus below)
            //   5-6: 3x2, more: 3 cols, shrink to one screen.
            // Card sized by portrait aspect to fill the avail
            // area (width- or height-bound, whichever binds),
            // preview fills the card. Top starts right under
            // the safe area (gear overlays the header's right
            // end) instead of leaving a big empty band; the
            // bottom stack (hint + memory + clear) stays
            // reserved below the cards (v62).
            // v69: zero side margins, minimal 8pt gap,
            // same edge-to-edge rule as iPad. Width-bound
            // tiers (3 cols, 1-2 tasks) touch both edges;
            // 2x2 is height-bound by portrait aspect, so
            // its row stays centred (aspect over crop).
            gridGap = 8;
            CGFloat availW = MAX(W, 100);
            CGFloat availTop = host.safeAreaInsets.top + 2;
            CGFloat availH = MAX(H - availTop -
                host.safeAreaInsets.bottom - 76, 200);
            BOOL plusBelow = NO;
            BOOL plusShort = NO; // 1-2 tasks: plus = short bar
            if (wins.count == 0) {
                gridCols = 1; gridRows = 1;
            } else if (wins.count <= 2) {
                gridCols = (NSInteger)wins.count;
                gridRows = 2; plusBelow = YES; plusShort = YES;
            } else if (totalCells <= 4) {
                gridCols = 2; gridRows = 2;
            } else if (totalCells <= 6) {
                gridCols = 3; gridRows = 2;
            } else {
                gridCols = 3;
                gridRows = ((NSInteger)totalCells + 2) / 3;
            }
            headerH = totalCells <= 2 ? 40 :
                      (totalCells <= 4 ? 36 : 32);
            CGFloat plusH = plusShort ? 84 : 0;
            CGFloat cellW = (availW - (gridCols - 1) * gridGap) /
                            gridCols;
            CGFloat cellH = plusShort
                ? availH - plusH - headerH - gridGap
                : (availH - (gridRows - 1) * gridGap) / gridRows;
            CGFloat w = MIN(cellW,
                            MAX(cellH - headerH, 60) / aspectP);
            // v67: no card-size cap; w fills the column
            // width, height-bound only by the screen itself.
            w = MAX(w, 60);
            CGFloat h = w * aspectP;
            for (NSUInteger i = 0; i < totalCells; i++) {
                BOOL isPlus = i == totalCells - 1;
                [cardSizes addObject:[NSValue valueWithCGSize:
                    CGSizeMake(w, isPlus && plusShort ? plusH : h)]];
            }
            CGFloat totalH = plusShort
                ? h + headerH + gridGap + plusH + headerH
                : gridRows * (h + headerH) +
                      (gridRows - 1) * gridGap;
            // v71: grid block centred vertically (slightly
            // up), not stuck to the top (user: 卡片太上面).
            CGFloat yy = availTop +
                MAX((availH - totalH) / 2 - 12, 0);
            for (NSUInteger i = 0; i < totalCells; i++) {
                NSInteger col, row, inRow;
                if (plusBelow && i == totalCells - 1) {
                    col = 0; row = gridRows - 1; inRow = 1;
                } else {
                    col = (NSInteger)i % gridCols;
                    row = (NSInteger)i / gridCols;
                    inRow = plusBelow
                        ? (NSInteger)wins.count
                        : MIN(gridCols,
                              (NSInteger)totalCells -
                                  row * gridCols);
                }
                CGFloat rowW = inRow * w +
                               (inRow - 1) * gridGap;
                CGFloat xx = (W - rowW) / 2 +
                             col * (w + gridGap);
                CGFloat cardH_i = [cardSizes[i] CGSizeValue].height;
                [cardFrames addObject:[NSValue valueWithCGRect:
                    CGRectMake(xx,
                        yy + row * (h + headerH + gridGap),
                        w, cardH_i + headerH)]];
            }
        } else {
            // Horizontal, all portrait. v75/v76: back to the
            // native switcher look (user: 改回以前那样):
            // card ~68% of screen width (<=288pt, native +10%),
            // overlapping neighbours peeking at both
            // edges, centred current card, swipe to
            // switch, title (icon+name) above the card.
            // Slider can only shrink below the native
            // size. Bottom one-row (memory/clear/gear)
            // keeps its own band below the cards.
            headerH = 36;
            CGFloat capW = MIN(W * 0.68, 288);
            CGFloat w = capW * MIN(LCABCardScale(), 1.0);
            CGFloat availTop = host.safeAreaInsets.top + 2;
            CGFloat availBot = H - host.safeAreaInsets.bottom - 76;
            CGFloat maxCardH = MAX(availBot - availTop - headerH, 200);
            CGFloat h = w * aspectP;
            if (h > maxCardH) {
                h = maxCardH;
                w = h / aspectP;
            }
            w = MIN(w, capW);
            h = MIN(w * aspectP, maxCardH);
            w = h / aspectP;
            // Vertically centred in the band above the
            // bottom row, title above the card.
            CGFloat yy = availTop +
                MAX((availBot - availTop - headerH - h) / 2, 0);
            // Native overlap: step well under card width
            // so neighbour edges peek out; snap-to-card
            // on release (scrollViewWillEndDragging)
            // centres the chosen card, plus card last.
            step = w * 0.64;
            for (NSUInteger i = 0; i < totalCells; i++) {
                [cardSizes addObject:[NSValue valueWithCGSize:
                    CGSizeMake(w, h)]];
                [cardFrames addObject:[NSValue valueWithCGRect:
                    CGRectMake(i * step, yy, w, h + headerH)]];
            }
            totalContentW = wins.count * step + w;
            leftInset = rightInset = MAX((W - w) / 2, 0);
            sideInset = leftInset;
        }
        CGSize plusSize = [cardSizes.lastObject CGSizeValue];
        cardW = plusSize.width;
        cardH = plusSize.height;
    }
    NSMutableString *cardDesc = [NSMutableString string];
    for (NSUInteger i = 0; i < cardSizes.count; i++) {
        CGSize z = [cardSizes[i] CGSizeValue];
        [cardDesc appendFormat:@"%@%.0fx%.0f%@",
            i ? @"," : @"", z.width, z.height,
            z.width > z.height ? @"L" : @"P"];
    }
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:overlay.bounds];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scroll.showsHorizontalScrollIndicator = NO;
    scroll.decelerationRate = UIScrollViewDecelerationRateFast;
    scroll.delaysContentTouches = NO;
    // v23: canCancelContentTouches=NO + card pan cancelsTouchesInView
    // let the card pan steal horizontal drags from the scroll view.
    // Scroll must be able to cancel content touches and take over
    // horizontal drags; vertical swipe-close still works via the
    // simultaneous card pan + direction lock.
    scroll.canCancelContentTouches = YES;
    scroll.scrollEnabled = !grid; // grid: everything already on screen
    scroll.directionalLockEnabled = YES;
    scroll.alwaysBounceHorizontal = !grid;
    scroll.delegate = self;
    scroll.contentInset = (padRow || grid) ? UIEdgeInsetsZero
        : UIEdgeInsetsMake(0, leftInset, 0, rightInset);
    if (padRow) scroll.scrollEnabled = NO;
    // Frame for card index i (precomputed per-card, v61).
    CGRect (^frameForIndex)(NSInteger) = ^CGRect(NSInteger i) {
        if (i < 0 || i >= (NSInteger)cardFrames.count)
            return CGRectZero;
        return [cardFrames[i] CGRectValue];
    };
    NSInteger cardIdx = 0;
    for (id win in wins) {
        UIView *card = [self cardForWindow:win
            size:[cardSizes[cardIdx] CGSizeValue]
            headerHeight:headerH];
        card.frame = frameForIndex(cardIdx);
        card.tag = cardIdx;
        cardIdx++;
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(cardTapped:)];
        tap.delegate = self; // operate mode: body taps go to the app
        tap.cancelsTouchesInView = NO;
        // v36: long-press a card to close that task (user request,
        // grid switcher screenshot; works in both layouts). Tap
        // must wait for the long-press to fail so releasing after
        // a long-press close never also switches to the closing
        // app. A quick tap fails the long-press on touch-up, so
        // normal switching gains no perceptible delay. In operate
        // mode the delegate already limits card gestures to the
        // header, so body long-presses still belong to the app.
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(cardLongPressed:)];
        lp.delegate = self;
        // v37 operate-mode fix: header is only 34-44pt tall and
        // allowableMovement was 12pt, so a real finger drifting on
        // the tiny header strip killed the long-press -- 长按关闭
        // 无效 in operate mode. 0.4s + 20pt tolerance, and the
        // delegate gate (below) widens the close zone to header
        // +28pt band and the card edges. cancelsTouchesInView so
        // the guest app does not also act on the closing press.
        lp.minimumPressDuration = 0.4;
        lp.allowableMovement = 20;
        lp.numberOfTouchesRequired = 1;
        lp.cancelsTouchesInView = YES;
        [tap requireGestureRecognizerToFail:lp];
        [card addGestureRecognizer:lp];
        // v37: two-finger long-press ANYWHERE on the card closes
        // it, including the operable body in operate mode (single
        // finger body touches still belong to the app).
        UILongPressGestureRecognizer *lp2 = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(cardLongPressed:)];
        lp2.delegate = self;
        lp2.minimumPressDuration = 0.4;
        lp2.allowableMovement = 24;
        lp2.numberOfTouchesRequired = 2;
        lp2.cancelsTouchesInView = YES;
        [card addGestureRecognizer:lp2];
        [card addGestureRecognizer:tap];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(cardPanned:)];
        pan.delegate = self;
        pan.cancelsTouchesInView = NO; // v23: don't starve scroll pan
        pan.maximumNumberOfTouches = 1;
        [card addGestureRecognizer:pan];
        [scroll addSubview:card];
        [self.cards addObject:card];
    }
    // + card: tap to pick an app and open a new window.
    // v90 iPad: plus ball REMOVED entirely (user 07:35);
    // new windows open via the floating ball in the switcher.
    // Phone keeps its + card. v89靠拢 layout unchanged.
    if (!pad) {
        CGRect plusFrame = frameForIndex((NSInteger)wins.count);
        CGFloat plusW = plusFrame.size.width;
        CGFloat plusH = pad ? plusFrame.size.height
            : MAX(plusFrame.size.height - headerH, 40);
        UIView *plus = [[UIView alloc] initWithFrame:plusFrame];
        plus.tag = (NSInteger)wins.count;
        objc_setAssociatedObject(plus, kCardHeaderHKey, @(headerH),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UILabel *plusTitle = [[UILabel alloc] initWithFrame:
            CGRectMake(2, (headerH - 30) / 2, plusW - 6, 30)];
        plusTitle.text = @"新增";
        plusTitle.textColor = [UIColor whiteColor];
        plusTitle.font = [UIFont systemFontOfSize:headerH >= 44 ? 16 : 13.5
                                           weight:UIFontWeightMedium];
        plusTitle.userInteractionEnabled = NO;
        if (pad) plusTitle.hidden = YES;
        [plus addSubview:plusTitle];
        // no header icon: lock-screen gallery puts 新增 alone on top
        UIView *plusCard = [[UIView alloc] initWithFrame:CGRectMake(0, pad ? 0 : headerH, plusW, plusH)];
        plusCard.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1];
        plusCard.layer.cornerRadius = pad ? plusW / 2 : MIN(30, MAX(14, plusW * 0.16));
        plusCard.layer.masksToBounds = YES;
        plusCard.layer.borderWidth = 0.5;
        plusCard.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.22].CGColor;
        plusCard.userInteractionEnabled = NO;
        // circled + in the center, like 新增壁纸 on the lock screen
        CGFloat circle = pad ? plusW : MIN(64, plusW * 0.45);
        UIView *plusCircle = [[UIView alloc] initWithFrame:
            CGRectMake((plusW - circle) / 2, (plusH - circle) / 2,
                       circle, circle)];
        plusCircle.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16];
        plusCircle.layer.cornerRadius = circle / 2;
        plusCircle.userInteractionEnabled = NO;
        [plusCard addSubview:plusCircle];
        UIImageSymbolConfiguration *pcfg = [UIImageSymbolConfiguration
            configurationWithPointSize:circle * 0.44
                               weight:UIImageSymbolWeightSemibold];
        UIImageView *bigPlus = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:@"plus" withConfiguration:pcfg]];
        bigPlus.tintColor = [UIColor whiteColor];
        bigPlus.contentMode = UIViewContentModeScaleAspectFit;
        bigPlus.frame = CGRectInset(plusCircle.bounds,
                                    circle * 0.28, circle * 0.28);
        [plusCircle addSubview:bigPlus];
        UILabel *hint = [[UILabel alloc] initWithFrame:
            CGRectMake(0, (plusH + circle) / 2 + 8, plusW, 24)];
        hint.text = @"新窗口 · 选择应用";
        hint.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.75];
        hint.font = [UIFont systemFontOfSize:plusW < 130 ? 12 : 15];
        hint.textAlignment = NSTextAlignmentCenter;
        hint.hidden = pad || plusH < 120;
        [plusCard addSubview:hint];
        [plus addSubview:plusCard];
        UITapGestureRecognizer *plusTap = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(plusCardTapped)];
        [plus addGestureRecognizer:plusTap];
        [scroll addSubview:plus];
        [self.cards addObject:plus];
    }
    scroll.tag = 9773;
    scroll.contentSize = (grid || padRow) ? host.bounds.size
        : CGSizeMake(MAX(totalContentW, 0),
                     host.bounds.size.height);
    LCABLog(@"switcher opened windows=%lu layout=%@ operate=%d grid=%ldx%ld cardW=%.0f card=%.0fx%.0f contentW=%.0f bounds=%.0fx%.0f scrollEnabled=%d pad=%d aspect=%.2f step=%.0f sideInset=%.0f gameMode=%d cards=[%@]",
        (unsigned long)wins.count, grid ? @"grid" : @"horizontal",
        LCABSwitcherOperateEnabled(), (long)gridCols, (long)gridRows,
        cardW, cardW, cardH, scroll.contentSize.width,
        scroll.bounds.size.width, scroll.bounds.size.height,
        scroll.scrollEnabled, pad, aspect, step, sideInset,
        gameMode, cardDesc);
    [overlay addSubview:scroll];
    // Start centered on the current app, like the wallpaper picker.
    NSUInteger curIdx = [wins indexOfObject:self.vc];
    if (curIdx == NSNotFound) curIdx = 0;
    if (!grid && wins.count && !padRow) {
        CGRect curFr = [cardFrames[curIdx] CGRectValue];
        CGFloat centerX = CGRectGetMidX(curFr);
        scroll.contentOffset = CGPointMake(centerX - host.bounds.size.width / 2, 0);
    } else if (padRow) {
        // Whole row placed centred; no offset (v58).
        scroll.contentOffset = CGPointZero;
    }

    [self scrollViewDidScroll:scroll];
    UIButton *gear = [UIButton buttonWithType:UIButtonTypeSystem];
    [gear setImage:[UIImage systemImageNamed:@"gearshape.fill"]
          forState:UIControlStateNormal];
    gear.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.85];
    gear.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.35];
    // v68: gear joins the bottom row (memory left, clear
    // centre, gear right); top no longer reserves a gear row.
    gear.layer.cornerRadius = 18;
    if (pad) {
        CGFloat gDockW = MIN(398, host.bounds.size.width - 64); // v76 exact slots
        CGFloat gDockX = (host.bounds.size.width - gDockW) / 2;
        CGFloat gDockY = host.bounds.size.height -
            host.safeAreaInsets.bottom - 62;
        gear.frame = CGRectMake(gDockX + gDockW - 44,
                                gDockY + 8, 36, 36);
    } else {
        gear.frame = CGRectMake(host.bounds.size.width - 44,
            host.bounds.size.height -
                host.safeAreaInsets.bottom - 54, 36, 36);
    }
    gear.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
        UIViewAutoresizingFlexibleTopMargin;
    [gear addTarget:self action:@selector(settingsFromSwitcher)
        forControlEvents:UIControlEventTouchUpInside];
    [overlay addSubview:gear];
    // v56 memory summary sits right above 一键清除 (user: no long
    // pill on top). Short numbers only, width adapts to the text
    // in refreshMemoryLabels, 1s refresh, warning line only when
    // memory is high. Dark-grey, no lighting, touches pass.
    // v68: bottom is ONE row (user: 下面字太多了): memory
    // small text left, clear button right, long-press hint
    // pill deleted (explanation stays in Settings).
    CGFloat clearTopY = host.bounds.size.height -
        host.safeAreaInsets.bottom - 62;
    // v59 iPad Dock: one compact frosted bar centred at the
    // bottom holding memory + hint + clear, native-switcher
    // style, instead of a tall stacked column eating card area.
    CGFloat dockW = MIN(398, host.bounds.size.width - 64); // v76: 8+190+8+140+8+36+8
    CGFloat dockX = (host.bounds.size.width - dockW) / 2;
    CGFloat dockY = host.bounds.size.height -
        host.safeAreaInsets.bottom - 62;
    UIView *dock = nil;
    if (pad) {
        dock = [[UIView alloc] initWithFrame:
            CGRectMake(dockX, dockY, dockW, 52)];
        dock.tag = 9778;
        dock.userInteractionEnabled = NO;
        UIVisualEffectView *dockGlass = LCABGlassView(
            dock.bounds, 20,
            [[UIColor blackColor] colorWithAlphaComponent:0.14]);
        dockGlass.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                     UIViewAutoresizingFlexibleHeight;
        [dock addSubview:dockGlass];
        dock.autoresizingMask = UIViewAutoresizingFlexibleTopMargin |
            UIViewAutoresizingFlexibleLeftMargin |
            UIViewAutoresizingFlexibleRightMargin;
        [overlay addSubview:dock];
    }
    // v69 bottom row slots, no overlap (memory was cut
    // by the centred clear button): margin 8, gap 8,
    // gear 36 right, clear narrowed (phone 118 / pad
    // 140), memory takes the remaining left slot.
    CGFloat clearW = pad ? 140 : 118;
    CGFloat memMaxW = pad
        ? dockW - 8 - 8 - clearW - 8 - 36 - 8
        : host.bounds.size.width - 8 - 8 - clearW - 8 - 36 - 8;
    UIView *sumBox = [[UIView alloc] initWithFrame:pad
        ? CGRectMake(dockX + 8, dockY + 8, MIN(190, memMaxW), 36)
        : CGRectMake(8, clearTopY + 8, MIN(190, memMaxW), 36)];
    sumBox.userInteractionEnabled = NO;
    sumBox.backgroundColor = [UIColor colorWithWhite:0.16 alpha:0.92];
    sumBox.layer.cornerRadius = 18;
    sumBox.layer.borderWidth = 0.5;
    sumBox.layer.borderColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.14].CGColor;
    sumBox.autoresizingMask = UIViewAutoresizingFlexibleTopMargin |
        UIViewAutoresizingFlexibleLeftMargin |
        UIViewAutoresizingFlexibleRightMargin;
    UILabel *sumLabel = [[UILabel alloc] initWithFrame:
        CGRectMake(10, 0, sumBox.bounds.size.width - 20, 36)];
    sumLabel.text = @"--";
    sumLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.9];
    sumLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.5
        weight:UIFontWeightMedium];
    sumLabel.textAlignment = NSTextAlignmentCenter;
    sumLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    sumLabel.adjustsFontSizeToFitWidth = YES;
    sumLabel.minimumScaleFactor = 0.7;
    sumLabel.userInteractionEnabled = NO;
    [sumBox addSubview:sumLabel];
    UILabel *warnLabel = [[UILabel alloc] initWithFrame:
        CGRectMake(10, 20, sumBox.bounds.size.width - 20, 14)];
    warnLabel.text = @"内存偏高，后台可能被杀";
    warnLabel.textAlignment = NSTextAlignmentCenter;
    warnLabel.textColor = [UIColor colorWithRed:1.0 green:0.78
                                           blue:0.45 alpha:1];
    warnLabel.font = [UIFont systemFontOfSize:11];
    warnLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    warnLabel.adjustsFontSizeToFitWidth = YES;
    warnLabel.minimumScaleFactor = 0.7;
    warnLabel.hidden = YES;
    warnLabel.userInteractionEnabled = NO;
    [sumBox addSubview:warnLabel];
    [overlay addSubview:sumBox];
    self.memorySummaryBox = sumBox;
    self.memorySummaryLabel = sumLabel;
    self.memoryWarningLabel = warnLabel;
    self.memoryModeLogged = NO;
    // v27 one-tap clear-all at the bottom (user request): closes
    // every open app and returns to LiveContainer home. Tag 9775
    // keeps the background-tap dismiss from firing on it.
    UIButton *clearAll = [UIButton buttonWithType:UIButtonTypeSystem];
    clearAll.tag = 9775;
    // v30: transparent liquid-glass capsule like the iOS chat
    // input dialog (user request, replacing the v29 red glass):
    // no red tint/shadow at all, clear glass with a hairline bright
    // edge + specular highlight over the blurred switcher, white
    // trash glyph + kerned title, press-down scale feedback.
    NSAttributedString *clearTitle = [[NSAttributedString alloc]
        initWithString:@"一键清除"
            attributes:@{
                NSFontAttributeName: [UIFont systemFontOfSize:
                    pad ? 16.5 : 15.5
                    weight:UIFontWeightSemibold],
                NSForegroundColorAttributeName: [UIColor whiteColor],
                NSKernAttributeName: @1.2,
            }];
    UIImageSymbolConfiguration *trashCfg = [UIImageSymbolConfiguration
        configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
    UIButtonConfiguration *clearCfg =
        [UIButtonConfiguration plainButtonConfiguration];
    clearCfg.attributedTitle = clearTitle;
    clearCfg.image = [UIImage systemImageNamed:@"trash.fill"
                             withConfiguration:trashCfg];
    clearCfg.imagePadding = 5;
    clearCfg.baseForegroundColor = [UIColor whiteColor];
    clearCfg.background.backgroundColor = [UIColor clearColor];
    clearAll.configuration = clearCfg;
    clearAll.tintColor = [UIColor whiteColor];
    clearAll.backgroundColor = [UIColor clearColor];
    clearAll.layer.cornerRadius = 26;
    clearAll.layer.shadowOpacity = 0; // v42: no shadow/light effect
    clearAll.frame = pad
        ? CGRectMake(dockX + dockW - 44 - 8 - clearW,
                     dockY + 6, clearW, 40)
        : CGRectMake(host.bounds.size.width - 44 - 8 - clearW,
                     clearTopY, clearW, 52);
    if (pad) clearAll.layer.cornerRadius = 20;
    // Near-clear glass: a whisper of white tint only so the capsule
    // edge reads against dark cards; the switcher blur shows
    // through, dialog-input style. No color tint.
    UIVisualEffectView *clearGlass = LCABGlassView(
        clearAll.bounds, pad ? 20 : 26,
        [[UIColor blackColor] colorWithAlphaComponent:0.14]);
    clearGlass.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                  UIViewAutoresizingFlexibleHeight;
    [clearAll insertSubview:clearGlass atIndex:0];
    if (clearAll.titleLabel)
        [clearAll bringSubviewToFront:clearAll.titleLabel];
    if (clearAll.imageView)
        [clearAll bringSubviewToFront:clearAll.imageView];
    clearAll.autoresizingMask = UIViewAutoresizingFlexibleTopMargin |
        UIViewAutoresizingFlexibleLeftMargin |
        UIViewAutoresizingFlexibleRightMargin;
    [clearAll addTarget:self action:@selector(clearAllTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [clearAll addTarget:self action:@selector(clearAllPressed:)
        forControlEvents:UIControlEventTouchDown];
    [clearAll addTarget:self action:@selector(clearAllReleased:)
        forControlEvents:UIControlEventTouchUpInside |
                         UIControlEventTouchUpOutside |
                         UIControlEventTouchCancel];
    [overlay addSubview:clearAll];
    // v70: gear was added before the Dock glass and got
    // buried under it (invisible in 06:48 iPad screenshot).
    [overlay bringSubviewToFront:gear];
    // v68: long-press hint pill deleted; Settings explains it.
    // v37: NO alpha fade-in (that was fade-from-black, see above).
    // Overlay was presented opaque before card extraction; cards
    // are full-alpha immediately. Motion comes from a small
    // scroll rise only -- no scaling of live remote cards.
    overlay.alpha = 1;
    scroll.transform = CGAffineTransformMakeTranslation(0, 14);
    gear.alpha = 0;
    dock.alpha = 0;
    clearAll.alpha = 0;
    sumBox.alpha = 0;
    [UIView animateWithDuration:0.22 delay:0
        options:UIViewAnimationOptionCurveEaseOut |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{
            scroll.transform = CGAffineTransformIdentity;
            gear.alpha = 1;
            dock.alpha = 1;
            clearAll.alpha = 1;
            sumBox.alpha = 1;
        } completion:nil];
    self.overlay = overlay;
    // v90 iPad: floating ball visible above the switcher,
    // tap = picker. Reassert after the overlay is fully built.
    if (pad) {
        [self untuckFloatingAnimated:NO];
        gFloatingButton.hidden = NO;
        gFloatingButton.alpha = 0.95;
        gFloatingButton.userInteractionEnabled = YES;
        if (gFloatingWindow) {
            gFloatingWindow.windowLevel = UIWindowLevelAlert + 15;
            gFloatingWindow.hidden = NO;
        }
        [gFloatingButton.superview bringSubviewToFront:gFloatingButton];
    }
    // v49: fill memory numbers now, then refresh every second
    // while the switcher is open (timer stopped on every exit).
    [self refreshMemoryLabels];
    [self stopMemoryTimer];
    self.memoryTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
        target:self selector:@selector(refreshMemoryLabels)
        userInfo:nil repeats:YES];
}

- (void)stopMemoryTimer {
    [self.memoryTimer invalidate];
    self.memoryTimer = nil;
}
- (void)refreshMemoryLabels {
    if (!gSwitcherShown || !self.overlay) { [self stopMemoryTimer]; return; }
    uint64_t total = 0, maxOne = 0;
    NSInteger readable = 0, missing = 0, firstErr = 0, reported = 0;
    NSMutableArray<NSString *> *guestDesc = [NSMutableArray array];
    for (UIView *card in [self.cards copy]) {
        id win = objc_getAssociatedObject(card, kCardWindowKey);
        UILabel *label = objc_getAssociatedObject(card, kCardMemoryLabelKey);
        if (!win || ![label isKindOfClass:[UILabel class]]) continue;
        NSNumber *pid = LCABGuestPID(win);
        [guestDesc addObject:[NSString stringWithFormat:@"%@ pid=%@ bundle=%@",
            objc_getAssociatedObject(win, kWindowNameKey) ?: @"?",
            pid ?: @"nil",
            objc_getAssociatedObject(win, kWindowBundleKey) ?: @"?"]];
        int err = 0;
        NSNumber *fp = pid ? LCABFootprintForPID(pid.intValue, &err) : nil;
        if (!fp && pid) {
            // v52: sandbox denies other-process rusage
            // (firstErr=1 EPERM in the 05:33 log). The guest
            // itself reports its own footprint (reporter mode
            // in LiveProcess); host reads it by pid.
            fp = LCABReporterFootprintForWindow(win, pid.intValue);
            if (fp) reported++;
        }
        if (fp) {
            readable++;
            total += fp.unsignedLongLongValue;
            maxOne = MAX(maxOne, fp.unsignedLongLongValue);
            label.text = LCABFormatMB(fp.unsignedLongLongValue);
        } else {
            missing++;
            if (!firstErr) firstErr = err;
            label.text = @"--";
        }
    }
    NSNumber *avail = LCABSystemAvailable();
    NSString *availStr = avail
        ? LCABFormatMem(avail.unsignedLongLongValue) : @"--";
    if (readable > 0) {
        self.memorySummaryLabel.text = [NSString stringWithFormat:
            @"总计%@%@·可用%@",
            missing ? @"~" : @"", LCABFormatMem(total), availStr];
    } else {
        // Degraded: LC host footprint only, still short.
        NSNumber *hostFp = LCABHostFootprint();
        self.memorySummaryLabel.text = [NSString stringWithFormat:
            @"宿主%@·可用%@",
            hostFp ? LCABFormatMem(hostFp.unsignedLongLongValue) : @"--",
            availStr];
    }
    BOOL high = total >= 1610612736ULL /* 1.5 GB */ ||
        maxOne >= 734003200ULL /* 700 MB */ ||
        (avail && avail.unsignedLongLongValue < 1073741824ULL);
    self.memoryWarningLabel.hidden = !high;
    // Adaptive width, centred above 一键清除, grows upward when
    // the warning line shows. Never truncates the numbers.
    UIView *box = self.memorySummaryBox;
    UIView *parent = box.superview;
    if (parent) {
        [self.memorySummaryLabel sizeToFit];
        CGFloat textW = self.memorySummaryLabel.bounds.size.width;
        if (high) {
            [self.memoryWarningLabel sizeToFit];
            textW = MAX(textW, self.memoryWarningLabel.bounds.size.width);
        }
        CGFloat h = 36;
        CGFloat w = 200;
        if (LCABIsPadSize(parent.bounds.size)) {
            // v59: memory sits in the Dock's left slot.
            CGFloat dockW2 = MIN(398, parent.bounds.size.width - 64);
            CGFloat dockX2 = (parent.bounds.size.width - dockW2) / 2;
            CGFloat dockY2 = parent.bounds.size.height -
                parent.safeAreaInsets.bottom - 62;
            // v69: left slot only, never under clear/gear.
            w = dockW2 - 8 - 8 - 140 - 8 - 36 - 8; // v76 fixed slot
            box.frame = CGRectMake(dockX2 + 8, dockY2 + 8, w, h);
        } else {
            // v69: left slot only (8 margin, clear 118,
            // gear 36, gaps 8): text shrinks to fit.
            w = MIN(textW + 24,
                    parent.bounds.size.width - 186);
            CGFloat rowY = parent.bounds.size.height -
                parent.safeAreaInsets.bottom - 62;
            box.frame = CGRectMake(8, rowY + 8, w, h);
        }
        box.layer.cornerRadius = 18;
        self.memorySummaryLabel.frame = high
            ? CGRectMake(10, 1, w - 20, 20)
            : CGRectMake(10, 0, w - 20, 36);
        self.memoryWarningLabel.frame =
            CGRectMake(10, 20, w - 20, 14);
    }
    if (!self.memoryModeLogged) {
        self.memoryModeLogged = YES;
        LCABLog(@"memory mode readable=%ld reported=%ld "
                 "missing=%ld total=%@ host=%@ avail=%@ firstErr=%d %@",
            (long)readable, (long)reported, (long)missing,
            LCABFormatMem(total),
            LCABHostFootprint()
                ? LCABFormatMem(LCABHostFootprint().unsignedLongLongValue)
                : @"nil",
            avail ? LCABFormatMem(avail.unsignedLongLongValue) : @"nil",
            firstErr, LCABReporterDiagnostic());
        LCABLog(@"memory guests [%@]",
            [guestDesc componentsJoinedByString:@"; "]);
    }
}

- (void)scrollViewDidScroll:(UIScrollView *)scroll {
    if (LCABEffectiveGridEnabled(scroll.bounds.size)) {
        // Grid: all cards equal, full alpha, no overlap scaling.
        for (UIView *card in self.cards) {
            if (card.transform.ty == 0)
                card.transform = CGAffineTransformIdentity;
            card.alpha = 1;
        }
        return;
    }
    CGFloat centerX = scroll.contentOffset.x + scroll.bounds.size.width / 2;
    for (UIView *card in self.cards) {
        if (card.tag < 0 || card.tag > 200) continue;
        CGFloat ad = fabs(card.center.x - centerX);
        // Native switcher: slight scale-down only, no tilt, barely any
        // fade. Fewer animated properties = smoother 1:1 following.
        CGFloat scale = MAX(0.96, 1.0 - ad / (scroll.bounds.size.width * 4.5));
        if (card.transform.ty == 0 &&
            fabs(card.transform.a - scale) > 0.001)
            card.transform = CGAffineTransformMakeScale(scale, scale);
        CGFloat alpha = MAX(0.90, 1.0 - ad / (scroll.bounds.size.width * 4.0));
        if (fabs(card.alpha - alpha) > 0.005) card.alpha = alpha;
    }
}
- (void)scrollViewWillEndDragging:(UIScrollView *)scroll withVelocity:(CGPoint)velocity targetContentOffset:(inout CGPoint *)target {
    if (LCABEffectiveGridEnabled(scroll.bounds.size)) return; // no paging in grid
    CGFloat centerX = target->x + scroll.bounds.size.width / 2;
    CGFloat bestD = CGFLOAT_MAX; CGFloat bestCenter = 0; BOOL found = NO;
    for (UIView *card in self.cards) {
        if (card.tag < 0 || card.tag > 200) continue;
        CGFloat d = fabs(card.center.x - centerX);
        if (d < bestD) { bestD = d; bestCenter = card.center.x; found = YES; }
    }
    if (found) target->x = bestCenter - scroll.bounds.size.width / 2;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldReceiveTouch:(UITouch *)touch {
    // Close-confirm dim (9777): only direct dim taps cancel;
    // sheet/button taps must not fall through to cancel.
    if (gr.view.tag == 9777) return touch.view == gr.view;
    // v25 operate mode: card tap/pan only receive touches starting
    // on the header; body touches belong to the app in the card
    // (its own buttons/scrolls must not switch or close the card).
    if (LCABSwitcherOperateEnabled() &&
        [gr.view.superview isKindOfClass:[UIScrollView class]]) {
        CGFloat headerH = [objc_getAssociatedObject(gr.view, kCardHeaderHKey)
            doubleValue] ?: 44;
        CGPoint loc = [touch locationInView:gr.view];
        if ([gr isKindOfClass:[UILongPressGestureRecognizer class]]) {
            // v37 close zones in operate mode: two fingers
            // anywhere; one finger on header (+28pt band below
            // it, the header strip alone was too small to hit)
            // or within 24pt of the left/right/bottom card edge.
            UILongPressGestureRecognizer *lp =
                (UILongPressGestureRecognizer *)gr;
            if (lp.numberOfTouchesRequired >= 2) return YES;
            CGSize sz = gr.view.bounds.size;
            BOOL inCloseZone = loc.y <= headerH + 28 ||
                loc.x <= 24 || loc.x >= sz.width - 24 ||
                loc.y >= sz.height - 24;
            return inCloseZone;
        }
        if (loc.y > headerH) return NO;
    }
    if ([gr isKindOfClass:[UIPanGestureRecognizer class]]) return YES;
    if ([gr.view.superview isKindOfClass:[UIScrollView class]])
        return YES; // card tap
    return touch.view.tag >= 9771 && touch.view.tag <= 9773;
}

// v17 swipe-up fix: the old velocity-at-begin direction lock almost
// never passed (velocity is ~0 when the pan begins, and the scroll
// view's pan won), so swipe-up-to-close did nothing. Now the card
// pan runs SIMULTANEOUSLY with the scroll view and direction-locks
// on translation inside cardPanned: vertical drag takes over and
// freezes scrolling, horizontal drag leaves the card alone.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    // v23: only pair the card pan with the switcher scroll pan.
    // Blanket simultaneous recognition let the card pan compete
    // with every recognizer and horizontal scrolling lost.
    if ([gr isKindOfClass:[UILongPressGestureRecognizer class]] &&
        [other.view isKindOfClass:[UIScrollView class]])
        return YES; // v37: scroll pan must not kill card long-press
    return [gr isKindOfClass:[UIPanGestureRecognizer class]] &&
           [other.view isKindOfClass:[UIScrollView class]];
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gr {
    return YES;
}


#pragma mark App picker (+ card)

- (NSArray *)scanInstalledApps {
    static NSArray *cache;
    static NSTimeInterval cacheAt;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (cache && now - cacheAt < 5) return cache;
    Class infoCls = LCABFindClass(@"LCAppInfo");
    if (!infoCls) return @[];
    NSMutableArray *paths = [NSMutableArray array];
    NSString *docs = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs) [paths addObject:[docs stringByAppendingPathComponent:@"Applications"]];
    Class sharedCls = LCABFindClass(@"LCSharedUtils");
    SEL agSel = NSSelectorFromString(@"appGroupPath");
    if (sharedCls && [sharedCls respondsToSelector:agSel]) {
        NSURL *ag = ((id (*)(id, SEL))objc_msgSend)(sharedCls, agSel);
        if ([ag isKindOfClass:[NSURL class]])
            [paths addObject:[[ag path] stringByAppendingPathComponent:
                @"LiveContainer/Applications"]];
    }
    NSMutableArray *apps = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in paths) {
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if (![name hasSuffix:@".app"]) continue;
            NSString *full = [dir stringByAppendingPathComponent:name];
            if ([seen containsObject:name]) continue;
            [seen addObject:name];
            id info = nil;
            @try {
                info = ((id (*)(id, SEL, id))objc_msgSend)([infoCls alloc],
                    NSSelectorFromString(@"initWithBundlePath:"), full);
            } @catch (__unused NSException *e) {}
            if (!info) continue;
            // LC sets these after init (LiveContainerSwiftUIApp);
            // without them relativeBundlePath is nil and shared apps
            // launch with the wrong sandbox/bookmarks.
            BOOL shared = [dir containsString:@"LiveContainer/Applications"];
            LCABSetBool(info, @"isShared", shared);
            SEL relSel = NSSelectorFromString(@"setRelativeBundlePath:");
            if ([info respondsToSelector:relSel])
                ((void (*)(id, SEL, id))objc_msgSend)(info, relSel, name);
            if (LCABGetBool(info, @"isHidden") || LCABGetBool(info, @"isLocked")) continue;
            NSString *disp = LCABGetStr(info, @"displayName");
            if (!disp.length) continue;
            [apps addObject:info];
        }
    }
    [apps sortUsingComparator:^NSComparisonResult(id a, id b) {
        NSString *na = LCABGetStr(a, @"displayName") ?: @"";
        NSString *nb = LCABGetStr(b, @"displayName") ?: @"";
        return [na localizedStandardCompare:nb];
    }];
    cache = [apps copy];
    cacheAt = now;
    return cache;
}

- (void)plusCardTapped {
    [self stopMemoryTimer];
    gFloatingButton.hidden = YES; // v90: picker up, ball down
    LCABLog(@"plus card tapped windows=%lu",
        (unsigned long)LCABLiveWindows().count);
    // ROOT CAUSE of "second app never opens, back to first, button
    // gone, no picker log" (v15): host was computed from
    // self.vc.view.superview BEFORE restoreLivePreviews -- but during
    // the switcher the real guest view lives inside its card, so
    // superview was the card. The picker overlay was then added to
    // that card, which restore+overlay-removal detached from the
    // hierarchy: picker invisible, switcherShown stuck YES, floating
    // button never came back. Take the host from the switcher
    // overlay's superview (the real hosting view) and restore first.
    UIView *host = self.overlay.superview;
    [self restoreLivePreviews]; // real views back home behind picker
    if (!host && !gSwitcherShown) {
        // v53 home entry: no switcher overlay exists yet. Build
        // the same switcher window showSwitcher uses and mark
        // switcherShown so picker cancel/launch dismiss paths
        // (dismissSwitcher, keyWindow restore, floating
        // reassert) behave exactly like the + card path.
        UIWindowScene *scene = nil;
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes)
            if ([sc isKindOfClass:[UIWindowScene class]]) {
                scene = (UIWindowScene *)sc;
                if (scene.keyWindow) break;
            }
        if (scene) {
            if (!gSwitcherWindow || gSwitcherWindow.windowScene != scene) {
                gSwitcherWindow = [[UIWindow alloc] initWithWindowScene:scene];
                gSwitcherWindow.windowLevel = UIWindowLevelAlert + 5;
                gSwitcherWindow.backgroundColor = [UIColor clearColor];
                UIViewController *root = [UIViewController new];
                root.view.backgroundColor = [UIColor clearColor];
                gSwitcherWindow.rootViewController = root;
            }
            gSwitcherWindow.frame = scene.keyWindow
                ? scene.keyWindow.bounds : scene.coordinateSpace.bounds;
            gSwitcherWindow.hidden = NO;
            host = gSwitcherWindow.rootViewController.view;
            self.switcherShown = YES;
            gSwitcherShown = YES;
            gFloatingButton.hidden = YES;
            LCABLog(@"picker opened from home (no tasks)");
        }
    }
    if (!host) host = self.vc.view.superview ?: self.vc.view.window;
    if (!host) {
        LCABLog(@"plus card: no host, aborting");
        [self dismissSwitcher];
        return;
    }
    // Replace switcher overlay with picker overlay (button stays hidden).
    UIView *old = self.overlay;
    self.overlay = nil;
    self.cards = nil;     [old removeFromSuperview];
    // v22 picker-background fix: the picker overlay had NO opaque
    // background -- only ultra-thin blur + 0.28 dim -- while
    // restoreLivePreviews had just put the current (e.g. third)
    // app's real view back home visible behind the switcher
    // window, so that app's screen showed through the picker as
    // a residual image. Clear any leftover layers in OUR switcher
    // window (never in a fallback hosting view, which holds the
    // guest windows) and give the picker a solid opaque backdrop.
    if (gSwitcherWindow && host == gSwitcherWindow.rootViewController.view) {
        for (UIView *sub in [host.subviews copy])
            [sub removeFromSuperview];
    }
    self.pickerApps = [self scanInstalledApps];
    LCABLog(@"picker opened apps=%lu host=%@ %.0fx%.0f",
        (unsigned long)self.pickerApps.count,
        NSStringFromClass([host class]),
        host.bounds.size.width, host.bounds.size.height);

    UIView *overlay = [[UIView alloc] initWithFrame:host.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0.07 alpha:1];
    overlay.opaque = YES;
    UIView *dim = [[UIView alloc] initWithFrame:overlay.bounds];
    dim.backgroundColor = [UIColor colorWithWhite:0.07 alpha:1];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    dim.userInteractionEnabled = NO;
    [overlay addSubview:dim];

    CGFloat hostW = host.bounds.size.width, H = host.bounds.size.height;
    // v49 iPad: picker content capped at 760 and centered; phone
    // (incl. landscape) keeps full width exactly as before.
    BOOL padPicker = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad ||
        MIN(hostW, H) >= 600;
    CGFloat W = padPicker ? MIN(hostW, 760) : hostW;
    CGFloat originX = (hostW - W) / 2;
    CGFloat top = host.safeAreaInsets.top + 18;
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(originX + 24, top, W - 110, 34)];
    title.text = @"选择应用";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    [overlay addSubview:title];
    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancel setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
            forState:UIControlStateNormal];
    cancel.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.8];
    cancel.frame = CGRectMake(originX + W - 64, top - 4, 44, 44);
    cancel.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [cancel addTarget:self action:@selector(dismissSwitcher)
     forControlEvents:UIControlEventTouchUpInside];
    [overlay addSubview:cancel];

    UIScrollView *grid = [[UIScrollView alloc] initWithFrame:
        CGRectMake(originX, top + 52, W, H - top - 52)];
    grid.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    grid.showsVerticalScrollIndicator = NO;
    [overlay addSubview:grid];

    if (self.pickerApps.count == 0) {
        UILabel *empty = [[UILabel alloc] initWithFrame:CGRectMake(24, 60, W - 48, 60)];
        empty.text = @"没找到可打开的应用";
        empty.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.7];
        empty.textAlignment = NSTextAlignmentCenter;
        empty.numberOfLines = 0;
        [grid addSubview:empty];
    }
    NSInteger cols = MAX(4, (NSInteger)(W / 92));
    // v23: picker icons were oversized (58pt in a ~100pt cell).
    // iOS-home-like proportion: 48pt icon, tighter rows.
    CGFloat cellW = W / cols, cellH = 94;
    for (NSUInteger i = 0; i < self.pickerApps.count; i++) {
        id info = self.pickerApps[i];
        UIButton *cell = [UIButton buttonWithType:UIButtonTypeCustom];
        cell.frame = CGRectMake((i % cols) * cellW, (i / cols) * cellH, cellW, cellH);
        cell.tag = (NSInteger)i;
        UIImage *icon = nil;
        SEL iconSel = NSSelectorFromString(@"iconIsDarkIcon:");
        @try {
            if ([info respondsToSelector:iconSel])
                icon = ((id (*)(id, SEL, BOOL))objc_msgSend)(info, iconSel, NO);
        } @catch (__unused NSException *e) {}
        UIImageView *iv = [[UIImageView alloc] initWithImage:icon];
        iv.frame = CGRectMake((cellW - 48) / 2, 6, 48, 48);
        iv.layer.cornerRadius = 11;
        iv.layer.masksToBounds = YES;
        // Crop the white border LC icons carry (same as card header).
        iv.layer.contentsRect = CGRectMake(0.06, 0.06, 0.88, 0.88);
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
        iv.userInteractionEnabled = NO;
        [cell addSubview:iv];
        UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(4, 58, cellW - 8, 30)];
        name.text = LCABGetStr(info, @"displayName");
        name.textColor = [UIColor whiteColor];
        name.font = [UIFont systemFontOfSize:12];
        name.textAlignment = NSTextAlignmentCenter;
        name.numberOfLines = 2;
        name.userInteractionEnabled = NO;
        [cell addSubview:name];
        for (id win in LCABLiveWindows()) {
            NSString *wn = objc_getAssociatedObject(win, kWindowNameKey);
            if ([wn isEqualToString:LCABGetStr(info, @"displayName")]) {
                UILabel *run = [[UILabel alloc] initWithFrame:
                    CGRectMake((cellW - 44) / 2, 48, 44, 16)];
                run.text = @"运行中";
                run.textColor = [UIColor whiteColor];
                run.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold];
                run.textAlignment = NSTextAlignmentCenter;
                run.backgroundColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.9];
                run.layer.cornerRadius = 8;
                run.layer.masksToBounds = YES;
                run.userInteractionEnabled = NO;
                [cell addSubview:run];
                break;
            }
        }
        [cell addTarget:self action:@selector(pickerAppTapped:)
       forControlEvents:UIControlEventTouchUpInside];
        [grid addSubview:cell];
    }
    grid.contentSize = CGSizeMake(W,
        ceil((CGFloat)self.pickerApps.count / cols) * cellH + 30);
    // No alpha fade-in: a translucent picker let the app behind
    // show through (residual screen). Appear opaque immediately.
    overlay.alpha = 1;
    [host addSubview:overlay];
    [host bringSubviewToFront:overlay];
    self.overlay = overlay;
}


#pragma mark - Launch cover (v78)

// Opaque cover over LC's native multitask scene while a guest
// launches. Lives in the switcher window (Alert+5, under the
// floating button at +15), never becomes key. Shown BEFORE the
// picker overlay is removed so there is no uncovered frame.

// v86: cover icon lookup. Direct/pre-init/redirect paths passed
// icon:nil, so the cover showed a blank grey tile (user 07:27).
// Match by display name or selected relative bundle path, cache
// hits for the process lifetime so repeat launches don't rescan.
- (UIImage *)iconForAppName:(NSString *)name relativePath:(NSString *)rel {
    static NSMutableDictionary *cache;
    if (!cache) cache = [NSMutableDictionary dictionary];
    NSString *key = rel.length ? rel : (name ?: @"");
    if (key.length && cache[key]) return cache[key];
    @try {
        for (id info in [self scanInstalledApps]) {
            NSString *disp = LCABGetStr(info, @"displayName");
            NSString *r = LCABGetStr(info, @"relativeBundlePath");
            if (!r.length) r = LCABGetStr(info, @"bundlePath").lastPathComponent;
            BOOL match = (name.length && [disp isEqualToString:name]) ||
                         (rel.length && [r isEqualToString:rel]);
            if (!match) continue;
            SEL sel = NSSelectorFromString(@"iconIsDarkIcon:");
            if (![info respondsToSelector:sel]) continue;
            UIImage *img = ((id (*)(id, SEL, BOOL))objc_msgSend)(info, sel, NO);
            if (![img isKindOfClass:[UIImage class]])
                img = ((id (*)(id, SEL, BOOL))objc_msgSend)(info, sel, YES);
            if ([img isKindOfClass:[UIImage class]]) {
                if (key.length) cache[key] = img;
                if (name.length) cache[name] = img;
                return img;
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

- (NSUInteger)showLaunchCoverForName:(NSString *)name icon:(UIImage *)icon {
    // v85: launcher/decorated-init can run off the main thread;
    // UIKit cover work there failed (main-thread exception) and
    // the native scene flashed uncovered. Hop synchronously so
    // the cover is up before the caller proceeds.
    if (![NSThread isMainThread]) {
        __block NSUInteger r = 0;
        dispatch_sync(dispatch_get_main_queue(), ^{
            r = [self showLaunchCoverForName:name icon:icon];
        });
        return r;
    }
    NSUInteger gen = ++gLaunchCoverGen;
    @try {
        if (!gSwitcherWindow) {
            UIWindowScene *scene = gFloatingWindow.windowScene;
            if (!scene) {
                for (UIScene *sc in [UIApplication sharedApplication].connectedScenes)
                    if ([sc isKindOfClass:[UIWindowScene class]] &&
                        sc.activationState == UISceneActivationStateForegroundActive) {
                        scene = (UIWindowScene *)sc; break;
                    }
            }
            if (!scene) { LCABLog(@"launch cover: no scene"); return gen; }
            gSwitcherWindow = [[UIWindow alloc] initWithWindowScene:scene];
            gSwitcherWindow.windowLevel = UIWindowLevelAlert + 5;
            gSwitcherWindow.backgroundColor = [UIColor clearColor];
            gSwitcherWindow.rootViewController = [UIViewController new];
        }
        UIView *host = gSwitcherWindow.rootViewController.view;
        gSwitcherWindow.frame = gSwitcherWindow.windowScene.coordinateSpace.bounds;
        host.frame = gSwitcherWindow.bounds;
        [gLaunchCoverView removeFromSuperview];
        UIView *cover = [[UIView alloc] initWithFrame:host.bounds];
        cover.backgroundColor = [UIColor colorWithWhite:0.07 alpha:1];
        cover.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                 UIViewAutoresizingFlexibleHeight;
        cover.userInteractionEnabled = YES; // swallow taps while launching
        CGFloat cx = host.bounds.size.width / 2;
        CGFloat cy = host.bounds.size.height / 2;
        if (!icon) {
            NSString *selRel = [[NSUserDefaults standardUserDefaults]
                stringForKey:@"selected"];
            icon = [self iconForAppName:name relativePath:selRel];
        }
        UIImageView *iv = [[UIImageView alloc] initWithImage:icon];
        iv.frame = CGRectMake(cx - 42, cy - 92, 84, 84);
        iv.layer.cornerRadius = 19;
        iv.layer.masksToBounds = YES;
        iv.layer.contentsRect = CGRectMake(0.06, 0.06, 0.88, 0.88);
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
        iv.tag = 7701;
        if (!icon) { // never a blank tile: first-letter placeholder
            UILabel *fl = [[UILabel alloc] initWithFrame:iv.bounds];
            fl.text = name.length ? [name substringToIndex:1] : @"A";
            fl.textColor = [UIColor whiteColor];
            fl.textAlignment = NSTextAlignmentCenter;
            fl.font = [UIFont boldSystemFontOfSize:36];
            fl.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                  UIViewAutoresizingFlexibleHeight;
            [iv addSubview:fl];
        }
        [cover addSubview:iv];
        UILabel *label = [[UILabel alloc] initWithFrame:
            CGRectMake(24, cy + 2, host.bounds.size.width - 48, 28)];
        label.text = name ?: @"App";
        label.textColor = [UIColor whiteColor];
        label.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        label.textAlignment = NSTextAlignmentCenter;
        [cover addSubview:label];
        UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        spin.color = [[UIColor whiteColor] colorWithAlphaComponent:0.8];
        spin.center = CGPointMake(cx, cy + 52);
        [cover addSubview:spin];
        [spin startAnimating];
        cover.alpha = 1; // opaque immediately, no translucent frame
        [host addSubview:cover];
        [host bringSubviewToFront:cover];
        gLaunchCoverView = cover;
        gSwitcherWindow.hidden = NO;
        // v83: first-app still flashed (user 07:21). Force the
        // cover into the CURRENT transaction so it is on screen
        // before the launcher / decorated-window init runs and
        // commits its own first frame underneath.
        [host setNeedsLayout];
        [host layoutIfNeeded];
        [cover setNeedsDisplay];
        [CATransaction flush];
        // Card-zoom feel: icon springs up from picker size.
        iv.transform = CGAffineTransformMakeScale(0.62, 0.62);
        [UIView animateWithDuration:0.38 delay:0
            usingSpringWithDamping:0.82 initialSpringVelocity:0.4
            options:UIViewAnimationOptionAllowUserInteraction
            animations:^{ iv.transform = CGAffineTransformIdentity; }
            completion:nil];
        LCABLog(@"launch cover shown %@ gen=%lu", name, (unsigned long)gen);
        // Safety: never strand the user under the cover.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (gen == gLaunchCoverGen && gLaunchCoverView)
                [self hideLaunchCoverGen:gen reason:@"safety-timeout"];
        });
    } @catch (NSException *e) {
        LCABLog(@"launch cover failed: %@", e);
    }
    return gen;
}

- (void)hideLaunchCoverGen:(NSUInteger)gen reason:(NSString *)reason {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hideLaunchCoverGen:gen reason:reason];
        });
        return;
    }
    if (gen != gLaunchCoverGen || !gLaunchCoverView) return;
    gLaunchCoverGen++; // stale polls/timeouts no-op
    UIView *cover = gLaunchCoverView;
    gLaunchCoverView = nil;
    LCABLog(@"launch cover hide reason=%@", reason);
    // v84: ball back on top as the cover lifts, and again on
    // retries -- LC fronts/maximises the guest after the fade
    // and used to bury/strand it (first-app, user 07:23).
    [self forceFloatingButtonOnTopAfterLaunchCover];
    for (NSNumber *delay in @[@0.35, @0.8, @1.5, @3.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            [self forceFloatingButtonOnTopAfterLaunchCover];
        });
    }
    UIView *iv = [cover viewWithTag:7701];
    [UIView animateWithDuration:0.18 delay:0
        options:UIViewAnimationOptionCurveEaseOut |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{
            cover.alpha = 0;
            iv.transform = CGAffineTransformMakeScale(1.18, 1.18);
        } completion:^(__unused BOOL fin) {
            [cover removeFromSuperview];
            if (!gSwitcherShown && !gSwitcherFading && !gLaunchCoverView)
                gSwitcherWindow.hidden = YES;
            LCABRestoreMainKeyWindow(@"launch cover hidden");
            [self forceFloatingButtonOnTopAfterLaunchCover];
        }];
}

// Poll until the new guest window exists, is attached/visible and
// geometry-fullscreen (first frame territory). v86: min 0.3s
// (was 1.0s -- user 07:28 cover waited too long), reveal as
// soon as the guest first frame is up, max 2.5s then fade.
- (void)waitLaunchCoverGen:(NSUInteger)gen uuid:(NSString *)uuid
                      name:(NSString *)name started:(NSTimeInterval)started {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self waitLaunchCoverGen:gen uuid:uuid name:name
                              started:started];
        });
        return;
    }
    if (gen != gLaunchCoverGen || !gLaunchCoverView) return;
    NSTimeInterval elapsed = [NSDate timeIntervalSinceReferenceDate] - started;
    BOOL ready = NO;
    for (id win in LCABLiveWindows()) {
        NSString *wu = objc_getAssociatedObject(win, kWindowUUIDKey);
        // v78: direct home launch may not have selectedContainer
        // set yet; any fullscreen guest then counts as ready.
        if (uuid.length && ![wu isEqualToString:uuid]) continue;
        UIView *wv = [(UIViewController *)win view];
        // v83: geometry-fullscreen alone uncovered before the
        // guest's first real frame (flash on landing). Also
        // require the inner content/presentation view mounted
        // and visible at near-fullscreen size.
        CGRect cr = LCABGuestContentRect(win);
        ready = wv && wv.superview && !wv.hidden && wv.alpha > 0.5 &&
                [self geometryIsFullscreenForWindow:win] &&
                cr.size.width > wv.bounds.size.width * 0.5 &&
                cr.size.height > wv.bounds.size.height * 0.5;
        if (ready) break;
    }
    if ((ready && elapsed > 0.3) || elapsed > 2.5) {
        [self hideLaunchCoverGen:gen
            reason:ready ? @"guest-fullscreen" : @"wait-timeout"];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self waitLaunchCoverGen:gen uuid:uuid name:name started:started];
    });
}

- (void)pickerAppTapped:(UIButton *)cell {
    LCABLog(@"picker cell tapped tag=%ld apps=%lu", (long)cell.tag,
        (unsigned long)self.pickerApps.count);
    if (cell.tag < 0 || cell.tag >= (NSInteger)self.pickerApps.count) return;
    id info = self.pickerApps[cell.tag];
    NSString *disp = LCABGetStr(info, @"displayName") ?: @"App";
    NSString *rel = LCABGetStr(info, @"relativeBundlePath");
    if (!rel.length) rel = LCABGetStr(info, @"bundlePath").lastPathComponent;
    if (!rel.length) {
        LCABShowAlert(@"打不开", [NSString stringWithFormat:@"%@ 没找到应用包路径", disp]);
        return;
    }
    if ([rel hasPrefix:@"builtin"]) { // v95: open via LC native
        // standard launch only -- no multitask, no cover, no sign.
        LCABLog(@"picker builtin %@ native passthrough", rel);
        NSUserDefaults *bud = [NSUserDefaults standardUserDefaults];
        [bud setObject:rel forKey:@"selected"];
        [bud removeObjectForKey:@"selectedContainer"];
        [bud synchronize];
        [self restoreLivePreviews];
        [self dismissSwitcher];
        LCABLaunchBuiltinNative(rel);
        return;
    }
    // Container: the one matching dataUUID (LC's uiSelectedContainer),
    // else first container, else create one exactly like LCAppModel
    // .runApp does (folder + LCContainerInfo.plist + save dataUUID).
    // v13 invented a fresh UUID with no folder/plist: the guest then
    // had no home container and exited immediately, dropping straight
    // back to the first app.
    NSString *dataUUID = LCABGetStr(info, @"dataUUID");
    NSString *uuid = nil;
    id containersObj = LCABGetObj(info, @"containerInfo");
    NSArray *containers = [containersObj isKindOfClass:[NSArray class]] ? containersObj : nil;
    for (id c in containers) {
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        if (dataUUID.length && [c[@"folderName"] isEqualToString:dataUUID]) {
            uuid = dataUUID; break;
        }
        if (!uuid.length) uuid = c[@"folderName"];
    }
    BOOL createdContainer = NO;
    if (!uuid.length) uuid = dataUUID;
    if (!uuid.length) {
        uuid = [NSUUID UUID].UUIDString;
        createdContainer = YES;
    }
    {
        // Ensure the container folder + info plist exist (native
        // runApp creates them before first launch; never overwrite).
        BOOL shared = LCABGetBool(info, @"isShared");
        NSString *base = nil;
        if (shared) {
            Class sharedCls = LCABFindClass(@"LCSharedUtils");
            SEL agSel = NSSelectorFromString(@"appGroupPath");
            if (sharedCls && [sharedCls respondsToSelector:agSel]) {
                NSURL *ag = ((id (*)(id, SEL))objc_msgSend)(sharedCls, agSel);
                if ([ag isKindOfClass:[NSURL class]])
                    base = [[ag path] stringByAppendingPathComponent:
                        @"LiveContainer/Data/Application"];
            }
        }
        if (!base.length) {
            NSString *docs = NSSearchPathForDirectoriesInDomains(
                NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            base = [docs stringByAppendingPathComponent:@"Data/Application"];
        }
        NSString *folder = [base stringByAppendingPathComponent:uuid];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:folder withIntermediateDirectories:YES
                       attributes:nil error:nil];
        NSString *plistPath = [folder stringByAppendingPathComponent:
            @"LCContainerInfo.plist"];
        if (![fm fileExistsAtPath:plistPath]) {
            NSDictionary *dict = @{
                @"appIdentifier": LCABGetStr(info, @"bundleIdentifier") ?: @"",
                @"name": uuid,
                @"keychainGroupId": @0,
                @"isolateAppGroup": @NO,
                @"spoofIdentifierForVendor": @NO,
            };
            NSData *data = [NSPropertyListSerialization
                dataWithPropertyList:dict format:NSPropertyListBinaryFormat_v1_0
                options:0 error:nil];
            [data writeToFile:plistPath atomically:YES];
        }
        if (createdContainer) {
            SEL setContainers = NSSelectorFromString(@"setContainerInfo:");
            if ([info respondsToSelector:setContainers])
                ((void (*)(id, SEL, id))objc_msgSend)(info, setContainers,
                    @[@{@"folderName": uuid, @"name": uuid}]);
            SEL setUUID = NSSelectorFromString(@"setDataUUID:");
            if ([info respondsToSelector:setUUID])
                ((void (*)(id, SEL, id))objc_msgSend)(info, setUUID, uuid);
        }
    }
    LCABLog(@"picker tap %@ rel=%@ uuid=%@ dataUUID=%@ containers=%lu jit=%d shared=%d",
        disp, rel, uuid, dataUUID ?: @"-", (unsigned long)containers.count,
        LCABGetBool(info, @"isJITNeeded"), LCABGetBool(info, @"isShared"));
    // Already running? Match by container UUID only. Bundle/name
    // matching false-positived and just brought the first app back
    // instead of opening the second (no popup, button gone).
    for (id win in LCABLiveWindows()) {
        NSString *wu = objc_getAssociatedObject(win, kWindowUUIDKey);
        if (wu.length && [wu isEqualToString:uuid]) {
            LCABLog(@"picker %@ already running uuid=%@, switching", disp, uuid);
            NSUInteger coverGen = [self showLaunchCoverForName:disp icon:nil];
            [self dismissSwitcher];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self hideLaunchCoverGen:coverGen reason:@"already-running"];
            });
            self.vc = win;
            LCABBringFront(win, YES);
            LCABSetCurrentWindow(win, 3);
            return;
        }
    }
    cell.enabled = NO;
    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spin.color = [UIColor whiteColor];
    spin.center = CGPointMake(cell.bounds.size.width / 2, 37);
    [cell addSubview:spin];
    [spin startAnimating];

    void (^launch)(void) = ^{
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setObject:rel forKey:@"selected"];
        [ud setObject:uuid forKey:@"selectedContainer"];
        [ud synchronize];
        // v78: cover FIRST (opaque, in switcher window), then the
        // picker comes down underneath it. The old order exposed
        // LC's native multitask scene (Dock/window bar/windowed
        // guest) until the new guest's first fullscreen frame.
        UIImage *coverIcon = nil;
        SEL coverIconSel = NSSelectorFromString(@"iconIsDarkIcon:");
        @try {
            if ([info respondsToSelector:coverIconSel])
                coverIcon = ((id (*)(id, SEL, BOOL))objc_msgSend)(
                    info, coverIconSel, NO);
        } @catch (__unused NSException *e) {}
        NSUInteger coverGen = [self showLaunchCoverForName:disp icon:coverIcon];
        NSTimeInterval coverStarted = [NSDate timeIntervalSinceReferenceDate];
        [self restoreLivePreviews];
        [self.overlay removeFromSuperview];
        self.overlay = nil; self.cards = nil; self.pickerApps = nil;
        self.switcherShown = NO; gSwitcherShown = NO;
        // switcher window stays visible: it holds the launch cover.
        [self waitLaunchCoverGen:coverGen uuid:uuid name:disp
                         started:coverStarted];
        // v21: LCUtils reads keyWindow.rootViewController as the new
        // window's parent; make sure that is LC's main window, not
        // one of ours (alert/switcher/floating plain roots).
        LCABRestoreMainKeyWindow(@"picker launch");
        LCABLog(@"launch %@ rel=%@ uuid=%@", disp, rel, uuid);
        // Button back immediately: if the new window never appears,
        // the user was stranded on the first app with no button.
        [[LCABHelper sharedHelper] reassertFloatingButton];
        // Use LiveContainer's OWN launcher, exactly like tapping the
        // app in LC's list (LCAppModel.runApp -> launchMultitaskGuestApp
        // reads selected/selectedContainer). v12/v13 built the
        // Decorated window directly with a guessed rootVC and the
        // second app never came up; the native path is proven by the
        // first app opening fine. Our init hook registers the new
        // window and enforces fullscreen + floating button.
        Class utilsCls = LCABFindClass(@"LCUtils");
        SEL launchSel = NSSelectorFromString(@"launchMultitaskGuestApp:completionHandler:");
        if (utilsCls && [utilsCls respondsToSelector:launchSel]) {
            ((void (*)(id, SEL, id, id))objc_msgSend)(utilsCls, launchSel, disp,
                ^(NSNumber *pid, NSError *err) {
                    LCABLog(@"launch %@ pid=%@ err=%@",
                          disp, pid, err);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (err) {
                            // v24: log only (LCABShowAlert no longer
                            // pops up); don't yank the user back to
                            // the first app -- they may already be
                            // using another one.
                            [self hideLaunchCoverGen:coverGen reason:@"launch-error"];
                            LCABShowAlert(@"第二个应用没打开",
                                [NSString stringWithFormat:@"%@\n%@",
                                    disp, err.localizedDescription ?: err]);
                            [[LCABHelper sharedHelper] reassertFloatingButton];
                            return;
                        }
                        for (id win in LCABLiveWindows()) {
                            NSString *wu = objc_getAssociatedObject(win, kWindowUUIDKey);
                            if ([wu isEqualToString:uuid]) {
                                LCABSetCurrentWindow(win, 12);
                                break;
                            }
                        }
                    });
                });
            // If no window for this container appears, say so instead
            // of silently sitting on the first app. No switcher
            // early-return: v14 could skip the popup entirely.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                for (id win in LCABLiveWindows()) {
                    NSString *wu = objc_getAssociatedObject(win, kWindowUUIDKey);
                    NSString *wb = objc_getAssociatedObject(win, kWindowBundleKey);
                    NSString *wn = objc_getAssociatedObject(win, kWindowNameKey);
                    UIView *wv = [(UIViewController *)win view];
                    BOOL match = [wu isEqualToString:uuid] ||
                        [wb isEqualToString:rel] || [wn isEqualToString:disp];
                    if (match) {
                        // v24: window exists = it opened, even if
                        // currently hidden behind a newer app or the
                        // switcher. The old visible-only check was
                        // the false "第二个应用没打开" popup.
                        LCABLog(@"launch %@ window exists hidden=%d superview=%d uuid=%@",
                            disp, wv.hidden, wv.superview != nil, wu ?: @"-");
                        return;
                    }
                }
                LCABLog(@"launch %@ NO window after 6s windows=%lu",
                    disp, (unsigned long)LCABLiveWindows().count);
                LCABShowAlert(@"第二个应用没打开",
                    [NSString stringWithFormat:
                        @"%@ 启动后没有窗口出现。包：%@ 容器：%@",
                        disp, rel, uuid]);
                [[LCABHelper sharedHelper] reassertFloatingButton];
            });
            return;
        }
        [self hideLaunchCoverGen:coverGen reason:@"no-launcher"];
        LCABShowAlert(@"打不开", @"没找到 LiveContainer 启动器 LCUtils");
    };
    // Sign/patch first if needed, like LC's own runApp does. On sign
    // failure native runApp aborts; v13 launched anyway and the guest
    // died instantly. Abort + report instead.
    SEL signSel = NSSelectorFromString(
        @"patchExecAndSignIfNeedWithCompletionHandler:progressHandler:forceSign:");
    LCABLog(@"sign check %@ selector=%d", disp,
        [info respondsToSelector:signSel]);
    if ([info respondsToSelector:signSel]) {
        ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(info, signSel,
            ^(BOOL success, NSString *errInfo) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!success) {
                        LCABLog(@"sign %@ failed: %@", disp, errInfo);
                        [self dismissSwitcher];
                        LCABShowAlert(@"签名失败，没打开",
                            [NSString stringWithFormat:@"%@\n%@",
                                disp, errInfo ?: @"未知错误"]);
                        return;
                    }
                    LCABLog(@"sign %@ ok, launching", disp);
                    launch();
                });
            }, ^(NSProgress *progress) {}, NO);
    } else {
        launch();
    }
}

- (void)dismissSwitcher { [self dismissSwitcherMasked:NO]; }
- (void)dismissSwitcherFromBackgroundTap {
    [self dismissSwitcherMasked:YES];
}
// v37 masked dismiss (tap background / card-tap fallback): the
// guest re-hosts home and its remote layer can blank ~200ms.
// Removing the overlay instantly exposed that as a fullscreen
// black flash. Keep the blur/dim overlay as a mask for 120ms,
// then fade it out over the (by then live) app. State flags and
// the floating button settle immediately; only the visual mask
// lingers, generation-guarded so reopening the switcher inside
// the window never has its window hidden by the stale fade.
- (void)dismissSwitcherMasked:(BOOL)masked {
    [self stopMemoryTimer];
    [self restoreLivePreviews]; // before overlay goes, views go home
    UIView *overlay = self.overlay;
    self.overlay = nil;
        self.pickerApps = nil;
    self.cards = nil;
    self.switcherShown = NO;
    gSwitcherShown = NO;
    if (LCABLiveWindows().count > 0 && LCABAnyGuestVisible()) {
        LCABSetGuestBackdrop(YES); // v29: guest blank frame != LC home
    } else {
        LCABSetGuestBackdrop(NO);
    }
    [self reassertFloatingButton]; // respects home switch (in-app always on)
    LCABRestoreMainKeyWindow(@"switcher dismissed"); // v21
    if (!masked || !overlay) {
        [overlay removeFromSuperview];
        if (!gSwitcherShown && !gLaunchCoverView) gSwitcherWindow.hidden = YES;
        return;
    }
    overlay.userInteractionEnabled = NO;
    NSUInteger gen = ++gZoomHandoffGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.10 delay:0
            options:UIViewAnimationOptionCurveEaseOut |
                    UIViewAnimationOptionAllowUserInteraction
            animations:^{ overlay.alpha = 0; }
            completion:^(__unused BOOL f) {
                [overlay removeFromSuperview];
                if (gen == gZoomHandoffGen && !gSwitcherShown && !gLaunchCoverView)
                    gSwitcherWindow.hidden = YES;
            }];
    });
}

- (void)cardTapped:(UITapGestureRecognizer *)tap {
    NSArray *wins = LCABLiveWindows();
    NSInteger idx = tap.view.tag;
    if (idx >= (NSInteger)wins.count) { [self plusCardTapped]; return; }
    if (idx < 0 || idx >= (NSInteger)wins.count) { [self dismissSwitcher]; return; }
    id target = wins[idx];
    // v37: tapping a terminated app's black card auto-restarts /
    // cleans it instead of zooming into a black fullscreen.
    if (LCABWindowRunningState(target) == 0) {
        NSNumber *openedAt =
            objc_getAssociatedObject(target, kWindowOpenedAtKey);
        if (!openedAt ||
            [NSDate timeIntervalSinceReferenceDate] -
                openedAt.doubleValue >= 6) {
            LCABLog(@"card tap on dead %@, handling",
                objc_getAssociatedObject(target, kWindowNameKey) ?: @"?");
            [self handleDeadWindow:target];
            return;
        }
    }
    // v26 card-zoom switch (native style), killing the black flash:
    // v24 restored the live views home FIRST, then faded the overlay
    // out over 0.18s -- but restore empties every card, so the fade
    // showed hollow dark cards over black: the black flash the user
    // kept seeing. Now the tapped card itself (live guest view still
    // inside it) zooms from its card rect to the guest's exact
    // fullscreen rect while header/other cards/gear fade and the
    // blur holds until the card nearly fills the screen. Only at
    // the end, in ONE synchronous runloop turn (no frame renders in
    // between), previews restore home, the target comes fullscreen
    // to front and the overlay is removed -- the zoomed live card
    // and the real fullscreen view are the same content at the same
    // rect, so the handoff is seamless.
    UIView *overlay = self.overlay;
    UIView *container = tap.view;
    UIView *inner = [container viewWithTag:9774];
    if (gSwitcherFading) return; // zoom already running
    if (!overlay || !inner ||
        !gSwitcherWindow || gSwitcherWindow.hidden) {
        // Fallback: masked dismiss + bring front (blur mask covers
        // the guest re-host blank, no empty-card frame renders).
        [self dismissSwitcherMasked:YES];
        self.vc = target;
        LCABBringFront(target, YES);
        LCABSetCurrentWindow(target, 3);
        LCABLog(@"switch to %@ windows=%lu (no-zoom fallback)",
            objc_getAssociatedObject(target, kWindowNameKey) ?: @"?",
            (unsigned long)wins.count);
        [self reassertFloatingButton];
        return;
    }
    gSwitcherFading = YES;
    [self stopMemoryTimer];
    overlay.userInteractionEnabled = NO;
    // Exact fullscreen rect the guest view will occupy after
    // restore (recorded bounds/center), else the whole overlay.
    CGRect finalRect = overlay.bounds;
    for (NSDictionary *rec in self.previewRecords) {
        if (rec[@"vc"] != target) continue;
        CGRect b = [rec[@"bounds"] CGRectValue];
        CGPoint c = [rec[@"center"] CGPointValue];
        if (b.size.width > 10 && b.size.height > 10) {
            CGRect home = CGRectMake(c.x - b.size.width / 2,
                                     c.y - b.size.height / 2,
                                     b.size.width, b.size.height);
            // v27: recorded center/bounds are in the HOME superview's
            // coordinates (LC windowHostingView), not overlay
            // coordinates. Using them raw made the zoom land offset
            // from the real fullscreen rect whenever the hosting
            // view was not at the window origin, then snap at
            // handoff -- a visible flash/jump. Convert home ->
            // window -> overlay properly.
            UIView *homeSuper =
                [(LCABWeakWindowRef *)rec[@"superviewRef"] object];
            if (homeSuper) {
                CGRect inWindow = [homeSuper convertRect:home toView:nil];
                CGRect converted = [overlay convertRect:inWindow
                                               fromView:nil];
                if (converted.size.width > 10 &&
                    converted.size.height > 10 &&
                    CGRectIntersectsRect(converted,
                        CGRectInset(overlay.bounds, -50, -50)))
                    finalRect = converted;
            } else {
                finalRect = home;
            }
        }
        break;
    }
    // Reparent the inner live card onto the overlay at its current
    // on-screen rect (container may be scaled by scroll transform /
    // offset by scrolling; convertRect accounts for both). The
    // guest view inside keeps rendering live throughout the zoom.
    CGRect cardRect = [inner convertRect:inner.bounds toView:overlay];
    CGFloat startAlpha = container.alpha;
    // v29 added an opaque dark backdrop under the zooming card;
    // v30 caps it at 0.45: fading to near-opaque black and then
    // holding that black layer over the handoff (v29) read as a
    // black flash/dip at the end of every switch. The blur+dim
    // backdrop already hides LC home (blurred, native-switcher
    // style); this only deepens it slightly while the card zooms,
    // and the whole overlay crossfades out at handoff (below).
    UIView *zoomBackdrop = [[UIView alloc] initWithFrame:overlay.bounds];
    zoomBackdrop.tag = 9776;
    zoomBackdrop.backgroundColor =
        [[UIColor blackColor] colorWithAlphaComponent:0.85];
    zoomBackdrop.alpha = 0;
    zoomBackdrop.userInteractionEnabled = NO;
    zoomBackdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                    UIViewAutoresizingFlexibleHeight;
    [overlay addSubview:zoomBackdrop];
    [UIView animateWithDuration:0.18 delay:0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{ zoomBackdrop.alpha = 0.45; }
                     completion:nil];
    [overlay addSubview:inner];
    inner.frame = cardRect;
    inner.transform = CGAffineTransformIdentity;
    inner.alpha = startAlpha;
    CGFloat sx = finalRect.size.width / MAX(cardRect.size.width, 1);
    CGFloat sy = finalRect.size.height / MAX(cardRect.size.height, 1);
    CGPoint cardCenter = CGPointMake(CGRectGetMidX(cardRect),
                                     CGRectGetMidY(cardRect));
    CGPoint finalCenter = CGPointMake(CGRectGetMidX(finalRect),
                                      CGRectGetMidY(finalRect));
    // Transform is around the view's center: scale + translate so
    // the visual center lands on finalCenter at final size.
    CGAffineTransform zoom = CGAffineTransformMake(
        sx, 0, 0, sy,
        finalCenter.x - cardCenter.x,
        finalCenter.y - cardCenter.y);
    LCABLog(@"switch zoom to %@ windows=%lu card=%.0fx%.0f final=%.0fx%.0f",
        objc_getAssociatedObject(target, kWindowNameKey) ?: @"?",
        (unsigned long)wins.count,
        cardRect.size.width, cardRect.size.height,
        finalRect.size.width, finalRect.size.height);
    // Corner radius / border shrink to square fullscreen edges.
    CABasicAnimation *cornerAnim =
        [CABasicAnimation animationWithKeyPath:@"cornerRadius"];
    cornerAnim.fromValue = @(inner.layer.cornerRadius);
    cornerAnim.toValue = @0;
    cornerAnim.duration = 0.32;
    cornerAnim.timingFunction = [CAMediaTimingFunction
        functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [inner.layer addAnimation:cornerAnim forKey:@"lcabZoomCorner"];
    inner.layer.cornerRadius = 0;
    inner.layer.borderWidth = 0;
    // Header/other cards/gear fade out. The blur+dim backdrop does
    // NOT fade (v27): v26 faded it over the last 0.16s, revealing
    // LiveContainer's own home screen around the still-zooming
    // card at the edges -- that reveal was the remaining flash.
    // Backdrop stays opaque until the card covers the whole
    // screen, then the overlay is removed in the same frame the
    // real fullscreen app appears, so nothing underneath is ever
    // exposed.
    for (UIView *sub in overlay.subviews) {
        if (sub == inner) continue;
        BOOL isBackdrop = (sub.tag == 9772) || (sub.tag == 9776) ||
            [sub isKindOfClass:[UIVisualEffectView class]] ||
            (sub.backgroundColor &&
             CGColorGetAlpha(sub.backgroundColor.CGColor) < 0.99 &&
             sub.bounds.size.width >= overlay.bounds.size.width - 1 &&
             ![sub isKindOfClass:[UIScrollView class]]);
        if (isBackdrop) continue;
        [UIView animateWithDuration:0.20 delay:0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{ sub.alpha = 0; }
                         completion:nil];
    }
    __block BOOL handedOff = NO;
    // v27: plain ease-in-out, NOT a spring. The v26 spring
    // (damping 0.94) had not fully settled when its completion
    // fired, so the presentation rect was still short of/overshooting
    // the fullscreen rect and the handoff snapped the last few
    // percent in one frame -- a flash/jump at the end of the zoom.
    // A timed curve lands exactly on the final rect at completion.
    [UIView animateWithDuration:0.32 delay:0
                        options:UIViewAnimationOptionCurveEaseInOut |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        inner.transform = zoom;
        inner.alpha = 1;
    } completion:^(BOOL finished) {
        if (handedOff) return;
        handedOff = YES;
        // v30 handoff: NO snapshot cover, NO black hold. The
        // v27-v29 cover snapshot of a remote guest layer usually
        // came back dark/transparent (log cover=1 every switch),
        // so a dark rectangle sat fullscreen over the landed zoom
        // for 70ms + a 100ms fade, on top of v29's opaque black
        // overlay hold -- together they WERE the remaining
        // 切换闪一下. Instead: restore + bring front + maximize/
        // layout NOW, synchronously, while the overlay (blur+dim+
        // capped dark backdrop, emptied inner made transparent)
        // still covers the screen, then crossfade the overlay out
        // over 0.14s. The guest re-hosts under frosted blur, so a
        // blank re-host frame reads as blurred dark, never LC
        // home and never a black dip; the fade lands on the live
        // fullscreen app. Maximizing here (not on the 0.4s enforce
        // tick) also stops LC resizing the guest after the switch.
        inner.transform = CGAffineTransformIdentity;
        inner.frame = finalRect;
        inner.alpha = 1;
        inner.layer.cornerRadius = 0;
        inner.backgroundColor = [UIColor clearColor];
        [self restoreLivePreviews];
        self.overlay = nil;
        self.pickerApps = nil;
        self.cards = nil;
        self.switcherShown = NO;
        gSwitcherShown = NO;
        self.vc = target;
        LCABBringFront(target, YES);
        [LCABHelperFor(target) applyFullscreen];
        // v37 flash: layoutIfNeeded here forced a synchronous
        // commit + LC scene diff at the exact landing frame --
        // guest blacked ~200ms (6 frames @30fps in the video)
        // then ramped back. Bounds are already exact; a plain
        // setNeedsLayout lets the next runloop pass handle it
        // under the mask below.
        UIView *guest = [(UIViewController *)target view];
        [guest setNeedsLayout];
        LCABSetCurrentWindow(target, 3);
        LCABLog(@"switch zoom done %@ finished=%d",
            objc_getAssociatedObject(target, kWindowNameKey) ?: @"?",
            finished);
        // v37 mask hold: v30 crossfaded the overlay out over
        // 0.14s immediately, but the re-hosted guest layer stays
        // blank ~200ms, so the fade revealed pure black, then
        // the app ramped back in -- the exact 6-black-frames +
        // ramp in the 05:01 video. Hold the blur/dim overlay
        // (emptied inner is transparent) for 140ms while the
        // guest re-hosts underneath, THEN fade 100ms onto the
        // live app. Reads as a crossfade, never a black dip.
        // Floating button returns immediately at full alpha.
        BOOL showFloat = gFloatingButton &&
            LCABLiveWindows().count > 0 &&
            [NSDate timeIntervalSinceReferenceDate] >=
                gFloatingHiddenUntil;
        if (showFloat) {
            gFloatingButton.hidden = NO;
            gFloatingButton.alpha = 0.92;
            [gFloatingButton.superview
                bringSubviewToFront:gFloatingButton];
        }
        NSUInteger gen = ++gZoomHandoffGen;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.14 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.10 delay:0
                options:UIViewAnimationOptionCurveEaseOut |
                        UIViewAnimationOptionAllowUserInteraction
                animations:^{ overlay.alpha = 0; }
                completion:^(__unused BOOL f) {
                    [overlay removeFromSuperview];
                    if (gen == gZoomHandoffGen) {
                        gSwitcherFading = NO;
                        if (!gSwitcherShown && !gLaunchCoverView)
                            gSwitcherWindow.hidden = YES;
                    }
                    LCABRestoreMainKeyWindow(@"switcher dismissed");
                    [self reassertFloatingButton];
                }];
        });
    }];
}

// v36 long-press close: haptic + card shrinks/fades, then the
// shared close path (discard preview + unregister, stay in the
// switcher with survivors re-laid-out, last app -> LC home) --
// exactly like swipe-up close, just triggered by holding the card.
// Only Began acts, so holding longer never closes twice; the
// overlay is interaction-locked during the fade so a second card
// cannot be tapped/long-pressed mid-close.
- (void)cardLongPressed:(UILongPressGestureRecognizer *)lp {
    if (lp.state != UIGestureRecognizerStateBegan) return;
    if (gSwitcherFading) return; // zoom switch already running
    UIView *card = lp.view;
    NSArray *wins = LCABLiveWindows();
    NSInteger idx = card.tag;
    if (idx < 0 || idx >= (NSInteger)wins.count) {
        LCABLog(@"long-press close: stale card idx=%ld windows=%lu",
            (long)idx, (unsigned long)wins.count);
        return;
    }
    id win = wins[idx];
    if (![LCABLiveWindows() containsObject:win]) return;
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];
    NSString *name = objc_getAssociatedObject(win, kWindowNameKey) ?: @"App";
    LCABLog(@"long-press menu %@ idx=%ld windows=%lu touches=%lu operate=%d",
        name, (long)idx, (unsigned long)wins.count,
        (unsigned long)lp.numberOfTouchesRequired,
        LCABSwitcherOperateEnabled());
    // v50: title/card long-press opens a small menu (switch
    // landscape/portrait, close task, cancel) instead of going
    // straight to close -- in operate mode the header long-press
    // was the close gesture, so orientation needed its own entry
    // without conflict. The 长按关闭确认提示 switch ONLY decides
    // whether choosing 关闭 in this menu pops the confirm sheet;
    // it never affects the menu or orientation switching.
    // Custom in-overlay sheet, NOT UIAlertController (v21).
    [self showCardMenuForWindow:win card:card];
}

- (void)applyOrientationForWindow:(id)win landscape:(BOOL)landscape {
    // v66: forced orientation deleted. This only restores
    // portrait + clears any stored per-app direction, so a
    // window left landscape by v61-v65 comes back portrait.
    // A landscape request is ignored.
    (void)landscape;
    objc_setAssociatedObject(win, kWindowOrientationKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (LCABIsPad()) return;
    UIView *view = [(UIViewController *)win view];
    CGSize baseSize = view.bounds.size;
    if (baseSize.width < 10 || baseSize.height < 10)
        baseSize = view.window ? view.window.bounds.size : CGSizeZero;
    CGFloat lng = MAX(baseSize.width, baseSize.height);
    CGFloat sht = MIN(baseSize.width, baseSize.height);
    if (lng < 10) return;
    id sceneVC = LCABGetObj(win, @"appSceneVC");
    void (^block)(id) = ^(id settings) {
        LCABSetInteger(settings, @"interfaceOrientation",
            UIInterfaceOrientationPortrait);
        LCABSetInteger(settings, @"deviceOrientation",
            UIDeviceOrientationPortrait);
        LCABSetRect(settings, @"frame", CGRectMake(0, 0, sht, lng));
        LCABSetBool(settings, @"foreground", YES);
        LCABSetInteger(settings, @"deactivationReasons", 0);
    };
    SEL updFrame = NSSelectorFromString(@"updateFrameWithSettingsBlock:");
    if (sceneVC && [sceneVC respondsToSelector:updFrame])
        ((void (*)(id, SEL, id))objc_msgSend)(sceneVC, updFrame, block);
    id scene = LCABGetObj(LCABGetObj(sceneVC, @"presenter"), @"scene");
    SEL sceneUpd = NSSelectorFromString(@"updateSettingsWithBlock:");
    if (scene && [scene respondsToSelector:sceneUpd])
        ((void (*)(id, SEL, id))objc_msgSend)(scene, sceneUpd, block);
    LCABLog(@"orientation restore portrait %@",
        objc_getAssociatedObject(win, kWindowNameKey) ?: @"?");
}

- (void)showCardMenuForWindow:(id)win card:(UIView *)card {
    UIView *overlay = self.overlay;
    if (!overlay) return;
    [[overlay viewWithTag:9777] removeFromSuperview];
    NSString *name = objc_getAssociatedObject(win, kWindowNameKey) ?: @"App";
    UIView *dim = [[UIView alloc] initWithFrame:overlay.bounds];
    dim.tag = 9777;
    dim.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                           UIViewAutoresizingFlexibleHeight;
    objc_setAssociatedObject(dim, kConfirmWindowKey, win,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(dim, kConfirmCardKey, card,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UITapGestureRecognizer *tapDim = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(closeConfirmCancelled)];
    tapDim.delegate = self;
    [dim addGestureRecognizer:tapDim];
    CGFloat W = MIN(overlay.bounds.size.width - 64, 320);
    CGFloat H = 230;
    UIView *sheet = [[UIView alloc] initWithFrame:CGRectMake(
        (overlay.bounds.size.width - W) / 2,
        (overlay.bounds.size.height - H) / 2, W, H)];
    sheet.backgroundColor = [UIColor colorWithWhite:0.13 alpha:0.97];
    sheet.layer.cornerRadius = 24;
    sheet.layer.borderWidth = 0.5;
    sheet.layer.borderColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.18].CGColor;
    sheet.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
        UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin |
        UIViewAutoresizingFlexibleBottomMargin;
    [sheet addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(closeConfirmSheetTapped)]];
    UIImage *icon = [self iconForWindow:win];
    if (icon) {
        UIImageView *iv = [[UIImageView alloc] initWithImage:icon];
        iv.frame = CGRectMake((W - 52) / 2, 18, 52, 52);
        iv.layer.cornerRadius = 13;
        iv.layer.masksToBounds = YES;
        iv.layer.contentsRect = CGRectMake(0.06, 0.06, 0.88, 0.88);
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.userInteractionEnabled = NO;
        [sheet addSubview:iv];
    }
    UILabel *title = [[UILabel alloc] initWithFrame:
        CGRectMake(16, 78, W - 32, 26)];
    title.text = name;
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textAlignment = NSTextAlignmentCenter;
    title.userInteractionEnabled = NO;
    [sheet addSubview:title];
    // v66: menu is only 关闭任务 / 取消 everywhere. Phone
    // landscape switch + game mode deleted (aspect ratio).
    NSArray *titles = @[@"关闭任务", @"取消"];
    SEL actions[2] = {@selector(cardMenuCloseTapped),
                      @selector(closeConfirmCancelled)};
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(16, 114 + i * 56, W - 32, 46);
        b.backgroundColor = (i == 0)
            ? [[UIColor systemRedColor] colorWithAlphaComponent:0.9]
            : [[UIColor whiteColor] colorWithAlphaComponent:0.12];
        b.layer.cornerRadius = 14;
        [b setTitle:titles[i] forState:UIControlStateNormal];
        [b setTitleColor:[UIColor whiteColor]
                forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:16
            weight:UIFontWeightMedium];
        [b addTarget:self action:actions[i]
            forControlEvents:UIControlEventTouchUpInside];
        [sheet addSubview:b];
    }
    [dim addSubview:sheet];
    dim.alpha = 0;
    sheet.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [overlay addSubview:dim];
    [overlay bringSubviewToFront:dim];
    [UIView animateWithDuration:0.22 delay:0
        usingSpringWithDamping:0.82 initialSpringVelocity:0.6
        options:UIViewAnimationOptionCurveEaseOut |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{
            dim.alpha = 1;
            sheet.transform = CGAffineTransformIdentity;
        } completion:nil];
}
// Wait until guest scene frames really flip before rebuilding
// the switcher (0.3/0.8/1.5s retries, re-applying only to
// windows that have not flipped). Rebuilding instantly was the
// strip preview: card wide, guest still portrait. targets maps
// window -> @(landscape) so game-mode-off can restore a
// DIFFERENT direction per app in one pass.
- (void)scheduleOrientationFlipCheckForWindows:(NSArray *)wins
                                       targets:(NSMapTable *)targets
                                           tag:(NSString *)tag
                              rebuildSwitcher:(BOOL)rebuild {
    static NSUInteger orientGen;
    NSUInteger gen = ++orientGen;
    __weak LCABHelper *weakSelf = self;
    __block BOOL rebuilt = NO;
    for (NSNumber *delayN in @[@0.3, @0.8, @1.5]) {
        double delay = delayN.doubleValue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(delay * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            if (rebuilt || gen != orientGen) return;
            if (rebuild && (!gSwitcherShown || gSwitcherFading))
                return;
            BOOL allFlipped = YES;
            for (id win in wins) {
                if (![LCABLiveWindows() containsObject:win])
                    continue;
                BOOL land = [[targets objectForKey:win] boolValue];
                id sceneVC = LCABGetObj(win, @"appSceneVC");
                id presenter = LCABGetObj(sceneVC, @"presenter");
                id scene = LCABGetObj(presenter, @"scene");
                id settings = LCABGetObj(scene, @"settings");
                NSValue *f = LCABGetRectState(settings, @"frame");
                CGRect fr = f ? f.CGRectValue : CGRectZero;
                BOOL isLand = fr.size.width > fr.size.height;
                if (isLand != land) {
                    allFlipped = NO;
                    if (delay >= 1.5) {
                        NSNumber *o = LCABGetIntState(settings,
                            @"interfaceOrientation");
                        CGSize gb = [(UIViewController *)win view]
                            .bounds.size;
                        LCABLog(@"%@ readback %@ orient=%@ "
                            @"frame=%.0fx%.0f guestBounds=%.0fx%.0f "
                            @"want=%@ (not flipped, rebuilding "
                            @"with effective preview bounds)",
                            tag,
                            objc_getAssociatedObject(win,
                                kWindowNameKey) ?: @"?",
                            o ?: @"nil", fr.size.width,
                            fr.size.height, gb.width, gb.height,
                            land ? @"landscape" : @"portrait");
                    } else {
                        [weakSelf applyOrientationForWindow:win
                                                  landscape:land];
                    }
                }
            }
            if (allFlipped || delay >= 1.5) {
                rebuilt = YES;
                if (!rebuild || !gSwitcherShown || gSwitcherFading)
                    return;
                LCABLog(@"%@: rebuilding switcher", tag);
                [weakSelf dismissSwitcher];
                @try { [weakSelf showSwitcher]; }
                @catch (NSException *e) {
                    LCABLog(@"%@ switcher rebuild failed: %@", tag, e);
                }
            }
        });
    }
}
- (void)cardMenuCloseTapped {
    UIView *dim = [self.overlay viewWithTag:9777];
    id win = objc_getAssociatedObject(dim, kConfirmWindowKey);
    UIView *card = objc_getAssociatedObject(dim, kConfirmCardKey);
    [dim removeFromSuperview];
    if (!win || ![LCABLiveWindows() containsObject:win]) return;
    // Confirm switch gates ONLY this close choice.
    if (LCABCloseConfirmEnabled())
        [self showCloseConfirmForWindow:win card:card];
    else
        [self performLongPressCloseWindow:win card:card];
}

- (void)showCloseConfirmForWindow:(id)win card:(UIView *)card {
    UIView *overlay = self.overlay;
    if (!overlay) return;
    [[overlay viewWithTag:9777] removeFromSuperview];
    NSString *name = objc_getAssociatedObject(win, kWindowNameKey) ?: @"App";
    UIView *dim = [[UIView alloc] initWithFrame:overlay.bounds];
    dim.tag = 9777;
    dim.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                           UIViewAutoresizingFlexibleHeight;
    objc_setAssociatedObject(dim, kConfirmWindowKey, win,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(dim, kConfirmCardKey, card,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UITapGestureRecognizer *tapDim = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(closeConfirmCancelled)];
    tapDim.delegate = self; // only taps on the dim itself cancel
    [dim addGestureRecognizer:tapDim];

    CGFloat W = MIN(overlay.bounds.size.width - 64, 320);
    UIView *sheet = [[UIView alloc] initWithFrame:CGRectMake(
        (overlay.bounds.size.width - W) / 2,
        (overlay.bounds.size.height - 196) / 2, W, 196)];
    sheet.backgroundColor = [UIColor colorWithWhite:0.13 alpha:0.97];
    sheet.layer.cornerRadius = 24;
    sheet.layer.borderWidth = 0.5;
    sheet.layer.borderColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.18].CGColor;
    sheet.layer.shadowColor = [UIColor blackColor].CGColor;
    sheet.layer.shadowOpacity = 0.45;
    sheet.layer.shadowRadius = 24;
    sheet.layer.shadowOffset = CGSizeMake(0, 10);
    sheet.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
        UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin |
        UIViewAutoresizingFlexibleBottomMargin;
    // Swallow taps on the sheet itself (dim tap = cancel).
    [sheet addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(closeConfirmSheetTapped)]];

    UIImage *icon = [self iconForWindow:win];
    if (icon) {
        UIImageView *iv = [[UIImageView alloc] initWithImage:icon];
        iv.frame = CGRectMake((W - 52) / 2, 20, 52, 52);
        iv.layer.cornerRadius = 13;
        iv.layer.masksToBounds = YES;
        iv.layer.contentsRect = CGRectMake(0.06, 0.06, 0.88, 0.88);
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.userInteractionEnabled = NO;
        [sheet addSubview:iv];
    }
    UILabel *title = [[UILabel alloc] initWithFrame:
        CGRectMake(16, 82, W - 32, 26)];
    title.text = [NSString stringWithFormat:@"关闭「%@」？", name];
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textAlignment = NSTextAlignmentCenter;
    title.userInteractionEnabled = NO;
    [sheet addSubview:title];
    UILabel *sub = [[UILabel alloc] initWithFrame:
        CGRectMake(16, 108, W - 32, 20)];
    sub.text = @"该任务将被结束";
    sub.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    sub.font = [UIFont systemFontOfSize:13];
    sub.textAlignment = NSTextAlignmentCenter;
    sub.userInteractionEnabled = NO;
    [sheet addSubview:sub];

    CGFloat btnW = (W - 48) / 2;
    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.frame = CGRectMake(16, 140, btnW, 44);
    cancel.backgroundColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.12];
    cancel.layer.cornerRadius = 14;
    [cancel setTitle:@"取消" forState:UIControlStateNormal];
    [cancel setTitleColor:[UIColor whiteColor]
                 forState:UIControlStateNormal];
    cancel.titleLabel.font =
        [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    [cancel addTarget:self action:@selector(closeConfirmCancelled)
        forControlEvents:UIControlEventTouchUpInside];
    [sheet addSubview:cancel];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.frame = CGRectMake(32 + btnW, 140, btnW, 44);
    closeBtn.backgroundColor = [UIColor systemRedColor];
    closeBtn.layer.cornerRadius = 14;
    [closeBtn setTitle:@"关闭" forState:UIControlStateNormal];
    [closeBtn setTitleColor:[UIColor whiteColor]
                   forState:UIControlStateNormal];
    closeBtn.titleLabel.font =
        [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [closeBtn addTarget:self action:@selector(closeConfirmConfirmed)
        forControlEvents:UIControlEventTouchUpInside];
    [sheet addSubview:closeBtn];

    [dim addSubview:sheet];
    dim.alpha = 0;
    sheet.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [overlay addSubview:dim];
    [overlay bringSubviewToFront:dim];
    [UIView animateWithDuration:0.22 delay:0
        usingSpringWithDamping:0.82 initialSpringVelocity:0.6
        options:UIViewAnimationOptionCurveEaseOut |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{
            dim.alpha = 1;
            sheet.transform = CGAffineTransformIdentity;
        } completion:nil];
}
- (void)closeConfirmSheetTapped {}
- (void)closeConfirmCancelled {
    UIView *dim = [self.overlay viewWithTag:9777];
    if (!dim) return;
    id win = objc_getAssociatedObject(dim, kConfirmWindowKey);
    LCABLog(@"long-press close cancelled %@",
        objc_getAssociatedObject(win, kWindowNameKey) ?: @"?");
    [UIView animateWithDuration:0.16 animations:^{
        dim.alpha = 0;
    } completion:^(__unused BOOL f) {
        [dim removeFromSuperview];
    }];
}
- (void)closeConfirmConfirmed {
    UIView *dim = [self.overlay viewWithTag:9777];
    if (!dim) return;
    id win = objc_getAssociatedObject(dim, kConfirmWindowKey);
    UIView *card = objc_getAssociatedObject(dim, kConfirmCardKey);
    [dim removeFromSuperview];
    if (!win || ![LCABLiveWindows() containsObject:win]) {
        LCABLog(@"long-press close confirmed: window already gone");
        return;
    }
    LCABLog(@"long-press close confirmed %@",
        objc_getAssociatedObject(win, kWindowNameKey) ?: @"?");
    [self performLongPressCloseWindow:win card:card];
}
- (void)performLongPressCloseWindow:(id)win card:(UIView *)card {
    if (!win || ![LCABLiveWindows() containsObject:win]) return;
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];
    self.overlay.userInteractionEnabled = NO;
    [UIView animateWithDuration:0.22 delay:0
        options:UIViewAnimationOptionCurveEaseIn |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{
            card.transform = CGAffineTransformScale(
                CGAffineTransformMakeTranslation(0, -18), 0.90, 0.90);
            card.alpha = 0;
        } completion:^(__unused BOOL f) {
            [card removeFromSuperview];
            [self.cards removeObject:card];
            if ([LCABLiveWindows() containsObject:win]) {
                [self closeWindowAndReturnToRecent:win];
            } else {
                self.overlay.userInteractionEnabled = YES;
            }
        }];
}

- (void)cardPanned:(UIPanGestureRecognizer *)pan {
    UIView *card = pan.view;
    CGPoint t = [pan translationInView:card.superview];
    // Direction lock by translation (v17): once the drag is clearly
    // vertical it owns the card and freezes horizontal scrolling;
    // clearly horizontal drags never move the card.
    static const void *kPanLockKey = &kPanLockKey;
    NSNumber *lock = objc_getAssociatedObject(pan, kPanLockKey);
    if (pan.state == UIGestureRecognizerStateBegan) {
        objc_setAssociatedObject(pan, kPanLockKey, @0,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        lock = @0;
    }
    if (lock.integerValue == 0 &&
        (fabs(t.x) > 12 || fabs(t.y) > 12)) {
        lock = @(fabs(t.y) > fabs(t.x) ? 1 : 2); // 1=vertical 2=horizontal
        objc_setAssociatedObject(pan, kPanLockKey, lock,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (lock.integerValue == 1 &&
            [card.superview isKindOfClass:[UIScrollView class]])
            [(UIScrollView *)card.superview setScrollEnabled:NO];
        if (lock.integerValue == 2) {
            // v23 horizontal lock: hand the drag fully to the scroll
            // view. Cancelling our own pan (disable+enable) stops it
            // competing for the rest of this touch; the scroll pan,
            // already recognizing simultaneously, keeps scrolling.
            pan.enabled = NO;
            pan.enabled = YES;
            return;
        }
    }
    if (pan.state == UIGestureRecognizerStateChanged) {
        if (lock.integerValue != 1) return;
        // 1:1 follow upward, rubber-band resistance downward.
        CGFloat ty = t.y < 0 ? t.y : t.y * 0.25;
        // Keep native overlap scale from scrollViewDidScroll.
        CGFloat sc = MAX(0.96, card.transform.a);
        card.transform = CGAffineTransformMakeTranslation(0, ty);
        card.transform = CGAffineTransformScale(card.transform, sc, sc);
    } else if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        if ([card.superview isKindOfClass:[UIScrollView class]])
            [(UIScrollView *)card.superview setScrollEnabled:YES];
        objc_setAssociatedObject(pan, kPanLockKey, @0,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CGPoint v = [pan velocityInView:card.superview];
        // Grid cards are shorter: scale the close threshold down.
        CGFloat closeDy = MIN(80, MAX(40, card.bounds.size.height * 0.3));
        if (lock.integerValue == 1 && (t.y < -closeDy || v.y < -600)) {
            NSArray *wins = LCABLiveWindows();
            NSInteger idx = card.tag;
            [UIView animateWithDuration:0.25 animations:^{
                card.transform = CGAffineTransformMakeTranslation(0, -card.bounds.size.height - 80);
                card.alpha = 0;
            } completion:^(BOOL f) {
                // v22: remove the card itself first, then close via
                // the shared path (discard preview + unregister, so
                // no black frame/card survives), which dismisses
                // the switcher and returns to the most recent
                // remaining app automatically.
                [card removeFromSuperview];
                [self.cards removeObject:card];
                if (idx >= 0 && idx < (NSInteger)wins.count &&
                    [LCABLiveWindows() containsObject:wins[idx]]) {
                    [self closeWindowAndReturnToRecent:wins[idx]];
                } else {
                    LCABLog(@"swipe close: stale card idx=%ld windows=%lu",
                        (long)idx, (unsigned long)wins.count);
                    [self dismissSwitcher];
                    id survivor = LCABLiveWindows().lastObject;
                    if (survivor) {
                        self.vc = survivor;
                        LCABBringFront(survivor, YES);
                        LCABSetCurrentWindow(survivor, 3);
                        [self reassertFloatingButton];
                    } else {
                        [self reassertFloatingButton];
                    }
                }
            }];
        } else if (lock.integerValue == 1) {
            // Vertical drag released below threshold: spring back.
            // Horizontal drags (lock 2) must NOT touch the transform:
            // scrollViewDidScroll owns the overlap scale while the
            // user is scrolling sideways (v23).
            [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.82
                  initialSpringVelocity:0.6
                                options:UIViewAnimationOptionAllowUserInteraction
                             animations:^{ card.transform = CGAffineTransformIdentity; }
                             completion:nil];
        }
    }
}

@end

static const void *kHelperKey = &kHelperKey;
static LCABHelper *LCABHelperFor(id vc) {
    LCABHelper *h = objc_getAssociatedObject(vc, kHelperKey);
    if (!h) {
        h = [LCABHelper new];
        h.vc = vc;
        objc_setAssociatedObject(vc, kHelperKey, h, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return h;
}

#pragma mark - Current-window watchdog

// After opening/switching, LC asynchronously adds, maximizes and
// fronts windows (and its dock/minimize logic can hide ours), which
// used to bury the second app and the floating button. For a few
// seconds, re-assert: current window attached, fullscreen, front,
// others hidden, button on top. Stops on switcher open / new target.
// v13 crash fix: v12 declared `__weak __block void (^weakTick)(void)`
// but never assigned it, then passed it to dispatch_async/dispatch_after.
// dispatching a NULL block segfaults immediately, and LCABSetCurrentWindow
// is called from the window init hook -- so opening ANY app inside
// LiveContainer crashed LC itself. Rewritten as a plain recursive
// function: every dispatched block is a real literal, the window is
// captured weakly, and the generation counter stops stale chains.
static void LCABEnforceStep(NSUInteger gen, id vc) {
    if (gen != gEnforceGen) return;
    if (!vc || gCurrentWindow != vc) return;
    if ([NSDate timeIntervalSinceReferenceDate] > gEnforceUntil) return;
    if (!gSwitcherShown && !gSwitcherFading &&
        [LCABLiveWindows() containsObject:vc]) {
        UIView *view = [(UIViewController *)vc view];
        if (view && !view.superview) {
            // Detached (LC removed it): reattach to LC's hosting view.
            UIView *hosting = LCABGetObj(LCABDock(), @"windowHostingView");
            if ([hosting isKindOfClass:[UIView class]])
                [hosting addSubview:view];
        }
        // v24: this ticked every 0.4s for seconds after each switch,
        // re-running applyFullscreen+install+bringFront (dock hide,
        // layout, button reinstall) even when everything was already
        // correct -- a periodic hitch right after switching. Only
        // act when something is actually wrong.
        BOOL othersHidden = YES;
        for (id other in LCABLiveWindows()) {
            if (other == vc) continue;
            if (![(UIViewController *)other view].hidden) {
                othersHidden = NO; break;
            }
        }
        CGSize hostSize = view.superview
            ? view.superview.bounds.size : CGSizeZero;
        BOOL fullscreenSize = hostSize.width > 10 &&
            fabs(view.bounds.size.width - hostSize.width) < 2 &&
            fabs(view.bounds.size.height - hostSize.height) < 2;
        BOOL correct = view && view.superview && !view.hidden &&
            view.alpha == 1 && CGAffineTransformIsIdentity(view.transform) &&
            (LCABIsMaximized(vc) || fullscreenSize) &&
            [[LCABHelper sharedHelper] geometryIsFullscreenForWindow:vc] &&
            othersHidden &&
            gFloatingButton && !gFloatingButton.hidden;
        if (!correct) {
            [LCABHelperFor(vc) applyFullscreen];
            LCABBringFront(vc, YES);
            [[LCABHelper sharedHelper] reassertFloatingButton];
        }
    }
    __weak id weakVC = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        id cur = weakVC;
        if (cur) LCABEnforceStep(gen, cur);
    });
}

static void LCABSetCurrentWindow(id vc, NSTimeInterval enforceSeconds) {
    if (!vc) return;
    gCurrentWindow = vc;
    gEnforceUntil = [NSDate timeIntervalSinceReferenceDate] + enforceSeconds;
    NSUInteger gen = ++gEnforceGen;
    __weak id weakVC = vc;
    dispatch_async(dispatch_get_main_queue(), ^{
        id cur = weakVC;
        if (cur) LCABEnforceStep(gen, cur);
    });
}

#pragma mark - Swizzles


// v92: LC AppScene init builds userInfo dict literal
// {hostUrlScheme, selected=bundleId, selectedContainer=dataUUID,...}
// objects[2]=dataUUID nil crashes. dataUUID nil when app has no
// container yet (uiSelectedContainer nil -> selectedContainer unset).
// v91 guard in Decorated init alone still crashed on phone, so
// ensure container at EVERY entry: launcher (before LC reads
// defaults), Decorated init, and AppScene init itself.
static NSString *LCABEnsureContainer(id uuid, id bundleId) {
    if ([uuid isKindOfClass:[NSString class]] && [(NSString*)uuid length])
        return uuid;
    NSString *u = [NSUUID UUID].UUIDString;
    LCABLog(@"ensure container: uuid nil -> generated %@ bundle=%@", u, bundleId);
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray *bases = [NSMutableArray array];
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs.length) [bases addObject:[docs stringByAppendingPathComponent:@"Data/Application"]];
    for (NSString *clsName in @[@"LCSharedUtils", @"LCUtils"]) {
        Class cls = LCABFindClass(clsName);
        SEL sel = NSSelectorFromString(@"appGroupPath");
        if (!cls || ![cls respondsToSelector:sel]) continue;
        @try {
            id ag = ((id (*)(id, SEL))objc_msgSend)(cls, sel);
            NSString *pp = [ag isKindOfClass:[NSURL class]] ? [(NSURL*)ag path] : ([ag isKindOfClass:[NSString class]] ? ag : nil);
            if (pp.length) [bases addObject:[pp stringByAppendingPathComponent:@"LiveContainer/Data/Application"]];
        } @catch (__unused NSException *e) {}
        break;
    }
    for (NSString *base in bases) {
        NSString *folder = [base stringByAppendingPathComponent:u];
        [fm createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *plistPath = [folder stringByAppendingPathComponent:@"LCContainerInfo.plist"];
        if (![fm fileExistsAtPath:plistPath]) {
            NSDictionary *dict = @{@"appIdentifier": ([bundleId isKindOfClass:[NSString class]] ? bundleId : @""),
                @"name": u, @"keychainGroupId": @0, @"isolateAppGroup": @NO, @"spoofIdentifierForVendor": @NO};
            NSData *data = [NSPropertyListSerialization dataWithPropertyList:dict format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
            [data writeToFile:plistPath atomically:YES];
        }
    }
    return u;
}
// v93: v92 fixed the dict crash, next line crashed:
// __NSArrayM insertObject nil at AppScene init+1652. LC source
// (AppSceneViewController.m init): bookmarks NSMutableArray,
// addObject: bundle bookmark / tweaks bookmark UNGUARDED
// (only container bookmark is nil-checked). bundle is
// [LCSharedUtils findBundleWithBundleId:bundleId ...] which
// looks up Documents/Applications/<bundleId> then shared
// LiveContainer/Applications/<bundleId> -- bundleId here is
// the relative bundle path (selected), NOT the bundle
// identifier. If it doesn't resolve (stale selected, actual
// bundle id passed, app moved/deleted) bundle=nil, bookmark
// nil, addObject:nil throws. Delegate is NOT inserted into
// any array; v92's delegate=self substitution was wrong
// (self doesn't implement the delegate protocol) -- preserve
// the original delegate exactly, nil included.
// Preflight replicates LC's bookmark targets: resolve
// bundleId via installed-apps scan if needed, create
// Tweaks + container dirs, test bookmarks. Returns resolved
// bundleId, or nil if orig would crash on a nil bookmark.
// v94: builtin apps (builtinSideStore etc.) have no bundle on
// disk; multitask preflight aborts and cover timed out (log
// 2026-12-27 00:04). They must go through LC native standard
// launch, never our multitask redirect.
static BOOL LCABIsBuiltinApp(id v) {
    return [v isKindOfClass:[NSString class]] &&
        [(NSString *)v hasPrefix:@"builtin"];
}
static void LCABHideCoverNow(NSString *reason) {
    if (gLaunchCoverView)
        [[LCABHelper sharedHelper] hideLaunchCoverGen:gLaunchCoverGen
                                               reason:reason];
}
static NSString *LCABPreflightBookmarks(id bundleId, id uuid) {
    if (![bundleId isKindOfClass:[NSString class]] ||
        ![(NSString *)bundleId length])
        return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *docURL = [fm URLsForDirectory:NSDocumentDirectory
                               inDomains:NSUserDomainMask].lastObject;
    if ([[NSUserDefaults standardUserDefaults]
            boolForKey:@"LCSharePrivateDataWithLiveProcess"]) {
        NSData *bm = [docURL bookmarkDataWithOptions:(1 << 11)
            includingResourceValuesForKeys:nil relativeToURL:nil
                                    error:nil];
        LCABLog(@"preflight sharePrivate docBookmark=%d", bm != nil);
        if (!bm) // orig would addObject:nil; fall to else-branch
            [[NSUserDefaults standardUserDefaults]
                setBool:NO forKey:@"LCSharePrivateDataWithLiveProcess"];
        else
            return bundleId;
    }
    // Ensure LC's unguarded bookmark targets exist.
    [fm createDirectoryAtPath:
        [[docURL path] stringByAppendingPathComponent:@"Tweaks"]
        withIntermediateDirectories:YES attributes:nil error:nil];
    if ([uuid isKindOfClass:[NSString class]] &&
        [(NSString *)uuid length])
        [fm createDirectoryAtPath:
            [[docURL path] stringByAppendingPathComponent:
                [NSString stringWithFormat:@"Data/Application/%@",
                    uuid]]
            withIntermediateDirectories:YES attributes:nil error:nil];
    Class sharedCls = LCABFindClass(@"LCSharedUtils");
    SEL findSel = NSSelectorFromString(
        @"findBundleWithBundleId:isSharedAppOut:");
    if (!sharedCls || ![sharedCls respondsToSelector:findSel]) {
        LCABLog(@"preflight: LCSharedUtils/findBundle missing, pass");
        return bundleId;
    }
    bool isShared = false;
    NSBundle *bundle = ((id (*)(id, SEL, id, bool *))objc_msgSend)(
        sharedCls, findSel, bundleId, &isShared);
    LCABLog(@"preflight bundle=%@ found=%@ shared=%d",
        bundleId, bundle.bundlePath ?: @"nil", isShared);
    if (isShared) return bundleId; // LC skips bookmarks entirely
    if (!bundle) {
        // bundleId may be the real bundle identifier or display
        // name; resolve to relativeBundlePath via installed scan.
        for (id info in [[LCABHelper sharedHelper] scanInstalledApps]) {
            NSString *rel = LCABGetStr(info, @"relativeBundlePath");
            if (!rel.length)
                rel = LCABGetStr(info, @"bundlePath").lastPathComponent;
            if (!rel.length) continue;
            if ([LCABGetStr(info, @"bundleIdentifier")
                    isEqualToString:bundleId] ||
                [LCABGetStr(info, @"displayName")
                    isEqualToString:bundleId]) {
                bool shared2 = false;
                NSBundle *b2 = ((id (*)(id, SEL, id, bool *))
                    objc_msgSend)(sharedCls, findSel, rel, &shared2);
                LCABLog(@"preflight resolved %@ -> %@ found=%@ shared=%d",
                    bundleId, rel, b2.bundlePath ?: @"nil", shared2);
                if (b2) { bundle = b2; bundleId = rel; break; }
            }
        }
    }
    if (!bundle || !bundle.bundleURL) {
        LCABLog(@"preflight ABORT: bundle unresolved for %@, "
                @"orig would addObject:nil bookmark", bundleId);
        return nil;
    }
    NSData *bundleBM = [bundle.bundleURL
        bookmarkDataWithOptions:(1 << 11)
        includingResourceValuesForKeys:nil relativeToURL:nil error:nil];
    NSURL *tweaksURL = [docURL URLByAppendingPathComponent:@"Tweaks"];
    NSData *tweaksBM = [tweaksURL bookmarkDataWithOptions:(1 << 11)
        includingResourceValuesForKeys:nil relativeToURL:nil error:nil];
    LCABLog(@"preflight bookmarks bundle=%d tweaks=%d",
        bundleBM != nil, tweaksBM != nil);
    if (!bundleBM || !tweaksBM) return nil;
    return bundleId;
}
static id (*orig_appSceneInit)(id, SEL, id, id, id);
static id lcab_appSceneInit(id self, SEL _cmd, id bundleId, id uuid, id delegate) {
    LCABLog(@"appScene init bundle=%@ uuid=%@ delegate=%@", bundleId, uuid,
        delegate ? NSStringFromClass([delegate class]) : @"nil");
    if (![bundleId isKindOfClass:[NSString class]] || ![(NSString*)bundleId length]) {
        bundleId = [[NSUserDefaults standardUserDefaults] stringForKey:@"selected"] ?: @"unknown.bundle";
        LCABLog(@"appScene bundleId nil -> %@", bundleId);
    }
    uuid = LCABEnsureContainer(uuid, bundleId);
    // v93: preserve original delegate exactly (Decorated VC);
    // never substitute self -- it lacks the delegate methods.
    NSString *resolved = LCABPreflightBookmarks(bundleId, uuid);
    if (!resolved) {
        LCABLog(@"appScene init ABORT bundle=%@ (nil bookmark crash "
                @"prevented)", bundleId);
        LCABHideCoverNow(@"preflight-abort");
        SEL errSel = NSSelectorFromString(
            @"appSceneVC:didInitializeWithError:");
        if (delegate && [delegate respondsToSelector:errSel]) {
            NSError *err = [NSError errorWithDomain:@"LCAdvancedBackground"
                code:93 userInfo:@{NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:
                        @"找不到应用包 %@，已阻止崩溃", bundleId]}];
            ((void (*)(id, SEL, id, id))objc_msgSend)(
                delegate, errSel, self, err);
        }
        return nil;
    }
    return orig_appSceneInit(self, _cmd, resolved, uuid, delegate);
}

static id (*orig_init)(id, SEL, id, id, id, id);
static id lcab_init(id self, SEL _cmd, id name, id bundleId, id uuid, id rootVC) {
    // v21: never let a plain/our-window rootVC reach orig_init --
    // Decorated init addChilds to it after adding its view under
    // LC's UIHostingController, and a mismatch throws (04:17 crash
    // on second launch). Substitute the hosting owner instead.
    LCABLog(@"init %@ bundle=%@ uuid=%@ rootVC=%@", name, bundleId, uuid,
        [rootVC isKindOfClass:[UIViewController class]]
            ? NSStringFromClass([rootVC class]) : @"nil/other");
    // v91 nil guard (2026-12-26 23:42 iPad): LC builds a
    // dictionary from these args inside AppScene init; any nil
    // throws "attempt to insert nil object". dataUUID is nil
    // when the app's container was never created (first run
    // forced into multitask by our redirect/default). Fill
    // every hole before orig_init, creating the container
    // folder+plist like the picker path does.
    if (![bundleId isKindOfClass:[NSString class]] ||
        ![(NSString *)bundleId length]) {
        LCABLog(@"init ABORT: bundleId nil/other, not calling orig");
        LCABHideCoverNow(@"init-abort");
        return nil;
    }
    if (![name isKindOfClass:[NSString class]] ||
        ![(NSString *)name length])
        name = bundleId;
    uuid = LCABEnsureContainer(uuid, bundleId);
    // v93: abort here (LCUtils nil-messaging is safe) rather
    // than let AppScene init addObject:nil bookmark and crash,
    // or return nil AppScene into Decorated addChild (throws).
    NSString *resolvedBundle = LCABPreflightBookmarks(bundleId, uuid);
    if (!resolvedBundle) {
        LCABLog(@"init ABORT: preflight failed bundle=%@ name=%@",
            bundleId, name);
        LCABHideCoverNow(@"preflight-abort");
        return nil;
    }
    bundleId = resolvedBundle;
    rootVC = LCABCorrectRootVC(rootVC);
    // v83: cover BEFORE orig_init creates the native windowed
    // view -- the launcher-entry cover (v78) was still one step
    // late on first-app direct launch and a frame of the native
    // small window showed. Only when nothing is on screen yet
    // (picker/multi-open already covered or visible).
    if (!gLaunchCoverView && !gSwitcherShown &&
        !LCABAnyGuestVisible()) {
        NSString *disp = [name isKindOfClass:[NSString class]] &&
            [(NSString *)name length] ? name : @"App";
        NSString *uuidStr = [uuid isKindOfClass:[NSString class]]
            ? uuid : nil;
        LCABHelper *h = [LCABHelper sharedHelper];
        NSUInteger coverGen = [h showLaunchCoverForName:disp
                                                   icon:nil];
        [h waitLaunchCoverGen:coverGen uuid:uuidStr name:disp
                      started:[NSDate timeIntervalSinceReferenceDate]];
        LCABLog(@"launch cover pre-init %@ uuid=%@", disp,
                uuidStr ?: @"-");
    }
    id vc = orig_init(self, _cmd, name, bundleId, uuid, rootVC);
    if (vc) {
        if ([name isKindOfClass:[NSString class]] && [(NSString *)name length])
            objc_setAssociatedObject(vc, kWindowNameKey, name,
                                     OBJC_ASSOCIATION_COPY_NONATOMIC);
        if ([bundleId isKindOfClass:[NSString class]] && [(NSString *)bundleId length])
            objc_setAssociatedObject(vc, kWindowBundleKey, bundleId,
                                     OBJC_ASSOCIATION_COPY_NONATOMIC);
        if ([uuid isKindOfClass:[NSString class]] && [(NSString *)uuid length])
            objc_setAssociatedObject(vc, kWindowUUIDKey, uuid,
                                     OBJC_ASSOCIATION_COPY_NONATOMIC);
        LCABLog(@"window opened name=%@ bundle=%@ uuid=%@ total=%lu",
            name, bundleId, uuid,
            (unsigned long)LCABLiveWindows().count + 1);
        objc_setAssociatedObject(vc, kWindowOpenedAtKey,
            @([NSDate timeIntervalSinceReferenceDate]),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        LCABRegisterWindow(vc); // fixed open-order slot, appended last
        LCABSetCurrentWindow(vc, 12);
        // New app (incl. second multi-open): fullscreen it, hide the
        // others, and keep re-asserting the floating button for a few
        // seconds -- LC adds/maximizes the window asynchronously and
        // used to bury/remove the button after our one-shot install.
        for (NSNumber *delay in @[@0, @0.45, @1.2, @2.5]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                if (gSwitcherShown) return;
                if (![LCABLiveWindows() containsObject:vc]) return;
                [LCABHelperFor(vc) applyFullscreen];
                LCABBringFront(vc, YES);
                [[LCABHelper sharedHelper] reassertFloatingButton];
                if (delay.doubleValue == 2.5) {
                    UIView *gv = [(UIViewController *)vc view];
                    LCABLog(@"direct launch floating判定 %@ "
                            @"guestVisible=%d allowed=%d home=%d "
                            @"btnHidden=%d btnCenter=%.0f,%.0f "
                            @"host=%.0fx%.0f guestWin=%@ alpha=%.2f",
                        name, LCABAnyGuestVisible(),
                        LCABFloatingAllowedHere(),
                        LCABHomeFloatingEnabled(),
                        gFloatingButton ? gFloatingButton.hidden : -1,
                        gFloatingButton.center.x,
                        gFloatingButton.center.y,
                        gFloatingButton.superview.bounds.size.width,
                        gFloatingButton.superview.bounds.size.height,
                        gv.window ? NSStringFromClass([gv.window class])
                                  : @"nil",
                        gv.alpha);
                }
            });
        }
    }
    return vc;
}

static void (*orig_updateVertical)(id, SEL);
static void lcab_updateVertical(id self, SEL _cmd) {
    // While the switcher is open this window's real view lives scaled
    // inside a card (realtime preview); LC layout would reset its
    // frame. Suppress until restoreLivePreviews re-triggers it.
    if (gSwitcherShown) return;
    // collapsed dock + maximized => LC itself hides window bar (navBarHeight 0)
    id dock = LCABDock();
    if (dock) { LCABSetBool(dock, @"isCollapsed", YES); }
    orig_updateVertical(self, _cmd);
    dispatch_async(dispatch_get_main_queue(), ^{
        id resize = LCABGetObj(self, @"resizeHandle");
        if ([resize isKindOfClass:[UIView class]]) { [(UIView *)resize setHidden:YES]; [(UIView *)resize setAlpha:0]; }
        id nav = LCABGetObj(self, @"navigationBar");
        if (LCABIsMaximized(self) && [nav isKindOfClass:[UIView class]]) { [(UIView *)nav setHidden:YES]; [(UIView *)nav setAlpha:0]; }
        UIView *view = [(UIViewController *)self view];
        view.layer.cornerRadius = 0;
        view.layer.borderWidth = 0;
        LCABHelper *h = objc_getAssociatedObject(self, kHelperKey);
        if (h) [h bringStripsFront];
    });
}

// v29: native close/minimize (LC's own window bar / dock) must
// drop the guest backdrop, or the opaque hosting view would keep
// covering LC home with black after the last app goes away.
static void (*orig_closeWindow)(id, SEL);
static void lcab_closeWindow(id self, SEL _cmd) {
    orig_closeWindow(self, _cmd);
    // v37: native close must unregister, or the closed window
    // stayed in both registries as a black residual card.
    // Idempotent: our swipe-close path unregisters again after.
    LCABUnregisterWindow(self);
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL anyLeft = NO;
        for (id win in LCABLiveWindows()) {
            if (win == self) continue;
            UIView *v = [(UIViewController *)win view];
            if (v && v.superview) { anyLeft = YES; break; }
        }
        if (!anyLeft) {
            LCABSetGuestBackdrop(NO);
            LCABLog(@"native close: no apps left, backdrop off");
            [[LCABHelper sharedHelper] reassertFloatingButton];
        }
    });
}
static void (*orig_minimizeWindow)(id, SEL);
static void lcab_minimizeWindow(id self, SEL _cmd) {
    orig_minimizeWindow(self, _cmd);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(0.35 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
        BOOL anyVisible = NO;
        for (id win in LCABLiveWindows()) {
            UIView *v = [(UIViewController *)win view];
            if (v && v.superview && !v.hidden && v.alpha > 0.5) {
                anyVisible = YES; break;
            }
        }
        if (!anyVisible) LCABSetGuestBackdrop(NO);
    });
}

static void (*orig_showDock)(id, SEL);
static void lcab_showDock(id self, SEL _cmd) {
    for (id vc in LCABLiveWindows()) {
        UIView *view = [(UIViewController *)vc view];
        if (view && !view.hidden && view.alpha > 0.5) return; // fullscreen app: no Dock
    }
    orig_showDock(self, _cmd);
}

static void (*orig_toggleCollapse)(id, SEL);
static void lcab_toggleCollapse(id self, SEL _cmd) {
    LCABSetBool(self, @"isCollapsed", YES);
}


typedef void (*LCABStdOrigFwd)(id, SEL, id);
static LCABStdOrigFwd orig_std[6];
static SEL orig_std_sel[6];
static Class orig_std_cls[6]; // v95
static void (*orig_launchGuest)(id, SEL, id, id);
// v95: builtin* (builtinSideStore) opens, but ONLY through LC's
// original native standard launcher (launchToGuestAppWithClassicMode:,
// slot 5 = LCSharedUtils on this build). Never our multitask
// redirect/cover: builtin has no bundle on disk, multitask init
// crashed on nil bookmark (v90-v93) and v94 no-op left it unopened.
static BOOL LCABLaunchBuiltinNative(NSString *rel) {
    // Prefer ClassicMode (proven native path, log slot=5), then
    // the other standard candidates in reverse slot order.
    int order[6] = {5, 2, 4, 1, 3, 0};
    for (int i = 0; i < 6; i++) {
        int slot = order[i];
        if (!orig_std[slot] || !orig_std_cls[slot]) continue;
        // v96: StikDebug bounced back to LC home with classic=NO
        // + forced multitask default. Native builtin launch is
        // classic standard launch: selected=builtin, no container,
        // multitask OFF, classicMode=YES.
        NSUserDefaults *bud = [NSUserDefaults standardUserDefaults];
        [bud setObject:rel forKey:@"selected"];
        [bud removeObjectForKey:@"selectedContainer"];
        [bud setBool:NO forKey:@"LCLaunchInMultitaskMode"];
        [bud synchronize];
        BOOL classic = [NSStringFromSelector(orig_std_sel[slot])
            containsString:@"ClassicMode"];
        LCABLog(@"builtin %@ native passthrough slot=%d sel=%@ classic=%d multitask=0 selected=%@",
                rel, slot, NSStringFromSelector(orig_std_sel[slot]),
                classic, [bud stringForKey:@"selected"]);
        LCABHideCoverNow(@"builtin-native");
        orig_std[slot](orig_std_cls[slot], orig_std_sel[slot],
                       classic ? (__bridge id)(void *)(uintptr_t)1 : nil);
        return YES;
    }
    LCABLog(@"builtin %@ native passthrough FAILED: no orig std", rel);
    LCABHideCoverNow(@"builtin-native-failed");
    return NO;
}
static void lcab_launchGuest(id self, SEL _cmd, id name, id completion) {
    {
        NSString *sel0 = [[NSUserDefaults standardUserDefaults]
            stringForKey:@"selected"];
        if (LCABIsBuiltinApp(sel0) || LCABIsBuiltinApp(name)) {
            NSString *rel = LCABIsBuiltinApp(sel0) ? sel0 : name;
            LCABLog(@"builtin %@ multitask entry -> native", rel);
            BOOL ok = LCABLaunchBuiltinNative(rel);
            if (completion)
                ((void (^)(NSNumber *, NSError *))completion)(
                    nil, ok ? nil : [NSError errorWithDomain:@"LCAB"
                        code:95 userInfo:nil]);
            return;
        }
    }
    NSUInteger coverGen = 0;
    if (!gLaunchCoverView && !gSwitcherShown &&
        !LCABAnyGuestVisible()) {
        NSString *disp = [name isKindOfClass:[NSString class]] &&
            [(NSString *)name length] ? name : @"App";
        NSString *uuid = [[NSUserDefaults standardUserDefaults]
            stringForKey:@"selectedContainer"];
        LCABHelper *h = [LCABHelper sharedHelper];
        coverGen = [h showLaunchCoverForName:disp icon:nil];
        [h waitLaunchCoverGen:coverGen uuid:uuid name:disp
                      started:[NSDate timeIntervalSinceReferenceDate]];
        LCABLog(@"launch cover first-app %@ uuid=%@", disp, uuid ?: @"-");
    }
    void (^origCompletion)(NSNumber *, NSError *) = completion;
    void (^wrapped)(NSNumber *, NSError *) =
        ^(NSNumber *pid, NSError *err) {
            if (err && coverGen)
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[LCABHelper sharedHelper]
                        hideLaunchCoverGen:coverGen reason:@"launch-error"];
                });
            if (origCompletion) origCompletion(pid, err);
        };
    { // v92: fill selectedContainer before LC reads+removes it
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSString *sel = [ud stringForKey:@"selected"];
        NSString *cont = [ud stringForKey:@"selectedContainer"];
        LCABLog(@"launchGuest %@ selected=%@ container=%@", name, sel, cont);
        if (!cont.length) {
            cont = LCABEnsureContainer(nil, sel);
            [ud setObject:cont forKey:@"selectedContainer"];
            [ud synchronize];
        }
    }
    orig_launchGuest(self, _cmd, name, wrapped);
}

// v84: LC home direct tap flashed the PHONE HOME SCREEN then
// entered the app with no floating ball (video 07:24). That is
// LC's STANDARD launch: launchToGuestApp exits LC's UI and the
// guest takes over the process -- no multitask window is ever
// created, so no ball. Redirect the standard launcher to the
// multitask launcher: runApp has already set selected /
// selectedContainer and signed by the time it calls here, which
// is exactly what launchMultitaskGuestApp reads. Also force
// LC's own LCLaunchInMultitaskMode default on at load so runApp
// picks multitask itself; this hook is the safety net.
// v85: v84 hooked launchToGuestApp[/WithURL:] on LCUtils only
// and both missed (log std=0 url=0): this LC build's standard
// path lives on LCSharedUtils as launchToGuestAppWithClassicMode:
// (and the LCUtils wrappers may not exist in this build). Hook
// every candidate on BOTH classes; enumeration at install logs
// the real launch* method names so a miss is diagnosable.
typedef LCABStdOrigFwd LCABStdOrig;
static void LCABRedirectStandardLaunch(id self, id url,
                                       int slot, id arg) {
    if (![NSThread isMainThread]) {
        dispatch_sync(dispatch_get_main_queue(), ^{
            LCABRedirectStandardLaunch(self, url, slot, arg);
        });
        return;
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *rel = [ud stringForKey:@"selected"];
    NSString *uuid = [ud stringForKey:@"selectedContainer"];
    if (LCABIsBuiltinApp(rel)) {
        // v95: builtin opens via original native launch exactly
        // as LC called it -- no redirect, no cover, no multitask.
        LCABLog(@"standard launch builtin %@ native passthrough slot=%d sel=%@",
                rel, slot, NSStringFromSelector(orig_std_sel[slot]));
        LCABHideCoverNow(@"builtin-native");
        if (orig_std[slot])
            orig_std[slot](self, orig_std_sel[slot], arg);
        return;
    }
    if (!rel.length || !orig_launchGuest) {
        LCABLog(@"standard launch redirect: no selected (%@), orig slot=%d sel=%@",
                rel, slot, NSStringFromSelector(orig_std_sel[slot]));
        if (orig_std[slot])
            orig_std[slot](self, orig_std_sel[slot], arg);
        return;
    }
    // Already running in multitask: front it, keep the ball.
    for (id win in LCABLiveWindows()) {
        NSString *wu = objc_getAssociatedObject(win, kWindowUUIDKey);
        if (uuid.length && [wu isEqualToString:uuid]) {
            LCABLog(@"standard launch redirect: %@ already running, front", rel);
            LCABBringFront(win, YES);
            LCABSetCurrentWindow(win, 12);
            [[LCABHelper sharedHelper] forceFloatingButtonOnTopAfterLaunchCover];
            return;
        }
    }
    NSString *disp = rel;
    for (id info in [[LCABHelper sharedHelper] scanInstalledApps]) {
        NSString *r = LCABGetStr(info, @"relativeBundlePath");
        if (!r.length) r = LCABGetStr(info, @"bundlePath").lastPathComponent;
        if ([r isEqualToString:rel]) {
            disp = LCABGetStr(info, @"displayName") ?: rel;
            break;
        }
    }
    LCABLog(@"standard launch redirect to multitask %@ rel=%@ uuid=%@ url=%@ slot=%d sel=%@",
            disp, rel, uuid ?: @"-", url ?: @"-", slot,
            NSStringFromSelector(orig_std_sel[slot]));
    LCABRestoreMainKeyWindow(@"standard launch redirect");
    // lcab_launchGuest adds the launch cover + error handling.
    lcab_launchGuest(self,
        NSSelectorFromString(@"launchMultitaskGuestApp:completionHandler:"),
        disp, ^(NSNumber *pid, NSError *err) {
            LCABLog(@"standard launch redirect %@ pid=%@ err=%@", disp, pid, err);
            dispatch_async(dispatch_get_main_queue(), ^{
                [[LCABHelper sharedHelper] forceFloatingButtonOnTopAfterLaunchCover];
            });
        });
}
// One wrapper per slot; arg is id for URL, BOOL-as-pointer for
// classicMode (passed through untouched on fallback), nil else.
#define LCAB_STD_WRAPPER(N) \
    static void lcab_std_##N(id self, SEL _cmd, id arg) { \
        LCABRedirectStandardLaunch(self, nil, N, arg); }
LCAB_STD_WRAPPER(0) LCAB_STD_WRAPPER(1) LCAB_STD_WRAPPER(2)
LCAB_STD_WRAPPER(3) LCAB_STD_WRAPPER(4) LCAB_STD_WRAPPER(5)
static IMP LCABStdIMP(int slot) {
    switch (slot) {
        case 0: return (IMP)lcab_std_0;
        case 1: return (IMP)lcab_std_1;
        case 2: return (IMP)lcab_std_2;
        case 3: return (IMP)lcab_std_3;
        case 4: return (IMP)lcab_std_4;
        default: return (IMP)lcab_std_5;
    }
}

static BOOL LCABSwizzle(Class cls, SEL sel, IMP imp, void **orig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    *orig = (void *)method_getImplementation(m);
    method_setImplementation(m, imp);
    return YES;
}
static BOOL LCABSwizzleClass(Class cls, SEL sel, IMP imp, void **orig) {
    Method m = class_getClassMethod(cls, sel);
    if (!m) return NO;
    *orig = (void *)method_getImplementation(m);
    method_setImplementation(m, imp);
    return YES;
}


// v52/v56 guest memory reporter. Global Tweaks DO load into
// every guest (TweakLoader), but v52-v55 never reported: the
// constructor guard recognised a guest only by bundle suffix
// .LiveProcess / .appex path / process name LiveProcess, while
// LC bootstrap swaps the main bundle to the GUEST app, so the
// guard missed and the reporter never started (v55 screenshot:
// 单任务读不到 with three live tasks). v56 starts the reporter
// unconditionally in every process this dylib loads into -- in
// the LC host it writes the host pid (harmless, never matches a
// guest card), in a guest it writes that guest's own footprint.
// Host UI init still only runs where DecoratedAppSceneView-
// Controller exists. No swizzles/UI in the guest.
//
// Paths: write to EVERY candidate dir, host reads every
// candidate dir, so a path disagreement cannot silently break
// reporting again: LCSharedUtils/LCUtils appGroupPath, app-group
// containers by id (LC's own + AltStore/SideStore groups), and
// Documents. The host additionally reads each guest container's
// Documents (where a guest's Documents fallback lands).
// File safety unchanged: POSIX open/write/close + rename, never
// a held lock/fd (0xDEAD10CC), no fsync, one file per pid.
// Stale (>10s: suspended/killed) shows --, never a fake number.
static NSString *LCABAppGroupPathString(void) {
    for (NSString *clsName in @[@"LCSharedUtils", @"LCUtils"]) {
        Class cls = LCABFindClass(clsName);
        SEL sel = NSSelectorFromString(@"appGroupPath");
        if (!cls || ![cls respondsToSelector:sel]) continue;
        @try {
            id ag = ((id (*)(id, SEL))objc_msgSend)(cls, sel);
            if ([ag isKindOfClass:[NSURL class]] &&
                [(NSURL *)ag path].length)
                return [(NSURL *)ag path];
            if ([ag isKindOfClass:[NSString class]] &&
                [(NSString *)ag length])
                return ag;
        } @catch (__unused NSException *e) {}
    }
    return nil;
}
static NSString *LCABAppGroupIDString(void) {
    for (NSString *clsName in @[@"LCSharedUtils", @"LCUtils"]) {
        Class cls = LCABFindClass(clsName);
        SEL sel = NSSelectorFromString(@"appGroupID");
        if (!cls || ![cls respondsToSelector:sel]) continue;
        @try {
            id gid = ((id (*)(id, SEL))objc_msgSend)(cls, sel);
            if ([gid isKindOfClass:[NSString class]] &&
                [(NSString *)gid length])
                return gid;
        } @catch (__unused NSException *e) {}
    }
    return nil;
}
static NSArray<NSString *> *LCABMemoryReportDirs(void) {
    static NSArray<NSString *> *dirs;
    static NSTimeInterval computedAt;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // Recompute while only the Documents fallback was found
    // (LC classes may not be registered yet at constructor time).
    if (dirs && (dirs.count > 1 || now - computedAt < 5))
        return dirs;
    computedAt = now;
    NSMutableArray<NSString *> *bases = [NSMutableArray array];
    NSString *agPath = LCABAppGroupPathString();
    if (agPath) [bases addObject:agPath];
    NSMutableArray<NSString *> *groupIDs = [NSMutableArray array];
    NSString *gid = LCABAppGroupIDString();
    if (gid) [groupIDs addObject:gid];
    [groupIDs addObjectsFromArray:@[
        @"group.com.kdt.livecontainer",
        @"group.com.SideStore.SideStore",
        @"group.com.rileytestut.AltStore",
    ]];
    for (NSString *g in groupIDs) {
        NSURL *url = [[NSFileManager defaultManager]
            containerURLForSecurityApplicationGroupIdentifier:g];
        if (url.path.length) [bases addObject:url.path];
    }
    NSString *docs = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs) [bases addObject:docs];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *base in bases) {
        NSString *dir = [base stringByAppendingPathComponent:
            @"LCAdvancedBackgroundMemory"];
        if ([out containsObject:dir]) continue;
        [[NSFileManager defaultManager]
            createDirectoryAtPath:dir
            withIntermediateDirectories:YES
            attributes:nil error:nil];
        [out addObject:dir];
    }
    dirs = [out copy];
    return dirs;
}
// Host-only extra read locations: the guest container's own
// Documents, where the guest's Documents fallback writes.
static NSArray<NSString *> *LCABMemoryReadDirsForWindow(id win) {
    NSMutableArray<NSString *> *out =
        [LCABMemoryReportDirs() mutableCopy];
    NSString *uuid = objc_getAssociatedObject(win, kWindowUUIDKey);
    if ([uuid isKindOfClass:[NSString class]] && uuid.length) {
        NSMutableArray<NSString *> *bases = [NSMutableArray array];
        NSString *docs = NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (docs) [bases addObject:docs];
        NSString *agPath = LCABAppGroupPathString();
        if (agPath) [bases addObject:
            [agPath stringByAppendingPathComponent:@"LiveContainer"]];
        for (NSString *base in bases) {
            NSString *dir = [[[[base
                stringByAppendingPathComponent:@"Data/Application"]
                stringByAppendingPathComponent:uuid]
                stringByAppendingPathComponent:@"Documents"]
                stringByAppendingPathComponent:
                    @"LCAdvancedBackgroundMemory"];
            if (![out containsObject:dir]) [out addObject:dir];
        }
    }
    return out;
}
static NSDictionary *LCABParseReportFile(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length || data.length > 4096) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data
        options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    if (![obj[@"pid"] isKindOfClass:[NSNumber class]] ||
        ![obj[@"ts"] isKindOfClass:[NSNumber class]] ||
        ![obj[@"footprint"] isKindOfClass:[NSNumber class]])
        return nil;
    uint64_t v = [obj[@"footprint"] unsignedLongLongValue];
    if (v == 0 || v > 8589934592ULL) return nil;
    return obj;
}
static BOOL LCABReportFresh(NSDictionary *obj) {
    NSTimeInterval age = [[NSDate date] timeIntervalSince1970] -
        [obj[@"ts"] doubleValue];
    return age >= -2 && age <= 10;
}
static NSString *LCABNormBundle(NSString *b) {
    if (![b isKindOfClass:[NSString class]]) return @"";
    if ([b hasSuffix:@".app"]) b = [b substringToIndex:b.length - 4];
    return b.lowercaseString;
}
static NSNumber *LCABReporterFootprintForWindow(id win, pid_t pid) {
    if (pid <= 0 && !win) return nil;
    NSArray<NSString *> *dirs = win
        ? LCABMemoryReadDirsForWindow(win) : LCABMemoryReportDirs();
    // 1) Exact pid file in any candidate dir.
    if (pid > 0) {
        for (NSString *dir in dirs) {
            NSString *path = [dir stringByAppendingPathComponent:
                [NSString stringWithFormat:@"LCABMem-%d.json",
                    (int)pid]];
            NSDictionary *obj = LCABParseReportFile(path);
            if (obj && [obj[@"pid"] intValue] == (int)pid &&
                LCABReportFresh(obj))
                return obj[@"footprint"];
        }
    }
    // 2) Pid mismatch fallback: freshest report whose bundle
    // matches this window's bundle (normalised, .app stripped).
    NSString *want = LCABNormBundle(
        objc_getAssociatedObject(win, kWindowBundleKey));
    if (!want.length) return nil;
    NSDictionary *best = nil;
    for (NSString *dir in dirs) {
        for (NSString *name in [[NSFileManager defaultManager]
                contentsOfDirectoryAtPath:dir error:nil]) {
            if (![name hasPrefix:@"LCABMem-"] ||
                ![name hasSuffix:@".json"]) continue;
            NSDictionary *obj = LCABParseReportFile(
                [dir stringByAppendingPathComponent:name]);
            if (!obj || !LCABReportFresh(obj)) continue;
            if (![LCABNormBundle(obj[@"bundle"])
                    isEqualToString:want]) continue;
            if (!best || [obj[@"ts"] doubleValue] >
                             [best[@"ts"] doubleValue])
                best = obj;
        }
    }
    return best ? best[@"footprint"] : nil;
}
// One-line diagnostic for the settings log: every report file
// the host can see (pid/bundle/age), so a no-hit is explainable
// from one log paste instead of guessing.
static NSString *LCABReporterDiagnostic(void) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSMutableArray<NSString *> *dirs =
        [LCABMemoryReportDirs() mutableCopy];
    {
        NSMutableArray<NSString *> *bases = [NSMutableArray array];
        NSString *docs = NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (docs) [bases addObject:docs];
        NSString *agPath = LCABAppGroupPathString();
        if (agPath) [bases addObject:
            [agPath stringByAppendingPathComponent:@"LiveContainer"]];
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *base in bases) {
            NSString *dataDir = [base stringByAppendingPathComponent:
                @"Data/Application"];
            for (NSString *uuid in
                    [fm contentsOfDirectoryAtPath:dataDir error:nil]) {
                NSString *dir = [[[[dataDir
                    stringByAppendingPathComponent:uuid]
                    stringByAppendingPathComponent:@"Documents"]
                    stringByAppendingPathComponent:
                        @"LCAdvancedBackgroundMemory"] copy];
                if ([fm fileExistsAtPath:dir] &&
                    ![dirs containsObject:dir])
                    [dirs addObject:dir];
            }
        }
    }
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    for (NSString *dir in dirs) {
        for (NSString *name in [[NSFileManager defaultManager]
                contentsOfDirectoryAtPath:dir error:nil]) {
            if (![name hasPrefix:@"LCABMem-"] ||
                ![name hasSuffix:@".json"]) continue;
            NSDictionary *obj = LCABParseReportFile(
                [dir stringByAppendingPathComponent:name]);
            if (!obj) {
                [parts addObject:[NSString stringWithFormat:
                    @"%@:unparsable", name]];
                continue;
            }
            [parts addObject:[NSString stringWithFormat:
                @"%@ pid=%d bundle=%@ age=%.0fs fp=%@",
                name, [obj[@"pid"] intValue],
                obj[@"bundle"] ?: @"?",
                now - [obj[@"ts"] doubleValue],
                LCABFormatMem(
                    [obj[@"footprint"] unsignedLongLongValue])]];
        }
    }
    return [NSString stringWithFormat:@"reporterDirs=%lu files=[%@]",
        (unsigned long)dirs.count,
        parts.count ? [parts componentsJoinedByString:@"; "]
                    : @"none"];
}
static void LCABReporterWriteOnce(void) {
    @try {
        NSNumber *fp = LCABHostFootprint(); // own process here
        if (!fp) return;
        pid_t pid = getpid();
        NSString *bundle =
            [NSBundle mainBundle].bundleIdentifier ?: @"";
        NSString *json = [NSString stringWithFormat:
            @"{\"pid\":%d,\"bundle\":\"%@\",\"name\":\"%@\","
            @"\"ts\":%.3f,\"footprint\":%llu}",
            (int)pid, bundle,
            [NSProcessInfo processInfo].processName ?: @"",
            [[NSDate date] timeIntervalSince1970],
            fp.unsignedLongLongValue];
        const char *bytes = json.UTF8String;
        ssize_t len = (ssize_t)strlen(bytes);
        for (NSString *dir in LCABMemoryReportDirs()) {
            NSString *tmp = [dir stringByAppendingPathComponent:
                [NSString stringWithFormat:@"LCABMem-%d.tmp",
                    (int)pid]];
            NSString *dst = [dir stringByAppendingPathComponent:
                [NSString stringWithFormat:@"LCABMem-%d.json",
                    (int)pid]];
            int fd = open(tmp.fileSystemRepresentation,
                          O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (fd < 0) continue;
            ssize_t done = write(fd, bytes, (size_t)len);
            close(fd); // never hold the fd/lock across suspension
            if (done == len)
                rename(tmp.fileSystemRepresentation,
                       dst.fileSystemRepresentation);
        }
    } @catch (__unused NSException *e) {}
}
static void LCABStartMemoryReporter(void) {
    static dispatch_source_t timer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_t q = dispatch_get_global_queue(
            QOS_CLASS_UTILITY, 0);
        timer = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(timer,
            dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.3 * NSEC_PER_SEC)),
            (uint64_t)(1.0 * NSEC_PER_SEC),
            (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{
            LCABReporterWriteOnce();
        });
        dispatch_resume(timer);
        dispatch_async(q, ^{ LCABReporterWriteOnce(); });
    });
}

__attribute__((constructor))
static void LCABInit(void) {
    // Global Tweaks also load into the LiveProcess extension that hosts
    // guest apps (crash log 2026-12-26 03:18:58 shows this dylib inside
    // LiveProcess running a guest). LiveContainerShared is loaded there
    // too, so the "class absent in guest" assumption is not safe.
    // Outside the LC main app: no swizzles/UI in the guest.
    // v52 exception is the memory reporter above: own footprint
    // only, atomic rename, no held lock (0xDEAD10CC-safe).
    NSString *bundleID = [NSBundle mainBundle].bundleIdentifier ?: @"";
    NSString *procName = [NSProcessInfo processInfo].processName ?: @"";
    // v56: reporter in EVERY process (see reporter comment:
    // bundle/process identity is spoofed to the guest, so the
    // old LiveProcess guard never fired). Host UI below still
    // gates on DecoratedAppSceneViewController existing, which
    // is only true in the LC main app -- guests get reporter
    // only, no swizzles/UI/floating logic.
    LCABStartMemoryReporter();
    dispatch_async(dispatch_get_main_queue(), ^{
        gDecoratedCls = LCABFindClass(@"DecoratedAppSceneViewController");
        if (!gDecoratedCls) return; // not LiveContainer: no-op
        gWindows = [NSMutableArray array];
        gWindowOrder = [NSMutableArray array];
        LCABSwizzle(gDecoratedCls,
                    NSSelectorFromString(@"initWindowName:bundleId:dataUUID:rootVC:"),
                    (IMP)lcab_init, (void **)&orig_init);
        { Class asc = LCABFindClass(@"AppSceneViewController");
          if (asc) { BOOL ok2 = LCABSwizzle(asc, NSSelectorFromString(@"initWithBundleId:dataUUID:delegate:"), (IMP)lcab_appSceneInit, (void**)&orig_appSceneInit);
            LCABLog(@"appScene init hook installed=%d", ok2); } }
        LCABSwizzle(gDecoratedCls,
                    NSSelectorFromString(@"updateVerticalConstraints"),
                    (IMP)lcab_updateVertical, (void **)&orig_updateVertical);
        LCABSwizzle(gDecoratedCls,
                    NSSelectorFromString(@"closeWindow"),
                    (IMP)lcab_closeWindow, (void **)&orig_closeWindow);
        LCABSwizzle(gDecoratedCls,
                    NSSelectorFromString(@"minimizeWindow"),
                    (IMP)lcab_minimizeWindow,
                    (void **)&orig_minimizeWindow);
        gDockCls = LCABFindClass(@"MultitaskDockManager");
        if (gDockCls) {
            LCABSwizzle(gDockCls, NSSelectorFromString(@"showDock"),
                        (IMP)lcab_showDock, (void **)&orig_showDock);
            LCABSwizzle(gDockCls, NSSelectorFromString(@"toggleDockCollapse"),
                        (IMP)lcab_toggleCollapse, (void **)&orig_toggleCollapse);
        }
        Class utilsCls = LCABFindClass(@"LCUtils");
        if (utilsCls) {
            BOOL ok = LCABSwizzleClass(utilsCls,
                NSSelectorFromString(
                    @"launchMultitaskGuestApp:completionHandler:"),
                (IMP)lcab_launchGuest, (void **)&orig_launchGuest);
            LCABLog(@"launch cover hook installed=%d", ok);
            // v85: enumerate real launch* methods on LCUtils +
            // LCSharedUtils (class + instance), then hook every
            // standard-launch candidate on both. v84's LCUtils
            // launchToGuestApp[/WithURL:] missed (std=0 url=0).
            NSArray<NSString *> *stdSels = @[
                @"launchToGuestApp",
                @"launchToGuestAppWithURL:",
                @"launchToGuestAppWithClassicMode:"];
            int slot = 0;
            NSMutableString *hookReport = [NSMutableString string];
            for (NSString *clsName in @[@"LCUtils", @"LCSharedUtils"]) {
                Class cls = LCABFindClass(clsName);
                if (!cls) {
                    LCABLog(@"launch methods %@: class missing", clsName);
                    slot += 3;
                    continue;
                }
                NSMutableArray<NSString *> *names =
                    [NSMutableArray array];
                for (int pass = 0; pass < 2; pass++) {
                    Class target = pass ? cls : object_getClass(cls);
                    unsigned cnt = 0;
                    Method *ms = class_copyMethodList(target, &cnt);
                    for (unsigned i = 0; i < cnt; i++) {
                        NSString *mn = NSStringFromSelector(
                            method_getName(ms[i]));
                        if ([mn rangeOfString:@"launch"
                                      options:NSCaseInsensitiveSearch]
                                .location != NSNotFound)
                            [names addObject:[NSString stringWithFormat:
                                @"%@%@(%s)", pass ? @"-" : @"+", mn,
                                method_getTypeEncoding(ms[i]) ?: "?"]];
                    }
                    if (ms) free(ms);
                }
                LCABLog(@"launch methods %@ (%@): %@",
                        clsName, NSStringFromClass(cls),
                        [names componentsJoinedByString:@", "]);
                for (NSString *selName in stdSels) {
                    SEL sel = NSSelectorFromString(selName);
                    orig_std_sel[slot] = sel;
                    orig_std_cls[slot] = cls; // v95
                    BOOL ok = LCABSwizzleClass(cls, sel,
                        LCABStdIMP(slot), (void **)&orig_std[slot]);
                    [hookReport appendFormat:@"%@.%@=%d ",
                        clsName, selName, ok];
                    slot++;
                }
            }
            NSUserDefaults *ud0 = [NSUserDefaults standardUserDefaults];
            // v96: do not re-force multitask while a builtin
            // guest is selected (native restart must stay classic).
            if (LCABIsBuiltinApp([ud0 stringForKey:@"selected"]))
                LCABLog(@"builtin selected=%@, multitask not forced",
                        [ud0 stringForKey:@"selected"]);
            else if (![ud0 boolForKey:@"LCLaunchInMultitaskMode"]) {
                [ud0 setBool:YES forKey:@"LCLaunchInMultitaskMode"];
                [ud0 synchronize];
            }
            NSMutableArray<NSString *> *defKeys =
                [NSMutableArray array];
            for (NSString *k in [ud0 dictionaryRepresentation]
                     .allKeys) {
                NSString *lk = k.lowercaseString;
                if ([lk containsString:@"multitask"] ||
                    [lk containsString:@"launch"])
                    [defKeys addObject:[NSString stringWithFormat:
                        @"%@=%@", k, [ud0 objectForKey:k]]];
            }
            LCABLog(@"standard launch redirect hooks %@"
                    @"LCLaunchInMultitaskMode=%d defaults[%@]",
                    hookReport,
                    [ud0 boolForKey:@"LCLaunchInMultitaskMode"],
                    [defKeys componentsJoinedByString:@", "]);
        }
        [[NSNotificationCenter defaultCenter]
            addObserver:[LCABHelper sharedHelper]
               selector:@selector(orientationChanged)
                   name:UIDeviceOrientationDidChangeNotification
                 object:nil];
        // v29 background/foreground recovery (all-black return).
        // Both UIApplication and UIScene variants: scene-based
        // lifecycle posts the scene ones reliably; handlers dedupe.
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        LCABHelper *shared = [LCABHelper sharedHelper];
        [nc addObserver:shared selector:@selector(appDidEnterBackground:)
                   name:UIApplicationDidEnterBackgroundNotification
                 object:nil];
        [nc addObserver:shared selector:@selector(appDidEnterBackground:)
                   name:UISceneDidEnterBackgroundNotification
                 object:nil];
        [nc addObserver:shared selector:@selector(appWillEnterForeground:)
                   name:UIApplicationWillEnterForegroundNotification
                 object:nil];
        [nc addObserver:shared selector:@selector(appWillEnterForeground:)
                   name:UIApplicationDidBecomeActiveNotification
                 object:nil];
        [nc addObserver:shared selector:@selector(appWillEnterForeground:)
                   name:UISceneWillEnterForegroundNotification
                 object:nil];
        [nc addObserver:shared selector:@selector(appWillEnterForeground:)
                   name:UISceneDidActivateNotification
                 object:nil];
        [[LCABHelper sharedHelper] startDeadWindowSweeper];
        // v55 one-time migration + lockout recovery. Older
        // versions had separate home/in-app switches and the
        // user ended with BOTH off (no way into settings). On
        // the first v55 launch only: if the legacy in-app key
        // is explicitly off AND home is off, force home back
        // on once. Afterwards the legacy key is deleted and a
        // migration flag set, so a home-off choice made in v55
        // (in-app floating forced on) is respected on later
        // launches and never "recovered" away.
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        // v66: game mode deleted; clear the stored flag so
        // phone stays portrait / user layout.
        if ([ud boolForKey:@"LCABGameMode"])
            LCABLog(@"gameMode stored flag cleared (v66 removal)");
        [ud removeObjectForKey:@"LCABGameMode"];
        [ud removeObjectForKey:@"LCABLongPressGesture"];
        if (![ud boolForKey:@"LCABFloatingV55Migrated"]) {
            id legacyApp = [ud objectForKey:@"LCABAppFloating"];
            if (!LCABHomeFloatingEnabled() && legacyApp &&
                ![legacyApp boolValue]) {
                [ud setBool:YES forKey:@"LCABHomeFloating"];
                LCABLog(@"floating recovery: legacy both off, "
                        @"home floating re-enabled (one-time)");
            }
            [ud removeObjectForKey:@"LCABAppFloating"];
            [ud setBool:YES forKey:@"LCABFloatingV55Migrated"];
        }
        LCABLog(@"v96 installed in %@ (%@) homeFloating=%d pid=%d",
            procName, bundleID, LCABHomeFloatingEnabled(),
            (int)getpid());
        // Floating button on LC home from launch (when the home
        // switch is on). The scene / keyWindow may not exist on
        // the first pass; retries + the sweeper ensure cover
        // that. Respects the home switch via reassert; in-app
        // is always allowed.
        for (NSNumber *delay in @[@0, @0.6, @1.5, @3.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                if (!gSwitcherShown && !gSettingsShown)
                    [[LCABHelper sharedHelper] reassertFloatingButton];
                // v83 prewarm: create the switcher/cover window
                // hidden ahead of time; first-app cover then
                // only unhides an existing window.
                if (!gSwitcherWindow && gFloatingWindow.windowScene) {
                    gSwitcherWindow = [[UIWindow alloc]
                        initWithWindowScene:
                            gFloatingWindow.windowScene];
                    gSwitcherWindow.windowLevel =
                        UIWindowLevelAlert + 5;
                    gSwitcherWindow.backgroundColor =
                        [UIColor clearColor];
                    gSwitcherWindow.rootViewController =
                        [UIViewController new];
                    gSwitcherWindow.hidden = YES;
                    LCABLog(@"launch cover window prewarmed");
                }
            });
        }
    });
}
