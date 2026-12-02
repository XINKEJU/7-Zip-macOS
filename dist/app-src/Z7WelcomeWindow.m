// Z7WelcomeWindow.m — 首页
//
// 布局全部用 Auto Layout：这个窗口只有一屏、元素少，约束比手写 frame 可靠；
// 与工作区（纯 frame，见 BUILD.md 坑点 7 的背景）不同——那里是 ScrollView
// 被 AppKit 跳过绘制的老坑，这里没有 ScrollView。
//
// 渐变的画法有个必须提前想清楚的问题：vibrant 外观会改写 drawRect 里填的
// 颜色（BUILD.md 坑点 44）。本视图**不是** vibrant——窗口没有 NSVisualEffectView，
// 内容视图自己画全部背景，drawRect 里的颜色按普通外观解析，不会被调板改写。
// 但仍要深浅两套色值，切外观时 setNeedsDisplay 重画。

#import "Z7WelcomeWindow.h"
#import "Z7Theme.h"

#pragma mark - 渐变配色（截图实测：/tmp/arczip_home.png @2x）

/// 动态色工厂。与 Z7Theme.m 的 Z7Dynamic 同一套写法：SDK 里可用的类方法是
/// `colorWithName:dynamicProvider:`（`colorWithDynamicProvider:` 并不存在），
/// 并在极老系统上兜底返回浅色。
static NSColor *WelcomeDynamic(NSString *name, NSColor *light, NSColor *dark)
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

/// 浅色：底白，左上粉、右中紫两团。
static NSColor *WelcomeBase(void)
{
    return WelcomeDynamic(@"Z7WelcomeBase",
        [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:1.0],
        [NSColor colorWithSRGBRed:0.12 green:0.12 blue:0.13 alpha:1.0]);
}

static NSColor *WelcomePink(void)
{
    return WelcomeDynamic(@"Z7WelcomePink",
        [NSColor colorWithSRGBRed:0.976 green:0.912 blue:0.902 alpha:1.0],  // #F9E9E6
        [NSColor colorWithSRGBRed:0.36 green:0.23 blue:0.21 alpha:1.0]);
}

static NSColor *WelcomeLavender(void)
{
    return WelcomeDynamic(@"Z7WelcomeLavender",
        [NSColor colorWithSRGBRed:0.929 green:0.914 blue:0.988 alpha:1.0],  // #EDE9FC
        [NSColor colorWithSRGBRed:0.21 green:0.18 blue:0.31 alpha:1.0]);
}

#pragma mark - 视图

@interface Z7WelcomeView ()
@property (nonatomic, strong) NSImageView *brandIcon;
@property (nonatomic, strong) NSTextField *wordmark;
@property (nonatomic, strong) Z7CircleButton *gear;
@property (nonatomic, strong) NSTextField *headline;
@property (nonatomic, strong) Z7PillButton *openPill;
@property (nonatomic, strong) Z7PillButton *createPill;
@property (nonatomic, strong) NSStackView *pillRow;
@property (nonatomic, assign) BOOL dragHover;
@property (nonatomic, assign) BOOL didCenter;
@end

@implementation Z7WelcomeView

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        // 图标与字标：顶部居中。实测：图标约 36pt，字标 22pt 粗体，间距 10pt。
        _brandIcon = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _brandIcon.imageScaling = NSImageScaleProportionallyUpOrDown;
        _brandIcon.image = NSApp.applicationIconImage;
        _brandIcon.translatesAutoresizingMaskIntoConstraints = NO;

        _wordmark = [NSTextField labelWithString:@"7-Zip"];
        _wordmark.font = [NSFont systemFontOfSize:22 weight:NSFontWeightBold];
        _wordmark.textColor = [NSColor labelColor];
        _wordmark.translatesAutoresizingMaskIntoConstraints = NO;

        // 齿轮：右上，白圆片 + 细边（Z7CircleButton.showsDisc 与 Mini 底部
        // 那三枚是同一画法——正版首页的齿轮也是一枚浮在渐变上的白圆钮）。
        _gear = [Z7CircleButton circle:@"gearshape"];
        _gear.showsDisc = YES;
        _gear.target = self;
        _gear.action = @selector(settingsClicked:);
        _gear.translatesAutoresizingMaskIntoConstraints = NO;

        // 大标题：实测约 28pt 粗体，位于窗口竖直中线（195/391 ≈ 50%）。
        _headline = [NSTextField labelWithString:@"拖入文件以创建压缩包"];
        _headline.font = [NSFont systemFontOfSize:28 weight:NSFontWeightBold];
        _headline.textColor = [NSColor labelColor];
        _headline.translatesAutoresizingMaskIntoConstraints = NO;

        // 两枚胶囊：白「打开压缩包」（folder 图标）+ 紫「创建压缩包」（plus 图标）。
        // 实测高 44pt，间距约 14pt，整组水平居中、距底约 84pt。
        _openPill = [Z7PillButton pill:@"打开压缩包" symbol:@"folder" key:nil];
        _openPill.target = self;
        _openPill.action = @selector(openClicked:);
        _openPill.font = [NSFont systemFontOfSize:15 weight:NSFontWeightMedium];
        _openPill.translatesAutoresizingMaskIntoConstraints = NO;

        _createPill = [Z7PillButton pill:@"创建压缩包" symbol:@"plus" key:nil];
        _createPill.tinted = YES;
        _createPill.target = self;
        _createPill.action = @selector(createClicked:);
        _createPill.font = [NSFont systemFontOfSize:15 weight:NSFontWeightMedium];
        _createPill.translatesAutoresizingMaskIntoConstraints = NO;

        [self addSubview:_brandIcon];
        [self addSubview:_wordmark];
        [self addSubview:_gear];
        [self addSubview:_headline];

        NSStackView *row = [NSStackView stackViewWithViews:@[_openPill, _createPill]];
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.spacing = 14;
        row.alignment = NSLayoutAttributeCenterY;
        row.translatesAutoresizingMaskIntoConstraints = NO;
        _pillRow = row;
        [self addSubview:row];

        [NSLayoutConstraint activateConstraints:@[
            // 品牌行：图标 + 字标整体水平居中，顶部 18pt。
            [_brandIcon.topAnchor constraintEqualToAnchor:self.topAnchor constant:18],
            [_brandIcon.widthAnchor constraintEqualToConstant:36],
            [_brandIcon.heightAnchor constraintEqualToConstant:36],
            [_brandIcon.centerYAnchor constraintEqualToAnchor:_wordmark.centerYAnchor],
            [_wordmark.leadingAnchor constraintEqualToAnchor:_brandIcon.trailingAnchor constant:10],

            // 齿轮：右上 18pt，36pt。
            [_gear.topAnchor constraintEqualToAnchor:self.topAnchor constant:18],
            [_gear.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-18],
            [_gear.widthAnchor constraintEqualToConstant:36],
            [_gear.heightAnchor constraintEqualToConstant:36],

            // 标题：水平居中，竖直居中（实测 49.9%，取 0 偏移）。
            [_headline.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_headline.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

            // 胶囊行：整组水平居中，距底 84pt。宽度有实测下限——正版的两枚
            // 胶囊比「文字+图标+24pt 内边距」的自然宽度更宽（140/136pt），
            // 太窄会显得抠门。
            [_openPill.heightAnchor constraintEqualToConstant:44],
            [_createPill.heightAnchor constraintEqualToConstant:44],
            [_openPill.widthAnchor constraintGreaterThanOrEqualToConstant:134],
            [_createPill.widthAnchor constraintGreaterThanOrEqualToConstant:134],
            [row.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [row.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-84],
        ]];

        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

- (NSString *)headlineText { return self.headline.stringValue; }

- (void)settingsClicked:(id)sender
{
    if (self.onSettings) self.onSettings(self.gear);
}

- (void)openClicked:(id)sender
{
    if (self.onOpen) self.onOpen();
}

- (void)createClicked:(id)sender
{
    if (self.onCreate) self.onCreate();
}

#pragma mark 渐变背景

- (void)drawRect:(NSRect)dirty
{
    [WelcomeBase() setFill];
    NSRectFill(self.bounds);

    // 两层线性渐变近似正版的「左上粉、右中紫」。不用径向：drawFromCenter
    // 在同圆心双半径下渲染结果与直觉相反（中心透明、外圈实色——实测就是这样，
    // 当时屏幕上出现两个白圆），而 drawInRect:angle: 语义直白、可预期。
    // 视图 isFlipped，角度按翻转坐标系理解：45° = 从左上指向右下。
    NSColor *pink = WelcomePink();
    NSGradient *gp = [[NSGradient alloc] initWithColorsAndLocations:
                      pink, 0.0,
                      pink, 0.15,
                      [pink colorWithAlphaComponent:0.0], 0.55, nil];
    [gp drawInRect:self.bounds angle:45.0];

    NSColor *lav = WelcomeLavender();
    NSGradient *gl = [[NSGradient alloc] initWithColorsAndLocations:
                      lav, 0.0,
                      lav, 0.12,
                      [lav colorWithAlphaComponent:0.0], 0.60, nil];
    [gl drawInRect:self.bounds angle:180.0];

    // 拖放悬停：与工作区 DropView 同一套反馈（强调色淡底 + 圆角描边）。
    if (self.dragHover) {
        NSColor *accent = [NSColor controlAccentColor];
        [[accent colorWithAlphaComponent:0.08] setFill];
        NSRectFillUsingOperation(self.bounds, NSCompositingOperationSourceOver);
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 10, 10)
                                                          xRadius:14 yRadius:14];
        p.lineWidth = 3;
        [[accent colorWithAlphaComponent:0.75] setStroke];
        [p stroke];
    }
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    // 渐变直接画在 drawRect，动态色的解析发生在绘制时——只需重画。
    self.needsDisplay = YES;
}

#pragma mark 拖放

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender
{
    NSArray *urls = [sender.draggingPasteboard readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (!urls.count) return NSDragOperationNone;
    self.dragHover = YES;
    self.needsDisplay = YES;
    return NSDragOperationCopy;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender
{
    return [self draggingEntered:sender];
}

- (void)draggingExited:(id<NSDraggingInfo>)sender
{
    self.dragHover = NO;
    self.needsDisplay = YES;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender
{
    self.dragHover = NO;
    self.needsDisplay = YES;
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSPasteboardItem *it in [sender.draggingPasteboard pasteboardItems]) {
        NSString *s = [it stringForType:NSPasteboardTypeFileURL];
        if (s) {
            NSURL *u = [NSURL URLWithString:s];
            if (u) [urls addObject:u];
        }
    }
    if (urls.count && self.onDropURLs) {
        self.onDropURLs(urls);
        return YES;
    }
    return NO;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }

@end

#pragma mark - 窗口控制器

@interface Z7WelcomeController ()
/// YES = 已经定位过（恢复上次位置或居中），后续 showWindow 不再挪窗。
@property (nonatomic, assign) BOOL didCenter;
/// 类扩展里重声明为 readwrite，init 才能赋值。
@property (nonatomic, strong) Z7WelcomeView *welcomeView;
@end

@implementation Z7WelcomeController

@synthesize welcomeView = _welcomeView;

- (instancetype)init
{
    // 实测 561×391，固定尺寸：首页没有可缩放的内容，可拖边只会让人疑惑
    // 「拉大了能多看到什么」。
    NSRect frame = NSMakeRect(0, 0, 561, 391);
    NSWindow *w = [[NSWindow alloc] initWithContentRect:frame
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                   NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskFullSizeContentView)
          backing:NSBackingStoreBuffered defer:NO];
    self = [super initWithWindow:w];
    if (!self) return nil;
    w.delegate = self;

    w.title = @"7-Zip";
    // 无标题栏观感：标题条透明、标题文字隐藏——红绿灯仍可点（正版同款）。
    w.titleVisibility = NSWindowTitleHidden;
    w.titlebarAppearsTransparent = YES;
    w.backgroundColor = WelcomeBase();
    w.releasedWhenClosed = NO;

    Z7WelcomeView *v = [[Z7WelcomeView alloc] initWithFrame:frame];
    v.wantsLayer = YES;
    __weak typeof(self) weakSelf = self;
    v.onOpen = ^{ if (weakSelf.onOpen) weakSelf.onOpen(); };
    v.onCreate = ^{ if (weakSelf.onCreate) weakSelf.onCreate(); };
    v.onDropURLs = ^(NSArray<NSURL *> *urls) { if (weakSelf.onDropURLs) weakSelf.onDropURLs(urls); };
    v.onSettings = ^(NSView *anchor) { [weakSelf popSettingsFromAnchor:anchor]; };
    self.welcomeView = v;
    w.contentView = v;
    // 记住用户摆的位置。setFrameAutosaveName 赋值时会立即恢复上次保存的框——
    // 恢复成功就不用再 center，因此定位判断放在 showWindow 里查这个属性。
    [w setFrameAutosaveName:@"Z7WelcomeFrame"];
    return self;
}

- (void)popSettingsFromAnchor:(NSView *)anchor
{
    if (self.onGear) { self.onGear(anchor); return; }
    if (!self.settingsMenu) return;
    NSMenu *m = self.settingsMenu();
    if (!m) return;
    [m popUpMenuPositioningItem:nil
                     atLocation:NSMakePoint(NSMidX(anchor.frame), NSMinY(anchor.frame) - 4)
                         inView:anchor.superview];
}

- (void)showWindow:(id)sender
{
    if (!self.didCenter) {
        self.didCenter = YES;
        // frameAutosaveName 在 init 里已恢复过一次；这里再查一遍是兜底：
        // 没有保存框时才居中。
        if (!self.window.frameAutosaveName.length ||
            ![self.window setFrameUsingName:self.window.frameAutosaveName]) {
            [self.window center];
        }
    }
    [super showWindow:sender];
}

#pragma mark NSWindowDelegate

- (void)windowWillClose:(NSNotification *)n
{
    // 只在用户点红绿灯时回调。程序化 orderOut 不会触发 windowWillClose——
    // 这是刻意的：打开归档时收起首页不该被当成「用户要退出」。
    if (self.onWindowClose) self.onWindowClose();
}

@end
