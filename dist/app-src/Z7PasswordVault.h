// Z7PasswordVault.h — 密码本：集中管理记住的归档密码（ArcZip「密码本」同款）
//
// 界面只列**归档路径**。取回密码（拷贝到剪贴板）默认要过 Touch ID；
// 没有 Touch ID 的机器降级为直接可用（登录钥匙串本身就是账户边界）。
// 鉴权做成可注入的 block：门禁测试注入自动通过，才能测「拷贝逻辑」本身。

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface Z7PasswordVaultController : NSWindowController

+ (instancetype)sharedController;
- (void)showVaultAndActivate;

/// 鉴权闸（Touch ID）。reason 给用户看；done(YES) = 放行。
/// 默认实现用 LocalAuthentication 的生物识别；无生物识别时直接放行。
@property (nonatomic, copy) void (^authGate)(NSString *reason, void (^done)(BOOL ok));

/// 取回选中行的密码并拷贝（走 authGate）。row 越界时安静返回——测试用它
/// 验证「无选中不触发鉴权」。
- (void)copyPasswordForRow:(NSInteger)row;

@end

NS_ASSUME_NONNULL_END
