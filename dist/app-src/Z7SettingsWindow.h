// Z7SettingsWindow.h — 设置窗口
//
// 正版 ArcZip 的右上齿轮打开的是**设置页**；此前我们用「新建/打开/最近/关于」
// 菜单顶替（对齐说明里标注过的刻意变体）。本模块补上真设置窗口。
//
// 首批设置项（都接真实行为，不做摆设）：
//   * 悬浮预览开关 —— 关掉后指针悬停不再弹浮窗（main.m 的悬停调度点会先查它）；
//   * Mini 浮层底部按钮的排列与显隐 —— 对齐说明里「可交换控制按钮布局」一项，
//     三个槽位各选一个动作或「隐藏」，重复选择自动互换。
//
// 布局数据本身放在 Z7MiniWindow（它拥有底部按钮），这里只负责界面与持久化入口。

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

/// 单例窗口控制器：应用里只需要一个设置窗口。
@interface Z7SettingsController : NSWindowController

+ (instancetype)sharedController;

/// 显示并前置（已在屏幕上时只前置，不重置内容）。
- (void)showSettingsAndActivate;

@end

NS_ASSUME_NONNULL_END
