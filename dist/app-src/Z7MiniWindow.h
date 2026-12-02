// Z7MiniWindow.h — ArcZip Mini 同款的紧凑浮层
//
// 定位：双击归档后弹出的第一层界面。快用快走——浏览、悬停预览、拖出、全解压，
// 都不需要进入完整工作区；需要更多时点右下角的放大按钮移交过去。
//
// 与完整工作区的关系：
//   * 两个窗口共享同一套引擎、类型判定（Z7FileKind）、Flow 决策（Z7Flow）、
//     悬浮预览（Z7HoverPreview）、安装动作（Z7Install）与密码（Z7Keychain）；
//   * 只有「外观与导航」是各写一份的——Mini 是单层列表 + 面包屑，工作区是三视图。
//
// 为什么是独立的窗口控制器而不是主窗口的一个模式：
//   浮层要能钉在最上层、要贴着光标出现、要能比主窗口小得多；这些用
//   `NSWindow.level` 与独立 frame 表达最直接。塞成主窗口的「紧凑模式」会让
//   工具栏、日志抽屉、详情面板这些只属于工作区的东西全部要做条件分支。

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - 底部按钮布局（设置窗口可调）

/// 底部按钮排列变化时广播。Mini 浮层收到后立即重排，无需重开。
FOUNDATION_EXPORT NSString * const Z7MiniFooterDidChangeNotification;

/// 当前底部按钮布局：恰好三个元素，取值 @"close" / @"pin" / @"expand" / @"none"
/// （none = 槽位隐藏）。从 defaults 读取并归一化，永不返回非法组合。
FOUNDATION_EXPORT NSArray<NSString *> *Z7MiniFooterLayout(void);

/// 持久化布局（先归一化再写盘）并广播变化。设置窗口与恢复默认都走这里。
FOUNDATION_EXPORT void Z7MiniFooterSetLayout(NSArray<NSString *> *ids);

/// 任意输入归一成合法三槽布局（供测试断言同一套规则）。
FOUNDATION_EXPORT NSArray<NSString *> *Z7MiniFooterNormalizeLayout(NSArray<NSString *> *ids);

@interface Z7MiniController : NSWindowController

/// 归档路径（只读——打开失败时保持原值以便重试）。
@property (nonatomic, readonly, copy, nullable) NSString *archivePath;

/// 点「放大」时回调：把归档与**当前所在目录**交给完整工作区。
/// 目录必须一起传，否则用户在小窗里进到第三层再放大，会回到根目录重新找。
@property (nonatomic, copy, nullable) void (^onExpand)(NSString *archivePath, NSString *directory);

/// 浮层关闭时回调，让持有者把自己从列表里摘掉（否则会一直留着已关闭的窗口）。
@property (nonatomic, copy, nullable) void (^onClose)(Z7MiniController *mini);

- (instancetype)initWithArchivePath:(NSString *)path;

/// 贴在指针右下弹出（贴边时自动翻转）。
- (void)presentNearPointer;

/// 供测试与「重新载入」使用：同步返回是否已排入打开队列。
- (void)reloadArchive;

@end

NS_ASSUME_NONNULL_END
