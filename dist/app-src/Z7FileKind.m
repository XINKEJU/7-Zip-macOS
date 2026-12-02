#import "Z7FileKind.h"

/// 扩展名集合只建一次。用 NSSet 而不是一串 if：这里是「判定」而不是「解析」，
/// 集合查表是 O(1)，十万条目逐行悬停时这点差异会被放大。
static NSSet<NSString *> *Z7SetOf(NSArray<NSString *> *items)
{
    return [NSSet setWithArray:items];
}

static NSSet<NSString *> *Z7ImageExtensions(void)
{
    static NSSet<NSString *> *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = Z7SetOf(@[@"png", @"jpg", @"jpeg", @"gif", @"bmp", @"tif", @"tiff",
                      @"heic", @"heif", @"webp", @"icns"]);
    });
    return s;
}

static NSSet<NSString *> *Z7DocumentExtensions(void)
{
    static NSSet<NSString *> *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = Z7SetOf(@[@"pdf", @"doc", @"docx", @"xls", @"xlsx", @"ppt", @"pptx",
                      @"rtf", @"rtfd", @"pages", @"numbers", @"key", @"epub"]);
    });
    return s;
}

static NSSet<NSString *> *Z7TextExtensions(void)
{
    static NSSet<NSString *> *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = Z7SetOf(@[@"txt", @"md", @"markdown", @"json", @"xml", @"yaml", @"yml",
                      @"csv", @"tsv", @"log", @"ini", @"conf", @"cfg", @"toml",
                      @"sh", @"bash", @"zsh", @"py", @"rb", @"js", @"mjs", @"ts",
                      @"tsx", @"jsx", @"css", @"scss", @"less", @"html", @"htm",
                      @"svg", @"h", @"c", @"cc", @"cpp", @"hpp", @"m", @"mm",
                      @"swift", @"java", @"kt", @"go", @"rs", @"php", @"sql",
                      @"pl", @"lua", @"r", @"tex", @"patch", @"diff"]);
    });
    return s;
}

static NSSet<NSString *> *Z7FontExtensions(void)
{
    static NSSet<NSString *> *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = Z7SetOf(@[@"ttf", @"otf", @"ttc", @"dfont"]);
    });
    return s;
}

static NSSet<NSString *> *Z7AudioExtensions(void);
static NSSet<NSString *> *Z7VideoExtensions(void);
static NSSet<NSString *> *Z7ArchiveExtensions(void);

Z7FileKind Z7FileKindForName(NSString *_Nullable name)
{
    if (name.length == 0) return Z7FileKindOther;

    // 取最后一段：调用方可能传 arc 内完整路径（src/docs/a.md）。
    NSString *base = [name lastPathComponent];
    if (base.length == 0) base = name;

    NSString *ext = base.pathExtension.lowercaseString;

    // .app 是目录，扩展名同样能判，但必须**先**判——否则它会被归到 Other，
    // Flow 就永远给不出「安装应用」这个主动作。
    if ([ext isEqualToString:@"app"]) return Z7FileKindApplication;

    if ([Z7FontExtensions() containsObject:ext]) return Z7FileKindFont;
    if ([Z7ImageExtensions() containsObject:ext]) return Z7FileKindImage;
    if ([Z7DocumentExtensions() containsObject:ext]) return Z7FileKindDocument;
    if ([Z7TextExtensions() containsObject:ext]) return Z7FileKindText;
    if ([Z7VideoExtensions() containsObject:ext]) return Z7FileKindVideo;
    if ([Z7AudioExtensions() containsObject:ext]) return Z7FileKindAudio;
    if (Z7FileKindIsArchiveName(name)) return Z7FileKindArchive;

    // 无扩展名的隐藏文件（.DS_Store 之类）落到这里。它们刻意不参与类型推断：
    // 预览成「文本」只会把一串二进制噪声糊到用户脸上。
    return Z7FileKindOther;
}

BOOL Z7FileKindIsInlinePreviewable(Z7FileKind kind)
{
    return kind == Z7FileKindImage || kind == Z7FileKindText;
}

BOOL Z7FileKindIsMediaPreviewable(Z7FileKind kind)
{
    return kind == Z7FileKindAudio || kind == Z7FileKindVideo;
}

static NSSet<NSString *> *Z7ArchiveExtensions(void)
{
    static NSSet<NSString *> *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 引擎（含树外补格式）可读的包装扩展名。dmg 也在内：上游 7-Zip 自带
        // HFS/DMG 读取器，`7zz l` 实测能直接列出 DMGTEST 里的条目——挂载那条
        // hdiutil 通路根本不需要。tar.* 组合扩展名（tgz/txz/…）一并收录。
        s = Z7SetOf(@[@"zip", @"7z", @"rar", @"tar", @"gz", @"tgz", @"bz2", @"tbz",
                      @"tbz2", @"xz", @"txz", @"zst", @"tzst", @"lz4", @"br", @"lz",
                      @"lzip", @"wim", @"cab", @"jar", @"cpio", @"iso", @"dmg",
                      @"arj", @"lzh"]);
    });
    return s;
}

BOOL Z7FileKindIsArchiveName(NSString *_Nullable name)
{
    if (name.length == 0) return NO;
    NSString *base = name.lastPathComponent.length ? name.lastPathComponent : name;
    NSString *ext = base.pathExtension.lowercaseString;
    if (!ext.length) return NO;
    // tar.gz / tar.bz2 这类双重扩展名：pathExtension 只给最后一段，gz 本身在
    // 表里，能对上；.tar 单独也在表里。
    return [Z7ArchiveExtensions() containsObject:ext];
}

BOOL Z7FileKindIsSplitVolumeName(NSString *_Nullable name)
{
    if (name.length == 0) return NO;
    NSString *base = name.lastPathComponent.length ? name.lastPathComponent : name;
    NSString *ext = base.pathExtension.lowercaseString;

    // .partN.rar（多卷 RAR 的第一卷是 part1，单卷就是普通 .rar）
    {
        static NSRegularExpression *re;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            re = [NSRegularExpression regularExpressionWithPattern:@"\\.part\\d+\\.rar$"
                                                           options:NSRegularExpressionCaseInsensitive
                                                             error:NULL];
        });
        if ([re firstMatchInString:base options:0 range:NSMakeRange(0, base.length)])
            return YES;
    }

    // .zNN / .rNN（WinRAR 分卷的后续段；.z01 是第一段的前置段）
    if ([ext hasPrefix:@"z"] || [ext hasPrefix:@"r"]) {
        NSString *digits = [ext substringFromIndex:1];
        if (digits.length == 2 &&
            [digits rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]]
                .location == NSNotFound) {
            return YES;
        }
    }

    // .001 ~ .999（7z / zip 分卷的最后一段是序号）
    if (ext.length == 3 &&
        [ext rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]]
            .location == NSNotFound) {
        return YES;
    }
    return NO;
}

BOOL Z7FileKindSupportsWriteback(NSString *_Nullable name)
{
    if (name.length == 0) return NO;
    NSString *base = name.lastPathComponent.length ? name.lastPathComponent : name;
    if (Z7FileKindIsSplitVolumeName(base)) return NO;
    NSString *ext = base.pathExtension.lowercaseString;
    // 条目语义 + 就地更新能力，二者缺一不可（理由见头文件注释）。
    // 组合扩展名（tgz / txz / tzst / tbz2 …）的外层是单流压缩，同样拒绝：
    // pathExtension 取最后一段，gz/xz/zst/bz2 不在支持表里，天然命中 NO。
    static NSSet<NSString *> *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = Z7SetOf(@[@"7z", @"zip", @"tar", @"wim"]);
    });
    return [s containsObject:ext];
}

static NSSet<NSString *> *Z7AudioExtensions(void)
{
    static NSSet<NSString *> *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = Z7SetOf(@[@"mp3", @"wav", @"flac", @"aac", @"m4a", @"ogg", @"opus",
                      @"ape", @"wv", @"wma", @"aiff", @"aif", @"mid", @"midi"]);
    });
    return s;
}

static NSSet<NSString *> *Z7VideoExtensions(void)
{
    static NSSet<NSString *> *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = Z7SetOf(@[@"mp4", @"mov", @"m4v", @"mkv", @"webm", @"avi", @"wmv",
                      @"flv", @"mpg", @"mpeg", @"ts", @"3gp"]);
    });
    return s;
}
