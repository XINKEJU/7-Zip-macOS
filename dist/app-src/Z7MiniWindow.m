// Z7MiniWindow.m — ArcZip Mini 同款的紧凑浮层（说明见 Z7MiniWindow.h）

#import "Z7MiniWindow.h"
#import "SevenZipEngineObjC.h"
#import "Z7Theme.h"
#import "Z7FileKind.h"
#import "Z7Flow.h"
#import "Z7HoverPreview.h"
#import "Z7Install.h"
#import "Z7Keychain.h"
#import "Z7Temp.h"
#import "Z7Geometry.h"
#import <QuickLookUI/QuickLookUI.h>

#pragma mark - 底部按钮布局（接口见 Z7MiniWindow.h）

NSString * const Z7MiniFooterDidChangeNotification = @"Z7MiniFooterDidChange";

NSArray<NSString *> *Z7MiniFooterNormalizeLayout(NSArray<NSString *> *ids)
{
    // 与 Z7SettingsWindow.m 的设置界面共用同一套规则（那里是调用方）：
    // 未知丢弃、重复保留首次、缺口按 canonical 顺序补动作、再补隐藏、截断三槽。
    static NSString * const valid[] = { @"close", @"pin", @"expand", @"none" };
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSString *id_ in ids) {
        BOOL ok = NO;
        for (int i = 0; i < 4; i++) if ([id_ isEqualToString:valid[i]]) ok = YES;
        if (ok && ![seen containsObject:id_] && out.count < 3) {
            [seen addObject:id_];
            [out addObject:id_];
        }
    }
    static NSString * const canon[3] = { @"close", @"pin", @"expand" };
    for (int i = 0; i < 3; i++) {
        if (out.count >= 3) break;
        if (![seen containsObject:canon[i]]) {
            [seen addObject:canon[i]];
            [out addObject:canon[i]];
        }
    }
    while (out.count < 3) [out addObject:@"none"];
    return [out copy];
}

NSArray<NSString *> *Z7MiniFooterLayout(void)
{
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    static NSString * const keys[3] = { @"Z7MiniFooterLeft", @"Z7MiniFooterMiddle", @"Z7MiniFooterRight" };
    NSMutableArray *raw = [NSMutableArray array];
    for (int i = 0; i < 3; i++) [raw addObject:[d stringForKey:keys[i]] ?: @""];
    for (NSString *v in raw) if (!v.length) return @[ @"close", @"pin", @"expand" ];
    return Z7MiniFooterNormalizeLayout(raw);
}

void Z7MiniFooterSetLayout(NSArray<NSString *> *ids)
{
    NSArray *norm = Z7MiniFooterNormalizeLayout(ids);
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    static NSString * const keys[3] = { @"Z7MiniFooterLeft", @"Z7MiniFooterMiddle", @"Z7MiniFooterRight" };
    for (int i = 0; i < 3; i++) [d setObject:norm[i] forKey:keys[i]];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:Z7MiniFooterDidChangeNotification object:nil];
}

#pragma mark - 归档图标

/// 头部那个白色纸片图标：白纸 + 右上折角 + 格式缩写。
///
/// 为什么自绘而不用 SF Symbol：`doc.fill` 在浅色底上几乎看不见（白底白图），
/// 而且 ZIP / 7Z / RAR 长得一模一样。头部图标是「我打开的是什么东西」的第一
/// 眼信息，靠的就是纸片里那三个字母。
static NSImage *Z7ArchiveDocImage(NSString *formatText, NSSize size)
{
    return [NSImage imageWithSize:size flipped:NO drawingHandler:^BOOL(NSRect r) {
        const CGFloat w = NSWidth(r), h = NSHeight(r);
        const CGFloat fold = 13.0;

        NSBezierPath *paper = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 1.0, 1.0)
                                                             xRadius:6.0 yRadius:6.0];
        [[NSColor whiteColor] setFill];
        [paper fill];
        [[[NSColor labelColor] colorWithAlphaComponent:0.12] setStroke];
        paper.lineWidth = 1.0;
        [paper stroke];

        // 右上折角：一个比纸张略深的三角形，让「纸」有厚度。
        NSBezierPath *foldPath = [NSBezierPath bezierPath];
        [foldPath moveToPoint:NSMakePoint(w - 2.0 - fold, h - 2.0)];
        [foldPath lineToPoint:NSMakePoint(w - 2.0, h - 2.0 - fold)];
        [foldPath lineToPoint:NSMakePoint(w - 2.0 - fold, h - 2.0 - fold)];
        [foldPath closePath];
        [[[NSColor labelColor] colorWithAlphaComponent:0.09] setFill];
        [foldPath fill];

        if (formatText.length) {
            NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
            ps.alignment = NSTextAlignmentCenter;
            NSDictionary *attrs = @{
                NSFontAttributeName: [NSFont systemFontOfSize:10.0 weight:NSFontWeightBold],
                NSForegroundColorAttributeName: [[NSColor labelColor] colorWithAlphaComponent:0.42],
                NSParagraphStyleAttributeName: ps,
            };
            NSRect tr = NSMakeRect(0, h * 0.50, w, 14.0);
            [formatText drawInRect:tr withAttributes:attrs];
        }
        return YES;
    }];
}

#pragma mark - 列表项

/// Mini 只需要「名字 / 大小 / 是不是目录 / 引擎索引」，不需要完整节点树。
/// 刻意不复用 main.m 里的 Z7Node：那是给八列表格与排序用的重对象，
/// 一个浮层为它背上一整套列与派生字符串没有意义。
@interface Z7MiniItem : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;
@property (nonatomic) BOOL isDirectory;
@property (nonatomic) uint32_t index;
@property (nonatomic) BOOL hasSize;
@property (nonatomic) unsigned long long size;
@property (nonatomic) Z7FileKind kind;
@end

@implementation Z7MiniItem
@end

#pragma mark - 行 / 单元格

/// 自绘选中态的表格行：圆角高亮（系统默认是整行方角蓝条，与浮层的圆角不协调）。
@interface Z7MiniRowView : NSTableRowView
@property (nonatomic) BOOL hovered;
@end

@implementation Z7MiniRowView {
    NSTrackingArea *_area;
}

- (BOOL)isFlipped { return YES; }

/// 选中与悬停都在这里画。
///
/// 为什么要走 drawBackgroundInRect 而不是只在 drawSelectionInRect 里画：
/// 表格的 selectionHighlightStyle 设成 None 时（本项目就是这么设的，为的是
/// 不要系统那条通栏方角蓝条），AppKit **不会调用** drawSelectionInRect:，
/// 只调 drawBackgroundInRect:。反过来设成 Regular，系统又会先铺一层自己的
/// emphasis 再把我们的圆角叠上去，看起来是两个底。
- (void)drawBackgroundInRect:(NSRect)dirtyRect
{
    if (!self.isSelected && !self.hovered) return;
    NSRect r = NSInsetRect(self.bounds, 8.0, 2.0);
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:8.0 yRadius:8.0];
    [(self.isSelected ? Z7RowSelection() : Z7RowHover()) setFill];
    [p fill];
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

- (void)mouseEntered:(NSEvent *)e { self.hovered = YES; [self setNeedsDisplay:YES]; }
- (void)mouseExited:(NSEvent *)e  { self.hovered = NO;  [self setNeedsDisplay:YES]; }

@end

@interface Z7MiniCellView : NSTableCellView
@property (nonatomic, strong) NSImageView *icon;
@property (nonatomic, strong) NSTextField *nameLabel;
@property (nonatomic, strong) NSTextField *sizeLabel;
@property (nonatomic, strong) NSImageView *disclosure;   // 目录前的 ›
- (void)applySelected:(BOOL)selected;
- (void)applyDirectory:(BOOL)isDirectory;
@end

@implementation Z7MiniCellView {
    BOOL _selected;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        // 目录前的 ›：ArcZip 的行首有这个三角，它承担「这一行点进去还有东西」
        // 的提示。没有它，文件夹与文件只能靠图标区分，而图标在 20pt 下很难分辨。
        _disclosure = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _disclosure.image = Z7Symbol(@"chevron.right", 9.5, NSFontWeightSemibold);
        _disclosure.contentTintColor = [NSColor tertiaryLabelColor];
        _disclosure.imageScaling = NSImageScaleProportionallyDown;
        [self addSubview:_disclosure];

        _icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _icon.imageScaling = NSImageScaleProportionallyDown;
        [self addSubview:_icon];

        _nameLabel = [NSTextField labelWithString:@""];
        _nameLabel.font = [NSFont systemFontOfSize:13.0];
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [self addSubview:_nameLabel];

        _sizeLabel = [NSTextField labelWithString:@""];
        _sizeLabel.font = [NSFont systemFontOfSize:11.5];
        _sizeLabel.alignment = NSTextAlignmentRight;
        _sizeLabel.textColor = [NSColor secondaryLabelColor];
        [self addSubview:_sizeLabel];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)layout
{
    [super layout];
    const CGFloat h = NSHeight(self.bounds);
    _disclosure.frame = NSMakeRect(18, floor((h - 12) / 2.0), 12, 12);
    _icon.frame = NSMakeRect(38, floor((h - 20) / 2.0), 20, 20);
    const CGFloat sizeW = 86;
    _sizeLabel.frame = NSMakeRect(NSWidth(self.bounds) - 16 - sizeW, floor((h - 16) / 2.0),
                                  sizeW, 16);
    _nameLabel.frame = NSMakeRect(66, floor((h - 18) / 2.0),
                                  MAX(0, NSWidth(self.bounds) - 66 - 16 - sizeW - 8), 18);
}

- (void)applyDirectory:(BOOL)isDirectory
{
    _disclosure.hidden = !isDirectory;
}

- (void)applySelected:(BOOL)selected
{
    _selected = selected;
    NSColor *fg = selected ? [NSColor whiteColor] : [NSColor labelColor];
    _nameLabel.textColor = fg;
    _sizeLabel.textColor = selected ? [[NSColor whiteColor] colorWithAlphaComponent:0.85]
                                    : [NSColor secondaryLabelColor];
    _disclosure.contentTintColor = selected ? [[NSColor whiteColor] colorWithAlphaComponent:0.75]
                                            : [NSColor tertiaryLabelColor];
    _icon.contentTintColor = selected ? [NSColor whiteColor] : self.icon.contentTintColor;
}

@end

#pragma mark - 网格单元格

/// 网格格子的底板：只负责画选中底与名称。
///
/// 为什么名称不用 NSTextField：label 在 NSCollectionViewItem 里被复用、被约束、
/// 被 hugging 优先级反复拉扯，实测文字会莫名偏左十几点，而约束看起来完全正常。
/// 一次 drawInRect 反而没有任何不确定性。
@interface Z7MiniGridCellView : Z7FlippedView
@property (nonatomic, copy) NSString *title;
@property (nonatomic, assign) BOOL on;
@end

@implementation Z7MiniGridCellView

- (BOOL)isOpaque { return NO; }

- (void)setTitle:(NSString *)title
{
    _title = [title copy];
    [self setNeedsDisplay:YES];
}

- (void)setOn:(BOOL)on
{
    _on = on;
    [self setNeedsDisplay:YES];
}

- (void)drawRect:(NSRect)dirtyRect
{
    if (self.on) {
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:self.bounds
                                                         xRadius:9.0 yRadius:9.0];
        [Z7Accent() setFill];
        [p fill];
    }
    if (!self.title.length) return;

    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentCenter;
    ps.lineBreakMode = NSLineBreakByTruncatingMiddle;
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11.0],
        NSForegroundColorAttributeName: self.on ? [NSColor whiteColor] : [NSColor labelColor],
        NSParagraphStyleAttributeName: ps,
    };
    [self.title drawInRect:NSMakeRect(4.0, 59.0, NSWidth(self.bounds) - 8.0, 16.0)
            withAttributes:attrs];
}

@end

/// Mini 的网格模式：图标 + 一行名称，选中时圆角底。
///
/// 不复用工作区的 Z7IconItem：那个是 100×104 的固定 frame 布局，塞进 84×88 的
/// 格子里图标会顶到文字上；而 Mini 只需要「大图标 + 一行字」，另写一个更直接。
@interface Z7MiniGridItem : NSCollectionViewItem
@property (nonatomic, strong) NSImageView *icon;
@property (nonatomic, strong) Z7MiniGridCellView *cell;
@end

@implementation Z7MiniGridItem {
    NSString *_captureTitle;
}

/// 显式建视图，不依赖 loadView 的调用时机。
///
/// NSCollectionViewItem 的 view 是懒加载的，而且 `registerClass:` 路径下
/// loadView 什么时候被调用并不确定；实测它不会在我们配置数据之前跑，
/// 于是子视图一直是 nil，赋值静默丢失、网格里只剩一个图标。
/// 这里改成「第一次配置时自己建」，顺序完全可控。
- (void)ensureView
{
    if (_cell) return;
    Z7MiniGridCellView *v = [[Z7MiniGridCellView alloc] initWithFrame:NSMakeRect(0, 0, 92, 96)];
    v.wantsLayer = NO;      // 底与文字都在 drawRect 里画，图层反而会盖住它

    _icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    _icon.imageScaling = NSImageScaleProportionallyDown;
    _icon.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:_icon];
    [NSLayoutConstraint activateConstraints:@[
        [_icon.centerXAnchor constraintEqualToAnchor:v.centerXAnchor],
        [_icon.topAnchor constraintEqualToAnchor:v.topAnchor constant:10.0],
        [_icon.widthAnchor constraintEqualToConstant:44.0],
        [_icon.heightAnchor constraintEqualToConstant:44.0],
    ]];

    _cell = v;
    self.view = v;
}

- (void)viewDidLayout
{
    [super viewDidLayout];
    [self applyLayout];
}

/// 显式排版。不指望 viewDidLayout：collectionView 在某些路径上是先给 frame
/// 再显示，中间不会再走一次控制器生命周期，结果就是图标按 0×0 的 bounds 摆好
/// 就再没人管了。
- (void)applyLayout
{
    [self ensureView];
    _cell.on = self.isSelected;
}



- (void)setSelected:(BOOL)selected
{
    [super setSelected:selected];
    [self refresh];
}

- (void)refresh
{
    [self ensureView];
    // 选中底由 cell 自己画（drawRect），这里只把状态传下去。
    _cell.on = self.isSelected;
    _cell.title = _captureTitle ?: @"";
}

- (void)configureTitle:(NSString *)title image:(NSImage *)img selected:(BOOL)selected
{
    [self ensureView];
    _cell.title = title ?: @"";
    _captureTitle = [title copy];
    _icon.image = img;
    [self refresh];
}

@end

#pragma mark - 浮层本体

/// 无边框窗口默认不接受键盘，按 Return/空格 会没反应。
@interface Z7MiniPanel : NSPanel
@end

@implementation Z7MiniPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

/// 承载键盘事件与外框圆角的根视图。布局全部走显式 frame（见 BUILD.md 坑点 7：
/// NSScrollView 交给约束摆放时会被跳过绘制）。
@interface Z7MiniRootView : NSView <QLPreviewPanelDataSource, QLPreviewPanelDelegate>
@property (nonatomic, copy) void (^onLayout)(void);
@property (nonatomic, copy) BOOL (^onKey)(NSEvent *);
@property (nonatomic, strong) NSURL *previewURL;
@end

@implementation Z7MiniRootView

- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return NO; }

- (void)layout
{
    [super layout];
    if (self.onLayout) self.onLayout();
}

- (void)keyDown:(NSEvent *)e
{
    if (self.onKey && self.onKey(e)) return;
    [super keyDown:e];
}

#pragma mark Quick Look

- (BOOL)acceptsPreviewPanelControl:(QLPreviewPanel *)panel { return YES; }

- (void)beginPreviewPanelControl:(QLPreviewPanel *)panel
{
    panel.dataSource = (id<QLPreviewPanelDataSource>)self;
    panel.delegate = (id<QLPreviewPanelDelegate>)self;
}

- (void)endPreviewPanelControl:(QLPreviewPanel *)panel
{
    panel.dataSource = nil;
    panel.delegate = nil;
}

- (NSInteger)numberOfPreviewItemsInPreviewPanel:(QLPreviewPanel *)panel
{
    return self.previewURL ? 1 : 0;
}

- (id<QLPreviewItem>)previewPanel:(QLPreviewPanel *)panel previewItemAtIndex:(NSInteger)index
{
    return self.previewURL;
}

@end

#pragma mark - 控制器

@interface Z7MiniController () <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate,
                                NSCollectionViewDataSource, NSCollectionViewDelegate,
                                NSFilePromiseProviderDelegate,
                                Z7HoverPreviewPresenting>

@property (nonatomic, readwrite, copy, nullable) NSString *archivePath;

@property (nonatomic, strong) Z7MiniRootView *root;
@property (nonatomic, strong) NSView *header;
@property (nonatomic, strong) NSImageView *archiveIcon;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *subtitleLabel;
@property (nonatomic, strong) NSView *badge;
@property (nonatomic, strong) Z7BreadcrumbBar *crumbs;
@property (nonatomic, strong) Z7IconSegmented *viewSwitch;
@property (nonatomic, assign) NSInteger viewMode;          // 0 网格 / 1 列表
@property (nonatomic, strong) NSScrollView *gridScroll;
@property (nonatomic, strong) NSCollectionView *grid;
@property (nonatomic, strong) Z7FloatingBar *footerBar;    // 底部白色胶囊（预览 | 全部解压）
@property (nonatomic, strong) NSScrollView *scroll;
@property (nonatomic, strong) NSTableView *table;
@property (nonatomic, strong) NSView *footer;
@property (nonatomic, strong) Z7CircleButton *closeBtn;
@property (nonatomic, strong) Z7CircleButton *pinBtn;
@property (nonatomic, strong) Z7CircleButton *expandBtn;
@property (nonatomic, strong) Z7PillButton *flowBtn;
@property (nonatomic, strong) Z7PillButton *previewBtn;
@property (nonatomic, strong) Z7PillButton *extractAllBtn;
@property (nonatomic, strong) NSTextField *toast;

@property (nonatomic, strong) Z7HoverPreviewController *hover;
@property (nonatomic, strong) Z7HoverPreviewPanel *hoverPanel;
@property (nonatomic, strong) NSLock *engineLock;
@property (nonatomic, strong) Z7Archive *hoverArchive;

@end

@implementation Z7MiniController {
    NSString *_password;
    NSArray<Z7MiniItem *> *_items;                       // 当前目录的子项
    NSMutableDictionary<NSString *, NSMutableArray<Z7MiniItem *> *> *_children;
    NSMutableArray<NSString *> *_backStack;
    NSMutableArray<NSString *> *_forwardStack;
    NSString *_browsePath;                              // @"" = 归档根
    NSString *_formatName;
    // 嵌套归档栈：元素 @{@"archive": 外层路径, @"dir": 外层目录}。进包压栈，⬆ 弹栈。
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *_nestedStack;
    // 从嵌套包退回时，reloadArchive 完成后要跳回的目录（一次性）。
    NSString *_pendingRestoreDir;
    NSUInteger _totalItems;
    BOOL _loading;
    NSTimeInterval _toastToken;
}

#pragma mark 构造

- (instancetype)initWithArchivePath:(NSString *)path
{
    // 宽度可拖：ArcZip 的 Mini 就是一个可以拉宽的小窗（它自己记住上次的尺寸）。
    // 固定宽度在长文件名多的归档里几乎没法用——名字全被省略号截掉。
    const CGFloat savedW = [[NSUserDefaults standardUserDefaults]
                            doubleForKey:@"Z7MiniWidthValue"];
    const CGFloat startW = (savedW >= 420.0 && savedW <= 1200.0) ? savedW : Z7MiniWidth;

    Z7MiniPanel *w = [[Z7MiniPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, startW, 300)
                  styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskResizable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    w.contentMinSize = NSMakeSize(420, 180);
    w.opaque = NO;
    w.backgroundColor = [NSColor clearColor];
    w.hasShadow = YES;
    w.movableByWindowBackground = YES;
    w.level = NSNormalWindowLevel;
    w.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary;

    self = [super initWithWindow:w];
    if (!self) return nil;

    // 设置窗口里换了按钮排列：立即重排，不需要关掉重开。
    [[NSNotificationCenter defaultCenter]
        addObserver:self selector:@selector(footerLayoutChanged:)
               name:Z7MiniFooterDidChangeNotification object:nil];

    _archivePath = [path copy];
    _children = [NSMutableDictionary dictionary];
    _backStack = [NSMutableArray array];
    _forwardStack = [NSMutableArray array];
    _nestedStack = [NSMutableArray array];
    _browsePath = @"";
    _viewMode = 1;                 // 默认列表：与视图切换控件初始选中段一致
    _engineLock = [[NSLock alloc] init];
    w.delegate = self;

    [self buildInterface];
    return self;
}

- (void)windowWillClose:(NSNotification *)note
{
    // 浮窗是独立面板，不随本窗口关闭；先收掉，否则它会留在屏幕上指向已关闭的归档。
    [_hover dismiss];
    if (self.onClose) self.onClose(self);
}

- (void)windowDidResignKey:(NSNotification *)note
{
    [_hover dismiss];
}

- (void)windowDidEndLiveResize:(NSNotification *)note
{
    // 只在用户拖完时写盘：拖动过程中每帧保存会把 defaults 写爆。
    [[NSUserDefaults standardUserDefaults] setDouble:NSWidth(self.window.frame)
                                              forKey:@"Z7MiniWidthValue"];
}

- (void)buildInterface
{
    // 背景材质：浮层的通透感来自 vibrancy，而不是把背景涂成半透明色
    // （后者在深色外观下会把下面的内容吃成一片灰）。
    NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
    bg.material = NSVisualEffectMaterialPopover;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.state = NSVisualEffectStateActive;
    bg.wantsLayer = YES;
    bg.layer.cornerRadius = 20.0;
    bg.layer.masksToBounds = YES;
    self.window.contentView = bg;

    _root = [[Z7MiniRootView alloc] initWithFrame:bg.bounds];
    _root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    __weak Z7MiniController *weakSelf = self;
    _root.onLayout = ^{ [weakSelf layoutMini]; };
    _root.onKey = ^BOOL(NSEvent *e) { return [weakSelf handleKey:e]; };
    [bg addSubview:_root];

    // 头部
    _header = [[Z7FlippedView alloc] initWithFrame:NSZeroRect];
    [_root addSubview:_header];

    _archiveIcon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    _archiveIcon.image = Z7ArchiveDocImage(@"", NSMakeSize(38, 44));
    _archiveIcon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [_header addSubview:_archiveIcon];

    _titleLabel = [NSTextField labelWithString:@""];
    _titleLabel.font = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [_header addSubview:_titleLabel];

    _subtitleLabel = [NSTextField labelWithString:@"正在读取…"];
    _subtitleLabel.font = [NSFont systemFontOfSize:11.5];
    _subtitleLabel.textColor = [NSColor secondaryLabelColor];
    [_header addSubview:_subtitleLabel];

    _badge = [self buildBadge];
    [_header addSubview:_badge];

    // 工具条：整条圆角底 + 后退 / 上一级 + 路径 + 右端视图切换。
    // 前进按钮在小窗里没有——它的导航只有「回上一层」和「后退」，
    // 留一个永远灰着的前进箭头只会让人以为坏了（ArcZip 同样不显示它）。
    _crumbs = [[Z7BreadcrumbBar alloc] initWithFrame:NSZeroRect];
    _crumbs.showsToolbarBackground = YES;
    _crumbs.hidesForward = YES;
    _crumbs.onBack = ^{ [weakSelf goBack]; };
    _crumbs.onForward = ^{ [weakSelf goForward]; };
    _crumbs.onUp = ^{ [weakSelf goUp]; };
    _crumbs.onPick = ^(NSString *p) { [weakSelf enterDirectory:p]; };

    _viewSwitch = [[Z7IconSegmented alloc] initWithFrame:NSZeroRect];
    _viewSwitch.symbolNames = @[@"square.grid.2x2", @"list.bullet"];
    _viewSwitch.selectedIndex = 1;
    _viewSwitch.toolTip = @"网格 / 列表";
    _viewSwitch.onChange = ^(NSInteger idx) { [weakSelf switchViewMode:idx]; };
    _crumbs.accessoryView = _viewSwitch;
    [_root addSubview:_crumbs];

    // 列表
    _table = [[NSTableView alloc] initWithFrame:NSZeroRect];
    _table.headerView = nil;
    _table.rowHeight = Z7MiniRowHeight;
    _table.intercellSpacing = NSMakeSize(0, 0);
    _table.backgroundColor = [NSColor clearColor];
    // None + 在 rowView 的 drawBackgroundInRect: 里自绘（见 Z7MiniRowView 的说明）。
    // 用 Regular 会让系统先铺一条通栏方角蓝条，与浮层的圆角完全冲突。
    _table.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    _table.style = NSTableViewStylePlain;
    _table.allowsEmptySelection = YES;
    _table.allowsMultipleSelection = YES;
    _table.dataSource = self;
    _table.delegate = self;
    _table.target = self;
    _table.doubleAction = @selector(tableDoubleClicked:);
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"main"];
    col.resizingMask = NSTableColumnAutoresizingMask;
    [_table addTableColumn:col];
    [_table setDraggingSourceOperationMask:NSDragOperationCopy forLocal:NO];

    _scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _scroll.drawsBackground = NO;
    _scroll.hasVerticalScroller = YES;
    _scroll.hasHorizontalScroller = NO;
    _scroll.autohidesScrollers = YES;
    _scroll.documentView = _table;
    [_root addSubview:_scroll];

    // 网格模式：与列表共用同一份 _items，切换视图不重新读归档。
    NSCollectionViewFlowLayout *gridLayout = [[NSCollectionViewFlowLayout alloc] init];
    gridLayout.itemSize = NSMakeSize(92, 96);
    gridLayout.minimumInteritemSpacing = 4;
    gridLayout.minimumLineSpacing = 8;
    gridLayout.sectionInset = NSEdgeInsetsMake(12, 12, 12, 12);

    _grid = [[NSCollectionView alloc] initWithFrame:NSZeroRect];
    _grid.collectionViewLayout = gridLayout;
    _grid.dataSource = self;
    _grid.delegate = self;
    _grid.selectable = YES;
    _grid.allowsMultipleSelection = YES;
    _grid.backgroundColors = @[[NSColor clearColor]];
    [_grid registerClass:[Z7MiniGridItem class] forItemWithIdentifier:@"gi"];

    _gridScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _gridScroll.drawsBackground = NO;
    _gridScroll.hasVerticalScroller = YES;
    _gridScroll.autohidesScrollers = YES;
    _gridScroll.documentView = _grid;
    _gridScroll.hidden = YES;
    [_root addSubview:_gridScroll];

    NSClickGestureRecognizer *gridDouble =
        [[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(gridDoubleClick:)];
    gridDouble.numberOfClicksRequired = 2;
    [_grid addGestureRecognizer:gridDouble];

    // 底部
    _footer = [[Z7FlippedView alloc] initWithFrame:NSZeroRect];
    [_root addSubview:_footer];

    _closeBtn = [Z7CircleButton circle:@"xmark"];
    _closeBtn.target = self; _closeBtn.action = @selector(doClose:);
    _closeBtn.toolTip = @"关闭";
    _closeBtn.showsDisc = YES;
    [_footer addSubview:_closeBtn];

    _pinBtn = [Z7CircleButton circle:@"pin"];
    _pinBtn.target = self; _pinBtn.action = @selector(togglePin:);
    _pinBtn.toolTip = @"置顶";
    _pinBtn.showsDisc = YES;
    [_footer addSubview:_pinBtn];

    _expandBtn = [Z7CircleButton circle:@"arrow.up.left.and.arrow.down.right"];
    _expandBtn.target = self; _expandBtn.action = @selector(doExpand:);
    _expandBtn.toolTip = @"打开完整工作区";
    _expandBtn.showsDisc = YES;
    [_footer addSubview:_expandBtn];

    _flowBtn = [Z7PillButton pill:@"解压" symbol:@"bolt.fill" key:nil];
    _flowBtn.tinted = YES;
    _flowBtn.target = self; _flowBtn.action = @selector(doFlow:);
    _flowBtn.hidden = YES;
    [_footer addSubview:_flowBtn];

    _previewBtn = [Z7PillButton pill:@"预览" symbol:@"eye" key:@"空格"];
    _previewBtn.flat = YES;
    _previewBtn.target = self; _previewBtn.action = @selector(doPreview:);

    _extractAllBtn = [Z7PillButton pill:@"全部解压" symbol:@"arrow.down.to.line" key:@"⏎"];
    _extractAllBtn.flat = YES;
    _extractAllBtn.target = self; _extractAllBtn.action = @selector(doExtractAll:);

    // 两段并进一个白色胶囊条：ArcZip 的底部右侧是「一个条、两段内容」，
    // 不是两个相邻的按钮。中间那条竖线就是分隔符。
    _footerBar = [[Z7FloatingBar alloc] initWithFrame:NSZeroRect];
    [_footerBar.stack addArrangedSubview:_previewBtn];
    NSView *sep = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 1, 16)];
    sep.wantsLayer = YES;
    sep.layer.backgroundColor = Z7LineColor().CGColor;
    sep.translatesAutoresizingMaskIntoConstraints = NO;
    [sep.widthAnchor constraintEqualToConstant:1].active = YES;
    [sep.heightAnchor constraintEqualToConstant:16].active = YES;
    [_footerBar.stack addArrangedSubview:sep];
    [_footerBar.stack addArrangedSubview:_extractAllBtn];
    [_footer addSubview:_footerBar];

    _toast = [NSTextField labelWithString:@""];
    _toast.font = [NSFont systemFontOfSize:11];
    _toast.textColor = [NSColor secondaryLabelColor];
    _toast.wantsLayer = YES;
    _toast.layer.backgroundColor =
        [[NSColor windowBackgroundColor] colorWithAlphaComponent:0.9].CGColor;
    _toast.layer.cornerRadius = 9;
    _toast.alignment = NSTextAlignmentCenter;
    _toast.alphaValue = 0;
    [_root addSubview:_toast];

    // 悬浮预览：与工作区共用同一套调度与浮窗
    _hoverPanel = [[Z7HoverPreviewPanel alloc] init];
    _hover = [[Z7HoverPreviewController alloc] initWithPresenter:self
                                                        provider:^NSData *(uint32_t index,
                                                                          NSUInteger maxBytes,
                                                                          BOOL *tooLarge) {
        Z7MiniController *me = weakSelf;
        return me ? [me hoverDataForIndex:index maxBytes:maxBytes tooLarge:tooLarge] : nil;
    }];

    [self updateChrome];
}

/// 右上角的品牌徽标：紫色圆角方块 + 「7-Zip / Mini」两行字。
- (NSView *)buildBadge
{
    NSView *box = [[Z7FlippedView alloc] initWithFrame:NSZeroRect];
    const CGFloat h = 26;
    NSView *glyph = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 22, 22)];
    glyph.wantsLayer = YES;
    glyph.layer.cornerRadius = 6;
    glyph.layer.backgroundColor = Z7Accent().CGColor;

    NSTextField *g = [NSTextField labelWithString:@"7"];
    g.font = [NSFont systemFontOfSize:13 weight:NSFontWeightBold];
    g.textColor = [NSColor whiteColor];
    g.alignment = NSTextAlignmentCenter;
    g.frame = NSMakeRect(0, 3, 22, 16);
    [glyph addSubview:g];
    [box addSubview:glyph];

    NSTextField *name = [NSTextField labelWithString:@"7-Zip"];
    name.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold];
    name.frame = NSMakeRect(28, 1, 44, 14);
    [box addSubview:name];

    NSTextField *mini = [NSTextField labelWithString:@"Mini"];
    mini.font = [NSFont systemFontOfSize:9.5];
    mini.textColor = [NSColor secondaryLabelColor];
    mini.frame = NSMakeRect(28, 14, 44, 12);
    [box addSubview:mini];

    box.frame = NSMakeRect(0, 0, 72, h);
    return box;
}

#pragma mark 打开归档

- (void)presentNearPointer
{
    NSPoint p = [NSEvent mouseLocation];
    NSScreen *screen = nil;
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(p, s.frame)) { screen = s; break; }
    }
    if (!screen) screen = [NSScreen mainScreen];

    NSRect f = Z7WindowFrameNearPoint(self.window.frame.size, p, screen.visibleFrame);
    [self.window setFrame:f display:NO];
    [self showWindow:nil];
    // 浮层必须能直接接收按键（Return 全解压），所以这里要真的成为 key window。
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self.window makeFirstResponder:self.table];
}

- (void)reloadArchive
{
    if (!self.archivePath.length) return;
    _loading = YES;
    _subtitleLabel.stringValue = @"正在读取…";

    NSString *path = self.archivePath;
    NSString *pw = _password.length ? _password : Z7KeychainLoadPassword(path);
    __weak Z7MiniController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        Z7Archive *a = [Z7Archive openPath:path password:pw callback:nil error:&err];
        NSArray<Z7Item *> *all = a ? [a allItems] : nil;
        NSString *fmt = a.formatName;

        dispatch_async(dispatch_get_main_queue(), ^{
            Z7MiniController *me = weakSelf;
            if (!me) return;
            me->_loading = NO;
            if (!a || !all) {
                NSString *msg = err.localizedDescription ?: @"无法打开归档";
                me->_subtitleLabel.stringValue = msg;
                me->_items = @[];
                [me reloadListViews];
                [me resizeToFitContent];
                // 需要密码：先试钥匙串，再问用户，最多两次——不要无限弹窗。
                BOOL needsPW = [msg containsString:@"需要正确密码"] || [msg containsString:@"密码错误"];
                if (needsPW && me->_password.length == 0) {
                    if (pw.length) {   // 钥匙串里的密码被拒，清掉再来一次
                        Z7KeychainForgetPassword(path);
                        [me askForPasswordWithMessage:msg];
                    } else {
                        [me askForPasswordWithMessage:msg];
                    }
                }
                return;
            }

            me->_formatName = fmt;
            me->_totalItems = all.count;
            [me rebuildChildrenFromItems:all];
            // 从嵌套包退回时跳回外层目录；正常装载进根。
            NSString *restore = me->_pendingRestoreDir;
            me->_pendingRestoreDir = nil;
            [me enterDirectory:restore ?: @"" resetHistory:YES];
            [me updateChrome];
            [me showToast:@"文件列表已就绪"];
        });
    });
}

- (void)askForPasswordWithMessage:(NSString *)message
{
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"这个归档需要密码";
    a.informativeText = message.length ? message : @"请输入密码。";
    [a addButtonWithTitle:@"打开"];
    [a addButtonWithTitle:@"取消"];

    NSSecureTextField *field = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 240, 24)];
    field.placeholderString = @"密码";
    a.accessoryView = field;
    a.window.initialFirstResponder = field;

    if ([a runModal] != NSAlertFirstButtonReturn) return;
    NSString *pw = field.stringValue;
    if (!pw.length) return;
    _password = [pw copy];
    Z7KeychainStorePassword(self.archivePath, pw);
    [self reloadArchive];
}

/// 一次遍历建出「目录 -> 子项」索引。Mini 的每次进出目录都重新扫全量条目
/// 在十万条目下会明显卡顿，而这份索引与目录无关，建一次就够。
- (void)rebuildChildrenFromItems:(NSArray<Z7Item *> *)items
{
    [_children removeAllObjects];
    [_children setObject:[NSMutableArray array] forKey:@""];

    NSMutableSet<NSString *> *knownDirs = [NSMutableSet setWithObject:@""];

    for (Z7Item *it in items) {
        NSString *parent = it.parentPath ?: @"";
        NSString *path = it.path ?: @"";
        if (it.isDirectory) [knownDirs addObject:path];

        Z7MiniItem *node = [[Z7MiniItem alloc] init];
        node.name = it.name ?: path.lastPathComponent;
        node.path = path;
        node.isDirectory = it.isDirectory;
        node.index = it.index;
        node.hasSize = it.hasSize;
        node.size = it.size;
        node.kind = Z7FileKindForName(node.name);   // .app 是目录，必须按名字判定

        NSMutableArray *bucket = _children[parent];
        if (!bucket) { bucket = [NSMutableArray array]; _children[parent] = bucket; }
        [bucket addObject:node];
    }

    // 有些归档不显式存目录条目。缺祖先目录时补一个合成节点，否则那些文件
    // 会「谁都找不到」——它们挂在一条不存在的路径下面。
    for (NSString *dir in [knownDirs copy]) {
        NSString *p = dir;
        while (p.length) {
            NSString *parent = p.stringByDeletingLastPathComponent;
            {
                BOOL exists = NO;
                for (Z7MiniItem *n in _children[parent]) {
                    if ([n.path isEqualToString:p]) { exists = YES; break; }
                }
                if (!exists) {
                    Z7MiniItem *d = [[Z7MiniItem alloc] init];
                    d.name = p.lastPathComponent;
                    d.path = p;
                    d.isDirectory = YES;
                    d.index = UINT32_MAX;
                    NSMutableArray *bucket = _children[parent];
                    if (!bucket) { bucket = [NSMutableArray array]; _children[parent] = bucket; }
                    [bucket addObject:d];
                }
            }
            p = parent;
        }
    }

    for (NSString *key in _children) {
        [_children[key] sortUsingComparator:^NSComparisonResult(Z7MiniItem *a, Z7MiniItem *b) {
            if (a.isDirectory != b.isDirectory) return a.isDirectory ? NSOrderedAscending
                                                                     : NSOrderedDescending;
            return [a.name localizedStandardCompare:b.name];
        }];
    }
}

#pragma mark 导航

- (void)enterDirectory:(NSString *)path
{
    [self enterDirectory:path resetHistory:NO];
}

- (void)enterDirectory:(NSString *)path resetHistory:(BOOL)reset
{
    NSString *target = path ?: @"";
    if (!reset && ![_browsePath isEqualToString:target]) {
        [_backStack addObject:_browsePath];
        [_forwardStack removeAllObjects];
    } else if (reset) {
        [_backStack removeAllObjects];
        [_forwardStack removeAllObjects];
    }
    _browsePath = [target copy];
    _items = _children[target] ?: @[];
    [self reloadListViews];
    [_table deselectAll:nil];
    [self updateChrome];
    [self resizeToFitContent];

    if (_items.count) [_table scrollRowToVisible:0];
}

- (void)goBack
{
    if (!_backStack.count) return;
    NSString *p = _backStack.lastObject;
    [_backStack removeLastObject];
    [_forwardStack addObject:_browsePath];
    _browsePath = [p copy];
    _items = _children[p] ?: @[];
    [self reloadListViews];
    [self updateChrome];
    [self resizeToFitContent];
}

- (void)goForward
{
    if (!_forwardStack.count) return;
    NSString *p = _forwardStack.lastObject;
    [_forwardStack removeLastObject];
    [_backStack addObject:_browsePath];
    _browsePath = [p copy];
    _items = _children[p] ?: @[];
    [self reloadListViews];
    [self updateChrome];
    [self resizeToFitContent];
}

- (void)goUp
{
    // 在一层嵌套包的根上：⬆ 退回外层归档并恢复当时的目录。
    if ([_browsePath isEqualToString:@""] && _nestedStack.count) {
        NSDictionary<NSString *, NSString *> *s = _nestedStack.lastObject;
        [_nestedStack removeLastObject];
        _archivePath = s[@"archive"];
        _pendingRestoreDir = s[@"dir"] ?: @"";
        [self reloadArchive];
        return;
    }
    NSString *parent = _browsePath.stringByDeletingLastPathComponent;
    if ([_browsePath isEqualToString:@""]) return;
    [self enterDirectory:parent];
}

/// 双击包内归档：解到临时目录，在本浮层里挂为新文档进下一层（外层压栈）。
- (void)enterNestedArchive:(Z7MiniItem *)it
{
    if (!it || it.isDirectory) return;
    NSString *outerPath = self.archivePath;
    NSString *outerDir = _browsePath ?: @"";
    __weak Z7MiniController *weakSelf = self;
    [self extractOne:it displayName:it.name then:^(NSString *path) {
        Z7MiniController *me = weakSelf;
        if (!me) return;
        [me->_nestedStack addObject:@{@"archive": outerPath ?: @"",
                                      @"dir": outerDir ?: @""}];
        me->_archivePath = [path copy]; // path 来自 extractOne 的 then（落盘文件）

        me->_password = nil;   // 内层包的密码是另一回事，先当它没加密
        [me reloadArchive];
    }];
}

#pragma mark 界面刷新

- (void)updateChrome
{
    NSString *name = self.archivePath.lastPathComponent ?: @"归档";
    _titleLabel.stringValue = name;

    NSString *fmt = _formatName.length ? [_formatName uppercaseString] : @"压缩包";
    _subtitleLabel.stringValue = [NSString stringWithFormat:@"%@ 压缩包 · %lu 个项目",
                                  fmt, (unsigned long)_totalItems];

    // 图标纸片上的缩写随格式变（ZIP / 7Z / RAR / DMG / ISO…），与副标题同源。
    // 建视图时格式名还没读到（reloadArchive 是异步的），所以放这里每次刷新。
    NSString *abbr = _formatName.length ? _formatName.uppercaseString : @"ZIP";
    if (abbr.length > 4) abbr = [abbr substringToIndex:4];
    _archiveIcon.image = Z7ArchiveDocImage(abbr, NSMakeSize(38, 44));

    NSArray *crumbs = Z7CrumbsForPath(name, _browsePath);
    [_crumbs updateWithCrumbs:crumbs canBack:_backStack.count > 0
                   canForward:_forwardStack.count > 0];

    Z7FlowActionKind kind = [self currentFlowKind];
    _flowBtn.hidden = (kind == Z7FlowActionNone);
    if (kind != Z7FlowActionNone) {
        [_flowBtn setTitle:Z7FlowActionTitle(kind) symbol:Z7FlowActionSymbol(kind)];
    }
    _extractAllBtn.enabled = _items.count > 0;
    _previewBtn.enabled = _items.count > 0;
    // Flow 胶囊的显隐会改变底部右侧的排布（它插在白胶囊左边），必须立即重排。
    // 少了这一步的症状是：选中一行后按钮确实「显示」了，但 frame 还是 0，
    // 屏幕上什么也看不到——用户会以为 Flow 根本没做。
    [self layoutMini];
}

- (Z7MiniItem *)selectedItem
{
    NSInteger row = _table.selectedRow;
    if (row < 0 || row >= (NSInteger)_items.count) return nil;
    return _items[(NSUInteger)row];
}

- (NSArray<Z7MiniItem *> *)selectedItems
{
    NSMutableArray *out = [NSMutableArray array];
    [_table.selectedRowIndexes enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
        if (idx < self->_items.count) [out addObject:self->_items[idx]];
    }];
    return out;
}

- (Z7FlowActionKind)currentFlowKind
{
    NSArray<Z7MiniItem *> *sel = [self selectedItems];
    if (!sel.count) return Z7FlowActionNone;
    NSMutableArray<Z7FlowItem *> *items = [NSMutableArray array];
    for (Z7MiniItem *n in sel) {
        [items addObject:[Z7FlowItem itemWithName:n.name path:n.path
                                            index:n.index isDirectory:n.isDirectory]];
    }
    return Z7FlowDecide(items);
}

/// 内容变化后按行数收缩/展开窗口。以**顶边**为锚：浮层是贴着光标出现的，
/// 从下往上长会把光标位置的关系弄丢。
- (void)resizeToFitContent
{
    NSWindow *w = self.window;
    CGFloat listH = 0;
    if (_viewMode == 0) {
        // 网格：按可用宽度算列数，再算需要几行。用列表的行高估网格会算出一半的
        // 高度，格子被压扁、名称直接被裁掉（实测就是这个现象）。
        const CGFloat cellW = 92.0 + 4.0;
        NSInteger cols = MAX(1, (NSInteger)((Z7MiniWidth - 24.0) / cellW));
        NSInteger rows = (NSInteger)ceil((double)MAX((NSInteger)1, (NSInteger)_items.count)
                                         / (double)cols);
        listH = 12.0 + rows * (96.0 + 8.0);
    } else {
        NSUInteger rows = MAX((NSUInteger)1, MIN(_items.count, (NSUInteger)9));
        listH = rows * Z7MiniRowHeight;
    }
    // -8：工具条与列表之间是叠着排的（见 layoutMini 的 listTop），这里要一致，
    // 否则窗口比内容高 8pt，底部会留一条空白。
    CGFloat h = Z7MiniHeaderHeight + Z7MiniCrumbHeight - 8 + listH + Z7MiniFooterHeight + 4;
    NSRect f = w.frame;
    if (fabs(NSHeight(f) - h) < 0.5) return;
    f.origin.y += NSHeight(f) - h;
    f.size.height = h;
    [w setFrame:f display:YES];
}

- (void)layoutMini
{
    const CGFloat W = NSWidth(_root.bounds);
    const CGFloat H = NSHeight(_root.bounds);

    // 头部：图标 38×44（纸片比例略高），标题 17pt，副标题 11.5pt。
    _header.frame = NSMakeRect(0, 0, W, Z7MiniHeaderHeight);
    _archiveIcon.frame = NSMakeRect(20, 26, 38, 44);
    _titleLabel.frame = NSMakeRect(72, 28, MAX(0, W - 72 - 112), 22);
    _subtitleLabel.frame = NSMakeRect(72, 52, MAX(0, W - 72 - 112), 16);
    _badge.frame = NSMakeRect(W - 18 - 84, 30, 84, 30);

    // 工具条：整条圆角底，左右各留 12。
    _crumbs.frame = NSMakeRect(12, Z7MiniHeaderHeight - 6, W - 24, Z7MiniCrumbHeight);

    const CGFloat listTop = Z7MiniHeaderHeight + Z7MiniCrumbHeight - 8;
    const CGFloat listH = MAX(0, H - listTop - Z7MiniFooterHeight - 4);
    const NSRect content = NSMakeRect(0, listTop, W, listH);
    _scroll.frame = content;
    _gridScroll.frame = content;
    _table.frame = NSMakeRect(0, 0, W, MAX(listH, _items.count * Z7MiniRowHeight));
    const CGFloat oldGridW = NSWidth(_grid.frame);
    _grid.frame = NSMakeRect(0, 0, NSWidth(content), MAX(listH, _grid.frame.size.height));
    // 宽度变了必须让 flow layout 重算：collectionView 在宽度 0 时首次布局会把
    // 格子压到最小宽度，之后即使 frame 变宽，旧的栏位宽度也不会自动更新——
    // 表现就是网格整体偏左、右边留一大片空白。
    if (fabs(oldGridW - NSWidth(content)) > 0.5) {
        [_grid.collectionViewLayout invalidateLayout];
    }


    _footer.frame = NSMakeRect(0, H - Z7MiniFooterHeight, W, Z7MiniFooterHeight);
    const CGFloat bs = 34.0;
    const CGFloat fy = floor((Z7MiniFooterHeight - bs) / 2.0) - 2.0;
    // 按钮排列与显隐来自设置窗口（Z7MiniFooterLayout，defaults 持久化）。
    // 没配置过就是出厂顺序 ✕ / 图钉 / 放大，与正版默认一致。
    NSDictionary<NSString *, NSView *> *btnById = @{
        @"close": _closeBtn, @"pin": _pinBtn, @"expand": _expandBtn,
    };
    CGFloat fx = 16.0;
    for (NSString *ident in Z7MiniFooterLayout()) {
        NSView *b = btnById[ident];
        b.hidden = !b;
        if (b) {
            b.frame = NSMakeRect(fx, fy, bs, bs);
            fx += bs + 8.0;
        }
    }

    // 右下：白胶囊贴右边缘，Flow 紫胶囊紧挨在它左边。
    [_footerBar sizeToFitContent];
    NSSize barSize = _footerBar.frame.size;
    CGFloat right = W - 16;
    _footerBar.frame = NSMakeRect(right - barSize.width,
                                  floor((Z7MiniFooterHeight - barSize.height) / 2.0) - 2.0,
                                  barSize.width, barSize.height);
    right -= barSize.width + 8;

    if (!_flowBtn.hidden) {
        NSSize fs = _flowBtn.intrinsicContentSize;
        _flowBtn.frame = NSMakeRect(right - fs.width,
                                    floor((Z7MiniFooterHeight - fs.height) / 2.0) - 2.0,
                                    fs.width, fs.height);
    }

    if (_toast.stringValue.length) {
        CGFloat tw = ceil([_toast.stringValue sizeWithAttributes:
                           @{NSFontAttributeName: _toast.font}].width) + 24;
        _toast.frame = NSMakeRect(W - 14 - tw, H - Z7MiniFooterHeight - 34, tw, 24);
    }
}

- (void)showToast:(NSString *)text
{
    // 浮层只有一两行内容时，底部上方的「吐司」会正好压在那一行上。
    // 这时改为借用副标题（那里本来就是「ZIP 压缩包 · N 个项目」的位置），
    // 既说清了状态，也不遮内容。
    const CGFloat listH = MAX(0, NSHeight(_root.bounds) - Z7MiniHeaderHeight
                                 - Z7MiniCrumbHeight - Z7MiniFooterHeight - 4);
    if (listH < 60 && _subtitleLabel) {
        NSString *original = _subtitleLabel.stringValue;
        _subtitleLabel.stringValue = text ?: @"";
        _toastToken += 1;
        NSTimeInterval token = _toastToken;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (token == self->_toastToken) self->_subtitleLabel.stringValue = original;
        });
        return;
    }

    _toast.stringValue = text ?: @"";
    _toast.alphaValue = 1.0;
    [self layoutMini];
    _toastToken += 1;
    NSTimeInterval token = _toastToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token != self->_toastToken) return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.25;
            self->_toast.animator.alphaValue = 0;
        } completionHandler:nil];
    });
}

#pragma mark 视图切换

/// 两个视图必须一起刷新：只刷列表的话，切到网格会看到上一次的内容。
- (void)reloadListViews
{
    [_table reloadData];
    [_grid reloadData];
    // 网格的 frame 高度要显式给：NSScrollView 只按 documentView 的 frame 判断
    // 可滚动范围，collectionView 自己算出的内容高度不会自动传上去，
    // 结果就是滚轮滚不动、后面的行永远看不到。
    CGFloat contentH = _grid.collectionViewLayout.collectionViewContentSize.height;
    CGFloat h = MAX(NSHeight(_gridScroll.contentView.bounds), contentH);
    _grid.frame = NSMakeRect(0, 0, NSWidth(_gridScroll.contentView.bounds), h);
}

- (void)switchViewMode:(NSInteger)mode
{
    if (mode == _viewMode) return;
    _viewMode = mode;
    _scroll.hidden = (mode != 1);
    _gridScroll.hidden = (mode != 0);
    if (mode == 0) [_grid reloadData];
    // 必须重新算高度：网格每格 96pt，按列表的 44pt 算出来的窗口装不下一行，
    // 格子会被压扁到只剩图标、名称直接看不见。
    [self resizeToFitContent];
    [self layoutMini];
}

/// 网格的选中同步回列表：`selectedItems` 只认表格的选中行，两个视图各存一份
/// 就会出现「在网格里选了、切回列表高亮在别的行」。
- (void)syncSelectionFromGrid
{
    NSMutableIndexSet *set = [NSMutableIndexSet indexSet];
    for (NSIndexPath *ip in _grid.selectionIndexPaths) {
        if (ip.item < (NSInteger)_items.count) [set addIndex:(NSUInteger)ip.item];
    }
    [_table selectRowIndexes:set byExtendingSelection:NO];
}

- (void)gridDoubleClick:(NSClickGestureRecognizer *)gr
{
    NSPoint p = [gr locationInView:_grid];
    NSIndexPath *ip = [_grid indexPathForItemAtPoint:p];
    if (!ip || ip.item >= (NSInteger)_items.count) return;
    [_grid selectItemsAtIndexPaths:[NSSet setWithObject:ip]
                    scrollPosition:NSCollectionViewScrollPositionNone];
    [self syncSelectionFromGrid];
    Z7MiniItem *n = _items[(NSUInteger)ip.item];
    if (n.isDirectory) [self enterDirectory:n.path];
    else if (Z7FileKindIsArchiveName(n.name)) [self enterNestedArchive:n];
    else [self doPreview:nil];
}

#pragma mark 网格数据源

- (NSInteger)collectionView:(NSCollectionView *)cv numberOfItemsInSection:(NSInteger)section
{
    return (NSInteger)_items.count;
}

- (NSCollectionViewItem *)collectionView:(NSCollectionView *)cv
        itemForRepresentedObjectAtIndexPath:(NSIndexPath *)ip
{
    Z7MiniGridItem *item = (Z7MiniGridItem *)[cv makeItemWithIdentifier:@"gi" forIndexPath:ip];
    if (![item isKindOfClass:[Z7MiniGridItem class]]) return item;
    if (ip.item >= (NSInteger)_items.count) return item;
    Z7MiniItem *n = _items[(NSUInteger)ip.item];
    [item configureTitle:n.name image:[self iconForItem:n] selected:NO];
    item.icon.contentTintColor = [self tintForItem:n];
    item.selected = [cv.selectionIndexPaths containsObject:ip];
    [item applyLayout];
    return item;
}

- (void)collectionView:(NSCollectionView *)cv
        willDisplayItem:(NSCollectionViewItem *)item
        forRepresentedObjectAtIndexPath:(NSIndexPath *)ip
{
    if ([item isKindOfClass:[Z7MiniGridItem class]]) [(Z7MiniGridItem *)item applyLayout];
}

- (void)collectionView:(NSCollectionView *)cv
   didSelectItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths
{
    [self syncSelectionFromGrid];
    [self updateChrome];
}

- (void)collectionView:(NSCollectionView *)cv
 didDeselectItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths
{
    [self syncSelectionFromGrid];
    [self updateChrome];
}

#pragma mark 表格数据源

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv
{
    return (NSInteger)_items.count;
}

- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)col row:(NSInteger)row
{
    if (row < 0 || row >= (NSInteger)_items.count) return nil;
    Z7MiniItem *it = _items[(NSUInteger)row];

    Z7MiniCellView *cell = [tv makeViewWithIdentifier:@"cell" owner:self];
    if (!cell) {
        cell = [[Z7MiniCellView alloc] initWithFrame:NSMakeRect(0, 0, NSWidth(tv.bounds),
                                                                Z7MiniRowHeight)];
        cell.identifier = @"cell";
    }
    cell.nameLabel.stringValue = it.name ?: @"";
    // 目录显示「—」而不是留空：ArcZip 的写法。留空时那一列看起来像「大小未知
    // 或还没读出来」，而「—」明确表示「目录没有大小这个概念」。
    cell.sizeLabel.stringValue = it.isDirectory ? @"—"
                                                : (it.hasSize ? Z7FormatBytes(it.size) : @"");
    cell.icon.image = [self iconForItem:it];
    cell.icon.contentTintColor = [self tintForItem:it];
    [cell applyDirectory:it.isDirectory];
    [cell applySelected:[tv.selectedRowIndexes containsIndex:(NSUInteger)row]];
    return cell;
}

- (NSTableRowView *)tableView:(NSTableView *)tv rowViewForRow:(NSInteger)row
{
    return [[Z7MiniRowView alloc] init];
}

- (NSImage *)iconForItem:(Z7MiniItem *)it
{
    if (it.isDirectory) {
        // 归档内的 .app 也是目录，图标必须能区分，否则用户看不出哪个能装。
        if (it.kind == Z7FileKindApplication) {
            return Z7Symbol(@"app.fill", 15, NSFontWeightRegular);
        }
        return Z7Symbol(@"folder.fill", 15, NSFontWeightRegular);
    }
    switch (it.kind) {
        case Z7FileKindImage:       return Z7Symbol(@"photo", 15, NSFontWeightRegular);
        case Z7FileKindText:        return Z7Symbol(@"doc.text", 15, NSFontWeightRegular);
        case Z7FileKindDocument:    return Z7Symbol(@"doc.richtext", 15, NSFontWeightRegular);
        case Z7FileKindFont:        return Z7Symbol(@"textformat", 15, NSFontWeightRegular);
        case Z7FileKindApplication: return Z7Symbol(@"app.fill", 15, NSFontWeightRegular);
        default:                    return Z7Symbol(@"doc", 15, NSFontWeightRegular);
    }
}

- (NSColor *)tintForItem:(Z7MiniItem *)it
{
    if (it.isDirectory) {
        return it.kind == Z7FileKindApplication ? Z7Accent() : [NSColor systemBlueColor];
    }
    switch (it.kind) {
        case Z7FileKindImage:    return [NSColor systemTealColor];
        case Z7FileKindFont:     return [NSColor systemPurpleColor];
        case Z7FileKindDocument: return [NSColor systemOrangeColor];
        default:                 return [NSColor secondaryLabelColor];
    }
}

- (void)tableViewSelectionDidChange:(NSNotification *)note
{
    [self updateChrome];
    // 选中行的文字要变白，而 NSTableView 不会因为我们自绘高亮就自动改文字色。
    [_table enumerateAvailableRowViewsUsingBlock:^(NSTableRowView *rowView, NSInteger row) {
        if (![rowView isKindOfClass:[Z7MiniRowView class]]) return;
        Z7MiniCellView *cell = (Z7MiniCellView *)[rowView viewAtColumn:0];
        [cell applySelected:[self->_table.selectedRowIndexes containsIndex:(NSUInteger)row]];
        [rowView setNeedsDisplay:YES];
    }];
}

- (void)tableDoubleClicked:(id)sender
{
    NSInteger row = _table.clickedRow;
    if (row < 0 || row >= (NSInteger)_items.count) return;
    Z7MiniItem *it = _items[(NSUInteger)row];
    if (it.isDirectory) {
        [self enterDirectory:it.path];
        return;
    }
    // 包内还有包：进下一层（ArcZip 同款），而不是解出来外打。
    if (Z7FileKindIsArchiveName(it.name)) {
        [self enterNestedArchive:it];
        return;
    }
    if (it.kind == Z7FileKindApplication) { [self performFlowKind:Z7FlowActionInstallApp on:it]; return; }
    if (it.kind == Z7FileKindFont)        { [self performFlowKind:Z7FlowActionInstallFont on:it]; return; }
    [self performFlowKind:Z7FlowActionOpenWithDefaultApp on:it];
}

#pragma mark 键盘

- (BOOL)handleKey:(NSEvent *)e
{
    NSString *chars = e.charactersIgnoringModifiers;
    unichar c = chars.length ? [chars characterAtIndex:0] : 0;

    if (c == NSCarriageReturnCharacter || c == NSEnterCharacter) {
        [self doExtractAll:nil];
        return YES;
    }
    if (c == ' ') {
        [self doPreview:nil];
        return YES;
    }
    if (c == 0x1B) { [self doClose:nil]; return YES; }
    if (c == NSUpArrowFunctionKey || c == NSDownArrowFunctionKey) {
        NSInteger row = _table.selectedRow;
        row += (c == NSDownArrowFunctionKey) ? 1 : -1;
        if (row < 0) row = 0;
        if (row >= (NSInteger)_items.count) row = (NSInteger)_items.count - 1;
        if (row >= 0) {
            [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
                byExtendingSelection:NO];
            [_table scrollRowToVisible:row];
        }
        return YES;
    }
    return NO;
}

#pragma mark 动作

/// 设置窗口改了按钮排列。重排即可：按钮本身早已建好，layoutMini 按
/// Z7MiniFooterLayout() 摆位置、按 @\"none\" 决定显隐。
- (void)footerLayoutChanged:(NSNotification *)n
{
    [self layoutMini];
}

- (void)doClose:(id)s
{
    [_hover dismiss];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.window close];
}

- (void)togglePin:(id)s
{
    _pinBtn.on = !_pinBtn.on;
    self.window.level = _pinBtn.on ? NSFloatingWindowLevel : NSNormalWindowLevel;
    _pinBtn.toolTip = _pinBtn.on ? @"取消置顶" : @"置顶";
}

- (void)doExpand:(id)s
{
    if (self.onExpand) self.onExpand(self.archivePath ?: @"", _browsePath ?: @"");
    [_hover dismiss];
    [self.window close];
}

- (void)doFlow:(id)s
{
    Z7FlowActionKind kind = [self currentFlowKind];
    if (kind == Z7FlowActionNone) return;
    NSArray<Z7MiniItem *> *sel = [self selectedItems];
    Z7MiniItem *one = sel.firstObject;
    if (kind == Z7FlowActionExtractAll || sel.count > 1) {
        [self extractItems:sel all:YES];
        return;
    }
    [self performFlowKind:kind on:one];
}

- (void)performFlowKind:(Z7FlowActionKind)kind on:(Z7MiniItem *)item
{
    if (!item) return;
    switch (kind) {
        case Z7FlowActionInstallApp: {
            [self extractOne:item then:^(NSString *path) {
                NSString *msg = nil;
                BOOL strip = [[NSUserDefaults standardUserDefaults] boolForKey:@"Z7QuickInstall"];
                Z7InstallOutcome r = Z7InstallApplication(path, strip, &msg);
                if (r == Z7InstallOutcomeOK) {
                    [self showToast:[NSString stringWithFormat:@"已安装 %@", path.lastPathComponent]];
                    [[NSWorkspace sharedWorkspace] selectFile:
                        [@"/Applications" stringByAppendingPathComponent:path.lastPathComponent]
                                     inFileViewerRootedAtPath:@"/Applications"];
                } else if (r == Z7InstallOutcomeAlreadyExists) {
                    [self alert:@"已存在同名应用" text:msg];
                } else {
                    [self alert:@"无法安装" text:msg];
                }
            }];
            break;
        }
        case Z7FlowActionInstallFont: {
            [self extractOne:item then:^(NSString *path) {
                NSString *msg = nil;
                if (Z7InstallFont(path, &msg) == Z7InstallOutcomeOK) [self showToast:msg];
                else [self alert:@"无法安装字体" text:msg];
            }];
            break;
        }
        case Z7FlowActionOpenWithDefaultApp: {
            [self extractOne:item then:^(NSString *path) {
                if ([[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path]]) {
                    [self showToast:[NSString stringWithFormat:@"已打开 %@", item.name]];
                } else {
                    [self alert:@"没有可打开此文件的应用" text:item.name];
                }
            }];
            break;
        }
        case Z7FlowActionExtract:
            [self extractItems:@[item] all:NO];
            break;
        case Z7FlowActionExtractAll:
            [self doExtractAll:nil];
            break;
        default:
            break;
    }
}

- (void)doExtractAll:(id)s
{
    if (!_items.count) return;
    [self extractItems:nil all:YES];
}

#pragma mark 解压

/// 解压到归档同级目录下的同名文件夹；已存在则加序号，**不覆盖**同名目录
/// （覆盖用户的既有文件夹是不可逆的破坏，而这个动作没有确认步骤）。
- (NSString *)defaultDestination
{
    NSString *dir = self.archivePath.stringByDeletingLastPathComponent;
    NSString *base = self.archivePath.lastPathComponent.stringByDeletingPathExtension;
    if (!base.length) base = @"解压";
    NSString *dest = [dir stringByAppendingPathComponent:base];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dest]) return dest;
    for (NSInteger i = 2; i < 1000; i++) {
        NSString *cand = [dir stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"%@ %ld", base, (long)i]];
        if (![fm fileExistsAtPath:cand]) return cand;
    }
    return dest;
}

- (void)extractItems:(NSArray<Z7MiniItem *> *)items all:(BOOL)all
{
    if (_loading || !self.archivePath.length) return;
    NSString *dest = [self defaultDestination];
    NSString *path = self.archivePath;
    NSString *pw = _password.length ? _password : Z7KeychainLoadPassword(path);
    NSMutableArray<NSNumber *> *indices = nil;
    if (!all) {
        indices = [NSMutableArray array];
        for (Z7MiniItem *it in items) {
            if (it.index != UINT32_MAX) [indices addObject:@(it.index)];
        }
        if (!indices.count) return;
    }

    _loading = YES;
    [self showToast:@"正在解压…"];
    __weak Z7MiniController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        Z7Archive *a = [Z7Archive openPath:path password:pw callback:nil error:&err];
        BOOL ok = a && [a extractItems:indices to:dest testMode:NO
                                 clash:Z7ClashPolicyRename atomicFiles:YES
                           createLinks:YES callback:nil error:&err];
        dispatch_async(dispatch_get_main_queue(), ^{
            Z7MiniController *me = weakSelf;
            if (!me) return;
            me->_loading = NO;
            if (!ok) {
                [me alert:@"解压失败" text:err.localizedDescription ?: @"无法写出文件"];
                return;
            }
            [me showToast:[NSString stringWithFormat:@"已解压到「%@」",
                           dest.lastPathComponent]];
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[
                [NSURL fileURLWithPath:dest]]];
        });
    });
}

// displayName：落盘文件名。嵌套包进入用它（包名要原样显示，不能带 mini_N_ 前缀）。
- (void)extractOne:(Z7MiniItem *)item then:(void (^)(NSString *path))then
{
    [self extractOne:item displayName:[NSString stringWithFormat:@"mini_%u_%@",
                                                item.index, item.name]
                 then:then];
}

- (void)extractOne:(Z7MiniItem *)item displayName:(NSString *)displayName
              then:(void (^)(NSString *path))then
{
    if (!item || item.index == UINT32_MAX) return;
    NSString *dest = [[Z7TempRegistry shared] newFileURLForName:displayName];
    if (!dest) return;

    NSString *path = self.archivePath;
    NSString *pw = _password.length ? _password : Z7KeychainLoadPassword(path);
    __weak Z7MiniController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        Z7Archive *a = [Z7Archive openPath:path password:pw callback:nil error:&err];
        NSString *produced = nil;
        if (a) {
            if ([a extractItemAtIndex:item.index toFile:dest callback:nil error:&err]) {
                produced = dest;
            } else {
                // 单条提取失败（方法不支持逐条，例如某些固实流）：退回整包解到临时目录。
                NSString *dir = [dest stringByDeletingLastPathComponent];
                if ([a extractItems:@[@(item.index)] to:dir testMode:NO
                              clash:Z7ClashPolicyOverwrite atomicFiles:YES
                        createLinks:YES callback:nil error:&err]) {
                    NSString *byPath = [dir stringByAppendingPathComponent:item.path];
                    NSString *byName = [dir stringByAppendingPathComponent:item.name];
                    NSFileManager *fm = [NSFileManager defaultManager];
                    if ([fm fileExistsAtPath:byPath]) produced = byPath;
                    else if ([fm fileExistsAtPath:byName]) produced = byName;
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            Z7MiniController *me = weakSelf;
            if (!me) return;
            if (!produced) {
                [me alert:@"无法取出这个文件" text:err.localizedDescription ?: @""];
                return;
            }
            if (then) then(produced);
        });
    });
}

#pragma mark 预览

- (void)doPreview:(id)s
{
    Z7MiniItem *it = [self selectedItem];
    if (!it || it.isDirectory) { NSBeep(); return; }

    [self extractOne:it then:^(NSString *path) {
        self.root.previewURL = [NSURL fileURLWithPath:path];
        QLPreviewPanel *panel = [QLPreviewPanel sharedPreviewPanel];
        if ([QLPreviewPanel sharedPreviewPanelExists] && panel.isVisible) {
            [panel reloadData];
            return;
        }
        [self.window makeKeyAndOrderFront:nil];
        [panel makeKeyAndOrderFront:nil];
        [panel reloadData];
    }];
}

#pragma mark 悬浮预览

- (void)z7_showHoverPreview:(Z7HoverPayload *)payload atPoint:(NSPoint)point
{
    [self.hoverPanel z7_showHoverPreview:payload atPoint:point];
}

- (void)z7_hideHoverPreview { [self.hoverPanel z7_hideHoverPreview]; }

- (BOOL)z7_hoverPreviewVisible { return [self.hoverPanel z7_hoverPreviewVisible]; }

/// 在后台线程调用。用 tryLock 而不是 lock：悬停是增强功能，宁可不弹，
/// 也不能排在一整包解压后面等十分钟。
- (NSData *)hoverDataForIndex:(uint32_t)index maxBytes:(NSUInteger)maxBytes tooLarge:(BOOL *)tooLarge
{
    if (tooLarge) *tooLarge = NO;
    if (![self.engineLock tryLock]) return nil;
    @try {
        if (!self.hoverArchive) {
            NSError *e = nil;
            self.hoverArchive = [Z7Archive openPath:self.archivePath
                                           password:(_password.length ? _password : nil)
                                           callback:nil error:&e];
        }
        if (!self.hoverArchive) return nil;
        BOOL big = NO;
        NSData *d = [self.hoverArchive extractItemAtIndex:index maxBytes:maxBytes
                                                tooLarge:&big callback:nil error:NULL];
        if (tooLarge) *tooLarge = big;
        return d;
    } @finally {
        [self.engineLock unlock];
    }
}

#pragma mark 拖出

- (id<NSPasteboardWriting>)tableView:(NSTableView *)tv pasteboardWriterForRow:(NSInteger)row
{
    if (row < 0 || row >= (NSInteger)_items.count) return nil;
    Z7MiniItem *it = _items[(NSUInteger)row];
    if (it.isDirectory || it.index == UINT32_MAX) return nil;
    NSFilePromiseProvider *p = [[NSFilePromiseProvider alloc] initWithFileType:@"public.data"
                                                                     delegate:self];
    p.userInfo = it.path;
    return p;
}

- (NSString *)filePromiseProvider:(NSFilePromiseProvider *)provider fileNameForType:(NSString *)type
{
    return ((NSString *)provider.userInfo).lastPathComponent ?: @"item";
}

- (void)filePromiseProvider:(NSFilePromiseProvider *)provider
         writePromiseToURL:(NSURL *)url
         completionHandler:(void (^)(NSError *))completionHandler
{
    NSString *arcPath = provider.userInfo;
    NSString *path = self.archivePath;
    NSString *pw = _password.length ? _password : Z7KeychainLoadPassword(path);
    if (!arcPath.length || !path.length) {
        completionHandler([NSError errorWithDomain:Z7ErrorDomain code:-1 userInfo:
                          @{NSLocalizedDescriptionKey: @"缺少条目信息"}]);
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        Z7Archive *a = [Z7Archive openPath:path password:pw callback:nil error:&err];
        if (!a) { completionHandler(err); return; }
        uint32_t target = UINT32_MAX;
        for (Z7Item *it in [a allItems]) {
            if ([it.path isEqualToString:arcPath]) { target = it.index; break; }
        }
        if (target == UINT32_MAX) {
            completionHandler([NSError errorWithDomain:Z7ErrorDomain code:-1 userInfo:
                              @{NSLocalizedDescriptionKey: @"归档中找不到该条目"}]);
            return;
        }
        BOOL ok = [a extractItemAtIndex:target toFile:url.path callback:nil error:&err];
        completionHandler(ok ? nil : err);
    });
}

#pragma mark 提示

- (void)alert:(NSString *)title text:(NSString *)text
{
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = title ?: @"";
    a.informativeText = text ?: @"";
    [a addButtonWithTitle:@"好"];
    [a beginSheetModalForWindow:self.window completionHandler:nil];
}

@end
