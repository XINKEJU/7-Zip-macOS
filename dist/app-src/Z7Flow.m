#import "Z7Flow.h"
#import "Z7FileKind.h"

// 与 main.m 里的 L() 同义：键就是中文原文，英文表里登记译文。
#define Z7L(key) NSLocalizedString(key, nil)

@implementation Z7FlowItem

+ (instancetype)itemWithName:(NSString *)name
                        path:(NSString *)path
                       index:(uint32_t)index
                 isDirectory:(BOOL)isDirectory
{
    Z7FlowItem *it = [[Z7FlowItem alloc] init];
    it.name = name ?: @"";
    it.path = path ?: @"";
    it.index = index;
    it.isDirectory = isDirectory;
    return it;
}

@end

Z7FlowActionKind Z7FlowDecide(NSArray<Z7FlowItem *> *items)
{
    if (items.count == 0) return Z7FlowActionNone;
    if (items.count > 1) return Z7FlowActionExtractAll;

    Z7FlowItem *it = items.firstObject;
    if (!it) return Z7FlowActionNone;

    const Z7FileKind kind = Z7FileKindForName(it.name);

    // .app / 字体在归档里通常也是目录或文件，必须**先于** isDirectory 判断，
    // 否则 .app 会被当成普通目录，主动作退化成「解压」。
    if (kind == Z7FileKindApplication) return Z7FlowActionInstallApp;
    if (kind == Z7FileKindFont)        return Z7FlowActionInstallFont;

    if (it.isDirectory) return Z7FlowActionExtract;

    switch (kind) {
        case Z7FileKindImage:
        case Z7FileKindText:
        case Z7FileKindDocument:
            return Z7FlowActionOpenWithDefaultApp;
        default:
            return Z7FlowActionExtract;
    }
}

NSString *Z7FlowActionTitle(Z7FlowActionKind kind)
{
    switch (kind) {
        case Z7FlowActionInstallApp:         return Z7L(@"安装应用");
        case Z7FlowActionInstallFont:        return Z7L(@"安装字体");
        case Z7FlowActionOpenWithDefaultApp: return Z7L(@"用默认应用打开");
        case Z7FlowActionExtract:            return Z7L(@"解压所选");
        case Z7FlowActionExtractAll:         return Z7L(@"全部解压");
        case Z7FlowActionNone:               break;
    }
    return @"";
}

NSString *Z7FlowActionSymbol(Z7FlowActionKind kind)
{
    switch (kind) {
        case Z7FlowActionInstallApp:         return @"square.and.arrow.down.on.square";
        case Z7FlowActionInstallFont:        return @"textformat";
        case Z7FlowActionOpenWithDefaultApp: return @"arrow.up.forward.app";
        case Z7FlowActionExtract:            return @"arrow.down.doc";
        case Z7FlowActionExtractAll:         return @"arrow.down.doc";
        case Z7FlowActionNone:               break;
    }
    return @"";
}
