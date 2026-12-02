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

    // 无扩展名的隐藏文件（.DS_Store 之类）落到这里。它们刻意不参与类型推断：
    // 预览成「文本」只会把一串二进制噪声糊到用户脸上。
    return Z7FileKindOther;
}

BOOL Z7FileKindIsInlinePreviewable(Z7FileKind kind)
{
    return kind == Z7FileKindImage || kind == Z7FileKindText;
}
