// Z7Theme.m — 视觉基调与通用组件（说明见 Z7Theme.h）

#import "Z7Theme.h"
// CATransaction：圆形按钮要在 layer 上改底色且不要隐式动画（原因见
// Z7CircleButton -syncDiscLayer）。QuartzCore 不随 AppKit 一起进编译单元，
// 缺这个 import 报的是「must be imported from module ... before it is required」。
#import <QuartzCore/QuartzCore.h>

// 尺寸对齐 ArcZip Mini 的实测值（截图像素，Retina 2x 折算后）：
//   头部 96（图标 50×56，上留 22）；工具条 52；行 44；底部 64。
// 早期版本是 58/34/38/54——每一项都小一号，叠起来就显得「挤」，
// 而单看某一行又说不清差在哪。
const CGFloat Z7MiniWidth        = 460.0;
const CGFloat Z7MiniRowHeight    = 44.0;
const CGFloat Z7MiniHeaderHeight = 96.0;
const CGFloat Z7MiniCrumbHeight  = 52.0;
const CGFloat Z7MiniFooterHeight = 64.0;
const CGFloat Z7DetailPaneWidth  = 208.0;
const CGFloat Z7IconCellSize     = 96.0;

#pragma mark - 颜色

/// 动态色工厂。`colorWithName:` 在极老系统上返回 nil，这里兜住：
/// 界面不能因为取不到一个颜色就整块变透明。
static NSColor *Z7Dynamic(NSString *name, NSColor *light, NSColor *dark)
{
    if (@available(macOS 10.15, *)) {
        NSColor *c = [NSColor colorWithName:name dynamicProvider:^NSColor *(NSAppearance *ap) {
            NSAppearanceName best = [ap bestMatchFromAppearancesWithNames:
                                     @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
            return [best isEqualToString:NSAppearanceNameDarkAqua] ? dark : light;
        }];
        if (c) return c;
    }
    return light;
}

NSColor *Z7Accent(void)
{
    static NSColor *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        c = Z7Dynamic(@"Z7Accent",
                      [NSColor colorWithSRGBRed:0.53 green:0.20 blue:0.96 alpha:1.0],
                      [NSColor colorWithSRGBRed:0.63 green:0.40 blue:1.00 alpha:1.0]);
    });
    return c;
}

NSColor *Z7PaneTint(void)
{
    static NSColor *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 中性灰白，不是淡紫：ArcZip 的详情面板是「比内容区略亮一层」的灰，
        // 紫色只出现在选中态与视图切换上。整块紫会让人误以为那是一个警告区。
        c = Z7Dynamic(@"Z7PaneTint",
                      [NSColor colorWithSRGBRed:0.965 green:0.965 blue:0.973 alpha:1.0],
                      [NSColor colorWithSRGBRed:0.145 green:0.145 blue:0.160 alpha:1.0]);
    });
    return c;
}

NSColor *Z7ChromeTint(void)
{
    static NSColor *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        c = Z7Dynamic(@"Z7ChromeTint",
                      [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.05],
                      [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.07]);
    });
    return c;
}

NSColor *Z7RowHover(void)
{
    static NSColor *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        c = Z7Dynamic(@"Z7RowHover",
                      [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.06],
                      [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.09]);
    });
    return c;
}

NSColor *Z7RowSelection(void)
{
    static NSColor *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 跟随系统强调色，而不是写死品牌紫：ArcZip 的列表选中也是系统强调色，
        // 用户把「强调色」设成绿色时，选中行就该是绿的——写死会让整机风格断开。
        c = [NSColor selectedContentBackgroundColor];
    });
    return c;
}

NSColor *Z7LineColor(void)
{
    static NSColor *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        c = Z7Dynamic(@"Z7Line",
                      [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.10],
                      [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.12]);
    });
    return c;
}

NSColor *Z7CardFill(void)
{
    static NSColor *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 浅色：纯白。毛玻璃面板的底色是 #E1E1E1 上下，白圆片才「浮」得出来。
        // 深色：抬高一层的灰，不用白色——深色界面里的纯白圆片像三盏灯。
        c = Z7Dynamic(@"Z7CardFill",
                      [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:1.0],
                      [NSColor colorWithSRGBRed:0.220 green:0.220 blue:0.235 alpha:1.0]);
    });
    return c;
}

#pragma mark - 符号

NSImage *Z7Symbol(NSString *name, CGFloat pointSize, NSFontWeight weight)
{
    if (!name.length) return nil;
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (!img) return nil;
    NSImageSymbolConfiguration *cfg =
        [NSImageSymbolConfiguration configurationWithPointSize:pointSize weight:weight];
    NSImage *out = [img imageWithSymbolConfiguration:cfg];
    out.template = YES;
    return out;
}

#pragma mark - 小工具

/// 把视图的外观钉成 Aqua / DarkAqua 二选一。
///
/// 为什么要这么干：Mini 是毛玻璃（NSVisualEffectView）面板，里面的视图处于
/// VibrantLight / VibrantDark 外观。在这种外观下，**把动态色解析成 CGColor**
/// 会走 vibrancy 调色板——纯白变成 #E1E1E1、纯绿变成 #5ED832，肉眼看到的是
/// 「白色圆钮和面板同色，等于没画」。钉成普通外观后，白色就是白色。
///
/// 钉的是「明 / 暗」，不是「亮暗风格」：深色模式照旧跟随系统，只是不再被
/// vibrancy 改写颜色。只在确实需要时改（改完会再触发一次外观回调，第二次
/// 条件已成立，不会递归）。
static void Z7PinPlainAppearance(NSView *view)
{
    if (!view) return;
    NSAppearanceName best = [view.effectiveAppearance bestMatchFromAppearancesWithNames:
                             @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    if (![view.appearance.name isEqualToString:best]) {
        view.appearance = [NSAppearance appearanceNamed:best];
    }
}

NSString *Z7FormatBytes(unsigned long long bytes)
{
    const double k = 1024.0;
    if (bytes < (unsigned long long)k) {
        return [NSString stringWithFormat:@"%llu B", bytes];
    }
    double v = bytes / k;
    if (v < k) return (v < 10.0) ? [NSString stringWithFormat:@"%.1f KB", v]
                                : [NSString stringWithFormat:@"%.0f KB", v];
    v /= k;
    if (v < k) return (v < 10.0) ? [NSString stringWithFormat:@"%.1f MB", v]
                                : [NSString stringWithFormat:@"%.0f MB", v];
    v /= k;
    return (v < 10.0) ? [NSString stringWithFormat:@"%.1f GB", v]
                      : [NSString stringWithFormat:@"%.0f GB", v];
}

NSArray<NSArray<NSString *> *> *Z7CrumbsForPath(NSString *archiveName, NSString *path)
{
    NSMutableArray<NSArray<NSString *> *> *out = [NSMutableArray array];
    NSString *root = archiveName.length ? archiveName : @"归档";
    [out addObject:@[root, @""]];

    NSString *p = path ?: @"";
    // 归档内路径统一以 '/' 分隔；容忍末尾多余的斜杠（有些归档的目录条目带）。
    // 负向验证：故意不裁末尾斜杠
    if (!p.length) return out;

    NSArray<NSString *> *parts = [p componentsSeparatedByString:@"/"];
    NSMutableString *acc = [NSMutableString string];
    for (NSString *part in parts) {
        if (!part.length) continue;
        if (acc.length) [acc appendString:@"/"];
        [acc appendString:part];
        [out addObject:@[part, [acc copy]]];
    }
    return out;
}

#pragma mark - 坐标

@implementation Z7FlippedView
- (BOOL)isFlipped { return YES; }
@end

#pragma mark - 胶囊按钮

/// 键位提示的小键帽（灰底圆角小块，里面是 ⏎ / 空格）。
///
/// 为什么画成图：attributed string 只能给文字加**方角**背景，而键帽的辨识度
/// 恰恰来自圆角——方角的「空格」看上去像正文里的一个灰底词，不像按键。
static NSImage *Z7KeyCapImage(NSString *text, BOOL onTint)
{
    NSFont *font = [NSFont systemFontOfSize:10.0 weight:NSFontWeightMedium];
    NSSize ts = [text sizeWithAttributes:@{NSFontAttributeName: font}];
    const CGFloat padX = 5.0;
    NSSize size = NSMakeSize(ceil(ts.width) + padX * 2.0, 15.0);

    return [NSImage imageWithSize:size flipped:NO drawingHandler:^BOOL(NSRect r) {
        NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:r xRadius:4.0 yRadius:4.0];
        // 紫底上键帽要更亮一档，否则在白字旁边看不出来。
        NSColor *fill = onTint ? [[NSColor whiteColor] colorWithAlphaComponent:0.22]
                               : [[NSColor labelColor] colorWithAlphaComponent:0.085];
        [fill setFill];
        [bg fill];

        NSColor *fg = onTint ? [NSColor whiteColor] : [NSColor secondaryLabelColor];
        NSDictionary *attrs = @{NSFontAttributeName: font,
                                NSForegroundColorAttributeName: fg};
        [text drawAtPoint:NSMakePoint(padX, floor((NSHeight(r) - ts.height) / 2.0))
           withAttributes:attrs];
        return YES;
    }];
}

@implementation Z7PillButton {
    NSTrackingArea *_area;
    BOOL _hover;
    NSString *_titleText;
    NSString *_symbolName;
}

+ (instancetype)pill:(NSString *)title symbol:(NSString *)symbol key:(NSString *)key
{
    Z7PillButton *b = [[self alloc] initWithFrame:NSZeroRect];
    b.bordered = NO;
    b.buttonType = NSButtonTypeMomentaryChange;
    b.imagePosition = NSImageLeading;
    b.imageHugsTitle = YES;
    b.imageScaling = NSImageScaleProportionallyDown;
    b.wantsLayer = YES;
    b.layer.cornerRadius = 14.0;
    b.keyHint = key;
    [b setTitle:title symbol:symbol];
    [b updateColors];
    return b;
}

- (BOOL)isFlipped { return YES; }

- (void)setTinted:(BOOL)tinted
{
    _tinted = tinted;
    [self updateColors];
}

- (void)setKeyHint:(NSString *)keyHint
{
    _keyHint = [keyHint copy];
    [self setTitle:_titleText ?: self.title symbol:_symbolName];
}

- (void)setTitle:(NSString *)title symbol:(NSString *)symbol
{
    _titleText = [title copy] ?: @"";
    _symbolName = [symbol copy];

    NSMutableAttributedString *s = [[NSMutableAttributedString alloc] init];
    NSColor *fg = self.tinted ? [NSColor whiteColor] : [NSColor labelColor];
    [s appendAttributedString:[[NSAttributedString alloc] initWithString:_titleText attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: fg,
    }]];
    if (self.keyHint.length) {
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:@"  " attributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:11],
        }]];
        NSImage *cap = Z7KeyCapImage(self.keyHint, self.tinted);
        NSTextAttachment *att = [[NSTextAttachment alloc] init];
        att.image = cap;
        // 键帽比文字高，需要往下压一点才能与基线对齐；不调会「浮」在半空。
        [att setBounds:NSMakeRect(0, -2.0, cap.size.width, cap.size.height)];
        [s appendAttributedString:[NSAttributedString attributedStringWithAttachment:att]];
    }
    self.attributedTitle = s;

    NSImage *img = Z7Symbol(symbol, 11.5, NSFontWeightSemibold);
    self.image = img;
    self.imagePosition = img ? NSImageLeading : NSNoImage;
    if (img && !self.tinted) self.contentTintColor = [NSColor secondaryLabelColor];
    else if (img) self.contentTintColor = [NSColor whiteColor];

    [self invalidateIntrinsicContentSize];
    [self updateColors];
}

- (void)updateColors
{
    if (!self.wantsLayer) return;
    if (self.flat) {
        // 扁平模式：底由外层容器画，这里只在悬停时给一层几乎看不见的反馈。
        NSColor *hover = [[NSColor labelColor] colorWithAlphaComponent:0.055];
        self.layer.backgroundColor = (_hover && self.enabled) ? hover.CGColor
                                                             : [NSColor clearColor].CGColor;
        self.layer.borderWidth = 0;
        self.contentTintColor = [NSColor secondaryLabelColor];
        return;
    }
    if (self.tinted) {
        self.layer.backgroundColor = Z7Accent().CGColor;
        self.layer.borderWidth = 0;
    } else {
        NSColor *base = _hover ? Z7RowHover() : Z7ChromeTint();
        self.layer.backgroundColor = base.CGColor;
        self.layer.borderWidth = 0.5;
        self.layer.borderColor = Z7LineColor().CGColor;
    }
    self.contentTintColor = self.tinted ? [NSColor whiteColor] : [NSColor secondaryLabelColor];
    if (self.tinted) {
        // 紫底按钮的图标必须是白的，否则模板图会被当成「强调色」再染一次。
        self.image = self.image;   // 触发重新取模板色
    }
}

- (void)setFlat:(BOOL)flat
{
    _flat = flat;
    self.layer.cornerRadius = flat ? 8.0 : 14.0;
    [self updateColors];
    [self invalidateIntrinsicContentSize];
}

- (NSSize)intrinsicContentSize
{
    // 不能直接用 super 的尺寸：bordered = NO 时 NSButton 给出的宽度只按 title 估，
    // 带上图标与键位提示后会把「空格」这类提示挤掉半个字（实测就是被裁掉）。
    CGFloat w = ceil(self.attributedTitle.size.width);
    if (self.image) w += ceil(self.image.size.width) + 6.0;
    // 扁平按钮并排放在同一个胶囊条里，左右留白要小一些，否则两段之间出现
    // 一条比胶囊本身还宽的缝。
    return NSMakeSize(w + (self.flat ? 16.0 : 24.0), self.flat ? 26.0 : 28.0);
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if (_area) [self removeTrackingArea:_area];
    _area = [[NSTrackingArea alloc] initWithRect:self.bounds
                                         options:(NSTrackingMouseEnteredAndExited |
                                                  NSTrackingActiveInKeyWindow |
                                                  NSTrackingInVisibleRect)
                                           owner:self userInfo:nil];
    [self addTrackingArea:_area];
}

- (void)mouseEntered:(NSEvent *)e { _hover = YES; [self updateColors]; }
- (void)mouseExited:(NSEvent *)e  { _hover = NO;  [self updateColors]; }

- (void)setEnabled:(BOOL)enabled
{
    [super setEnabled:enabled];
    self.alphaValue = enabled ? 1.0 : 0.45;
}

@end

#pragma mark - 圆形图标按钮

@implementation Z7CircleButton {
    NSTrackingArea *_area;
    BOOL _hover;
}

+ (instancetype)circle:(NSString *)symbol
{
    Z7CircleButton *b = [[self alloc] initWithFrame:NSMakeRect(0, 0, 26, 26)];
    b.bordered = NO;
    b.buttonType = NSButtonTypeMomentaryChange;
    b.wantsLayer = YES;
    b.layer.cornerRadius = 13.0;
    b.image = Z7Symbol(symbol, 11.5, NSFontWeightMedium);
    b.imageScaling = NSImageScaleProportionallyDown;
    b.contentTintColor = [NSColor secondaryLabelColor];
    b.toolTip = nil;
    return b;
}

- (BOOL)isFlipped { return YES; }
// 34 而不是 26：ArcZip Mini 底部那三个圆钮的直径约 34pt，26 会让它们看起来
// 像「缩在角落的小图标」，与右侧 34pt 高的胶囊条不成比例。
- (NSSize)intrinsicContentSize { return NSMakeSize(34, 34); }

- (BOOL)isOpaque { return NO; }

- (void)syncDiscLayer
{
    // 白色圆片：ArcZip 底部那三个钮是「浮在毛玻璃上的圆按钮」，只画图标会让
    // 它们看起来像三个悬空的符号，按不按得动都不确定。
    //
    // 两个坑都实测过，缺一不可：
    //
    // 1) **圆片的颜色必须落在 layer 上，不能只在 drawRect 里填。**
    //    Mini 是毛玻璃面板，视图处在 vibrant 外观里，drawRect 里 `[color setFill]`
    //    填出来的颜色会被这层外观的调色板改写：把 fill 临时换成 redColor，
    //    截图上量到的是 #D2D2D2 的灰；换回白色则直接变成 #E1E1E1——与面板
    //    底色一模一样，三个圆钮就此消失。肉眼只会觉得「好像没画」。
    //
    // 2) **但只改 layer 还不够：动态色的 CGColor 仍会按当前外观解析。**
    //    同一句 `Z7CardFill().CGColor`，在 init 里（还没进窗口、外观是 Aqua）
    //    得到纯白，在 drawRect 里（外观是 VibrantLight）却得到 #E1E1E1。
    //    所以这里把按钮的外观钉成 Aqua / DarkAqua 二选一，退出 vibrant 语境，
    //    让白色就是白色。钉的是「明暗」，不是「亮暗风格」——深色模式照旧跟随。
    //
    // 现象层面的验证：截图取色，钉之前圆钮中心是 #E1E1E1（=面板），
    // 钉之后是 #FFFFFF。中间试过先用 greenColor 确认绘制路径本身是通的。
    const BOOL wants = self.showsDisc || self.on || _hover;

    Z7PinPlainAppearance(self);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.cornerRadius = NSHeight(self.bounds) / 2.0;

    if (!wants) {
        self.layer.backgroundColor = NULL;
        self.layer.borderWidth = 0.0;
        [CATransaction commit];
        return;
    }

    NSColor *fill = nil;
    if (self.on) {
        fill = [Z7Accent() colorWithAlphaComponent:0.16];
    } else if (self.showsDisc) {
        fill = Z7CardFill();
        if (_hover) {
            fill = [fill blendedColorWithFraction:0.06 ofColor:[NSColor labelColor]];
        }
    } else {
        fill = Z7RowHover();
    }
    self.layer.backgroundColor = fill.CGColor;

    if (self.on) {
        self.layer.borderWidth = 0.0;
    } else {
        self.layer.borderWidth = 0.5;
        self.layer.borderColor = [[NSColor labelColor] colorWithAlphaComponent:0.10].CGColor;
    }
    [CATransaction commit];
}

- (void)drawRect:(NSRect)dirtyRect
{
    [self syncDiscLayer];
    [super drawRect:dirtyRect];
}

- (void)layout
{
    [super layout];
    [self syncDiscLayer];
}

- (void)setShowsDisc:(BOOL)showsDisc
{
    _showsDisc = showsDisc;
    [self syncDiscLayer];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self syncDiscLayer];
}

- (void)setOn:(BOOL)on
{
    _on = on;
    self.contentTintColor = on ? Z7Accent() : [NSColor secondaryLabelColor];
    [self syncDiscLayer];
    [self setNeedsDisplay:YES];
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if (_area) [self removeTrackingArea:_area];
    _area = [[NSTrackingArea alloc] initWithRect:self.bounds
                                         options:(NSTrackingMouseEnteredAndExited |
                                                  NSTrackingActiveInKeyWindow |
                                                  NSTrackingInVisibleRect)
                                           owner:self userInfo:nil];
    [self addTrackingArea:_area];
}

- (void)mouseEntered:(NSEvent *)e { _hover = YES; [self setNeedsDisplay:YES]; }
- (void)mouseExited:(NSEvent *)e  { _hover = NO;  [self setNeedsDisplay:YES]; }

@end

#pragma mark - 悬浮动作条

@implementation Z7FloatingBar

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 17.0;
        // 先钉外观再取色：胶囊条与圆片是同一种白，取色语境必须一致。
        Z7PinPlainAppearance(self);
        self.layer.backgroundColor = Z7CardFill().CGColor;
        self.layer.borderWidth = 0.5;
        self.layer.borderColor = Z7LineColor().CGColor;
        self.layer.shadowColor = [NSColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.10;
        self.layer.shadowRadius = 8;
        self.layer.shadowOffset = NSMakeSize(0, -2);

        _stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
        _stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        _stack.alignment = NSLayoutAttributeCenterY;
        // 间距 0：Mini 底部这个胶囊里是「预览 | 全部解压」两段，中间用一条
        // 细分隔线而不是空白隔开。留 8pt 会让它看起来像两个挨着的按钮。
        _stack.spacing = 0;
        _stack.edgeInsets = NSEdgeInsetsMake(3, 5, 3, 5);
        _stack.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_stack];
        [NSLayoutConstraint activateConstraints:@[
            [_stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [_stack.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        ]];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    // layer 上存的是**解析后**的 CGColor，动态色不会自己跟着外观变。
    // 不在这里重设，切到深色后胶囊条还是一片白 —— 而且是那种很刺眼的白。
    Z7PinPlainAppearance(self);
    self.layer.backgroundColor = Z7CardFill().CGColor;
    self.layer.borderColor = Z7LineColor().CGColor;
}

- (void)layout
{
    [super layout];
    // 胶囊的圆角必须等于高度的一半；写死 17 在内容变高（多一行键位提示）时
    // 会变成圆角矩形，一眼就能看出「不是胶囊」。
    self.layer.cornerRadius = NSHeight(self.bounds) / 2.0;
}

- (void)sizeToFitContent
{
    NSSize want = self.stack.fittingSize;
    [self setFrameSize:NSMakeSize(ceil(want.width), ceil(want.height))];
}

@end

#pragma mark - 面包屑

@implementation Z7BreadcrumbBar {
    Z7CircleButton *_back;
    Z7CircleButton *_fwd;
    Z7CircleButton *_up;
    NSView *_crumbBox;          // 右侧浅底长条
    NSMutableArray<NSButton *> *_chips;
    NSMutableArray<NSValue *> *_sepPoints;
    NSRect _barRect;            // 工具条模式下整条的矩形（drawRect: 用）
}

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        _back = [Z7CircleButton circle:@"chevron.left"];
        _back.target = self; _back.action = @selector(doBack:);
        _fwd  = [Z7CircleButton circle:@"chevron.right"];
        _fwd.target = self; _fwd.action = @selector(doForward:);
        _up   = [Z7CircleButton circle:@"arrow.up"];
        _up.target = self; _up.action = @selector(doUp:);
        for (Z7CircleButton *b in @[_back, _fwd, _up]) [self addSubview:b];

        _crumbBox = [[NSView alloc] initWithFrame:NSZeroRect];
        _crumbBox.wantsLayer = YES;
        _crumbBox.layer.cornerRadius = 7.0;
        _crumbBox.layer.backgroundColor = Z7ChromeTint().CGColor;
        [self addSubview:_crumbBox];

        _chips = [NSMutableArray array];
        _sepPoints = [NSMutableArray array];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)doBack:(id)s    { if (self.onBack) self.onBack(); }
- (void)doForward:(id)s { if (self.onForward) self.onForward(); }
- (void)doUp:(id)s      { if (self.onUp) self.onUp(); }

- (void)setShowsToolbarBackground:(BOOL)v
{
    _showsToolbarBackground = v;
    // 整条有底时，路径那块自己就不能再有底——否则是「条里套条」。
    _crumbBox.layer.backgroundColor = v ? [NSColor clearColor].CGColor
                                        : Z7ChromeTint().CGColor;
    [self setNeedsLayout:YES];
    [self setNeedsDisplay:YES];
}

- (void)setHidesForward:(BOOL)v
{
    _hidesForward = v;
    _fwd.hidden = v;
    [self setNeedsLayout:YES];
}

- (void)setAccessoryView:(NSView *)v
{
    if (_accessoryView == v) return;
    [_accessoryView removeFromSuperview];
    _accessoryView = v;
    if (v) [self addSubview:v];
    [self setNeedsLayout:YES];
}

- (void)updateWithCrumbs:(NSArray<NSArray<NSString *> *> *)crumbs
                 canBack:(BOOL)canBack
              canForward:(BOOL)canForward
{
    for (NSButton *b in _chips) [b removeFromSuperview];
    [_chips removeAllObjects];
    [_sepPoints removeAllObjects];

    for (NSArray<NSString *> *pair in crumbs) {
        NSString *title = pair.count > 0 ? pair[0] : @"";
        NSString *path  = pair.count > 1 ? pair[1] : @"";

        NSButton *chip = [NSButton buttonWithTitle:title target:self action:@selector(doPickChip:)];
        chip.bordered = NO;
        chip.identifier = path;
        [_crumbBox addSubview:chip];
        [_chips addObject:chip];
    }
    [self styleChips];

    _back.enabled = canBack;
    _fwd.enabled = canForward;
    _up.enabled = crumbs.count > 1;
    _back.contentTintColor = canBack ? [NSColor secondaryLabelColor]
                                     : [[NSColor secondaryLabelColor] colorWithAlphaComponent:0.35];
    _fwd.contentTintColor = canForward ? [NSColor secondaryLabelColor]
                                       : [[NSColor secondaryLabelColor] colorWithAlphaComponent:0.35];
    _up.contentTintColor = _up.enabled ? [NSColor secondaryLabelColor]
                                       : [[NSColor secondaryLabelColor] colorWithAlphaComponent:0.35];
    [self setNeedsLayout:YES];
}

- (void)doPickChip:(NSButton *)sender
{
    if (self.onPick) self.onPick(sender.identifier ?: @"");
}

/// 路径片段的字号与颜色。工具条模式（Mini）下它是「我在这里」——用主文字色
/// 13pt；独立模式（工作区）下是可点的祖先——次要色 11.5pt。
- (void)styleChips
{
    const BOOL bar = self.showsToolbarBackground;
    NSFont *font = [NSFont systemFontOfSize:(bar ? 13.0 : 11.5)];
    for (NSUInteger i = 0; i < _chips.count; i++) {
        NSButton *chip = _chips[(NSUInteger)i];
        // 路径片段在 ArcZip 里是可点的蓝色链接，前面带一个彩色小图标
        // （归档是文档、目录是文件夹）。全灰的文字看不出「这里能点」。
        const BOOL isRoot = (i == 0);
        chip.font = font;
        chip.image = Z7Symbol(isRoot ? @"doc.fill" : @"folder.fill", bar ? 12.0 : 11.0,
                              NSFontWeightMedium);
        chip.imagePosition = NSImageLeading;
        chip.imageHugsTitle = YES;
        chip.contentTintColor = isRoot ? Z7Accent() : [NSColor systemBlueColor];
        chip.attributedTitle = [[NSAttributedString alloc] initWithString:chip.title ?: @""
                                                             attributes:@{
            NSFontAttributeName: font,
            NSForegroundColorAttributeName: [NSColor linkColor],
        }];
    }
    [self setNeedsLayout:YES];
}

/// 手动排版。理由：面包屑的可见数量取决于可用宽度，而「从左侧丢弃」这个规则
/// 用约束表达不出来（栈视图只会整体溢出或压缩文字，而压缩文字会让当前目录名
/// 看不全，这恰恰是最不该被截断的那一段）。
- (void)layout
{
    [super layout];

    const BOOL bar = self.showsToolbarBackground;
    const CGFloat H = NSHeight(self.bounds);
    const CGFloat barH = bar ? MIN(44.0, MAX(0.0, H - 8.0)) : 0.0;
    _barRect = bar ? NSMakeRect(0, floor((H - barH) / 2.0), NSWidth(self.bounds), barH)
                   : NSZeroRect;

    const CGFloat btnSize = 26.0;
    const CGFloat cy = floor((H - btnSize) / 2.0);
    CGFloat x = bar ? 12.0 : 0.0;
    for (Z7CircleButton *b in @[_back, _fwd, _up]) {
        if (b.hidden) continue;
        b.frame = NSMakeRect(x, cy, btnSize, btnSize);
        x += btnSize + 4.0;
    }
    x += bar ? 8.0 : 4.0;

    // 附加控件先落位，路径区拿剩下的宽度——它与面包屑抢空间时永远是面包屑让路，
    // 因为视图切换是固定尺寸的，而路径可以被截。
    CGFloat right = NSWidth(self.bounds) - (bar ? 10.0 : 0.0);
    if (_accessoryView) {
        NSSize acc = _accessoryView.frame.size;
        if (acc.width < 1.0) acc = _accessoryView.intrinsicContentSize;
        right -= acc.width;
        _accessoryView.frame = NSMakeRect(right, floor((H - acc.height) / 2.0),
                                          acc.width, acc.height);
        right -= 6.0;
    }

    const CGFloat boxH = bar ? 26.0 : 24.0;
    _crumbBox.frame = NSMakeRect(x, floor((H - boxH) / 2.0), MAX(0.0, right - x), boxH);

    const CGFloat padX = bar ? 2.0 : 6.0;
    const CGFloat sepW = bar ? 10.0 : 12.0;
    NSFont *chipFont = [NSFont systemFontOfSize:(bar ? 13.0 : 11.5)];
    NSMutableArray<NSNumber *> *widths = [NSMutableArray array];
    CGFloat total = padX;
    for (NSButton *chip in _chips) {
        CGFloat w = ceil([chip.title sizeWithAttributes:@{NSFontAttributeName: chipFont}].width)
                    + (bar ? 8.0 : 12.0)
                    + (chip.image ? ceil(chip.image.size.width) + 4.0 : 0.0);
        [widths addObject:@(w)];
        total += w + sepW;
    }
    total += padX - sepW;

    // 超出可用宽度：从**最左边**隐藏，直到放得下。根（第一项）不隐藏——
    // 它是「我在哪个压缩包里」的唯一提示，丢了面包屑就只剩一串目录名。
    NSInteger firstVisible = 0;
    const CGFloat avail = NSWidth(_crumbBox.bounds);
    while (total > avail && firstVisible < (NSInteger)_chips.count - 1) {
        total -= [widths[firstVisible] doubleValue] + sepW;
        firstVisible++;
    }

    CGFloat cx = padX;
    for (NSInteger i = firstVisible; i < (NSInteger)_chips.count; i++) {
        NSButton *chip = _chips[i];
        CGFloat w = [widths[i] doubleValue];
        chip.frame = NSMakeRect(cx, floor((boxH - 18) / 2.0), w, 18);
        cx += w;
        if (i < (NSInteger)_chips.count - 1) {
            // 分隔符在**本视图**的坐标里画（chip 是子视图，坐标原点不同），
            // 记下位置后由 drawRect: 统一绘制，省去一排 label 子视图。
            NSPoint p = NSMakePoint(NSMinX(_crumbBox.frame) + cx + 3,
                                    NSMinY(_crumbBox.frame) + boxH / 2.0 - 7);
            [_sepPoints addObject:[NSValue valueWithPoint:p]];
            cx += sepW;
        }
    }
    [self setNeedsDisplay:YES];
}

- (void)drawRect:(NSRect)dirtyRect
{
    [super drawRect:dirtyRect];

    // 整条工具条的底：比窗口底色深一档的圆角条。ArcZip Mini 的那一行就是它，
    // 少了这一层，后退/加号与路径会直接浮在列表上，看起来像漏了背景。
    if (!NSIsEmptyRect(_barRect)) {
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:_barRect
                                                         xRadius:11.0 yRadius:11.0];
        [Z7ChromeTint() setFill];
        [p fill];
    }

    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11],
        NSForegroundColorAttributeName: [NSColor tertiaryLabelColor],
    };
    for (NSValue *v in _sepPoints) {
        [[@"›" stringByAppendingString:@""] drawAtPoint:v.pointValue withAttributes:attrs];
    }
}

@end

#pragma mark - 视图切换

@implementation Z7IconSegmented {
    NSMutableArray<NSView *> *_segViews;
    NSMutableArray<NSImageView *> *_icons;
    NSTrackingArea *_area;
    NSInteger _hoverIndex;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 9.0;
        Z7PinPlainAppearance(self);
        self.layer.backgroundColor = Z7ChromeTint().CGColor;
        _segViews = [NSMutableArray array];
        _icons = [NSMutableArray array];
        _segmentWidth = 30.0;
        _hoverIndex = -1;
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    // 槽底与两段的底色都存在 layer 上（已解析成 CGColor），外观切换时必须重设，
    // 否则深色模式下会留下一块浅色槽。
    Z7PinPlainAppearance(self);
    self.layer.backgroundColor = Z7ChromeTint().CGColor;
    [self refreshAppearance];
}

- (void)setSymbolNames:(NSArray<NSString *> *)names
{
    _symbolNames = [names copy];
    for (NSView *v in _segViews) [v removeFromSuperview];
    [_segViews removeAllObjects];
    [_icons removeAllObjects];

    for (NSString *n in names) {
        NSView *seg = [[NSView alloc] initWithFrame:NSZeroRect];
        seg.wantsLayer = YES;
        seg.layer.cornerRadius = 7.0;
        [self addSubview:seg];
        [_segViews addObject:seg];

        NSImageView *iv = [[NSImageView alloc] initWithFrame:NSZeroRect];
        iv.image = Z7Symbol(n, 13.0, NSFontWeightMedium);
        iv.imageScaling = NSImageScaleProportionallyDown;
        [seg addSubview:iv];
        [_icons addObject:iv];
    }
    [self setNeedsLayout:YES];
    [self invalidateIntrinsicContentSize];
}

- (void)setSelectedIndex:(NSInteger)index
{
    _selectedIndex = index;
    [self refreshAppearance];
}

- (void)refreshAppearance
{
    for (NSInteger i = 0; i < (NSInteger)_segViews.count; i++) {
        const BOOL on = (i == self.selectedIndex);
        NSView *seg = _segViews[(NSUInteger)i];
        NSImageView *iv = _icons[(NSUInteger)i];
        // 选中段紫底白图标；未选中段给一层白底（与工具条的灰底拉开一档），
        // 这样两段是「两个可点的方块」而不是「一个符号旁边一个紫块」。
        if (on) {
            NSColor *accent = Z7Accent();
            seg.layer.backgroundColor = accent.CGColor;
            seg.layer.borderWidth = 0.0;
        } else {
            // 未选中段是**白底**，不是「窗口底色压一点透明度」：后者在毛玻璃
            // 面板上解析出来还是灰的，两段就成了一紫一灰而不是一紫一白。
            seg.layer.backgroundColor = Z7CardFill().CGColor;
            seg.layer.borderWidth = 0.5;
            NSColor *edge = [NSColor labelColor];
            seg.layer.borderColor = [edge colorWithAlphaComponent:0.06].CGColor;
        }
        iv.contentTintColor = on ? [NSColor whiteColor] : [NSColor secondaryLabelColor];
        iv.alphaValue = (on || _hoverIndex == i) ? 1.0 : 0.85;
    }
}

- (NSSize)intrinsicContentSize
{
    CGFloat w = MAX(1, (CGFloat)_segViews.count) * self.segmentWidth + 4.0;
    return NSMakeSize(w, 28.0);
}

- (void)layout
{
    [super layout];
    const CGFloat segH = MAX(0.0, NSHeight(self.bounds) - 6.0);
    for (NSInteger i = 0; i < (NSInteger)_segViews.count; i++) {
        _segViews[(NSUInteger)i].frame =
            NSMakeRect(2.0 + i * self.segmentWidth, 3.0, self.segmentWidth, segH);
        _icons[(NSUInteger)i].frame = NSMakeRect(0, 0, self.segmentWidth, segH);
    }
    [self refreshAppearance];
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if (_area) [self removeTrackingArea:_area];
    _area = [[NSTrackingArea alloc] initWithRect:self.bounds
                                         options:(NSTrackingMouseMoved |
                                                  NSTrackingMouseEnteredAndExited |
                                                  NSTrackingActiveInKeyWindow)
                                           owner:self userInfo:nil];
    [self addTrackingArea:_area];
}

- (void)mouseMoved:(NSEvent *)e
{
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    NSInteger idx = (NSInteger)floor((p.x - 2.0) / self.segmentWidth);
    if (idx < 0 || idx >= (NSInteger)_segViews.count) idx = -1;
    if (idx != _hoverIndex) {
        _hoverIndex = idx;
        [self refreshAppearance];
    }
}

- (void)mouseExited:(NSEvent *)e
{
    if (_hoverIndex != -1) { _hoverIndex = -1; [self refreshAppearance]; }
}

- (void)mouseDown:(NSEvent *)e
{
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    NSInteger idx = (NSInteger)floor((p.x - 2.0) / self.segmentWidth);
    if (idx < 0 || idx >= (NSInteger)_segViews.count) return;
    if (idx == self.selectedIndex) return;
    self.selectedIndex = idx;
    if (self.onChange) self.onChange(idx);
}

@end

#pragma mark - 详情面板

@implementation Z7DetailPane {
    NSImageView *_icon;
    NSView *_iconBox;
    NSTextField *_header;
    NSTextField *_title;
    NSTextField *_kind;
    NSView *_rule;
    NSStackView *_rows;
    NSLayoutConstraint *_iconW;   // 图标/预览图共用的宽高约束，两种模式间只改常量
    NSLayoutConstraint *_iconH;
    BOOL _previewMode;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 12.0;
        self.layer.backgroundColor = Z7PaneTint().CGColor;

        // 面板顶部的小标题（「压缩包详情」/「项目详情」）。没有它时，右侧这一块
        // 从空白开始，用户看不出这是「另一个区域」还是「列表的剩余部分」。
        _header = [NSTextField labelWithString:@"详情"];
        _header.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold];
        _header.textColor = [NSColor secondaryLabelColor];
        _header.translatesAutoresizingMaskIntoConstraints = NO;

        // 图标垫一层淡紫圆角底：ArcZip 的详情面板里那块大图标就是这种
        // 「淡紫卡片 + 白色纸片」的组合，纯白纸片贴在灰白面板上会显得空。
        _iconBox = [[NSView alloc] initWithFrame:NSZeroRect];
        _iconBox.wantsLayer = YES;
        _iconBox.layer.cornerRadius = 12.0;
        NSColor *tint = Z7Accent();
        _iconBox.layer.backgroundColor = [tint colorWithAlphaComponent:0.10].CGColor;
        _iconBox.translatesAutoresizingMaskIntoConstraints = NO;

        _icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _icon.imageScaling = NSImageScaleProportionallyUpOrDown;
        _icon.translatesAutoresizingMaskIntoConstraints = NO;

        _title = [NSTextField wrappingLabelWithString:@""];
        _title.font = [NSFont systemFontOfSize:15.0 weight:NSFontWeightSemibold];
        _title.textColor = [NSColor labelColor];
        _title.alignment = NSTextAlignmentLeft;
        _title.translatesAutoresizingMaskIntoConstraints = NO;

        _kind = [NSTextField labelWithString:@""];
        _kind.font = [NSFont systemFontOfSize:11];
        _kind.textColor = [NSColor secondaryLabelColor];
        _kind.alignment = NSTextAlignmentLeft;
        _kind.translatesAutoresizingMaskIntoConstraints = NO;

        _rule = [[NSView alloc] initWithFrame:NSZeroRect];
        _rule.wantsLayer = YES;
        _rule.layer.backgroundColor = Z7LineColor().CGColor;
        _rule.translatesAutoresizingMaskIntoConstraints = NO;

        _rows = [[NSStackView alloc] initWithFrame:NSZeroRect];
        _rows.orientation = NSUserInterfaceLayoutOrientationVertical;
        _rows.alignment = NSLayoutAttributeLeading;
        _rows.spacing = 9;
        _rows.translatesAutoresizingMaskIntoConstraints = NO;

        for (NSView *v in @[_header, _iconBox, _title, _kind, _rule, _rows]) [self addSubview:v];
        [_iconBox addSubview:_icon];
        [NSLayoutConstraint activateConstraints:@[
            [_header.topAnchor constraintEqualToAnchor:self.topAnchor constant:14],
            [_header.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:14],

            [_iconBox.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_iconBox.topAnchor constraintEqualToAnchor:_header.bottomAnchor constant:12],
            [_iconBox.widthAnchor constraintEqualToConstant:104],
            [_iconBox.heightAnchor constraintEqualToConstant:104],
            [_icon.centerXAnchor constraintEqualToAnchor:_iconBox.centerXAnchor],
            [_icon.centerYAnchor constraintEqualToAnchor:_iconBox.centerYAnchor],
            (_iconW = [_icon.widthAnchor constraintEqualToConstant:76]),
            (_iconH = [_icon.heightAnchor constraintEqualToConstant:76]),

            [_title.topAnchor constraintEqualToAnchor:_iconBox.bottomAnchor constant:12],
            [_title.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12],
            [_title.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],

            [_kind.topAnchor constraintEqualToAnchor:_title.bottomAnchor constant:3],
            [_kind.leadingAnchor constraintEqualToAnchor:_title.leadingAnchor],
            [_kind.trailingAnchor constraintEqualToAnchor:_title.trailingAnchor],

            [_rule.topAnchor constraintEqualToAnchor:_kind.bottomAnchor constant:12],
            [_rule.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:14],
            [_rule.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-14],
            [_rule.heightAnchor constraintEqualToConstant:1],

            [_rows.topAnchor constraintEqualToAnchor:_rule.bottomAnchor constant:12],
            [_rows.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:14],
            [_rows.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-14],
        ]];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)setHeaderText:(NSString *)text
{
    _header.stringValue = text.length ? text : @"详情";
}

- (void)showIcon:(NSImage *)icon
           title:(NSString *)title
            kind:(NSString *)kind
            rows:(NSArray<NSArray<NSString *> *> *)rows
{
    _icon.image = icon;
    _title.stringValue = title ?: @"";
    _kind.stringValue = kind ?: @"";

    for (NSView *v in [_rows.arrangedSubviews copy]) {
        [_rows removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    for (NSArray<NSString *> *pair in rows) {
        NSString *name = pair.count > 0 ? pair[0] : @"";
        NSString *value = pair.count > 1 ? pair[1] : @"";

        NSTextField *l = [NSTextField labelWithString:name];
        l.font = [NSFont systemFontOfSize:11];
        l.textColor = [NSColor secondaryLabelColor];
        l.translatesAutoresizingMaskIntoConstraints = NO;

        NSTextField *r = [NSTextField labelWithString:value];
        r.font = [NSFont systemFontOfSize:11];
        r.textColor = [NSColor labelColor];
        r.alignment = NSTextAlignmentRight;
        r.lineBreakMode = NSLineBreakByTruncatingMiddle;
        r.translatesAutoresizingMaskIntoConstraints = NO;
        [r setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                    forOrientation:NSLayoutConstraintOrientationHorizontal];

        NSView *line = [[NSView alloc] initWithFrame:NSZeroRect];
        [line addSubview:l];
        [line addSubview:r];
        [NSLayoutConstraint activateConstraints:@[
            [l.leadingAnchor constraintEqualToAnchor:line.leadingAnchor],
            [l.topAnchor constraintEqualToAnchor:line.topAnchor],
            [l.bottomAnchor constraintEqualToAnchor:line.bottomAnchor],
            [r.trailingAnchor constraintEqualToAnchor:line.trailingAnchor],
            [r.centerYAnchor constraintEqualToAnchor:l.centerYAnchor],
            [r.leadingAnchor constraintGreaterThanOrEqualToAnchor:l.trailingAnchor constant:8],
        ]];
        [_rows addArrangedSubview:line];
        [line.widthAnchor constraintEqualToAnchor:_rows.widthAnchor].active = YES;
    }
}

- (void)setPreviewImage:(NSImage *)image
{
    _previewMode = image != nil;
    _icon.image = image;
    // 预览模式：图占满图标卡（留 6pt 边距并给圆角）；图标模式回到 76pt 居中。
    _iconW.constant = _previewMode ? 92.0 : 76.0;
    _iconH.constant = _previewMode ? 92.0 : 76.0;
    _iconBox.layer.cornerRadius = _previewMode ? 16.0 : 12.0;
    if (_previewMode) {
        _icon.wantsLayer = YES;
        _icon.layer.cornerRadius = 8.0;
        _icon.layer.masksToBounds = YES;
    } else {
        _icon.layer.cornerRadius = 0.0;
        _icon.layer.masksToBounds = NO;
    }
}

- (NSImage *)previewImage
{
    return _previewMode ? _icon.image : nil;
}

- (void)clear
{
    _previewMode = NO;
    _icon.image = nil;
    _title.stringValue = @"";
    _kind.stringValue = @"";
    for (NSView *v in [_rows.arrangedSubviews copy]) {
        [_rows removeArrangedSubview:v];
        [v removeFromSuperview];
    }
}

@end
