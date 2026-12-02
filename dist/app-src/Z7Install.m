// Z7Install.m — 安装应用 / 安装字体（说明见 Z7Install.h）

#import "Z7Install.h"
#import <sys/xattr.h>
#import <errno.h>

Z7InstallOutcome Z7InstallApplication(NSString *extractedAppPath,
                                      BOOL stripQuarantine,
                                      NSString **_Nullable message)
{
    NSString *msg = nil;
    NSFileManager *fm = [NSFileManager defaultManager];

    if (!extractedAppPath.length) {
        if (message) *message = @"缺少应用包路径";
        return Z7InstallOutcomeFailed;
    }
    NSString *name = extractedAppPath.lastPathComponent;
    NSString *dest = [@"/Applications" stringByAppendingPathComponent:name];

    if ([fm fileExistsAtPath:dest]) {
        if (message) *message = [NSString stringWithFormat:
            @"「%@」已经在「应用程序」里，本应用不会覆盖已安装的软件。", name];
        return Z7InstallOutcomeAlreadyExists;
    }

    NSString *staging = [dest stringByAppendingString:@".installing"];
    [fm removeItemAtPath:staging error:NULL];

    NSError *e = nil;
    if (![fm copyItemAtPath:extractedAppPath toPath:staging error:&e]) {
        if (message) *message = [NSString stringWithFormat:
            @"无法写入「应用程序」：%@\n可以把应用拖到「应用程序」，或联系管理员处理权限。",
            e.localizedDescription ?: @"未知错误"];
        return Z7InstallOutcomeFailed;
    }
    if (![fm moveItemAtPath:staging toPath:dest error:&e]) {
        [fm removeItemAtPath:staging error:NULL];
        if (message) *message = [NSString stringWithFormat:@"安装失败：%@",
                                 e.localizedDescription ?: @"无法改名到目标位置"];
        return Z7InstallOutcomeFailed;
    }

    if (stripQuarantine) {
        // 只处理包根这一处：下载来的 .app 隔离属性就打在包根上，逐文件递归
        // 既慢又可能误伤包内本来就带签名的资源。
        const char *p = dest.fileSystemRepresentation;
        if (p && removexattr(p, "com.apple.quarantine", 0) != 0 && errno != ENOATTR) {
            msg = [NSString stringWithFormat:
                   @"已安装，但移除隔离属性失败（errno %d），首次打开可能仍需确认。", errno];
        }
    }
    if (message) *message = msg;
    return Z7InstallOutcomeOK;
}

Z7InstallOutcome Z7InstallFont(NSString *extractedFontPath, NSString **_Nullable message)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    if (!extractedFontPath.length) {
        if (message) *message = @"缺少字体文件路径";
        return Z7InstallOutcomeFailed;
    }

    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Fonts"];
    NSError *e = nil;
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&e]) {
        if (message) *message = [NSString stringWithFormat:@"无法创建字体目录：%@",
                                 e.localizedDescription ?: @"未知错误"];
        return Z7InstallOutcomeFailed;
    }

    NSString *dest = [dir stringByAppendingPathComponent:extractedFontPath.lastPathComponent];
    if ([fm fileExistsAtPath:dest]) [fm removeItemAtPath:dest error:NULL];
    if (![fm copyItemAtPath:extractedFontPath toPath:dest error:&e]) {
        if (message) *message = [NSString stringWithFormat:@"安装字体失败：%@",
                                 e.localizedDescription ?: @"无法复制字体文件"];
        return Z7InstallOutcomeFailed;
    }
    if (message) *message = [NSString stringWithFormat:@"已安装字体 %@",
                             extractedFontPath.lastPathComponent];
    return Z7InstallOutcomeOK;
}
