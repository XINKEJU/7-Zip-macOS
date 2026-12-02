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

- (void)drawBackgroundInRect:(NSRect)dirtyRect
{
    if (self.isSelected) return;      // 选中态由 drawSelectionInRect 画
    if (!self.hovered) return;
    [Z7RowHover() setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 6, 1)
                                     xRadius:6 yRadius:6] fill];
}

- (void)drawSelectionInRect:(NSRect)dirtyRect
{
    [Z7RowSelection() setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 6, 1)
                                     xRadius:6 yRadius:6] fill];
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
- (void)applySelected:(BOOL)selected;
@end

@implementation Z7MiniCellView {
    BOOL _selected;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        _icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _icon.imageScaling = NSImageScaleProportionallyDown;
        [self addSubview:_icon];

        _nameLabel = [NSTextField labelWithString:@""];
        _nameLabel.font = [NSFont systemFontOfSize:12.5];
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [self addSubview:_nameLabel];

        _sizeLabel = [NSTextField labelWithString:@""];
        _sizeLabel.font = [NSFont systemFontOfSize:11];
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
    _icon.frame = NSMakeRect(14, floor((h - 17) / 2.0), 17, 17);
    CGFloat sizeW = 78;
    _sizeLabel.frame = NSMakeRect(NSWidth(self.bounds) - 14 - sizeW, floor((h - 15) / 2.0),
                                  sizeW, 15);
    _nameLabel.frame = NSMakeRect(39, floor((h - 17) / 2.0),
                                  MAX(0, NSWidth(self.bounds) - 39 - 14 - sizeW - 8), 17);
}

- (void)applySelected:(BOOL)selected
{
    _selected = selected;
    NSColor *fg = selected ? [NSColor whiteColor] : [NSColor labelColor];
    _nameLabel.textColor = fg;
    _sizeLabel.textColor = selected ? [[NSColor whiteColor] colorWithAlphaComponent:0.85]
                                    : [NSColor secondaryLabelColor];
    _icon.contentTintColor = selected ? [NSColor whiteColor] : self.icon.contentTintColor;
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
    NSUInteger _totalItems;
    BOOL _loading;
    NSTimeInterval _toastToken;
}

#pragma mark 构造

- (instancetype)initWithArchivePath:(NSString *)path
{
    Z7MiniPanel *w = [[Z7MiniPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, Z7MiniWidth, 300)
                  styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered
                      defer:NO];
    w.opaque = NO;
    w.backgroundColor = [NSColor clearColor];
    w.hasShadow = YES;
    w.movableByWindowBackground = YES;
    w.level = NSNormalWindowLevel;
    w.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary;

    self = [super initWithWindow:w];
    if (!self) return nil;

    _archivePath = [path copy];
    _children = [NSMutableDictionary dictionary];
    _backStack = [NSMutableArray array];
    _forwardStack = [NSMutableArray array];
    _browsePath = @"";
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

- (void)buildInterface
{
    // 背景材质：浮层的通透感来自 vibrancy，而不是把背景涂成半透明色
    // （后者在深色外观下会把下面的内容吃成一片灰）。
    NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
    bg.material = NSVisualEffectMaterialPopover;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.state = NSVisualEffectStateActive;
    bg.wantsLayer = YES;
    bg.layer.cornerRadius = 14.0;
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
    _archiveIcon.image = Z7Symbol(@"archivebox.fill", 26, NSFontWeightRegular);
    _archiveIcon.contentTintColor = [NSColor secondaryLabelColor];
    [_header addSubview:_archiveIcon];

    _titleLabel = [NSTextField labelWithString:@""];
    _titleLabel.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [_header addSubview:_titleLabel];

    _subtitleLabel = [NSTextField labelWithString:@"正在读取…"];
    _subtitleLabel.font = [NSFont systemFontOfSize:10.5];
    _subtitleLabel.textColor = [NSColor secondaryLabelColor];
    [_header addSubview:_subtitleLabel];

    _badge = [self buildBadge];
    [_header addSubview:_badge];

    // 面包屑
    _crumbs = [[Z7BreadcrumbBar alloc] initWithFrame:NSZeroRect];
    _crumbs.onBack = ^{ [weakSelf goBack]; };
    _crumbs.onForward = ^{ [weakSelf goForward]; };
    _crumbs.onUp = ^{ [weakSelf goUp]; };
    _crumbs.onPick = ^(NSString *p) { [weakSelf enterDirectory:p]; };
    [_root addSubview:_crumbs];

    // 列表
    _table = [[NSTableView alloc] initWithFrame:NSZeroRect];
    _table.headerView = nil;
    _table.rowHeight = Z7MiniRowHeight;
    _table.intercellSpacing = NSMakeSize(0, 0);
    _table.backgroundColor = [NSColor clearColor];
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

    // 底部
    _footer = [[Z7FlippedView alloc] initWithFrame:NSZeroRect];
    [_root addSubview:_footer];

    _closeBtn = [Z7CircleButton circle:@"xmark"];
    _closeBtn.target = self; _closeBtn.action = @selector(doClose:);
    _closeBtn.toolTip = @"关闭";
    [_footer addSubview:_closeBtn];

    _pinBtn = [Z7CircleButton circle:@"pin"];
    _pinBtn.target = self; _pinBtn.action = @selector(togglePin:);
    _pinBtn.toolTip = @"置顶";
    [_footer addSubview:_pinBtn];

    _expandBtn = [Z7CircleButton circle:@"arrow.up.left.and.arrow.down.right"];
    _expandBtn.target = self; _expandBtn.action = @selector(doExpand:);
    _expandBtn.toolTip = @"打开完整工作区";
    [_footer addSubview:_expandBtn];

    _flowBtn = [Z7PillButton pill:@"解压" symbol:@"bolt.fill" key:nil];
    _flowBtn.tinted = YES;
    _flowBtn.target = self; _flowBtn.action = @selector(doFlow:);
    _flowBtn.hidden = YES;
    [_footer addSubview:_flowBtn];

    _previewBtn = [Z7PillButton pill:@"预览" symbol:@"eye" key:@"空格"];
    _previewBtn.target = self; _previewBtn.action = @selector(doPreview:);
    [_footer addSubview:_previewBtn];

    _extractAllBtn = [Z7PillButton pill:@"全部解压" symbol:@"arrow.down.to.line" key:@"⏎"];
    _extractAllBtn.target = self; _extractAllBtn.action = @selector(doExtractAll:);
    [_footer addSubview:_extractAllBtn];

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
                [me->_table reloadData];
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
            [me enterDirectory:@"" resetHistory:YES];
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
    [_table reloadData];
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
    [_table reloadData];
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
    [_table reloadData];
    [self updateChrome];
    [self resizeToFitContent];
}

- (void)goUp
{
    NSString *parent = _browsePath.stringByDeletingLastPathComponent;
    if ([_browsePath isEqualToString:@""]) return;
    [self enterDirectory:parent];
}

#pragma mark 界面刷新

- (void)updateChrome
{
    NSString *name = self.archivePath.lastPathComponent ?: @"归档";
    _titleLabel.stringValue = name;

    NSString *fmt = _formatName.length ? [_formatName uppercaseString] : @"压缩包";
    _subtitleLabel.stringValue = [NSString stringWithFormat:@"%@ 压缩包 · %lu 个项目",
                                  fmt, (unsigned long)_totalItems];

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
    _archiveIcon.contentTintColor = [NSColor secondaryLabelColor];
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
    NSUInteger rows = MAX((NSUInteger)1, MIN(_items.count, (NSUInteger)9));
    CGFloat listH = rows * Z7MiniRowHeight;
    CGFloat h = Z7MiniHeaderHeight + Z7MiniCrumbHeight + listH + Z7MiniFooterHeight + 6;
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

    _header.frame = NSMakeRect(0, 0, W, Z7MiniHeaderHeight);
    _archiveIcon.frame = NSMakeRect(16, 16, 26, 26);
    _titleLabel.frame = NSMakeRect(52, 13, MAX(0, W - 52 - 100), 18);
    _subtitleLabel.frame = NSMakeRect(52, 32, MAX(0, W - 52 - 100), 14);
    _badge.frame = NSMakeRect(W - 16 - 72, 16, 72, 26);

    _crumbs.frame = NSMakeRect(12, Z7MiniHeaderHeight, W - 24, Z7MiniCrumbHeight);

    const CGFloat listTop = Z7MiniHeaderHeight + Z7MiniCrumbHeight;
    const CGFloat listH = MAX(0, H - listTop - Z7MiniFooterHeight - 4);
    _scroll.frame = NSMakeRect(0, listTop, W, listH);
    _table.frame = NSMakeRect(0, 0, W, MAX(listH, _items.count * Z7MiniRowHeight));

    _footer.frame = NSMakeRect(0, H - Z7MiniFooterHeight, W, Z7MiniFooterHeight);
    const CGFloat fy = floor((Z7MiniFooterHeight - 26) / 2.0) + 4;
    _closeBtn.frame = NSMakeRect(14, fy, 26, 26);
    _pinBtn.frame = NSMakeRect(44, fy, 26, 26);
    _expandBtn.frame = NSMakeRect(74, fy, 26, 26);

    CGFloat x = W - 14;
    for (Z7PillButton *b in @[_extractAllBtn, _previewBtn, _flowBtn]) {
        if (b.hidden) continue;
        NSSize s = b.intrinsicContentSize;
        x -= s.width;
        b.frame = NSMakeRect(x, floor((Z7MiniFooterHeight - 28) / 2.0) + 2, s.width, 28);
        x -= 8;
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
    cell.sizeLabel.stringValue = (it.hasSize && !it.isDirectory) ? Z7FormatBytes(it.size) : @"";
    cell.icon.image = [self iconForItem:it];
    cell.icon.contentTintColor = [self tintForItem:it];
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

- (void)doClose:(id)s
{
    [_hover dismiss];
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

- (void)extractOne:(Z7MiniItem *)item then:(void (^)(NSString *path))then
{
    if (!item || item.index == UINT32_MAX) return;
    NSString *dest = [[Z7TempRegistry shared] newFileURLForName:
                      [NSString stringWithFormat:@"mini_%u_%@", item.index, item.name]];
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
