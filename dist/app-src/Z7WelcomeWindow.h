// Z7WelcomeWindow.h — 首页（未打开任何归档时的窗口）
//
// 规格来源：正版 ArcZip 1.2.8 的空状态首页，`screencapture -l` 截图实测——
//   窗口 561×391、无标题栏（红绿灯浮在渐变上）、粉→白→紫的柔和渐变底、
//   顶部居中「图标 + 字标」、右上齿轮圆钮、居中大标题「拖入文件以创建压缩包」、
//   底部两枚胶囊（白「打开压缩包」+ 紫「+ 创建压缩包」），整窗接受拖放。
// 数值全部取自截图（/tmp/arczip_home.png，2x），不是目测。
//
// 为什么是独立窗口而不是工作区里的一块视图：工作区窗口带 NSToolbar、frame
// 自动保存、纯 frame 排版（layoutContentFrames），把首页塞进去意味着两套布局
// 在同一个窗口里互相打架。分开之后两边都是自己最简单的形态。

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

/// 首页内容视图：渐变底 + 品牌行 + 标题 + 两枚胶囊 + 整窗拖放。
@interface Z7WelcomeView : NSView

@property (nonatomic, copy, nullable) void (^onOpen)(void);
@property (nonatomic, copy, nullable) void (^onCreate)(void);
/// 拖入文件。分流语义（单个文件 = 打开归档，其余 = 新建）由持有者决定，
/// 这里只负责把 URL 交出去。
@property (nonatomic, copy, nullable) void (^onDropURLs)(NSArray<NSURL *> *urls);
/// 齿轮被点。菜单内容由持有者构建（最近打开 + 关于），本视图不知道业务。
@property (nonatomic, copy, nullable) void (^onSettings)(NSView *anchorView);

/// 测试与对齐自查用：大标题的完整文字。
- (NSString *)headlineText;

@end

/// 首页窗口控制器：561×391、无标题栏、固定尺寸（正版首页不可拖拽缩放）。
@interface Z7WelcomeController : NSWindowController <NSWindowDelegate>

@property (nonatomic, readonly) Z7WelcomeView *welcomeView;

@property (nonatomic, copy, nullable) void (^onOpen)(void);
@property (nonatomic, copy, nullable) void (^onCreate)(void);
@property (nonatomic, copy, nullable) void (^onDropURLs)(NSArray<NSURL *> *urls);
/// 返回齿轮要弹的菜单（fallback）；返回 nil 则齿轮点了没反应。
/// 设置了 onGear 时优先走 onGear（正版行为：齿轮直接打开设置窗口）。
@property (nonatomic, copy, nullable) NSMenu *(^settingsMenu)(void);
/// 齿轮被点（优先于 settingsMenu）。
@property (nonatomic, copy, nullable) void (^onGear)(NSView *anchorView);
/// 窗口被用户关闭时回调（程序化 orderOut 不触发）。持有者据此决定
/// 「首页 + 其他窗口都没了」时是否退出应用。
@property (nonatomic, copy, nullable) void (^onWindowClose)(void);

- (instancetype)init;

@end

NS_ASSUME_NONNULL_END
