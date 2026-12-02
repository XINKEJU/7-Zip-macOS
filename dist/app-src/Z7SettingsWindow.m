// Z7SettingsWindow.m — 设置窗口实现
//
// 界面刻意朴素：两段分组 + 复选框 + 三个弹出按钮。设置窗口的可用性来自
// 「每一条都接真实行为」，不是来自视觉花哨。

#import "Z7SettingsWindow.h"
#import "Z7MiniWindow.h"
#import "Z7HoverPreview.h"
#import "Z7Theme.h"

#define L(s) NSLocalizedString(s, nil)

#pragma mark - 槽位数据

/// 弹出菜单的四个选项（顺序即显示顺序）。动作标识与 Z7MiniWindow 的按钮对应。
static NSString * const kFooterIds[3] = { @"close", @"pin", @"expand" };
static NSString * const kFooterNone = @"none";

#pragma mark - 控制器

@interface Z7SettingsController ()
@property (nonatomic, strong) NSButton *hoverCheck;
// C 数组不能做属性（无法合成），直接用 ivar。
@property (nonatomic, assign) BOOL wiring; // 程序化刷新菜单选择时不触发 onChange
@end

@implementation Z7SettingsController {
    // 三个槽位的弹出按钮。用 ivar 而不是属性：C 数组属性没有存取器语义。
    __strong NSPopUpButton *_slots[3];
}

+ (instancetype)sharedController
{
    static Z7SettingsController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [[Z7SettingsController alloc] init]; });
    return c;
}

- (instancetype)init
{
    // 固定尺寸：设置窗口没有可缩放的内容，可拖边只会让人疑惑「拉大能多看到什么」。
    NSRect frame = NSMakeRect(0, 0, 440, 252);
    NSWindow *w = [[NSWindow alloc] initWithContentRect:frame
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                   NSWindowStyleMaskMiniaturizable)
          backing:NSBackingStoreBuffered defer:NO];
    self = [super initWithWindow:w];
    if (!self) return nil;
    w.title = L(@"设置");
    w.releasedWhenClosed = NO;
    [w center];
    [self buildUI:frame];
    return self;
}

- (NSTextField *)label:(NSString *)text
{
    NSTextField *t = [NSTextField labelWithString:text];
    t.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    return t;
}

- (void)buildUI:(NSRect)frame
{
    NSView *c = [[NSView alloc] initWithFrame:frame];
    c.wantsLayer = YES;
    self.window.contentView = c;

    // ── 悬浮预览 ──────────────────────────────────────────────────────
    NSTextField *g1 = [self label:L(@"悬浮预览")];
    g1.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:g1];

    _hoverCheck = [[NSButton alloc] initWithFrame:NSZeroRect];
    _hoverCheck.buttonType = NSButtonTypeSwitch;
    _hoverCheck.title = L(@"悬停条目时显示预览");
    _hoverCheck.target = self;
    _hoverCheck.action = @selector(hoverToggled:);
    _hoverCheck.state = Z7HoverPrefEnabled() ? NSControlStateValueOn : NSControlStateValueOff;
    _hoverCheck.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:_hoverCheck];

    // ── Mini 浮层底部按钮 ────────────────────────────────────────────
    NSTextField *g2 = [self label:L(@"Mini 浮层底部按钮")];
    g2.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:g2];

    NSArray<NSString *> *titles = @[ L(@"关闭"), L(@"图钉"), L(@"放大"), L(@"隐藏") ];
    NSArray<NSString *> *ids    = @[ kFooterIds[0], kFooterIds[1], kFooterIds[2], kFooterNone ];
    NSArray<NSString *> *slotNames = @[ L(@"左"), L(@"中"), L(@"右") ];
    NSArray<NSString *> *layout = Z7MiniFooterLayout();

    _wiring = YES;
    for (int i = 0; i < 3; i++) {
        NSTextField *lab = [NSTextField labelWithString:slotNames[i]];
        lab.translatesAutoresizingMaskIntoConstraints = NO;
        [c addSubview:lab];

        NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        for (int j = 0; j < 4; j++) {
            NSMenuItem *it = [pop.menu addItemWithTitle:titles[j] action:nil keyEquivalent:@""];
            it.representedObject = ids[j];
        }
        NSString *cur = layout[i];
        for (NSMenuItem *it in pop.itemArray)
            if ([it.representedObject isEqualToString:cur]) { [pop selectItem:it]; break; }
        pop.target = self;
        pop.action = @selector(slotChanged:);
        pop.translatesAutoresizingMaskIntoConstraints = NO;
        [c addSubview:pop];
        _slots[i] = pop;

        [NSLayoutConstraint activateConstraints:@[
            [lab.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:24],
            [lab.widthAnchor constraintEqualToConstant:20],
            [lab.centerYAnchor constraintEqualToAnchor:pop.centerYAnchor],
            [pop.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:52],
            [pop.widthAnchor constraintGreaterThanOrEqualToConstant:96],
        ]];
    }
    _wiring = NO;

    // ── 恢复默认 ──────────────────────────────────────────────────────
    NSButton *reset = [NSButton buttonWithTitle:L(@"恢复默认") target:self action:@selector(resetDefaults:)];
    reset.bezelStyle = NSBezelStyleRounded;
    reset.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:reset];

    [NSLayoutConstraint activateConstraints:@[
        [g1.topAnchor constraintEqualToAnchor:c.topAnchor constant:20],
        [g1.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:24],
        [_hoverCheck.topAnchor constraintEqualToAnchor:g1.bottomAnchor constant:10],
        [_hoverCheck.leadingAnchor constraintEqualToAnchor:g1.leadingAnchor],

        [g2.topAnchor constraintEqualToAnchor:_hoverCheck.bottomAnchor constant:22],
        [g2.leadingAnchor constraintEqualToAnchor:g1.leadingAnchor],
        [_slots[0].topAnchor constraintEqualToAnchor:g2.bottomAnchor constant:10],
        [_slots[1].topAnchor constraintEqualToAnchor:_slots[0].bottomAnchor constant:8],
        [_slots[2].topAnchor constraintEqualToAnchor:_slots[1].bottomAnchor constant:8],
        [_slots[2].bottomAnchor constraintLessThanOrEqualToAnchor:c.bottomAnchor constant:-16],

        [reset.trailingAnchor constraintEqualToAnchor:c.trailingAnchor constant:-24],
        [reset.bottomAnchor constraintEqualToAnchor:c.bottomAnchor constant:-16],
    ]];
}

#pragma mark 动作

- (void)hoverToggled:(id)sender
{
    Z7HoverPrefSetEnabled(_hoverCheck.state == NSControlStateValueOn);
}

/// 三个槽位共用一个 action。重复选择自动互换：把选中动作原本所在的槽
/// 换成本槽的旧值——这正是「交换两个按钮位置」的操作语义。
- (void)slotChanged:(id)sender
{
    if (_wiring) return;
    NSString *picked = [(NSPopUpButton *)sender selectedItem].representedObject;
    if (!picked) return;

    NSString *old[3];
    for (int i = 0; i < 3; i++) old[i] = _slots[i].selectedItem.representedObject ?: @"";

    for (int i = 0; i < 3; i++) {
        if (_slots[i] == sender) continue;
        if ([old[i] isEqualToString:picked]) {
            _wiring = YES;
            for (NSMenuItem *it in _slots[i].menu.itemArray)
                if ([it.representedObject isEqualToString:old[[self indexOfSlot:sender]]]) {
                    [_slots[i] selectItem:it]; break;
                }
            _wiring = NO;
            break;
        }
    }

    NSMutableArray *ids = [NSMutableArray array];
    for (int i = 0; i < 3; i++) [ids addObject:_slots[i].selectedItem.representedObject ?: kFooterNone];
    Z7MiniFooterSetLayout(ids);
}

- (NSUInteger)indexOfSlot:(NSPopUpButton *)pop
{
    for (int i = 0; i < 3; i++) if (_slots[i] == pop) return (NSUInteger)i;
    return 0;
}

- (void)resetDefaults:(id)sender
{
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d removeObjectForKey:@"Z7MiniFooterLeft"];
    [d removeObjectForKey:@"Z7MiniFooterMiddle"];
    [d removeObjectForKey:@"Z7MiniFooterRight"];
    Z7HoverPrefSetEnabled(YES);

    _wiring = YES;
    _hoverCheck.state = NSControlStateValueOn;
    NSArray<NSString *> *layout = Z7MiniFooterLayout();
    for (int i = 0; i < 3; i++)
        for (NSMenuItem *it in _slots[i].menu.itemArray)
            if ([it.representedObject isEqualToString:layout[i]]) {
                [_slots[i] selectItem:it]; break;
            }
    _wiring = NO;
    Z7MiniFooterSetLayout(layout);
}

- (void)showSettingsAndActivate
{
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

@end
