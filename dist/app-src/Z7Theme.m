// Z7Theme.m — 视觉基调与通用组件（说明见 Z7Theme.h）

#import "Z7Theme.h"

const CGFloat Z7MiniWidth        = 440.0;
const CGFloat Z7MiniRowHeight    = 38.0;
const CGFloat Z7MiniHeaderHeight = 58.0;
const CGFloat Z7MiniCrumbHeight  = 34.0;
const CGFloat Z7MiniFooterHeight = 54.0;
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
        c = Z7Dynamic(@"Z7PaneTint",
                      [NSColor colorWithSRGBRed:0.957 green:0.949 blue:0.991 alpha:1.0],
                      [NSColor colorWithSRGBRed:0.165 green:0.145 blue:0.215 alpha:1.0]);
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
        c = Z7Dynamic(@"Z7RowSelection",
                      [NSColor colorWithSRGBRed:0.36 green:0.42 blue:0.95 alpha:0.92],
                      [NSColor colorWithSRGBRed:0.44 green:0.50 blue:1.00 alpha:0.92]);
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
        NSColor *hint = self.tinted ? [[NSColor whiteColor] colorWithAlphaComponent:0.72]
                                    : [NSColor secondaryLabelColor];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:self.keyHint attributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular],
            NSForegroundColorAttributeName: hint,
        }]];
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

- (NSSize)intrinsicContentSize
{
    // 不能直接用 super 的尺寸：bordered = NO 时 NSButton 给出的宽度只按 title 估，
    // 带上图标与键位提示后会把「空格」这类提示挤掉半个字（实测就是被裁掉）。
    CGFloat w = ceil(self.attributedTitle.size.width);
    if (self.image) w += ceil(self.image.size.width) + 6.0;
    return NSMakeSize(w + 24.0, 28.0);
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
- (NSSize)intrinsicContentSize { return NSMakeSize(26, 26); }

- (BOOL)isOpaque { return NO; }

- (void)drawRect:(NSRect)dirtyRect
{
    // 直接画背景：这个尺寸的圆钮用图层反而不如一次 fill 便宜，而且
    // 图层圆角在窗口缩放时会出现「先方后圆」的一帧。
    NSColor *bg = nil;
    if (self.on) bg = [Z7Accent() colorWithAlphaComponent:0.16];
    else if (_hover) bg = Z7RowHover();
    if (bg) {
        [bg setFill];
        [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:13 yRadius:13] fill];
    }
    [super drawRect:dirtyRect];
}

- (void)setOn:(BOOL)on
{
    _on = on;
    self.contentTintColor = on ? Z7Accent() : [NSColor secondaryLabelColor];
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
        self.layer.cornerRadius = 22.0;
        self.layer.backgroundColor = [NSColor.windowBackgroundColor colorWithAlphaComponent:0.86].CGColor;
        self.layer.borderWidth = 0.5;
        self.layer.borderColor = Z7LineColor().CGColor;
        self.layer.shadowColor = [NSColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.10;
        self.layer.shadowRadius = 8;
        self.layer.shadowOffset = NSMakeSize(0, -2);

        _stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
        _stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        _stack.alignment = NSLayoutAttributeCenterY;
        _stack.spacing = 8;
        _stack.edgeInsets = NSEdgeInsetsMake(7, 9, 7, 9);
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
        chip.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
        chip.contentTintColor = [NSColor secondaryLabelColor];
        chip.identifier = path;
        // 用 attributedTitle 才能让颜色跟随深浅色，同时保留 NSButton 的点击行为。
        chip.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:11.5],
            NSForegroundColorAttributeName: [NSColor secondaryLabelColor],
        }];
        [_crumbBox addSubview:chip];
        [_chips addObject:chip];
    }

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

/// 手动排版。理由：面包屑的可见数量取决于可用宽度，而「从左侧丢弃」这个规则
/// 用约束表达不出来（栈视图只会整体溢出或压缩文字，而压缩文字会让当前目录名
/// 看不全，这恰恰是最不该被截断的那一段）。
- (void)layout
{
    [super layout];

    const CGFloat bh = 22.0;
    const CGFloat by = floor((NSHeight(self.bounds) - bh) / 2.0);
    CGFloat x = 0;
    for (Z7CircleButton *b in @[_back, _fwd, _up]) {
        b.frame = NSMakeRect(x, by, 26, 26);
        x += 28;
    }
    x += 4;

    const CGFloat boxH = 24.0;
    _crumbBox.frame = NSMakeRect(x, floor((NSHeight(self.bounds) - boxH) / 2.0),
                                 MAX(0, NSWidth(self.bounds) - x), boxH);

    const CGFloat padX = 6.0;
    const CGFloat sepW = 12.0;
    NSMutableArray<NSNumber *> *widths = [NSMutableArray array];
    CGFloat total = padX;
    for (NSButton *chip in _chips) {
        CGFloat w = ceil([chip.title sizeWithAttributes:@{NSFontAttributeName: chip.font}].width) + 12.0;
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
        if (firstVisible == 1 && _chips.count > 2) {
            // 跳过根之后先保留一个「…」的位置感：把根与省略后的第一项之间的
            // 间隔继续算作一个片段的宽度，避免逐项试算时来回抖动。
        }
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
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11],
        NSForegroundColorAttributeName: [NSColor tertiaryLabelColor],
    };
    for (NSValue *v in _sepPoints) {
        [[@"›" stringByAppendingString:@""] drawAtPoint:v.pointValue withAttributes:attrs];
    }
}

@end

#pragma mark - 详情面板

@implementation Z7DetailPane {
    NSImageView *_icon;
    NSTextField *_title;
    NSTextField *_kind;
    NSView *_rule;
    NSStackView *_rows;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 12.0;
        self.layer.backgroundColor = Z7PaneTint().CGColor;

        _icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _icon.imageScaling = NSImageScaleProportionallyUpOrDown;
        _icon.translatesAutoresizingMaskIntoConstraints = NO;

        _title = [NSTextField wrappingLabelWithString:@""];
        _title.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
        _title.textColor = [NSColor labelColor];
        _title.alignment = NSTextAlignmentCenter;
        _title.translatesAutoresizingMaskIntoConstraints = NO;

        _kind = [NSTextField labelWithString:@""];
        _kind.font = [NSFont systemFontOfSize:11];
        _kind.textColor = [NSColor secondaryLabelColor];
        _kind.alignment = NSTextAlignmentCenter;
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

        for (NSView *v in @[_icon, _title, _kind, _rule, _rows]) [self addSubview:v];
        [NSLayoutConstraint activateConstraints:@[
            [_icon.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_icon.topAnchor constraintEqualToAnchor:self.topAnchor constant:22],
            [_icon.widthAnchor constraintEqualToConstant:84],
            [_icon.heightAnchor constraintEqualToConstant:84],

            [_title.topAnchor constraintEqualToAnchor:_icon.bottomAnchor constant:12],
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

- (void)clear
{
    _icon.image = nil;
    _title.stringValue = @"";
    _kind.stringValue = @"";
    for (NSView *v in [_rows.arrangedSubviews copy]) {
        [_rows removeArrangedSubview:v];
        [v removeFromSuperview];
    }
}

@end
