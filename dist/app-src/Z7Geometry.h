// Z7Geometry.h
//
// 贴边定位的纯几何计算。
//
// 悬浮预览浮窗与「从访达打开时就近弹出」的窗口，都要求「贴着某个屏幕坐标、且
// 永远不越出可视区」。这类翻转/夹取逻辑最容易写成一段散落在事件处理里的算术，
// 一旦屏幕边缘或外接屏坐标系有差异就出界，而且没有窗口就复现不了。
// 抽成纯函数后可以直接在测试里枚举四角、双屏负坐标等情形。

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// 把 size 大小的矩形贴到 anchor 的右下方（右移 dx、下移 dy），
/// 右侧放不下翻到左侧、下方放不下翻到上方，最后整体夹进 screen。
///
/// anchor 与返回值都用**屏幕坐标**（原点在左下，与 AppKit 的 NSPoint 一致）。
/// 返回值取整：半像素定位在 retina 上会让 1px 描边糊成两像素。
FOUNDATION_EXPORT NSRect Z7RectAnchoredNearPoint(NSSize size, NSPoint anchor,
                                                 NSRect screen,
                                                 CGFloat dx, CGFloat dy);

/// 悬浮预览浮窗的位置：光标右下 16pt。
FOUNDATION_EXPORT NSRect Z7HoverPanelFrame(NSSize size, NSPoint cursor, NSRect screen);

/// 窗口「就近弹出」的位置：指针右下 12pt（窗口顶边略低于指针，避免盖住
/// 刚双击的图标）。
FOUNDATION_EXPORT NSRect Z7WindowFrameNearPoint(NSSize size, NSPoint cursor, NSRect screen);

NS_ASSUME_NONNULL_END
