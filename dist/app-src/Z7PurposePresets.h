// Z7PurposePresets.h
//
// 「用途预设」：用五个用户能自己说出口的目标，替代一串格式与开关。
//
// 之所以要有这一层：格式下拉里写着 zip / 7z / tar.gz，普通用户并不知道该选哪个；
// 而「发给 Windows 同事」是一句人话，它同时决定了格式（zip）、编码、清理策略
// （.DS_Store / __MACOSX / ._*）以及文件名体检。
//
// 文件名体检是本模块里唯一有实际风险的部分：不合法的名字在 Windows 上会变成
// 乱码、被截断、或直接拒绝解压，而发件人当场看不到任何异常。所以规则要写死、
// 要能逐条测，并且只给建议、绝不擅自改名。

#import <Foundation/Foundation.h>
#import "SevenZipEngineObjC.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, Z7PurposePreset) {
    Z7PurposePresetMacToMac = 0,
    Z7PurposePresetWindows,
    Z7PurposePresetLinuxServer,
    Z7PurposePresetGeneralShare,
    Z7PurposePresetArchiveBackup,
    Z7PurposePresetCustom,
};

FOUNDATION_EXPORT NSString *Z7PurposePresetTitle(Z7PurposePreset preset);
FOUNDATION_EXPORT NSString *Z7PurposePresetDetail(Z7PurposePreset preset);

/// 把预设写进选项对象。只改该预设负责的字段，密码、分卷、线程一律不碰——
/// 那些是用户当次会话的临时决定，不该被一个「用途」覆盖掉。
FOUNDATION_EXPORT void Z7PurposePresetApply(Z7PurposePreset preset,
                                            Z7CompressionOptions *options);

#pragma mark - Windows 文件名体检

typedef NS_OPTIONS(NSUInteger, Z7WindowsNameProblem) {
    Z7WindowsNameProblemNone = 0,
    Z7WindowsNameProblemEmpty              = 1 << 0,
    Z7WindowsNameProblemIllegalCharacter   = 1 << 1,   // < > : " / \ | ? *
    Z7WindowsNameProblemControlCharacter   = 1 << 2,
    Z7WindowsNameProblemReservedName       = 1 << 3,   // CON / PRN / AUX / NUL / COM1-9 / LPT1-9
    Z7WindowsNameProblemTrailingDotOrSpace = 1 << 4,
    Z7WindowsNameProblemTooLong            = 1 << 5,   // 超过 255 个 UTF-16 码元
};

FOUNDATION_EXPORT Z7WindowsNameProblem Z7WindowsNameProblems(NSString *name);

/// 给出一个能通过体检的建议名（不改磁盘上的任何东西）。
FOUNDATION_EXPORT NSString *Z7WindowsNameSuggestion(NSString *name);

/// 体检结果，每条形如「原文件名：原因」。最多保留 50 条，避免一次选中十万文件时
/// 把整棵目录的名单塞进弹窗。
FOUNDATION_EXPORT NSArray<NSString *> *Z7WindowsScanURLs(NSArray<NSURL *> *urls,
                                                         NSUInteger limit,
                                                         BOOL *_Nullable truncated);

NS_ASSUME_NONNULL_END
