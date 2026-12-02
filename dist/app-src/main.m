// main.m — 7-Zip for macOS
//
// 原生 AppKit 前端。引擎**内嵌**在进程内：所有归档操作都通过 ObjC++ 桥接层
// （SevenZipEngineObjC）调用 lib7z.dylib，不再派生 7zz 子进程。
//
// 架构要点（对应技术方案章节）：
//   * §1.3 表现层保持 AppKit、仅替换引擎调用方式：本文件是 ObjC 薄表现层，
//     不接触任何 C++ 符号。
//   * §7.1 主线程红线：所有引擎调用都是同步阻塞的，一律放在串行
//     NSOperationQueue 上执行，主线程只做 UI。
//   * §7.2 进度节流：引擎回调可能每毫秒触发，按 50–100ms 节流后才派发主线程。
//   * §7.3 取消双路径：协作式取消（回调 IsCanceled + requestCancel，
//     引擎每处理一个条目检查一次）+ 覆盖式兜底（任务结束后统一收敛状态）。
//   * §7.4 无进度超时：超过 5 分钟没有任何进度回调即判定卡死并取消。
//   * §6   归档树：NSOutlineView 八列、排序、搜索、右键菜单、拖出、空格预览。
//   * §5.1 配置面板全字段映射到 Z7CompressionOptions。
//   * §8.2 安全：临时文件登记与 SIGTERM 清理；密码字段在任务结束后立即清空。
//
// Build: see dist/app-src/build_app.sh

#import <AppKit/AppKit.h>
// QLPreviewPanel 属于 QuickLookUI.framework（不是 QuickLook.framework 的
// QLThumbnail/QLGenerator 那一套），macOS 上的空格预览面板在这里。
#import <QuickLookUI/QuickLookUI.h>
// 长任务的完成告知（通知中心）。系统 10.14+ 自带，部署目标 11.0 覆盖得住；
// 运行时若不可用会自动降级，见 Z7SystemFeedback 里的探测。
#import <UserNotifications/UserNotifications.h>
#import <signal.h>
#import <unistd.h>
#import <stdlib.h>
#import <errno.h>
// removexattr：Flow 的「快速安装」在用户显式开启后移除 com.apple.quarantine。
#import <sys/xattr.h>
#import <Security/Security.h>
// class_addMethod / class_getInstanceMethod：菜单栏图标要在本进程内给
// NSStatusBarButton 补上拖放方法，理由见「菜单栏状态图标」一节。
#import <objc/runtime.h>

#import "SevenZipEngineObjC.h"
#import "Z7StatusItem.h"
#import "Z7FileBox.h"
#import "Z7PasswordVault.h"
#import "Z7ListContextMenu.h"
#import "Z7CompressionPrefs.h"
#import "Z7OutlineView.h"
#import "Z7FileKind.h"
#import "Z7Geometry.h"
#import "Z7HoverPreview.h"
#import "Z7Flow.h"
#import "Z7PurposePresets.h"
#import "Z7Keychain.h"
#import "Z7Theme.h"
#import "Z7MiniWindow.h"
#import "Z7WelcomeWindow.h"
#import "Z7SettingsWindow.h"
#import "Z7Temp.h"
#import "Z7IconItem.h"

// 界面文案的本地化入口。
//
// key 用**中文原文**，开发区域设为 zh-Hans：漏配翻译时的回退目标就是中文，
// 于是界面对中文用户永远正确（失败模式安全）。en.lproj/Localizable.strings
// 只需提供「中文 → 英文」映射，zh-Hans 侧不需要字符串表。
#define L(s) NSLocalizedString(s, nil)

#pragma mark - 常量与小工具

/// 无进度超时（技术方案 §7.4）：5 分钟
static const NSTimeInterval kNoProgressTimeout = 300.0;
/// 进度节流间隔（技术方案 §7.2）：50ms
static const NSTimeInterval kProgressThrottle = 0.05;

/// 「快速安装」：安装 .app 时移除 com.apple.quarantine。
/// 默认关闭，必须由用户在应用菜单里显式开启——移除隔离属性会削弱系统的
/// 首次运行审查，这个决定不能替用户做。
static NSString * const kZ7QuickInstallKey = @"Z7QuickInstall";

/// 引擎调用的全局锁。
///
/// 多窗口架构下每个窗口有自己的任务队列，但**引擎本身不是为并发会话设计的**：
/// 整个 SevenZipEngine.cpp 里没有任何跨调用的互斥原语（只有任务自己的取消标志是
/// atomic），而格式注册表、编解码器表一类全局状态是首次访问时惰性初始化的——两个
/// 线程同时踏进那条路径就是在赌运气。7-Zip 的 COM 接口也从未声明线程安全。
///
/// 所以这里做全局串行：窗口、界面、任务队列都是并行的，真到调用引擎那一刻排成一列。
/// 用户仍然可以在任意窗口随时发起操作（不必等前一个任务结束），也能在别的窗口浏览
/// 已经载入的归档——那不需要引擎。付出的是「同一时刻只有一个引擎任务在跑」，换来的是
/// 不必赌上游库的线程安全。
static NSLock *Z7EngineLock(void)
{
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSLock alloc] init]; });
    return lock;
}

static NSString *HumanSize(unsigned long long n, BOOL hasValue, BOOL isFolder)
{
    if (isFolder || !hasValue) return @"—";
    if (n < 1024) return [NSString stringWithFormat:@"%llu B", n];
    double v = (double)n;
    NSArray *u = @[@"KB", @"MB", @"GB", @"TB", @"PB"];
    NSUInteger i = 0;
    v /= 1024.0;
    while (v >= 1024.0 && i + 1 < u.count) { v /= 1024.0; i++; }
    return [NSString stringWithFormat:@"%.1f %@", v, u[i]];
}

static NSString *HumanRatio(double r)
{
    if (r < 0) return @"—";
    return [NSString stringWithFormat:@"%.0f%%", r * 100.0];
}

static NSString *DateText(NSDate *d)
{
    if (!d) return @"—";
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm";
    });
    return [fmt stringFromDate:d];
}

#pragma mark - 最近打开的归档

/// 「最近使用」列表存在 UserDefaults 里。
///
/// 应用自己的「文件 › 打开最近使用」与程序坞右键菜单都读这份列表，**不用**
/// NSDocumentController 的 recentDocumentURLs 去喂它们：那是给 NSDocument 架构
/// 准备的，本应用不是 document-based（窗口与控制器自管），拿它填菜单只会得到
/// 一个永远为空的菜单。两条线各司其职：
///   * 本文件里的数组 → 应用自己的两个菜单（可控顺序、可控条数、可清除）；
///   * Z7NoteRecentPath 里顺带调用的 noteNewRecentDocumentURL: → 只为了让归档
///     同时出现在系统「苹果菜单 › 最近使用的项目」里（那是系统自己维护的列表，
///     应用只能投递、不能读改）。
static NSString * const kZ7RecentKey = @"Z7RecentArchives";
static const NSUInteger kZ7RecentLimit = 10;

// 「压缩选项」面板的持久化键、出厂值与级别映射都在 Z7CompressionPrefs.{h,m} 里。
//
// 为什么需要持久化：控件初值是硬编码的（formatPop 选第一项、滑杆拨到「正常」…），
// currentOptions 每次都新建一个对象只从控件现读，于是**关掉再开就全部回到默认**，
// 用户每次都要重设一遍。现在把面板状态存进应用自己的域，重启后照原样恢复。
//
// 为什么单独成文件：那边是纯数据、不依赖 AppKit，objc-test 能直接链接并断言
// 「键与默认值一一对应」这类前提——它们的失败模式全是静默的。

#pragma mark 界面语言

// 界面语言覆盖。语言表是在**进程启动时**挑定的（NSLocalizedString 之后查的就是
// 那一张），运行期改不了，所以这里做的只是「写下选择 + 提示重启」。
//
// macOS 的正规做法是让用户在「系统设置 › 通用 › 语言与地区 › 应用程序」里为单个
// 应用指定语言，但那条路对国内用户几乎没有可发现性——此前只能靠
// `defaults write org.7-zip.macos.app AppleLanguages -array en` 这种命令行操作。
static NSString * const kZ7LanguageKey = @"AppleLanguages";

/// 用户在本应用里**显式选定**的语言；nil 表示未选过、跟随系统。
///
/// ⚠️ 必须用 persistentDomainForName: 去读本应用自己的域。直接
/// `[d objectForKey:@"AppleLanguages"]` 永远拿得到一个非 nil 数组——系统会把全局
/// 语言偏好注入读取路径。于是「没设过（跟随系统）」和「显式选了中文」在读取侧
/// 完全同形，菜单勾选态永远标不对。
static NSString *Z7LanguageOverride(void)
{
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if (!bid.length) return nil;
    // setObject:forKey: 之后 persistentDomainForName: 可能仍返回写盘前的快照，
    // 先冲一次，保证刚点完菜单读回来就是新值。
    [[NSUserDefaults standardUserDefaults] synchronize];
    NSDictionary *mine = [[NSUserDefaults standardUserDefaults] persistentDomainForName:bid];
    id v = mine[kZ7LanguageKey];
    if (![v isKindOfClass:NSArray.class] || ![(NSArray *)v count]) return nil;
    NSString *first = [(NSArray *)v firstObject];
    return [first isKindOfClass:NSString.class] ? first : nil;
}

/// 写入语言选择；lang 为 nil / 空 表示清除覆盖、回到跟随系统。
static void Z7SetLanguageOverride(NSString *lang)
{
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (!lang.length) [d removeObjectForKey:kZ7LanguageKey];
    else [d setObject:@[lang] forKey:kZ7LanguageKey];
    [d synchronize];
}

/// 覆盖值 → 菜单 tag（0 跟随系统 / 1 简体中文 / 2 English）。
static NSInteger Z7LanguageMenuTag(void)
{
    NSString *cur = Z7LanguageOverride();
    if (!cur.length) return 0;
    return [cur hasPrefix:@"zh"] ? 1 : 2;
}

static NSArray<NSString *> *Z7RecentPaths(void)
{
    NSArray *a = [[NSUserDefaults standardUserDefaults] arrayForKey:kZ7RecentKey];
    return [a isKindOfClass:NSArray.class] ? a : @[];
}

static void Z7NoteRecentPath(NSString *path)
{
    if (!path.length) return;
    NSMutableArray<NSString *> *a = [Z7RecentPaths() mutableCopy];
    [a removeObject:path];      // 重复打开同一个归档时把它提到最前，而不是留两条
    [a insertObject:path atIndex:0];
    while (a.count > kZ7RecentLimit) [a removeLastObject];
    [[NSUserDefaults standardUserDefaults] setObject:a forKey:kZ7RecentKey];

    // 同时投递给系统，让归档出现在「苹果菜单 › 最近使用的项目」——这是 macOS
    // 上跨应用统一的最近文件入口，用户在那里就能直接选中它。
    [[NSDocumentController sharedDocumentController]
        noteNewRecentDocumentURL:[NSURL fileURLWithPath:path]];
}

static void Z7ForgetRecentPath(NSString *path)
{
    if (!path.length) return;
    NSMutableArray<NSString *> *a = [Z7RecentPaths() mutableCopy];
    [a removeObject:path];
    [[NSUserDefaults standardUserDefaults] setObject:a forKey:kZ7RecentKey];
}

static void Z7ClearRecentPaths(void)
{
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kZ7RecentKey];
    [[NSDocumentController sharedDocumentController] clearRecentDocuments:nil];
}

#pragma mark - 归档密码的钥匙串存取

/// 记住加密归档的密码（只在用户于密码框里显式勾选时才写入）。
///
/// 这是「密码不落盘」的一处显式例外：勾选才落登录钥匙串，不勾选连条目都不建；
/// 若发现记住的密码已被拒，会立刻删掉该条目，不留下错密码反复白试。
///
/// 服务名与 App 标识一致，账户名取归档的标准化路径。注意 ad-hoc 签名没有固定的
/// 团队标识，重新构建后首次读取会由系统询问一次授权（点「始终允许」后不再打扰）；
/// 换成 Developer ID 正式签名即可消除该提示。
///
/// 实现已搬到 Z7Keychain.{h,m}：Mini 浮层与完整工作区都要用同一份，两处各存一份
/// 会导致「小窗记住了密码、放大后又要输一遍」。

static void Z7SignalHandler(int sig)
{
    // 信号处理器里只能调用异步信号安全的函数；removeItemAtPath 并不安全，
    // 因此这里只做最基本的事：尽力清空登记表已不可行，改为交给 atexit
    // 与下一次启动的残留扫描。这里保留 _exit 以避免半途状态被写回。
    (void)sig;
    _exit(128 + sig);
}

#pragma mark - 系统级任务反馈（程序坞徽标 / 通知 / 提示音）

/// 把「长任务在跑 / 跑完了 / 失败了」告诉系统和用户。
///
/// 为什么需要它：引擎调用是同步阻塞的，压缩几个 GB 会跑好几分钟。用户不会一直盯着
/// 窗口，切走之后如果没有反馈，就只能反复切回来查看——这不是 macOS 应用该有的样子。
/// 系统有三条现成的通道，这里按「打扰程度」从轻到重使用：
///
///   * 程序坞徽标（badgeLabel）——不打断、随时可见：单任务报百分比，多任务报任务数；
///   * 请求注意（requestUserAttention:）——图标弹跳，把用户叫回来；
///   * 通知中心——用户人已经在别的应用里时的正式告知。
///
/// 通知中心这一条在 ad-hoc 签名下不保证可用：UNUserNotificationCenter 拿不到有效的
/// bundle 代理时会直接抛异常。因此整条路径都带探测与降级，失败即永久退回
/// 「弹跳 + 提示音」——那两条在任何签名状态下都有效。
@interface Z7SystemFeedback : NSObject

+ (instancetype)shared;

/// 任务开始：程序坞徽标进入忙碌态。
- (void)taskBegan;
/// 任务进度（0.0–1.0；负数表示进度未知）。只在单任务时更新徽标。
- (void)taskProgress:(double)fraction;
/// 任务结束。仅当应用不在前台时才提醒——用户就在眼前时弹跳与通知都只是干扰。
- (void)taskEndedWithTitle:(NSString *)title success:(BOOL)ok;

@end

@implementation Z7SystemFeedback {
    NSInteger _running;      // 正在跑的任务数（多窗口架构下可能 > 1）
    NSInteger _lastPercent;  // 徽标上最后一次显示的整数百分比
    BOOL _probed;
    BOOL _notificationsUsable;
}

+ (instancetype)shared
{
    static Z7SystemFeedback *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[Z7SystemFeedback alloc] init]; });
    return s;
}

- (instancetype)init
{
    self = [super init];
    if (self) _lastPercent = NSNotFound;
    return self;
}

#pragma mark 程序坞徽标

- (void)taskBegan
{
    _running++;
    _lastPercent = NSNotFound;
    [self refreshBadge];
    [self prepareNotificationsIfNeeded];
}

- (void)taskProgress:(double)fraction
{
    if (_running != 1) return;      // 多任务并行时徽标改报任务数，见 refreshBadge
    if (fraction < 0.0) return;
    NSInteger pct = (NSInteger)(fraction * 100.0);
    // 只在整数百分比变化时碰程序坞。进度回调按毫秒级触发，不节流会把 Dock 拖垮。
    if (pct == _lastPercent) return;
    _lastPercent = pct;
    [self refreshBadge];
}

- (void)taskEndedWithTitle:(NSString *)title success:(BOOL)ok
{
    if (_running > 0) _running--;
    _lastPercent = NSNotFound;
    [self refreshBadge];

    if (NSApp.isActive) return;     // 用户就在本应用里看着，不需要任何提醒

    if (ok) {
        // 成功：图标跳一下就够了，不要缠着用户。
        [NSApp requestUserAttention:NSInformationalRequest];
    } else {
        // 失败：需要用户回来处理，所以持续弹跳 + 系统警告音。
        NSBeep();
        [NSApp requestUserAttention:NSCriticalRequest];
    }
    [self postNotification:title success:ok];
}

- (void)refreshBadge
{
    NSDockTile *tile = NSApp.dockTile;
    if (!tile) return;
    if (_running <= 0) { tile.badgeLabel = nil; return; }
    // 并发多个任务时百分比没有意义，改报任务数；单个任务时百分比信息量更大。
    tile.badgeLabel = (_running == 1 && _lastPercent != NSNotFound)
        ? [NSString stringWithFormat:@"%ld%%", (long)_lastPercent]
        : [NSString stringWithFormat:@"%ld", (long)_running];
}

#pragma mark 通知中心（可用性探测 + 降级）

- (void)prepareNotificationsIfNeeded
{
    if (_probed) return;
    _probed = YES;
    @try {
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        if (!center) return;
        _notificationsUsable = YES;
        // 授权对话框由系统只在首次弹一次。放在「用户刚发起一个任务」时请求，
        // 比在启动瞬间请求更有上下文。
        [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                              completionHandler:^(BOOL granted, NSError *err) {
            (void)granted; (void)err;   // 未授权时后续请求被系统静默丢弃，属可接受降级
        }];
    } @catch (NSException *ex) {
        // 未签名构建下 currentNotificationCenter 会抛 NSInternalInconsistencyException。
        _notificationsUsable = NO;
    }
}

- (void)postNotification:(NSString *)title success:(BOOL)ok
{
    if (!_notificationsUsable) return;
    UNMutableNotificationContent *c = [[UNMutableNotificationContent alloc] init];
    c.title = ok ? @"任务已完成" : @"任务失败";
    c.body = title.length ? title : @"7-Zip";
    if (!ok) c.sound = [UNNotificationSound defaultSound];

    UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:
        [NSString stringWithFormat:@"org.7-zip.macos.app.task.%ld",
         (long)([[NSDate date] timeIntervalSince1970] * 1000)] content:c trigger:nil];
    @try {
        [[UNUserNotificationCenter currentNotificationCenter]
            addNotificationRequest:req withCompletionHandler:^(NSError *err) { (void)err; }];
    } @catch (NSException *ex) {
        _notificationsUsable = NO;
    }
}

@end

#pragma mark - 归档树节点（§6.2 数据模型）

@interface Z7Node : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;         // 归档内完整路径
@property (nonatomic, assign) BOOL isDirectory;
@property (nonatomic, assign) BOOL isSymLink;
@property (nonatomic, copy) NSString *linkTarget;

@property (nonatomic, assign) BOOL hasSize;
@property (nonatomic, assign) unsigned long long size;
@property (nonatomic, assign) BOOL hasPacked;
@property (nonatomic, assign) unsigned long long packed;
@property (nonatomic, assign) double ratio;         // <0 表示不可计算

@property (nonatomic, strong) NSDate *modified;
@property (nonatomic, copy) NSString *method;
@property (nonatomic, assign) BOOL encrypted;

// 技术列（CRC / 属性）默认隐藏在「显示列」菜单之后，因此这两串改为按需计算：
// 建树时为十万条目预先构造它们，会白白常驻十几 MB（实测每条约 190 B）。
// 原始值用标量保存，成本只是两个 uint32 + 两个 BOOL。
@property (nonatomic, assign) BOOL hasCRC;
@property (nonatomic, assign) uint32_t crc;
@property (nonatomic, assign) BOOL hasAttributes;
@property (nonatomic, assign) uint32_t attributes;
@property (nonatomic, readonly, copy) NSString *crcText;
@property (nonatomic, readonly, copy) NSString *attributeText;

@property (nonatomic, strong) NSMutableArray<Z7Node *> *children;
@property (nonatomic, weak) Z7Node *parent;
@property (nonatomic, assign) uint32_t index;       // 引擎条目索引（目录为合成节点）
@end

@implementation Z7Node {
    NSString *_crcTextCache;
    NSString *_attributeTextCache;
}

- (instancetype)init
{
    if ((self = [super init])) { _children = [NSMutableArray array]; _ratio = -1; }
    return self;
}

/// CRC 十六进制串：只有真的被显示（或按 CRC 排序）时才构造。
- (NSString *)crcText
{
    if (_crcTextCache) return _crcTextCache;
    _crcTextCache = self.hasCRC ? [NSString stringWithFormat:@"%08X", self.crc] : @"";
    return _crcTextCache;
}

/// ls -l 风格属性串：同样惰性。分支与引擎侧 Z7Item 保持一致，
/// 无属性位时目录给占位串、其余为空。
- (NSString *)attributeText
{
    if (_attributeTextCache) return _attributeTextCache;
    if (self.hasAttributes) {
        _attributeTextCache = [Z7Item attributeTextFromMode:self.attributes
                                               isDirectory:self.isDirectory
                                                 isSymLink:self.isSymLink];
    } else {
        _attributeTextCache = self.isDirectory ? @"d---------" : @"";
    }
    return _attributeTextCache;
}

/// 显示名：目录 / 符号链接带后缀提示（§6.2）
- (NSString *)displayName
{
    if (self.isSymLink && self.linkTarget.length) {
        return [NSString stringWithFormat:@"%@ → %@", self.name, self.linkTarget];
    }
    return self.name ?: @"";
}

@end

#pragma mark - 树构建

/// 递归补出缺失的祖先目录节点（部分归档不显式存储目录条目）。
/// 返回该路径对应的节点；若它是顶层则同时挂到 roots。
static Z7Node *Z7EnsureAncestor(NSMutableDictionary<NSString *, Z7Node *> *byPath,
                               NSMutableArray<Z7Node *> *roots,
                               NSString *path)
{
    Z7Node *n = byPath[path];
    if (n) return n;
    n = [[Z7Node alloc] init];
    n.path = path;
    n.name = [path lastPathComponent];
    n.isDirectory = YES;
    n.index = UINT32_MAX;
    byPath[path] = n;

    NSRange slash = [path rangeOfString:@"/" options:NSBackwardsSearch];
    if (slash.location == NSNotFound) {
        [roots addObject:n];
    } else {
        Z7Node *parent = Z7EnsureAncestor(byPath, roots, [path substringToIndex:slash.location]);
        n.parent = parent;
        [parent.children addObject:n];
    }
    return n;
}

/// 由引擎的条目表直接构建层级树。归档内路径以 '/' 分隔。
///
/// 这里逐条向引擎取（Z7Archive.getItem 是对已打开条目表的 O(1) 访问），而不是先
/// allItems 攒一份完整数组：十万条目那份 Z7Item 数组实测占 ~58 MB，而建树只是
/// 一条条过一遍。按块自动释放后，打开大归档的峰值内存里就只剩树本身。
static NSArray<Z7Node *> *BuildTree(Z7Archive *archive, NSUInteger count)
{
    NSMutableDictionary<NSString *, Z7Node *> *byPath =
        [NSMutableDictionary dictionaryWithCapacity:count];
    NSMutableArray<Z7Node *> *roots = [NSMutableArray array];

    // 第一遍：为每条真实条目建立节点
    for (uint32_t i = 0; i < count; i++) {
        @autoreleasepool {
            Z7Item *it = [archive itemAtIndex:i];
            if (it.path.length) {
                Z7Node *n = [[Z7Node alloc] init];
                n.path = it.path;
                n.name = it.name.length ? it.name : it.path;
                n.isDirectory = it.isDirectory;
                n.isSymLink = it.isSymLink;
                n.linkTarget = it.linkTarget;
                n.hasSize = it.hasSize;
                n.size = it.size;
                n.hasPacked = it.hasPackedSize;
                n.packed = it.packedSize;
                n.ratio = it.compressionRatio;
                n.modified = it.modificationDate;
                n.method = it.method;
                n.encrypted = it.encrypted;
                n.index = it.index;
                // 技术列只复制原始标量：这里若去取 it.crcText / it.attributeText，
                // 会当场触发引擎侧的惰性 getter 把串造出来，惰性化就白做了。
                n.hasCRC = it.hasCRC;
                n.crc = it.crc;
                n.hasAttributes = it.hasAttributes;
                n.attributes = it.attributes;
                byPath[it.path] = n;
            }
        }
    }

    // 第二遍：连接父子关系。
    //
    // 遍历路径字典的键快照：它天然按路径去重（归档内允许同名条目），配合
    // Z7EnsureAncestor 的递归补全，处理顺序无关紧要。这里刻意不建「路径 -> 父路径」
    // 的中间表——那要给十万条路径各留一个字符串；切分出的临时串都在 autoreleasepool
    // 里就地释放。
    for (NSString *path in [byPath allKeys]) {
        Z7Node *n = byPath[path];
        NSRange slash = [path rangeOfString:@"/" options:NSBackwardsSearch];
        if (slash.location == NSNotFound) {
            [roots addObject:n];
            continue;
        }
        Z7Node *parent = Z7EnsureAncestor(byPath, roots, [path substringToIndex:slash.location]);
        n.parent = parent;
        [parent.children addObject:n];
    }

    // 排序：目录优先，其余按名称（§6.3 默认排序）
    NSComparator cmp = ^NSComparisonResult(Z7Node *a, Z7Node *b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? NSOrderedAscending : NSOrderedDescending;
        return [a.name localizedStandardCompare:b.name];
    };
    // 用显式栈做层序排序，避免递归 block 自捕获（ARC 下会报 retain cycle）
    NSMutableArray<Z7Node *> *stack = [NSMutableArray arrayWithArray:roots];
    while (stack.count) {
        Z7Node *n = stack.lastObject;
        [stack removeLastObject];
        [n.children sortUsingComparator:cmp];
        [stack addObjectsFromArray:n.children];
    }
    [roots sortUsingComparator:cmp];
    return roots;
}

#pragma mark - 任务对象（§7 任务层）

typedef NS_ENUM(NSInteger, Z7TaskKind) {
    Z7TaskKindOpen = 0,
    Z7TaskKindExtract,
    Z7TaskKindTest,
    Z7TaskKindCreate,
    Z7TaskKindAdd,
    Z7TaskKindRemove,
    Z7TaskKindRename,
};

@interface Z7Task : NSObject <Z7Callback>

@property (nonatomic, assign) Z7TaskKind kind;
@property (nonatomic, copy) NSString *title;

@property (nonatomic, copy) NSString *archivePath;
@property (nonatomic, copy) NSArray<NSNumber *> *indices;   // extract / test（nil = 全部）
@property (nonatomic, copy) NSString *destDir;              // extract
@property (nonatomic, copy) NSArray<NSString *> *inputPaths; // create / add
@property (nonatomic, copy) NSArray<NSString *> *arcPaths;   // remove
/// 归档内改名的目标路径（rename）；旧路径在 arcPaths[0]
@property (nonatomic, copy) NSString *renameNewPath;
@property (nonatomic, strong) Z7CompressionOptions *options;
@property (nonatomic, assign) BOOL replaceExisting;
@property (nonatomic, assign) BOOL testMode;
@property (nonatomic, assign) Z7ClashPolicy clash;
/// 建包成功后立即用同一个引擎回读校验一遍（面板上的「验证压缩完整性」）
@property (nonatomic, assign) BOOL verifyAfterCreate;

/// 打开 / 列表类任务的结果回传
@property (nonatomic, strong) Z7Archive *archiveOut;
@property (nonatomic, copy) NSArray<NSNumber *> *statsOut;
@property (nonatomic, assign) BOOL headerEncryptedOut;

@property (nonatomic, copy) void (^onProgress)(Z7Progress *p);
@property (nonatomic, copy) void (^onLog)(NSString *msg, Z7LogLevel level);
@property (nonatomic, copy) void (^onFinish)(BOOL ok, NSError *error);

@property (atomic, assign) BOOL cancelRequested;
@property (atomic, assign, readonly) BOOL timedOut;

- (void)requestCancel;
- (BOOL)execute:(NSError **)error;

@end

@interface Z7Task () {
    int64_t _lastProgressTick;      // 基于 mach_absolute_time 的节流基准
    NSTimeInterval _lastProgressAt; // 最近一次进度回调的时间（判超时）
    BOOL _didTimeout;
}
@property (nonatomic, strong) Z7Archive *archive;
@property (nonatomic, strong) NSLock *stateLock;
@property (nonatomic, strong) dispatch_source_t watchdog;
@end

@implementation Z7Task

- (instancetype)init
{
    if ((self = [super init])) {
        _stateLock = [[NSLock alloc] init];
        _cancelRequested = NO;
        _didTimeout = NO;
        _clash = Z7ClashPolicyOverwrite;
        _lastProgressAt = [NSDate timeIntervalSinceReferenceDate];
    }
    return self;
}

- (BOOL)timedOut { return _didTimeout; }

#pragma mark 取消（§7.3 协作式）

- (void)requestCancel
{
    self.cancelRequested = YES;
    // 把取消直接下推到引擎：extract/add/remove 会在条目边界检查该标志
    Z7Archive *a = self.archive;
    if (a) [a requestCancel];
}

#pragma mark 看门狗（§7.4 无进度超时）

- (void)startWatchdog
{
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    uint64_t interval = (uint64_t)(15ull * NSEC_PER_SEC);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval),
                              interval, (uint64_t)(1ull * NSEC_PER_SEC));
    __weak Z7Task *weakSelf = self;
    dispatch_source_set_event_handler(t, ^{
        Z7Task *me = weakSelf;
        if (!me) return;
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        NSTimeInterval idle = now - me->_lastProgressAt;
        if (idle > kNoProgressTimeout && !me.cancelRequested) {
            me->_didTimeout = YES;
            [me requestCancel];
            if (me.onLog) me.onLog(@"超过 5 分钟无进度，已自动停止", Z7LogLevelError);
        }
    });
    self.watchdog = t;
    dispatch_resume(t);
}

- (void)stopWatchdog
{
    if (self.watchdog) {
        dispatch_source_cancel(self.watchdog);
        self.watchdog = nil;
    }
}

#pragma mark Z7Callback（引擎内部线程调用，不得做 UI）

- (void)engineProgress:(Z7Progress *)p
{
    _lastProgressAt = [NSDate timeIntervalSinceReferenceDate];
    // §7.2 节流：50ms 或到达终点才派发，避免高频回调淹掉主线程
    int64_t now = (int64_t)([NSDate timeIntervalSinceReferenceDate] * 1000.0);
    BOOL final = (p.total > 0 && p.completed >= p.total);
    NSLock *l = self.stateLock;
    [l lock];
    BOOL allow = (now - _lastProgressTick) >= (int64_t)(kProgressThrottle * 1000.0) || final;
    if (allow) _lastProgressTick = now;
    [l unlock];
    if (allow && self.onProgress) self.onProgress(p);
}

- (BOOL)engineIsCanceled
{
    return self.cancelRequested;
}

- (NSString *)enginePasswordForRetry:(BOOL)retry
{
    // 重试时返回 nil 以终止循环：应用层的密码来自用户输入，
    // 后台线程不应弹窗。密码错误会以明确的错误信息回到 UI。
    if (retry) return nil;
    return (self.options.password.length ? self.options.password : nil);
}

- (void)engineLog:(NSString *)message level:(Z7LogLevel)level
{
    if (self.onLog) self.onLog(message, level);
}

#pragma mark 执行

- (BOOL)execute:(NSError **)error
{
    [self startWatchdog];
    BOOL ok = NO;
    NSError *localError = nil;

    switch (self.kind) {
        case Z7TaskKindOpen:     ok = [self runOpen:&localError];    break;
        case Z7TaskKindExtract:  ok = [self runExtract:&localError]; break;
        case Z7TaskKindTest:     ok = [self runTest:&localError];    break;
        case Z7TaskKindCreate:   ok = [self runCreate:&localError];  break;
        case Z7TaskKindAdd:      ok = [self runAdd:&localError];     break;
        case Z7TaskKindRemove:   ok = [self runRemove:&localError];  break;
        case Z7TaskKindRename:   ok = [self runRename:&localError];  break;
    }

    [self stopWatchdog];
    self.archive = nil;   // 释放对归档的引用，便于原子替换后的文件被回收

    if (!ok && !localError) {
        localError = [NSError errorWithDomain:Z7ErrorDomain code:-1 userInfo:
                      @{NSLocalizedDescriptionKey: (self.timedOut ? @"任务超时被中止" : @"操作已取消")}];
    }
    // 取消/超时不是"失败"，但必须让 UI 知道结果不可信
    if (ok && (self.cancelRequested || self.timedOut)) ok = NO;

    if (error) *error = localError;
    return ok;
}

- (BOOL)runOpen:(NSError **)error
{
    Z7Archive *a = [Z7Archive openPath:self.archivePath
                              password:(self.options.password.length ? self.options.password : nil)
                              callback:self error:error];
    if (!a) return NO;
    self.archive = a;
    // archiveOut 是结果回传通道：execute: 结束时会清掉 self.archive（任务内部引用，
    // 用完即清），但调用方还要拿这份归档逐条取条目建树，所以另存一份引用。
    self.archiveOut = a;
    self.headerEncryptedOut = a.headerEncrypted;
    // 不再在这里 allItems 攒一份完整条目数组：条目改由调用方建树时逐条向
    // 这份 archive 取（见 BuildTree），十万条目因此省下约 58 MB 峰值内存。
    // 打开只是读元数据，取消请求要即时生效
    if (self.cancelRequested) {
        if (error) *error = [NSError errorWithDomain:Z7ErrorDomain code:-1 userInfo:
                             @{NSLocalizedDescriptionKey: @"已取消"}];
        return NO;
    }
    return YES;
}

- (BOOL)runExtract:(NSError **)error
{
    Z7Archive *a = [Z7Archive openPath:self.archivePath
                              password:(self.options.password.length ? self.options.password : nil)
                              callback:self error:error];
    if (!a) return NO;
    self.archive = a;

    BOOL ok = [a extractItems:self.indices
                           to:self.destDir
                     testMode:self.testMode
                        clash:self.clash
                  atomicFiles:YES
                  createLinks:YES
                     callback:self
                        error:error];
    Z7ExtractStats *st = a.lastStats;
    self.statsOut = @[@(st.errors), @(st.wrongPassword), @(st.unsafeEntries),
                      @(st.skipped), @(st.symLinks), @(st.bytes)];
    return ok;
}

- (BOOL)runTest:(NSError **)error
{
    self.testMode = YES;
    return [self runExtract:error];
}

- (BOOL)runCreate:(NSError **)error
{
    if (![Z7Engine createArchive:self.archivePath
                       fromPaths:self.inputPaths
                         options:self.options
                        callback:self
                           error:error]) {
        return NO;
    }
    if (!self.verifyAfterCreate) return YES;

    // 「验证压缩完整性」：用同一个引擎把刚建好的包回读校验一遍（testMode，不写盘）。
    NSError *verr = nil;
    Z7Archive *a = [Z7Archive openPath:self.archivePath
                              password:(self.options.password.length ? self.options.password : nil)
                              callback:self
                                 error:&verr];
    if (!a) {
        if (error) *error = verr ?: [NSError errorWithDomain:Z7ErrorDomain code:-1 userInfo:
                                     @{NSLocalizedDescriptionKey: @"归档已生成，但无法重新打开校验"}];
        return NO;
    }
    self.archive = a;
    if (![a extractItems:nil to:@"" testMode:YES clash:Z7ClashPolicySkip atomicFiles:NO
             createLinks:NO callback:self error:&verr]) {
        if (error) *error = verr ?: [NSError errorWithDomain:Z7ErrorDomain code:-1 userInfo:
                                     @{NSLocalizedDescriptionKey: @"完整性校验未通过"}];
        return NO;
    }
    return YES;
}

- (BOOL)runAdd:(NSError **)error
{
    Z7Archive *a = [Z7Archive openPath:self.archivePath
                              password:(self.options.password.length ? self.options.password : nil)
                              callback:self error:error];
    if (!a) return NO;
    self.archive = a;
    return [a addPaths:self.inputPaths
               options:self.options
       replaceExisting:self.replaceExisting
              callback:self
                 error:error];
}

- (BOOL)runRemove:(NSError **)error
{
    Z7Archive *a = [Z7Archive openPath:self.archivePath
                              password:(self.options.password.length ? self.options.password : nil)
                              callback:self error:error];
    if (!a) return NO;
    self.archive = a;
    return [a removePaths:self.arcPaths options:self.options callback:self error:error];
}

/// 归档内改名：走引擎 update 协议「仅换属性」槽位，条目数据原样复制——
/// 固实包不重压、加密数据不解密再加密。引擎写临时文件成功后原子替换原包。
- (BOOL)runRename:(NSError **)error
{
    Z7Archive *a = [Z7Archive openPath:self.archivePath
                              password:(self.options.password.length ? self.options.password : nil)
                              callback:self error:error];
    if (!a) return NO;
    self.archive = a;
    NSString *oldPath = self.arcPaths.firstObject;
    if (oldPath.length == 0 || self.renameNewPath.length == 0) {
        if (error) *error = [NSError errorWithDomain:Z7ErrorDomain code:-1 userInfo:
                              @{NSLocalizedDescriptionKey: @"改名路径为空"}];
        return NO;
    }
    return [a renameItem:oldPath toPath:self.renameNewPath
                 options:self.options
                callback:self
                   error:error];
}

@end

#pragma mark - 包内编辑会话（外部程序编辑 → 自动回写）

/// 一个正在被外部程序编辑的包内条目。
///
/// 生命周期：条目解到受管暂存目录（Z7TempRegistry，进程退出统一回收）→
/// 交给默认应用 → 本会话按固定节拍轮询暂存文件的 size + mtime：
///   * 与基线不同 → 记下脏值；脏值连续 2 拍稳定才回写——避免截到外部程序
///     写了一半的文件，也避免「我们的回写自己触发自己」；
///   * 回写走 addItems replaceExisting（update 协议），其余条目原样保留；
///   * 归档正在执行别的任务时跳过本拍，下一拍再试；
///   * 浏览到别的归档（含嵌套包内层）时暂停比对，回到所属归档自动恢复；
///   * 窗口关闭时由 Z7WindowController 显式 stop。
/// 临时文件用完不主动删：用户可能随时切回编辑器再改一次，留给
/// Z7TempRegistry 在进程退出时统一回收。
@interface Z7EditSession : NSObject
@property (nonatomic, copy) NSString *archivePath;      // 所属归档（磁盘路径）
@property (nonatomic, copy) NSString *entryPath;        // 条目在归档内的完整路径
@property (nonatomic, copy) NSString *stagePath;        // 暂存文件（含父目录结构）
@property (nonatomic, copy) NSString *addInputPath;     // 回写时 addItems 的输入路径
@property (nonatomic, assign) unsigned long long baselineSize;
@property (nonatomic, assign) NSTimeInterval baselineMtime;
@property (nonatomic, assign) unsigned long long dirtySize;
@property (nonatomic, assign) NSTimeInterval dirtyMtime;
@property (nonatomic, assign) NSInteger dirtyStable;    // 脏值连续稳定的节拍数
@property (nonatomic, assign) BOOL dirty;
@property (nonatomic, strong) NSTimer *timer;
@end

@implementation Z7EditSession
@end

#pragma mark - 可响应空格/删除键的 outline view（§6.4 / §6.5）

// Z7OutlineKeyDelegate 协议与 Z7OutlineView 类都在 Z7OutlineView.{h,m} 里。
// 抽出去是为了让 objc-test 能断言它确实重写了 keyDown: / menuForEvent:——本机
// 合成鼠标事件无效，右键菜单在界面上没法自动复现，留在本文件里就是测试盲区。

#pragma mark - 拖放视图

@protocol DropViewDelegate <NSObject>
- (void)dropView:(id)view didReceiveURLs:(NSArray<NSURL *> *)urls;
@end

@interface DropView : NSView
@property (nonatomic, weak) id<DropViewDelegate> dropDelegate;
@property (nonatomic, assign) BOOL highlighted;
@end

@implementation DropView

- (instancetype)initWithFrame:(NSRect)f
{
    if ((self = [super initWithFrame:f])) {
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender
{
    // 只对「至少含一个文件 URL」的拖动给出接受反馈。旧实现无条件返回 Copy 并高亮，
    // 于是拖一段文本或一张图进来时整块内容区都会亮起边框、放开却什么都不发生——
    // 反馈与实际行为对不上。先验内容再表态。
    NSArray *urls = [sender.draggingPasteboard readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (!urls.count) return NSDragOperationNone;
    self.highlighted = YES;
    self.needsDisplay = YES;
    return NSDragOperationCopy;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender
{
    // 必须与 draggingEntered: 保持同一判断。NSView 默认实现是「全部接受」，
    // 只改写 draggingEntered: 的话，指针一移动就被默认值覆盖回接受。
    return [self draggingEntered:sender];
}

- (void)draggingExited:(id<NSDraggingInfo>)sender
{
    self.highlighted = NO;
    self.needsDisplay = YES;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender
{
    self.highlighted = NO;
    self.needsDisplay = YES;
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSPasteboardItem *it in [sender.draggingPasteboard pasteboardItems]) {
        NSString *s = [it stringForType:NSPasteboardTypeFileURL];
        if (s) { NSURL *u = [NSURL URLWithString:s]; if (u) [urls addObject:u]; }
    }
    if (urls.count && [self.dropDelegate respondsToSelector:@selector(dropView:didReceiveURLs:)]) {
        [self.dropDelegate dropView:self didReceiveURLs:urls];
        return YES;
    }
    return NO;
}

- (void)drawRect:(NSRect)dirty
{
    // 显式绘制窗口背景色：内容区不依赖窗口的默认底色，空状态与表格边框因此
    // 在浅色/深色外观下都有确定的可对比基准。
    [[NSColor windowBackgroundColor] setFill];
    NSRectFill(dirty);

    if (!self.highlighted) return;
    // 用系统强调色而不是硬编码的蓝：拖放提示应当跟随用户的系统外观设置。
    NSColor *accent = [NSColor controlAccentColor];
    [[accent colorWithAlphaComponent:0.10] setFill];
    NSRectFillUsingOperation(self.bounds, NSCompositingOperationSourceOver);
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 10, 10)
                                                      xRadius:12 yRadius:12];
    [p setLineWidth:3];
    [[accent colorWithAlphaComponent:0.75] setStroke];
    [p stroke];
}

@end

#pragma mark - 图标（SF Symbols）

/// 取一个 SF Symbols 图标。名称在旧系统上不存在时返回 nil —— 调用方据此降级
/// 为纯文字按钮，避免出现"图标缺失、按钮一片空白"这种更难排查的界面缺陷。
static NSImage *Symbol(NSString *name, CGFloat pointSize)
{
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (!img) return nil;
    NSImageSymbolConfiguration *c =
        [NSImageSymbolConfiguration configurationWithPointSize:pointSize
                                                        weight:NSFontWeightRegular];
    return [img imageWithSymbolConfiguration:c];
}

/// 真实文件类型图标：复用系统 Finder 图标，按目录/链接/扩展名取，并做缓存，
/// 避免逐格逐帧重复向 NSWorkspace 取图。返回全彩色图标（非 template），
/// 名称列图像视图无需着色，深浅色均自适应。
static NSImage *FileIcon(NSString *name, BOOL isDir, BOOL isLink)
{
    static NSMutableDictionary<NSString *, NSImage *> *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *key;
    if (isLink) key = @"\x01symlink";
    else if (isDir) key = @"\x01directory";
    else {
        NSString *ext = name.pathExtension.lowercaseString;
        key = ext.length ? ext : @"\x01file";
    }
    NSImage *img = cache[key];
    if (img) return img;
    NSWorkspace *ws = [NSWorkspace sharedWorkspace];
    if (isLink)      img = [ws iconForFileType:NSFileTypeSymbolicLink];
    else if (isDir)  img = [ws iconForFileType:NSFileTypeDirectory];
    else {
        NSString *ext = name.pathExtension;
        img = ext.length ? [ws iconForFileType:ext] : [ws iconForFileType:NSFileTypeRegular];
    }
    if (!img) img = Symbol(@"doc", 13.0);
    if (img) {
        // iconForFileType: 返回 32x32 位图，行内按 16x16 渲染与 Finder 一致
        img.size = NSMakeSize(16, 16);
        cache[key] = img;
    }
    return img;
}

#pragma mark - 透明容器

/// 空状态容器：layer 承载，底色为文档区的 textBackgroundColor。
/// 与 NSScrollView 的底色一致，空状态与表格切换时不会出现底色跳变。
@interface Z7PaneView : NSView
@end

@implementation Z7PaneView

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        // 用 layer 承载，而不是依赖 drawRect:。见类注释：本机仅有 layer 承载
        // （或 AppKit 原生 layer 控件）的视图能稳定进入合成。
        self.wantsLayer = YES;
    }
    return self;
}

- (BOOL)wantsUpdateLayer
{
    return YES;
}

- (void)updateLayer
{
    // 在视图当前外观下解析语义色，浅色/深色都得到正确底色。
    self.layer.backgroundColor = [NSColor textBackgroundColor].CGColor;
}

@end

#pragma mark - 状态栏背景（不透明，随外观自适应）

/// 状态栏底色。这里刻意不用 NSVisualEffectView：玻璃材质在本机会透出窗口
/// 背后的桌面（实测状态栏里混进了壁纸上的文字），既不美观也让前景文字与
/// 背景的对比度不受控。直接用 windowBackgroundColor 绘制，浅色/深色外观下
/// 都与系统窗口背景一致，labelColor 的对比度因此始终成立。
@interface Z7BarView : NSView
@end

@implementation Z7BarView

- (void)drawRect:(NSRect)dirty
{
    [[NSColor windowBackgroundColor] setFill];
    NSRectFill(dirty);
}

@end

#pragma mark - 分组卡片（Keka 风格压缩面板的分组容器）

/// 浅色下是一张白色卡片，深色下比弹层底色略亮，圆角 10。语义色在深色下没有
/// 「比弹层更亮」的档位（controlBackgroundColor 反而更暗），故按外观解析后
/// 自己给一层白，保证两种外观下都是「卡片浮在底色之上」的层次。
@interface Z7CardView : NSView
@end

@implementation Z7CardView

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 10;
        self.layer.masksToBounds = YES;
        [self z7_applyFill];
    }
    return self;
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self z7_applyFill];
}

- (void)z7_applyFill
{
    NSAppearanceName name = [self.effectiveAppearance bestMatchFromAppearancesWithNames:
                             @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    BOOL dark = [name isEqualToString:NSAppearanceNameDarkAqua];
    NSColor *fill = dark ? [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.07]
                         : [NSColor whiteColor];
    self.layer.backgroundColor = fill.CGColor;
}

@end

/// 面板底色。与状态栏同一取舍：不用弹层自带的玻璃材质——材质会透出弹层背后的
/// 窗口与桌面，浅色外观下前景文字的对比度不可控；直接用 windowBackgroundColor
/// 绘制，浅色/深色下都与系统窗口背景一致（弹层会把内容裁进自己的圆角里）。
@interface Z7PanelView : NSView
@end

@implementation Z7PanelView

- (void)drawRect:(NSRect)dirty
{
    [[NSColor windowBackgroundColor] setFill];
    NSRectFill(dirty);
}

@end

#pragma mark - 主控制器

/// 工作区的三种浏览方式。数值会写进 defaults，**不要重排**。
typedef NS_ENUM(NSInteger, Z7WorkspaceView) {
    Z7WorkspaceViewIcons = 0,
    Z7WorkspaceViewList = 1,
    Z7WorkspaceViewColumns = 2,
};

@interface MainViewController : NSViewController
    <NSOutlineViewDataSource, NSOutlineViewDelegate, DropViewDelegate,
     Z7OutlineKeyDelegate, NSFilePromiseProviderDelegate,
     QLPreviewPanelDataSource, QLPreviewPanelDelegate, NSSearchFieldDelegate>

/// 这个窗口是否闲置可复用：还没打开归档，也没有任务在跑。窗口管理器据此决定
/// 新来的归档是投进现有窗口还是另开一个。
@property (nonatomic, readonly) BOOL isVacant;

/// 供窗口管理器投递归档（多窗口下由它决定落到哪个窗口）。
- (void)openArchive:(NSString *)path;
/// 定位到归档内的某个目录（Mini 放大时继承当前目录）。
- (void)browseToPath:(NSString *)path;

/// 打开归档，成功后再执行后续动作（Finder 服务「用 7-Zip 解压」用）。
- (void)openArchive:(NSString *)path thenRun:(void (^)(BOOL ok))then;
/// 供 Finder 服务与拖放使用。
- (void)compressURLs:(NSArray<NSURL *> *)urls;
/// 定位到归档内的某个目录（Mini 放大时继承当前目录）。
- (void)browseToPath:(NSString *)path;
/// 供程序坞菜单使用——菜单弹出时不一定有 key window，无法靠响应链派发。
- (void)doOpen:(id)sender;
- (void)doCompressPick:(id)sender;
@end

@interface MainViewController ()
    <NSToolbarDelegate, Z7OutlineHoverDelegate>

// 工具栏
@property (nonatomic, strong) NSToolbar *toolbar;
@property (nonatomic, strong) NSButton *openBtn;
@property (nonatomic, strong) NSButton *compressBtn;
@property (nonatomic, strong) NSButton *extractBtn;
@property (nonatomic, strong) NSButton *addBtn;
@property (nonatomic, strong) NSButton *deleteBtn;
@property (nonatomic, strong) NSButton *testBtn;
@property (nonatomic, strong) NSButton *logBtn;
@property (nonatomic, strong) NSButton *optionsBtn;
@property (nonatomic, strong) NSSearchField *searchField;
/// 搜索项的引用，供 ⌘F 判断搜索框当下是否在视图层级里（见 focusArchiveSearch:）。
@property (nonatomic, strong) NSToolbarItem *searchItem;
/// 轮询搜索框文本的定时器与上一次的值。为什么需要它见 buildCompressionControls。
@property (nonatomic, strong) NSTimer *searchPollTimer;
@property (nonatomic, copy) NSString *lastSearchText;

// §5.1 配置面板（控件本身放进「压缩选项」弹出面板；名称与字段保持与
// currentOptions 的映射一致）
@property (nonatomic, strong) NSPopUpButton *formatPop;
@property (nonatomic, strong) NSSlider *levelSlider;
@property (nonatomic, strong) NSTextField *levelLabel;
@property (nonatomic, strong) NSPopUpButton *methodPop;
@property (nonatomic, strong) NSPopUpButton *dictPop;
@property (nonatomic, strong) NSPopUpButton *wordPop;
@property (nonatomic, strong) NSTextField *fastBytesField;
@property (nonatomic, strong) NSPopUpButton *matchPop;
@property (nonatomic, strong) NSButton *solidCheck;
@property (nonatomic, strong) NSPopUpButton *solidBlockPop;
@property (nonatomic, strong) NSButton *autoThreadsCheck;
@property (nonatomic, strong) NSTextField *threadsField;
@property (nonatomic, strong) NSComboBox *volumeCombo;      // 分卷（可编辑，占位「例如： 5 MB」）
@property (nonatomic, strong) NSPopUpButton *encryptMethPop;
@property (nonatomic, strong) NSSecureTextField *password;      // 密码（掩码态）
@property (nonatomic, strong) NSTextField *passwordPlain;       // 密码（明文回显态，与上一个同框互斥）
@property (nonatomic, strong) NSSecureTextField *passwordRepeat; // 重复（掩码态）
@property (nonatomic, strong) NSTextField *passwordRepeatPlain;  // 重复（明文回显态）
@property (nonatomic, strong) NSButton *passwordLockBtn;         // 锁：切换密码字段可编辑性
@property (nonatomic, strong) NSButton *passwordEyeBtn;          // 眼睛：切换明文回显
@property (nonatomic, assign) BOOL passwordRevealed;
@property (nonatomic, assign) BOOL passwordLocked;

@property (nonatomic, strong) NSButton *encryptHeaderCheck;     // 分组内：加密文件名
@property (nonatomic, strong) NSButton *sfxCheck;               // 分组内：Windows 自解压文件
@property (nonatomic, strong) NSButton *compressHeaderCheck;     // 折叠区：压缩头
@property (nonatomic, strong) NSButton *fullPathsCheck;          // 折叠区：保存完整路径
@property (nonatomic, strong) NSButton *excludeJunkCheck;        // 排除 Mac 资源文件
@property (nonatomic, strong) NSButton *verifyAfterCheck;        // 验证压缩完整性
@property (nonatomic, strong) NSButton *deleteSourceCheck;       // 压缩完成后删除源文件
@property (nonatomic, strong) NSButton *separateCheck;           // 分别压缩每个文件

@property (nonatomic, strong) NSButton *advancedToggle;          // 「高级参数」折叠开关
@property (nonatomic, strong) NSView *advancedBox;               // 折叠区内容
@property (nonatomic, assign) BOOL advancedExpanded;
/// 面板状态是否已从应用域恢复过。saveCompressionOptions 的放行开关，
/// 见其实现里「启动期不得覆盖已存值」那段说明。
@property (nonatomic, assign) BOOL optionsRestored;
@property (nonatomic, strong) NSLayoutConstraint *advancedZeroHeight; // 收起时把折叠区压成 0 高
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *advancedContentConstraints;

@property (nonatomic, strong) NSPopUpButton *updateModePop;
@property (nonatomic, strong) NSPopover *optionsPopover;

// 内容区（表格与空状态互斥占用，二者共用同一块矩形）
@property (nonatomic, strong) Z7OutlineView *outline;
@property (nonatomic, strong) NSScrollView *outlineScroll;
@property (nonatomic, strong) NSView *emptyState;
@property (nonatomic, strong) NSImageView *emptyIcon;
@property (nonatomic, strong) NSTextField *emptyTitle;
@property (nonatomic, strong) NSTextField *emptySubtitle;
@property (nonatomic, strong) NSButton *emptyButton;

// 日志（默认收起，出错或有告警时自动展开）
@property (nonatomic, strong) NSTextView *log;
@property (nonatomic, strong) NSScrollView *logScroll;
@property (nonatomic, strong) NSBox *logSeparator;
@property (nonatomic, assign) BOOL logVisible;

// 状态栏
@property (nonatomic, strong) Z7BarView *statusBar;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSTextField *summaryLabel;
@property (nonatomic, strong) NSProgressIndicator *progress;
@property (nonatomic, strong) NSButton *cancelBtn;

// 悬浮预览（§ArcZip 同款体验 FR-02）
@property (nonatomic, strong) Z7HoverPreviewController *hoverPreview;
/// 供悬浮预览取数的归档句柄。与任务各自打开的会话分开：任务用完整份即关，
/// 而悬停是高频、随时可能发生的，不能每次都重新解析头部。
/// **原子属性是有意的**：读取发生在悬浮取数的后台队列上，写入在主线程，
/// nonatomic 的强引用在这样的跨线程读写下来回 retain/release 会踩到悬垂指针。
@property (atomic, strong) Z7Archive *hoverArchive;
/// 详情面板预览图的防串图令牌：请求发起时的条目标识。选中项变化即失效。
@property (atomic, copy) NSString *detailPreviewToken;
/// 嵌套归档栈：进入包内归档前，外层（归档路径 + 浏览目录）压在这里，
/// ⬆ 回到根时弹出恢复。元素是 @{@"archive": 路径, @"dir": 归档内目录}。
@property (atomic, copy) NSArray<NSDictionary<NSString *, NSString *> *> *nestedStack;
/// YES = 本次 openArchive 是从嵌套包退回来的，别清栈。
@property (atomic, assign) BOOL restoringNested;

// 工作区外观（ArcZip 式）：面包屑 + 三视图 + 右侧详情 + 底部动作条。
// 三视图共享同一个「当前目录」状态，切换视图不改变用户所在位置。
@property (nonatomic, strong) Z7BreadcrumbBar *crumbBar;
@property (nonatomic, strong) NSScrollView *iconScroll;
@property (nonatomic, strong) NSCollectionView *iconView;
@property (nonatomic, strong) NSBrowser *browser;
@property (nonatomic, strong) Z7DetailPane *detailPane;
@property (nonatomic, strong) Z7FloatingBar *actionBar;
@property (nonatomic, strong) Z7PillButton *flowPill;
@property (nonatomic, strong) Z7PillButton *extractAllPill;
@property (nonatomic, strong) Z7PillButton *previewPill;
@property (nonatomic, strong) NSSegmentedControl *viewSwitch;   // 旧控件，已不用
@property (nonatomic, strong) Z7IconSegmented *iconSegmented;
@property (nonatomic, assign) NSInteger viewMode;              // Z7WorkspaceView*
@property (nonatomic, copy) NSString *currentDirPath;          // @"" = 归档根
@property (nonatomic, strong) NSArray<Z7Node *> *currentDirNodes;
@property (nonatomic, strong) NSMutableArray<NSString *> *dirBack;
@property (nonatomic, strong) NSMutableArray<NSString *> *dirForward;
/// 图标视图的缩略图缓存与「正在取」集合。键是引擎条目索引。
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSImage *> *thumbCache;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *thumbLoading;
/// 分栏视图每一列的数据。NSBrowser 的行数只能通过「列号 → 数组」回答，
/// 所以把层级缓存在这里，选中变化时按需截断/追加。
@property (nonatomic, strong) NSMutableArray<NSArray<Z7Node *> *> *browserLevels;

// Flow 情境操作（FR-03）
@property (nonatomic, assign) Z7FlowActionKind flowAction;

// 用途预设（FR-12）
@property (nonatomic, strong) NSPopUpButton *presetPop;
@property (nonatomic, strong) NSTextField *presetDetailLabel;
@property (nonatomic, assign) Z7PurposePreset purposePreset;

// 拖放
@property (nonatomic, strong) DropView *drop;

// 数据
@property (nonatomic, copy) NSString *archivePath;
/// 打开当前归档所用的密码。与「压缩选项」里的密码分开：前者只在本次会话内
/// 存活、用完即清（§8.2），后者是新建归档时的加密口令。
@property (nonatomic, copy) NSString *openPassword;
@property (nonatomic, assign) BOOL archiveHeaderEncrypted;
/// 包内编辑会话（外部程序编辑 → 自动回写），见 Z7EditSession。
@property (nonatomic, strong) NSMutableArray<Z7EditSession *> *editSessions;
@property (nonatomic, strong) NSArray<Z7Node *> *roots;
@property (nonatomic, strong) NSArray<Z7Node *> *displayRoots; // 搜索结果时扁平列表
@property (nonatomic, assign) BOOL filtering;

// 任务
@property (nonatomic, strong) NSOperationQueue *queue;
@property (nonatomic, strong) Z7Task *current;
/// 建树 / 建索引 / 搜索这些纯计算用的队列。与引擎任务队列分开：它们不该和引擎
/// 调用抢同一条串行通道，也不受「同时只允许一个任务」那条约束。
@property (nonatomic, strong) NSOperationQueue *workQueue;
/// 内容代次。每次替换树（打开归档）或发起新搜索就 +1；后台算完回主线程时若代次
/// 已经变了，说明结果已过期，直接丢弃——用代次代替加锁，避免竞态又不引入死锁风险。
@property (nonatomic, assign) NSUInteger contentGeneration;
/// 当前任务进度的整数百分比（NSNotFound 表示未知）。只用于标题栏副标题，
/// 且只在整数位变化时才改写窗口——进度回调是毫秒级的。
@property (nonatomic, assign) NSInteger subtitlePercent;

// 预览
@property (nonatomic, strong) NSURL *previewURL;

// 前向声明：loadView 与构建阶段会调用文件后面才定义的方法与属性。
- (void)buildCompressionControls;
- (void)buildTreeAndEmptyState;
- (void)buildLogDrawer;
- (void)buildStatusBar;
- (void)assembleContent;
- (void)buildToolbar;
- (void)setLogVisible:(BOOL)visible;
- (void)updateEmptyState;
- (void)updateOptionsSummary;
- (void)restoreCompressionOptions;
- (void)saveCompressionOptions;
- (void)updateArchiveChrome;
- (NSString *)archivePassword;
- (Z7CompressionOptions *)currentOptions;
- (void)setControlsEnabled:(BOOL)on;
- (void)setBusy:(BOOL)busy;
- (void)showStatus:(NSString *)s;
- (void)appendLog:(NSString *)s;
- (void)appendLog:(NSString *)s reveal:(BOOL)reveal;
- (void)syncPasswordFieldState;
- (void)syncOptionsPopoverSize;
- (NSString *)passwordText;
- (BOOL)validatePasswordMatch:(NSString **)message;
- (void)runCreateBatch:(NSArray<NSArray *> *)batch
                 index:(NSUInteger)idx
               options:(Z7CompressionOptions *)opts;
- (void)trashPaths:(NSArray<NSString *> *)paths;
- (void)updateAdvancedToggleStyle;
- (void)buildTreeInBackground:(Z7Archive *)archive
                        count:(NSUInteger)count
                         then:(void (^)(void))then;
- (void)runSearch;

// 本轮新增：悬浮预览 / Flow / 用途预设
- (void)buildHoverPreview;
- (void)updateFlowButton;
- (void)doFlow:(id)sender;
- (void)presetChanged:(id)sender;
- (void)applyPurposePresetToControls:(Z7PurposePreset)preset;
- (void)markPresetCustom;
- (void)formatChangedByUser:(id)sender;
- (void)beginCompressURLs:(NSArray<NSURL *> *)urls;
- (void)installSelectedApplication;
- (void)installSelectedFont;
- (void)openSelectionExternally;
@end

@implementation MainViewController

- (void)dealloc
{
    // 搜索框的通知观察者必须在销毁前摘掉：选择器式的 addObserver: 是不持有（unretained）
    // 的，窗口关掉、控制器释放之后通知中心仍会向已释放的对象发消息。
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    // 轮询搜索框的定时器由 runloop 持有，不随控制器一起走——不显式停掉，关掉的
    // 窗口会留下一个每 0.15 秒空转一次的定时器。
    [_searchPollTimer invalidate];
    // 编辑会话的定时器持有 self：正常路径由 Z7WindowController.windowWillClose
    // 停掉，这里是兜底（控制器先于窗口关闭释放的次序不能依赖）。
    for (Z7EditSession *s in [_editSessions copy]) [self stopEditSession:s];
}

- (void)loadView
{
    self.drop = [[DropView alloc] initWithFrame:NSMakeRect(0, 0, 560, 420)];
    self.drop.dropDelegate = self;
    self.view = self.drop;

    self.queue = [[NSOperationQueue alloc] init];
    // 单个窗口内严格串行（§7.1：避免并发写同一个归档）；跨窗口的串行由
    // Z7EngineLock 负责，因为引擎本身没有跨会话同步。
    self.queue.maxConcurrentOperationCount = 1;
    self.queue.name = @"org.7-zip.macos.engine";
    self.workQueue = [[NSOperationQueue alloc] init];
    self.workQueue.maxConcurrentOperationCount = 1;
    self.workQueue.name = @"org.7-zip.macos.work";
    self.subtitlePercent = NSNotFound;
    self.roots = @[];
    self.displayRoots = @[];
    self.editSessions = [NSMutableArray array];
    [self buildCompressionControls];
    [self buildTreeAndEmptyState];
    [self buildWorkspaceChrome];
    [self buildLogDrawer];
    [self buildStatusBar];
    [self assembleContent];
    [self buildToolbar];
    // 悬浮预览必须在 buildTreeAndEmptyState 之后：它的回调挂在列表视图上，
    // 而列表是在那一步建出来的。
    [self buildHoverPreview];

    [self setLogVisible:NO];
    [self setBusy:NO];
    [self formatChanged:nil];   // 建立与初始格式一致的控件可用状态
    [self updateEmptyState];
}

#pragma mark 构件

- (NSTextField *)label:(NSString *)s
{
    NSTextField *t = [[NSTextField alloc] initWithFrame:NSZeroRect];
    t.stringValue = s;
    t.editable = NO;
    t.selectable = NO;
    t.bordered = NO;
    t.drawsBackground = NO;
    t.translatesAutoresizingMaskIntoConstraints = NO;
    return t;
}

- (NSButton *)button:(NSString *)title action:(SEL)sel
{
    NSButton *b = [NSButton buttonWithTitle:title target:self action:sel];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    return b;
}

- (NSPopUpButton *)popup:(NSArray *)items action:(SEL)sel
{
    NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    p.translatesAutoresizingMaskIntoConstraints = NO;
    [p addItemsWithTitles:items];
    if (sel) { p.target = self; p.action = sel; }
    return p;
}

/// 工具栏按钮。SF Symbol 在本机不存在时退化为文字按钮——宁可显示文字，也不要
/// 出现一个"没有图标、看起来是空白"的按钮。
- (NSButton *)toolbarButton:(NSString *)symbol title:(NSString *)title action:(SEL)sel
{
    NSImage *img = Symbol(symbol, 15.0);
    NSButton *b = img ? [NSButton buttonWithImage:img target:self action:sel]
                      : [NSButton buttonWithTitle:title target:self action:sel];
    b.bezelStyle = NSBezelStyleToolbar;
    b.bordered = YES;
    if (img) b.imagePosition = NSImageOnly;
    b.refusesFirstResponder = YES;
    b.toolTip = title;
    // 纯图标按钮对 VoiceOver 而言只是一个「按钮」。必须显式给标签，否则读屏用户
    // 根本分不清工具栏上这一排同样大小的图标各自是什么。
    b.accessibilityLabel = title;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b.widthAnchor constraintGreaterThanOrEqualToConstant:36].active = YES;
    [b.heightAnchor constraintEqualToConstant:26].active = YES;
    return b;
}

/// 分隔线（1px，随明暗外观自适应）。
- (NSBox *)separator
{
    NSBox *b = [[NSBox alloc] initWithFrame:NSZeroRect];
    b.boxType = NSBoxSeparator;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b.heightAnchor constraintEqualToConstant:1].active = YES;
    return b;
}

/// 无边框图标按钮（用于密码行的锁 / 眼睛）。SF Symbol 缺失时退化为文字，
/// 与 toolbarButton 同一策略：宁可显示文字，也不要出现空白按钮。
- (NSButton *)iconButton:(NSString *)symbol fallback:(NSString *)text action:(SEL)sel
{
    NSImage *img = Symbol(symbol, 13.0);
    NSButton *b = img ? [NSButton buttonWithImage:img target:self action:sel]
                      : [NSButton buttonWithTitle:text target:self action:sel];
    b.bordered = NO;
    b.bezelStyle = NSBezelStyleRegularSquare;
    if (img) b.imagePosition = NSImageOnly;
    b.contentTintColor = [NSColor secondaryLabelColor];
    b.refusesFirstResponder = YES;
    b.accessibilityLabel = text;    // 同上：图标按钮需要给读屏一个名字
    b.translatesAutoresizingMaskIntoConstraints = NO;
    return b;
}

#pragma mark 压缩方式档位（Keka 面板的 6 档滑杆）

// 档位映射（kZ7LevelTickValues / LevelForTick / TickForLevel / LevelNameForTick）
// 与「出厂值」一起放在 Z7CompressionPrefs.{h,m}：它们是纯数据，那边能被 objc-test
// 直接链接断言，这里做不到。
//
// 滑杆有 6 个刻度位，对应 7-Zip 的 -mx = 0/1/3/5/7/9。
// 面板上只给 0/1/5/9 四档加文字（存储 快速 正常 慢速），与参考面板一致。

#pragma mark 压缩选项控件（§5.1）

- (void)buildCompressionControls
{
    self.searchField = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    self.searchField.translatesAutoresizingMaskIntoConstraints = NO;
    self.searchField.placeholderString = @"搜索条目";
    self.searchField.accessibilityLabel = @"搜索归档内的条目";
    self.searchField.target = self;
    self.searchField.action = @selector(searchChanged:);
    self.searchField.sendsWholeSearchString = NO;
    self.searchField.sendsSearchStringImmediately = YES;
    // 边打边过滤：搜索框由普通工具栏 item 的自定义视图承载
    // （见 itemForItemIdentifier: 里「为什么不用 NSSearchToolbarItem」），
    // 编辑事件完全归自己，所以按 NSTextField 的标准做法接两条通道：
    //   ① delegate 的 controlTextDidChange:
    //   ② NSControlTextDidChangeNotification（字段编辑器直接投递，不经过 delegate）
    // 上面两个 sends* 决定 action 的发送时机，是第三条通道。三条都汇到同一个
    // 防抖入口，彼此幂等，多留一条只是保险。
    self.searchField.delegate = self;
    // 实时过滤的主通道：字段编辑器（NSTextView）自己 post 的变更通知。
    //
    // 实测（2026-09-24，逐字符注入复现）NSSearchField 会把 controlTextDidChange:
    // 那条链整个吞掉——编辑期间 delegate 回调与 NSControlTextDidChangeNotification
    // 一次都不来，只有编辑提交（回车）时才吐出，用户看到的就是「输入后必须回车才
    // 检索」。字段编辑器自己发的 NSTextDidChangeNotification 绕开了 NSCell 的转发，
    // 每敲一个字符都会到达；中文输入法在选词提交时同样会发。
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(editorTextDidChange:)
               name:NSTextDidChangeNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(searchTextDidChange:)
               name:NSControlTextDidChangeNotification
             object:self.searchField];

    // 实时过滤的兜底通道：轻量轮询。
    //
    // 实测（2026-09-24，逐字符注入复现）：搜索框编辑期间，delegate 的
    // controlTextDidChange:、NSControlTextDidChangeNotification、以及字段编辑器自己的
    // NSTextDidChangeNotification 全都收不到——三条都只在编辑提交（回车）时才一次性
    // 吐出，用户看到的就是「输入后必须回车才检索」。
    // 文本值本身随时可读（探针逐字读到了 r → re → … → report），所以用 0.15s 轮询
    // 兜底：比较一次字符串，变了就进同一个防抖入口。代价是一次属性比较，可忽略。
    // 上面三条事件通道保留：正常键入时它们能立即响应（轮询只是保险）。
    __weak MainViewController *weakSelf = self;
    self.lastSearchText = self.searchField.stringValue ?: @"";   // 免得首拍就当成一次变更
    self.searchPollTimer = [NSTimer timerWithTimeInterval:0.15 repeats:YES block:^(NSTimer *t) {
        MainViewController *me = weakSelf;
        if (!me || !me.searchField.window) return;      // 窗口不在，没必要看
        NSString *v = me.searchField.stringValue ?: @"";
        if ([v isEqualToString:me.lastSearchText]) return;
        me.lastSearchText = v;
        [me searchChanged:nil];
    }];
    // Common modes：滚动列表时 runloop 会切到 event tracking，默认模式下的定时器
    // 会被暂停，输入跟手性就会丢。
    [[NSRunLoop mainRunLoop] addTimer:self.searchPollTimer forMode:NSRunLoopCommonModes];

    // 用途预设：五种「说人话的目标」。它是面板的第一行，因为它决定下面几乎
    // 所有默认值——先问「要发给谁」，再谈格式与方法。
    NSMutableArray<NSString *> *presetTitles = [NSMutableArray array];
    for (NSInteger p = Z7PurposePresetMacToMac; p <= Z7PurposePresetCustom; p++) {
        [presetTitles addObject:Z7PurposePresetTitle((Z7PurposePreset)p)];
    }
    self.presetPop = [self popup:presetTitles action:@selector(presetChanged:)];
    self.presetPop.toolTip = @"按目标用途一键设定格式与清理策略；手动改动任一参数会转为「自定义」";

    self.presetDetailLabel = [self label:@""];
    self.presetDetailLabel.font = [NSFont systemFontOfSize:11];
    self.presetDetailLabel.textColor = [NSColor tertiaryLabelColor];
    self.presetDetailLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    // 格式
    // tar.* 是组合格式（tar + 单流外层），官方 7zz 无法一步生成，本移植自己做两段式。
    // 列表里必须与引擎 CanonicalFormatName / IsComposedTarFormat 认得的写法一致。
    // 单流那一组（xz/gz/bz2/zstd/lz4/br/lzip/snappy）由引擎的外部编解码器实现，
    // 短写（br/lzip 的 lz 等）在 CanonicalFormatName 里归一化，这里用最直白的写法。
    self.formatPop = [self popup:@[@"7z", @"zip", @"tar", @"wim", @"iso", @"dmg",
                                   @"tar.gz", @"tar.bz2", @"tar.xz", @"tar.zst",
                                   @"xz", @"gz", @"bz2", @"zstd", @"lz4", @"br",
                                   @"lzip", @"snappy"]
                          action:@selector(formatChangedByUser:)];

    self.levelSlider = [[NSSlider alloc] initWithFrame:NSZeroRect];
    self.levelSlider.translatesAutoresizingMaskIntoConstraints = NO;
    // 6 档（0/1/3/5/7/9），与 Keka 压缩方式滑杆一致；面板只给 4 个档位加标签。
    self.levelSlider.minValue = 0; self.levelSlider.maxValue = 5;
    self.levelSlider.numberOfTickMarks = 6;
    self.levelSlider.allowsTickMarkValuesOnly = YES;
    self.levelSlider.integerValue = TickForLevel(5);
    self.levelSlider.continuous = YES;
    self.levelSlider.target = self;
    self.levelSlider.action = @selector(levelChanged:);
    self.levelLabel = [self label:@"正常"];
    self.levelLabel.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    self.levelLabel.textColor = [NSColor labelColor];

    // 方法 / 字典 / 字长 / 快速字节 / 匹配查找器
    self.methodPop = [self popup:@[@"自动", @"LZMA2", @"LZMA", @"PPMd", @"BZip2", @"Deflate", @"Copy"]
                          action:@selector(methodChanged:)];
    self.dictPop = [self popup:@[@"自动", @"64 KB", @"1 MB", @"4 MB", @"16 MB", @"32 MB",
                                 @"64 MB", @"128 MB", @"256 MB", @"512 MB", @"1 GB"]
                        action:@selector(updateOptionsSummary:)];
    self.wordPop = [self popup:@[@"自动", @"32", @"64", @"128", @"192", @"273"]
                        action:@selector(updateOptionsSummary:)];
    self.fastBytesField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.fastBytesField.translatesAutoresizingMaskIntoConstraints = NO;
    self.fastBytesField.placeholderString = @"自动";
    self.fastBytesField.alignment = NSTextAlignmentCenter;
    self.fastBytesField.target = self;
    self.fastBytesField.action = @selector(updateOptionsSummary:);
    self.matchPop = [self popup:@[@"自动", @"bt4", @"bt2", @"hc4", @"hc3"]
                         action:@selector(updateOptionsSummary:)];

    // 固实
    self.solidCheck = [NSButton checkboxWithTitle:@"固实归档" target:self action:@selector(solidChanged:)];
    self.solidCheck.translatesAutoresizingMaskIntoConstraints = NO;
    self.solidCheck.state = NSControlStateValueOn;
    self.solidBlockPop = [self popup:@[@"分块不限", @"10 MB", @"64 MB", @"256 MB", @"1 GB"]
                              action:@selector(updateOptionsSummary:)];

    // 线程
    self.autoThreadsCheck = [NSButton checkboxWithTitle:@"自动" target:self
                                                 action:@selector(threadsChanged:)];
    self.autoThreadsCheck.translatesAutoresizingMaskIntoConstraints = NO;
    self.autoThreadsCheck.state = NSControlStateValueOn;
    self.threadsField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.threadsField.translatesAutoresizingMaskIntoConstraints = NO;
    self.threadsField.placeholderString = @"线程";
    self.threadsField.alignment = NSTextAlignmentCenter;
    self.threadsField.target = self;
    self.threadsField.action = @selector(updateOptionsSummary:);

    // 分卷：可编辑组合框，既能选预设也能直接敲「5 MB」这类自定义容量
    self.volumeCombo = [[NSComboBox alloc] initWithFrame:NSZeroRect];
    self.volumeCombo.translatesAutoresizingMaskIntoConstraints = NO;
    [self.volumeCombo addItemsWithObjectValues:@[@"不分卷", @"1 MB", @"5 MB", @"10 MB",
                                                 @"100 MB", @"700 MB", @"1 GB", @"4 GB"]];
    self.volumeCombo.placeholderString = @"例如： 5 MB";
    self.volumeCombo.completes = YES;
    self.volumeCombo.numberOfVisibleItems = 8;
    self.volumeCombo.stringValue = @"";   // 空 = 不分卷，界面上显示占位提示
    self.volumeCombo.target = self;
    self.volumeCombo.action = @selector(updateOptionsSummary:);

    // 加密
    self.encryptMethPop = [self popup:@[@"AES256", @"AES128", @"ZipCrypto"]
                               action:@selector(updateOptionsSummary:)];
    self.password = [[NSSecureTextField alloc] initWithFrame:NSZeroRect];
    self.password.translatesAutoresizingMaskIntoConstraints = NO;
    self.password.target = self;
    self.password.action = @selector(passwordEdited:);

    // 明文回显态：NSSecureTextField 无法在运行期切换掩码，故用一个同位置的
    // 普通文本框与之互斥显示（眼睛按钮），两者始终同步取值。
    self.passwordPlain = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.passwordPlain.translatesAutoresizingMaskIntoConstraints = NO;
    self.passwordPlain.hidden = YES;
    self.passwordPlain.target = self;
    self.passwordPlain.action = @selector(passwordEdited:);

    self.passwordRepeat = [[NSSecureTextField alloc] initWithFrame:NSZeroRect];
    self.passwordRepeat.translatesAutoresizingMaskIntoConstraints = NO;
    self.passwordRepeat.target = self;
    self.passwordRepeat.action = @selector(passwordEdited:);

    self.passwordRepeatPlain = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.passwordRepeatPlain.translatesAutoresizingMaskIntoConstraints = NO;
    self.passwordRepeatPlain.hidden = YES;
    self.passwordRepeatPlain.target = self;
    self.passwordRepeatPlain.action = @selector(passwordEdited:);

    self.passwordLockBtn = [self iconButton:@"lock.open" fallback:@"锁"
                                     action:@selector(passwordLockClicked:)];
    self.passwordLockBtn.toolTip = @"锁定密码栏，避免误改";
    self.passwordEyeBtn = [self iconButton:@"eye" fallback:@"显示"
                                    action:@selector(passwordEyeClicked:)];
    self.passwordEyeBtn.toolTip = @"显示/隐藏密码";

    self.encryptHeaderCheck = [NSButton checkboxWithTitle:@"加密文件名" target:self
                                                   action:@selector(optionsFlagChanged:)];
    self.encryptHeaderCheck.translatesAutoresizingMaskIntoConstraints = NO;
    self.encryptHeaderCheck.state = NSControlStateValueOn;
    self.encryptHeaderCheck.toolTip = @"需要先设置密码；否则归档头不会被加密";

    self.sfxCheck = [NSButton checkboxWithTitle:@"Windows 自解压文件" target:self
                                         action:@selector(optionsFlagChanged:)];
    self.sfxCheck.translatesAutoresizingMaskIntoConstraints = NO;
    self.sfxCheck.enabled = NO;
    self.sfxCheck.toolTip = @"自解压模块 7z.sfx 是 Windows 可执行文件，macOS 版不含该模块，暂不支持生成";

    self.compressHeaderCheck = [NSButton checkboxWithTitle:@"压缩头" target:self
                                                    action:@selector(updateOptionsSummary:)];
    self.compressHeaderCheck.translatesAutoresizingMaskIntoConstraints = NO;
    self.compressHeaderCheck.state = NSControlStateValueOn;
    self.fullPathsCheck = [NSButton checkboxWithTitle:@"保存完整路径" target:self
                                               action:@selector(updateOptionsSummary:)];
    self.fullPathsCheck.translatesAutoresizingMaskIntoConstraints = NO;

    // 组外四个开关（Keka 面板的下半部分）
    self.excludeJunkCheck = [NSButton checkboxWithTitle:@"排除 Mac 资源文件" target:self
                                                 action:@selector(optionsFlagChanged:)];
    self.excludeJunkCheck.translatesAutoresizingMaskIntoConstraints = NO;
    self.excludeJunkCheck.state = NSControlStateValueOn;
    self.excludeJunkCheck.toolTip = @"排除 .DS_Store / __MACOSX / ._* 等 macOS 元数据文件";

    self.verifyAfterCheck = [NSButton checkboxWithTitle:@"验证压缩完整性" target:self
                                                 action:@selector(optionsFlagChanged:)];
    self.verifyAfterCheck.translatesAutoresizingMaskIntoConstraints = NO;
    self.verifyAfterCheck.toolTip = @"建包完成后立即解压校验一遍（不写盘）";

    self.deleteSourceCheck = [NSButton checkboxWithTitle:@"压缩完成后删除源文件" target:self
                                                  action:@selector(optionsFlagChanged:)];
    self.deleteSourceCheck.translatesAutoresizingMaskIntoConstraints = NO;
    self.deleteSourceCheck.toolTip = @"源文件会被移到废纸篓，可从废纸篓恢复";

    self.separateCheck = [NSButton checkboxWithTitle:@"分别压缩每个文件" target:self
                                              action:@selector(optionsFlagChanged:)];
    self.separateCheck.translatesAutoresizingMaskIntoConstraints = NO;
    self.separateCheck.toolTip = @"每个输入项各建一个归档，而不是合并成一个";

    // 折叠开关：NSBezelStyleDisclosure 会忽略标题（只画三角形），故改用
    // 无边框按钮 + SF Symbol 箭头 + 自绘标题，展开/收起时换箭头方向。
    self.advancedToggle = [self button:@"" action:@selector(toggleAdvanced:)];
    self.advancedToggle.bordered = NO;
    self.advancedToggle.buttonType = NSButtonTypePushOnPushOff;
    self.advancedToggle.state = NSControlStateValueOff;
    [self updateAdvancedToggleStyle];
    self.advancedToggle.toolTip = @"方法 / 字典 / 字长 / 匹配查找器 / 线程 / 加密算法 等专家参数";

    // 更新模式（§5.1「更新模式」，作用于添加操作）
    self.updateModePop = [self popup:@[@"跳过同名", @"替换同名"]
                              action:@selector(updateOptionsSummary:)];

    // 控件齐了就把用户上次的状态铺回去。放在这里而不是 loadView 末尾，是因为
    // 紧接着 loadView 会调 formatChanged: 刷一次禁用态——它读的是控件现值，
    // 先恢复再刷才能得到正确的联动结果（例如上次选的是 zip，字典/字长就该是灰的）。
    [self restoreCompressionOptions];
}

#pragma mark 「压缩选项」弹出面板

/// 面板里的行标签（左侧、次要色）。
- (NSTextField *)optionsLabel:(NSString *)s
{
    NSTextField *t = [self label:s];
    t.font = [NSFont systemFontOfSize:13];
    t.textColor = [NSColor labelColor];
    t.lineBreakMode = NSLineBreakByTruncatingTail;
    return t;
}

/// 一行「标签 + 控件」：标签固定宽，控件铺满剩余宽度。
/// 返回的行视图本身不带宽度，宽度由调用方给的左右约束决定。
- (NSView *)optionsLineWithLabel:(NSString *)title
                        control:(NSView *)control
                     labelWidth:(CGFloat)labelWidth
{
    NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *t = [self optionsLabel:title];
    t.textColor = [NSColor secondaryLabelColor];
    [row addSubview:t];
    [row addSubview:control];
    [NSLayoutConstraint activateConstraints:@[
        [t.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [t.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [t.widthAnchor constraintEqualToConstant:labelWidth],
        [control.leadingAnchor constraintEqualToAnchor:row.leadingAnchor
                                              constant:labelWidth + 8],
        [control.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [control.topAnchor constraintEqualToAnchor:row.topAnchor],
        [control.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
    ]];
    return row;
}

/// 折叠区里的「标签 + 开关 + 数值框」行（线程专用）。
- (NSView *)optionsLineWithLabel:(NSString *)title
                            toggle:(NSButton *)toggle
                              field:(NSTextField *)field
                         labelWidth:(CGFloat)labelWidth
                           fieldWidth:(CGFloat)fieldWidth
{
    NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *t = [self optionsLabel:title];
    t.textColor = [NSColor secondaryLabelColor];
    [row addSubview:t];
    [row addSubview:toggle];
    [row addSubview:field];
    [field.widthAnchor constraintEqualToConstant:fieldWidth].active = YES;
    [NSLayoutConstraint activateConstraints:@[
        [t.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [t.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [t.widthAnchor constraintEqualToConstant:labelWidth],
        [toggle.leadingAnchor constraintEqualToAnchor:row.leadingAnchor
                                            constant:labelWidth + 8],
        [toggle.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [field.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [field.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [field.leadingAnchor constraintGreaterThanOrEqualToAnchor:toggle.trailingAnchor
                                                         constant:8],
    ]];
    return row;
}

- (NSView *)buildOptionsView
{
    const CGFloat PAD   = 16;   // 面板左右内边距
    const CGFloat PANEL = 340;  // 面板内容宽度（参考面板 320，本面板多一行头部）
    const CGFloat LW    = 46;   // 分组内标签列宽
    const CGFloat GX    = 12;   // 分组卡片内边距
    const CGFloat ICO   = 22;   // 锁 / 眼睛按钮边长
    const CGFloat IGAP  = 6;
    const CGFloat ALW   = 76;   // 折叠区标签列宽

    Z7PanelView *box = [[Z7PanelView alloc] initWithFrame:NSZeroRect];
    box.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *head = [self label:@"压缩选项"];
    head.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    head.textColor = [NSColor secondaryLabelColor];

    NSTextField *fmtCap = [self label:@"格式"];
    fmtCap.font = [NSFont systemFontOfSize:12];
    fmtCap.textColor = [NSColor tertiaryLabelColor];

    // 下拉要放得下最长的 "tar.bz2"（改列表时记得同步核对宽度）
    [self.formatPop.widthAnchor constraintEqualToConstant:96].active = YES;
    [self.formatPop.heightAnchor constraintEqualToConstant:24].active = YES;

    NSButton *done = [self button:@"完成" action:@selector(closeOptions:)];
    done.bezelStyle = NSBezelStyleRounded;
    done.controlSize = NSControlSizeSmall;
    done.font = [NSFont systemFontOfSize:11];

    // ── 用途预设（面板第一行）────────────────────────────────────
    NSTextField *purposeCap = [self label:@"用途"];
    purposeCap.font = [NSFont systemFontOfSize:12];
    purposeCap.textColor = [NSColor tertiaryLabelColor];

    [self.presetPop.widthAnchor constraintEqualToConstant:224].active = YES;
    [self.presetPop.heightAnchor constraintEqualToConstant:24].active = YES;

    NSStackView *purposeRow = [NSStackView stackViewWithViews:@[purposeCap, self.presetPop]];
    purposeRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    purposeRow.alignment = NSLayoutAttributeCenterY;
    purposeRow.spacing = 8;
    purposeRow.translatesAutoresizingMaskIntoConstraints = NO;

    // ── 压缩方式（滑杆 + 刻度文字）────────────────────────────────
    NSTextField *cap = [self label:@"压缩方式："];
    cap.font = [NSFont systemFontOfSize:13];
    cap.textColor = [NSColor secondaryLabelColor];

    NSStackView *capRow = [NSStackView stackViewWithViews:@[cap, self.levelLabel]];
    capRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    capRow.alignment = NSLayoutAttributeCenterY;
    capRow.spacing = 6;
    capRow.translatesAutoresizingMaskIntoConstraints = NO;

    // 6 等分格，只在 0/1/3/5 号格放字 —— 存储 快速 正常 慢速（另两档无标签）
    NSArray<NSString *> *tickNames = @[@"存储", @"快速", @"", @"正常", @"", @"慢速"];
    NSMutableArray<NSView *> *cells = [NSMutableArray array];
    for (NSString *nm in tickNames) {
        NSTextField *t = [self label:nm];
        t.font = [NSFont systemFontOfSize:11];
        t.textColor = [NSColor tertiaryLabelColor];
        t.alignment = NSTextAlignmentCenter;
        [cells addObject:t];
    }
    NSStackView *ticks = [NSStackView stackViewWithViews:cells];
    ticks.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    ticks.alignment = NSLayoutAttributeCenterY;
    ticks.distribution = NSStackViewDistributionFillEqually;
    ticks.spacing = 0;
    ticks.translatesAutoresizingMaskIntoConstraints = NO;

    // ── 分组卡片：分卷 / 密码 / 重复 + 三个开关 ────────────────────
    Z7CardView *card = [[Z7CardView alloc] initWithFrame:NSZeroRect];
    card.translatesAutoresizingMaskIntoConstraints = NO;

    NSTextField *volL = [self optionsLabel:@"分卷"];
    NSTextField *pwL  = [self optionsLabel:@"密码"];
    NSTextField *rpL  = [self optionsLabel:@"重复"];

    for (NSTextField *f in @[self.password, self.passwordPlain,
                             self.passwordRepeat, self.passwordRepeatPlain]) {
        [f.heightAnchor constraintEqualToConstant:24].active = YES;
    }
    [self.volumeCombo.heightAnchor constraintEqualToConstant:24].active = YES;
    for (NSButton *b in @[self.passwordLockBtn, self.passwordEyeBtn]) {
        [b.widthAnchor constraintEqualToConstant:ICO].active = YES;
        [b.heightAnchor constraintEqualToConstant:ICO].active = YES;
    }

    for (NSView *v in @[volL, self.volumeCombo, pwL, self.password, self.passwordPlain,
                        self.passwordLockBtn, self.passwordEyeBtn, rpL,
                        self.passwordRepeat, self.passwordRepeatPlain,
                        self.encryptHeaderCheck, self.solidCheck, self.sfxCheck]) {
        [card addSubview:v];
    }

    const CGFloat CONTENT_X = GX + LW + 8;              // 控件列起点
    const CGFloat ICON_INSET = GX + ICO * 2 + IGAP * 2; // 密码行右侧给图标留的宽度

    [NSLayoutConstraint activateConstraints:@[
        // 分卷（铺满整行，含图标列）
        [volL.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:GX],
        [volL.widthAnchor constraintEqualToConstant:LW],
        [volL.centerYAnchor constraintEqualToAnchor:self.volumeCombo.centerYAnchor],
        [self.volumeCombo.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:CONTENT_X],
        [self.volumeCombo.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-GX],
        [self.volumeCombo.topAnchor constraintEqualToAnchor:card.topAnchor constant:GX],

        // 密码（掩码态与明文态同框，眼睛按钮切换显示哪一个）
        [pwL.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:GX],
        [pwL.widthAnchor constraintEqualToConstant:LW],
        [pwL.centerYAnchor constraintEqualToAnchor:self.password.centerYAnchor],
        [self.password.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:CONTENT_X],
        [self.password.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-ICON_INSET],
        [self.password.topAnchor constraintEqualToAnchor:self.volumeCombo.bottomAnchor constant:8],
        [self.passwordPlain.leadingAnchor constraintEqualToAnchor:self.password.leadingAnchor],
        [self.passwordPlain.trailingAnchor constraintEqualToAnchor:self.password.trailingAnchor],
        [self.passwordPlain.centerYAnchor constraintEqualToAnchor:self.password.centerYAnchor],
        [self.passwordLockBtn.leadingAnchor constraintEqualToAnchor:self.password.trailingAnchor
                                                          constant:IGAP],
        [self.passwordLockBtn.centerYAnchor constraintEqualToAnchor:self.password.centerYAnchor],
        [self.passwordEyeBtn.leadingAnchor constraintEqualToAnchor:self.passwordLockBtn.trailingAnchor
                                                         constant:IGAP],
        [self.passwordEyeBtn.centerYAnchor constraintEqualToAnchor:self.password.centerYAnchor],

        // 重复（与密码同左边界、同右边界）
        [rpL.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:GX],
        [rpL.widthAnchor constraintEqualToConstant:LW],
        [rpL.centerYAnchor constraintEqualToAnchor:self.passwordRepeat.centerYAnchor],
        [self.passwordRepeat.leadingAnchor constraintEqualToAnchor:self.password.leadingAnchor],
        [self.passwordRepeat.trailingAnchor constraintEqualToAnchor:self.password.trailingAnchor],
        [self.passwordRepeat.topAnchor constraintEqualToAnchor:self.password.bottomAnchor constant:8],
        [self.passwordRepeatPlain.leadingAnchor constraintEqualToAnchor:self.passwordRepeat.leadingAnchor],
        [self.passwordRepeatPlain.trailingAnchor constraintEqualToAnchor:self.passwordRepeat.trailingAnchor],
        [self.passwordRepeatPlain.centerYAnchor constraintEqualToAnchor:self.passwordRepeat.centerYAnchor],

        // 卡片内三个开关
        [self.encryptHeaderCheck.leadingAnchor constraintEqualToAnchor:card.leadingAnchor
                                                             constant:CONTENT_X],
        [self.encryptHeaderCheck.topAnchor constraintEqualToAnchor:self.passwordRepeat.bottomAnchor
                                                         constant:10],
        [self.solidCheck.leadingAnchor constraintEqualToAnchor:self.encryptHeaderCheck.leadingAnchor],
        [self.solidCheck.topAnchor constraintEqualToAnchor:self.encryptHeaderCheck.bottomAnchor constant:5],
        [self.sfxCheck.leadingAnchor constraintEqualToAnchor:self.encryptHeaderCheck.leadingAnchor],
        [self.sfxCheck.topAnchor constraintEqualToAnchor:self.solidCheck.bottomAnchor constant:5],
        [self.sfxCheck.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-GX],
    ]];

    // ── 卡片外四个开关 ────────────────────────────────────────────
    NSArray<NSButton *> *outer = @[self.excludeJunkCheck, self.verifyAfterCheck,
                                   self.deleteSourceCheck, self.separateCheck];

    // ── 高级参数折叠区（专家参数，默认收起）────────────────────────
    NSView *advBox = [self buildAdvancedOptionsView:ALW];
    self.advancedBox = advBox;
    advBox.hidden = YES;
    self.advancedZeroHeight = [advBox.heightAnchor constraintEqualToConstant:0];

    for (NSView *v in @[head, fmtCap, self.formatPop, done, purposeRow,
                        self.presetDetailLabel, capRow, self.levelSlider,
                        ticks, card, self.advancedToggle, advBox]) {
        [box addSubview:v];
    }
    for (NSButton *c in outer) [box addSubview:c];
    self.advancedZeroHeight.active = YES;

    NSMutableArray<NSLayoutConstraint *> *cs = [NSMutableArray arrayWithArray:@[
        // 头部
        [head.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:PAD],
        [head.topAnchor constraintEqualToAnchor:box.topAnchor constant:14],
        [done.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-PAD],
        [done.centerYAnchor constraintEqualToAnchor:head.centerYAnchor],
        [self.formatPop.trailingAnchor constraintEqualToAnchor:done.leadingAnchor constant:-8],
        [self.formatPop.centerYAnchor constraintEqualToAnchor:head.centerYAnchor],
        [fmtCap.trailingAnchor constraintEqualToAnchor:self.formatPop.leadingAnchor constant:-6],
        [fmtCap.centerYAnchor constraintEqualToAnchor:head.centerYAnchor],

        // 用途预设：头部下方整行，下面跟一行说明
        [purposeRow.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:PAD],
        [purposeRow.topAnchor constraintEqualToAnchor:head.bottomAnchor constant:10],
        [self.presetDetailLabel.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:PAD],
        [self.presetDetailLabel.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-PAD],
        [self.presetDetailLabel.topAnchor constraintEqualToAnchor:purposeRow.bottomAnchor constant:2],

        // 压缩方式
        [capRow.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:PAD],
        [capRow.topAnchor constraintEqualToAnchor:self.presetDetailLabel.bottomAnchor constant:10],
        [self.levelSlider.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:PAD],
        [self.levelSlider.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-PAD],
        [self.levelSlider.topAnchor constraintEqualToAnchor:capRow.bottomAnchor constant:8],

        // 刻度文字：与滑杆轨道对齐（轨道两端各内缩约一个滑块半径）
        [ticks.leadingAnchor constraintEqualToAnchor:self.levelSlider.leadingAnchor constant:11],
        [ticks.trailingAnchor constraintEqualToAnchor:self.levelSlider.trailingAnchor constant:-11],
        [ticks.topAnchor constraintEqualToAnchor:self.levelSlider.bottomAnchor constant:3],

        // 分组卡片
        [card.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:PAD],
        [card.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-PAD],
        [card.topAnchor constraintEqualToAnchor:ticks.bottomAnchor constant:12],

        // 卡片外四个开关（比卡片左边界再缩进 6pt，与参考面板一致）
        [self.excludeJunkCheck.leadingAnchor constraintEqualToAnchor:box.leadingAnchor
                                                            constant:PAD + 6],
        [self.excludeJunkCheck.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:12],
        [self.verifyAfterCheck.leadingAnchor constraintEqualToAnchor:self.excludeJunkCheck.leadingAnchor],
        [self.verifyAfterCheck.topAnchor constraintEqualToAnchor:self.excludeJunkCheck.bottomAnchor
                                                        constant:6],
        [self.deleteSourceCheck.leadingAnchor constraintEqualToAnchor:self.excludeJunkCheck.leadingAnchor],
        [self.deleteSourceCheck.topAnchor constraintEqualToAnchor:self.verifyAfterCheck.bottomAnchor
                                                         constant:6],
        [self.separateCheck.leadingAnchor constraintEqualToAnchor:self.excludeJunkCheck.leadingAnchor],
        [self.separateCheck.topAnchor constraintEqualToAnchor:self.deleteSourceCheck.bottomAnchor
                                                     constant:6],

        // 高级参数
        [self.advancedToggle.leadingAnchor constraintEqualToAnchor:box.leadingAnchor
                                                          constant:PAD - 2],
        [self.advancedToggle.topAnchor constraintEqualToAnchor:self.separateCheck.bottomAnchor
                                                      constant:12],
        [advBox.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:PAD],
        [advBox.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-PAD],
        [advBox.topAnchor constraintEqualToAnchor:self.advancedToggle.bottomAnchor constant:8],
        [advBox.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-14],

        [box.widthAnchor constraintEqualToConstant:PANEL],
    ]];
    [NSLayoutConstraint activateConstraints:cs];
    return box;
}

/// 折叠区：专家参数，单列排布。视图始终在树中，但内部约束只在展开时激活——
/// 收起时若让「高度 0」与内部约束链同时生效，二者必然冲突并打断其中一条。
- (NSView *)buildAdvancedOptionsView:(CGFloat)ALW
{
    NSView *box = [[NSView alloc] initWithFrame:NSZeroRect];
    box.translatesAutoresizingMaskIntoConstraints = NO;
    box.wantsLayer = YES;
    box.layer.masksToBounds = YES;

    NSArray<NSView *> *rows = @[
        [self optionsLineWithLabel:@"方法"       control:self.methodPop       labelWidth:ALW],
        [self optionsLineWithLabel:@"字典"       control:self.dictPop         labelWidth:ALW],
        [self optionsLineWithLabel:@"字长"       control:self.wordPop         labelWidth:ALW],
        [self optionsLineWithLabel:@"快速字节"   control:self.fastBytesField  labelWidth:ALW],
        [self optionsLineWithLabel:@"匹配查找器" control:self.matchPop        labelWidth:ALW],
        [self optionsLineWithLabel:@"固实分块"   control:self.solidBlockPop   labelWidth:ALW],
        [self optionsLineWithLabel:@"线程"       toggle:self.autoThreadsCheck
                              field:self.threadsField labelWidth:ALW fieldWidth:44],
        [self optionsLineWithLabel:@"加密算法"   control:self.encryptMethPop  labelWidth:ALW],
        [self optionsLineWithLabel:@"添加时"     control:self.updateModePop   labelWidth:ALW],
    ];
    for (NSView *r in rows) [box addSubview:r];

    NSMutableArray<NSLayoutConstraint *> *inner = [NSMutableArray array];
    [inner addObjectsFromArray:@[
        [rows.firstObject.topAnchor constraintEqualToAnchor:box.topAnchor],
        [rows.firstObject.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
        [rows.firstObject.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
        [rows.firstObject.heightAnchor constraintEqualToConstant:24],
    ]];
    for (NSUInteger i = 1; i < rows.count; i++) {
        [inner addObjectsFromArray:@[
            [rows[i].topAnchor constraintEqualToAnchor:rows[i - 1].bottomAnchor constant:6],
            [rows[i].leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
            [rows[i].trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
            [rows[i].heightAnchor constraintEqualToConstant:24],
        ]];
    }

    NSView *prev = rows.lastObject;
    for (NSButton *b in @[self.compressHeaderCheck, self.fullPathsCheck]) {
        [box addSubview:b];
        [inner addObjectsFromArray:@[
            [b.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:ALW + 8],
            [b.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:8],
        ]];
        prev = b;
    }
    [inner addObject:[prev.bottomAnchor constraintEqualToAnchor:box.bottomAnchor]];

    self.advancedContentConstraints = inner;
    return box;   // 内部约束由 toggleAdvanced: 按展开状态激活，此处不激活
}

- (void)showOptions:(id)sender
{
    if (!self.optionsPopover) {
        NSViewController *vc = [[NSViewController alloc] init];
        vc.view = [self buildOptionsView];

        self.optionsPopover = [[NSPopover alloc] init];
        self.optionsPopover.contentViewController = vc;
        self.optionsPopover.behavior = NSPopoverBehaviorSemitransient;
        self.optionsPopover.animates = YES;

        NSSize fit = vc.view.fittingSize;
        self.optionsPopover.contentSize = (fit.width > 200 && fit.height > 80)
            ? fit : NSMakeSize(340, 430);

        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(optionsPopoverDidClose:)
            name:NSPopoverDidCloseNotification
            object:self.optionsPopover];
    }
    [self syncPasswordFieldState];
    [self syncOptionsPopoverSize];

    // 锚点必须位于**窗口的视图层级里**，否则 showRelativeToRect:ofView: 无法定位、
    // 静默失败（弹层完全不出现）。
    //
    // 窗口是固定的紧凑尺寸，工具栏放不下的项会被 AppKit 收进「>>」溢出菜单；一旦被
    // 收起，该项的 view 就被移出工具栏层级，self.optionsBtn.window 变成 nil（探针
    // 实测：sender=NSMenuItem、btnWindow=0）。此时再拿按钮当锚点就是往游离视图上
    // 定位——点击菜单项毫无反应，正是「压缩选项点击后无反应」的根因。
    //
    // 因此分三级回退：按钮/ sender 视图在层级里就用它（弹在按钮下方，位置最自然）；
    // 都不可用就退到内容视图顶边中间——弹层从标题栏下方居中拉开，与工具栏同处一个
    // 视觉区域，用户不会找不到它。
    NSView *anchor = nil;
    NSRect anchorRect = NSZeroRect;
    if ([sender isKindOfClass:[NSView class]] && ((NSView *)sender).window) {
        anchor = (NSView *)sender;
        anchorRect = anchor.bounds;
    } else if (self.optionsBtn.window) {
        anchor = self.optionsBtn;
        anchorRect = anchor.bounds;
    } else if (self.view) {
        anchor = self.view;
        NSRect cb = anchor.bounds;
        // 1×1pt 的细条贴在内容区顶边正中：preferredEdge=MinY 把弹层挂在该矩形
        // 下沿，视觉上正好落在工具栏下方、水平居中。
        anchorRect = NSMakeRect(NSMidX(cb) - 0.5, NSMaxY(cb) - 1.0, 1.0, 1.0);
    }
    if (!anchor) { NSBeep(); return; }

    [self.optionsPopover showRelativeToRect:anchorRect
                                     ofView:anchor
                             preferredEdge:NSRectEdgeMinY];
    // 弹层出现后不要让第一个控件（分卷）自动获得焦点：面板是"看一眼/改一下"的
    // 辅助界面，进场就带高亮框会让人以为要立刻输入。
    NSWindow *pw = self.optionsPopover.contentViewController.view.window;
    [pw performSelector:@selector(makeFirstResponder:) withObject:nil afterDelay:0];
}

- (void)closeOptions:(id)s
{
    [self.optionsPopover close];
}

- (void)optionsPopoverDidClose:(NSNotification *)n
{
    [self updateOptionsSummary];
}

#pragma mark 面板交互（密码锁/眼睛、开关、高级折叠）

/// 密码行状态：掩码态与明文态互斥显示，锁按钮控制可编辑性，
/// 「加密文件名」只有在设有密码时才有意义。
- (void)syncPasswordFieldState
{
    BOOL revealed = self.passwordRevealed;
    self.password.hidden = revealed;
    self.passwordPlain.hidden = !revealed;
    self.passwordRepeat.hidden = revealed;
    self.passwordRepeatPlain.hidden = !revealed;
    if (revealed) {
        // 明文框当前可见 = 权威值，同步给隐藏的掩码框
        self.password.stringValue = self.passwordPlain.stringValue;
        self.passwordRepeat.stringValue = self.passwordRepeatPlain.stringValue;
    } else {
        // 掩码框当前可见 = 权威值，同步给隐藏的明文框
        self.passwordPlain.stringValue = self.password.stringValue;
        self.passwordRepeatPlain.stringValue = self.passwordRepeat.stringValue;
    }

    BOOL editable = !self.passwordLocked;
    for (NSTextField *f in @[self.password, self.passwordPlain,
                             self.passwordRepeat, self.passwordRepeatPlain]) {
        f.editable = editable;
        f.selectable = editable;
    }
    self.passwordLockBtn.image = Symbol(self.passwordLocked ? @"lock.fill" : @"lock.open", 13.0);
    self.passwordLockBtn.toolTip = self.passwordLocked ? @"解锁密码栏" : @"锁定密码栏，避免误改";

    BOOL hasPassword = self.passwordText.length > 0;
    self.passwordEyeBtn.enabled = hasPassword;
    self.passwordEyeBtn.contentTintColor = hasPassword ? [NSColor secondaryLabelColor]
                                                       : [NSColor tertiaryLabelColor];

    // 「加密文件名」需要密码；7z 之外的格式也不支持加密文件名
    BOOL is7z = [[self selectedFormat] isEqualToString:@"7z"];
    self.encryptHeaderCheck.enabled = hasPassword && is7z;
}

/// 当前密码（取可见的那个字段，两者已同步）。
- (NSString *)passwordText
{
    return self.passwordRevealed ? self.passwordPlain.stringValue : self.password.stringValue;
}

- (NSString *)passwordRepeatText
{
    return self.passwordRevealed ? self.passwordRepeatPlain.stringValue
                                 : self.passwordRepeat.stringValue;
}

- (void)passwordEdited:(id)s
{
    [self syncPasswordFieldState];
    [self updateOptionsSummary];
}

- (void)passwordLockClicked:(id)s
{
    self.passwordLocked = !self.passwordLocked;
    [self syncPasswordFieldState];
}

- (void)passwordEyeClicked:(id)s
{
    self.passwordRevealed = !self.passwordRevealed;
    [self syncPasswordFieldState];
}

/// 哪个开关被拨动都只影响摘要与联动禁用态，真正的取值在 currentOptions 里读。
- (void)optionsFlagChanged:(id)s
{
    // 「排除 Mac 资源文件」是用途预设的一部分，用户手动改它就说明预设已不适用。
    if (s == self.excludeJunkCheck) [self markPresetCustom];
    // 「分别压缩每个文件」与「排除 Mac 资源文件」互不影响，仅刷新摘要。
    [self updateOptionsSummary];
}

/// 折叠开关的箭头与标题（随展开状态切换）。无边框按钮的标题必须用
/// attributedTitle 才能拿到次要色——contentTintColor 只作用于图像。
- (void)updateAdvancedToggleStyle
{
    self.advancedToggle.image = Symbol(self.advancedExpanded ? @"chevron.down"
                                                             : @"chevron.right", 11.0);
    self.advancedToggle.imagePosition = NSImageLeft;
    self.advancedToggle.contentTintColor = [NSColor secondaryLabelColor];
    self.advancedToggle.attributedTitle =
        [[NSAttributedString alloc] initWithString:@"高级参数"
            attributes:@{NSFontAttributeName: [NSFont systemFontOfSize:12],
                         NSForegroundColorAttributeName: [NSColor secondaryLabelColor]}];
}

- (void)toggleAdvanced:(id)s
{
    self.advancedExpanded = (self.advancedToggle.state == NSControlStateValueOn);
    self.advancedBox.hidden = !self.advancedExpanded;
    [self updateAdvancedToggleStyle];

    // 两套约束互斥：展开时用内部尺寸，收起时用固定的 0 高度。
    // 同时激活会让「0 高度」与内部约束链冲突，Auto Layout 会打断其中一条。
    if (self.advancedExpanded) {
        self.advancedZeroHeight.active = NO;
        [NSLayoutConstraint activateConstraints:self.advancedContentConstraints];
    } else {
        [NSLayoutConstraint deactivateConstraints:self.advancedContentConstraints];
        self.advancedZeroHeight.active = YES;
    }
    [self syncOptionsPopoverSize];
}

/// 面板高度随折叠区展开/收起变化，弹层尺寸必须跟着重算。
- (void)syncOptionsPopoverSize
{
    NSView *root = self.optionsPopover.contentViewController.view;
    if (!root) return;
    [root layoutSubtreeIfNeeded];
    NSSize fit = root.fittingSize;
    if (fit.width > 200 && fit.height > 80) self.optionsPopover.contentSize = fit;
}

/// 密码一致性检查：两次输入不一致时给出行内提示并拒绝开始压缩。
- (BOOL)validatePasswordMatch:(NSString **)message
{
    NSString *pw = [self passwordText];
    NSString *rp = [self passwordRepeatText];
    if (!pw.length || [pw isEqualToString:rp]) return YES;
    if (message) *message = @"两次输入的密码不一致，请重新确认";
    return NO;
}

/// 状态栏右侧的摘要：让用户不必展开面板就知道「新建归档」会用什么参数。
/// 状态栏右侧那一段文字有两个来源，按优先级取：
///
///   1. 列表里有选中项 → 「已选 N 项 · 合计 X」，与访达窗口底部的写法一致；
///   2. 没有选中 → 新建归档的参数摘要（7z · 正常 · …）。
///
/// 参数摘要不会因此丢失：它始终挂在 summaryLabel 的 tooltip 上，而压缩面板本身
/// 也完整列出了每一项。
- (void)updateOptionsSummary
{
    Z7CompressionOptions *o = [self currentOptions];
    NSMutableArray *bits = [NSMutableArray arrayWithObject:(o.format.length ? o.format : @"7z")];
    [bits addObject:LevelNameForTick(self.levelSlider.integerValue)];
    if (o.password.length) [bits addObject:@"已设密码"];
    if (o.hasVolumeSize) [bits addObject:[NSString stringWithFormat:@"分卷 %@", o.volumeSizeText]];
    if (self.verifyAfterCheck.state == NSControlStateValueOn) [bits addObject:@"建包后校验"];
    if (self.deleteSourceCheck.state == NSControlStateValueOn) [bits addObject:@"删源文件"];
    if (self.separateCheck.state == NSControlStateValueOn) [bits addObject:@"逐个建包"];
    NSString *optionsSummary = [NSString stringWithFormat:@"新建归档：%@",
                                [bits componentsJoinedByString:@" · "]];
    self.summaryLabel.toolTip = optionsSummary;

    NSArray<Z7Node *> *sel = [self selectedNodes];
    if (sel.count) {
        unsigned long long total = 0;
        BOOL any = NO;
        for (Z7Node *n in sel) {
            if (n.hasSize) { total += n.size; any = YES; }
        }
        NSMutableString *s = [NSMutableString stringWithFormat:@"已选 %lu 项",
                              (unsigned long)sel.count];
        // 目录没有大小，整选目录时只是不追加合计，而不是报一个假的 0 B。
        if (any) [s appendFormat:@" · 合计 %@", HumanSize(total, YES, NO)];
        self.summaryLabel.stringValue = s;
        return;
    }
    self.summaryLabel.stringValue = optionsSummary;
}

#pragma mark 压缩选项的持久化

/// 按标题选中下拉项；标题为空或不在列表里就保持原选中。
/// 不做额外存在性校验是有意的：`selectItemWithTitle:` 对未知标题本就是 no-op，
/// 这样「旧版本存下的格式在新版本被移除」会自然回退到默认项，而不是选中空项。
static void Z7SelectPopupTitle(NSPopUpButton *p, NSString *title)
{
    if (!p || !title.length) return;
    [p selectItemWithTitle:title];
}

/// 从应用域恢复面板状态。
- (void)restoreCompressionOptions
{
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];

    // 用途预设先恢复：它只是下拉的选中态与说明文字，背后那些具体参数紧随其后
    // 逐项恢复。二者理论上应当自洽（预设与参数是同时写下去的），若用户手改过
    // plist 导致不自洽，以具体参数为准——下拉显示会与实际生效值不符，但至少
    // 不会悄悄改掉用户存下的格式。
    NSInteger purpose = [d integerForKey:kZ7OptPurposeKey];
    if (purpose < 0 || purpose > Z7PurposePresetCustom) purpose = Z7PurposePresetCustom;
    self.purposePreset = (Z7PurposePreset)purpose;
    [self.presetPop selectItemAtIndex:purpose];
    self.presetDetailLabel.stringValue = Z7PurposePresetDetail(self.purposePreset);

    Z7SelectPopupTitle(self.formatPop,  [d stringForKey:kZ7OptFormatKey]);

    NSInteger tick = [d integerForKey:kZ7OptLevelKey];
    if (tick < 0) tick = 0;
    if (tick > 5) tick = 5;   // 手工改过 plist 的越界值不能进 kLevelTickValues[]
    self.levelSlider.integerValue = tick;
    self.levelLabel.stringValue = LevelNameForTick(tick);

    Z7SelectPopupTitle(self.methodPop, [d stringForKey:kZ7OptMethodKey]);
    Z7SelectPopupTitle(self.dictPop,   [d stringForKey:kZ7OptDictKey]);
    Z7SelectPopupTitle(self.wordPop,   [d stringForKey:kZ7OptWordKey]);
    self.fastBytesField.stringValue = [d stringForKey:kZ7OptFastBytesKey] ?: @"";
    Z7SelectPopupTitle(self.matchPop,  [d stringForKey:kZ7OptMatchKey]);

    self.solidCheck.state = [d boolForKey:kZ7OptSolidKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    Z7SelectPopupTitle(self.solidBlockPop, [d stringForKey:kZ7OptSolidBlockKey]);
    self.autoThreadsCheck.state = [d boolForKey:kZ7OptAutoThreadsKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    self.threadsField.stringValue = [d stringForKey:kZ7OptThreadsKey] ?: @"";
    self.volumeCombo.stringValue  = [d stringForKey:kZ7OptVolumeKey] ?: @"";

    Z7SelectPopupTitle(self.encryptMethPop, [d stringForKey:kZ7OptEncMethKey]);
    self.encryptHeaderCheck.state = [d boolForKey:kZ7OptEncHeaderKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    self.compressHeaderCheck.state = [d boolForKey:kZ7OptCompHeaderKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    self.fullPathsCheck.state = [d boolForKey:kZ7OptFullPathsKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    self.excludeJunkCheck.state = [d boolForKey:kZ7OptExcludeJunkKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    self.verifyAfterCheck.state = [d boolForKey:kZ7OptVerifyKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    self.separateCheck.state = [d boolForKey:kZ7OptSeparateKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    Z7SelectPopupTitle(self.updateModePop, [d stringForKey:kZ7OptUpdateModeKey]);

    // 折叠区不能只设 hidden：改完 state 必须走一次 toggleAdvanced:，由它去摆
    // 「展开用内部约束 / 收起用 0 高度约束」这两套互斥约束。只设 hidden 会留下
    // 两套约束同时激活的冲突，Auto Layout 会打断其中一条。
    self.advancedToggle.state = [d boolForKey:kZ7OptAdvancedKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    if (self.advancedToggle.state == NSControlStateValueOn) [self toggleAdvanced:nil];

    // 放行保存。此前任何一次 updateOptionsSummary 都不写盘——那会儿控件还是
    // 硬编码初值，写下去等于把用户存下的设置就地抹掉。
    self.optionsRestored = YES;
}

/// 把面板现值写回应用域。
- (void)saveCompressionOptions
{
    if (!self.optionsRestored) return;

    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setObject:self.selectedFormat forKey:kZ7OptFormatKey];
    [d setInteger:self.levelSlider.integerValue forKey:kZ7OptLevelKey];
    [d setObject:(self.methodPop.titleOfSelectedItem ?: @"自动")  forKey:kZ7OptMethodKey];
    [d setObject:(self.dictPop.titleOfSelectedItem ?: @"自动")    forKey:kZ7OptDictKey];
    [d setObject:(self.wordPop.titleOfSelectedItem ?: @"自动")    forKey:kZ7OptWordKey];
    [d setObject:(self.fastBytesField.stringValue ?: @"")         forKey:kZ7OptFastBytesKey];
    [d setObject:(self.matchPop.titleOfSelectedItem ?: @"自动")   forKey:kZ7OptMatchKey];
    [d setBool:(self.solidCheck.state == NSControlStateValueOn)        forKey:kZ7OptSolidKey];
    [d setObject:(self.solidBlockPop.titleOfSelectedItem ?: @"分块不限") forKey:kZ7OptSolidBlockKey];
    [d setBool:(self.autoThreadsCheck.state == NSControlStateValueOn)  forKey:kZ7OptAutoThreadsKey];
    [d setObject:(self.threadsField.stringValue ?: @"")           forKey:kZ7OptThreadsKey];
    [d setObject:(self.volumeCombo.stringValue ?: @"")            forKey:kZ7OptVolumeKey];
    [d setObject:(self.encryptMethPop.titleOfSelectedItem ?: @"AES256") forKey:kZ7OptEncMethKey];
    [d setBool:(self.encryptHeaderCheck.state == NSControlStateValueOn) forKey:kZ7OptEncHeaderKey];
    [d setBool:(self.compressHeaderCheck.state == NSControlStateValueOn) forKey:kZ7OptCompHeaderKey];
    [d setBool:(self.fullPathsCheck.state == NSControlStateValueOn)     forKey:kZ7OptFullPathsKey];
    [d setBool:(self.excludeJunkCheck.state == NSControlStateValueOn)   forKey:kZ7OptExcludeJunkKey];
    [d setBool:(self.verifyAfterCheck.state == NSControlStateValueOn)   forKey:kZ7OptVerifyKey];
    [d setBool:(self.separateCheck.state == NSControlStateValueOn)      forKey:kZ7OptSeparateKey];
    [d setObject:(self.updateModePop.titleOfSelectedItem ?: @"跳过同名") forKey:kZ7OptUpdateModeKey];
    [d setBool:self.advancedExpanded forKey:kZ7OptAdvancedKey];
    [d setInteger:self.purposePreset forKey:kZ7OptPurposeKey];

    // 刻意不持久化的两项：
    //   * 密码 —— 把明文口令写进 plist 是实打实的安全缺陷。需要「记住密码」的场景
    //     （反复打开同一个加密归档）走的是钥匙串，与本面板这道「新建时的口令」无关。
    //   * 「压缩完成后删除源文件」 —— 不可逆的破坏性开关。每次重新勾选是更安全的
    //     默认：用户忘了上次勾着它，就会在没留意的情况下少掉一批源文件。
    //   两者都不是遗漏，改之前请先想清楚。
}

#pragma mark 归档树与空状态

- (void)buildTreeAndEmptyState
{
    self.outline = [[Z7OutlineView alloc] initWithFrame:NSZeroRect];
    self.outline.keyDelegate = self;
    self.outline.dataSource = self;
    self.outline.delegate = self;
    // 显式指定 .fullWidth：默认的"自动"样式在本机会解析为 .inset，于是空表被
    // 渲染成一叠带圆角的空白行块（旧界面截图里那一片灰条就是这么来的）。
    self.outline.style = NSTableViewStyleFullWidth;
    // 斑马纹在本机（FullWidth 样式 + 新版 AppKit）会一直画到最后一行之外的
    // 空白区域，Finder 列表视图实为无条纹纯色底，故关闭。
    self.outline.usesAlternatingRowBackgroundColors = NO;
    self.outline.allowsMultipleSelection = YES;
    self.outline.allowsColumnReordering = YES;
    self.outline.allowsColumnResizing = YES;
    self.outline.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    self.outline.rowHeight = 24;
    self.outline.indentationPerLevel = 14;
    self.outline.autosaveExpandedItems = NO;
    self.outline.autoresizesOutlineColumn = YES;
    self.outline.gridStyleMask = NSTableViewGridNone;
    self.outline.allowsEmptySelection = YES;
    // 拖出提取（§6.6）
    [self.outline setDraggingSourceOperationMask:NSDragOperationCopy forLocal:NO];
    [self.outline registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    // 双击：目录展开/收起，文件交给系统 Quick Look 预览——与 Finder、Keka 的手感一致。
    // （此前没有设 doubleAction，双击行毫无反应。）
    self.outline.target = self;
    self.outline.doubleAction = @selector(outlineDoubleClicked:);

    // §6.2 列：默认只展示 Finder 风格三列（名称/大小/修改时间），其余开发向
    // 技术列（压缩后/压缩率/CRC/方法/属性）默认隐藏，可在列头右键菜单中开启。
    // 每项 = @[标题, 宽度, 默认可见]
    NSArray *cols = @[
        @[@"名称", @340, @YES],
        @[@"大小", @90,  @YES],
        @[@"压缩后", @90, @NO],
        @[@"压缩率", @80, @NO],
        @[@"修改时间", @160, @YES],
        @[@"CRC", @100, @NO],
        @[@"方法", @100, @NO],
        @[@"属性", @90,  @NO],
    ];
    for (NSArray *c in cols) {
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:c[0]];
        col.title = c[0];
        col.width = [c[1] doubleValue];
        col.minWidth = 60;
        col.hidden = ![c[2] boolValue];
        col.sortDescriptorPrototype = [NSSortDescriptor sortDescriptorWithKey:c[0]
                                                                   ascending:YES
                                                                    selector:@selector(localizedStandardCompare:)];
        [self.outline addTableColumn:col];
    }
    self.outline.outlineTableColumn = self.outline.tableColumns.firstObject;

    // 列头右键菜单：勾选切换各列可见性（「名称」为大纲列，始终显示、不可隐藏）。
    [self buildColumnHeaderMenu];

    // 内容区的两个成员（表格与空状态）由 viewDidLayout 直接给定 frame，不走
    // Auto Layout —— 原因见 assembleContent 的说明。
    self.outlineScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    self.outlineScroll.translatesAutoresizingMaskIntoConstraints = YES;
    self.outlineScroll.documentView = self.outline;
    self.outlineScroll.hasVerticalScroller = YES;
    self.outlineScroll.hasHorizontalScroller = YES;
    self.outlineScroll.autohidesScrollers = YES;
    self.outlineScroll.drawsBackground = YES;
    self.outlineScroll.backgroundColor = [NSColor textBackgroundColor];
    self.outlineScroll.borderType = NSNoBorder;

    [self buildEmptyState];
}

- (void)buildEmptyState
{
    self.emptyIcon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    self.emptyIcon.translatesAutoresizingMaskIntoConstraints = NO;
    self.emptyIcon.imageScaling = NSImageScaleProportionallyUpOrDown;
    self.emptyIcon.contentTintColor = [NSColor tertiaryLabelColor];
    [self.emptyIcon.widthAnchor constraintEqualToConstant:54].active = YES;
    [self.emptyIcon.heightAnchor constraintEqualToConstant:54].active = YES;

    self.emptyTitle = [self label:@"未打开归档"];
    self.emptyTitle.font = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
    self.emptyTitle.textColor = [NSColor labelColor];
    self.emptyTitle.alignment = NSTextAlignmentCenter;

    self.emptySubtitle = [self label:@""];
    self.emptySubtitle.font = [NSFont systemFontOfSize:12];
    self.emptySubtitle.textColor = [NSColor secondaryLabelColor];
    self.emptySubtitle.alignment = NSTextAlignmentCenter;
    self.emptySubtitle.lineBreakMode = NSLineBreakByWordWrapping;
    self.emptySubtitle.maximumNumberOfLines = 2;
    [self.emptySubtitle.widthAnchor constraintLessThanOrEqualToConstant:380].active = YES;

    self.emptyButton = [self button:@"打开归档…" action:@selector(doOpen:)];

    NSStackView *stack = [NSStackView stackViewWithViews:@[self.emptyIcon, self.emptyTitle,
                                                           self.emptySubtitle, self.emptyButton]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 8;
    [stack setCustomSpacing:18 afterView:self.emptySubtitle];
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    self.emptyState = [[Z7PaneView alloc] initWithFrame:NSZeroRect];
    self.emptyState.translatesAutoresizingMaskIntoConstraints = YES;
    [self.emptyState addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:self.emptyState.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:self.emptyState.centerYAnchor constant:-14],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.emptyState.leadingAnchor
                                                        constant:24],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.emptyState.trailingAnchor
                                                       constant:-24],
    ]];
}

#pragma mark 列头右键菜单（切换列可见性）

- (void)buildColumnHeaderMenu
{
    NSMenu *menu = [[NSMenu alloc] initWithTitle:L(@"列")];
    for (NSTableColumn *col in self.outline.tableColumns) {
        if ([col.identifier isEqualToString:@"名称"]) continue;   // 名称不可隐藏
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:col.title
                                                      action:@selector(toggleColumn:)
                                               keyEquivalent:@""];
        item.target = self;
        item.representedObject = col;
        item.state = col.hidden ? NSControlStateValueOff : NSControlStateValueOn;
        [menu addItem:item];
    }
    self.outline.headerView.menu = menu;
}

- (void)toggleColumn:(NSMenuItem *)sender
{
    NSTableColumn *col = sender.representedObject;
    if (!col || [col.identifier isEqualToString:@"名称"]) return;
    col.hidden = !col.hidden;
    sender.state = col.hidden ? NSControlStateValueOff : NSControlStateValueOn;
    [self.outline.headerView setNeedsDisplay:YES];
}

/// 自下而上分配：状态栏 30 → 分隔线 1 →（展开时）日志抽屉 132 + 分隔线 1 → 内容区。
/// 表格与空状态共用内容区矩形，互斥显示，因此两者 frame 始终一致；日志抽屉同样
/// 在此定框（原因见 assembleContent 的说明）。
- (void)viewDidLayout
{
    [super viewDidLayout];
    [self layoutContentFrames];
}

- (void)layoutContentFrames
{
    const CGFloat statusH = 30.0;
    const CGFloat ruleH = 1.0;
    const CGFloat drawerH = 132.0;

    NSRect b = self.drop.bounds;
    CGFloat bottom = statusH + ruleH;               // 31

    if (self.logVisible) {
        self.logSeparator.frame = NSMakeRect(0.0, bottom + drawerH, NSWidth(b), ruleH);
        self.logScroll.frame = NSMakeRect(0.0, bottom, NSWidth(b), drawerH);
        bottom += drawerH + ruleH;                  // 164
    } else {
        self.logScroll.frame = NSZeroRect;
        self.logSeparator.frame = NSZeroRect;
    }

    NSRect r = NSMakeRect(0.0, bottom, NSWidth(b), MAX(0.0, NSHeight(b) - bottom));

    // 内容区再切成：面包屑（顶部 34pt）＋ 左内容 ＋ 右侧详情面板 ＋ 悬浮动作条（覆盖）。
    // 窄窗时收起详情面板：它固定 208pt，窗口 460pt 时会把列表压到 240pt 以下，
    // 那时「看清文件名」比「看到文件信息」重要。
    // 40 而不是 34：整条背景是 36 高（上下各留 2），34 会让它贴边、上下的
    // 圆角被内容区切掉一半。
    const CGFloat crumbH = 40.0;
    const CGFloat gap = 12.0;
    const BOOL showPane = (NSWidth(r) >= 620.0) && self.archivePath.length > 0;
    const CGFloat paneW = showPane ? Z7DetailPaneWidth : 0.0;
    const CGFloat leftW = MAX(0.0, NSWidth(r) - (showPane ? paneW + gap : 0.0));

    NSRect body = NSMakeRect(0.0, NSMinY(r), leftW, NSHeight(r));
    NSRect crumb = NSMakeRect(0.0, NSMaxY(r) - crumbH, leftW, crumbH);
    NSRect content = NSMakeRect(0.0, NSMinY(body), leftW, MAX(0.0, NSHeight(body) - crumbH));

    self.crumbBar.frame = crumb;
    self.outlineScroll.frame = content;
    self.iconScroll.frame = content;
    self.browser.frame = NSInsetRect(content, 8, 6);
    self.emptyState.frame = NSMakeRect(0.0, NSMinY(r), NSWidth(r), NSHeight(r));
    self.detailPane.frame = showPane
        ? NSMakeRect(NSMaxX(r) - paneW - 8.0, NSMinY(r) + 8.0, paneW, NSHeight(r) - 16.0)
        : NSZeroRect;
    // 显隐必须在这里定：updateEmptyState 跑在布局之前，那时 frame 还是 0，
    // 按「宽度 < 1」判隐藏会让面板永远不出现。
    self.detailPane.hidden = !showPane || self.displayRoots.count == 0;

    [self.actionBar sizeToFitContent];
    NSSize barSize = self.actionBar.frame.size;
    self.actionBar.frame = NSMakeRect(16.0, NSMinY(content) + 14.0, barSize.width, barSize.height);

    // 图标视图自己管滚动，但必须跟着可视区一起变尺寸，否则换窗口大小时
    // 它会保留旧宽度、右侧留出一条空白。
    self.iconView.frame = NSMakeRect(0, 0, NSWidth(content), NSHeight(content));
}

/// 只有真的没有内容可显示时才占据整个内容区——空状态与表格互斥，不叠加。
- (void)updateEmptyState
{
    BOOL hasContent = (self.displayRoots.count > 0);
    self.emptyState.hidden = hasContent;
    self.crumbBar.hidden = !hasContent;
    self.actionBar.hidden = !hasContent;
    // 详情面板的显隐由 layoutContentFrames 依据实际宽度决定（见那里的说明）。
    // 三视图互斥：只有当前模式对应那个可见，其余收起。
    self.outlineScroll.hidden = !hasContent || self.viewMode != 1;
    self.iconScroll.hidden = !hasContent || self.viewMode != 0;
    self.browser.hidden = !hasContent || self.viewMode != 2;
    if (hasContent) return;

    NSImage *icon = nil;
    if (!self.archivePath.length) {
        icon = Symbol(@"archivebox", 44.0);
        self.emptyTitle.stringValue = @"未打开归档";
        self.emptySubtitle.stringValue = @"把归档或文件夹拖到这里，或点按工具栏中的「打开归档」。";
        self.emptyButton.hidden = NO;
    } else if (self.filtering) {
        icon = Symbol(@"magnifyingglass", 44.0);
        self.emptyTitle.stringValue = @"没有匹配的条目";
        self.emptySubtitle.stringValue = [NSString stringWithFormat:@"没有名称包含「%@」的条目。",
                                          self.searchField.stringValue];
        self.emptyButton.hidden = YES;
    } else {
        icon = Symbol(@"archivebox", 44.0);
        self.emptyTitle.stringValue = @"归档为空";
        self.emptySubtitle.stringValue = @"这个归档里没有任何条目。";
        self.emptyButton.hidden = YES;
    }
    self.emptyIcon.image = icon;
    self.emptyIcon.hidden = (icon == nil);
}

#pragma mark 日志抽屉

- (void)buildLogDrawer
{
    self.log = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 400, 132)];
    self.log.editable = NO;
    self.log.selectable = YES;
    self.log.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.log.textContainerInset = NSMakeSize(10, 8);
    self.log.autoresizingMask = NSViewWidthSizable;
    self.log.minSize = NSMakeSize(0, 0);
    self.log.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    self.log.verticallyResizable = YES;
    self.log.horizontallyResizable = NO;
    self.log.textContainer.widthTracksTextView = YES;

    self.logScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    // 与内容区同理：交给 Auto Layout 会被整棵跳过绘制，因此显式定位。
    self.logScroll.translatesAutoresizingMaskIntoConstraints = YES;
    self.logScroll.documentView = self.log;
    self.logScroll.hasVerticalScroller = YES;
    self.logScroll.autohidesScrollers = YES;
    self.logScroll.drawsBackground = YES;
    self.logScroll.backgroundColor = [NSColor textBackgroundColor];
    self.logScroll.borderType = NSNoBorder;

    // 日志上方的分隔线。收起时两者一起隐藏，不留空白。
    self.logSeparator = [[NSBox alloc] initWithFrame:NSZeroRect];
    self.logSeparator.boxType = NSBoxSeparator;
    self.logSeparator.translatesAutoresizingMaskIntoConstraints = YES;
}

- (void)setLogVisible:(BOOL)visible
{
    _logVisible = visible;
    self.logSeparator.hidden = !visible;
    self.logScroll.hidden = !visible;
    self.logBtn.state = visible ? NSControlStateValueOn : NSControlStateValueOff;
    // 日志抽屉与内容区共用显式 frame，切换后立刻重排一次，不等下一次布局循环。
    [self layoutContentFrames];
}

- (void)toggleLog:(id)s
{
    [self setLogVisible:!self.logVisible];
    if (self.logVisible) {
        NSUInteger len = self.log.string.length;
        [self.log scrollRangeToVisible:NSMakeRange(len, 0)];
    }
}

- (void)clearLog:(id)s
{
    self.log.string = @"";
}

#pragma mark 状态栏

- (void)buildStatusBar
{
    self.statusBar = [[Z7BarView alloc] initWithFrame:NSZeroRect];
    self.statusBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.statusBar.heightAnchor constraintEqualToConstant:30].active = YES;

    self.statusLabel = [self label:@"就绪"];
    self.statusLabel.font = [NSFont systemFontOfSize:12];
    self.statusLabel.textColor = [NSColor labelColor];
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.statusLabel setContentHuggingPriority:NSLayoutPriorityDefaultLow - 1
                                 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.statusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                               forOrientation:NSLayoutConstraintOrientationHorizontal];

    self.summaryLabel = [self label:@""];
    self.summaryLabel.font = [NSFont systemFontOfSize:11];
    self.summaryLabel.textColor = [NSColor secondaryLabelColor];
    self.summaryLabel.alignment = NSTextAlignmentRight;

    self.progress = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.progress.translatesAutoresizingMaskIntoConstraints = NO;
    self.progress.style = NSProgressIndicatorStyleBar;
    self.progress.indeterminate = NO;
    self.progress.minValue = 0; self.progress.maxValue = 100;
    self.progress.controlSize = NSControlSizeSmall;
    [self.progress.widthAnchor constraintEqualToConstant:120].active = YES;

    self.cancelBtn = [NSButton buttonWithTitle:@"停止" target:self action:@selector(doCancel:)];
    self.cancelBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.cancelBtn.controlSize = NSControlSizeSmall;
    self.cancelBtn.toolTip = @"停止当前任务（⌘.）";
    self.cancelBtn.hidden = YES;

    // Flow 主动作在**底部悬浮动作条**里（ArcZip 的位置），状态栏只放状态。
    // 早期版本把紫色按钮塞在状态栏右侧，与「全部解压」分成两处，用户要点两下才
    // 找得到——这是本节改为动作条的直接原因。
    NSStackView *row = [NSStackView stackViewWithViews:@[self.statusLabel, self.summaryLabel,
                                                         self.progress, self.cancelBtn]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeCenterY;
    row.distribution = NSStackViewDistributionFill;
    row.spacing = 10;
    row.edgeInsets = NSEdgeInsetsMake(0, 12, 0, 12);
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self.statusBar addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.topAnchor constraintEqualToAnchor:self.statusBar.topAnchor],
        [row.leadingAnchor constraintEqualToAnchor:self.statusBar.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:self.statusBar.trailingAnchor],
        [row.bottomAnchor constraintEqualToAnchor:self.statusBar.bottomAnchor],
    ]];
}

#pragma mark 组装

- (void)assembleContent
{
    NSBox *statusSeparator = [self separator];

    // 底部两件套（分隔线 → 状态栏）自下而上钉死。状态栏是自定义不透明视图，
    // 交给 Auto Layout 摆放可以正常绘制（见下方关于内容区的说明）。
    NSArray<NSView *> *rows = @[statusSeparator, self.statusBar];
    for (NSView *v in rows) {
        [self.drop addSubview:v];
        [NSLayoutConstraint activateConstraints:@[
            [v.leadingAnchor constraintEqualToAnchor:self.drop.leadingAnchor],
            [v.trailingAnchor constraintEqualToAnchor:self.drop.trailingAnchor],
        ]];
    }
    [NSLayoutConstraint activateConstraints:@[
        [self.statusBar.bottomAnchor constraintEqualToAnchor:self.drop.bottomAnchor],
        [statusSeparator.bottomAnchor constraintEqualToAnchor:self.statusBar.topAnchor],
    ]];

    // 内容区（表格 / 空状态）与日志抽屉刻意不走 Auto Layout，改由 viewDidLayout
    // 直接给 frame。原因：本机环境下，NSScrollView 一旦交给 Auto Layout 管理，
    // 即使 frame、bounds、hidden、alpha、层级全部正确、布局也无歧义，AppKit 依然
    // 会把它们连同各自整棵子树一起跳过绘制（界面上是一片空白）。同一窗口里显式
    // 设定 frame 的视图、以及底部按约束摆放的状态栏都正常显示；这条差异经过
    // 逐一排除（尺寸推导 / 布局歧义 / 隐藏祖先 / 顶边锚定 / 工具栏样式 /
    // drawRect: / layer 承载）后仍稳定复现，因此按可工作的方式实现。
    [self.drop addSubview:self.logSeparator];
    [self.drop addSubview:self.logScroll];
    [self.drop addSubview:self.outlineScroll];
    [self.drop addSubview:self.iconScroll];
    [self.drop addSubview:self.browser];
    [self.drop addSubview:self.crumbBar];
    [self.drop addSubview:self.detailPane];
    [self.drop addSubview:self.actionBar];
    [self.drop addSubview:self.emptyState];

    // 内容区（表格/空状态/日志）用显式 frame，窗口的内容自适应尺寸会因此变得
    // 很小、开窗即被压成一条。补一条最小宽度约束，等价于声明内容区的最小尺寸。
    [[self.drop.widthAnchor constraintGreaterThanOrEqualToConstant:460] setActive:YES];


    // 右键菜单（§6.4）不在这里挂。
    //
    // 原实现是一个 4 项的静态 NSMenu（解压所选… / 预览 / 删除）赋给 self.outline.menu，
    // 它表达不了「点在有行的地方 vs 空白处」「归档是否已打开」这些区分，也没有
    // 拷贝路径、在访达中显示这类顺手动作。改由 Z7OutlineView 重写 menuForEvent:
    // 现场构建——内容与可用性见 MainViewController 的 outline:menuForRow:。
    //
    // ⚠️ 别再给 self.outline.menu 赋值：重写后的 menuForEvent: 直接返回自建菜单、
    // 从不读 self.menu，那个赋值会变成没人用的死代码，误导后来者以为菜单是静态的。
}


#pragma mark 工作区外观（面包屑 / 三视图 / 详情 / 动作条）

static NSString *Z7ShortDate(NSDate *d)
{
    if (!d) return @"—";
    return [NSDateFormatter localizedStringFromDate:d
                                         dateStyle:NSDateFormatterMediumStyle
                                         timeStyle:NSDateFormatterShortStyle];
}

- (void)buildWorkspaceChrome
{
    self.dirBack = [NSMutableArray array];
    self.dirForward = [NSMutableArray array];
    self.thumbCache = [NSMutableDictionary dictionary];
    self.thumbLoading = [NSMutableSet set];
    self.browserLevels = [NSMutableArray array];
    self.currentDirPath = @"";
    self.currentDirNodes = @[];

    // 视图模式记在 defaults 里：用户选了分栏视图，下次打开同一个归档还在分栏。
    NSInteger saved = [[NSUserDefaults standardUserDefaults] integerForKey:@"Z7WorkspaceViewMode"];
    self.viewMode = (saved >= Z7WorkspaceViewIcons && saved <= Z7WorkspaceViewColumns)
                  ? saved : Z7WorkspaceViewIcons;

    __weak MainViewController *weakSelf = self;

    self.crumbBar = [[Z7BreadcrumbBar alloc] initWithFrame:NSZeroRect];
    // 整条浅底：ArcZip 的面包屑是一整条，不是几个漂浮的灰块。
    self.crumbBar.showsToolbarBackground = YES;
    self.crumbBar.onBack = ^{ [weakSelf dirGoBack]; };
    self.crumbBar.onForward = ^{ [weakSelf dirGoForward]; };
    self.crumbBar.onUp = ^{ [weakSelf dirGoUp]; };
    self.crumbBar.onPick = ^(NSString *p) { [weakSelf setCurrentDirectory:p pushHistory:YES]; };

    // 图标视图
    NSCollectionViewFlowLayout *flow = [[NSCollectionViewFlowLayout alloc] init];
    flow.itemSize = NSMakeSize(100, 104);
    flow.minimumInteritemSpacing = 10;
    flow.minimumLineSpacing = 16;
    flow.sectionInset = NSEdgeInsetsMake(18, 16, 18, 16);

    self.iconView = [[NSCollectionView alloc] initWithFrame:NSZeroRect];
    self.iconView.collectionViewLayout = flow;
    self.iconView.dataSource = self;
    self.iconView.delegate = self;
    self.iconView.selectable = YES;
    self.iconView.allowsMultipleSelection = YES;
    self.iconView.backgroundColors = @[[NSColor clearColor]];
    [self.iconView registerClass:[Z7IconItem class] forItemWithIdentifier:@"icon"];
    [self.iconView registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    [self.iconView setDraggingSourceOperationMask:NSDragOperationCopy forLocal:NO];
    NSClickGestureRecognizer *dbl =
        [[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(iconDoubleClick:)];
    dbl.numberOfClicksRequired = 2;
    [self.iconView addGestureRecognizer:dbl];

    self.iconScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    self.iconScroll.drawsBackground = YES;
    self.iconScroll.backgroundColor = [NSColor textBackgroundColor];
    self.iconScroll.hasVerticalScroller = YES;
    self.iconScroll.autohidesScrollers = YES;
    self.iconScroll.borderType = NSNoBorder;
    self.iconScroll.documentView = self.iconView;

    // 分栏视图：用 NSBrowser 而不是自建三列表格。它本来就是 Finder 分栏的那套
    // 交互（逐列展开、键盘左右进出、自动滚动到选中列），自建只能做到「像」。
    self.browser = [[NSBrowser alloc] initWithFrame:NSZeroRect];
    self.browser.delegate = self;
    self.browser.allowsMultipleSelection = NO;
    self.browser.allowsEmptySelection = YES;
    self.browser.hasHorizontalScroller = YES;
    self.browser.separatesColumns = NO;
    self.browser.takesTitleFromPreviousColumn = NO;
    self.browser.minColumnWidth = 170;
    // 不要设 rowHeight：本类走的是「矩阵代理」（numberOfRowsInColumn + willDisplayCell），
    // AppKit 对这条路径明确禁止 setRowHeight:，设了直接抛
    // 「setRowHeight: is not supported for browsers with matrix delegates」，
    // 而且是**在窗口挂载时**才抛，表现为启动即崩。行高改由 cell 自身决定。
    self.browser.columnResizingType = NSBrowserNoColumnResizing;
    self.browser.backgroundColor = [NSColor textBackgroundColor];
    self.browser.target = self;
    self.browser.action = @selector(browserSelectionChanged:);
    self.browser.doubleAction = @selector(browserDoubleClicked:);

    self.detailPane = [[Z7DetailPane alloc] initWithFrame:NSZeroRect];

    // 底部悬浮动作条：Flow 主动作 + 全部解压 + 预览。
    self.actionBar = [[Z7FloatingBar alloc] initWithFrame:NSZeroRect];
    self.flowPill = [Z7PillButton pill:@"解压" symbol:@"bolt.fill" key:nil];
    self.flowPill.tinted = YES;
    self.flowPill.target = self;
    self.flowPill.action = @selector(doFlow:);
    self.flowPill.hidden = YES;

    self.extractAllPill = [Z7PillButton pill:@"全部解压" symbol:@"arrow.down.to.line" key:@"⏎"];
    self.extractAllPill.target = self;
    self.extractAllPill.action = @selector(doExtract:);

    self.previewPill = [Z7PillButton pill:@"预览" symbol:@"eye" key:@"空格"];
    self.previewPill.target = self;
    self.previewPill.action = @selector(doPreview:);

    [self.actionBar.stack addArrangedSubview:self.flowPill];
    [self.actionBar.stack addArrangedSubview:self.extractAllPill];
    [self.actionBar.stack addArrangedSubview:self.previewPill];

    // 视图切换：三段单选的图标控件。用 NSSegmentedControl 而不是三个按钮，
    // 因为「三选一」的语义、键盘左右切换、辅助功能角色系统都已经做对了。
    // 三个裸图标 + 紫色选中段。ArcZip 的工具栏里就是这种：没有分段控件的外框，
    // 只看得见图标，选中的那一个是紫底圆角。
    Z7IconSegmented *seg = [[Z7IconSegmented alloc] initWithFrame:NSZeroRect];
    seg.symbolNames = @[@"square.grid.2x2", @"list.bullet", @"rectangle.split.3x1"];
    seg.selectedIndex = self.viewMode;
    seg.segmentWidth = 32.0;
    seg.toolTip = @"图标 / 列表 / 分栏";
    __weak MainViewController *weakSeg = self;
    seg.onChange = ^(NSInteger idx) {
        [weakSeg setViewModeFromSegment:idx];
    };
    self.iconSegmented = seg;
    self.viewSwitch = nil;
}

- (NSImage *)viewSwitchImage:(NSString *)name
{
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    NSImageSymbolConfiguration *cfg =
        [NSImageSymbolConfiguration configurationWithPointSize:12 weight:NSFontWeightMedium];
    return [img imageWithSymbolConfiguration:cfg];
}

- (void)setViewModeFromSegment:(NSInteger)m
{
    if (m == self.viewMode) return;
    self.viewMode = m;
    [[NSUserDefaults standardUserDefaults] setInteger:m forKey:@"Z7WorkspaceViewMode"];
    [self updateEmptyState];
    [self refreshWorkspace];
    [self layoutContentFrames];
}

- (void)viewModeChanged:(id)s
{
    NSInteger m = self.viewSwitch.selectedSegment;
    if (m == self.viewMode) return;
    self.viewMode = m;
    [[NSUserDefaults standardUserDefaults] setInteger:m forKey:@"Z7WorkspaceViewMode"];
    [self updateEmptyState];
    [self refreshWorkspace];
    [self layoutContentFrames];
}

/// 切到某个目录（面包屑、双击目录、Mini 放大都汇到这里）。
- (void)setCurrentDirectory:(NSString *)path pushHistory:(BOOL)push
{
    NSString *target = path ?: @"";
    if (push && ![target isEqualToString:self.currentDirPath ?: @""]) {
        [self.dirBack addObject:self.currentDirPath ?: @""];
        [self.dirForward removeAllObjects];
    }
    self.currentDirPath = target;
    [self refreshWorkspace];
}

- (void)dirGoBack
{
    if (!self.dirBack.count) return;
    NSString *p = self.dirBack.lastObject;
    [self.dirBack removeLastObject];
    [self.dirForward addObject:self.currentDirPath ?: @""];
    self.currentDirPath = p;
    [self refreshWorkspace];
}

- (void)dirGoForward
{
    if (!self.dirForward.count) return;
    NSString *p = self.dirForward.lastObject;
    [self.dirForward removeLastObject];
    [self.dirBack addObject:self.currentDirPath ?: @""];
    self.currentDirPath = p;
    [self refreshWorkspace];
}

- (void)dirGoUp
{
    // 已经在根目录、但坐在一层嵌套包里：⬆ 退回外层归档，并恢复当时的目录。
    if (!self.currentDirPath.length && self.nestedStack.count) {
        NSDictionary<NSString *, NSString *> *s = self.nestedStack.lastObject;
        NSMutableArray *st = [self.nestedStack mutableCopy];
        [st removeLastObject];
        self.nestedStack = st;
        NSString *outer = s[@"archive"];
        NSString *dir = s[@"dir"] ?: @"";
        self.restoringNested = YES;   // 让 openArchive 别把这层栈清掉
        [self openArchive:outer thenRun:^(BOOL ok) {
            self.restoringNested = NO;
            if (ok) [self setCurrentDirectory:dir pushHistory:NO];
        }];
        return;
    }
    if (!self.currentDirPath.length) return;
    [self setCurrentDirectory:self.currentDirPath.stringByDeletingLastPathComponent
                  pushHistory:YES];
}

/// 双击包内归档：解到临时目录，挂为新文档进下一层；外层状态压栈供 ⬆ 回退。
- (void)enterNestedArchive:(Z7Node *)n
{
    if (n.index == UINT32_MAX) return;
    NSString *outerPath = self.archivePath;
    NSString *outerDir = self.currentDirPath;
    NSString *tmp = [[Z7TempRegistry shared] newDirectoryWithPrefix:@"nested" error:NULL];
    if (!tmp) return;

    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindExtract;
    t.title = [NSString stringWithFormat:@"正在进入 %@", n.name];
    t.archivePath = self.archivePath;
    t.indices = @[@(n.index)];
    t.destDir = tmp;
    Z7CompressionOptions *opts = [self currentOptions];
    opts.password = [self archivePassword];
    t.options = opts;

    __weak MainViewController *weakSelf = self;
    [self runTask:t after:^(BOOL ok, NSError *error) {
        MainViewController *me = weakSelf;
        if (!me) return;
        // 与 doPreview 同一条寻径规则：引擎按条目完整路径落盘，先按 n.path 找，
        // 再兜底按 basename（兼容剥掉前缀的归档）。
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *produced = [t.destDir stringByAppendingPathComponent:n.path];
        if (![fm fileExistsAtPath:produced]) {
            NSString *byName = [t.destDir stringByAppendingPathComponent:n.name];
            if ([fm fileExistsAtPath:byName]) produced = byName;
        }
        if (!ok || ![fm fileExistsAtPath:produced]) {
            [me showStatus:[NSString stringWithFormat:@"无法进入 %@：%@",
                            n.name, error.localizedDescription ?: @"无法提取条目"]];
            return;
        }
        // 压栈必须在 openArchive **成功之后**：openArchive 开头会把嵌套栈清掉
        // （「换归档 = 旧栈作废」），先压再开等于白压——实测就是这个顺序问题
        // 让工作区里 ⬆ 弹不回外层（Mini 走 reloadArchive 没这条清理，所以好的）。
        [me openArchive:produced thenRun:^(BOOL ok2) {
            if (!ok2) return;
            NSMutableArray *st = [me.nestedStack mutableCopy] ?: [NSMutableArray array];
            [st addObject:@{@"archive": outerPath ?: @"", @"dir": outerDir ?: @""}];
            me.nestedStack = st;
        }];
    }];
}

/// 按归档内路径取该目录的子项。逐段下钻而不是全树扫描：目录层级通常只有几层。
- (NSArray<Z7Node *> *)nodesInDirectory:(NSString *)path
{
    if (!self.roots.count) return @[];
    if (!path.length) return self.roots;

    NSArray<Z7Node *> *level = self.roots;
    Z7Node *found = nil;
    for (NSString *part in [path componentsSeparatedByString:@"/"]) {
        if (!part.length) continue;
        found = nil;
        for (Z7Node *n in level) {
            if ([n.name isEqualToString:part]) { found = n; break; }
        }
        if (!found) return @[];
        level = found.children;
    }
    return found ? found.children : @[];
}

- (void)refreshWorkspace
{
    self.currentDirNodes = [self nodesInDirectory:self.currentDirPath];

    NSArray *crumbs = Z7CrumbsForPath(self.archivePath.lastPathComponent, self.currentDirPath);
    [self.crumbBar updateWithCrumbs:crumbs
                            canBack:self.dirBack.count > 0
                         canForward:self.dirForward.count > 0];

    [self.iconView reloadData];
    [self.browserLevels removeAllObjects];
    [self.browserLevels addObject:self.currentDirNodes ?: @[]];
    [self.browser loadColumnZero];
    // 归档刚载入时窗口尺寸没变，viewDidLayout 不会自己再来一次；而详情面板的
    // 显隐是在布局里按宽度定的。这里直接重排一次，否则面板要等用户拖一下窗口才出现。
    [self layoutContentFrames];
    [self updateDetailPane];
    [self updateFlowButton];
    self.extractAllPill.enabled = self.displayRoots.count > 0;
}

#pragma mark 图标视图数据源

- (NSInteger)collectionView:(NSCollectionView *)cv numberOfItemsInSection:(NSInteger)section
{
    return (NSInteger)self.currentDirNodes.count;
}

- (NSCollectionViewItem *)collectionView:(NSCollectionView *)cv
        itemForRepresentedObjectAtIndexPath:(NSIndexPath *)ip
{
    Z7IconItem *item = [cv makeItemWithIdentifier:@"icon" forIndexPath:ip];
    if (ip.item >= (NSInteger)self.currentDirNodes.count) return item;
    Z7Node *n = self.currentDirNodes[ip.item];
    BOOL selected = [cv.selectionIndexPaths containsObject:ip];
    NSImage *thumb = [self thumbnailForNode:n];
    [item configureWithTitle:n.displayName
                       image:(thumb ?: [self symbolForNode:n])
                        tint:(thumb ? [NSColor clearColor] : [self tintForNode:n])
                    selected:selected];
    item.draggable = !n.isDirectory;
    return item;
}

- (void)collectionView:(NSCollectionView *)cv didSelectItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths
{
    [self refreshIconSelectionAppearance];
    [self updateDetailPane];
    [self updateFlowButton];
}

- (void)collectionView:(NSCollectionView *)cv didDeselectItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths
{
    [self refreshIconSelectionAppearance];
    [self updateDetailPane];
    [self updateFlowButton];
}

- (void)refreshIconSelectionAppearance
{
    for (NSIndexPath *ip in self.iconView.selectionIndexPaths) {
        Z7IconItem *item = (Z7IconItem *)[self.iconView itemAtIndexPath:ip];
        if (ip.item >= (NSInteger)self.currentDirNodes.count) continue;
        Z7Node *n = self.currentDirNodes[ip.item];
        [item configureWithTitle:n.displayName
                           image:[self symbolForNode:n]
                            tint:[self tintForNode:n]
                        selected:YES];
    }
    // 取消选中的项没有出现在 selectionIndexPaths 里，只能按「可见但未选中」反推。
    for (NSCollectionViewItem *obj in self.iconView.visibleItems) {
        if (![obj isKindOfClass:[Z7IconItem class]]) continue;
        NSIndexPath *path = [self.iconView indexPathForItem:obj];
        if (!path || path.item >= (NSInteger)self.currentDirNodes.count) continue;
        if ([self.iconView.selectionIndexPaths containsObject:path]) continue;
        Z7Node *n = self.currentDirNodes[path.item];
        [(Z7IconItem *)obj configureWithTitle:n.displayName
                                        image:[self symbolForNode:n]
                                         tint:[self tintForNode:n]
                                     selected:NO];
    }
}

- (id<NSPasteboardWriting>)collectionView:(NSCollectionView *)cv
            pasteboardWriterForItemAtIndexPath:(NSIndexPath *)ip
{
    if (ip.item >= (NSInteger)self.currentDirNodes.count) return nil;
    Z7Node *n = self.currentDirNodes[ip.item];
    if (n.isDirectory || n.index == UINT32_MAX) return nil;
    NSFilePromiseProvider *p = [[NSFilePromiseProvider alloc] initWithFileType:@"public.data"
                                                                     delegate:self];
    p.userInfo = n.path;
    return p;
}

- (void)iconDoubleClick:(NSClickGestureRecognizer *)gr
{
    NSPoint p = [gr locationInView:self.iconView];
    NSIndexPath *ip = [self.iconView indexPathForItemAtPoint:p];
    if (!ip || ip.item >= (NSInteger)self.currentDirNodes.count) return;
    Z7Node *n = self.currentDirNodes[ip.item];
    if (n.isDirectory) {
        [self setCurrentDirectory:n.path pushHistory:YES];
    } else {
        [self.iconView selectItemsAtIndexPaths:
            [NSSet setWithObject:ip] scrollPosition:NSCollectionViewScrollPositionNone];
        [self doPreview:nil];
    }
}

/// 图片条目在图标视图里给真缩略图。没有缩略图时先用符号占位并排一次后台读取，
/// 读到后只刷新那一个格子——整表 reload 会让滚动位置跳回顶部。
- (NSImage *)thumbnailForNode:(Z7Node *)n
{
    if (n.isDirectory || n.index == UINT32_MAX) return nil;
    if (Z7FileKindForName(n.name) != Z7FileKindImage) return nil;
    if (n.hasSize && n.size > 8ull * 1024 * 1024) return nil;   // 太大不值得为图标解一次

    NSNumber *key = @(n.index);
    NSImage *cached = self.thumbCache[key];
    if (cached) return cached;
    if ([self.thumbLoading containsObject:key]) return nil;
    if (!self.hoverArchive) return nil;

    [self.thumbLoading addObject:key];
    Z7Archive *arc = self.hoverArchive;
    NSUInteger generation = self.contentGeneration;
    __weak MainViewController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL tooLarge = NO;
        NSData *data = [arc extractItemAtIndex:n.index maxBytes:8 * 1024 * 1024
                                     tooLarge:&tooLarge callback:nil error:NULL];
        NSImage *img = data.length ? [[NSImage alloc] initWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            MainViewController *me = weakSelf;
            if (!me) return;
            [me.thumbLoading removeObject:key];
            if (me.contentGeneration != generation) return;
            if (!img) return;
            me.thumbCache[key] = img;
            // 只刷新这一个格子：整表 reload 会把滚动位置弹回顶部。
            NSInteger idx = [me.currentDirNodes indexOfObjectIdenticalTo:n];
            if (idx == NSNotFound) return;
            NSIndexPath *path = [NSIndexPath indexPathForItem:idx inSection:0];
            [me.iconView reloadItemsAtIndexPaths:[NSSet setWithObject:path]];
        });
    });
    return nil;
}

#pragma mark 分栏视图

- (NSInteger)browser:(NSBrowser *)browser numberOfRowsInColumn:(NSInteger)column
{
    if (column < 0 || column >= (NSInteger)self.browserLevels.count) return 0;
    return (NSInteger)self.browserLevels[column].count;
}

- (void)browser:(NSBrowser *)browser willDisplayCell:(NSBrowserCell *)cell
          atRow:(NSInteger)row column:(NSInteger)column
{
    if (column < 0 || column >= (NSInteger)self.browserLevels.count) return;
    NSArray<Z7Node *> *nodes = self.browserLevels[column];
    if (row < 0 || row >= (NSInteger)nodes.count) return;
    Z7Node *n = nodes[row];
    cell.title = n.displayName ?: @"";
    // 分栏的行只有 24pt 高，图标必须按行内尺寸取；用图标视图那套 38/44pt
    // 会把相邻行整片糊成黑块（实测就是这个现象）。
    cell.image = [self symbolForNode:n pointSize:15];
    cell.leaf = !n.isDirectory;
    // 选中时靠它把 cell 反查回节点，不必再按行号猜。
    cell.representedObject = n;
}

/// 取某一列当前选中的节点。
- (Z7Node *)browserSelectedNodeInColumn:(NSInteger)column
{
    if (column < 0 || column >= (NSInteger)self.browserLevels.count) return nil;
    NSArray<Z7Node *> *nodes = self.browserLevels[column];
    NSInteger row = [self.browser selectedRowInColumn:column];
    if (row < 0 || row >= (NSInteger)nodes.count) return nil;
    return nodes[row];
}

- (void)browserSelectionChanged:(id)sender
{
    NSInteger col = self.browser.lastColumn;
    Z7Node *n = [self browserSelectedNodeInColumn:col];
    // 选中目录 → 展开下一列；选中文件 → 收起更深的所有列，避免右侧留着
    // 一组与当前选中无关的旧列。
    while ((NSInteger)self.browserLevels.count > col + 1) [self.browserLevels removeLastObject];
    if (n.isDirectory && n.children.count) {
        [self.browserLevels addObject:n.children];
        [self.browser reloadColumn:col + 1];
    }
    [self updateDetailPane];
    [self updateFlowButton];
}

- (void)browserDoubleClicked:(id)sender
{
    Z7Node *n = [self browserSelectedNodeInColumn:self.browser.lastColumn];
    if (!n) return;
    if (n.isDirectory) [self setCurrentDirectory:n.path pushHistory:YES];
    else [self doPreview:nil];
}

#pragma mark 三视图共用的图标与选中

- (NSImage *)symbolForNode:(Z7Node *)n
{
    return [self symbolForNode:n pointSize:(n.isDirectory ? 44 : 38)];
}

- (NSImage *)symbolForNode:(Z7Node *)n pointSize:(CGFloat)pt
{
    NSString *name = @"doc";
    if (n.isDirectory) {
        name = (Z7FileKindForName(n.name) == Z7FileKindApplication) ? @"app.fill" : @"folder.fill";
    } else {
        switch (Z7FileKindForName(n.name)) {
            case Z7FileKindImage:    name = @"photo"; break;
            case Z7FileKindText:     name = @"doc.text"; break;
            case Z7FileKindDocument: name = @"doc.richtext"; break;
            case Z7FileKindFont:     name = @"textformat"; break;
            default:                 name = @"doc"; break;
        }
    }
    return Z7Symbol(name, pt, NSFontWeightRegular);
}

- (NSColor *)tintForNode:(Z7Node *)n
{
    if (n.isDirectory) {
        return Z7FileKindForName(n.name) == Z7FileKindApplication ? Z7Accent()
                                                                  : [NSColor systemBlueColor];
    }
    switch (Z7FileKindForName(n.name)) {
        case Z7FileKindImage:    return [NSColor systemTealColor];
        case Z7FileKindFont:     return [NSColor systemPurpleColor];
        case Z7FileKindDocument: return [NSColor systemOrangeColor];
        default:                 return [NSColor secondaryLabelColor];
    }
}

/// 当前视图的选中项。三视图共用它，所以 Flow、预览、解压都不需要知道自己
/// 是被哪个视图触发的——这是「换视图不换行为」的前提。
- (NSArray<Z7Node *> *)workspaceSelectedNodes
{
    if (self.viewMode == Z7WorkspaceViewIcons) {
        NSMutableArray<Z7Node *> *out = [NSMutableArray array];
        for (NSIndexPath *ip in self.iconView.selectionIndexPaths) {
            if (ip.item < (NSInteger)self.currentDirNodes.count) {
                [out addObject:self.currentDirNodes[ip.item]];
            }
        }
        return out;
    }
    if (self.viewMode == Z7WorkspaceViewColumns) {
        Z7Node *n = [self browserSelectedNodeInColumn:self.browser.lastColumn];
        return n ? @[n] : @[];
    }
    return @[];
}

#pragma mark 详情面板

- (void)updateDetailPane
{
    if (!self.detailPane || self.detailPane.hidden) return;
    if (!self.archivePath.length) { [self.detailPane clear]; return; }

    NSArray<Z7Node *> *sel = [self selectedNodes];
    Z7Node *n = sel.firstObject;

    if (!n) {
        NSDictionary *attrs = [[NSFileManager defaultManager]
                               attributesOfItemAtPath:self.archivePath error:NULL];
        unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
        NSDate *mod = attrs[NSFileModificationDate];
        NSString *kind = [NSString stringWithFormat:@"%@ 压缩包",
                          self.archivePath.pathExtension.length
                              ? self.archivePath.pathExtension.uppercaseString : @"归档"];
        [self.detailPane setHeaderText:@"压缩包详情"];
        [self.detailPane showIcon:[[NSWorkspace sharedWorkspace] iconForFile:self.archivePath]
                            title:self.archivePath.lastPathComponent
                             kind:kind
                             rows:@[@[@"大小", Z7FormatBytes(size)],
                                    @[@"项目", [NSString stringWithFormat:@"%lu",
                                                (unsigned long)self.hoverArchive.itemCount]],
                                    @[@"加密", self.archiveHeaderEncrypted ? @"是" : @"否"],
                                    @[@"修改日期", Z7ShortDate(mod)]]];
        return;
    }

    NSMutableArray<NSArray<NSString *> *> *rows = [NSMutableArray array];
    if (n.hasSize) [rows addObject:@[@"大小", Z7FormatBytes(n.size)]];
    if (n.hasPacked) [rows addObject:@[@"压缩后", Z7FormatBytes(n.packed)]];
    if (n.ratio >= 0) [rows addObject:@[@"压缩率", [NSString stringWithFormat:@"%.0f%%", n.ratio]]];
    if (n.modified) [rows addObject:@[@"修改时间", Z7ShortDate(n.modified)]];
    if (n.encrypted) [rows addObject:@[@"加密", @"是"]];
    if (n.hasCRC) [rows addObject:@[@"CRC", n.crcText]];

    NSString *kind = n.isDirectory ? @"文件夹" : @"文件";
    switch (Z7FileKindForName(n.name)) {
        case Z7FileKindImage: kind = @"图片"; break;
        case Z7FileKindText:  kind = @"文本"; break;
        case Z7FileKindFont:  kind = @"字体"; break;
        case Z7FileKindApplication: kind = @"应用程序包"; break;
        case Z7FileKindDocument: kind = @"文档"; break;
        case Z7FileKindArchive: {
            NSString *ext = n.name.pathExtension.lowercaseString;
            kind = ([ext isEqualToString:@"iso"] || [ext isEqualToString:@"dmg"])
                ? @"磁盘镜像" : @"压缩包";
            break;
        }
        default: break;
    }
    [self.detailPane setHeaderText:@"项目详情"];
    [self.detailPane showIcon:[self symbolForNode:n]
                        title:n.displayName
                         kind:kind
                         rows:rows];

    // 选中图片条目：面板顶部给真预览图（ArcZip 同款）。读取与解码都在后台，
    // 用 token 防止慢请求回来盖住新的选中项；拿不到就停留在图标模式。
    if (!n.isDirectory && Z7FileKindForName(n.name) == Z7FileKindImage &&
        n.index != UINT32_MAX) {
        [self loadDetailPreviewForNode:n];
    } else {
        self.detailPreviewToken = nil;
        [self.detailPane setPreviewImage:nil];
    }
}

/// 选中图片条目时给详情面板解码一张预览图。限制 8 MB：详情面板只有
/// 92pt 宽，解码一张 40 MB 的全尺寸图纯属浪费内存。
- (void)loadDetailPreviewForNode:(Z7Node *)n
{
    Z7Archive *arc = self.hoverArchive;
    if (!arc) return;
    NSString *token = [NSString stringWithFormat:@"@%u@", n.index];
    self.detailPreviewToken = token;
    Z7DetailPane *pane = self.detailPane;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *data = nil;
        BOOL tooLarge = NO;
        if (!self.current) {
            NSLock *lock = Z7EngineLock();
            [lock lock];
            NSError *err = nil;
            data = [arc extractItemAtIndex:n.index maxBytes:(NSUInteger)8 * 1024 * 1024
                                  tooLarge:&tooLarge callback:nil error:&err];
            [lock unlock];
        }
        NSImage *img = (data && !tooLarge) ? [[NSImage alloc] initWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            // 选中项已经变了：这张图作废，不能盖到新条目头上。
            if (![self.detailPreviewToken isEqualToString:token]) return;
            [pane setPreviewImage:img];
        });
    });
}

#pragma mark 工具栏

- (void)buildToolbar
{
    self.openBtn     = [self toolbarButton:@"folder" title:@"打开归档" action:@selector(doOpen:)];
    self.compressBtn = [self toolbarButton:@"doc.badge.plus" title:@"新建归档"
                                    action:@selector(doCompressPick:)];
    self.extractBtn  = [self toolbarButton:@"square.and.arrow.down" title:@"解压到…"
                                    action:@selector(doExtract:)];
    self.addBtn      = [self toolbarButton:@"plus.circle" title:@"添加文件…"
                                    action:@selector(doAdd:)];
    self.deleteBtn   = [self toolbarButton:@"trash" title:@"删除所选"
                                    action:@selector(doDelete:)];
    self.testBtn     = [self toolbarButton:@"checkmark.seal" title:@"测试归档"
                                    action:@selector(doTest:)];
    self.optionsBtn  = [self toolbarButton:@"slider.horizontal.3" title:@"压缩选项"
                                    action:@selector(showOptions:)];
    self.logBtn      = [self toolbarButton:@"text.alignleft" title:@"日志"
                                    action:@selector(toggleLog:)];
    self.logBtn.buttonType = NSButtonTypeToggle;

    NSToolbar *tb = [[NSToolbar alloc] initWithIdentifier:@"org.7-zip.macos.toolbar"];
    tb.delegate = self;
    tb.displayMode = NSToolbarDisplayModeIconOnly;
    // 固定布局：自定义会让同一个按钮实例被插入两次，而自定义视图无法分身。
    tb.allowsUserCustomization = NO;
    self.toolbar = tb;
}

#pragma mark 悬浮预览

- (void)buildHoverPreview
{
    Z7HoverPreviewPanel *panel = [[Z7HoverPreviewPanel alloc] init];
    __weak MainViewController *weakSelf = self;
    self.hoverPreview = [[Z7HoverPreviewController alloc]
        initWithPresenter:panel
                 provider:^NSData *(uint32_t index, NSUInteger maxBytes, BOOL *tooLarge) {
        MainViewController *me = weakSelf;
        if (!me) return nil;
        // 有任务在跑时绝不插队：引擎调用是全局串行的，悬停取数会和正在解压/压缩的
        // 任务抢锁，用户看到的就是进度条停住。悬停是增强功能，不该影响主线。
        if (me.current) return nil;
        Z7Archive *arc = me.hoverArchive;
        if (!arc) return nil;

        NSLock *lock = Z7EngineLock();
        // tryLock 而不是 lock：宁可不弹，也不排在一整包解压后面十分钟才弹出来。
        if (![lock tryLock]) return nil;
        NSError *err = nil;
        NSData *data = [arc extractItemAtIndex:index
                                      maxBytes:maxBytes
                                      tooLarge:tooLarge
                                      callback:nil
                                         error:&err];
        [lock unlock];
        return data;
    }];
    // 音视频：解到临时目录给 AVPlayer 播（Z7HoverPreview 内部按时序调度）。
    self.hoverPreview.mediaFileProvider = ^NSURL *(uint32_t index, NSString *fileName) {
        MainViewController *me = weakSelf;
        if (!me || me.current) return nil;   // 有任务在跑宁可不弹，不抢引擎锁
        Z7Archive *arc = me.hoverArchive;
        if (!arc) return nil;
        NSString *dir = [Z7TempRegistry.shared newDirectoryWithPrefix:@"hovermedia" error:NULL];
        if (!dir) return nil;
        NSString *base = fileName.lastPathComponent.length ? fileName.lastPathComponent : @"media";
        NSString *dest = [dir stringByAppendingPathComponent:base];
        NSLock *lock = Z7EngineLock();
        [lock lock];
        NSError *err = nil;
        BOOL ok = [arc extractItemAtIndex:index toFile:dest callback:nil error:&err];
        [lock unlock];
        if (!ok) return nil;
        return [NSURL fileURLWithPath:dest];
    };
    self.outline.hoverDelegate = self;
}

- (void)outline:(NSOutlineView *)outline hoverRow:(NSInteger)row atScreenPoint:(NSPoint)point
{
    // 设置窗口里关掉了悬停预览：直接短路。endHover 保证已经弹出的浮窗会收起。
    if (!Z7HoverPrefEnabled()) {
        [self.hoverPreview endHover];
        return;
    }
    if (row < 0 || self.current || !self.archivePath.length) {
        [self.hoverPreview endHover];
        return;
    }
    Z7Node *n = [self.outline itemAtRow:row];
    if (!n || n.isDirectory || n.index == UINT32_MAX) {
        [self.hoverPreview endHover];
        return;
    }

    Z7HoverTarget t;
    t.index = n.index;
    t.isDirectory = n.isDirectory;
    t.valid = YES;

    NSString *detail = [NSString stringWithFormat:@"%@ · %@",
                        HumanSize(n.size, n.hasSize, NO), DateText(n.modified)];
    [self.hoverPreview hoverTarget:t name:n.name detail:detail row:row atPoint:point];
}

- (void)outlineDidEndHover:(NSOutlineView *)outline
{
    [self.hoverPreview endHover];
}

- (void)viewDidAppear
{
    [super viewDidAppear];
    // NSTrackingArea 的 mouseMoved 只有在窗口接受鼠标移动事件时才会投递；
    // 这一条不设，悬停永远不会触发，而且没有任何报错。
    self.view.window.acceptsMouseMovedEvents = YES;
}

#pragma mark Flow 情境操作

/// 把当前选中翻译成 Flow 的判定输入。
- (NSArray<Z7FlowItem *> *)flowItemsForSelection
{
    NSArray<Z7Node *> *sel = [self selectedNodes];
    NSMutableArray<Z7FlowItem *> *items = [NSMutableArray arrayWithCapacity:sel.count];
    for (Z7Node *n in sel) {
        if (n.index == UINT32_MAX) continue;
        [items addObject:[Z7FlowItem itemWithName:n.name
                                            path:n.path
                                           index:n.index
                                     isDirectory:n.isDirectory]];
    }
    return items;
}

- (void)updateFlowButton
{
    const Z7FlowActionKind kind = self.current ? Z7FlowActionNone
                                               : Z7FlowDecide([self flowItemsForSelection]);
    self.flowAction = kind;
    if (kind == Z7FlowActionNone) {
        self.flowPill.hidden = YES;
        [self.actionBar sizeToFitContent];
        return;
    }

    [self.flowPill setTitle:Z7FlowActionTitle(kind) symbol:Z7FlowActionSymbol(kind)];
    self.flowPill.hidden = NO;
    self.flowPill.toolTip = Z7FlowActionTitle(kind);
    [self.actionBar sizeToFitContent];

    // 动作条宽度随 Flow 的出现/消失变化，位置又是按 frame 摆的，必须立刻重排。
    NSSize barSize = self.actionBar.frame.size;
    NSRect old = self.actionBar.frame;
    self.actionBar.frame = NSMakeRect(NSMinX(old), NSMinY(old), barSize.width, barSize.height);
}

- (void)doFlow:(id)s
{
    switch (self.flowAction) {
        case Z7FlowActionInstallApp:         [self installSelectedApplication]; break;
        case Z7FlowActionInstallFont:        [self installSelectedFont]; break;
        case Z7FlowActionOpenWithDefaultApp: [self openSelectionExternally]; break;
        case Z7FlowActionExtractAll:         [self doExtract:nil]; break;
        case Z7FlowActionExtract:            [self doExtractSelection:nil]; break;
        case Z7FlowActionNone:               break;
    }
}

#pragma mark 用途预设

- (void)presetChanged:(id)s
{
    const NSInteger idx = self.presetPop.indexOfSelectedItem;
    if (idx < 0 || idx > Z7PurposePresetCustom) return;

    self.purposePreset = (Z7PurposePreset)idx;

    if (idx == Z7PurposePresetCustom) {
        // 「自定义」只是状态，不动任何参数。
        self.presetDetailLabel.stringValue = Z7PurposePresetDetail(Z7PurposePresetCustom);
        [self saveCompressionOptions];
        return;
    }

    [self applyPurposePresetToControls:self.purposePreset];
    [self saveCompressionOptions];
}

- (void)applyPurposePresetToControls:(Z7PurposePreset)preset
{
    Z7CompressionOptions *o = [[Z7CompressionOptions alloc] init];
    Z7PurposePresetApply(preset, o);

    if (o.format.length) [self.formatPop selectItemWithTitle:o.format];
    self.levelSlider.integerValue = TickForLevel(o.level);
    self.levelLabel.stringValue = LevelNameForTick(self.levelSlider.integerValue);

    // 方法为空表示「自动」。
    if (o.method.length) [self.methodPop selectItemWithTitle:o.method];
    else [self.methodPop selectItemWithTitle:@"自动"];

    self.solidCheck.state = o.solid ? NSControlStateValueOn : NSControlStateValueOff;
    self.excludeJunkCheck.state = o.excludeMacJunk ? NSControlStateValueOn : NSControlStateValueOff;

    self.presetDetailLabel.stringValue = Z7PurposePresetDetail(preset);
    // 格式变了，方法/字典/固实/分卷的可用性要跟着重算。
    [self formatChanged:nil];
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarDefaultItemIdentifiers:(NSToolbar *)tb
{
    // 默认只放三个：视图切换、删除、搜索，并且靠右。
    // ArcZip 的工具栏就是这样——打开/新建/解压都在菜单里，工具栏留给
    // 「换个看法」和「找一个东西」。其余项仍在 allowed 里，用户可右键自行加回。
    return @[NSToolbarFlexibleSpaceItemIdentifier,
             @"viewmode", @"delete", @"search"];
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarAllowedItemIdentifiers:(NSToolbar *)tb
{
    return @[@"open", @"new", @"extract", @"add", @"delete", @"test",
             @"search", @"options", @"log", @"viewmode",
             NSToolbarSpaceItemIdentifier, NSToolbarFlexibleSpaceItemIdentifier];
}

- (NSToolbarItem *)toolbar:(NSToolbar *)tb
     itemForItemIdentifier:(NSToolbarItemIdentifier)ident
 willBeInsertedIntoToolbar:(BOOL)flag
{
    if ([ident isEqualToString:@"viewmode"]) {
        NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 104, 28)];
        self.iconSegmented.translatesAutoresizingMaskIntoConstraints = NO;
        [box addSubview:self.iconSegmented];
        [NSLayoutConstraint activateConstraints:@[
            [box.widthAnchor constraintEqualToConstant:104],
            [box.heightAnchor constraintEqualToConstant:28],
            [self.iconSegmented.centerXAnchor constraintEqualToAnchor:box.centerXAnchor],
            [self.iconSegmented.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
        ]];
        NSToolbarItem *it = [[NSToolbarItem alloc] initWithItemIdentifier:ident];
        it.label = @"视图";
        it.paletteLabel = @"视图";
        it.view = box;
        it.target = self;
        it.action = @selector(viewModeChanged:);
        return it;
    }

    if ([ident isEqualToString:@"search"]) {
        // 搜索框放在普通 item 的自定义视图里，而不是 NSSearchToolbarItem。
        //
        // NSSearchToolbarItem 会连属性、约束和编辑事件一起接管（SDK 原文
        // “the field properties and layout constraints are managed by the item”）。
        // 实测（2026-09-24）接管得很彻底：在框里打字时，NSSearchField 本该发出的
        // NSControlTextDidChangeNotification 一次都不投递（把观察者放宽到 object:nil
        // 也收不到），目标的 action 也退化成只有回车或点放大镜才发——用户看到的就是
        // 「输入后必须回车才检索」。改用普通 item 承载后编辑事件完全归自己，与其它
        // 工具栏按钮走同一条已验证的路径。
        // 宽度取 120 是实测出来的，不是随手定的：工具栏是统一样式，标题与按钮同在
        // 一行，默认窗口内容宽 560pt 时空间很紧。同一窗口下逐个试过——
        //   搜索框 190pt → 工具栏只放得下「打开归档」（新建归档、压缩选项全进「>>」）
        //   搜索框 150pt → 放得下「打开归档 / 新建归档」
        //   搜索框 120pt → 「打开归档 / 新建归档 / 压缩选项」三个全部常驻
        // 再往下压就开始切占位文字（「搜索条目」显示不全），故停在 120。
        NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 120, 28)];
        [box addSubview:self.searchField];
        [NSLayoutConstraint activateConstraints:@[
            [box.widthAnchor  constraintEqualToConstant:120],
            [box.heightAnchor constraintEqualToConstant:26],
            [self.searchField.leadingAnchor  constraintEqualToAnchor:box.leadingAnchor],
            [self.searchField.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
            [self.searchField.centerYAnchor  constraintEqualToAnchor:box.centerYAnchor],
        ]];
        NSToolbarItem *it = [[NSToolbarItem alloc] initWithItemIdentifier:ident];
        it.view = box;
        it.label = @"搜索";
        it.paletteLabel = @"搜索";
        it.toolTip = @"按名称搜索归档内的条目";
        // 紧凑窗口里工具栏放不下所有项时优先保住搜索框：它是过滤列表的唯一入口，
        // 一旦被收进「>>」就既看不见、也没法聚焦。
        it.visibilityPriority = NSToolbarItemVisibilityPriorityHigh;
        self.searchItem = it;
        return it;
    }

    NSDictionary<NSString *, NSArray *> *map = @{
        @"open":    @[self.openBtn,     @"打开归档"],
        @"new":     @[self.compressBtn, @"新建归档"],
        @"extract": @[self.extractBtn,  @"解压到…"],
        @"add":     @[self.addBtn,      @"添加文件…"],
        @"delete":  @[self.deleteBtn,   @"删除所选"],
        @"test":    @[self.testBtn,     @"测试归档"],
        @"options": @[self.optionsBtn,  @"压缩选项"],
        @"log":     @[self.logBtn,      @"日志"],
    };
    NSArray *spec = map[ident];
    if (!spec) return nil;
    NSButton *btn = spec[0];

    NSToolbarItem *it = [[NSToolbarItem alloc] initWithItemIdentifier:ident];
    it.view = btn;
    it.label = spec[1];
    it.paletteLabel = spec[1];
    it.toolTip = spec[1];
    // 窗口变窄时 AppKit 会把放不下的 item 收进「>>」溢出菜单，而菜单项执行的是
    // **item 自己**的 target/action —— 自定义 view 不参与菜单。只设 view 会让那些
    // 被收起来的按钮在菜单里灰着、点了毫无反应。把按钮的 target/action/image
    // 原样转给 item：工具栏内仍由按钮视图响应，溢出菜单项也能正常工作。
    it.target = btn.target;
    it.action = btn.action;
    it.image = btn.image;
    // 这里**不要**给「压缩选项」提 visibilityPriority：实测把它提到 High 之后，
    // AppKit 会优先保住两个 High 项（它 + 搜索框），反而把普通优先级的「打开归档」
    // 「新建归档」挤进「>>」——把最高频的操作藏起来，比原来更糟。紧凑窗口只放得下
    // 两个按钮，常驻名额留给「打开归档 / 新建归档」，「压缩选项」走溢出菜单 /
    // ⌘, / 应用菜单三个已验证可用的入口。
    return it;
}

#pragma mark §5.1 面板 -> Z7CompressionOptions

- (NSString *)selectedFormat { return self.formatPop.titleOfSelectedItem ?: @"7z"; }

/// 用户从下拉里改格式。与 formatChanged: 分开，是因为后者也会被预设应用与
/// 启动初始化以编程方式调用——那些场合不该把预设标成「自定义」。
- (void)formatChangedByUser:(id)s
{
    [self markPresetCustom];
    [self formatChanged:s];
}

- (void)markPresetCustom
{
    if (self.purposePreset == Z7PurposePresetCustom) return;
    self.purposePreset = Z7PurposePresetCustom;
    [self.presetPop selectItemAtIndex:Z7PurposePresetCustom];
    self.presetDetailLabel.stringValue = Z7PurposePresetDetail(Z7PurposePresetCustom);
    [self saveCompressionOptions];
}

- (void)formatChanged:(id)s
{
    // 不同格式支持的方法不同：zip/tar 走 Deflate 系列，gz/bz2/xz 只有单流。
    // tar.* 的可调项取决于外层那个单流编解码器，所以与 gz/bz2/xz 同类：
    // 字典/字长/fastbytes/匹配器/固实/分卷都不可用，只有压缩等级生效。
    NSString *f = [self selectedFormat];
    BOOL composed = [f hasPrefix:@"tar."];
    // 单流格式（gz/bz2/xz/zstd/lz4/br）与 tar.* 组合格式都只能压一个文件，
    // 故字典/字长/fastbytes/匹配器/固实/分卷/更新模式都不可用（仅压缩等级生效）。
    BOOL single = ([f isEqualToString:@"gz"] || [f isEqualToString:@"bz2"] ||
                   [f isEqualToString:@"xz"] || [f isEqualToString:@"zstd"] ||
                   [f isEqualToString:@"lz4"] || [f isEqualToString:@"br"] ||
                   [f isEqualToString:@"lzip"] || [f isEqualToString:@"snappy"] ||
                   composed);
    BOOL zipLike = [f isEqualToString:@"zip"];
    // 镜像格式（iso / dmg）：不是「压缩归档」而是文件系统映像。ISO 不做压缩；
    // DMG 的压缩由 hdiutil 固定（UDZO），也不支持原地「添加/更新」。因此方法/
    // 字典/固实/分卷/更新模式与压缩等级一律禁用，只保留卷标等无关项。
    BOOL isImage = ([f isEqualToString:@"iso"] || [f isEqualToString:@"dmg"]);
    BOOL noTune = single || isImage;
    self.methodPop.enabled = !noTune;
    self.dictPop.enabled = !noTune && !zipLike;
    self.wordPop.enabled = !noTune && !zipLike;
    self.fastBytesField.enabled = !noTune && !zipLike;
    self.matchPop.enabled = !noTune && !zipLike;
    self.solidCheck.enabled = !noTune;
    self.solidBlockPop.enabled = !noTune;
    self.volumeCombo.enabled = !noTune;
    self.encryptMethPop.enabled = zipLike || [f isEqualToString:@"7z"];
    self.compressHeaderCheck.enabled = [f isEqualToString:@"7z"];
    self.fullPathsCheck.enabled = YES;
    self.updateModePop.enabled = !noTune;
    // 压缩等级只对压缩格式有意义，镜像格式下灰掉
    self.levelSlider.enabled = !isImage;
    // 「加密文件名」还要看是否设了密码，统一由密码行状态决定
    [self syncPasswordFieldState];
    [self updateOptionsSummary];
}

- (void)levelChanged:(id)s
{
    [self markPresetCustom];
    self.levelLabel.stringValue = LevelNameForTick(self.levelSlider.integerValue);
    [self updateOptionsSummary];
}

- (void)methodChanged:(id)s
{
    [self markPresetCustom];
    NSString *m = self.methodPop.titleOfSelectedItem;
    BOOL advanced = ([m isEqualToString:@"LZMA2"] || [m isEqualToString:@"LZMA"] || [m isEqualToString:@"PPMd"]);
    self.dictPop.enabled = advanced;
    self.wordPop.enabled = advanced;
    self.fastBytesField.enabled = advanced;
    self.matchPop.enabled = advanced;
    [self updateOptionsSummary];
}

- (void)solidChanged:(id)s
{
    [self markPresetCustom];
    self.solidBlockPop.enabled = (self.solidCheck.state == NSControlStateValueOn);
    [self updateOptionsSummary];
}

- (void)threadsChanged:(id)s
{
    self.threadsField.enabled = (self.autoThreadsCheck.state != NSControlStateValueOn);
    [self updateOptionsSummary];
}

/// 字典大小下拉项 -> 字节数（0 = 自动）
static unsigned long long DictSizeForTitle(NSString *t)
{
    t = [t stringByReplacingOccurrencesOfString:@" " withString:@""];
    if (!t.length || [t isEqualToString:@"自动"]) return 0;
    if ([t hasSuffix:@"KB"]) return (unsigned long long)([t substringToIndex:t.length - 2].doubleValue * 1024.0);
    if ([t hasSuffix:@"MB"]) return (unsigned long long)([t substringToIndex:t.length - 2].doubleValue * 1024.0 * 1024.0);
    if ([t hasSuffix:@"GB"]) return (unsigned long long)([t substringToIndex:t.length - 2].doubleValue * 1024.0 * 1024.0 * 1024.0);
    return 0;
}

/// 面板上显示的是人类可读的容量，引擎要的是 7z 自己的分块记号（10m / 1g …）。
/// 直接把 "10 MB" 交给引擎会得到一个无效的 -ms 值，故在此做映射。
static NSString *SolidBlockToken(NSString *title)
{
    if ([title isEqualToString:@"10 MB"])  return @"10m";
    if ([title isEqualToString:@"64 MB"])  return @"64m";
    if ([title isEqualToString:@"256 MB"]) return @"256m";
    if ([title isEqualToString:@"1 GB"])   return @"1g";
    return nil;   // 「不限」= 引擎默认
}

/// 分卷大小下拉项 -> 字节数。「不分卷」返回 NO；其余按人类可读写法解析
/// （10 MB / 1 GB / 100m 都接受）。
static BOOL ParseVolumeSize(NSString *t, unsigned long long *out)
{
    if (!t.length || [t isEqualToString:@"不分卷"]) return NO;
    NSString *s = [[t uppercaseString] stringByReplacingOccurrencesOfString:@" " withString:@""];
    double m = 1.0;
    if ([s hasSuffix:@"KB"])      { m = 1024.0;                      s = [s substringToIndex:s.length - 2]; }
    else if ([s hasSuffix:@"MB"]) { m = 1024.0 * 1024.0;             s = [s substringToIndex:s.length - 2]; }
    else if ([s hasSuffix:@"GB"]) { m = 1024.0 * 1024.0 * 1024.0;    s = [s substringToIndex:s.length - 2]; }
    else if ([s hasSuffix:@"K"])  { m = 1024.0;                      s = [s substringToIndex:s.length - 1]; }
    else if ([s hasSuffix:@"M"])  { m = 1024.0 * 1024.0;             s = [s substringToIndex:s.length - 1]; }
    else if ([s hasSuffix:@"G"])  { m = 1024.0 * 1024.0 * 1024.0;    s = [s substringToIndex:s.length - 1]; }
    double v = s.doubleValue;
    if (v <= 0) return NO;
    *out = (unsigned long long)(v * m);
    return YES;
}

- (Z7CompressionOptions *)currentOptions
{
    Z7CompressionOptions *o = [[Z7CompressionOptions alloc] init];
    o.format = [self selectedFormat];
    // 滑杆是 6 档（刻度位），换成 7-Zip 的 -mx 值
    o.level = LevelForTick(self.levelSlider.integerValue);

    NSString *m = self.methodPop.titleOfSelectedItem;
    if (m && ![m isEqualToString:@"自动"]) o.method = m;

    unsigned long long dict = DictSizeForTitle(self.dictPop.titleOfSelectedItem);
    if (dict > 0) { o.hasDictionarySize = YES; o.dictionarySize = dict; }

    NSString *w = self.wordPop.titleOfSelectedItem;
    if (w.length && ![w isEqualToString:@"自动"]) {
        o.hasWordLength = YES; o.wordLength = w.integerValue;
    }

    if (self.fastBytesField.enabled && self.fastBytesField.stringValue.length) {
        NSInteger fb = self.fastBytesField.integerValue;
        if (fb > 0) { o.hasFastBytes = YES; o.fastBytes = fb; }
    }

    NSString *mf = self.matchPop.titleOfSelectedItem;
    if (mf.length && ![mf isEqualToString:@"自动"]) o.matchFinder = mf;

    o.hasSolid = YES;
    o.solid = (self.solidCheck.state == NSControlStateValueOn);
    // 面板上显示的是人类可读的容量，引擎要的是 7z 自己的分块记号。
    o.solidBlock = SolidBlockToken(self.solidBlockPop.titleOfSelectedItem);

    if (self.autoThreadsCheck.state == NSControlStateValueOn) {
        o.hasThreads = YES; o.threads = 0;
    } else if (self.threadsField.stringValue.length) {
        o.hasThreads = YES; o.threads = self.threadsField.integerValue;
    }

    unsigned long long vol = 0;
    // 分卷是可编辑组合框：既能选预设，也能直接敲「5 MB」「700m」这类自定义容量
    NSString *volText = [self.volumeCombo.stringValue
                         stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (ParseVolumeSize(volText, &vol)) {
        o.hasVolumeSize = YES; o.volumeSize = vol;
        o.volumeSizeText = volText;
    }

    o.encryptMethod = self.encryptMethPop.titleOfSelectedItem ?: @"AES256";
    o.password = [self passwordText] ?: @"";

    // 没有密码时明确不设 -mhe：否则会向引擎传一个无意义的「加密头」开关
    o.hasEncryptHeader = o.password.length > 0;
    o.encryptHeader = o.hasEncryptHeader &&
        (self.encryptHeaderCheck.state == NSControlStateValueOn);
    o.hasCompressHeader = YES;
    o.compressHeader = (self.compressHeaderCheck.state == NSControlStateValueOn);
    o.fullPaths = (self.fullPathsCheck.state == NSControlStateValueOn);
    o.excludeMacJunk = (self.excludeJunkCheck.state == NSControlStateValueOn);
    return o;
}

- (void)setControlsEnabled:(BOOL)on
{
    self.extractBtn.enabled = on;
    self.testBtn.enabled = on;
    self.addBtn.enabled = on;
    self.deleteBtn.enabled = on;
}

#pragma mark 日志 / 状态

- (void)appendLog:(NSString *)s
{
    [self appendLog:s reveal:NO];
}

/// 日志文本的字符上限。引擎在整档操作里会逐条回警告（一个十万条目的归档可以
/// 刷出同样多的行），而日志抽屉是常驻视图：不封顶的话 NSTextStorage 只增不减，
/// 每条还各带一份属性字典，内存与重排代价都随会话时长线性增长。超限时从头部
/// 砍掉一半，保留最近的上下文。
static const NSUInteger kZ7LogCharLimit = 200000;

/// reveal=YES 时自动展开日志抽屉。警告与错误才是用户需要看到的内容，
/// 因此由它们自己把抽屉拉出来，而不是让一个空的日志框长期占据空间。
- (void)appendLog:(NSString *)s reveal:(BOOL)reveal
{
    if (!s.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (reveal && !self.logVisible) [self setLogVisible:YES];
        NSTextStorage *st = self.log.textStorage;
        [st appendAttributedString:[[NSAttributedString alloc] initWithString:s
            attributes:@{NSFontAttributeName: [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular],
                         NSForegroundColorAttributeName: [NSColor labelColor]}]];
        if (st.length > kZ7LogCharLimit) {
            [st deleteCharactersInRange:NSMakeRange(0, st.length - kZ7LogCharLimit / 2)];
        }
        [self.log scrollRangeToVisible:NSMakeRange(st.length, 0)];
    });
}

- (void)showStatus:(NSString *)s
{
    dispatch_async(dispatch_get_main_queue(), ^{ self.statusLabel.stringValue = s ?: @""; });
}

/// 需要"打开既有归档"的任务（解压 / 测试 / 添加 / 删除 / 预览）用它取密码：
/// 优先用打开该归档时用户输入的密码，否则回退到压缩面板里的密码（新建场景）。
- (NSString *)archivePassword
{
    if (self.openPassword.length) return self.openPassword;
    return [self passwordText] ?: @"";
}

/// 标题栏的归档标识：窗口标题保持应用名，文件名放进副标题，并挂上代理图标
/// （representedURL），于是标题栏支持 ⌘ 点按显示路径——这是 macOS 文档窗口
/// 的标准行为，比在内容区里塞一个长路径标签更符合系统习惯。
- (void)updateArchiveChrome
{
    NSWindow *w = self.view.window;
    if (!w) return;

    // 窗口标题用文件名，而不是固定的应用名。
    //
    // 这是 macOS 文档窗口的惯例（访达 / 预览 / 文本编辑都是这样），更关键的是
    // 多窗口架构下必须如此：窗口可能按用户偏好合并成标签页，而标签上显示的就是
    // 窗口标题——标题若一律是 "7-Zip"，几个标签页就完全无从分辨。
    NSString *name = self.archivePath.lastPathComponent;
    if (!name.length) name = @"7-Zip";

    // 任务进行中时副标题让位给进度。多窗口下用户可能同时开着几个窗口，副标题是
    // 「一眼看出这个窗口在忙什么、忙到哪了」的位置。
    if (self.current) {
        w.title = name;
        w.subtitle = (self.subtitlePercent == NSNotFound)
            ? (self.current.title ?: @"处理中")
            : [NSString stringWithFormat:@"%@ · %ld%%",
               self.current.title ?: @"处理中", (long)self.subtitlePercent];
        return;
    }

    if (self.archivePath.length) {
        w.title = name;
        w.representedURL = [NSURL fileURLWithPath:self.archivePath];
        w.subtitle = self.archiveHeaderEncrypted ? @"文件名已加密" : @"";
    } else {
        w.title = @"7-Zip";
        w.representedURL = nil;
        w.subtitle = @"";
    }
}

/// 闲置可复用：还没打开归档、也没有任务在跑。
- (BOOL)isVacant
{
    return self.archivePath.length == 0 && self.current == nil;
}

#pragma mark 任务执行（§7）

/// 所有引擎调用都是同步阻塞的，统一放到串行队列上跑，主线程只做 UI。
- (void)runTask:(Z7Task *)task
          after:(void (^)(BOOL ok, NSError *error))after
{
    if (self.current) {
        NSBeep();
        [self showStatus:@"已有任务在执行"];
        return;
    }
    self.current = task;
    [self setBusy:YES];
    [self showStatus:task.title];
    [self appendLog:[NSString stringWithFormat:@"\n== %@ ==\n", task.title]];
    [[Z7SystemFeedback shared] taskBegan];   // 程序坞徽标进入忙碌态

    __weak MainViewController *weakSelf = self;
    task.onProgress = ^(Z7Progress *p) {
        MainViewController *me = weakSelf;
        if (!me) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            // 进度未知（total 为 0）时传 -1，让副标题与程序坞徽标都退回「只报状态」。
            double frac = p.total > 0 ? (double)p.completed / (double)p.total : -1.0;
            if (frac >= 0.0) me.progress.doubleValue = 100.0 * frac;
            if (p.itemPath.length) me.statusLabel.stringValue = p.itemPath;
            [[Z7SystemFeedback shared] taskProgress:frac];

            NSInteger pct = frac >= 0.0 ? (NSInteger)(frac * 100.0) : NSNotFound;
            if (pct != me.subtitlePercent) {    // 同样只在整数位变化时碰标题栏
                me.subtitlePercent = pct;
                [me updateArchiveChrome];
            }
        });
    };
    task.onLog = ^(NSString *msg, Z7LogLevel level) {
        MainViewController *me = weakSelf;
        if (!me) return;
        NSString *tag = level == Z7LogLevelError ? @"[错误] " :
                        (level == Z7LogLevelWarning ? @"[警告] " : @"");
        // 警告与错误把日志抽屉自动拉出来；普通信息不打扰用户。
        [me appendLog:[tag stringByAppendingString:msg]
                reveal:(level != Z7LogLevelInfo)];
        [me appendLog:@"\n"];
    };

    NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
        NSError *err = nil;
        BOOL ok = NO;
        // 引擎调用全局串行（理由见 Z7EngineLock）。用户可能在排队期间就按了「停止」，
        // 所以拿到锁之后先看一次取消标志，免得排到队首又白跑一遍。
        NSLock *engineLock = Z7EngineLock();
        [engineLock lock];
        if (task.cancelRequested) {
            err = [NSError errorWithDomain:Z7ErrorDomain code:-1 userInfo:
                  @{NSLocalizedDescriptionKey: @"操作已取消"}];
        } else {
            ok = [task execute:&err];
        }
        [engineLock unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            MainViewController *me = weakSelf;
            if (!me) return;
            me.current = nil;
            [me setBusy:NO];     // 副标题在这里恢复成文件名
            [[Z7SystemFeedback shared] taskEndedWithTitle:task.title success:ok];
            if (after) after(ok, err);
        });
    }];
    [self.queue addOperation:op];
}

/// 进度条与「停止」按钮只在真的有任务时出现——空闲时它们是纯噪声。
- (void)setBusy:(BOOL)busy
{
    self.progress.hidden = !busy;
    self.cancelBtn.hidden = !busy;
    self.summaryLabel.hidden = busy;
    self.progress.doubleValue = 0;
    self.cancelBtn.enabled = busy;
    [self setControlsEnabled:!busy && self.archivePath != nil];
    // 忙碌状态决定副标题报进度还是报文件名。状态切换的瞬间就同步一次，否则任务
    // 启动后标题栏会停在旧内容上，一直等到第一个进度回调到达才更新。
    self.subtitlePercent = NSNotFound;
    [self updateArchiveChrome];
    // 任务期间 Flow 会让位：此时点「解压所选」只会得到「已有任务在执行」的提示音。
    [self updateFlowButton];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    SEL a = item.action;
    if (a == @selector(doCancel:)) return self.current != nil;
    if (a == @selector(doExtract:) || a == @selector(doExtractSelection:) ||
        a == @selector(doTest:) || a == @selector(doAdd:) || a == @selector(doDelete:) ||
        a == @selector(doPreview:) ||
        // 包内改写共用同一条判据：归档已打开且当前没有任务在跑。
        // 更细的只读门禁（分卷 / 只读格式 / 嵌套包）在动作入口里给出原因，
        // 菜单项保持可点——用户点一下才知道为什么不行，比灰着猜要直接。
        a == @selector(doRenameEntry:) || a == @selector(doEditExternally:) ||
        // 右键菜单里的整档命令共用同一条判据：归档已打开且当前没有任务在跑。
        a == @selector(revealArchiveInFinder:) || a == @selector(reloadArchive:)) {
        return self.archivePath != nil && self.current == nil;
    }
    // 编辑菜单里的剪切 / 粘贴在本应用没有落点：归档不接受粘贴，剪切与删除语义
    // 重复（删除走右键菜单与工具栏）。留着它们全亮会让用户以为功能坏了——
    // 禁用才是诚实的界面。
    // 日志抽屉或搜索框获得焦点时走的是文本视图自己的 target，不经过这里。
    if (a == @selector(cut:) || a == @selector(paste:)) return NO;
    if (a == @selector(copy:)) return [self selectedNodes].count > 0;
    // 视图类菜单项要显示开关状态。菜单弹出时会逐项调用本方法，这里设的 state
    // 正好在弹出前生效，不需要另外监听窗口变化。
    if (a == @selector(toggleLog:)) {
        item.state = self.logVisible ? NSControlStateValueOn : NSControlStateValueOff;
        return YES;
    }
    // 全屏项的标题要跟着窗口状态走。手写的菜单项 AppKit 不会替你改标题，
    // 一直停在「进入全屏幕」会让已经全屏的用户以为按下去还要再进一层。
    if (a == @selector(toggleFullScreenFromMenu:)) {
        NSWindow *w = self.view.window;
        if (!w) return NO;
        item.title = (w.styleMask & NSWindowStyleMaskFullScreen) ? L(@"退出全屏幕")
                                                                  : L(@"进入全屏幕");
        return YES;
    }
    return YES;
}

- (void)doCancel:(id)s
{
    Z7Task *t = self.current;
    if (!t) return;
    [t requestCancel];
    [self showStatus:@"正在停止…"];
    [self appendLog:@"用户请求停止\n"];
}

/// 「查找 ⌘F」曾经是一条死菜单项：菜单里写好了条目与快捷键，却没有实现，
/// 于是动作沿响应链落到标准查找面板上（本窗口没有可查找的文本视图）——按下去
/// 毫无反应。本应用里「查找」只有一种含义：按文件名过滤归档列表，也就是工具栏
/// 上的搜索框。这里把它接过来：聚焦并全选，用户可以直接开始输入。
///
/// 刻意不用标准的 performFindPanelAction:。日志抽屉是 NSTextView，它实现了那个
/// 标准动作，焦点落在日志上时会先于本控制器成为菜单项的 target，⌘F 于是拐去开
/// 文本查找面板（收到的 tag 还是无效的 0）。改用自有 selector 后，无论焦点在
/// 哪儿，⌘F 的落点都只有搜索框一个。
- (void)focusArchiveSearch:(id)sender
{
    if (self.current) return;   // 任务进行中列表被锁定，搜索没有意义
    NSWindow *w = self.view.window;

    if (w && self.searchField.window == w) {
        [w makeFirstResponder:self.searchField];
        [self.searchField selectText:nil];
        return;
    }

    // 走到这里说明搜索框不在本窗口的视图层级里。理论上不该发生——搜索项的
    // visibilityPriority 已提到 High，紧凑窗口下也会优先保住它。真到了这一步
    // 也没有官方 API 能把它取回来，至少给一声提示音，别让 ⌘F 变成无声的空操作。
    NSBeep();
}

/// 菜单里的「进入 / 退出全屏幕」。
///
/// 不直接把菜单项接到 toggleFullScreen: 的原因见 buildMenu 里的注释：NSWindow
/// 实现了那个 selector，会先于本控制器成为菜单项的 target，标题于是不归我们管。
/// 这里转一手，图的是标题能在 validateMenuItem: 里随窗口状态切换。
- (void)toggleFullScreenFromMenu:(id)sender
{
    NSWindow *w = self.view.window;
    if (w) [w toggleFullScreen:nil];
}

/// ⌘C 拷贝所选项。
///
/// 归档条目在文件系统里并不独立存在，给 fileURL 只会得到一个解析不了的位置；
/// 真正有用的是条目在归档内的路径（可以粘进脚本、粘进 7z 命令行、粘进工单）。
/// 多选时一行一条，与 Finder 拷贝多个文件名的可读性一致。
- (void)copy:(id)sender
{
    NSArray<Z7Node *> *nodes = [self selectedNodes];
    if (!nodes.count) { NSBeep(); return; }

    NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithCapacity:nodes.count];
    for (Z7Node *n in nodes) [lines addObject:n.path];

    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:[lines componentsJoinedByString:@"\n"] forType:NSPasteboardTypeString];
    [self showStatus:[NSString stringWithFormat:@"已拷贝 %lu 条路径",
                      (unsigned long)lines.count]];
}

#pragma mark 列表右键菜单

/// 右键菜单内容随「点在哪」变化：行上给条目级动作，空白处给整档动作。
///
/// 内容本身由 Z7ListContextMenu 构建——抽出去是为了让 objc-test 能逐项断言：
/// 本机合成鼠标事件无效（见 BUILD.md），右键菜单在界面上根本没法自动复现，
/// 留在本文件里就是一个测试够不着的黑盒。
///
/// 各动作的可用性不在这里判断：菜单项的 target 是本控制器，AppKit 弹出前会调
/// validateMenuItem:，与菜单栏共用同一套规则。
- (NSMenu *)outline:(NSOutlineView *)outline menuForRow:(NSInteger)row
{
    BOOL hasRow = (row >= 0 && row < outline.numberOfRows);
    return Z7BuildListContextMenu(hasRow, self);
}

/// 在访达里定位已打开的归档。
/// 只对**归档文件本身**有意义：归档内条目并不在文件系统上，真要在访达里看到它，
/// 得先解压到某个临时目录——那会让用户对着一个来历不明的文件夹发懵。宁可不提供。
- (void)revealArchiveInFinder:(id)s
{
    if (!self.archivePath.length) return;
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:
        @[[NSURL fileURLWithPath:self.archivePath]]];
}

/// 重新读一遍当前归档（外部工具改动过它时用得上）。
- (void)reloadArchive:(id)s
{
    if (!self.archivePath.length) return;
    [self openArchive:self.archivePath password:[self archivePassword]];
}

#pragma mark 打开 / 列表

- (void)doOpen:(id)s
{
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseFiles = YES;
    p.canChooseDirectories = NO;
    p.allowsMultipleSelection = NO;
    p.message = @"选择要打开的归档";
    if ([p runModal] == NSModalResponseOK) [self openArchive:p.URL.path password:nil];
}

/// 密码错误或无密码时，向用户索取密码后重试（§8.2：密码不落盘、用完即清）
- (void)promptPasswordWithMessage:(NSString *)message
                       completion:(void (^)(NSString *password, BOOL remember))done
{
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"需要密码";
    alert.informativeText = message ?: @"该归档已加密，请输入密码。";
    [alert addButtonWithTitle:@"确定"];
    [alert addButtonWithTitle:@"取消"];

    NSSecureTextField *field = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 26, 260, 24)];
    field.placeholderString = @"密码";
    // 「记住密码」复选框：勾选才写入钥匙串（默认勾选，随手取消即可）
    NSButton *rememberBox = [NSButton checkboxWithTitle:@"在此 Mac 上记住该归档的密码"
                                                 target:nil
                                                 action:nil];
    rememberBox.frame = NSMakeRect(0, 0, 260, 18);
    rememberBox.state = NSControlStateValueOn;
    NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 260, 52)];
    [box addSubview:field];
    [box addSubview:rememberBox];
    alert.accessoryView = box;
    [alert.window setInitialFirstResponder:field];

    NSModalResponse r = [alert runModal];
    if (r != NSAlertFirstButtonReturn) {
        done(nil, NO);
        return;
    }
    done(field.stringValue, rememberBox.state == NSControlStateValueOn);
}

- (void)openArchive:(NSString *)path
{
    [self openArchive:path password:nil then:nil];
}

/// 打开归档，成功后再执行一个动作。Finder 服务「用 7-Zip 解压」要的是「打开完就解压」，
/// 而打开是异步的（大归档要读好几秒），靠延时猜时间不可靠——所以把后续动作挂到打开
/// 完成的回调上，而不是 `performSelector:afterDelay:`。
/// 定位到归档内的某个目录。
///
/// 现在做的是「在树里展开到它」；三视图改造后这里会变成「切换当前目录」。
/// 之所以先用展开实现，是因为 Mini 放大过来时用户期待的是**看到刚才那一层**，
/// 达不到这一点就等于把小窗里的导航丢了。
- (void)browseToPath:(NSString *)path
{
    if (!path.length) return;
    NSMutableArray<Z7Node *> *chain = [NSMutableArray array];
    for (Z7Node *root in self.roots) {
        if ([root.path isEqualToString:path] ||
            [path hasPrefix:[root.path stringByAppendingString:@"/"]]) {
            Z7Node *n = root;
            [chain addObject:n];
            while (n) {
                Z7Node *next = nil;
                for (Z7Node *c in n.children) {
                    if ([c.path isEqualToString:path] ||
                        [path hasPrefix:[c.path stringByAppendingString:@"/"]]) {
                        next = c; break;
                    }
                }
                if (!next) break;
                [chain addObject:next];
                n = next;
            }
            break;
        }
    }
    for (Z7Node *n in chain) [self.outline expandItem:n];
    Z7Node *target = chain.lastObject;
    if (!target) return;
    if (target.isDirectory && target != chain.lastObject) return;
    NSInteger row = [self.outline rowForItem:target];
    if (row >= 0) {
        [self.outline selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
                  byExtendingSelection:NO];
        [self.outline scrollRowToVisible:row];
    }
}

- (void)openArchive:(NSString *)path thenRun:(void (^)(BOOL ok))then
{
    [self openArchive:path password:nil then:then];
}

- (void)openArchive:(NSString *)path password:(NSString *)password
{
    [self openArchive:path password:password then:nil];
}

- (void)openArchive:(NSString *)path
           password:(NSString *)password
               then:(void (^)(BOOL ok))then
{
    if (!path.length) { if (then) then(NO); return; }

    // 换归档：先收掉浮窗与旧句柄。否则在新树建好之前，指针扫过列表会拿到
    // 上一个归档的内容（索引属于旧归档，取出来的是完全无关的文件）。
    [self.hoverPreview dismiss];
    self.hoverArchive = nil;

    // 打开用的密码只存在这个字段里，与「压缩选项」的加密口令分开：前者是本次
    // 会话的临时凭据（§8.2 不落盘、用完即清），后者是新建归档时的口令。
    self.openPassword = password;

    // 换了别的归档（不是从嵌套包退回来的）：嵌套栈作废——外层状态属于旧归档，
    // 保留只会让 ⬆ 跳到完全无关的地方。
    if (!self.restoringNested) self.nestedStack = nil;

    self.archivePath = path;
    [self updateArchiveChrome];
    [self updateEmptyState];

    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindOpen;
    t.title = [NSString stringWithFormat:@"正在读取 %@", path.lastPathComponent];
    t.archivePath = path;
    Z7CompressionOptions *o = [self currentOptions];
    o.password = password ?: @"";
    t.options = o;

    __weak MainViewController *weakSelf = self;
    [self runTask:t after:^(BOOL ok, NSError *error) {
        MainViewController *me = weakSelf;
        if (!me) return;
        if (!ok) {
            NSString *msg = error.localizedDescription ?: @"无法打开归档";
            [me appendLog:[msg stringByAppendingString:@"\n"] reveal:YES];
            me.contentGeneration++;     // 树上已经没内容，作废在途的搜索，免得旧命中回写
            me.roots = @[];
            me.displayRoots = @[];
            [me.outline reloadData];
            [me setControlsEnabled:NO];
            [me showStatus:msg];
            [me updateEmptyState];

            // 需要密码 / 密码错误时：先试钥匙串里记住的，再提示输入
            BOOL needsPassword = [msg containsString:@"需要正确密码"] || [msg containsString:@"密码错误"];
            if (needsPassword) {
                NSString *saved = Z7KeychainLoadPassword(path);
                // 记住的密码就是本次用的这份、却仍被拒 → 它已失效，清掉免得下次白试
                if (saved.length && [saved isEqualToString:password]) {
                    Z7KeychainForgetPassword(path);
                    saved = nil;
                }
                // 本次还没试过密码而钥匙串里有 → 直接拿它重开一次，不必打断用户
                if (!password.length && saved.length) {
                    [me appendLog:[NSString stringWithFormat:@"用钥匙串中记住的密码重试「%@」\n",
                                   path.lastPathComponent ?: path]
                           reveal:NO];
                    [me openArchive:path password:saved then:then];
                    return;
                }
                [me promptPasswordWithMessage:msg completion:^(NSString *pw, BOOL remember) {
                    if (!pw.length) { if (then) then(NO); return; }
                    if (remember) Z7KeychainStorePassword(path, pw);
                    else Z7KeychainForgetPassword(path);
                    [me openArchive:path password:pw then:then];
                }];
            } else if (then) {
                then(NO);
            }
            return;
        }

        me.archiveHeaderEncrypted = t.headerEncryptedOut;
        me.filtering = NO;
        me.searchField.stringValue = @"";
        Z7NoteRecentPath(path);     // 只有真的打开成功才计入「最近使用」
        // 建树是整棵树的全量遍历，十万条目的归档在主线程做会明显卡住（表还没刷新，
        // 窗口就像死了一样）。挪到后台，回主线程只赋值 + 刷新。归档对象由任务的
        // archiveOut 带到建树完成，期间逐条向它取条目，不再先攒一份完整条目数组。
        Z7Archive *opened = t.archiveOut;
        if (!opened) { if (then) then(NO); return; }
        [me buildTreeInBackground:opened count:opened.itemCount then:^{
            if (then) then(YES);
        }];
    }];
}

/// 把「引擎条目表 -> 树」这一次全量遍历放到后台队列，完成后回主线程刷新。
///
/// 为什么值得单开一条队列：这一段是 O(n) 的遍历，n 是归档里的条目数。几百项无感，
/// 十万项就是肉眼可见的卡顿，而且卡在主线程上时窗口连重绘都做不到。
///
/// 这里不再另外维护「路径 -> 条目号」的字典：树节点自带 index（Z7Node.index 在
/// BuildTree 里就已写入），提取时 indicesForNodes: 直接读节点自身的值。原先那份
/// 字典只写不读，十万条目下白白占着内存与建表时间。
///
/// 也不再需要一份完整的条目数组：archive 直接透给 BuildTree 逐条取用。
- (void)buildTreeInBackground:(Z7Archive *)archive
                        count:(NSUInteger)count
                         then:(void (^)(void))then
{
    NSUInteger gen = ++self.contentGeneration;   // 让在途的旧搜索作废
    __weak MainViewController *weakSelf = self;
    [self.workQueue addOperationWithBlock:^{
        NSArray<Z7Node *> *tree = BuildTree(archive, count);
        dispatch_async(dispatch_get_main_queue(), ^{
            MainViewController *me = weakSelf;
            if (!me) return;
            if (me.contentGeneration != gen) return;   // 已有更新的一次打开，丢弃本次
            me.roots = tree;
            me.displayRoots = tree;
            // 悬停取数用这份句柄。建树用的就是它，索引与 Z7Node.index 同源。
            me.hoverArchive = archive;
            [me.outline reloadData];
            [me.outline expandItem:nil expandChildren:NO];
            // 新归档从根目录开始，浏览历史一并清空：沿用上一个归档的路径
            // 只会得到一个空目录。
            me.currentDirPath = @"";
            [me.dirBack removeAllObjects];
            [me.dirForward removeAllObjects];
            [me refreshWorkspace];
            [me setControlsEnabled:YES];
            [me updateArchiveChrome];
            [me updateEmptyState];
            [me showStatus:[NSString stringWithFormat:@"已载入 %lu 项", (unsigned long)count]];
            if (then) then();
        });
    }];
}

#pragma mark 搜索（§6.3）

/// 边打边过滤的两个入口（注册处见 buildCompressionControls），都汇到下面的防抖。
///
/// delegate 与通知同时接：前者是 NSTextField 的标准回调，后者由字段编辑器直接
/// 投递、不经过 delegate 归属。两条路径幂等——都是「取消上一次、排队下一次」，
/// 任意一条先到都能让列表跟着指尖动。
- (void)controlTextDidChange:(NSNotification *)note
{
    if (note.object != self.searchField) return;
    [self searchChanged:nil];
}

/// 实时过滤的主通道：字段编辑器（NSTextView）的变更通知。
- (void)editorTextDidChange:(NSNotification *)note
{
    if (note.object != self.searchField.currentEditor) return;
    [self searchChanged:nil];
}

- (void)searchTextDidChange:(NSNotification *)note
{
    [self controlTextDidChange:note];
}

- (void)searchChanged:(id)s
{
    // 搜索框每敲一个键都会发 action（sendsWholeSearchString 默认为 NO），而一次搜索
    // 是整棵树的全量遍历。十万条目的归档里连续输入会明显发涩，所以先防抖：停下
    // 120ms 才真正搜，期间只取消上一次待执行的请求。
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(runSearch)
                                               object:nil];
    [self performSelector:@selector(runSearch) withObject:nil afterDelay:0.12];
}

- (void)runSearch
{
    NSString *q = self.searchField.stringValue;

    if (!q.length) {
        // 清空是即时动作：没有计算量，不该让用户等那 120ms 的防抖窗口。
        self.contentGeneration++;       // 作废在途搜索
        self.filtering = NO;
        self.displayRoots = self.roots;
        [self.outline reloadData];
        [self updateEmptyState];
        [self showStatus:[NSString stringWithFormat:@"共 %lu 个顶层条目",
                          (unsigned long)self.roots.count]];
        return;
    }

    self.filtering = YES;
    NSUInteger gen = ++self.contentGeneration;
    // 捕获当前的树：搜索期间用户可能又打开了别的归档，那时 me.contentGeneration 会
    // 变，这份结果自然被丢弃，不会把旧命中写到新树的界面上。
    NSArray<Z7Node *> *roots = self.roots;
    __weak MainViewController *weakSelf = self;
    [self.workQueue addOperationWithBlock:^{
        NSMutableArray<Z7Node *> *hits = [NSMutableArray array];
        NSMutableArray<Z7Node *> *stack = [NSMutableArray arrayWithArray:roots];
        while (stack.count) {
            Z7Node *n = stack.lastObject;
            [stack removeLastObject];
            if ([n.path rangeOfString:q options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [hits addObject:n];
            }
            [stack addObjectsFromArray:n.children];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            MainViewController *me = weakSelf;
            if (!me) return;
            if (me.contentGeneration != gen) return;    // 已被更晚的输入取代
            me.displayRoots = hits;
            [me.outline reloadData];
            [me updateEmptyState];
            [me showStatus:[NSString stringWithFormat:@"匹配 %lu 项", (unsigned long)hits.count]];
        });
    }];
}

#pragma mark 提取

- (NSArray<Z7Node *> *)selectedNodes
{
    // 图标/分栏视图有各自的选中状态；三视图共用一个入口，Flow、预览、解压
    // 才能做到「换视图不换行为」。
    if (self.viewMode != Z7WorkspaceViewList) return [self workspaceSelectedNodes];

    // 直接取选中行集合，而不是从第 0 行扫到 numberOfRows。旧写法在十万条目的
    // 归档里每次都要走完全表（删除 / 解压 / 预览 / 菜单校验各一次），且稀疏选择
    // 下的代价与实际选中数无关。selectedRowIndexes 的代价只与选中数相关。
    NSMutableArray<Z7Node *> *out = [NSMutableArray array];
    NSInteger rows = self.outline.numberOfRows;
    // 用 enumerateIndexesUsingBlock: 而不是 for-in：NSIndexSet 的快枚举协议在
    // SDK 头里没有声明（clang 会报 may not respond to countByEnumeratingWithState:），
    // 这也正是 Apple 推荐的下标集合遍历方式。
    [self.outline.selectedRowIndexes enumerateIndexesUsingBlock:^(NSUInteger r, BOOL *stop) {
        if ((NSInteger)r >= rows) return;
        Z7Node *n = [self.outline itemAtRow:(NSInteger)r];
        if (n) [out addObject:n];
    }];
    return out;
}

/// 把选中的树节点展开成引擎条目索引
- (NSArray<NSNumber *> *)indicesForNodes:(NSArray<Z7Node *> *)nodes
{
    NSMutableArray<NSNumber *> *out = [NSMutableArray array];
    NSMutableArray<Z7Node *> *stack = [NSMutableArray arrayWithArray:nodes];
    while (stack.count) {
        Z7Node *n = stack.lastObject;
        [stack removeLastObject];
        if (n.index != UINT32_MAX) [out addObject:@(n.index)];
        [stack addObjectsFromArray:n.children];
    }
    return out;
}

- (void)doExtract:(id)s
{
    [self extractNodes:nil];
}

- (void)doExtractSelection:(id)s
{
    [self extractNodes:[self selectedNodes]];
}

- (void)extractNodes:(NSArray<Z7Node *> *)nodes
{
    if (!self.archivePath) return;
    // 全选解压：用当前已过滤的条目树（self.roots 不含 macOS 元数据垃圾项），
    // 而非传 nil 触发引擎全量解压——否则别人 macOS 打的 zip 里的 __MACOSX/._* 会被写出。
    if (!nodes) nodes = self.roots;
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseFiles = NO;
    p.canChooseDirectories = YES;
    p.canCreateDirectories = YES;
    p.allowsMultipleSelection = NO;
    p.message = @"选择解压目标文件夹";
    p.directoryURL = [NSURL fileURLWithPath:[self.archivePath stringByDeletingLastPathComponent]];

    // 「目标已存在同名文件」时的处理策略：此前这里硬编码为覆盖，用户无从选择。
    // 对应 7-Zip 命令行的 -ao 系列（覆盖 / 跳过 / 都保留），选择结果记住以便下次沿用。
    static NSString *const kClashKey = @"Z7ExtractClashPolicy";
    NSPopUpButton *clashPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(12, 4, 276, 25)
                                                         pullsDown:NO];
    [clashPop addItemsWithTitles:@[@"覆盖已存在的文件", @"跳过已存在的文件", @"两者都保留（自动改名）"]];
    NSInteger savedClash = [[NSUserDefaults standardUserDefaults] integerForKey:kClashKey];
    [clashPop selectItemAtIndex:(savedClash < 0 || savedClash > 2) ? 0 : savedClash];
    NSTextField *clashLabel = [NSTextField labelWithString:@"目标已存在同名文件时："];
    clashLabel.frame = NSMakeRect(14, 33, 270, 16);
    clashLabel.font = [NSFont systemFontOfSize:11];
    clashLabel.textColor = [NSColor secondaryLabelColor];
    NSView *clashAccessory = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 56)];
    [clashAccessory addSubview:clashLabel];
    [clashAccessory addSubview:clashPop];
    p.accessoryView = clashAccessory;

    if ([p runModal] != NSModalResponseOK) return;

    NSString *dest = p.URL.path;
    [self rememberDestination:dest];

    NSArray<NSNumber *> *indices = nil;
    NSString *what = @"全部条目";
    if (nodes.count) {
        indices = [self indicesForNodes:nodes];
        what = [NSString stringWithFormat:@"%lu 个条目", (unsigned long)indices.count];
    }

    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindExtract;
    t.title = [NSString stringWithFormat:@"正在解压 %@", what];
    t.archivePath = self.archivePath;
    t.indices = indices;
    t.destDir = dest;
    t.clash = (Z7ClashPolicy)clashPop.indexOfSelectedItem;
    [[NSUserDefaults standardUserDefaults] setInteger:clashPop.indexOfSelectedItem
                                              forKey:kClashKey];
    // 解压既有归档：密码取自打开该归档时的输入，而不是压缩面板里的口令。
    Z7CompressionOptions *opts = [self currentOptions];
    opts.password = [self archivePassword];
    t.options = opts;

    __weak MainViewController *weakSelf = self;
    [self runTask:t after:^(BOOL ok, NSError *error) {
        MainViewController *me = weakSelf;
        if (!me) return;
        if (ok) {
            NSArray *s = t.statsOut;
            unsigned long long unsafeEntries = s.count > 2 ? [s[2] unsignedLongLongValue] : 0;
            unsigned long long skipped = s.count > 3 ? [s[3] unsignedLongLongValue] : 0;
            unsigned long long links = s.count > 4 ? [s[4] unsignedLongLongValue] : 0;
            NSString *extra = @"";
            if (unsafeEntries) extra = [extra stringByAppendingFormat:@"，已拦截 %llu 个不安全条目", unsafeEntries];
            if (skipped) extra = [extra stringByAppendingFormat:@"，跳过 %llu 个", skipped];
            if (links) extra = [extra stringByAppendingFormat:@"，还原 %llu 个符号链接", links];
            [me showStatus:[NSString stringWithFormat:@"解压完成%@", extra]];
            [me appendLog:[NSString stringWithFormat:@"解压完成%@\n", extra]];
        } else {
            [me showStatus:[NSString stringWithFormat:@"解压失败：%@", error.localizedDescription]];
            [me appendLog:[NSString stringWithFormat:@"解压失败：%@\n", error.localizedDescription]];
        }
    }];
}

#pragma mark Flow 动作实现

/// 解出单个条目到临时目录，成功后回调产物路径。
///
/// 与 doPreview 的取用方式保持一致：引擎按条目在归档内的**完整路径**落盘，
/// 所以先按 n.path 找，找不到再退回 basename（有些工具会把路径前缀剥掉）。
- (void)extractNodeToTemp:(Z7Node *)n then:(void (^)(NSString *path))then
{
    if (!n || n.index == UINT32_MAX) return;
    NSString *tmp = [[Z7TempRegistry shared] newFileURLForName:
                     [NSString stringWithFormat:@"%u_%@", n.index, n.name]];
    if (!tmp) return;

    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindExtract;
    t.title = [NSString stringWithFormat:@"正在准备 %@", n.name];
    t.archivePath = self.archivePath;
    t.indices = @[@(n.index)];
    t.destDir = [tmp stringByDeletingLastPathComponent];
    Z7CompressionOptions *opts = [self currentOptions];
    opts.password = [self archivePassword];
    t.options = opts;

    __weak MainViewController *weakSelf = self;
    [self runTask:t after:^(BOOL ok, NSError *error) {
        MainViewController *me = weakSelf;
        if (!me) return;
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *produced = [t.destDir stringByAppendingPathComponent:n.path];
        if (![fm fileExistsAtPath:produced]) {
            NSString *byName = [t.destDir stringByAppendingPathComponent:n.name];
            if ([fm fileExistsAtPath:byName]) produced = byName;
        }
        if (!ok || ![fm fileExistsAtPath:produced]) {
            [me showStatus:[NSString stringWithFormat:@"解出失败：%@",
                            error.localizedDescription ?: @"无法提取条目"]];
            return;
        }
        if (then) then(produced);
    }];
}

/// 用系统默认应用打开选中的条目。先解到临时目录再交给 LaunchServices：
/// 归档内的条目没有真实路径，不落一份临时文件就无法交给外部应用。
///
/// 可写归档里的文件条目走「编辑会话」：打开即监视，保存即回写（ArcZip 的
/// 「替换内容自动写回原包」）。不可写场景（嵌套包内层 / 分卷 / 只读格式）
/// 退回纯打开——解出来看，不回写。
- (void)openSelectionExternally
{
    Z7Node *n = [self selectedNodes].firstObject;
    if (!n) return;
    if (!n.isDirectory && [self writebackBlockReason] == nil) {
        [self startEditSessionForNode:n];
        return;
    }
    [self extractNodeToTemp:n then:^(NSString *path) {
        NSURL *u = [NSURL fileURLWithPath:path];
        if ([[NSWorkspace sharedWorkspace] openURL:u]) {
            [self showStatus:[NSString stringWithFormat:@"已用默认应用打开 %@", n.name]];
        } else {
            [self showStatus:[NSString stringWithFormat:@"没有可打开「%@」的应用", n.name]];
        }
    }];
}

/// 安装字体：复制到 ~/Library/Fonts。这是用户级字体目录，不需要管理员权限，
/// 也不改动系统字体库。
- (void)installSelectedFont
{
    Z7Node *n = [self selectedNodes].firstObject;
    if (!n) return;
    [self extractNodeToTemp:n then:^(NSString *path) {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Fonts"];
        NSError *e = nil;
        if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                            attributes:nil error:&e]) {
            [self showStatus:[NSString stringWithFormat:@"无法创建字体目录：%@", e.localizedDescription]];
            return;
        }
        NSString *dest = [dir stringByAppendingPathComponent:path.lastPathComponent];
        // 同名视为更新：用户主动点「安装字体」时，覆盖旧版本正是他要的结果。
        if ([fm fileExistsAtPath:dest]) [fm removeItemAtPath:dest error:NULL];
        if ([fm copyItemAtPath:path toPath:dest error:&e]) {
            [self showStatus:[NSString stringWithFormat:@"已安装字体 %@", path.lastPathComponent]];
            [self appendLog:[NSString stringWithFormat:@"字体已安装到 %@\n", dest]];
        } else {
            [self showStatus:[NSString stringWithFormat:@"安装字体失败：%@", e.localizedDescription]];
        }
    }];
}

/// 安装 .app 到「应用程序」。
///
/// 不做权限提升：/Applications 对管理员用户可写，普通用户会收到明确的失败提示，
/// 而不是弹一个系统密码框去要 root——为一个可选的便利动作索要管理员权限，
/// 与「本地优先、最小权限」的定位不符。
- (void)installSelectedApplication
{
    Z7Node *n = [self selectedNodes].firstObject;
    if (!n || !n.isDirectory) return;

    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    const BOOL stripQuarantine = [d boolForKey:kZ7QuickInstallKey];

    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = [NSString stringWithFormat:@"安装「%@」？", n.name];
    a.informativeText = stripQuarantine
        ? @"将复制到「应用程序」文件夹，并移除 com.apple.quarantine 隔离属性"
          @"（只移除隔离标记，不修改代码签名、不绕过公证校验）。"
        : @"将复制到「应用程序」文件夹。来源不明的应用首次打开时，"
          @"系统仍可能要求你在「系统设置 › 隐私与安全性」中确认。";
    [a addButtonWithTitle:@"安装"];
    [a addButtonWithTitle:@"取消"];
    if ([a runModal] != NSAlertFirstButtonReturn) return;

    [self extractNodeToTemp:n then:^(NSString *path) {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *dest = [@"/Applications" stringByAppendingPathComponent:path.lastPathComponent];
        NSError *e = nil;

        if ([fm fileExistsAtPath:dest]) {
            NSAlert *warn = [[NSAlert alloc] init];
            warn.messageText = @"已存在同名应用";
            warn.informativeText = [NSString stringWithFormat:
                @"「%@」已经在「应用程序」里。请先自行决定是否替换，本应用不会覆盖已安装的软件。",
                path.lastPathComponent];
            [warn addButtonWithTitle:@"在访达中显示"];
            [warn addButtonWithTitle:@"取消"];
            if ([warn runModal] == NSAlertFirstButtonReturn) {
                [[NSWorkspace sharedWorkspace] selectFile:dest inFileViewerRootedAtPath:@"/Applications"];
            }
            return;
        }

        // 先拷到同盘临时名再原子改名：中途失败不会在 /Applications 留下半个 .app，
        // 那种残骸既不能运行、也不会被「应用程序」文件夹的图标视图识别成应用。
        NSString *staging = [dest stringByAppendingString:@".installing"];
        [fm removeItemAtPath:staging error:NULL];
        if (![fm copyItemAtPath:path toPath:staging error:&e]) {
            NSAlert *fail = [[NSAlert alloc] init];
            fail.messageText = @"无法写入「应用程序」";
            fail.informativeText = [NSString stringWithFormat:
                @"%@\n\n可以把应用拖到「应用程序」，或联系管理员处理权限。", e.localizedDescription];
            [fail addButtonWithTitle:@"好"];
            [fail runModal];
            return;
        }
        if (![fm moveItemAtPath:staging toPath:dest error:&e]) {
            [fm removeItemAtPath:staging error:NULL];
            [self showStatus:[NSString stringWithFormat:@"安装失败：%@", e.localizedDescription]];
            return;
        }

        if (stripQuarantine) {
            // 只处理包根这一处：下载来的 .app 隔离属性就打在包根上，逐文件递归
            // 既慢又可能误伤包内本来就带签名的资源。
            const char *p = dest.fileSystemRepresentation;
            if (p && removexattr(p, "com.apple.quarantine", 0) != 0 && errno != ENOATTR) {
                [self appendLog:[NSString stringWithFormat:
                    @"已安装，但移除隔离属性失败（errno %d），首次打开可能仍需确认。\n", errno]];
            }
        }

        [self showStatus:[NSString stringWithFormat:@"已安装 %@", path.lastPathComponent]];
        [self appendLog:[NSString stringWithFormat:@"应用已安装到 %@\n", dest]];
        [[NSWorkspace sharedWorkspace] selectFile:dest inFileViewerRootedAtPath:@"/Applications"];
    }];
}

- (void)doTest:(id)s
{
    if (!self.archivePath) return;
    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindTest;
    t.title = @"正在校验完整性";
    t.archivePath = self.archivePath;
    t.destDir = NSTemporaryDirectory();   // 测试模式不写盘，仅需一个合法路径
    Z7CompressionOptions *opts = [self currentOptions];
    opts.password = [self archivePassword];
    t.options = opts;

    __weak MainViewController *weakSelf = self;
    [self runTask:t after:^(BOOL ok, NSError *error) {
        MainViewController *me = weakSelf;
        if (!me) return;
        NSString *s = ok ? @"完整性校验通过"
                         : [NSString stringWithFormat:@"校验失败：%@", error.localizedDescription];
        [me showStatus:s];
        [me appendLog:[s stringByAppendingString:@"\n"]];
    }];
}

- (void)doAdd:(id)s
{
    if (!self.archivePath) return;
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseFiles = YES;
    p.canChooseDirectories = YES;
    p.allowsMultipleSelection = YES;
    p.message = @"选择要加入归档的文件或文件夹";
    if ([p runModal] != NSModalResponseOK) return;

    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSURL *u in p.URLs) [paths addObject:u.path];
    [self addPaths:paths];
}

/// 加入归档的实际动作。文件选择面板与「拖入归档窗口」两条入口共用它，
/// 免得两条路径各写一份、行为逐渐分叉。
- (void)addPaths:(NSArray<NSString *> *)inputPaths
{
    if (!self.archivePath || !inputPaths.count) return;
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:inputPaths.count];
    for (NSString *s in inputPaths) if (s.length) [paths addObject:s];
    if (!paths.count) return;

    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindAdd;
    t.title = [NSString stringWithFormat:@"正在添加 %lu 项", (unsigned long)paths.count];
    t.archivePath = self.archivePath;
    t.inputPaths = paths;
    // 添加既要把既有归档打开（需要它的密码），又要把新条目按同一口令加密，
    // 因此用 archivePassword：加密归档取打开时的密码，明文归档回退到面板口令。
    Z7CompressionOptions *opts = [self currentOptions];
    opts.password = [self archivePassword];
    t.options = opts;
    t.replaceExisting = (self.updateModePop.indexOfSelectedItem == 1);

    __weak MainViewController *weakSelf = self;
    NSString *reopen = self.archivePath;
    [self runTask:t after:^(BOOL ok, NSError *error) {
        MainViewController *me = weakSelf;
        if (!me) return;
        if (ok) {
            [me showStatus:t.replaceExisting ? @"已添加（同名条目已替换）" : @"已添加（同名条目已跳过）"];
            // 归档已被原子替换，必须重新打开；沿用本次会话已有的密码，
            // 免得用户为同一个归档反复输入。
            [me openArchive:reopen password:me.openPassword];
        } else {
            [me showStatus:[NSString stringWithFormat:@"添加失败：%@", error.localizedDescription]];
            [me appendLog:[NSString stringWithFormat:@"添加失败：%@\n", error.localizedDescription]];
        }
    }];
}

#pragma mark 删除（§6.4）

- (void)doDelete:(id)s
{
    if (!self.archivePath) return;
    NSArray<Z7Node *> *nodes = [self selectedNodes];
    if (!nodes.count) { NSBeep(); [self showStatus:@"请先选择要删除的条目"]; return; }

    // 删除是"解压保留项 → 重建"，整档重写，必须让用户明确知晓
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"删除 %lu 个条目？", (unsigned long)nodes.count];
    alert.informativeText = @"归档将被重新打包：保留下来的条目会按当前压缩参数重新压缩。"
                            @"此操作不可撤销。";
    [alert addButtonWithTitle:@"删除"];
    [alert addButtonWithTitle:@"取消"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    if (self.archiveHeaderEncrypted && ![self archivePassword].length) {
        [self showStatus:@"该归档已加密文件名，删除需要密码"];
        __weak MainViewController *weakSelf = self;
        [self promptPasswordWithMessage:@"该归档已加密文件名，删除会重新打包，需要密码。"
                             completion:^(NSString *pw, BOOL remember) {
            if (!pw.length) return;
            if (remember) Z7KeychainStorePassword(weakSelf.archivePath, pw);
            weakSelf.openPassword = pw;
            [weakSelf doDelete:nil];
        }];
        return;
    }

    NSMutableArray<NSString *> *arcPaths = [NSMutableArray array];
    for (Z7Node *n in nodes) [arcPaths addObject:n.path];

    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindRemove;
    t.title = [NSString stringWithFormat:@"正在删除 %lu 个条目", (unsigned long)arcPaths.count];
    t.archivePath = self.archivePath;
    t.arcPaths = arcPaths;
    Z7CompressionOptions *opts = [self currentOptions];
    opts.password = [self archivePassword];
    t.options = opts;

    __weak MainViewController *weakSelf = self;
    NSString *reopen = self.archivePath;
    [self runTask:t after:^(BOOL ok, NSError *error) {
        MainViewController *me = weakSelf;
        if (!me) return;
        if (ok) {
            [me showStatus:@"删除完成"];
            [me openArchive:reopen password:me.openPassword];
        } else {
            NSString *msg = [NSString stringWithFormat:@"删除失败：%@", error.localizedDescription];
            [me showStatus:msg];
            [me appendLog:[msg stringByAppendingString:@"\n"]];
        }
    }];
}

#pragma mark 包内改写（改名 / 编辑回写）

/// 当前归档能否执行包内改写（改名 / 替换内容）。返回 nil 表示可写，
/// 否则返回给用户看的拒绝原因。所有改写入口都先过这道门。
- (NSString *)writebackBlockReason
{
    if (!self.archivePath.length) return @"尚未打开归档";
    if (self.current) return @"已有任务在执行";
    // 嵌套包的内层是临时文件：写回去会在退回外层时被丢掉，用户的修改
    // 看起来「成功」了却根本没进真正的归档——这比直接拒绝危险得多。
    if (self.nestedStack.count) return @"嵌套包内的改动不会写回外层包，请先退回外层";
    if (Z7FileKindIsSplitVolumeName(self.archivePath.lastPathComponent))
        return @"分卷压缩包不支持在包内改写";
    if (!Z7FileKindSupportsWriteback(self.archivePath.lastPathComponent))
        return @"该格式不支持在包内改写";
    return nil;
}

/// 「改名…」：sheet 输入新名，走引擎 update 协议单次通过（数据不重压）。
- (void)doRenameEntry:(id)sender
{
    Z7Node *n = [self selectedNodes].firstObject;
    if (!n) { NSBeep(); [self showStatus:@"请先选择要改名的条目"]; return; }
    NSString *block = [self writebackBlockReason];
    if (block) { NSBeep(); [self showStatus:block]; return; }

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = n.isDirectory ? @"重命名文件夹" : @"重命名";
    alert.informativeText = n.isDirectory
        ? @"文件夹内的全部条目将随前缀改名，条目数据不会重新压缩。"
        : @"条目数据原样保留，不重新压缩。";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
    field.stringValue = n.name;
    alert.accessoryView = field;
    alert.window.initialFirstResponder = field;
    [alert addButtonWithTitle:@"改名"];
    [alert addButtonWithTitle:@"取消"];

    while (YES) {
        if ([alert runModal] != NSAlertFirstButtonReturn) return;
        NSString *candidate = [field.stringValue stringByTrimmingCharactersInSet:
                               [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (candidate.length == 0 || [candidate containsString:@"/"]) {
            NSBeep();
            alert.informativeText = @"名称不能为空，也不能包含“/”。";
            continue;   // 同一个 sheet 原地重弹，输入保留
        }
        if ([candidate isEqualToString:n.name]) return;   // 名字没变
        // 父路径沿用原条目：改名只动末段
        NSString *parent = [n.path stringByDeletingLastPathComponent];
        NSString *newPath = parent.length
            ? [parent stringByAppendingPathComponent:candidate] : candidate;
        [self performRenameEntry:n.path to:newPath];
        return;
    }
}

- (void)performRenameEntry:(NSString *)oldPath to:(NSString *)newPath
{
    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindRename;
    t.title = [NSString stringWithFormat:@"正在改名 %@", oldPath.lastPathComponent];
    t.archivePath = self.archivePath;
    t.arcPaths = @[oldPath];
    t.renameNewPath = newPath;
    // 改名要重写归档头（-mhe 归档还要重新加密头部），密码沿用打开时的输入
    Z7CompressionOptions *opts = [self currentOptions];
    opts.password = [self archivePassword];
    t.options = opts;

    __weak MainViewController *weakSelf = self;
    NSString *reopen = self.archivePath;
    [self runTask:t after:^(BOOL ok, NSError *error) {
        MainViewController *me = weakSelf;
        if (!me) return;
        if (ok) {
            [me showStatus:[NSString stringWithFormat:@"已改名为「%@」",
                            newPath.lastPathComponent]];
            [me appendLog:[NSString stringWithFormat:@"改名 %@ → %@\n", oldPath, newPath]];
            // 归档已被原子替换，必须重新打开；沿用本次会话已有的密码
            [me openArchive:reopen password:me.openPassword];
        } else {
            NSString *msg = [NSString stringWithFormat:@"改名失败：%@",
                             error.localizedDescription];
            [me showStatus:msg];
            [me appendLog:[msg stringByAppendingString:@"\n"]];
        }
    }];
}

/// 「编辑…」：解出条目交给外部程序，保存后自动写回归档。
- (void)doEditExternally:(id)sender
{
    Z7Node *n = [self selectedNodes].firstObject;
    if (!n) { NSBeep(); [self showStatus:@"请先选择要编辑的条目"]; return; }
    NSString *block = [self writebackBlockReason];
    if (block) { NSBeep(); [self showStatus:block]; return; }
    if (n.isDirectory) {
        NSBeep();
        [self showStatus:@"目录不能就地编辑，请解压后再处理"];
        return;
    }
    [self startEditSessionForNode:n];
}

- (void)startEditSessionForNode:(Z7Node *)n
{
    // 同一条目已有会话：直接复用暂存文件（编辑器多半还开着它），别另起炉灶——
    // 否则旧会话盯着的还是旧文件，外部程序保存到新文件上，回写就断了。
    for (Z7EditSession *s in self.editSessions) {
        if ([s.entryPath isEqualToString:n.path] &&
            [s.archivePath isEqualToString:self.archivePath]) {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:s.stagePath]];
            [self showStatus:[NSString stringWithFormat:
                              @"继续编辑「%@」——保存后自动写回归档", n.name]];
            return;
        }
    }

    __weak MainViewController *weakSelf = self;
    [self extractNodeToTemp:n then:^(NSString *produced) {
        MainViewController *me = weakSelf;
        if (!me) return;
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *stage = [[Z7TempRegistry shared] newDirectoryWithPrefix:@"z7edit" error:NULL];
        if (!stage) { [me showStatus:@"无法创建暂存目录"]; return; }

        // 暂存位复刻条目的父目录结构：addItems 以输入的末段作归档内路径，
        // 要让「docs/readme.txt」命中原路径，就得把「docs」这个父目录一并
        // 暂存出来，以父目录为回写输入。根级条目直接以暂存文件为输入。
        NSString *dest = stage;
        NSString *parent = [n.path stringByDeletingLastPathComponent];
        NSString *addInput;
        if (parent.length > 0 && ![parent isEqualToString:@"."]) {
            dest = [stage stringByAppendingPathComponent:parent];
            [fm createDirectoryAtPath:dest withIntermediateDirectories:YES
                            attributes:nil error:NULL];
            addInput = dest;
        } else {
            addInput = [stage stringByAppendingPathComponent:n.name];
        }
        NSString *staged = [dest stringByAppendingPathComponent:n.name];

        NSError *err = nil;
        if (![fm moveItemAtPath:produced toPath:staged error:&err] &&
            ![fm copyItemAtPath:produced toPath:staged error:&err]) {
            [me showStatus:[NSString stringWithFormat:@"无法暂存「%@」：%@",
                            n.name, err.localizedDescription]];
            return;
        }

        Z7EditSession *s = [[Z7EditSession alloc] init];
        s.archivePath = me.archivePath;
        s.entryPath = n.path;
        s.stagePath = staged;
        s.addInputPath = addInput;
        [me recordEditBaseline:s];
        [me.editSessions addObject:s];
        s.timer = [NSTimer timerWithTimeInterval:1.5 target:me
                                        selector:@selector(editPollTick:)
                                        userInfo:s repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:s.timer forMode:NSRunLoopCommonModes];
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:staged]];
        [me showStatus:[NSString stringWithFormat:
                        @"正在编辑「%@」——保存后自动写回归档", n.name]];
    }];
}

- (void)recordEditBaseline:(Z7EditSession *)s
{
    NSDictionary *attrs = [[NSFileManager defaultManager]
                           attributesOfItemAtPath:s.stagePath error:NULL];
    s.baselineSize = attrs.fileSize;
    s.baselineMtime = attrs.fileModificationDate.timeIntervalSinceReferenceDate;
    s.dirty = NO;
    s.dirtyStable = 0;
}

- (void)editPollTick:(NSTimer *)timer
{
    Z7EditSession *s = timer.userInfo;
    // 换了归档（含进入嵌套包内层）：暂停比对，回来自动恢复。销毁会丢用户
    // 未回写的修改——宁可让会话多等几拍。
    if (![s.archivePath isEqualToString:self.archivePath]) return;
    if (self.current) return;   // 引擎忙：跳过本拍
    NSDictionary *attrs = [[NSFileManager defaultManager]
                           attributesOfItemAtPath:s.stagePath error:NULL];
    if (!attrs) { s.dirty = NO; return; }   // 原子保存瞬间文件可能暂缺，当作没变

    unsigned long long sz = attrs.fileSize;
    NSTimeInterval mt = attrs.fileModificationDate.timeIntervalSinceReferenceDate;
    if (sz == s.baselineSize && fabs(mt - s.baselineMtime) < 0.5) {
        s.dirty = NO;
        return;
    }
    if (s.dirty && sz == s.dirtySize && fabs(mt - s.dirtyMtime) < 0.5) {
        s.dirtyStable++;
    } else {
        s.dirtySize = sz;
        s.dirtyMtime = mt;
        s.dirtyStable = 0;
    }
    s.dirty = YES;
    // 连续 2 拍（≈3 秒）尺寸与修改时间都没再变：视为编辑器完成了本次保存。
    // 只比一次就写回会截到写一半的文件；「我们自己的回写」只读暂存文件，
    // 不会改它的 mtime，天然不会自我触发。
    if (s.dirtyStable >= 2) {
        s.dirty = NO;
        [self writebackEditSession:s];
    }
}

- (void)writebackEditSession:(Z7EditSession *)s
{
    if (self.current) return;   // 引擎忙：下个稳定拍再试
    if (![s.archivePath isEqualToString:self.archivePath]) return;   // 纵深防御

    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindAdd;
    t.title = [NSString stringWithFormat:@"正在写回「%@」",
               s.stagePath.lastPathComponent];
    t.archivePath = s.archivePath;
    t.inputPaths = @[s.addInputPath];
    t.replaceExisting = YES;    // 命中同名条目即替换，其余条目原样保留
    Z7CompressionOptions *opts = [self currentOptions];
    opts.password = [self archivePassword];
    t.options = opts;

    __weak MainViewController *weakSelf = self;
    NSString *reopen = s.archivePath;
    [self runTask:t after:^(BOOL ok, NSError *error) {
        MainViewController *me = weakSelf;
        if (!me) return;
        if (ok) {
            [me showStatus:[NSString stringWithFormat:@"已把「%@」的修改写回归档",
                            s.stagePath.lastPathComponent]];
            [me appendLog:[NSString stringWithFormat:@"包内编辑回写：%@（暂存 %@）\n",
                           s.entryPath, s.stagePath.lastPathComponent]];
            [me recordEditBaseline:s];
            // 归档已被原子替换，重新打开；沿用本次会话已有的密码
            [me openArchive:reopen password:me.openPassword];
        } else {
            NSString *msg = [NSString stringWithFormat:@"写回失败：%@",
                             error.localizedDescription];
            [me showStatus:msg];
            [me appendLog:[msg stringByAppendingString:@"\n"]];
            // 失败（如密码已被改）就停掉会话：每个节拍反复撞同一个错没有意义
            [me stopEditSession:s];
        }
    }];
}

- (void)stopEditSession:(Z7EditSession *)s
{
    [s.timer invalidate];
    s.timer = nil;
    [self.editSessions removeObject:s];
}

- (void)stopAllEditSessions
{
    for (Z7EditSession *s in [self.editSessions copy]) [self stopEditSession:s];
}

#pragma mark 压缩

- (void)doCompressPick:(id)s
{
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseFiles = YES;
    p.canChooseDirectories = YES;
    p.allowsMultipleSelection = YES;
    p.message = @"选择要压缩的文件或文件夹";
    if ([p runModal] != NSModalResponseOK) return;
    [self compressURLs:p.URLs];
}

/// 下拉框里显示的是**格式名**，写进文件名时改用该格式**惯用**的扩展名：
/// zstd → .zst、lzip → .lz、snappy → .sz（Keka 与各命令行工具都这么叫）。
/// 引擎按 CanonicalFormatName 把两种写法归一化，所以事后打开不受影响；
/// 用惯用扩展名的好处是别的工具（tar / browsers / 编辑器）一眼能认出。
/// 其余格式的格式名与扩展名本就相同（lz4 / br / gz / xz …），原样返回。
static NSString *DefaultExtForFormat(NSString *fmt)
{
    if ([fmt isEqualToString:@"zstd"])   return @"zst";
    if ([fmt isEqualToString:@"lzip"])   return @"lz";
    if ([fmt isEqualToString:@"snappy"]) return @"sz";
    return fmt;
}

/// 在目录下取一个不冲突的归档路径：name.7z / name 2.7z / name 3.7z …
static NSString *UniqueArchivePath(NSString *dir, NSString *base, NSString *ext)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *cand = [dir stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"%@.%@", base, ext]];
    NSInteger n = 2;
    while ([fm fileExistsAtPath:cand]) {
        cand = [dir stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@ %ld.%@", base, (long)n++, ext]];
    }
    return cand;
}

- (void)compressURLs:(NSArray<NSURL *> *)urls
{
    if (!urls.count) return;

    // 密码不一致时不静默继续：弹回面板并说明原因
    NSString *msg = nil;
    if (![self validatePasswordMatch:&msg]) {
        NSBeep();
        [self showStatus:msg];
        [self appendLog:[msg stringByAppendingString:@"\n"] reveal:YES];
        [self showOptions:self.optionsBtn];
        return;
    }

    // 「Windows 用户」预设的承诺不只是换成 zip：还要保证收件人那边文件名是对的。
    // 体检放在选保存位置之前——否则用户先挑好了路径、填好了名字，最后一刻才被
    // 告知文件名有问题，那个保存对话框等于白填。
    if (self.purposePreset != Z7PurposePresetWindows) {
        [self beginCompressURLs:urls];
        return;
    }

    __weak MainViewController *weakSelf = self;
    [self.workQueue addOperationWithBlock:^{
        BOOL truncated = NO;
        // 上限 2 万项：再大的树扫下去要好几秒，而「有没有乱码文件名」这件事
        // 在一万项以内就已经能给出结论了。
        NSArray<NSString *> *issues = Z7WindowsScanURLs(urls, 20000, &truncated);
        dispatch_async(dispatch_get_main_queue(), ^{
            MainViewController *me = weakSelf;
            if (!me) return;

            if (!issues.count) { [me beginCompressURLs:urls]; return; }

            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = [NSString stringWithFormat:@"有 %lu 个文件名在 Windows 上会出问题",
                             (unsigned long)issues.count];
            NSMutableString *text = [NSMutableString string];
            NSUInteger shown = MIN(issues.count, (NSUInteger)6);
            for (NSUInteger i = 0; i < shown; i++) {
                if (i) [text appendString:@"\n\n"];
                [text appendString:issues[i]];
            }
            if (issues.count > shown) {
                [text appendFormat:@"\n\n另有 %lu 项未列出。",
                 (unsigned long)(issues.count - shown)];
            }
            if (truncated) {
                [text appendString:@"\n（文件太多，只检查了前 2 万项。）"];
            }
            [text appendString:@"\n\n压缩包仍可创建，但收件人可能看到乱码、被截断，"
                               @"或解压失败。"];
            a.informativeText = text;
            [a addButtonWithTitle:@"仍然压缩"];
            [a addButtonWithTitle:@"取消"];
            if ([a runModal] == NSAlertFirstButtonReturn) {
                [me beginCompressURLs:urls];
            }
        });
    }];
}

/// 真正开始建包。从 compressURLs: 拆出来，只为了让「Windows 文件名体检」
/// 能在前面插一段异步检查而不必把整段流程缩进到回调里。
- (void)beginCompressURLs:(NSArray<NSURL *> *)urls
{
    NSString *fmt = [self selectedFormat];
    Z7CompressionOptions *opts = [self currentOptions];
    BOOL separate = (self.separateCheck.state == NSControlStateValueOn);

    // batch 每项 = @[目标归档路径, @[输入路径…]]；不勾「分别压缩」时只有一项。
    NSMutableArray<NSArray *> *batch = [NSMutableArray array];

    if (separate) {
        // 每个顶层项各建一个包：只问一次输出目录，包名取自各项自身名称
        NSOpenPanel *dp = [NSOpenPanel openPanel];
        dp.canChooseFiles = NO;
        dp.canChooseDirectories = YES;
        dp.allowsMultipleSelection = NO;
        dp.canCreateDirectories = YES;
        dp.prompt = @"在此建包";
        dp.message = @"选择输出目录（每个文件各建一个归档）";
        dp.directoryURL = urls[0].URLByDeletingLastPathComponent;
        if ([dp runModal] != NSModalResponseOK) return;
        NSString *outDir = dp.URL.path;
        for (NSURL *u in urls) {
            [batch addObject:@[UniqueArchivePath(outDir, u.lastPathComponent,
                                                 DefaultExtForFormat(fmt)), @[u.path]]];
        }
    } else {
        NSString *base = urls.count == 1 ? urls[0].lastPathComponent : @"归档";
        NSString *dir  = urls[0].URLByDeletingLastPathComponent.path ?: NSHomeDirectory();

        NSSavePanel *sp = [NSSavePanel savePanel];
        sp.message = @"保存归档";
        sp.nameFieldStringValue = [NSString stringWithFormat:@"%@.%@", base,
                                   DefaultExtForFormat(fmt)];
        sp.directoryURL = [NSURL fileURLWithPath:dir];
        if ([sp runModal] != NSModalResponseOK) return;

        NSMutableArray<NSString *> *paths = [NSMutableArray array];
        for (NSURL *u in urls) [paths addObject:u.path];
        [batch addObject:@[sp.URL.path, paths]];
    }

    [self runCreateBatch:batch index:0 options:opts];
}

/// 逐个建包。任务必须串行——引擎同一时刻只允许一个会话，
/// 因此用「上一个结束回调里启动下一个」的方式排队。
- (void)runCreateBatch:(NSArray<NSArray *> *)batch
                 index:(NSUInteger)idx
               options:(Z7CompressionOptions *)opts
{
    if (idx >= batch.count) return;

    NSString *dest = batch[idx][0];
    NSArray<NSString *> *inputs = batch[idx][1];
    BOOL verify = (self.verifyAfterCheck.state == NSControlStateValueOn);
    BOOL dropSource = (self.deleteSourceCheck.state == NSControlStateValueOn);

    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindCreate;
    t.title = [NSString stringWithFormat:@"正在压缩 %lu 项", (unsigned long)inputs.count];
    t.archivePath = dest;
    t.inputPaths = inputs;
    t.options = opts;
    t.verifyAfterCreate = verify;

    __weak MainViewController *weakSelf = self;
    [self runTask:t after:^(BOOL ok, NSError *error) {
        MainViewController *me = weakSelf;
        if (!me) return;
        if (ok) {
            [me appendLog:[NSString stringWithFormat:@"压缩完成：%@\n",
                           dest.lastPathComponent]];
            if (dropSource) [me trashPaths:inputs];
        } else {
            NSString *m = [NSString stringWithFormat:@"压缩失败（%@）：%@",
                           dest.lastPathComponent, error.localizedDescription];
            [me showStatus:m];
            [me appendLog:[m stringByAppendingString:@"\n"] reveal:YES];
        }

        if (idx + 1 < batch.count) {
            [me runCreateBatch:batch index:idx + 1 options:opts];
            return;
        }
        if (ok) {
            [me showStatus:@"压缩完成"];
            // 新归档用面板口令加密，因此直接把该口令交给打开流程，
            // 而不是让用户立刻为刚建的归档再输一次。
            NSString *pw = opts.password.length ? opts.password : nil;
            [me openArchive:dest password:pw];
        }
    }];
}

/// 「压缩完成后删除源文件」：一律走废纸篓，绝不直接 unlink——可恢复、可撤销。
- (void)trashPaths:(NSArray<NSString *> *)paths
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSUInteger failed = 0;
    for (NSString *p in paths) {
        NSError *e = nil;
        if (![fm trashItemAtURL:[NSURL fileURLWithPath:p] resultingItemURL:nil error:&e]) {
            failed++;
            NSString *m = [NSString stringWithFormat:@"无法移到废纸篓：%@（%@）",
                           p.lastPathComponent, e.localizedDescription];
            [self appendLog:[m stringByAppendingString:@"\n"] reveal:YES];
        }
    }
    if (failed < paths.count) {
        [self appendLog:[NSString stringWithFormat:@"已把 %lu 个源项目移到废纸篓\n",
                         (unsigned long)(paths.count - failed)]];
    }
}

#pragma mark 拖放

- (void)dropView:(id)view didReceiveURLs:(NSArray<NSURL *> *)urls
{
    if (urls.count == 1) {
        NSNumber *isDir = nil;
        [urls[0] getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:NULL];
        if (!isDir.boolValue) {
            [self openArchive:urls[0].path];
            return;
        }
    }
    [self compressURLs:urls];
}

/// 外部入口（菜单栏图标拖放等）投递文件时的统一落点。语义与窗口拖放完全一致——
/// 判断规则只有一条，实现也只有一份，入口多一个不会多出一种脾气。
- (void)receiveExternalURLs:(NSArray<NSURL *> *)urls
{
    [self dropView:nil didReceiveURLs:urls];
}

#pragma mark NSOutlineViewDataSource

- (NSInteger)outlineView:(NSOutlineView *)ov numberOfChildrenOfItem:(id)item
{
    if (item == nil) return (NSInteger)self.displayRoots.count;
    Z7Node *n = item;
    return self.filtering ? 0 : (NSInteger)n.children.count;
}

- (id)outlineView:(NSOutlineView *)ov child:(NSInteger)index ofItem:(id)item
{
    if (item == nil) return self.displayRoots[(NSUInteger)index];
    Z7Node *n = item;
    return n.children[(NSUInteger)index];
}

- (BOOL)outlineView:(NSOutlineView *)ov isItemExpandable:(id)item
{
    if (item == nil) return NO;
    Z7Node *n = item;
    return !self.filtering && n.children.count > 0;
}

#pragma mark NSOutlineViewDelegate

/// 选中项变化时刷新状态栏右侧的「已选 N 项 · 合计 X」。
- (void)outlineViewSelectionDidChange:(NSNotification *)note
{
    [self updateOptionsSummary];
    [self updateFlowButton];
}

#pragma mark 拖入：把文件加入当前归档

/// 拖到已打开归档的窗口里 = 把文件加进这个归档（Windows 版 7-Zip 就是这么用的）。
///
/// 列表在空状态下由 DropView 接「拖入即打开」，归档打开后列表盖住它，于是拖进来
/// 什么反应也没有——旧版本正是如此。这里补上列表侧的投放：
///   * 行内拖动（draggingSource 是列表自己）是我们的拖出提取，交给系统落盘，
///     绝不能被当成「加入归档」；
///   * 没有归档、或正在跑任务时不接受投放。
- (NSDragOperation)outlineView:(NSOutlineView *)ov
                  validateDrop:(id<NSDraggingInfo>)info
                  proposedItem:(id)item
            proposedChildIndex:(NSInteger)index
{
    if (info.draggingSource == self.outline) return NSDragOperationNone;
    if (!self.archivePath.length || self.current) return NSDragOperationNone;
    NSArray *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    return urls.count ? NSDragOperationCopy : NSDragOperationNone;
}

- (BOOL)outlineView:(NSOutlineView *)ov
         acceptDrop:(id<NSDraggingInfo>)info
               item:(id)item
         childIndex:(NSInteger)index
{
    NSArray<NSURL *> *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (!urls.count) return NO;

    NSString *current = self.archivePath;
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *u in urls) {
        // 把归档拖到它自己的窗口上只会变成「归档加入自己」，直接忽略。
        if (current && [u.path isEqualToString:current]) continue;
        if (u.path.length) [paths addObject:u.path];
    }
    if (!paths.count) { NSBeep(); return NO; }

    // 投放会真的改写用户的归档，且「拖到列表上」的语义不如点「添加文件…」明确，
    // 所以这里先确认一次再动手。
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = [NSString stringWithFormat:@"将 %lu 项加入归档？", (unsigned long)paths.count];
    a.informativeText = [NSString stringWithFormat:@"目标：%@\n归档会被重新打包。",
                         current.lastPathComponent ?: @""];
    [a addButtonWithTitle:@"加入"];
    [a addButtonWithTitle:@"取消"];
    if ([a runModal] != NSAlertFirstButtonReturn) return NO;

    [self addPaths:paths];
    return YES;
}

- (NSView *)outlineView:(NSOutlineView *)ov viewForTableColumn:(NSTableColumn *)col item:(id)item
{
    Z7Node *n = item;
    NSString *ident = col.identifier;
    NSTableCellView *cell = [ov makeViewWithIdentifier:ident owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = ident;

        NSTextField *tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        tf.editable = NO; tf.bordered = NO; tf.drawsBackground = NO;
        tf.textColor = [NSColor labelColor];
        tf.lineBreakMode = NSLineBreakByTruncatingMiddle;
        tf.font = [NSFont systemFontOfSize:12];
        [cell addSubview:tf];
        cell.textField = tf;
        // 只固定右边界与垂直居中；左边界分两种情形给出——「名称」列跟在图标
        // 之后，其余列直接贴单元格左边。二者互斥，绝不叠加：同一个 attribute
        // 上挂两条 required 约束会被求解器丢掉一条，表现为文字压住图标。
        [NSLayoutConstraint activateConstraints:@[
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];

        if ([ident isEqualToString:@"名称"]) {
            NSImageView *iv = [[NSImageView alloc] initWithFrame:NSZeroRect];
            iv.translatesAutoresizingMaskIntoConstraints = NO;
            iv.imageScaling = NSImageScaleProportionallyUpOrDown;
            iv.contentTintColor = [NSColor secondaryLabelColor];
            [cell addSubview:iv];
            cell.imageView = iv;
            [NSLayoutConstraint activateConstraints:@[
                [iv.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
                [iv.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                [iv.widthAnchor constraintEqualToConstant:16],
                [iv.heightAnchor constraintEqualToConstant:16],
                [tf.leadingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:4],
            ]];
        } else {
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2].active = YES;
        }
    }

    NSString *ident2 = col.identifier;
    if ([ident2 isEqualToString:@"名称"]) {
        cell.textField.stringValue = [n displayName];
        // 真实文件类型图标：复用系统 Finder 图标，按扩展名取，深浅色自适应。
        NSImage *icon = FileIcon(n.name, n.isDirectory, n.isSymLink);
        cell.imageView.image = icon;
        cell.imageView.hidden = (icon == nil);
        cell.textField.textColor = [NSColor labelColor];
    } else if ([ident2 isEqualToString:@"大小"]) {
        cell.textField.stringValue = HumanSize(n.size, n.hasSize, n.isDirectory);
        cell.textField.alignment = NSTextAlignmentRight;
    } else if ([ident2 isEqualToString:@"压缩后"]) {
        cell.textField.stringValue = HumanSize(n.packed, n.hasPacked, n.isDirectory);
        cell.textField.alignment = NSTextAlignmentRight;
    } else if ([ident2 isEqualToString:@"压缩率"]) {
        cell.textField.stringValue = n.isDirectory ? @"—" : HumanRatio(n.ratio);
        cell.textField.alignment = NSTextAlignmentRight;
    } else if ([ident2 isEqualToString:@"修改时间"]) {
        cell.textField.stringValue = DateText(n.modified);
    } else if ([ident2 isEqualToString:@"CRC"]) {
        cell.textField.stringValue = n.crcText.length ? n.crcText : @"—";
        cell.textField.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    } else if ([ident2 isEqualToString:@"方法"]) {
        cell.textField.stringValue = n.method.length ? n.method : @"—";
    } else if ([ident2 isEqualToString:@"属性"]) {
        cell.textField.stringValue = n.attributeText.length ? n.attributeText : @"—";
        cell.textField.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    }
    (void)ident;
    return cell;
}

- (void)outlineView:(NSOutlineView *)ov sortDescriptorsDidChange:(NSArray<NSSortDescriptor *> *)old
{
    NSSortDescriptor *sd = ov.sortDescriptors.firstObject;
    if (!sd) return;
    NSString *key = sd.key;
    BOOL asc = sd.ascending;

    NSComparator cmp = ^NSComparisonResult(Z7Node *a, Z7Node *b) {
        if ([key isEqualToString:@"名称"]) {
            if (a.isDirectory != b.isDirectory) return a.isDirectory ? NSOrderedAscending : NSOrderedDescending;
            NSComparisonResult r = [a.name localizedStandardCompare:b.name];
            return asc ? r : -r;
        }
        double av = 0, bv = 0;
        if ([key isEqualToString:@"大小"]) { av = (double)a.size; bv = (double)b.size; }
        else if ([key isEqualToString:@"压缩后"]) { av = (double)a.packed; bv = (double)b.packed; }
        else if ([key isEqualToString:@"压缩率"]) { av = a.ratio; bv = b.ratio; }
        else if ([key isEqualToString:@"修改时间"]) {
            av = a.modified ? a.modified.timeIntervalSinceReferenceDate : 0;
            bv = b.modified ? b.modified.timeIntervalSinceReferenceDate : 0;
        }
        else if ([key isEqualToString:@"CRC"]) {
            // 直接用标量：不必先把十六进制串造出来再解析回去
            av = (double)a.crc;
            bv = (double)b.crc;
        }
        else if ([key isEqualToString:@"方法"]) {
            NSComparisonResult r = [(a.method ?: @"") localizedStandardCompare:(b.method ?: @"")];
            return asc ? r : -r;
        }
        else if ([key isEqualToString:@"属性"]) {
            NSComparisonResult r = [(a.attributeText ?: @"") localizedStandardCompare:(b.attributeText ?: @"")];
            return asc ? r : -r;
        }
        if (av == bv) return NSOrderedSame;
        BOOL less = av < bv;
        return (less == asc) ? NSOrderedAscending : NSOrderedDescending;
    };

    // 逐层排序。比较是这一段里最贵的部分（十万条目下是 O(n log n) 次比较，且
    // 中文名用的是 localizedStandardCompare，单次不便宜），所以把它放到后台队列，
    // 主线程只做 O(n) 的指针搬运：
    //   1) 下面先收集各层（根层 + 每个有子节点的 children 数组），只搬指针；
    //   2) 后台用 sortedArrayUsingComparator: 生成有序副本，**不改动原数组**——
    //      这是关键：后台运算期间主线程继续按旧顺序渲染是安全的；
    //   3) 回主线程把有序副本写回各层再刷新。
    NSMutableArray<NSMutableArray<Z7Node *> *> *levels = [NSMutableArray array];
    NSMutableArray<Z7Node *> *rootLevel = [self.roots mutableCopy];
    [levels addObject:rootLevel];
    NSMutableArray<Z7Node *> *stack = [NSMutableArray arrayWithArray:rootLevel];
    while (stack.count) {
        Z7Node *n = stack.lastObject;
        [stack removeLastObject];
        if (!n.children.count) continue;
        [levels addObject:n.children];
        [stack addObjectsFromArray:n.children];
    }

    NSUInteger gen = ++self.contentGeneration;   // 期间若换了归档，本次排序作废
    BOOL wasFiltering = self.filtering;
    __weak MainViewController *weakSelf = self;
    [self.workQueue addOperationWithBlock:^{
        NSMutableArray<NSArray<Z7Node *> *> *sorted =
            [NSMutableArray arrayWithCapacity:levels.count];
        for (NSMutableArray<Z7Node *> *level in levels) {
            [sorted addObject:[level sortedArrayUsingComparator:cmp]];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            MainViewController *me = weakSelf;
            if (!me) return;
            if (me.contentGeneration != gen) return;
            for (NSUInteger i = 0; i < levels.count; i++) {
                [levels[i] setArray:sorted[i]];
            }
            me.roots = rootLevel;
            if (wasFiltering) {
                // 搜索结果是扁平列表，用同一比较器重排
                me.displayRoots = [me.displayRoots sortedArrayUsingComparator:cmp];
            } else {
                me.displayRoots = me.roots;
            }
            [me.outline reloadData];
        });
    }];
}

#pragma mark 空格预览（§6.5）

/// 双击行：目录就地展开/收起；文件走系统 Quick Look 预览面板。
- (void)outlineDoubleClicked:(id)s
{
    NSInteger row = self.outline.clickedRow;
    if (row < 0) return;
    Z7Node *n = [self.outline itemAtRow:row];
    if (!n) return;
    if (n.isDirectory) {
        if ([self.outline isItemExpanded:n]) [self.outline collapseItem:n];
        else [self.outline expandItem:n];
        return;
    }
    // 包内还有包：直接进下一层（ArcZip 同款），而不是解出来外打。
    if (Z7FileKindIsArchiveName(n.name)) {
        [self enterNestedArchive:n];
        return;
    }
    [self doPreview:nil];
}

- (void)outlineDidPressSpace
{
    [self doPreview:nil];
}

- (void)outlineDidPressDelete
{
    [self doDelete:nil];
}

- (void)doPreview:(id)s
{
    NSArray<Z7Node *> *nodes = [self selectedNodes];
    if (!nodes.count) return;
    Z7Node *n = nodes.firstObject;
    if (n.isDirectory) { NSBeep(); return; }
    if (n.index == UINT32_MAX) return;

    NSString *tmp = [[Z7TempRegistry shared] newFileURLForName:
                     [NSString stringWithFormat:@"%u_%@", n.index, n.name]];
    if (!tmp) return;

    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindExtract;
    t.title = [NSString stringWithFormat:@"正在准备预览 %@", n.name];
    t.archivePath = self.archivePath;
    t.indices = @[@(n.index)];
    t.destDir = [tmp stringByDeletingLastPathComponent];
    Z7CompressionOptions *opts = [self currentOptions];
    opts.password = [self archivePassword];
    t.options = opts;

    __weak MainViewController *weakSelf = self;
    [self runTask:t after:^(BOOL ok, NSError *error) {
        MainViewController *me = weakSelf;
        if (!me) return;
        // 引擎按条目在归档内的**完整路径**落盘：归档里的 src/docs/a.md 会解成
        // destDir/src/docs/a.md。所以先按 n.path 找。
        //
        // 旧实现只拼 basename（destDir/a.md），于是**凡是位于子目录里的条目，预览
        // 一律误报「无法提取条目」**——文件其实已经正确解出来了，只是找错了地方。
        // 实测证据：选中 src/docs/report-6.md 按空格，临时目录里确实有
        // z7preview.*/src/docs/report-6.md，而状态栏报失败。
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *produced = [t.destDir stringByAppendingPathComponent:n.path];
        if (![fm fileExistsAtPath:produced]) {
            // 兼容被工具剥掉路径前缀的归档（条目实际落在根下）。
            NSString *byName = [t.destDir stringByAppendingPathComponent:n.name];
            if ([fm fileExistsAtPath:byName]) produced = byName;
        }
        if (!ok || ![fm fileExistsAtPath:produced]) {
            [me showStatus:[NSString stringWithFormat:@"预览失败：%@", error.localizedDescription ?: @"无法提取条目"]];
            return;
        }
        me.previewURL = [NSURL fileURLWithPath:produced];
        [me showStatus:[NSString stringWithFormat:@"预览 %@", n.name]];
        [me togglePreviewPanel:nil];
    }];
}

- (BOOL)acceptsPreviewPanelControl:(QLPreviewPanel *)panel { return YES; }

- (void)beginPreviewPanelControl:(QLPreviewPanel *)panel
{
    panel.dataSource = self;
    panel.delegate = self;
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

- (void)togglePreviewPanel:(id)sender
{
    QLPreviewPanel *panel = [QLPreviewPanel sharedPreviewPanel];
    if ([QLPreviewPanel sharedPreviewPanelExists] && panel.isVisible) {
        [panel orderOut:nil];
        return;
    }

    // QLPreviewPanel 是全局单例，它要沿响应链找到愿意接管它的控制器
    // （acceptsPreviewPanelControl: / beginPreviewPanelControl:）才会装上数据源，
    // 而响应链的起点是**当前 key window**。用户完全可能从一个非 key 的窗口触发
    // 预览（多窗口下很常见），那时数据源装不上，面板就会挂在那儿显示
    // 「未选定项目」——实测（2026-09-24）就是这个现象。
    // 所以：先把本窗口置前，再让面板出现，出现后立刻 reloadData 让它按最新数据源
    // 重新取一次条目数。
    [self.view.window makeKeyAndOrderFront:nil];
    [panel makeKeyAndOrderFront:nil];
    [panel reloadData];
}

#pragma mark 拖出提取（§6.6）

- (id<NSPasteboardWriting>)outlineView:(NSOutlineView *)ov pasteboardWriterForItem:(id)item
{
    Z7Node *n = item;
    if (n.isDirectory || n.index == UINT32_MAX) return nil;
    NSFilePromiseProvider *p = [[NSFilePromiseProvider alloc] initWithFileType:@"public.data"
                                                                     delegate:self];
    p.userInfo = n.path;
    return p;
}

- (NSString *)filePromiseProvider:(NSFilePromiseProvider *)provider fileNameForType:(NSString *)fileType
{
    NSString *arcPath = provider.userInfo;
    return arcPath.lastPathComponent ?: @"item";
}

- (void)filePromiseProvider:(NSFilePromiseProvider *)provider
         writePromiseToURL:(NSURL *)url
         completionHandler:(void (^)(NSError *error))completionHandler
{
    NSString *arcPath = provider.userInfo;
    if (!arcPath.length || !self.archivePath) {
        completionHandler([NSError errorWithDomain:Z7ErrorDomain code:-1 userInfo:
                          @{NSLocalizedDescriptionKey: @"缺少条目信息"}]);
        return;
    }
    // 通过桥接层单条提取（§6.6）：不落地中间目录，直接写目标
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        Z7Archive *a = [Z7Archive openPath:self.archivePath
                                  password:([self archivePassword].length ? [self archivePassword] : nil)
                                  callback:nil error:&err];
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

#pragma mark 目标目录记忆（§8.2 Security-Scoped Bookmark）

- (void)rememberDestination:(NSString *)path
{
    if (!path.length) return;
    NSURL *u = [NSURL fileURLWithPath:path];
    NSError *e = nil;
    // 沙盒场景下必须存 bookmark 才能在下次会话继续写入；非沙盒时该调用也安全。
    NSData *bm = [u bookmarkDataWithOptions:NSURLBookmarkCreationWithSecurityScope
             includingResourceValuesForKeys:nil relativeToURL:nil error:&e];
    if (!bm) {
        bm = [u bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&e];
    }
    if (bm) {
        [[NSUserDefaults standardUserDefaults] setObject:bm forKey:@"Z7LastDestinationBookmark"];
    }
}

@end

#pragma mark - 关于 / 致谢（§2.3 许可）

@interface Z7AboutController : NSObject
+ (void)showLicenses;
@end

@implementation Z7AboutController

+ (NSString *)licensesText
{
    NSBundle *b = [NSBundle mainBundle];
    NSString *path = [b pathForResource:@"THIRD_PARTY" ofType:@"md"];
    if (path) {
        NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
        if (s.length) return s;
    }
    NSString *shortPath = [b pathForResource:@"THIRD_PARTY" ofType:@"txt"];
    if (shortPath) {
        NSString *s = [NSString stringWithContentsOfFile:shortPath encoding:NSUTF8StringEncoding error:NULL];
        if (s.length) return s;
    }
    return @"未找到 THIRD_PARTY 文档。\n\n本程序内嵌 7-Zip 引擎（lib7z.dylib），"
            "依 GNU LGPL-2.1-or-later 分发；该库可被用户替换。\n"
            "完整许可文本见安装包内的 LICENSE / COPYING 与 7-Zip 源码目录 DOC/。";
}

+ (void)showLicenses
{
    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 720, 560)
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable)
          backing:NSBackingStoreBuffered defer:NO];
    w.title = @"致谢与许可";
    w.releasedWhenClosed = NO;

    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:w.contentView.bounds];
    sv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    sv.hasVerticalScroller = YES;

    NSTextView *tv = [[NSTextView alloc] initWithFrame:sv.bounds];
    tv.editable = NO;
    tv.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    tv.string = [self licensesText];
    tv.autoresizingMask = NSViewWidthSizable;
    sv.documentView = tv;
    [w.contentView addSubview:sv];

    [w center];
    [w makeKeyAndOrderFront:nil];
    // 阻止窗口被释放
    static NSMutableArray *keep = nil;
    if (!keep) keep = [NSMutableArray array];
    [keep addObject:w];
}

@end

#pragma mark - 窗口控制器（一个归档一个窗口）

/// 把关一个归档所需的一切收进一个 NSWindowController。
///
/// 旧实现是「全局唯一窗口 + 全局唯一任务」：第二个任务进来只会响一声「已有任务在
/// 执行」，用户必须先等前一个跑完才能动手。多窗口之后，用户可以在任意窗口随时发起
/// 操作，也能同时开着几个归档来回切换。
///
/// 注意「并行」的确切边界：窗口、界面、任务队列是并行的；**引擎调用不是**——
/// lib7z 没有跨会话的同步原语，所有引擎调用由 Z7EngineLock 全局串行（那里的注释
/// 说明了理由）。已载入归档的浏览与搜索不经过引擎，所以确实可以一边等任务、一边
/// 翻看另一个归档。
///
/// tabbingIdentifier 相同，于是系统允许把这些窗口合并为标签页——是否合并由
/// 「系统设置 › 桌面与程序坞 › 窗口」里的用户偏好决定，应用不替用户下这个判断。
@interface Z7WindowController : NSWindowController <NSWindowDelegate>
@property (nonatomic, strong) MainViewController *vc;
/// 窗口关闭时回调，让持有者把控制器从窗口列表里摘掉。
@property (nonatomic, copy) void (^onClose)(Z7WindowController *wc);
@end

@implementation Z7WindowController

- (instancetype)init
{
    // 尺寸只是初值：紧接着的 setFrameAutosaveName: 会用上次保存的框架覆盖它。
    NSRect frame = NSMakeRect(0, 0, 1000, 640);
    NSWindow *w = [[NSWindow alloc] initWithContentRect:frame
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                   NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
          backing:NSBackingStoreBuffered defer:NO];
    self = [super initWithWindow:w];
    if (!self) return nil;

    w.title = @"7-Zip";
    w.backgroundColor = [NSColor windowBackgroundColor];
    // 统一工具栏：标题与工具栏同处一行，内容区从工具栏下方开始。
    w.toolbarStyle = NSWindowToolbarStyleUnified;
    // 先钉下最小尺寸，再挂 contentViewController：否则窗口会按内容的自适应尺寸
    // 收缩（内容区是显式 frame，不参与约束，窗口宽度无从约束）。
    w.contentMinSize = NSMakeSize(720, 460);
    w.minSize = NSMakeSize(720, 460);
    w.tabbingIdentifier = @"7ZipArchive";
    w.delegate = self;

    _vc = [[MainViewController alloc] init];
    w.contentViewController = _vc;
    w.toolbar = _vc.toolbar;

    // setFrameAutosaveName: 返回是否恢复了上次保存的框架；首次运行没有记录时窗口
    // 会停在内容自适应得到的最小尺寸上，这里显式给回默认尺寸。
    // 键名带版本后缀：早先的版本已把 1040×700 写进 @"7ZipMainWindow"，沿用旧名会
    // 让新默认尺寸被那份历史记录永久盖掉（改尺寸时必须一并换名）。
    // 键名带版本后缀：改默认尺寸必须换名，否则历史 frame 会永久盖掉新默认值
    // （见 BUILD.md 坑点 7 的第 1 条）。
    //
    // 判断「有没有存过框架」不能看 setFrameAutosaveName: 的返回值——它在只是
    // **登记了新名字**、并没有恢复任何东西时也返回 YES，于是默认尺寸永远不生效
    // （实测：窗口停在最小尺寸 720×460，看起来像「默认值改了没用」）。
    // 直接查持久域里有没有这个键，才是这件事的真相。
    NSString *frameKey = @"NSWindow Frame 7ZipMainWindow3";
    NSDictionary *domain = [[NSUserDefaults standardUserDefaults]
                            persistentDomainForName:[NSBundle mainBundle].bundleIdentifier ?: @""];
    const BOOL hadSavedFrame = [domain[frameKey] isKindOfClass:[NSString class]];
    [w setFrameAutosaveName:frameKey];
    if (!hadSavedFrame) {
        [w setContentSize:NSMakeSize(1000, 640)];
        [w center];
    }
    return self;
}

- (void)windowWillClose:(NSNotification *)n
{
    // 浮窗是独立的面板，不属于这个窗口，不显式收掉会留在屏幕上指向已关闭的归档。
    [self.vc.hoverPreview dismiss];
    // 编辑会话的定时器持有控制器：不在这里显式停掉，窗口关了控制器也释放不了。
    [self.vc stopAllEditSessions];
    if (self.onClose) self.onClose(self);
}

/// 切到别的窗口/应用时立刻收起：浮窗内容属于「正在看的那个列表」，
/// 窗口不再是 key 之后它就没有上下文了。
- (void)windowDidResignKey:(NSNotification *)n
{
    [self.vc.hoverPreview dismiss];
}

/// 任务进行中关窗口，会让这个任务失去唯一的界面：进度看不见了，「停止」按钮也
/// 没得点。任务本身还在后台把盘写完（它被 operation 持有），于是用户会以为已经
/// 取消了。多窗口架构下尤其容易发生——用户可能只是想关掉旁边那个窗口。
/// 所以先问一句，并说清「关了会怎样」。
- (BOOL)windowShouldClose:(NSWindow *)sender
{
    Z7Task *task = self.vc.current;
    if (!task) return YES;

    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"任务尚未完成";
    a.informativeText = [NSString stringWithFormat:
        @"「%@」还在进行中。现在关闭窗口会失去进度显示与「停止」入口，"
        @"任务会在后台继续执行完并写入磁盘。", task.title ?: @"当前任务"];
    [a addButtonWithTitle:@"继续关闭"];
    [a addButtonWithTitle:@"取消"];
    return [a runModal] == NSAlertFirstButtonReturn;
}

@end

// 菜单栏状态图标的拖放装配在 Z7StatusItem.{h,m} 里。单独成文件只有一个理由：
// 那段 runtime 装配（给无法子类化的 NSStatusBarButton 补 NSDraggingDestination
// 方法）最容易悄悄失效，必须让 objc-test 能链接它、逐条断言。

#pragma mark - app delegate

@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate,
                                  NSMenuItemValidation, Z7StatusDropReceiver>
/// 活着的窗口。关掉的窗口会通过 Z7WindowController.onClose 自我摘除。
@property (nonatomic, strong) NSMutableArray<Z7WindowController *> *windowControllers;
/// 活着的 Mini 浮层。与完整工作区分开维护：两者是不同的窗口类型，
/// 「复用空窗口」的逻辑只对工作区成立，浮层每次都是新的。
@property (nonatomic, strong) NSMutableArray<Z7MiniController *> *miniControllers;

/// 命令行带进来的归档路径。main() 里同步记下，用于让 didFinishLaunching
/// 知道「这一次启动本来就要开窗口」，不要多补一个空工作区。
@property (nonatomic, copy) NSString *launchPath;
/// 菜单栏状态图标。nil 表示当前不显示。
@property (nonatomic, strong) NSStatusItem *statusItem;
/// 文件盒的菜单栏图标（第二个常驻图标，ArcZip 文件盒同款；可在 defaults 关掉）。
@property (nonatomic, strong) NSStatusItem *fileBoxItem;
/// 首页（未打开任何归档时的窗口）。nil 表示尚未创建过。
@property (nonatomic, strong) Z7WelcomeController *welcome;
/// 应用正在退出。退出期间最后一个窗口关闭触发的「回首页」必须让路，
/// 否则退出动画里会闪出一个新窗口。
@property (nonatomic, assign) BOOL appTerminating;
@end

@implementation AppDelegate

- (void)buildMenu
{
    NSMenu *bar = [[NSMenu alloc] init];

    // 应用程序菜单
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    [bar addItem:appItem];
    NSMenu *appMenu = [[NSMenu alloc] init];
    [appMenu addItemWithTitle:L(@"关于 7-Zip") action:@selector(showAbout:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    // ⌘, 是 macOS 上「打开设置」的固定位置。压缩选项归设置窗口统一入口之前，
    // ⌘, 一直指向它；现在设置窗口承担「界面与浮层」类设置，压缩选项保持
    // 自己的面板（它跟归档强相关，放主窗口菜单更合理）。
    [appMenu addItemWithTitle:L(@"压缩选项…") action:@selector(showOptions:) keyEquivalent:@","];
    // 设置窗口：悬浮预览开关、Mini 底部按钮排列。与压缩选项分开——
    // 前者是界面行为，后者跟归档参数走。
    [appMenu addItemWithTitle:L(@"设置…") action:@selector(showSettings:) keyEquivalent:@""];
    [appMenu addItemWithTitle:L(@"文件盒…") action:@selector(toggleFileBox:) keyEquivalent:@""];
    [appMenu addItemWithTitle:L(@"密码本…") action:@selector(showVault:) keyEquivalent:@""];
    // Flow 的「安装应用」会读这个开关。默认关闭：移除隔离属性会削弱系统对
    // 首次运行的审查，必须由用户自己决定，不能默认替他做。
    NSMenuItem *quick = [appMenu addItemWithTitle:L(@"快速安装（安装应用时移除隔离属性）")
                                           action:@selector(toggleQuickInstall:)
                                    keyEquivalent:@""];
    quick.target = self;
    [appMenu addItemWithTitle:L(@"致谢与许可…") action:@selector(showLicenses:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:L(@"服务") action:nil keyEquivalent:@""];
    NSMenu *services = [[NSMenu alloc] init];
    [NSApp setServicesMenu:services];
    appMenu.itemArray.lastObject.submenu = services;
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:L(@"隐藏 7-Zip") action:@selector(hide:) keyEquivalent:@"h"];
    // 「隐藏其他」与「显示全部」是 app 菜单标准三件套里原先缺的两件。⌥⌘H 必须
    // 显式设掩码：带 keyEquivalent 初始化得到的默认掩码只有 ⌘，不设的话这一条会和
    // 上一行的 ⌘H 撞在同一个等价键上（同一等价键只认第一条），⌥⌘H 将永不生效。
    NSMenuItem *hideOthers = [appMenu addItemWithTitle:L(@"隐藏其他")
                                                action:@selector(hideOtherApplications:)
                                         keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItemWithTitle:L(@"显示全部") action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:L(@"退出 7-Zip") action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;

    // 文件
    NSMenuItem *fileItem = [[NSMenuItem alloc] init];
    [bar addItem:fileItem];
    NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:L(@"文件")];
    [fileMenu addItemWithTitle:L(@"新建归档…") action:@selector(doCompressPick:) keyEquivalent:@"n"];
    [fileMenu addItemWithTitle:L(@"打开归档…") action:@selector(doOpen:) keyEquivalent:@"o"];
    // 「打开最近使用」由 menuNeedsUpdate: 在弹出时填充——最近列表是会变的，
    // 菜单内容不能在建菜单时一次性定死。
    NSMenuItem *recentItem = [[NSMenuItem alloc] initWithTitle:L(@"打开最近使用")
                                                       action:nil keyEquivalent:@""];
    NSMenu *recentMenu = [[NSMenu alloc] initWithTitle:L(@"打开最近使用")];
    recentMenu.delegate = self;
    recentItem.submenu = recentMenu;
    [fileMenu addItem:recentItem];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    [fileMenu addItemWithTitle:L(@"解压到…") action:@selector(doExtract:) keyEquivalent:@"e"];
    [fileMenu addItemWithTitle:L(@"添加文件…") action:@selector(doAdd:) keyEquivalent:@"d"];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    [fileMenu addItemWithTitle:L(@"测试归档") action:@selector(doTest:) keyEquivalent:@"t"];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    // 多窗口下 ⌘W 的含义是「关掉这个归档的窗口」。不设 target，让响应链把它交给
    // key window——只作用于前台窗口，正是用户预期的语义。
    [fileMenu addItemWithTitle:L(@"关闭窗口") action:@selector(performClose:) keyEquivalent:@"w"];
    fileItem.submenu = fileMenu;

    // 编辑
    NSMenuItem *editItem = [[NSMenuItem alloc] init];
    [bar addItem:editItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:L(@"编辑")];
    // 撤销 / 重做必须有菜单项才存在：实测菜单里没有 undo: 项时，⌘Z 事件根本
    // 不会被菜单接受，响应链上也就没有入口——搜索框、密码框里打字打错想按
    // ⌘Z 是完全无效的。真正的目标是窗口的 undo:（由 NSWindow 实现并转发给
    // field editor 的 undoManager）；焦点在归档列表时它同样会被点亮，这与系统
    // 自带应用一致，不做特殊处理。重做写成大写 Z，AppKit 会自动为其要求 Shift。
    [editMenu addItemWithTitle:L(@"撤销") action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu addItemWithTitle:L(@"重做") action:@selector(redo:) keyEquivalent:@"Z"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:L(@"剪切") action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:L(@"拷贝") action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:L(@"粘贴") action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:L(@"全选") action:@selector(selectAll:) keyEquivalent:@"a"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    // 用自定义 selector 而不是标准的 performFindPanelAction:：本应用里「查找」
    // 只有一种含义——按文件名过滤归档列表。标准动作会被 first responder 抢走
    // （日志抽屉是 NSTextView，它实现了 performFindPanelAction:，抢到之后收到的
    // tag 是 0，即无效的动作编号），焦点一旦落在日志上 ⌘F 就成了无声的空操作。
    [editMenu addItemWithTitle:L(@"查找") action:@selector(focusArchiveSearch:) keyEquivalent:@"f"];
    editItem.submenu = editMenu;

    // 操作
    NSMenuItem *arcItem = [[NSMenuItem alloc] init];
    [bar addItem:arcItem];
    NSMenu *arcMenu = [[NSMenu alloc] initWithTitle:L(@"操作")];
    [arcMenu addItemWithTitle:L(@"删除所选") action:@selector(doDelete:) keyEquivalent:@""];
    [arcMenu addItemWithTitle:L(@"改名…") action:@selector(doRenameEntry:) keyEquivalent:@""];
    // 预览刻意不给快捷键。原先写的是 keyEquivalent:@" "，但带 keyEquivalent 初始化
    // 得到的修饰掩码默认是 ⌘，于是这条实际成了 **⌘空格**——那是系统输入法/Spotlight
    // 的固定占用，按下去不会响，菜单上显示的还是一个错的提示。空格预览在列表里由
    // Z7OutlineView 的 keyDown: 独立实现（实测空格不带修饰时菜单并不会拦截它，两条
    // 路互不干扰），菜单这一条只服务鼠标用户。
    NSMenuItem *previewItem = [arcMenu addItemWithTitle:L(@"预览")
                                                 action:@selector(doPreview:)
                                          keyEquivalent:@""];
    previewItem.toolTip = L(@"在列表中选中条目后按空格键预览");
    [arcMenu addItemWithTitle:L(@"编辑…") action:@selector(doEditExternally:) keyEquivalent:@""];
    [arcMenu addItem:[NSMenuItem separatorItem]];
    [arcMenu addItemWithTitle:L(@"停止当前任务") action:@selector(doCancel:) keyEquivalent:@"."];
    arcItem.submenu = arcMenu;

    // 显示
    NSMenuItem *viewItem = [[NSMenuItem alloc] init];
    [bar addItem:viewItem];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:L(@"显示")];
    [viewMenu addItemWithTitle:L(@"显示/隐藏日志") action:@selector(toggleLog:) keyEquivalent:@"l"];
    [viewMenu addItemWithTitle:L(@"清空日志") action:@selector(clearLog:) keyEquivalent:@""];
    [viewMenu addItem:[NSMenuItem separatorItem]];
    // 菜单栏图标要有一个可发现、也能关掉的入口。只在状态栏菜单里放「隐藏」是不够的：
    // 图标一旦收起，用户想找回它就没有别的落点可点了。
    [viewMenu addItemWithTitle:L(@"显示菜单栏图标") action:@selector(toggleStatusItem:) keyEquivalent:@""];
    [viewMenu addItem:[NSMenuItem separatorItem]];
    // 界面语言。放这里与「显示菜单栏图标」并列——两者同属「应用级行为偏好」，
    // 而本应用没有独立的偏好设置窗口，视图菜单就是它们现成的落点。
    NSMenuItem *langItem = [[NSMenuItem alloc] init];
    langItem.title = L(@"语言");
    [viewMenu addItem:langItem];
    NSMenu *langMenu = [[NSMenu alloc] initWithTitle:L(@"语言")];
    // 只有第一项跟随界面语言翻译。后两项是语言**自称**（endonym），刻意不套 L()：
    // 语言菜单里的选项名必须恒定——否则用户切到自己看不懂的语言后，
    // 「切回中文」那一项也跟着变成了不认识的词，就再也回不来了。
    NSArray<NSString *> *langTitles = @[L(@"跟随系统"), @"简体中文", @"English"];
    for (NSUInteger i = 0; i < langTitles.count; i++) {
        // tag 即选项身份（0/1/2），勾选态由 validateMenuItem: 按它计算
        NSMenuItem *it = [langMenu addItemWithTitle:langTitles[i]
                                             action:@selector(setLanguageFromMenu:)
                                      keyEquivalent:@""];
        it.tag = (NSInteger)i;
    }
    langItem.submenu = langMenu;
    [viewMenu addItem:[NSMenuItem separatorItem]];
    // 进入/退出全屏幕：窗口本来就可缩放，是全屏幕的合格对象，但 AppKit 只在
    // 窗口菜单里放「平铺」之类的排布命令，不会替你生成这一条。快捷键 ⌃⌘F 是
    // macOS 的固定约定，不写这条用户就只能靠绿色按钮，键盘用户没有入口。
    //
    // 走自定义 action 而非 toggleFullScreen:：NSWindow 自己也实现了后者，会先于
    // 窗口控制器被解析成菜单项的 target，标题就落在 AppKit 手里、不随状态变化。
    // 换成自己的 selector 后，validateMenuItem: 才能把标题在「进入 / 退出」间切换。
    NSMenuItem *fsItem = [viewMenu addItemWithTitle:L(@"进入全屏幕")
                                             action:@selector(toggleFullScreenFromMenu:)
                                      keyEquivalent:@"f"];
    fsItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
    viewItem.submenu = viewMenu;

    // 窗口
    NSMenuItem *winItem = [[NSMenuItem alloc] init];
    [bar addItem:winItem];
    NSMenu *winMenu = [[NSMenu alloc] initWithTitle:L(@"窗口")];
    [winMenu addItemWithTitle:L(@"最小化") action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [winMenu addItemWithTitle:L(@"缩放") action:@selector(performZoom:) keyEquivalent:@""];
    [winMenu addItemWithTitle:L(@"前置全部窗口") action:@selector(arrangeInFront:) keyEquivalent:@""];
    // 注册为系统的「窗口」菜单后，AppKit 会自己在末尾维护窗口列表与标签页管理项
    // （显示上一个/下一个标签页、合并所有窗口…）。手写这些条目只会失去系统一致性，
    // 例如系统会按「系统设置」里的标签页偏好决定是否显示它们。
    winItem.submenu = winMenu;
    NSApp.windowsMenu = winMenu;

    // 帮助菜单。菜单栏里这是个固定位置，缺了它整条菜单栏就不完整。内容按
    // 「越靠本地越靠前」排：内置帮助书 → 在线文档 → 官方网站。
    NSMenuItem *helpItem = [[NSMenuItem alloc] init];
    [bar addItem:helpItem];
    NSMenu *helpMenu = [[NSMenu alloc] initWithTitle:L(@"帮助")];
    // 标题里不硬写快捷键：本地化之后那串字样会变成一句错话，系统也不会替你维护
    // 它。真正的键盘入口在「编辑」菜单的 ⌘F（这里再挂同一个等价键也不会生效——
    // 同一等价键只认第一条），这条只作为鼠标入口存在。
    [helpMenu addItemWithTitle:L(@"搜索归档内的条目")
                        action:@selector(focusArchiveSearch:) keyEquivalent:@""];
    [helpMenu addItem:[NSMenuItem separatorItem]];
    // 「7-Zip 帮助」打开的是随应用分发、离线可用、也能被系统检索到的帮助书
    // （Apple Help Book，见 .app/Contents/Resources/<lang>.lproj/7-Zip.help）。
    // 它同时是帮助菜单里那个系统搜索框存在的**前提**：没有 Help Book，AppKit
    // 不会往帮助菜单里放搜索字段。原先这一条只是跳转到项目主页的 README，
    // 等于把「帮助」交给了浏览器。
    [helpMenu addItemWithTitle:L(@"7-Zip 帮助")
                        action:@selector(showHelp:)
                 keyEquivalent:@"?"];
    [helpMenu addItemWithTitle:L(@"在线文档")
                        action:@selector(showDocumentation:)
                 keyEquivalent:@""];
    [helpMenu addItemWithTitle:L(@"7-Zip 官方网站")
                        action:@selector(showSevenZipWebsite:) keyEquivalent:@""];
    helpItem.submenu = helpMenu;
    NSApp.helpMenu = helpMenu;   // 登记后系统才会把它当作帮助菜单处理

    NSApp.mainMenu = bar;
}

- (void)showDocumentation:(id)s
{
    // 项目主页的 README 就是这本应用的说明书。
    NSURL *u = [NSURL URLWithString:@"https://github.com/XINKEJU/7-Zip-macOS#readme"];
    if (u) [[NSWorkspace sharedWorkspace] openURL:u];
}

- (void)showSevenZipWebsite:(id)s
{
    NSURL *u = [NSURL URLWithString:@"https://www.7-zip.org/"];
    if (u) [[NSWorkspace sharedWorkspace] openURL:u];
}

- (void)showSettings:(id)s
{
    [Z7SettingsController.sharedController showSettingsAndActivate];
}

- (void)showAbout:(id)s
{
    NSDictionary *opts = @{        NSAboutPanelOptionApplicationName: @"7-Zip",
        NSAboutPanelOptionApplicationVersion: [Z7Engine engineVersion],
        NSAboutPanelOptionVersion: [NSString stringWithFormat:@"引擎 %@ · 内嵌 lib7z.dylib",
                                    [Z7Engine engineVersion]],
        NSAboutPanelOptionCredits: [[NSAttributedString alloc]
            initWithString:@"7-Zip 由 Igor Pavlov 开发，依 GNU LGPL-2.1-or-later 分发。\n"
                           @"本移植内嵌引擎动态库，该库可被用户替换。\n"
                           @"许可与第三方归属见「致谢与许可…」。"],
    };
    [NSApp orderFrontStandardAboutPanelWithOptions:opts];
}

- (void)showLicenses:(id)s
{
    [Z7AboutController showLicenses];
}

- (void)toggleQuickInstall:(id)s
{
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:![d boolForKey:kZ7QuickInstallKey] forKey:kZ7QuickInstallKey];
}

- (void)applicationDidFinishLaunching:(NSNotification *)n
{
    // 「压缩选项」各键的出厂值必须在**任何控制器被创建之前**注册好：
    // 第一个窗口的 loadView 就会读它们并铺进控件，注册晚了那一刻读到的全是 nil。
    // 放在本方法开头即满足——建窗口在下面 newWindowAndShow: 处才发生。
    NSMutableDictionary *defaults = [Z7CompressionPrefsDefaults() mutableCopy];
    defaults[kZ7QuickInstallKey] = @NO;
    [[NSUserDefaults standardUserDefaults] registerDefaults:defaults];

    [self buildMenu];
    [self buildStatusItem];
    [self buildFileBoxIcon];

    // §8.2 SIGTERM / SIGINT 清理：登记表在退出前统一释放临时产物
    signal(SIGTERM, Z7SignalHandler);
    signal(SIGINT, Z7SignalHandler);
    atexit_b(^{ [[Z7TempRegistry shared] cleanupAll]; });

    // 启动即给一个空窗口——空窗口本身就是「把归档拖进来」的投放目标。
    //
    // 但只在这时候还没有任何窗口时才这么做：启动时若带着文件（Finder 里双击归档），
    // openURLs: 会先于本方法执行并已经建好那个归档的窗口。无条件再开一个空窗口的话，
    // 系统会把两个窗口并成标签页、并把后建的空窗口顶在前面——用户看到的是一句
    // 「未打开归档」，以为双击没反应，而归档其实已经读出来了、只是躲在后台标签页里。
    // 实测（2026-09-24）就是这个现象。
    // 只在「一个窗口都没有」时才补空窗口。启动时带着归档进来的话，
    // openURLs: 已经弹出了 Mini 浮层——此时再开一个空工作区，
    // 用户看到的是「未打开归档」，而真正的内容在小窗里。
    //
    // 再顺延一个 runloop：`application:openURLs:` 在部分启动路径上晚于
    // didFinishLaunching 到达，同步判断会误以为「没有窗口」而多开一个空的。
    //
    // 命令行参数走的是 afterDelay:0.4（见 main()），比这里晚得多。所以除了
    // 顺延一个 runloop，还要认「本次启动带了文件」这个事实——否则 0.4 秒后
    // 归档弹出 Mini 时，屏幕上已经有一个空工作区在说「未打开归档」。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.launchPath.length) return;
        if (self.windowControllers.count == 0 && self.miniControllers.count == 0) {
            // 不是补一个空工作区，而是给首页——正版的空状态就是那个渐变欢迎窗，
            // 工作区只有打开了归档才出现。
            [self showWelcomeWindow];
        }
    });
    [NSApp activateIgnoringOtherApps:YES];
}

// 返回 YES 时，关掉最后一个窗口 = 退出应用。但现在「最后一个窗口」关掉后
// 应该回首页（正版行为：关掉归档窗口，首页还在），而不是整个应用消失。
// 首页本身关闭时若没有其他窗口，则仍然退出——那是用户主动说再见。
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return NO; }

- (void)applicationWillTerminate:(NSNotification *)n
{
    self.appTerminating = YES;
    [[Z7TempRegistry shared] cleanupAll];
}

#pragma mark 窗口管理

- (NSMutableArray<Z7WindowController *> *)windowControllers
{
    if (!_windowControllers) _windowControllers = [NSMutableArray array];
    return _windowControllers;
}

- (NSMutableArray<Z7MiniController *> *)miniControllers
{
    if (!_miniControllers) _miniControllers = [NSMutableArray array];
    return _miniControllers;
}

- (Z7WindowController *)newWindowAndShow:(BOOL)show
{
    Z7WindowController *wc = [[Z7WindowController alloc] init];
    __weak AppDelegate *weakSelf = self;
    wc.onClose = ^(Z7WindowController *w) {
        [weakSelf.windowControllers removeObject:w];
        [weakSelf checkReopenWelcome];
    };
    [self.windowControllers addObject:wc];

    // 与上一个窗口错开摆放，避免多个窗口完全重叠（macOS 新窗口的级联习惯）。
    NSWindow *prev = self.windowControllers.count > 1
        ? self.windowControllers[self.windowControllers.count - 2].window : nil;
    if (prev && prev.isVisible) {
        [wc.window setFrameTopLeftPoint:NSMakePoint(NSMinX(prev.frame) + 26.0,
                                                    NSMaxY(prev.frame) - 26.0)];
    }
    if (show) [wc showWindow:nil];
    return wc;
}

#pragma mark 首页（欢迎窗口）

/// 首页控制器（懒创建）。所有回调在这里一次性接好。
- (Z7WelcomeController *)welcome
{
    if (!_welcome) {
        _welcome = [[Z7WelcomeController alloc] init];
        __weak AppDelegate *weakSelf = self;
        _welcome.onOpen = ^{ [weakSelf welcomeOpenArchive]; };
        _welcome.onCreate = ^{ [weakSelf welcomeCreate]; };
        _welcome.onDropURLs = ^(NSArray<NSURL *> *urls) { [weakSelf welcomeDropURLs:urls]; };
        _welcome.onGear = ^(NSView *anchor) { [weakSelf welcomeShowSettings:anchor]; };
        _welcome.onWindowClose = ^{
            // 首页 + 工作区 + Mini 全都没了 = 用户真的在说再见。
            dispatch_async(dispatch_get_main_queue(), ^{
                if (weakSelf.appTerminating) return;
                if (weakSelf.windowControllers.count == 0 &&
                    weakSelf.miniControllers.count == 0 &&
                    !weakSelf.welcome.window.isVisible) {
                    [NSApp terminate:nil];
                }
            });
        };
    }
    return _welcome;
}

- (void)showWelcomeWindow
{
    if (self.appTerminating) return;
    Z7WelcomeController *wc = self.welcome;
    [wc showWindow:nil];
    [wc.window makeKeyAndOrderFront:nil];
}

/// 收起首页。程序化 orderOut 不触发 onWindowClose，所以不会误判为退出。
- (void)closeWelcomeWindow
{
    if (_welcome.window.isVisible) [_welcome.window orderOut:nil];
}

/// 最后一个工作区/浮层关闭后回首页（正版行为：关掉归档窗口，首页还在）。
/// 退出流程中跳过——applicationWillTerminate 已置位。
- (void)checkReopenWelcome
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.appTerminating) return;
        if (self.windowControllers.count == 0 && self.miniControllers.count == 0) {
            [self showWelcomeWindow];
        }
    });
}

/// 首页「打开压缩包」：与 dockOpenArchive 同路——确保有一个工作区窗口，
/// 然后把打开面板交给它的 MainViewController（最近列表、凭据都挂在那里）。
- (void)welcomeOpenArchive
{
    Z7WindowController *wc = [self vacantWindowController] ?: [self newWindowAndShow:YES];
    [wc showWindow:nil];
    [wc.window makeKeyAndOrderFront:nil];
    [self closeWelcomeWindow];
    [wc.vc doOpen:nil];
}

/// 首页「创建压缩包」。
- (void)welcomeCreate
{
    Z7WindowController *wc = [self vacantWindowController] ?: [self newWindowAndShow:YES];
    [wc showWindow:nil];
    [wc.window makeKeyAndOrderFront:nil];
    [self closeWelcomeWindow];
    [wc.vc doCompressPick:nil];
}

/// 首页拖入文件的分流：单个非目录文件 = 打开归档；其余 = 走新建流程。
/// 与 MainViewController.dropView:didReceiveURLs: 同一条规则——入口多一个，
/// 语义不多出一种。
- (void)welcomeDropURLs:(NSArray<NSURL *> *)urls
{
    if (urls.count == 1) {
        NSNumber *isDir = nil;
        [urls[0] getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:NULL];
        if (!isDir.boolValue) {
            [self openArchive:urls[0].path];
            return;
        }
    }
    Z7WindowController *wc = [self vacantWindowController] ?: [self newWindowAndShow:YES];
    [wc showWindow:nil];
    [wc.window makeKeyAndOrderFront:nil];
    [self closeWelcomeWindow];
    [wc.vc receiveExternalURLs:urls];
}

/// 齿轮 → 设置窗口（与正版一致；此前用「新建/打开/最近/关于」菜单顶替）。
- (void)welcomeShowSettings:(NSView *)anchor
{
    [Z7SettingsController.sharedController showSettingsAndActivate];
}

/// 可以当投放目标的窗口：还没打开任何归档，也没有任务在跑。
///
/// 从 Finder 拖归档进来时，如果桌面上正摆着这样一个空窗口，就应该复用它而不是
/// 再开一个——否则拖三次就多出三个空窗口，这是 Finder 与文本编辑器的共同习惯。
- (Z7WindowController *)vacantWindowController
{
    for (Z7WindowController *wc in self.windowControllers.reverseObjectEnumerator) {
        if (wc.vc.isVacant) return wc;
    }
    return nil;
}

/// 在合适的窗口里打开一个归档：优先复用空窗口，否则新开一个。
- (void)openArchive:(NSString *)path
{
    [self openArchive:path fromFinder:NO];
}

/// fromFinder 为 YES 时，**新建**的窗口落在指针旁边（ArcZip Mini 的第一步：
/// 双击归档，窗口出现在你手指附近，而不是屏幕中央）。
/// 复用已有的空窗口时不挪它——那是用户自己摆好的位置。
- (void)openArchive:(NSString *)path fromFinder:(BOOL)fromFinder
{
    if (!path.length) return;

    // 从访达双击/拖到图标上：ArcZip 的第一层界面是 Mini 浮层，不是完整窗口。
    // 只有用户主动「打开归档…」或从菜单栏/程序坞进来时才直接给工作区。
    if (fromFinder) {
        [self openMiniForPath:path];
        return;
    }
    Z7WindowController *existing = [self vacantWindowController];
    Z7WindowController *wc = existing ?: [self newWindowAndShow:NO];
    if (fromFinder && !existing) [self placeWindowNearPointer:wc.window];
    [wc showWindow:nil];
    [wc.window makeKeyAndOrderFront:nil];
    [self closeWelcomeWindow];
    [wc.vc openArchive:path];
}

/// 弹出 Mini 浮层。每次都是新实例：浮层是「看一眼就走」的界面，复用同一个
/// 会让上一个归档的内容在动画里闪一下。
- (void)openMiniForPath:(NSString *)path
{
    Z7MiniController *mini = [[Z7MiniController alloc] initWithArchivePath:path];
    __weak AppDelegate *weakSelf = self;
    mini.onClose = ^(Z7MiniController *m) {
        [weakSelf.miniControllers removeObject:m];
        // Mini 是「看一眼就走」的窗口；它是最后一个时，关掉它回首页而不是退出。
        [weakSelf checkReopenWelcome];
    };
    mini.onExpand = ^(NSString *arc, NSString *dir) {
        [weakSelf openWorkspaceForArchive:arc directory:dir];
    };
    [self.miniControllers addObject:mini];
    [mini presentNearPointer];
    [mini reloadArchive];
}

/// Mini 的「放大」：把归档交给完整工作区，并继承当前所在目录。
/// 先找空窗口复用，没有才新建——与从访达拖归档进来时同一套规则。
- (void)openWorkspaceForArchive:(NSString *)path directory:(NSString *)directory
{
    Z7WindowController *existing = [self vacantWindowController];
    Z7WindowController *wc = existing ?: [self newWindowAndShow:YES];
    [wc showWindow:nil];
    [wc.window makeKeyAndOrderFront:nil];
    [self closeWelcomeWindow];
    [wc.vc openArchive:path thenRun:^(BOOL ok) {
        // 目录要等归档建好树之后才能定位；openArchive 的回调正好是那个时机。
        if (ok && directory.length) [wc.vc browseToPath:directory];
    }];
}

- (void)placeWindowNearPointer:(NSWindow *)w
{
    if (!w) return;
    const NSPoint p = [NSEvent mouseLocation];   // 屏幕坐标（原点左下）
    NSScreen *screen = nil;
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(p, s.frame)) { screen = s; break; }
    }
    if (!screen) screen = [NSScreen mainScreen];

    const NSRect r = Z7WindowFrameNearPoint(w.frame.size, p, screen.visibleFrame);
    // display:NO —— 紧接着就要显示归档，此刻重绘一次纯属浪费。
    [w setFrame:r display:NO];
}

- (void)openPathOnLaunch:(NSString *)path
{
    [self openArchive:path fromFinder:YES];
    [NSApp activateIgnoringOtherApps:YES];
}

/// Finder / LaunchServices 投递文件的主入口。
///
/// 用 macOS 10.13 起的 `application:openURLs:`，**不**再实现已废弃的
/// `application:openFiles:`：两者同时实现时，同一次「用 7-Zip 打开」存在被投递
/// 两次的风险（表现为凭空多出一个窗口）。部署目标是 11.0，新入口一定存在。
/// 本应用未开启 App Sandbox，URL 直接就是可用路径，无需 security-scoped 访问。
- (void)application:(NSApplication *)app openURLs:(NSArray<NSURL *> *)urls
{
    // 更早的实现逐个遍历却只处理第一个（循环体里 break），于是从 Finder 选中多个
    // 归档拖到程序坞图标上时只有一个会被打开。多窗口下每个文件都有归宿，全部打开。
    for (NSURL *u in urls) {
        if (u.isFileURL && u.path.length) [self openArchive:u.path fromFinder:YES];
    }
}

/// 点按程序坞图标而当前没有可见窗口时，给首页（而不是空工作区或一片空白）。
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)flag
{
    if (!flag) [self showWelcomeWindow];
    return YES;
}

/// 程序坞图标右键菜单。菜单弹出时不一定有 key window，所以所有条目都显式指向
/// 本对象，而不是靠响应链去找 MainViewController。
///
/// 与「文件 › 打开最近使用」用同一份最近列表：右键程序坞图标直接回到刚才那几个
/// 归档，是 macOS 上最省事的一条路径（不用先把窗口切到前台）。
- (NSMenu *)applicationDockMenu:(NSApplication *)sender
{
    NSMenu *m = [[NSMenu alloc] init];
    NSMenuItem *n = [m addItemWithTitle:L(@"新建归档…") action:@selector(dockNewArchive:) keyEquivalent:@""];
    n.target = self;
    NSMenuItem *o = [m addItemWithTitle:L(@"打开归档…") action:@selector(dockOpenArchive:) keyEquivalent:@""];
    o.target = self;

    NSArray<NSString *> *recent = Z7RecentPaths();
    if (recent.count) {
        [m addItem:[NSMenuItem separatorItem]];
        NSUInteger shown = MIN(recent.count, (NSUInteger)5);
        for (NSUInteger i = 0; i < shown; i++) {
            NSString *p = recent[i];
            NSMenuItem *it = [m addItemWithTitle:p.lastPathComponent
                                          action:@selector(dockOpenPath:)
                                   keyEquivalent:@""];
            it.target = self;
            it.representedObject = p;
            it.toolTip = p;
        }
    }
    return m;
}

- (void)dockOpenPath:(NSMenuItem *)item
{
    NSString *p = item.representedObject;
    if (!p.length) return;
    if (![[NSFileManager defaultManager] fileExistsAtPath:p]) {
        Z7ForgetRecentPath(p);      // 顺带清掉失效记录，别让它一直挂在菜单里
        NSBeep();
        return;
    }
    [self openArchive:p];
}


- (void)dockNewArchive:(id)s
{
    [self dockTarget:^(MainViewController *vc) { [vc doCompressPick:nil]; }];
}

- (void)dockOpenArchive:(id)s
{
    [self dockTarget:^(MainViewController *vc) { [vc doOpen:nil]; }];
}

- (void)dockTarget:(void (^)(MainViewController *vc))action
{
    Z7WindowController *wc = [self vacantWindowController] ?: [self newWindowAndShow:YES];
    [wc showWindow:nil];
    [wc.window makeKeyAndOrderFront:nil];
    [self closeWelcomeWindow];
    action(wc.vc);
}

// macOS 13 起，未声明安全状态恢复的应用会被系统提示「未能恢复窗口」。本应用不做
// 窗口状态恢复（关闭即退出），显式声明支持即可消除这条噪音，而不是留一个假的恢复路径。
- (BOOL)applicationSupportsSecureRestorableState:(NSApplication *)app { return YES; }

#pragma mark 菜单栏状态图标

/// 建状态栏图标。窗口不开的时候，菜单栏是唯一常驻的落点——这类工具最自然的
/// 入口就是「把东西丢给它」，所以图标同时接受点击（弹菜单）与拖放（收文件）。
- (void)buildStatusItem
{
    if (self.statusItem) return;
    if (!Z7StatusItemWanted()) return;

    NSStatusItem *item = [[NSStatusBar systemStatusBar]
        statusItemWithLength:NSSquareStatusItemLength];

    // template 让系统按菜单栏底色自动反色。SF Symbols 取不到时降级成文字标题，
    // 宁可显示「7z」也不要一个空白格子。
    NSImage *icon = Symbol(@"archivebox", 15);
    if (icon) {
        icon.template = YES;
        item.button.image = icon;
    } else {
        item.button.title = @"7z";
    }
    item.button.toolTip = L(@"点击打开菜单；把文件或归档拖到这里即可压缩或解压");

    Z7InstallStatusButtonDragging(item, self);

    // 直接挂 menu 而不是在 action 里手工弹出：NSStatusItem 会替我们处理弹出位置、
    // 按下高亮与键盘导航；menuNeedsUpdate: 仍会在每次弹出前刷新「最近使用」。
    item.menu = [self buildStatusItemMenu];
    self.statusItem = item;
}

/// 文件盒：菜单栏第二个常驻图标，点一下弹出暂存面板（ArcZip 文件盒同款）。
/// 拖放直接进面板（Z7FileBox 自己接受拖入），图标本身只管「打开盒子」。
- (void)buildFileBoxIcon
{
    if (self.fileBoxItem) return;
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"Z7FileBoxIconEnabled"] &&
        [NSUserDefaults.standardUserDefaults objectForKey:@"Z7FileBoxIconEnabled"] != nil) return;

    NSStatusItem *item = [[NSStatusBar systemStatusBar]
        statusItemWithLength:NSSquareStatusItemLength];
    NSImage *icon = Symbol(@"tray.full", 15);
    if (icon) {
        icon.template = YES;
        item.button.image = icon;
    } else {
        item.button.title = @"Box";
    }
    item.button.toolTip = L(@"文件盒：拖文件进面板暂存，回头一次性打包");
    item.button.target = self;
    item.button.action = @selector(toggleFileBox:);
    self.fileBoxItem = item;

    __weak AppDelegate *weakSelf = self;
    Z7FileBoxController.shared.onCompress = ^(NSArray<NSURL *> *items) {
        [weakSelf compressFileBoxItems:items];
    };
}

- (void)toggleFileBox:(id)s
{
    [Z7FileBoxController.shared togglePanel];
}

- (void)showVault:(id)s
{
    [Z7PasswordVaultController.sharedController showVaultAndActivate];
}

/// 文件盒「打包…」：弹保存面板，用主程序的压缩任务跑（有进度窗、可停止）。
/// 默认 zip：暂存架的典型去处是分享，zip 兼容性最好。
- (void)compressFileBoxItems:(NSArray<NSURL *> *)items
{
    if (!items.count) return;
    NSSavePanel *sp = [NSSavePanel savePanel];
    sp.allowedFileTypes = @[@"zip"];
    sp.nameFieldStringValue = @"FileBox.zip";
    sp.message = @"把文件盒暂存的文件打包为";
    if ([sp runModal] != NSModalResponseOK) return;

    Z7WindowController *wc = [self vacantWindowController] ?: [self newWindowAndShow:YES];
    [wc showWindow:nil];
    [wc.window makeKeyAndOrderFront:nil];

    Z7Task *t = [[Z7Task alloc] init];
    t.kind = Z7TaskKindCreate;
    t.title = [NSString stringWithFormat:@"正在打包文件盒 → %@",
               sp.URL.lastPathComponent];
    t.archivePath = sp.URL.path;
    NSMutableArray *paths = [NSMutableArray array];
    for (NSURL *u in items) [paths addObject:u.path];
    t.inputPaths = paths;
    Z7CompressionOptions *o = [[Z7CompressionOptions alloc] init];
    o.format = @"zip";
    t.options = o;
    [wc.vc runTask:t after:^(BOOL ok, NSError *error) {
        [NSApp requestUserAttention:NSInformationalRequest];
    }];
}

- (NSMenu *)buildStatusItemMenu
{
    NSMenu *m = [[NSMenu alloc] init];

    NSMenuItem *open = [m addItemWithTitle:L(@"打开归档…")
                                    action:@selector(statusOpenArchive:)
                             keyEquivalent:@""];
    open.target = self;
    NSMenuItem *fresh = [m addItemWithTitle:L(@"新建归档…")
                                     action:@selector(statusNewArchive:)
                              keyEquivalent:@""];
    fresh.target = self;

    // 「最近使用」在这种入口上最有用：窗口没开的时候它就是回到刚才那个归档的捷径。
    // 内容由 menuNeedsUpdate: 在弹出时填，与「文件」菜单共用同一份列表。
    NSMenuItem *recent = [[NSMenuItem alloc] initWithTitle:L(@"打开最近使用")
                                                   action:nil keyEquivalent:@""];
    NSMenu *recentMenu = [[NSMenu alloc] initWithTitle:L(@"打开最近使用")];
    recentMenu.delegate = self;
    recent.submenu = recentMenu;
    [m addItem:recent];

    [m addItem:[NSMenuItem separatorItem]];

    NSMenuItem *box = [m addItemWithTitle:L(@"文件盒…")
                                   action:@selector(toggleFileBox:)
                            keyEquivalent:@""];
    box.target = self;
    NSMenuItem *show = [m addItemWithTitle:L(@"显示主窗口")
                                    action:@selector(statusShowWindow:)
                             keyEquivalent:@""];
    show.target = self;
    NSMenuItem *hide = [m addItemWithTitle:L(@"隐藏菜单栏图标")
                                    action:@selector(statusHideItem:)
                             keyEquivalent:@""];
    hide.target = self;

    [m addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quit = [m addItemWithTitle:L(@"退出 7-Zip")
                                    action:@selector(terminate:)
                             keyEquivalent:@""];
    quit.target = NSApp;   // 菜单栏菜单弹出时焦点不在窗口上，显式指向应用对象

    return m;
}

/// 菜单栏菜单里点的动作都要先把应用拉到前台，否则新窗口会开在当前应用之后，
/// 用户看到的是「点了没反应」。
- (void)statusOpenArchive:(id)s
{
    [NSApp activateIgnoringOtherApps:YES];
    [self dockOpenArchive:s];
}

- (void)statusNewArchive:(id)s
{
    [NSApp activateIgnoringOtherApps:YES];
    [self dockNewArchive:s];
}

- (void)statusShowWindow:(id)s
{
    [NSApp activateIgnoringOtherApps:YES];
    Z7WindowController *wc = [self vacantWindowController];
    if (!wc) { [self showWelcomeWindow]; return; }
    [wc showWindow:nil];
    [wc.window makeKeyAndOrderFront:nil];
}

- (void)statusHideItem:(id)s
{
    [self setStatusItemEnabled:NO];
}

/// 「显示」菜单里的勾选项与状态栏菜单里的「隐藏」共用这一个落点，两处不会各说各话。
- (void)toggleStatusItem:(id)s
{
    [self setStatusItemEnabled:self.statusItem == nil];
}

- (void)setStatusItemEnabled:(BOOL)on
{
    Z7SetStatusItemWanted(on);
    if (on) {
        [self buildStatusItem];
    } else if (self.statusItem) {
        [[NSStatusBar systemStatusBar] removeStatusItem:self.statusItem];
        self.statusItem = nil;
    }
}

/// 拖进菜单栏图标的文件。
///
/// 与拖进窗口、拖到程序坞图标走同一套判断（单个文件当归档打开，目录或多个文件
/// 当压缩输入）——三条入口不该出现三种脾气，所以这里转给主窗口那份实现。
- (void)statusItemReceivedURLs:(NSArray<NSURL *> *)urls
{
    [self dockTarget:^(MainViewController *vc) {
        [vc receiveExternalURLs:urls];
    }];
}

/// 只接管状态栏那一项的状态显示，其余交给默认行为。AppDelegate 会成为菜单项的
/// target（响应链末端），因此这里返回 YES 的范围要克制。
/// 重启自己。
///
/// ⚠️ 走 NSWorkspace（LaunchServices/XPC）而**不是** NSTask 或 fork：本应用有一条
/// 硬约束「归档操作零子进程」，verify_app.sh 会真实统计运行期子进程数，除系统
/// hdiutil 那一个白名单外一个都不许有。NSWorkspace 不产生子进程，因此合规。
- (void)relaunchApp
{
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    // 不加这一条的话，openApplication 只是把已经在运行的自己激活一下，等于没重启。
    cfg.createsNewApplicationInstance = YES;
    __weak AppDelegate *weakSelf = self;
    [[NSWorkspace sharedWorkspace]
        openApplicationAtURL:[[NSBundle mainBundle] bundleURL]
               configuration:cfg
           completionHandler:^(NSRunningApplication *app, NSError *err) {
        (void)app; (void)err;
        // 回调在任意线程上，退出应用必须回主线程。
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf) [NSApp terminate:nil];
        });
    }];
}

- (void)setLanguageFromMenu:(NSMenuItem *)item
{
    static NSArray<NSString *> *langs = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ langs = @[@"", @"zh-Hans", @"en"]; });   // 与菜单 tag 一一对应

    NSInteger idx = item.tag;
    if (idx < 0 || idx >= (NSInteger)langs.count) return;
    NSString *want = langs[(NSUInteger)idx];
    if ([(Z7LanguageOverride() ?: @"") isEqualToString:want]) return;   // 点的就是当前项

    Z7SetLanguageOverride(want);

    // 不能默默什么都不做：语言表在启动时就定好了，本进程内无论怎么改都不会生效。
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = L(@"界面语言已更改");
    a.informativeText = L(@"需要重新启动 7-Zip 后才会生效。");
    [a addButtonWithTitle:L(@"立即重新启动")];
    [a addButtonWithTitle:L(@"稍后")];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    [self relaunchApp];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    if (item.action == @selector(toggleStatusItem:)) {
        item.state = self.statusItem ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (item.action == @selector(toggleQuickInstall:)) {
        item.state = [[NSUserDefaults standardUserDefaults] boolForKey:kZ7QuickInstallKey]
            ? NSControlStateValueOn : NSControlStateValueOff;
    }
    // 语言项靠 tag 认身份，勾选态现算（切换后到重启前，这里读的就是新值，
    // 用户看到的勾会先跳过去，与「已存待生效」的实际状态一致）。
    if (item.action == @selector(setLanguageFromMenu:)) {
        item.state = (item.tag == Z7LanguageMenuTag()) ? NSControlStateValueOn
                                                       : NSControlStateValueOff;
    }
    return YES;
}

#pragma mark 最近使用

/// 菜单弹出时才填内容：最近列表每打开一个归档就变，建菜单时定死会一直显示旧内容。
- (void)menuNeedsUpdate:(NSMenu *)menu
{
    [menu removeAllItems];

    NSArray<NSString *> *recent = Z7RecentPaths();
    if (!recent.count) {
        NSMenuItem *empty = [menu addItemWithTitle:L(@"没有最近使用的归档")
                                           action:nil keyEquivalent:@""];
        empty.enabled = NO;
        return;
    }

    for (NSString *p in recent) {
        NSMenuItem *it = [menu addItemWithTitle:p.lastPathComponent
                                        action:@selector(openRecent:)
                                 keyEquivalent:@""];
        it.target = self;
        it.representedObject = p;
        it.toolTip = p;     // 同名文件靠位置区分，悬停能看到完整路径
    }

    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *clear = [menu addItemWithTitle:L(@"清除菜单")
                                        action:@selector(clearRecent:)
                                 keyEquivalent:@""];
    clear.target = self;
}

- (void)openRecent:(NSMenuItem *)item
{
    NSString *p = item.representedObject;
    if (!p.length) return;

    if (![[NSFileManager defaultManager] fileExistsAtPath:p]) {
        // 归档被移走或删掉时既不要静默失败，也不要留着这条死记录。
        Z7ForgetRecentPath(p);
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"找不到归档";
        a.informativeText = [NSString stringWithFormat:@"「%@」已被移动或删除，已从列表中移除。", p];
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    [self openArchive:p];
}

- (void)clearRecent:(id)s
{
    Z7ClearRecentPaths();
}


#pragma mark 服务

- (void)compressWithSevenZip:(NSPasteboard *)pboard
                    userData:(NSString *)userData
                       error:(NSString **)error
{
    NSArray *urls = [pboard readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (!urls.count) { if (error) *error = @"没有收到文件"; return; }
    [self dockTarget:^(MainViewController *vc) { [vc compressURLs:urls]; }];
}

- (void)extractWithSevenZip:(NSPasteboard *)pboard
                   userData:(NSString *)userData
                      error:(NSString **)error
{
    NSArray *urls = [pboard readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (!urls.count) { if (error) *error = @"没有收到归档"; return; }

    // 「打开完再解压」必须挂在打开完成的回调上：旧实现用 afterDelay:0.4 猜时间，
    // 大归档 0.4 秒还没读完列表，解压就落到一个空窗口上、静默什么也不做。
    Z7WindowController *wc = [self vacantWindowController] ?: [self newWindowAndShow:NO];
    [wc showWindow:nil];
    [wc.window makeKeyAndOrderFront:nil];
    [self closeWelcomeWindow];
    [wc.vc openArchive:[urls[0] path] thenRun:^(BOOL ok) {
        if (ok) [wc.vc doExtract:nil];
    }];
}

@end

#pragma mark - main

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *delegate = [[AppDelegate alloc] init];
        app.delegate = delegate;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];

        // 允许命令行直接投递归档：
        //   7-Zip.app/Contents/MacOS/7-Zip <archive>
        for (int i = 1; i < argc; i++) {
            NSString *a = [NSString stringWithUTF8String:argv[i]];
            if (a.length && ![a hasPrefix:@"-"]) {
                delegate.launchPath = a;
                [delegate performSelector:@selector(openPathOnLaunch:)
                               withObject:a
                               afterDelay:0.4];
                break;
            }
        }

        [app run];
    }
    return 0;
}
