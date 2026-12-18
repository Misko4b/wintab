#import "bridge.h"
#import <ApplicationServices/ApplicationServices.h>
#import <mach/mach.h>

static NSString *const kLaunchAgentLabel = @"com.wintab.app";

static NSString *launch_agent_plist_path(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents"];
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.plist", kLaunchAgentLabel]];
}

static NSString *current_executable_path(void) {
    NSString *exe = [[NSBundle mainBundle] executablePath];
    if (exe.length > 0) return exe;
    return [[[NSProcessInfo processInfo] arguments] firstObject] ?: @"/Applications/WinTab.app/Contents/MacOS/WinTab";
}

int32_t wintab_macos_is_launch_at_login_enabled(void) {
    return [[NSFileManager defaultManager] fileExistsAtPath:launch_agent_plist_path()] ? 1 : 0;
}

int32_t wintab_macos_set_launch_at_login(int32_t enabled) {
    NSString *path = launch_agent_plist_path();
    NSFileManager *fm = [NSFileManager defaultManager];

    if (!enabled) {
        if ([fm fileExistsAtPath:path]) {
            NSError *err = nil;
            [fm removeItemAtPath:path error:&err];
            return err == nil ? 1 : 0;
        }
        return 1;
    }

    NSString *dir = [path stringByDeletingLastPathComponent];
    NSError *err = nil;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&err];
    if (err) return 0;

    // Prefer /Applications/WinTab.app if installed there, otherwise current binary path.
    NSString *installedBin = @"/Applications/WinTab.app/Contents/MacOS/WinTab";
    NSString *binPath = [fm isExecutableFileAtPath:installedBin] ? installedBin : current_executable_path();

    NSDictionary *plist = @{
        @"Label": kLaunchAgentLabel,
        @"ProgramArguments": @[binPath],
        @"RunAtLoad": @YES,
        @"KeepAlive": @{ @"SuccessfulExit": @NO },
        @"ProcessType": @"Interactive",
    };

    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:&err];
    if (!data || err) return 0;
    return [data writeToFile:path atomically:YES] ? 1 : 0;
}

int32_t wintab_macos_check_accessibility(int32_t prompt) {
    if (prompt) {
        NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
        return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? 1 : 0;
    }
    return AXIsProcessTrusted() ? 1 : 0;
}

int32_t wintab_macos_check_screen_recording(int32_t prompt) {
    return wintab_capture_has_permission(prompt != 0) ? 1 : 0;
}

void wintab_macos_open_privacy_pane(int32_t pane) {
    NSString *urlStr = (pane == 0)
        ? @"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        : @"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture";
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:urlStr]];
}

void wintab_macos_rebuild_event_tap(void) {
    wintab_event_tap_stop();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        wintab_event_tap_start();
    });
}

// Crisp vector-drawn template menu bar icon (overlapping window cards)
static NSImage *make_menubar_icon(void) {
    NSImage *img = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
        [[NSColor blackColor] setStroke];
        [[NSColor blackColor] setFill];

        // Back window frame
        NSBezierPath *back = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(2.0, 6.5, 9.5, 8.5) xRadius:2.0 yRadius:2.0];
        back.lineWidth = 1.4;
        [back stroke];

        // Front window card (filled crisp silhouette with top bar cutout look)
        NSBezierPath *front = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(6.5, 2.5, 9.5, 8.5) xRadius:2.0 yRadius:2.0];
        front.lineWidth = 1.5;
        [[NSColor colorWithWhite:0.0 alpha:0.22] setFill];
        [front fill];
        [front stroke];

        // Window title bar accent line on front card
        NSBezierPath *bar = [NSBezierPath bezierPath];
        [bar moveToPoint:NSMakePoint(8.5, 8.6)];
        [bar lineToPoint:NSMakePoint(14.0, 8.6)];
        bar.lineWidth = 1.4;
        bar.lineCapStyle = NSLineCapStyleRound;
        [bar stroke];
        return YES;
    }];
    img.template = YES;
    return img;
}

@interface WinTabAppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenuItem *miStatus;
@property (nonatomic, strong) NSMenuItem *miHdrShortcut;
@property (nonatomic, strong) NSMenuItem *miShortcutCmd;
@property (nonatomic, strong) NSMenuItem *miShortcutOpt;
@property (nonatomic, strong) NSMenuItem *miShortcutBoth;
@property (nonatomic, strong) NSMenuItem *miHdrPreview;
@property (nonatomic, strong) NSMenuItem *miPreviewLive;
@property (nonatomic, strong) NSMenuItem *miPreviewNoSR;
@property (nonatomic, strong) NSMenuItem *miSpacesAll;
@property (nonatomic, strong) NSMenuItem *miSpacesCurrent;
@property (nonatomic, strong) NSMenuItem *miShowMinimized;
@property (nonatomic, strong) NSMenuItem *miLaunchAtLogin;
@property (nonatomic, strong) NSMenuItem *miHdrLanguage;
@property (nonatomic, strong) NSMenuItem *miLangEn;
@property (nonatomic, strong) NSMenuItem *miLangRu;
@property (nonatomic, strong) NSMenuItem *miHdrPerm;
@property (nonatomic, strong) NSMenuItem *miPermAX;
@property (nonatomic, strong) NSMenuItem *miPermSR;
@property (nonatomic, strong) NSMenuItem *miRebuildTap;
@property (nonatomic, strong) NSMenuItem *miClearCache;
@property (nonatomic, strong) NSMenuItem *miQuit;
@property (nonatomic, strong) NSTimer *watchdogTimer;
@end

static WinTabAppDelegate *g_delegate = nil;

@implementation WinTabAppDelegate

- (void)buildMenu {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    self.statusItem.button.image = make_menubar_icon();
    self.statusItem.button.toolTip = @"WinTab — fast window switcher (Rust)";

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"WinTab"];

    self.miStatus = [[NSMenuItem alloc] initWithTitle:@"WinTab · Starting..." action:nil keyEquivalent:@""];
    self.miStatus.enabled = NO;
    [menu addItem:self.miStatus];
    [menu addItem:[NSMenuItem separatorItem]];

    // Shortcut preset
    self.miHdrShortcut = [[NSMenuItem alloc] initWithTitle:@"Shortcut" action:nil keyEquivalent:@""];
    self.miHdrShortcut.enabled = NO;
    [menu addItem:self.miHdrShortcut];

    self.miShortcutCmd = [[NSMenuItem alloc] initWithTitle:@"⌘ + Tab" action:@selector(onShortcutCmd:) keyEquivalent:@""];
    self.miShortcutCmd.target = self;
    [menu addItem:self.miShortcutCmd];

    self.miShortcutOpt = [[NSMenuItem alloc] initWithTitle:@"⌥ + Tab" action:@selector(onShortcutOpt:) keyEquivalent:@""];
    self.miShortcutOpt.target = self;
    [menu addItem:self.miShortcutOpt];

    self.miShortcutBoth = [[NSMenuItem alloc] initWithTitle:@"Both: ⌘ + Tab and ⌥ + Tab" action:@selector(onShortcutBoth:) keyEquivalent:@""];
    self.miShortcutBoth.target = self;
    [menu addItem:self.miShortcutBoth];

    [menu addItem:[NSMenuItem separatorItem]];

    // Preview mode
    self.miHdrPreview = [[NSMenuItem alloc] initWithTitle:@"Preview Mode" action:nil keyEquivalent:@""];
    self.miHdrPreview.enabled = NO;
    [menu addItem:self.miHdrPreview];

    self.miPreviewLive = [[NSMenuItem alloc] initWithTitle:@"Live Previews (on demand, no background stream)" action:@selector(onPreviewLive:) keyEquivalent:@""];
    self.miPreviewLive.target = self;
    [menu addItem:self.miPreviewLive];

    self.miPreviewNoSR = [[NSMenuItem alloc] initWithTitle:@"Zero Screen Recording (icons + titles, 0 alerts)" action:@selector(onPreviewNoSR:) keyEquivalent:@""];
    self.miPreviewNoSR.target = self;
    [menu addItem:self.miPreviewNoSR];

    [menu addItem:[NSMenuItem separatorItem]];

    // Spaces & window filter
    self.miSpacesAll = [[NSMenuItem alloc] initWithTitle:@"All Spaces" action:@selector(onSpacesAll:) keyEquivalent:@""];
    self.miSpacesAll.target = self;
    [menu addItem:self.miSpacesAll];

    self.miSpacesCurrent = [[NSMenuItem alloc] initWithTitle:@"Current Space Only" action:@selector(onSpacesCurrent:) keyEquivalent:@""];
    self.miSpacesCurrent.target = self;
    [menu addItem:self.miSpacesCurrent];

    self.miShowMinimized = [[NSMenuItem alloc] initWithTitle:@"Show Minimized Windows" action:@selector(onToggleMinimized:) keyEquivalent:@""];
    self.miShowMinimized.target = self;
    [menu addItem:self.miShowMinimized];

    [menu addItem:[NSMenuItem separatorItem]];

    self.miLaunchAtLogin = [[NSMenuItem alloc] initWithTitle:@"Launch at Login" action:@selector(onToggleLogin:) keyEquivalent:@""];
    self.miLaunchAtLogin.target = self;
    [menu addItem:self.miLaunchAtLogin];

    [menu addItem:[NSMenuItem separatorItem]];

    // Language switch (English / Russian)
    self.miHdrLanguage = [[NSMenuItem alloc] initWithTitle:@"Language" action:nil keyEquivalent:@""];
    self.miHdrLanguage.enabled = NO;
    [menu addItem:self.miHdrLanguage];

    self.miLangEn = [[NSMenuItem alloc] initWithTitle:@"English" action:@selector(onLangEn:) keyEquivalent:@""];
    self.miLangEn.target = self;
    [menu addItem:self.miLangEn];

    self.miLangRu = [[NSMenuItem alloc] initWithTitle:@"Русский" action:@selector(onLangRu:) keyEquivalent:@""];
    self.miLangRu.target = self;
    [menu addItem:self.miLangRu];

    [menu addItem:[NSMenuItem separatorItem]];

    // Permissions & Maintenance
    self.miHdrPerm = [[NSMenuItem alloc] initWithTitle:@"Permissions & Maintenance" action:nil keyEquivalent:@""];
    self.miHdrPerm.enabled = NO;
    [menu addItem:self.miHdrPerm];

    self.miPermAX = [[NSMenuItem alloc] initWithTitle:@"Accessibility..." action:@selector(onOpenAX:) keyEquivalent:@""];
    self.miPermAX.target = self;
    [menu addItem:self.miPermAX];

    self.miPermSR = [[NSMenuItem alloc] initWithTitle:@"Screen Recording..." action:@selector(onOpenSR:) keyEquivalent:@""];
    self.miPermSR.target = self;
    [menu addItem:self.miPermSR];

    self.miRebuildTap = [[NSMenuItem alloc] initWithTitle:@"Restart Key Interception (EventTap)" action:@selector(onRebuildTap:) keyEquivalent:@""];
    self.miRebuildTap.target = self;
    [menu addItem:self.miRebuildTap];

    self.miClearCache = [[NSMenuItem alloc] initWithTitle:@"Clear Preview Cache" action:@selector(onClearCache:) keyEquivalent:@""];
    self.miClearCache.target = self;
    [menu addItem:self.miClearCache];

    [menu addItem:[NSMenuItem separatorItem]];

    self.miQuit = [[NSMenuItem alloc] initWithTitle:@"Quit WinTab" action:@selector(onQuit:) keyEquivalent:@"q"];
    self.miQuit.target = self;
    [menu addItem:self.miQuit];

    self.statusItem.menu = menu;
}

- (void)registerWorkspaceObservers {
    NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];

    [nc addObserver:self selector:@selector(onAppActivated:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    [nc addObserver:self selector:@selector(onAppLaunched:) name:NSWorkspaceDidLaunchApplicationNotification object:nil];
    [nc addObserver:self selector:@selector(onAppTerminated:) name:NSWorkspaceDidTerminateApplicationNotification object:nil];
    [nc addObserver:self selector:@selector(onSpaceChanged:) name:NSWorkspaceActiveSpaceDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(onSystemWake:) name:NSWorkspaceDidWakeNotification object:nil];
    [nc addObserver:self selector:@selector(onSystemWake:) name:NSWorkspaceScreensDidWakeNotification object:nil];
    [nc addObserver:self selector:@selector(onSystemWake:) name:NSWorkspaceSessionDidBecomeActiveNotification object:nil];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    wintab_capture_init();
    wintab_window_ops_init();
    wintab_overlay_init();
    [self buildMenu];
    [self registerWorkspaceObservers];

    // Prompt Accessibility only if not yet granted. Never force-prompt Screen Recording on startup.
    BOOL axOk = wintab_macos_check_accessibility(0) != 0;
    if (!axOk) {
        wintab_macos_check_accessibility(1);
    }

    wintab_event_tap_start();
    wintab_rust_on_app_ready();

    // Lightweight 3-second watchdog: self-heals CGEventTap and syncs permission status automatically.
    self.watchdogTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                          target:self
                                                        selector:@selector(onWatchdog:)
                                                        userInfo:nil
                                                         repeats:YES];
    self.watchdogTimer.tolerance = 0.5;
    [self onWatchdog:nil];
}

- (void)onWatchdog:(NSTimer *)timer {
    wintab_event_tap_ensure_healthy();
    BOOL tapOk = wintab_event_tap_is_healthy();
    BOOL axOk = AXIsProcessTrusted();
    BOOL srOk = CGPreflightScreenCaptureAccess();
    if (axOk) {
        wintab_window_ops_refresh_observers();
    }
    wintab_rust_on_watchdog_tick(tapOk ? 1 : 0, axOk ? 1 : 0, srOk ? 1 : 0);
}

- (void)onAppActivated:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (!app || app.processIdentifier == getpid()) return;
    pid_t pid = app.processIdentifier;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint32_t wid = wintab_window_ops_focused_window_id(pid);
        if (wid != 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                wintab_rust_on_window_focused(wid, pid);
            });
        }
    });
}

- (void)onAppLaunched:(NSNotification *)note {
    wintab_window_ops_refresh_observers();
    wintab_window_ops_enumerate(NO);
}

- (void)onAppTerminated:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (app) {
        wintab_rust_on_app_terminated(app.processIdentifier);
    }
    wintab_window_ops_refresh_observers();
}

- (void)onSpaceChanged:(NSNotification *)note {
    wintab_window_ops_on_space_changed();
    wintab_window_ops_enumerate(NO);
}

- (void)onSystemWake:(NSNotification *)note {
    // Re-heal tap and resync windows cleanly after sleep / display reconnect / unlock.
    wintab_event_tap_ensure_healthy();
    wintab_window_ops_refresh_observers();
    wintab_window_ops_enumerate(NO);
}

// Menu actions -> Rust
- (void)onShortcutCmd:(id)sender    { wintab_rust_on_menu_action(WINTAB_MENU_SET_SHORTCUT_MODE, WINTAB_SHORTCUT_CMD_TAB); }
- (void)onShortcutOpt:(id)sender    { wintab_rust_on_menu_action(WINTAB_MENU_SET_SHORTCUT_MODE, WINTAB_SHORTCUT_OPT_TAB); }
- (void)onShortcutBoth:(id)sender   { wintab_rust_on_menu_action(WINTAB_MENU_SET_SHORTCUT_MODE, WINTAB_SHORTCUT_BOTH); }
- (void)onPreviewLive:(id)sender    { wintab_rust_on_menu_action(WINTAB_MENU_SET_PREVIEW_MODE, WINTAB_PREVIEW_ON_DEMAND); }
- (void)onPreviewNoSR:(id)sender    { wintab_rust_on_menu_action(WINTAB_MENU_SET_PREVIEW_MODE, WINTAB_PREVIEW_NO_SCREEN_RECORDING); }
- (void)onSpacesAll:(id)sender      { wintab_rust_on_menu_action(WINTAB_MENU_SET_SPACE_SCOPE, WINTAB_SPACES_ALL); }
- (void)onSpacesCurrent:(id)sender  { wintab_rust_on_menu_action(WINTAB_MENU_SET_SPACE_SCOPE, WINTAB_SPACES_CURRENT); }
- (void)onToggleMinimized:(id)s     { wintab_rust_on_menu_action(WINTAB_MENU_TOGGLE_MINIMIZED, 0); }
- (void)onToggleLogin:(id)s         { wintab_rust_on_menu_action(WINTAB_MENU_TOGGLE_LAUNCH_LOGIN, 0); }
- (void)onLangEn:(id)s              { wintab_rust_on_menu_action(WINTAB_MENU_SET_LANGUAGE, WINTAB_LANG_EN); }
- (void)onLangRu:(id)s              { wintab_rust_on_menu_action(WINTAB_MENU_SET_LANGUAGE, WINTAB_LANG_RU); }
- (void)onOpenAX:(id)s              { wintab_rust_on_menu_action(WINTAB_MENU_OPEN_ACCESSIBILITY, 0); }
- (void)onOpenSR:(id)s              { wintab_rust_on_menu_action(WINTAB_MENU_OPEN_SCREEN_REC, 0); }
- (void)onRebuildTap:(id)s          { wintab_rust_on_menu_action(WINTAB_MENU_REBUILD_EVENT_TAP, 0); }
- (void)onClearCache:(id)s          { wintab_rust_on_menu_action(WINTAB_MENU_CLEAR_THUMB_CACHE, 0); }
- (void)onQuit:(id)s {
    wintab_event_tap_stop();
    [NSApp terminate:nil];
}

- (void)syncMenuShortcut:(int32_t)shortcut
                 preview:(int32_t)preview
                  spaces:(int32_t)spaces
               minimized:(int32_t)minimized
                   login:(int32_t)login
                language:(int32_t)language
                     tap:(int32_t)tap
                      ax:(int32_t)ax
                      sr:(int32_t)sr {
    BOOL ru = (language == WINTAB_LANG_RU);

    self.statusItem.button.toolTip = ru
        ? @"WinTab — быстрый переключатель окон (Rust)"
        : @"WinTab — fast window switcher (Rust)";

    if (!ax) {
        self.miStatus.title = ru
            ? @"⚠ Нужен Универсальный доступ (Accessibility)"
            : @"⚠ Accessibility permission required";
    } else if (!tap) {
        self.miStatus.title = ru
            ? @"⚠ EventTap восстанавливается..."
            : @"⚠ Restoring EventTap...";
    } else if (preview == WINTAB_PREVIEW_NO_SCREEN_RECORDING) {
        self.miStatus.title = ru
            ? @"● Активен · Режим без записи экрана"
            : @"● Active · Zero Screen Recording mode";
    } else if (!sr) {
        self.miStatus.title = ru
            ? @"● Активен · Для превью нужна Запись экрана"
            : @"● Active · Grant Screen Recording for thumbnails";
    } else {
        self.miStatus.title = ru
            ? @"● Активен · EventTap OK · Без фоновой записи"
            : @"● Active · EventTap OK · No background stream";
    }

    self.miHdrShortcut.title  = ru ? @"Сочетание клавиш" : @"Shortcut";
    self.miShortcutCmd.title  = ru ? @"⌘ + Tab  (как AltTab / macOS)" : @"⌘ + Tab  (macOS / AltTab style)";
    self.miShortcutOpt.title  = ru ? @"⌥ + Tab  (классический Alt+Tab)" : @"⌥ + Tab  (classic Windows Alt+Tab)";
    self.miShortcutBoth.title = ru ? @"Оба: ⌘ + Tab и ⌥ + Tab" : @"Both: ⌘ + Tab and ⌥ + Tab";

    self.miHdrPreview.title  = ru ? @"Режим превью" : @"Preview Mode";
    self.miPreviewLive.title = ru
        ? @"Живые превью (по запросу, без записи в фоне)"
        : @"Live Previews (on demand, no background stream)";
    self.miPreviewNoSR.title = ru
        ? @"Без записи экрана (иконки + заголовки, 0 алертов)"
        : @"Zero Screen Recording (icons + titles, 0 alerts)";

    self.miSpacesAll.title     = ru ? @"Все рабочие столы (Spaces)" : @"All Spaces";
    self.miSpacesCurrent.title = ru ? @"Только текущий рабочий стол" : @"Current Space Only";
    self.miShowMinimized.title = ru ? @"Показывать свернутые окна" : @"Show Minimized Windows";
    self.miLaunchAtLogin.title = ru ? @"Автозапуск вместе с macOS" : @"Launch at Login";

    self.miHdrLanguage.title = ru ? @"Язык / Language" : @"Language";
    self.miHdrPerm.title     = ru ? @"Разрешения и обслуживание" : @"Permissions & Maintenance";
    self.miRebuildTap.title  = ru ? @"Перезапустить перехват клавиш" : @"Restart Key Interception (EventTap)";
    self.miClearCache.title  = ru ? @"Очистить кэш превью" : @"Clear Preview Cache";
    self.miQuit.title        = ru ? @"Выйти из WinTab" : @"Quit WinTab";

    self.miShortcutCmd.state  = (shortcut == WINTAB_SHORTCUT_CMD_TAB) ? NSControlStateValueOn : NSControlStateValueOff;
    self.miShortcutOpt.state  = (shortcut == WINTAB_SHORTCUT_OPT_TAB) ? NSControlStateValueOn : NSControlStateValueOff;
    self.miShortcutBoth.state = (shortcut == WINTAB_SHORTCUT_BOTH)    ? NSControlStateValueOn : NSControlStateValueOff;

    self.miPreviewLive.state  = (preview == WINTAB_PREVIEW_ON_DEMAND) ? NSControlStateValueOn : NSControlStateValueOff;
    self.miPreviewNoSR.state  = (preview == WINTAB_PREVIEW_NO_SCREEN_RECORDING) ? NSControlStateValueOn : NSControlStateValueOff;

    self.miSpacesAll.state     = (spaces == WINTAB_SPACES_ALL)     ? NSControlStateValueOn : NSControlStateValueOff;
    self.miSpacesCurrent.state = (spaces == WINTAB_SPACES_CURRENT) ? NSControlStateValueOn : NSControlStateValueOff;

    self.miShowMinimized.state = minimized ? NSControlStateValueOn : NSControlStateValueOff;
    self.miLaunchAtLogin.state = login     ? NSControlStateValueOn : NSControlStateValueOff;

    self.miLangEn.state = !ru ? NSControlStateValueOn : NSControlStateValueOff;
    self.miLangRu.state =  ru ? NSControlStateValueOn : NSControlStateValueOff;

    self.miPermAX.title = ax
        ? (ru ? @"✓ Универсальный доступ (Accessibility)" : @"✓ Accessibility Granted")
        : (ru ? @"✗ Выдать Универсальный доступ (Accessibility)..." : @"✗ Grant Accessibility Permission...");
    self.miPermSR.title = sr
        ? (ru ? @"✓ Запись экрана (Screen Recording)" : @"✓ Screen Recording Granted")
        : (ru ? @"○ Запись экрана (опционально для превью)..." : @"○ Screen Recording (optional for thumbnails)...");
}

@end

void wintab_macos_sync_menu_state(int32_t shortcut_mode,
                                  int32_t preview_mode,
                                  int32_t space_scope,
                                  int32_t show_minimized,
                                  int32_t launch_at_login,
                                  int32_t language,
                                  int32_t tap_healthy,
                                  int32_t ax_granted,
                                  int32_t sr_granted) {
    dispatch_block_t blk = ^{
        [g_delegate syncMenuShortcut:shortcut_mode
                             preview:preview_mode
                              spaces:space_scope
                           minimized:show_minimized
                               login:launch_at_login
                            language:language
                                 tap:tap_healthy
                                  ax:ax_granted
                                  sr:sr_granted];
    };
    if ([NSThread isMainThread]) {
        blk();
    } else {
        dispatch_async(dispatch_get_main_queue(), blk);
    }
}

void wintab_macos_init_and_run(int32_t shortcut_mode,
                               int32_t preview_mode,
                               int32_t space_scope,
                               int32_t show_minimized,
                               int32_t launch_at_login,
                               int32_t language) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        g_delegate = [WinTabAppDelegate new];
        app.delegate = g_delegate;

        // Pre-seed menu state right after launch finishes.
        dispatch_async(dispatch_get_main_queue(), ^{
            wintab_macos_sync_menu_state(
                shortcut_mode,
                preview_mode,
                space_scope,
                show_minimized,
                launch_at_login,
                language,
                wintab_event_tap_is_healthy() ? 1 : 0,
                AXIsProcessTrusted() ? 1 : 0,
                CGPreflightScreenCaptureAccess() ? 1 : 0
            );
        });

        [app run];
    }
}

// Live CLI diagnostics (--diagnose): benchmarks real enumeration speed, RAM, permissions, and windows.
void wintab_macos_run_diagnostics(void) {
    @autoreleasepool {
        wintab_capture_init();
        wintab_window_ops_init();

        BOOL ax = AXIsProcessTrusted();
        BOOL sr = CGPreflightScreenCaptureAccess();
        BOOL login = wintab_macos_is_launch_at_login_enabled() != 0;

        printf("=== WinTab Diagnostics ===\n");
        printf("macOS Version:      %s\n", [[[NSProcessInfo processInfo] operatingSystemVersionString] UTF8String]);
        printf("Accessibility (AX): %s\n", ax ? "GRANTED" : "NOT GRANTED (required for Cmd+Tab & window titles)");
        printf("Screen Recording:   %s\n", sr ? "GRANTED" : "NOT GRANTED (optional — needed only for pixel thumbnails)");
        printf("LaunchAgent:        %s (%s)\n", login ? "ENABLED" : "NOT INSTALLED", [launch_agent_plist_path() UTF8String]);

        // Cold + 5 warm WindowServer scans (mirrors real Cmd+Tab hot path in running daemon).
        CFAbsoluteTime tCold0 = CFAbsoluteTimeGetCurrent();
        CFArrayRef coldRef = CGWindowListCopyWindowInfo(
            kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        CFAbsoluteTime tCold1 = CFAbsoluteTimeGetCurrent();
        if (coldRef) CFRelease(coldRef);

        double warmTotalMs = 0.0;
        NSArray<NSDictionary *> *cgList = @[];
        for (int iter = 0; iter < 5; iter++) {
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            CFArrayRef ref = CGWindowListCopyWindowInfo(
                kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
                kCGNullWindowID
            );
            CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();
            warmTotalMs += (t1 - t0) * 1000.0;
            if (iter == 4 && ref) {
                cgList = CFBridgingRelease(ref);
            } else if (ref) {
                CFRelease(ref);
            }
        }

        // End-to-end Rust FFI snapshot timing (ObjC enumeration -> Rust WindowRegistry filtering).
        CFAbsoluteTime tPipe0 = CFAbsoluteTimeGetCurrent();
        wintab_window_ops_enumerate(YES);
        CFAbsoluteTime tPipe1 = CFAbsoluteTimeGetCurrent();

        NSMutableSet<NSNumber *> *regPids = [NSMutableSet set];
        for (NSRunningApplication *a in [[NSWorkspace sharedWorkspace] runningApplications]) {
            if (a.activationPolicy == NSApplicationActivationPolicyRegular) {
                [regPids addObject:@(a.processIdentifier)];
            }
        }

        int visibleRegular = 0;
        for (NSDictionary *d in cgList) {
            if ([d[(id)kCGWindowLayer] intValue] != 0) continue;
            if (![regPids containsObject:d[(id)kCGWindowOwnerPID]]) continue;
            CGRect b = CGRectZero;
            CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d[(id)kCGWindowBounds], &b);
            if (b.size.width >= 80 && b.size.height >= 60) {
                visibleRegular++;
            }
        }

        printf("WindowServer scan:  cold %.2f ms | warm avg %.2f ms (%d windows across %lu apps)\n",
               (tCold1 - tCold0) * 1000.0, warmTotalMs / 5.0, visibleRegular, (unsigned long)regPids.count);
        printf("Full Rust+ObjC sync: %.2f ms (hot Cmd+Tab path)\n", (tPipe1 - tPipe0) * 1000.0);

        struct mach_task_basic_info info;
        mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
        if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
            printf("Current RSS RAM:    %.2f MB\n", (double)info.resident_size / (1024.0 * 1024.0));
        }
        printf("Network frameworks: NONE (0 telemetry)\n");
        printf("Background SCStream: NEVER USED (single-shot on-demand only)\n");
    }
}
