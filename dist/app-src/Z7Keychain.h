// Z7Keychain.h — 归档密码的钥匙串存取
//
// 为什么从 main.m 里搬出来：Mini 浮层与完整工作区是两套界面，但「同一个归档
// 只该问一次密码」是全局约定。若两处各写一份查询，服务名/账户名的规范化稍有
// 差异（`stringByStandardizingPath` 少一次）就会各自记住一份密码，表现为
// 「在小窗里记住了，放大到工作区又要输一遍」。
//
// 只做「取 / 存 / 删」三件事，不碰界面，便于单测与复用。

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 取回该归档记住的密码；没有、读取失败或为空都返回 nil。
FOUNDATION_EXPORT NSString *_Nullable Z7KeychainLoadPassword(NSString *archivePath);

/// 记住该归档的密码（同一条目先删后加，避免 errSecDuplicateItem）。
FOUNDATION_EXPORT BOOL Z7KeychainStorePassword(NSString *archivePath, NSString *password);

/// 忘掉该归档的密码（用户取消勾选，或记住的密码被证实无效时）。
FOUNDATION_EXPORT void Z7KeychainForgetPassword(NSString *archivePath);

/// 服务名（`org.7-zip.macos`）。暴露出来只为一件事：objc_test 要能验证
/// 「存进去的条目确实挂在这个服务名下」，否则换服务名时会静默丢掉旧密码。
FOUNDATION_EXPORT NSString *Z7KeychainServiceName(void);

/// 列出所有记住过密码的归档路径（账户名），排序返回。密码本窗口的数据源。
/// 只列**账户名**不取密码——取每条密码走 Z7KeychainLoadPassword，按需单独走。
FOUNDATION_EXPORT NSArray<NSString *> *Z7KeychainAllAccounts(void);

NS_ASSUME_NONNULL_END
