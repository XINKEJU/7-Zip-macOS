#import "Z7PurposePresets.h"

#define Z7L(key) NSLocalizedString(key, nil)

NSString *Z7PurposePresetTitle(Z7PurposePreset preset)
{
    switch (preset) {
        case Z7PurposePresetMacToMac:      return Z7L(@"Mac 之间");
        case Z7PurposePresetWindows:       return Z7L(@"Windows 用户");
        case Z7PurposePresetLinuxServer:   return Z7L(@"Linux / 服务器");
        case Z7PurposePresetGeneralShare:  return Z7L(@"通用分享");
        case Z7PurposePresetArchiveBackup: return Z7L(@"存档备份");
        case Z7PurposePresetCustom:        return Z7L(@"自定义");
    }
    return @"";
}

NSString *Z7PurposePresetDetail(Z7PurposePreset preset)
{
    switch (preset) {
        case Z7PurposePresetMacToMac:
            return Z7L(@"保留扩展属性与资源派生文件，Mac 之间互传最完整");
        case Z7PurposePresetWindows:
            return Z7L(@"清理 .DS_Store / __MACOSX / ._*，并检查 Windows 不接受的文件名");
        case Z7PurposePresetLinuxServer:
            return Z7L(@"保留权限位与符号链接，tar.gz 在服务器上可直接解开");
        case Z7PurposePresetGeneralShare:
            return Z7L(@"zip 加清理 Mac 垃圾文件，兼容性优先");
        case Z7PurposePresetArchiveBackup:
            return Z7L(@"7z 最高压缩、固实归档、保留全部元信息");
        case Z7PurposePresetCustom:
            return Z7L(@"手动调整的参数组合");
    }
    return @"";
}

void Z7PurposePresetApply(Z7PurposePreset preset, Z7CompressionOptions *o)
{
    if (!o) return;

    switch (preset) {
        case Z7PurposePresetMacToMac:
            o.format = @"7z";
            o.level = 5;
            o.method = @"";
            o.hasSolid = YES;
            o.solid = YES;
            o.excludeMacJunk = NO;
            break;

        case Z7PurposePresetWindows:
            // zip + Deflate：Windows 自带解压即可打开，不需要任何第三方工具。
            // 7z 虽然压得更小，但收件人双击打不开时是不会去装软件的。
            o.format = @"zip";
            o.level = 5;
            o.method = @"Deflate";
            o.hasSolid = NO;
            o.solid = NO;
            o.excludeMacJunk = YES;
            break;

        case Z7PurposePresetLinuxServer:
            o.format = @"tar.gz";
            o.level = 5;
            o.method = @"";
            o.hasSolid = NO;
            o.solid = NO;
            o.excludeMacJunk = YES;
            break;

        case Z7PurposePresetGeneralShare:
            o.format = @"zip";
            o.level = 5;
            o.method = @"Deflate";
            o.hasSolid = NO;
            o.solid = NO;
            o.excludeMacJunk = YES;
            break;

        case Z7PurposePresetArchiveBackup:
            o.format = @"7z";
            o.level = 9;
            o.method = @"";
            o.hasSolid = YES;
            o.solid = YES;
            o.excludeMacJunk = NO;
            break;

        case Z7PurposePresetCustom:
            // 「自定义」是一个状态，不是一套参数：选中它不应该改动任何东西。
            break;
    }
}

#pragma mark - Windows 文件名体检

static BOOL Z7IsReservedWindowsStem(NSString *stem)
{
    NSString *u = stem.uppercaseString;
    static NSSet<NSString *> *fixed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fixed = [NSSet setWithArray:@[@"CON", @"PRN", @"AUX", @"NUL"]];
    });
    if ([fixed containsObject:u]) return YES;

    // COM1-9 / LPT1-9：Windows 连扩展名一起忽略（CON.txt 同样非法）。
    if (u.length == 4 &&
        ([u hasPrefix:@"COM"] || [u hasPrefix:@"LPT"])) {
        unichar c = [u characterAtIndex:3];
        if (c >= '1' && c <= '9') return YES;
    }
    return NO;
}

Z7WindowsNameProblem Z7WindowsNameProblems(NSString *name)
{
    if (name.length == 0) return Z7WindowsNameProblemEmpty;

    NSUInteger problems = 0;

    static NSCharacterSet *illegal;
    static NSCharacterSet *control;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        illegal = [NSCharacterSet characterSetWithCharactersInString:@"<>:\"/\\|?*"];
        control = [NSCharacterSet controlCharacterSet];
    });

    if ([name rangeOfCharacterFromSet:illegal].location != NSNotFound)
        problems |= Z7WindowsNameProblemIllegalCharacter;

    // 控制字符单独算一类：它既可能是误粘贴，也可能是刻意构造（文件名里的换行会
    // 让终端与日志显示错位），与「用户敲了个冒号」不是同一件事。
    if ([name rangeOfCharacterFromSet:control].location != NSNotFound)
        problems |= Z7WindowsNameProblemControlCharacter;

    if (name.length > 255) problems |= Z7WindowsNameProblemTooLong;

    unichar last = [name characterAtIndex:name.length - 1];
    if (last == '.' || last == ' ') problems |= Z7WindowsNameProblemTrailingDotOrSpace;

    NSString *stem = name;
    NSRange dot = [name rangeOfString:@"."];
    if (dot.location != NSNotFound) stem = [name substringToIndex:dot.location];
    if (Z7IsReservedWindowsStem(stem)) problems |= Z7WindowsNameProblemReservedName;

    return (Z7WindowsNameProblem)problems;
}

NSString *Z7WindowsNameSuggestion(NSString *name)
{
    if (name.length == 0) return @"untitled";

    NSMutableString *s = [name mutableCopy];
    static NSCharacterSet *illegal;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        illegal = [NSCharacterSet characterSetWithCharactersInString:@"<>:\"/\\|?*"];
    });

    // 逐字符替换：非法字符与控制字符都变成下划线。不用
    // stringByReplacingOccurrencesOfString: 逐个字符扫，是因为控制字符有 30 多个，
    // 一次性按字符集处理既短又不漏。
    for (NSInteger i = (NSInteger)s.length - 1; i >= 0; i--) {
        unichar c = [s characterAtIndex:(NSUInteger)i];
        if ([illegal characterIsMember:c] || [[NSCharacterSet controlCharacterSet] characterIsMember:c]) {
            [s replaceCharactersInRange:NSMakeRange((NSUInteger)i, 1) withString:@"_"];
        }
    }

    // Windows 会静默丢掉结尾的点和空格：a.txt. 与 a.txt 是同一个名字，
    // 于是同名冲突发生在收件人那一侧，发件人却以为两个文件都在。
    while (s.length > 0) {
        unichar c = [s characterAtIndex:s.length - 1];
        if (c == '.' || c == ' ') [s deleteCharactersInRange:NSMakeRange(s.length - 1, 1)];
        else break;
    }

    if (s.length == 0) return @"untitled";
    if (s.length > 255) s = [[s substringToIndex:255] mutableCopy];

    NSString *stem = s;
    NSRange dot = [s rangeOfString:@"."];
    if (dot.location != NSNotFound) stem = [s substringToIndex:dot.location];
    if (Z7IsReservedWindowsStem(stem)) s = [[@"_" stringByAppendingString:s] mutableCopy];

    return s;
}

static NSString *Z7WindowsProblemText(Z7WindowsNameProblem p)
{
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (p & Z7WindowsNameProblemEmpty)              [parts addObject:@"文件名为空"];
    if (p & Z7WindowsNameProblemIllegalCharacter)   [parts addObject:@"含 Windows 不允许的字符 < > : \" / \\ | ? *"];
    if (p & Z7WindowsNameProblemControlCharacter)   [parts addObject:@"含不可见控制字符"];
    if (p & Z7WindowsNameProblemReservedName)       [parts addObject:@"是 Windows 保留设备名（CON / PRN / AUX / NUL / COM1-9 / LPT1-9）"];
    if (p & Z7WindowsNameProblemTrailingDotOrSpace) [parts addObject:@"以点或空格结尾（Windows 会静默去掉）"];
    if (p & Z7WindowsNameProblemTooLong)            [parts addObject:@"文件名超过 255 个字符"];
    return [parts componentsJoinedByString:@"；"];
}

NSArray<NSString *> *Z7WindowsScanURLs(NSArray<NSURL *> *urls, NSUInteger limit,
                                       BOOL *_Nullable truncated)
{
    NSMutableArray<NSString *> *issues = [NSMutableArray array];
    if (truncated) *truncated = NO;
    if (urls.count == 0 || limit == 0) return issues;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSUInteger seen = 0;
    __block BOOL cut = NO;
    const NSUInteger issueCap = 50;

    void (^check)(NSString *) = ^(NSString *name) {
        Z7WindowsNameProblem p = Z7WindowsNameProblems(name);
        if (p == Z7WindowsNameProblemNone) return;
        if (issues.count >= issueCap) { cut = YES; return; }
        NSString *line = [NSString stringWithFormat:@"%@：%@\n  建议改为：%@",
                          name, Z7WindowsProblemText(p), Z7WindowsNameSuggestion(name)];
        [issues addObject:line];
    };

    for (NSURL *u in urls) {
        if (++seen > limit) { cut = YES; break; }
        check(u.lastPathComponent);

        BOOL isDir = NO;
        if (![fm fileExistsAtPath:u.path isDirectory:&isDir] || !isDir) continue;

        NSDirectoryEnumerator<NSURL *> *en =
            [fm enumeratorAtURL:u
     includingPropertiesForKeys:nil
                        options:0
                   errorHandler:^BOOL(NSURL *url, NSError *error) { return YES; }];
        for (NSURL *child in en) {
            if (++seen > limit) { cut = YES; break; }
            check(child.lastPathComponent);
            if (issues.count >= issueCap) { cut = YES; break; }
        }
        if (cut) break;
    }

    if (truncated) *truncated = cut;
    return issues;
}
