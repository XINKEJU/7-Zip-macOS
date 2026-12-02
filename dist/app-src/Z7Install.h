// Z7Install.h — 「安装应用 / 安装字体」的文件操作
//
// 为什么单独成文件：Mini 浮层与完整工作区都会提供「安装应用」「安装字体」，
// 两处若各写一份，最先分叉的一定是**隔离属性**的处理（一处忘了 removexattr，
// 或者一处开始递归、把包内资源也改了）。这属于安全语义，不能有两份实现。
//
// 本文件只做文件操作，不弹任何对话框：调用方决定怎么问用户、怎么报错。
// 这样同一段逻辑既能被两个界面复用，也能被 objc_test 直接断言。

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, Z7InstallOutcome) {
    Z7InstallOutcomeOK = 0,
    Z7InstallOutcomeAlreadyExists,   // 目标位置已有同名项，未覆盖
    Z7InstallOutcomeFailed,
};

/// 把已解出的 .app 装进「应用程序」。
///
/// 先拷到同盘的 `<目标>.installing` 再原子改名：中途失败不会在「应用程序」里
/// 留下半个打不开的 .app（那种残骸既不能运行、也不会被图标视图当成应用）。
///
/// stripQuarantine 只对**包根**移除 `com.apple.quarantine`：不改签名、不递归、
/// 不绕过公证；失败只写进 message，不视为安装失败。
FOUNDATION_EXPORT Z7InstallOutcome Z7InstallApplication(NSString *extractedAppPath,
                                                         BOOL stripQuarantine,
                                                         NSString *_Nullable *_Nullable message);

/// 把已解出的字体文件装进 `~/Library/Fonts`（用户级目录，不需要管理员权限）。
/// 同名视为更新：用户主动点「安装字体」时，覆盖旧版本正是他要的结果。
FOUNDATION_EXPORT Z7InstallOutcome Z7InstallFont(NSString *extractedFontPath,
                                                 NSString *_Nullable *_Nullable message);

NS_ASSUME_NONNULL_END
