// Z7PasswordVault.m — 密码本实现（说明见 Z7PasswordVault.h）

#import "Z7PasswordVault.h"
#import "Z7Keychain.h"
#import <LocalAuthentication/LocalAuthentication.h>

#define L(s) NSLocalizedString(s, nil)

static NSString * const kVaultCopyAuthReason =
    @"鉴权以取回该归档记住的密码";

@implementation Z7PasswordVaultController {
    NSTableView *_table;
    NSTextField *_emptyLabel;
    NSMutableArray<NSString *> *_accounts;
}

+ (instancetype)sharedController
{
    static Z7PasswordVaultController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [[Z7PasswordVaultController alloc] init]; });
    return c;
}

- (instancetype)init
{
    NSRect frame = NSMakeRect(0, 0, 480, 360);
    NSWindow *w = [[NSWindow alloc] initWithContentRect:frame
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                   NSWindowStyleMaskMiniaturizable)
          backing:NSBackingStoreBuffered defer:NO];
    self = [super initWithWindow:w];
    if (!self) return nil;
    w.title = L(@"密码本");
    w.releasedWhenClosed = NO;
    [w center];
    _accounts = [NSMutableArray array];

    NSView *c = [[NSView alloc] initWithFrame:frame];
    w.contentView = c;

    NSTextField *hint = [NSTextField labelWithString:
        L(@"双击条目拷贝密码（需 Touch ID）；选中后按删除键可忘记")];
    hint.font = [NSFont systemFontOfSize:11];
    hint.textColor = [NSColor secondaryLabelColor];
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:hint];

    _table = [[NSTableView alloc] initWithFrame:NSZeroRect];
    NSTableColumn *name = [[NSTableColumn alloc] initWithIdentifier:@"archive"];
    name.title = L(@"归档");
    name.width = 440;
    [_table addTableColumn:name];
    _table.headerView = nil;
    _table.rowHeight = 36.0;
    _table.dataSource = self;
    _table.delegate = self;
    _table.allowsMultipleSelection = NO;
    _table.doubleAction = @selector(copyClicked:);
    _table.target = self;
    _table.focusRingType = NSFocusRingTypeNone;

    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    sv.documentView = _table;
    sv.hasVerticalScroller = YES;
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:sv];

    _emptyLabel = [NSTextField wrappingLabelWithString:L(@"还没有记住任何密码。\n打开加密归档并勾选「记住密码」后会出现在这里。")];
    _emptyLabel.font = [NSFont systemFontOfSize:12];
    _emptyLabel.textColor = [NSColor secondaryLabelColor];
    _emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:_emptyLabel];

    NSButton *copy = [NSButton buttonWithTitle:L(@"拷贝密码") target:self action:@selector(copyClicked:)];
    copy.bezelStyle = NSBezelStyleRounded;
    copy.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:copy];

    NSButton *forget = [NSButton buttonWithTitle:L(@"忘记") target:self action:@selector(forgetClicked:)];
    forget.bezelStyle = NSBezelStyleRounded;
    forget.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:forget];

    [NSLayoutConstraint activateConstraints:@[
        [hint.topAnchor constraintEqualToAnchor:c.topAnchor constant:12],
        [hint.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:14],
        [sv.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:8],
        [sv.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:14],
        [sv.trailingAnchor constraintEqualToAnchor:c.trailingAnchor constant:-14],
        [sv.bottomAnchor constraintEqualToAnchor:copy.topAnchor constant:-12],
        [copy.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:14],
        [copy.bottomAnchor constraintEqualToAnchor:c.bottomAnchor constant:-14],
        [forget.leadingAnchor constraintEqualToAnchor:copy.trailingAnchor constant:8],
        [forget.centerYAnchor constraintEqualToAnchor:copy.centerYAnchor],
        [_emptyLabel.centerXAnchor constraintEqualToAnchor:c.centerXAnchor],
        [_emptyLabel.centerYAnchor constraintEqualToAnchor:sv.centerYAnchor],
    ]];

    [self reloadAccounts];
    return self;
}

- (void)showVaultAndActivate
{
    [self reloadAccounts];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)reloadAccounts
{
    [_accounts removeAllObjects];
    [_accounts addObjectsFromArray:Z7KeychainAllAccounts()];
    [_table reloadData];
    _emptyLabel.hidden = _accounts.count > 0;
}

/// 默认鉴权闸：有生物识别就走 Touch ID；没有（老 Mac / 外接键盘）直接放行。
/// 鉴权失败（用户取消）就是不放行，不降级弹密码框——钥匙串 ACL 已经兜底。
- (void)defaultAuthGate:(NSString *)reason done:(void (^)(BOOL))done
{
    LAContext *ctx = [[LAContext alloc] init];
    NSError *err = nil;
    if ([ctx canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:&err]) {
        [ctx evaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics
            localizedReason:reason ?: kVaultCopyAuthReason
                      reply:^(BOOL ok, NSError *e) { done(ok); }];
        return;
    }
    done(YES);
}

- (void)copyClicked:(id)sender
{
    NSInteger row = _table.clickedRow >= 0 ? _table.clickedRow : _table.selectedRow;
    [self copyPasswordForRow:row];
}

- (void)copyPasswordForRow:(NSInteger)row
{
    if (row < 0 || row >= (NSInteger)_accounts.count) { NSBeep(); return; }
    NSString *account = _accounts[(NSUInteger)row];

    if (!self.authGate) self.authGate = ^(NSString *reason, void (^done)(BOOL)) {
        [self defaultAuthGate:reason done:done];
    };
    __weak typeof(self) weakSelf = self;
    self.authGate(kVaultCopyAuthReason, ^(BOOL ok) {
        if (!ok) return;
        NSString *pw = Z7KeychainLoadPassword(account);
        if (!pw) {
            // 钥匙串里没了（用户在别处删了）：刷新列表，别给一张空剪贴板。
            [weakSelf reloadAccounts];
            NSBeep();
            return;
        }
        [NSPasteboard.generalPasteboard clearContents];
        [NSPasteboard.generalPasteboard setString:pw forType:NSPasteboardTypeString];
    });
}

- (void)forgetClicked:(id)sender
{
    NSInteger row = _table.clickedRow >= 0 ? _table.clickedRow : _table.selectedRow;
    if (row < 0 || row >= (NSInteger)_accounts.count) { NSBeep(); return; }
    Z7KeychainForgetPassword(_accounts[(NSUInteger)row]);
    [self reloadAccounts];
}

#pragma mark 表格

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv
{
    return (NSInteger)_accounts.count;
}

- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)col row:(NSInteger)row
{
    if (row < 0 || row >= (NSInteger)_accounts.count) return nil;
    NSString *account = _accounts[(NSUInteger)row];

    NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    NSImageView *img = [[NSImageView alloc] initWithFrame:NSZeroRect];
    img.image = [NSWorkspace.sharedWorkspace iconForFile:account];
    img.imageScaling = NSImageScaleProportionallyUpOrDown;
    img.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:img];

    NSTextField *name = [NSTextField labelWithString:account.lastPathComponent];
    name.font = [NSFont systemFontOfSize:13];
    name.lineBreakMode = NSLineBreakByTruncatingMiddle;
    name.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:name];

    NSTextField *path = [NSTextField labelWithString:account];
    path.font = [NSFont systemFontOfSize:10];
    path.textColor = [NSColor secondaryLabelColor];
    path.lineBreakMode = NSLineBreakByTruncatingMiddle;
    path.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:path];

    [NSLayoutConstraint activateConstraints:@[
        [img.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4],
        [img.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        [img.widthAnchor constraintEqualToConstant:22],
        [img.heightAnchor constraintEqualToConstant:22],
        [name.leadingAnchor constraintEqualToAnchor:img.trailingAnchor constant:8],
        [name.topAnchor constraintEqualToAnchor:cell.topAnchor constant:3],
        [path.leadingAnchor constraintEqualToAnchor:name.leadingAnchor],
        [path.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:1],
        [path.trailingAnchor constraintLessThanOrEqualToAnchor:cell.trailingAnchor constant:-8],
        [name.trailingAnchor constraintLessThanOrEqualToAnchor:cell.trailingAnchor constant:-8],
    ]];
    cell.textField = name;
    return cell;
}

@end
