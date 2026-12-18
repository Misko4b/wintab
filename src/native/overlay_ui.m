#import "bridge.h"
#import <QuartzCore/QuartzCore.h>

static const CGFloat kOuterPadX       = 12.0;
static const CGFloat kHeaderHeight    = 32.0;
static const CGFloat kGridPadTop      = 8.0;
static const CGFloat kGridPadBottom   = 6.0;
static const CGFloat kFooterHeight    = 18.0;
static const CGFloat kOuterPadBottom  = 6.0;
static const CGFloat kCardGap         = 10.0;

static const CGFloat kThumbCardMaxW   = 248.0;
static const CGFloat kThumbCardMinW   = 196.0;
static const CGFloat kThumbCardMaxH   = 172.0;
static const CGFloat kCompactCardW    = 280.0;
static const CGFloat kCompactCardH    = 74.0;

static NSMutableDictionary<NSNumber *, NSImage *> *g_icon_cache = nil;

static NSImage *cached_app_icon(pid_t pid) {
    if (!g_icon_cache) {
        g_icon_cache = [NSMutableDictionary dictionary];
    }
    NSImage *cached = g_icon_cache[@(pid)];
    if (cached) return cached;

    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSImage *icon = app.icon;
    if (!icon) {
        icon = [NSImage imageNamed:NSImageNameApplicationIcon];
    }
    if (icon) {
        if (g_icon_cache.count > 128) {
            [g_icon_cache removeAllObjects];
        }
        g_icon_cache[@(pid)] = icon;
    }
    return icon;
}

// ============================================================================
// Pixel-perfect Retina macOS Window Action Buttons:
//   Red Close (W) | Yellow Minimize (M) | Green Fullscreen (F)  |  Power Quit (Q / Cmd+Q)
// ============================================================================

typedef NS_ENUM(NSInteger, WinTabLightKind) {
    WinTabLightClose = 0,
    WinTabLightMinimize = 1,
    WinTabLightFullscreen = 2,
    WinTabLightQuit = 3,
};

@interface WinTabTrafficLightButton : NSView
@property (nonatomic, assign) WinTabLightKind kind;
@property (nonatomic, assign) BOOL activeColor;
@property (nonatomic, assign) BOOL showGlyph;
@property (nonatomic, assign) BOOL selfHovered;
@property (nonatomic, assign) BOOL pressed;
@property (nonatomic, copy)   void (^onClick)(void);
@property (nonatomic, strong) NSTrackingArea *ta;
@end

@implementation WinTabTrafficLightButton

- (instancetype)initWithFrame:(NSRect)frame kind:(WinTabLightKind)kind tooltip:(NSString *)tip {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    _kind = kind;
    self.toolTip = tip;
    return self;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_ta) [self removeTrackingArea:_ta];
    _ta = [[NSTrackingArea alloc] initWithRect:self.bounds
                                       options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways)
                                         owner:self
                                      userInfo:nil];
    [self addTrackingArea:_ta];
}

- (void)mouseEntered:(NSEvent *)event {
    _selfHovered = YES;
    [self setNeedsDisplay:YES];
}

- (void)mouseExited:(NSEvent *)event {
    _selfHovered = NO;
    _pressed = NO;
    [self setNeedsDisplay:YES];
}

- (void)mouseDown:(NSEvent *)event {
    _pressed = YES;
    [self setNeedsDisplay:YES];
}

- (void)mouseUp:(NSEvent *)event {
    BOOL inside = NSPointInRect([self convertPoint:event.locationInWindow fromView:nil], self.bounds);
    _pressed = NO;
    [self setNeedsDisplay:YES];
    if (inside && _onClick) {
        _onClick();
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    CGFloat d = (_kind == WinTabLightQuit) ? 13.0 : 11.5;
    NSRect circle = NSMakeRect(
        floor((self.bounds.size.width - d) * 0.5),
        floor((self.bounds.size.height - d) * 0.5),
        d,
        d
    );

    NSColor *fill = nil;
    NSColor *stroke = nil;
    NSColor *glyphColor = nil;

    switch (_kind) {
        case WinTabLightClose:
            fill = [NSColor colorWithSRGBRed:1.00 green:0.37 blue:0.34 alpha:1.0];
            stroke = [NSColor colorWithSRGBRed:0.86 green:0.25 blue:0.22 alpha:1.0];
            glyphColor = [NSColor colorWithSRGBRed:0.30 green:0.02 blue:0.01 alpha:0.92];
            break;
        case WinTabLightMinimize:
            fill = [NSColor colorWithSRGBRed:0.99 green:0.74 blue:0.18 alpha:1.0];
            stroke = [NSColor colorWithSRGBRed:0.84 green:0.60 blue:0.10 alpha:1.0];
            glyphColor = [NSColor colorWithSRGBRed:0.42 green:0.26 blue:0.00 alpha:0.92];
            break;
        case WinTabLightFullscreen:
            fill = [NSColor colorWithSRGBRed:0.16 green:0.78 blue:0.25 alpha:1.0];
            stroke = [NSColor colorWithSRGBRed:0.10 green:0.64 blue:0.16 alpha:1.0];
            glyphColor = [NSColor colorWithSRGBRed:0.00 green:0.32 blue:0.04 alpha:0.92];
            break;
        case WinTabLightQuit:
            // Distinct dark ruby-crimson power pill (turns vivid coral-red on hover)
            fill = _selfHovered
                ? [NSColor colorWithSRGBRed:0.95 green:0.22 blue:0.28 alpha:1.0]
                : [NSColor colorWithSRGBRed:0.78 green:0.18 blue:0.26 alpha:0.85];
            stroke = [NSColor colorWithSRGBRed:1.0 green:0.44 blue:0.48 alpha:0.60];
            glyphColor = [NSColor colorWithWhite:1.0 alpha:0.96];
            break;
    }

    if (!_activeColor && !_selfHovered) {
        fill = [fill colorWithAlphaComponent:(_kind == WinTabLightQuit ? 0.34 : 0.42)];
        stroke = [stroke colorWithAlphaComponent:0.30];
    } else if (_pressed) {
        fill = [fill blendedColorWithFraction:0.28 ofColor:[NSColor blackColor]];
    } else if (_selfHovered && _kind != WinTabLightQuit) {
        fill = [fill blendedColorWithFraction:0.12 ofColor:[NSColor whiteColor]];
    }

    NSBezierPath *path = [NSBezierPath bezierPathWithOvalInRect:circle];
    [fill setFill];
    [path fill];
    [stroke setStroke];
    path.lineWidth = 0.75;
    [path stroke];

    BOOL drawIcon = _showGlyph || _selfHovered || (_kind == WinTabLightQuit && _activeColor);
    if (drawIcon) {
        [glyphColor setStroke];
        [glyphColor setFill];
        CGFloat cx = NSMidX(circle);
        CGFloat cy = NSMidY(circle);

        if (_kind == WinTabLightClose) {
            NSBezierPath *x = [NSBezierPath bezierPath];
            x.lineWidth = 1.3;
            x.lineCapStyle = NSLineCapStyleRound;
            CGFloat r = 2.5;
            [x moveToPoint:NSMakePoint(cx - r, cy - r)];
            [x lineToPoint:NSMakePoint(cx + r, cy + r)];
            [x moveToPoint:NSMakePoint(cx - r, cy + r)];
            [x lineToPoint:NSMakePoint(cx + r, cy - r)];
            [x stroke];
        } else if (_kind == WinTabLightMinimize) {
            NSBezierPath *m = [NSBezierPath bezierPath];
            m.lineWidth = 1.4;
            m.lineCapStyle = NSLineCapStyleRound;
            [m moveToPoint:NSMakePoint(cx - 2.8, cy)];
            [m lineToPoint:NSMakePoint(cx + 2.8, cy)];
            [m stroke];
        } else if (_kind == WinTabLightFullscreen) {
            NSBezierPath *t1 = [NSBezierPath bezierPath];
            [t1 moveToPoint:NSMakePoint(cx - 2.5, cy + 2.5)];
            [t1 lineToPoint:NSMakePoint(cx + 0.7, cy + 2.5)];
            [t1 lineToPoint:NSMakePoint(cx - 2.5, cy - 0.7)];
            [t1 closePath];
            [t1 fill];

            NSBezierPath *t2 = [NSBezierPath bezierPath];
            [t2 moveToPoint:NSMakePoint(cx + 2.5, cy - 2.5)];
            [t2 lineToPoint:NSMakePoint(cx - 0.7, cy - 2.5)];
            [t2 lineToPoint:NSMakePoint(cx + 2.5, cy + 0.7)];
            [t2 closePath];
            [t2 fill];
        } else {
            // Crisp Retina Power icon (⏻) for Quit App (Cmd+Q)
            NSBezierPath *arc = [NSBezierPath bezierPath];
            arc.lineWidth = 1.25;
            arc.lineCapStyle = NSLineCapStyleRound;
            [arc appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy - 0.2)
                                            radius:3.1
                                        startAngle:132.0
                                          endAngle:408.0
                                         clockwise:NO];
            [arc stroke];

            NSBezierPath *stem = [NSBezierPath bezierPath];
            stem.lineWidth = 1.3;
            stem.lineCapStyle = NSLineCapStyleRound;
            [stem moveToPoint:NSMakePoint(cx, cy + 0.3)];
            [stem lineToPoint:NSMakePoint(cx, cy + 3.6)];
            [stem stroke];
        }
    }
}

@end

// ============================================================================
// Miniature macOS Window Card View
// ============================================================================

@interface WinTabCardView : NSView
@property (nonatomic, assign) NSInteger cardIndex;
@property (nonatomic, assign) uint32_t windowId;
@property (nonatomic, assign) pid_t pid;
@property (nonatomic, copy)   NSString *appName;
@property (nonatomic, copy)   NSString *windowTitle;
@property (nonatomic, assign) BOOL selected;
@property (nonatomic, assign) BOOL hovered;
@property (nonatomic, assign) BOOL compactMode;
@property (nonatomic, assign) BOOL isRu;
@property (nonatomic, assign) BOOL isMinimized;
@property (nonatomic, assign) BOOL isHidden;
@property (nonatomic, assign) BOOL isFullscreen;
@property (nonatomic, assign) BOOL isOtherSpace;
@property (nonatomic, assign) uint8_t shortcutDigit;

@property (nonatomic, strong) CALayer *thumbLayer;
@property (nonatomic, strong) NSImageView *fallbackIconView;
@property (nonatomic, strong) NSTextField *fallbackHintLabel;
@property (nonatomic, strong) WinTabTrafficLightButton *btnClose;
@property (nonatomic, strong) WinTabTrafficLightButton *btnMinimize;
@property (nonatomic, strong) WinTabTrafficLightButton *btnFullscreen;
@property (nonatomic, strong) WinTabTrafficLightButton *btnQuit;
@property (nonatomic, strong) NSTrackingArea *trackingArea;

- (instancetype)initWithFrame:(NSRect)frame
                        index:(NSInteger)idx
                         item:(const WinTabRenderItem *)item
                  compactMode:(BOOL)compact
                         isRu:(BOOL)isRu;
- (void)applySelected:(BOOL)sel;
- (void)refreshThumbnail;
@end

static NSPoint g_open_mouse_loc = {0, 0};
static BOOL    g_mouse_moved_since_open = NO;

@implementation WinTabCardView

- (BOOL)isFlipped { return YES; }

- (instancetype)initWithFrame:(NSRect)frame
                        index:(NSInteger)idx
                         item:(const WinTabRenderItem *)item
                  compactMode:(BOOL)compact
                         isRu:(BOOL)isRu {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.wantsLayer = YES;
    self.layer.cornerRadius = 12.0;
    if (@available(macOS 10.15, *)) {
        self.layer.cornerCurve = kCACornerCurveContinuous;
    }
    self.layer.masksToBounds = YES;

    _cardIndex = idx;
    _windowId = item->window_id;
    _pid = item->pid;
    _appName = item->app_name ? [NSString stringWithUTF8String:item->app_name] : @"";
    _windowTitle = item->window_title ? [NSString stringWithUTF8String:item->window_title] : @"";
    _selected = item->is_selected != 0;
    _compactMode = compact;
    _isRu = isRu;
    _isMinimized = item->is_minimized != 0;
    _isHidden = item->is_hidden != 0;
    _isFullscreen = item->is_fullscreen != 0;
    _isOtherSpace = item->is_on_other_space != 0;
    _shortcutDigit = item->shortcut_digit;

    if (compact) {
        [self buildCompactLayout];
    } else {
        [self buildThumbnailLayout];
    }

    [self applySelected:_selected];
    return self;
}

- (NSTextField *)makeLabel:(NSString *)text font:(NSFont *)font color:(NSColor *)color {
    NSTextField *tf = [NSTextField labelWithString:text ?: @""];
    tf.font = font;
    tf.textColor = color;
    tf.lineBreakMode = NSLineBreakByTruncatingTail;
    tf.maximumNumberOfLines = 1;
    tf.drawsBackground = NO;
    tf.bezeled = NO;
    tf.editable = NO;
    tf.selectable = NO;
    return tf;
}

- (NSString *)statusBadgeText {
    if (_isMinimized) return _isRu ? @"Свернуто" : @"Minimized";
    if (_isHidden) return _isRu ? @"Скрыто" : @"Hidden";
    if (_isFullscreen) return _isRu ? @"Полный экран" : @"Fullscreen";
    if (_isOtherSpace) return _isRu ? @"Другой стол" : @"Other Space";
    return nil;
}

- (NSColor *)statusBadgeBg {
    if (_isMinimized) return [NSColor colorWithSRGBRed:0.96 green:0.68 blue:0.20 alpha:0.28];
    if (_isHidden) return [NSColor colorWithWhite:0.0 alpha:0.55];
    if (_isFullscreen) return [NSColor colorWithSRGBRed:0.25 green:0.58 blue:1.00 alpha:0.32];
    if (_isOtherSpace) return [NSColor colorWithSRGBRed:0.62 green:0.42 blue:1.00 alpha:0.32];
    return [NSColor clearColor];
}

- (NSColor *)statusBadgeFg {
    if (_isMinimized) return [NSColor colorWithSRGBRed:1.00 green:0.84 blue:0.48 alpha:1.0];
    if (_isHidden) return [NSColor colorWithWhite:0.82 alpha:1.0];
    if (_isFullscreen) return [NSColor colorWithSRGBRed:0.64 green:0.86 blue:1.00 alpha:1.0];
    if (_isOtherSpace) return [NSColor colorWithSRGBRed:0.86 green:0.74 blue:1.00 alpha:1.0];
    return [NSColor whiteColor];
}

// Returns total width consumed on the right edge (76pt).
- (CGFloat)addWindowButtonsAtRightX:(CGFloat)rightEdge y:(CGFloat)y {
    CGFloat btnW = 16.0;
    CGFloat quitW = 18.0;
    CGFloat sepGap = 5.0;

    CGFloat xQuit = rightEdge - quitW;
    CGFloat sepX = xQuit - 3.0;
    CGFloat xGreen = xQuit - sepGap - btnW;
    CGFloat xYellow = xGreen - btnW;
    CGFloat xRed = xYellow - btnW;

    int32_t idx = (int32_t)_cardIndex;

    _btnClose = [[WinTabTrafficLightButton alloc] initWithFrame:NSMakeRect(xRed, y, btnW, 18.0)
                                                           kind:WinTabLightClose
                                                        tooltip:(_isRu ? @"Закрыть окно (W)" : @"Close window (W)")];
    _btnClose.onClick = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            wintab_rust_on_key_event(WINTAB_KEY_MOUSE_CLOSE, idx);
        });
    };
    [self addSubview:_btnClose];

    _btnMinimize = [[WinTabTrafficLightButton alloc] initWithFrame:NSMakeRect(xYellow, y, btnW, 18.0)
                                                              kind:WinTabLightMinimize
                                                           tooltip:(_isRu ? @"Свернуть / развернуть (M)" : @"Minimize / unminimize (M)")];
    _btnMinimize.onClick = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            wintab_rust_on_key_event(WINTAB_KEY_MOUSE_MINIMIZE, idx);
        });
    };
    [self addSubview:_btnMinimize];

    _btnFullscreen = [[WinTabTrafficLightButton alloc] initWithFrame:NSMakeRect(xGreen, y, btnW, 18.0)
                                                                kind:WinTabLightFullscreen
                                                             tooltip:(_isRu ? @"Полный экран / развернуть (F)" : @"Fullscreen / zoom (F)")];
    _btnFullscreen.onClick = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            wintab_rust_on_key_event(WINTAB_KEY_MOUSE_FULLSCREEN, idx);
        });
    };
    [self addSubview:_btnFullscreen];

    // Subtle vertical separator between window controls and Quit App (Cmd+Q)
    NSView *sep = [[NSView alloc] initWithFrame:NSMakeRect(sepX, y + 4.0, 1.0, 10.0)];
    sep.wantsLayer = YES;
    sep.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.14].CGColor;
    [self addSubview:sep];

    _btnQuit = [[WinTabTrafficLightButton alloc] initWithFrame:NSMakeRect(xQuit, y, quitW, 18.0)
                                                          kind:WinTabLightQuit
                                                       tooltip:(_isRu ? @"Завершить приложение полностью (Q / ⌘Q)" : @"Quit application completely (Q / ⌘Q)")];
    _btnQuit.onClick = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            wintab_rust_on_key_event(WINTAB_KEY_MOUSE_QUIT, idx);
        });
    };
    [self addSubview:_btnQuit];

    return rightEdge - xRed;
}

- (void)syncTrafficLightsState {
    BOOL vibrant = _hovered || _selected;
    _btnClose.activeColor = vibrant;
    _btnMinimize.activeColor = vibrant;
    _btnFullscreen.activeColor = vibrant;
    _btnQuit.activeColor = vibrant;

    _btnClose.showGlyph = _hovered;
    _btnMinimize.showGlyph = _hovered;
    _btnFullscreen.showGlyph = _hovered;
    _btnQuit.showGlyph = _hovered;

    [_btnClose setNeedsDisplay:YES];
    [_btnMinimize setNeedsDisplay:YES];
    [_btnFullscreen setNeedsDisplay:YES];
    [_btnQuit setNeedsDisplay:YES];
}

- (void)buildThumbnailLayout {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat titleBarH = 28.0;

    // Compact mini-window titlebar strip
    NSView *titleBar = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, w, titleBarH)];
    titleBar.wantsLayer = YES;
    titleBar.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.035].CGColor;
    [self addSubview:titleBar];

    NSView *divider = [[NSView alloc] initWithFrame:NSMakeRect(0, titleBarH - 0.5, w, 0.5)];
    divider.wantsLayer = YES;
    divider.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.07].CGColor;
    [self addSubview:divider];

    // App Icon (16x16)
    NSImageView *iconView = [[NSImageView alloc] initWithFrame:NSMakeRect(8, 6, 16, 16)];
    iconView.image = cached_app_icon(_pid);
    iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    [self addSubview:iconView];

    // 4 Action buttons on top-right: Red Close | Yellow Min | Green FS | Power Quit (Cmd+Q)
    CGFloat buttonsW = [self addWindowButtonsAtRightX:(w - 6.0) y:5.0];

    CGFloat titleX = 28.0;
    CGFloat titleW = fmax(32.0, w - titleX - buttonsW - 10.0);
    NSString *titleStr = (_windowTitle.length > 0 && ![_windowTitle isEqualToString:_appName])
        ? [NSString stringWithFormat:@"%@ · %@", _appName, _windowTitle]
        : (_appName.length > 0 ? _appName : _windowTitle);
    NSTextField *titleLabel = [self makeLabel:titleStr
                                         font:[NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium]
                                        color:[NSColor colorWithWhite:0.95 alpha:0.96]];
    titleLabel.frame = NSMakeRect(titleX, 6.5, titleW, 16);
    [self addSubview:titleLabel];

    // Compact Preview Viewport (tight 5pt padding -> maximum preview area, minimal vertical chrome)
    NSRect previewRect = NSMakeRect(5, titleBarH + 4.0, w - 10.0, h - titleBarH - 9.0);
    NSView *pBox = [[NSView alloc] initWithFrame:previewRect];
    pBox.wantsLayer = YES;
    pBox.layer.cornerRadius = 8.0;
    if (@available(macOS 10.15, *)) {
        pBox.layer.cornerCurve = kCACornerCurveContinuous;
    }
    pBox.layer.masksToBounds = YES;
    pBox.layer.backgroundColor = [NSColor colorWithSRGBRed:0.055 green:0.065 blue:0.088 alpha:0.92].CGColor;
    pBox.layer.borderWidth = 0.5;
    pBox.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.09].CGColor;

    CALayer *tLayer = [CALayer layer];
    tLayer.frame = NSInsetRect(pBox.bounds, 2.0, 2.0);
    tLayer.contentsGravity = kCAGravityResizeAspect;
    tLayer.masksToBounds = YES;
    tLayer.cornerRadius = 6.0;
    tLayer.magnificationFilter = kCAFilterLinear;
    tLayer.minificationFilter = kCAFilterTrilinear;
    [pBox.layer addSublayer:tLayer];
    _thumbLayer = tLayer;

    // Centered fallback icon + title
    CGFloat iconSz = 46.0;
    NSImageView *bigIcon = [[NSImageView alloc] initWithFrame:NSMakeRect(
        floor((previewRect.size.width - iconSz) * 0.5),
        floor((previewRect.size.height - iconSz) * 0.5) - 9.0,
        iconSz,
        iconSz
    )];
    bigIcon.image = cached_app_icon(_pid);
    bigIcon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [pBox addSubview:bigIcon];
    _fallbackIconView = bigIcon;

    NSString *sub = (_windowTitle.length > 0) ? _windowTitle : _appName;
    NSTextField *hint = [self makeLabel:sub
                                   font:[NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium]
                                  color:[NSColor colorWithWhite:0.68 alpha:0.95]];
    hint.alignment = NSTextAlignmentCenter;
    hint.frame = NSMakeRect(10, NSMaxY(bigIcon.frame) + 5, previewRect.size.width - 20, 15);
    [pBox addSubview:hint];
    _fallbackHintLabel = hint;

    // Frosted keycap badge 1..9 in bottom-left of preview
    if (_shortcutDigit >= 1 && _shortcutDigit <= 9) {
        NSTextField *digit = [self makeLabel:[NSString stringWithFormat:@"%u", _shortcutDigit]
                                        font:[NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightSemibold]
                                       color:[NSColor colorWithWhite:0.92 alpha:0.95]];
        digit.alignment = NSTextAlignmentCenter;
        digit.frame = NSMakeRect(6, previewRect.size.height - 23, 18, 17);
        digit.wantsLayer = YES;
        digit.layer.cornerRadius = 4.5;
        digit.layer.backgroundColor = [NSColor colorWithWhite:0.0 alpha:0.62].CGColor;
        digit.layer.borderWidth = 0.5;
        digit.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.18].CGColor;
        [pBox addSubview:digit];
    }

    // Status chip in bottom-right (only if minimized / hidden / FS / other Space)
    NSString *badge = [self statusBadgeText];
    if (badge) {
        NSSize sz = [badge sizeWithAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:9.5 weight:NSFontWeightSemibold] }];
        CGFloat bw = ceil(sz.width) + 12.0;
        NSTextField *pill = [self makeLabel:badge
                                       font:[NSFont systemFontOfSize:9.5 weight:NSFontWeightSemibold]
                                      color:[self statusBadgeFg]];
        pill.alignment = NSTextAlignmentCenter;
        pill.frame = NSMakeRect(previewRect.size.width - bw - 6.0, previewRect.size.height - 23, bw, 17);
        pill.wantsLayer = YES;
        pill.layer.cornerRadius = 4.5;
        pill.layer.backgroundColor = [self statusBadgeBg].CGColor;
        pill.layer.borderWidth = 0.5;
        pill.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.14].CGColor;
        [pBox addSubview:pill];
    }

    if (_isMinimized || _isHidden) {
        pBox.alphaValue = 0.72;
    }

    [self addSubview:pBox];
    [self refreshThumbnail];
}

- (void)buildCompactLayout {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;

    NSImageView *iconView = [[NSImageView alloc] initWithFrame:NSMakeRect(12, floor((h - 38.0) * 0.5), 38, 38)];
    iconView.image = cached_app_icon(_pid);
    iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    if (_isMinimized || _isHidden) {
        iconView.alphaValue = 0.65;
    }
    [self addSubview:iconView];

    CGFloat buttonsW = [self addWindowButtonsAtRightX:(w - 8.0) y:8.0];

    NSTextField *titleLabel = [self makeLabel:(_windowTitle.length > 0 ? _windowTitle : _appName)
                                         font:[NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold]
                                        color:[NSColor colorWithWhite:0.97 alpha:1.0]];
    titleLabel.frame = NSMakeRect(58, 12, fmax(40.0, w - 58.0 - buttonsW - 14.0), 18);
    [self addSubview:titleLabel];

    NSTextField *appLabel = [self makeLabel:_appName
                                       font:[NSFont systemFontOfSize:11 weight:NSFontWeightRegular]
                                      color:[NSColor colorWithWhite:0.65 alpha:0.95]];
    appLabel.frame = NSMakeRect(58, 34, fmax(40.0, w - 58.0 - 96.0), 16);
    [self addSubview:appLabel];

    CGFloat bottomRight = w - 8.0;
    if (_shortcutDigit >= 1 && _shortcutDigit <= 9) {
        NSTextField *digit = [self makeLabel:[NSString stringWithFormat:@"%u", _shortcutDigit]
                                        font:[NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightSemibold]
                                       color:[NSColor colorWithWhite:0.78 alpha:0.92]];
        digit.alignment = NSTextAlignmentCenter;
        digit.frame = NSMakeRect(bottomRight - 18, h - 23, 18, 16);
        digit.wantsLayer = YES;
        digit.layer.cornerRadius = 4.5;
        digit.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.08].CGColor;
        [self addSubview:digit];
        bottomRight -= 24.0;
    }

    NSString *badge = [self statusBadgeText];
    if (badge) {
        NSSize sz = [badge sizeWithAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:9.5 weight:NSFontWeightSemibold] }];
        CGFloat bw = ceil(sz.width) + 12.0;
        NSTextField *pill = [self makeLabel:badge
                                       font:[NSFont systemFontOfSize:9.5 weight:NSFontWeightSemibold]
                                      color:[self statusBadgeFg]];
        pill.alignment = NSTextAlignmentCenter;
        pill.frame = NSMakeRect(bottomRight - bw, h - 23, bw, 16);
        pill.wantsLayer = YES;
        pill.layer.cornerRadius = 4.5;
        pill.layer.backgroundColor = [self statusBadgeBg].CGColor;
        [self addSubview:pill];
    }
}

- (void)refreshThumbnail {
    if (_compactMode || !_thumbLayer) return;
    CGImageRef img = wintab_capture_get_cached(_windowId);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (img) {
        _thumbLayer.contents = (__bridge id)img;
        CGImageRelease(img);
        _fallbackIconView.hidden = YES;
        _fallbackHintLabel.hidden = YES;
    } else {
        _thumbLayer.contents = nil;
        _fallbackIconView.hidden = NO;
        _fallbackHintLabel.hidden = NO;
    }
    [CATransaction commit];
}

- (void)applySelected:(BOOL)sel {
    _selected = sel;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (sel) {
        self.layer.backgroundColor = [NSColor colorWithSRGBRed:0.32 green:0.64 blue:1.0 alpha:0.17].CGColor;
        self.layer.borderWidth = 2.0;
        self.layer.borderColor = [NSColor colorWithSRGBRed:0.42 green:0.74 blue:1.0 alpha:0.96].CGColor;
    } else if (_hovered) {
        self.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.085].CGColor;
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.20].CGColor;
    } else {
        self.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.04].CGColor;
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.08].CGColor;
    }
    [CATransaction commit];
    [self syncTrafficLightsState];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackingArea) {
        [self removeTrackingArea:_trackingArea];
    }
    _trackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                 options:(NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingActiveAlways)
                                                   owner:self
                                                userInfo:nil];
    [self addTrackingArea:_trackingArea];
}

- (void)mouseEntered:(NSEvent *)event {
    _hovered = YES;
    [self applySelected:_selected];
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint cur = [NSEvent mouseLocation];
    if (!g_mouse_moved_since_open) {
        CGFloat dx = fabs(cur.x - g_open_mouse_loc.x);
        CGFloat dy = fabs(cur.y - g_open_mouse_loc.y);
        if (dx > 4.0 || dy > 4.0) {
            g_mouse_moved_since_open = YES;
        }
    }
    if (g_mouse_moved_since_open && !_selected) {
        wintab_rust_on_key_event(WINTAB_KEY_MOUSE_HOVER, (int32_t)_cardIndex);
    }
}

- (void)mouseExited:(NSEvent *)event {
    _hovered = NO;
    [self applySelected:_selected];
}

- (void)mouseDown:(NSEvent *)event {
    int32_t idx = (int32_t)_cardIndex;
    dispatch_async(dispatch_get_main_queue(), ^{
        wintab_rust_on_key_event(WINTAB_KEY_MOUSE_CLICK, idx);
    });
}

@end

// ============================================================================
// Compact Floating Glass Panel + Balanced Zero-Orphan Grid Layout
// ============================================================================

@interface WinTabFlippedView : NSView
@end
@implementation WinTabFlippedView
- (BOOL)isFlipped { return YES; }
@end

static NSPanel                    *g_panel = nil;
static NSVisualEffectView         *g_backdrop = nil;
static NSView                     *g_obsidian_tint = nil;
static NSView                     *g_header_bar = nil;
static NSImageView                *g_header_icon = nil;
static NSTextField                *g_header_app = nil;
static NSTextField                *g_header_title = nil;
static NSView                     *g_header_divider = nil;
static NSScrollView               *g_scroll_view = nil;
static WinTabFlippedView          *g_grid_container = nil;
static NSTextField                *g_footer_hint = nil;
static NSMutableArray<WinTabCardView *> *g_cards = nil;
static NSInteger                   g_selected_index = -1;
static id                          g_outside_click_monitor = nil;
static NSTimer                    *g_reveal_timer = nil;

static NSScreen *active_cursor_screen(void) {
    NSPoint mouse = [NSEvent mouseLocation];
    for (NSScreen *screen in [NSScreen screens]) {
        if (NSPointInRect(mouse, screen.frame)) {
            return screen;
        }
    }
    return [NSScreen mainScreen] ?: [[NSScreen screens] firstObject];
}

static void update_header_for_selected(void) {
    if (g_selected_index >= 0 && (NSUInteger)g_selected_index < g_cards.count) {
        WinTabCardView *card = g_cards[(NSUInteger)g_selected_index];
        g_header_icon.image = cached_app_icon(card.pid);
        g_header_app.stringValue = card.appName ?: @"";

        NSString *sub = (card.windowTitle.length > 0 && ![card.windowTitle isEqualToString:card.appName])
            ? [NSString stringWithFormat:@"—  %@", card.windowTitle]
            : @"";
        g_header_title.stringValue = sub;

        [g_header_app sizeToFit];
        CGFloat appW = fmin(220.0, ceil(g_header_app.frame.size.width));
        CGFloat headerW = g_header_bar.bounds.size.width;

        g_header_app.frame = NSMakeRect(36, 7.5, appW, 18);
        CGFloat titleX = 36 + appW + 7;
        CGFloat titleW = fmax(40.0, headerW - titleX - 14.0);
        g_header_title.frame = NSMakeRect(titleX, 8, titleW, 17);
    } else {
        g_header_icon.image = nil;
        g_header_app.stringValue = @"";
        g_header_title.stringValue = @"";
    }
}

void wintab_overlay_init(void) {
    g_cards = [NSMutableArray array];

    NSRect initialRect = NSMakeRect(0, 0, 640, 240);
    g_panel = [[NSPanel alloc] initWithContentRect:initialRect
                                         styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                                           backing:NSBackingStoreBuffered
                                             defer:NO];
    g_panel.opaque = NO;
    g_panel.backgroundColor = [NSColor clearColor];
    g_panel.hasShadow = YES;
    g_panel.level = NSPopUpMenuWindowLevel + 2;
    g_panel.movable = NO;
    g_panel.hidesOnDeactivate = NO;
    g_panel.animationBehavior = NSWindowAnimationBehaviorNone;
    g_panel.collectionBehavior = (
        NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorFullScreenAuxiliary |
        NSWindowCollectionBehaviorTransient |
        NSWindowCollectionBehaviorIgnoresCycle
    );
    g_panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];

    g_backdrop = [[NSVisualEffectView alloc] initWithFrame:initialRect];
    g_backdrop.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    g_backdrop.material = NSVisualEffectMaterialHUDWindow;
    g_backdrop.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    g_backdrop.state = NSVisualEffectStateActive;
    g_backdrop.wantsLayer = YES;
    g_backdrop.layer.cornerRadius = 18.0;
    if (@available(macOS 10.15, *)) {
        g_backdrop.layer.cornerCurve = kCACornerCurveContinuous;
    }
    g_backdrop.layer.masksToBounds = YES;
    g_backdrop.layer.borderWidth = 1.0;
    g_backdrop.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.16].CGColor;

    g_obsidian_tint = [[NSView alloc] initWithFrame:initialRect];
    g_obsidian_tint.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    g_obsidian_tint.wantsLayer = YES;
    g_obsidian_tint.layer.backgroundColor = [NSColor colorWithSRGBRed:0.06 green:0.07 blue:0.10 alpha:0.54].CGColor;
    [g_backdrop addSubview:g_obsidian_tint];

    // Slim Top Header Bar (clean app icon + app name + full window title; zero clutter)
    g_header_bar = [[WinTabFlippedView alloc] initWithFrame:NSZeroRect];
    g_header_bar.wantsLayer = YES;
    g_header_bar.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.025].CGColor;
    [g_backdrop addSubview:g_header_bar];

    g_header_icon = [[NSImageView alloc] initWithFrame:NSMakeRect(13, 8, 16, 16)];
    g_header_icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [g_header_bar addSubview:g_header_icon];

    g_header_app = [NSTextField labelWithString:@""];
    g_header_app.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold];
    g_header_app.textColor = [NSColor colorWithWhite:0.98 alpha:1.0];
    g_header_app.lineBreakMode = NSLineBreakByTruncatingTail;
    [g_header_bar addSubview:g_header_app];

    g_header_title = [NSTextField labelWithString:@""];
    g_header_title.font = [NSFont systemFontOfSize:12 weight:NSFontWeightRegular];
    g_header_title.textColor = [NSColor colorWithWhite:0.68 alpha:0.95];
    g_header_title.lineBreakMode = NSLineBreakByTruncatingTail;
    [g_header_bar addSubview:g_header_title];

    g_header_divider = [[NSView alloc] initWithFrame:NSZeroRect];
    g_header_divider.wantsLayer = YES;
    g_header_divider.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.08].CGColor;
    [g_backdrop addSubview:g_header_divider];

    // Scrollable grid
    g_scroll_view = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    g_scroll_view.drawsBackground = NO;
    g_scroll_view.hasVerticalScroller = YES;
    g_scroll_view.hasHorizontalScroller = NO;
    g_scroll_view.autohidesScrollers = YES;
    g_scroll_view.borderType = NSNoBorder;

    g_grid_container = [[WinTabFlippedView alloc] initWithFrame:NSZeroRect];
    g_scroll_view.documentView = g_grid_container;
    [g_backdrop addSubview:g_scroll_view];

    // Compact bottom keyboard legend
    g_footer_hint = [NSTextField labelWithString:@""];
    g_footer_hint.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular];
    g_footer_hint.textColor = [NSColor colorWithWhite:0.54 alpha:0.90];
    g_footer_hint.alignment = NSTextAlignmentCenter;
    g_footer_hint.lineBreakMode = NSLineBreakByTruncatingTail;
    [g_backdrop addSubview:g_footer_hint];

    g_panel.contentView = g_backdrop;
}

static NSInteger ideal_balanced_rows(NSUInteger count) {
    if (count <= 5) return 1;
    if (count <= 14) return 2;
    if (count <= 21) return 3;
    return (NSInteger)((count + 6) / 7);
}

void wintab_overlay_show(const WinTabRenderItem *items,
                         size_t count,
                         int32_t columns,
                         int32_t selected_index,
                         int32_t preview_mode,
                         int32_t language,
                         NSString *header_hint) {
    if (!g_panel) wintab_overlay_init();
    if (!items || count == 0) {
        wintab_overlay_hide();
        return;
    }

    BOOL compact = (preview_mode == WINTAB_PREVIEW_NO_SCREEN_RECORDING);
    BOOL isRu = (language == WINTAB_LANG_RU);
    NSScreen *screen = active_cursor_screen();
    NSRect visible = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1440, 900);

    CGFloat maxPanelW = floor(visible.size.width * 0.90);
    CGFloat maxPanelH = floor(visible.size.height * 0.78);

    // Balanced row distribution (e.g., 11 -> 6+5, 12 -> 6+6, 13 -> 7+6 or 5+4+4 on narrow screens).
    // Automatically scales cards gently so 11-14 windows fit beautifully in 2 compact rows without orphans!
    NSInteger rows = ideal_balanced_rows(count);
    CGFloat cardW = compact ? kCompactCardW : kThumbCardMaxW;
    CGFloat cardH = compact ? kCompactCardH : kThumbCardMaxH;
    NSInteger maxColsInRow = (NSInteger)((count + (size_t)rows - 1) / (size_t)rows);

    if (!compact) {
        while (YES) {
            maxColsInRow = (NSInteger)((count + (size_t)rows - 1) / (size_t)rows);
            CGFloat availW = floor((maxPanelW - kOuterPadX * 2.0 - (maxColsInRow - 1) * kCardGap) / (CGFloat)maxColsInRow);
            if (availW >= kThumbCardMinW || maxColsInRow <= 2) {
                cardW = fmin(kThumbCardMaxW, fmax(kThumbCardMinW, availW));
                cardH = fmin(kThumbCardMaxH, fmax(142.0, floor(cardW * 0.695)));
                break;
            }
            rows++;
        }
    } else {
        while (YES) {
            maxColsInRow = (NSInteger)((count + (size_t)rows - 1) / (size_t)rows);
            CGFloat availW = floor((maxPanelW - kOuterPadX * 2.0 - (maxColsInRow - 1) * kCardGap) / (CGFloat)maxColsInRow);
            if (availW >= 220.0 || maxColsInRow <= 2) {
                cardW = fmin(kCompactCardW, fmax(220.0, availW));
                break;
            }
            rows++;
        }
    }

    CGFloat gridW = maxColsInRow * cardW + (maxColsInRow - 1) * kCardGap;
    CGFloat gridH = rows * cardH + (rows - 1) * kCardGap;

    CGFloat panelW = fmin(maxPanelW, fmax(460.0, gridW + kOuterPadX * 2.0));
    CGFloat maxScrollH = maxPanelH - kHeaderHeight - kGridPadTop - kGridPadBottom - kFooterHeight - kOuterPadBottom;
    CGFloat scrollH = fmin(maxScrollH, gridH);
    CGFloat panelH = kHeaderHeight + kGridPadTop + scrollH + kGridPadBottom + kFooterHeight + kOuterPadBottom;

    CGFloat originX = floor(visible.origin.x + (visible.size.width - panelW) * 0.5);
    CGFloat originY = floor(visible.origin.y + (visible.size.height - panelH) * 0.52);

    g_header_bar.frame = NSMakeRect(0, panelH - kHeaderHeight, panelW, kHeaderHeight);
    g_header_divider.frame = NSMakeRect(0, panelH - kHeaderHeight, panelW, 0.5);

    for (NSView *v in g_cards) {
        [v removeFromSuperview];
    }
    [g_cards removeAllObjects];

    g_grid_container.frame = NSMakeRect(0, 0, gridW, gridH);
    CGFloat scrollX = floor((panelW - gridW) * 0.5);
    CGFloat scrollY = kOuterPadBottom + kFooterHeight + kGridPadBottom;
    g_scroll_view.frame = NSMakeRect(scrollX, scrollY, gridW, scrollH);

    // Place cards in balanced centered rows (e.g., 11 -> 6 in row 0, 5 centered in row 1).
    NSInteger basePerRow = (NSInteger)(count / (size_t)rows);
    NSInteger extraRows  = (NSInteger)(count % (size_t)rows);
    size_t idx = 0;

    for (NSInteger r = 0; r < rows && idx < count; r++) {
        NSInteger itemsInThisRow = basePerRow + (r < extraRows ? 1 : 0);
        CGFloat rowW = itemsInThisRow * cardW + (itemsInThisRow - 1) * kCardGap;
        CGFloat rowOffsetX = floor((gridW - rowW) * 0.5);

        for (NSInteger c = 0; c < itemsInThisRow && idx < count; c++, idx++) {
            NSRect cardFrame = NSMakeRect(
                rowOffsetX + c * (cardW + kCardGap),
                r * (cardH + kCardGap),
                cardW,
                cardH
            );
            WinTabCardView *card = [[WinTabCardView alloc] initWithFrame:cardFrame
                                                                   index:(NSInteger)idx
                                                                    item:&items[idx]
                                                             compactMode:compact
                                                                    isRu:isRu];
            [g_grid_container addSubview:card];
            [g_cards addObject:card];
        }
    }

    g_footer_hint.frame = NSMakeRect(kOuterPadX, kOuterPadBottom + 1.0, panelW - kOuterPadX * 2.0, kFooterHeight);
    g_footer_hint.stringValue = header_hint ?: @"";

    g_selected_index = selected_index;
    update_header_for_selected();

    BOOL wasVisible = g_panel.isVisible;
    if (!wasVisible) {
        g_open_mouse_loc = [NSEvent mouseLocation];
        g_mouse_moved_since_open = NO;
        g_panel.alphaValue = 0.0;
    }

    [g_panel setFrame:NSMakeRect(originX, originY, panelW, panelH) display:YES];
    [g_panel orderFrontRegardless];

    if (!wasVisible) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.075;
            ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            g_panel.animator.alphaValue = 1.0;
        } completionHandler:nil];
    }

    if (selected_index >= 0 && (NSUInteger)selected_index < g_cards.count) {
        [g_grid_container scrollRectToVisible:g_cards[(NSUInteger)selected_index].frame];
    }

    if (!g_outside_click_monitor) {
        g_outside_click_monitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown)
                                                                         handler:^(NSEvent *ev) {
            if (g_panel && g_panel.isVisible) {
                NSPoint pt = [NSEvent mouseLocation];
                if (!NSPointInRect(pt, g_panel.frame)) {
                    wintab_rust_on_key_event(WINTAB_KEY_ESCAPE, 0);
                }
            }
        }];
    }
}

void wintab_overlay_update_selection(int32_t selected_index) {
    if (!g_panel || !g_panel.isVisible) return;
    if (selected_index < 0 || (NSUInteger)selected_index >= g_cards.count) return;

    if (g_selected_index >= 0 && (NSUInteger)g_selected_index < g_cards.count) {
        [g_cards[(NSUInteger)g_selected_index] applySelected:NO];
    }
    g_selected_index = selected_index;
    WinTabCardView *active = g_cards[(NSUInteger)selected_index];
    [active applySelected:YES];
    [g_grid_container scrollRectToVisible:active.frame];
    update_header_for_selected();
}

void wintab_overlay_refresh_thumbnail(uint32_t window_id) {
    if (!g_panel || !g_panel.isVisible) return;
    for (WinTabCardView *card in g_cards) {
        if (card.windowId == window_id) {
            [card refreshThumbnail];
            break;
        }
    }
}

void wintab_overlay_hide(void) {
    wintab_macos_cancel_overlay_reveal();
    if (g_outside_click_monitor) {
        [NSEvent removeMonitor:g_outside_click_monitor];
        g_outside_click_monitor = nil;
    }
    if (g_panel && g_panel.isVisible) {
        [g_panel orderOut:nil];
    }
    g_selected_index = -1;
    wintab_event_tap_notify_dismissed();
}

BOOL wintab_overlay_is_visible(void) {
    return g_panel != nil && g_panel.isVisible;
}

// ============================================================================
// Rust FFI entrypoints
// ============================================================================

void wintab_macos_schedule_overlay_reveal(int32_t delay_ms, int32_t token) {
    wintab_macos_cancel_overlay_reveal();
    NSTimeInterval sec = fmax(0.01, (double)delay_ms / 1000.0);
    g_reveal_timer = [NSTimer scheduledTimerWithTimeInterval:sec
                                                     repeats:NO
                                                       block:^(NSTimer * _Nonnull timer) {
        g_reveal_timer = nil;
        wintab_rust_on_key_event(WINTAB_KEY_REVEAL_OVERLAY_NOW, token);
    }];
}

void wintab_macos_cancel_overlay_reveal(void) {
    if (g_reveal_timer) {
        [g_reveal_timer invalidate];
        g_reveal_timer = nil;
    }
}

void wintab_macos_show_overlay(const WinTabRenderItem *items,
                               size_t count,
                               int32_t columns,
                               int32_t selected_index,
                               int32_t preview_mode,
                               int32_t language,
                               const char *header_hint) {
    NSString *hint = header_hint ? [NSString stringWithUTF8String:header_hint] : @"";
    wintab_overlay_show(items, count, columns, selected_index, preview_mode, language, hint);
}

void wintab_macos_update_selection(int32_t selected_index) {
    wintab_overlay_update_selection(selected_index);
}

void wintab_macos_hide_overlay(void) {
    wintab_overlay_hide();
}
