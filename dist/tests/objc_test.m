// objc_test.m
//
// Objective-C 适配层（SevenZipEngineObjC）验收测试。
//
// 为什么单独做这一层测试：
//   engine_test 覆盖的是纯 C++ 桥接层；而 App 只接触 Objective-C 层。
//   两者之间存在一整套翻译逻辑（值类型映射、ARC 生命周期、错误域、
//   回调跨线程转发），这层若出错，App 会以"崩溃/静默失败"的形式暴露，
//   排查成本远高于在这里断言。
//
// 用法：objc_test <workdir>

#import <Foundation/Foundation.h>
// 菜单栏状态图标那一节要直接用 AppKit（NSStatusItem / NSStatusBarButton）和
// runtime（class_addMethod 的装配结果只能从 type encoding 上核对）。
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <math.h>
#include <unistd.h>

#import "SevenZipEngineObjC.h"
#import "Z7StatusItem.h"
#import "Z7ListContextMenu.h"
#import "Z7CompressionPrefs.h"
#import "Z7OutlineView.h"
#import "Z7FileKind.h"
#import "Z7Geometry.h"
#import "Z7HoverPreview.h"
#import "Z7Flow.h"
#import "Z7PurposePresets.h"
#import "Z7Theme.h"
#import "Z7WelcomeWindow.h"
#import "Z7SettingsWindow.h"
#import "Z7MiniWindow.h"
#import "Z7FileBox.h"
#import "Z7PasswordVault.h"
#import "Z7Keychain.h"
#include "mini_rar.h"

static int g_pass = 0;
static int g_fail = 0;
static int g_skip = 0;

static void ok(BOOL cond, NSString *what) {
    if (cond) {
        g_pass++;
        printf("  PASS  %s\n", what.UTF8String);
    } else {
        g_fail++;
        printf("  FAIL  %s\n", what.UTF8String);
    }
}

// 环境本身不具备某项能力时用它。刻意与 ok() 分开：把这类断言写成恒真（例如
// 「拿不到状态栏按钮就当作通过」）会让门禁在真正的环境里也永远绿灯，等于没测。
static void skip(NSString *what) {
    g_skip++;
    printf("  SKIP  %s\n", what.UTF8String);
}

#pragma mark - 回调

@interface TestCallback : NSObject <Z7Callback>
@property (nonatomic, assign) NSInteger progressCalls;
@property (nonatomic, assign) NSInteger logCalls;
@end

@implementation TestCallback
- (void)engineProgress:(Z7Progress *)p {
    _progressCalls++;
    (void)p;
}
- (BOOL)engineIsCanceled { return NO; }
- (NSString *)enginePasswordForRetry:(BOOL)retry {
    return retry ? nil : nil;
}
- (void)engineLog:(NSString *)m level:(Z7LogLevel)l {
    _logCalls++;
    (void)m; (void)l;
}
@end

#pragma mark - 状态栏拖放接收方

// 应用的 AppDelegate 扮演的角色，这里用一个最小替身。测试不模拟真实拖放事件
// （那需要合成鼠标事件，本机 CGEventPost 无效），只验证装配结果与接收方契约。
@interface TestDropReceiver : NSObject <Z7StatusDropReceiver>
@property (nonatomic, assign) NSInteger calls;
@property (nonatomic, copy) NSArray<NSURL *> *lastURLs;
@end

@implementation TestDropReceiver
- (void)statusItemReceivedURLs:(NSArray<NSURL *> *)urls {
    _calls++;
    _lastURLs = urls;
}
@end

#pragma mark - 列表事件的替身接收方

// 只记调用次数。keyDown: 的分发不依赖窗口（只读 charactersIgnoringModifiers），
// 所以合成键盘事件可以真实驱动它，不像鼠标事件那样在本机被静默丢弃。
@interface TestOutlineDelegate : NSObject <Z7OutlineKeyDelegate>
@property (nonatomic, assign) NSInteger spaceCount;
@property (nonatomic, assign) NSInteger deleteCount;
@end

@implementation TestOutlineDelegate
- (void)outlineDidPressSpace  { _spaceCount++; }
- (void)outlineDidPressDelete { _deleteCount++; }
@end

/// 菜单项标题的指纹（分隔线记作 ---），用来一眼看出结构变化。
static NSString *MenuTitleSignature(NSMenu *m) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSMenuItem *it in m.itemArray) {
        [parts addObject:it.isSeparatorItem ? @"---" : it.title];
    }
    return [parts componentsJoinedByString:@" | "];
}

/// 菜单项动作名的指纹（分隔线记作 -）。菜单动作是字符串写的，拼错不会报错、
/// 只表现为「点了没反应」，所以要把名字本身也钉住。
static NSString *MenuActionSignature(NSMenu *m) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSMenuItem *it in m.itemArray) {
        if (it.isSeparatorItem) { [parts addObject:@"-"]; continue; }
        [parts addObject:it.action ? NSStringFromSelector(it.action) : @"(nil)"];
    }
    return [parts componentsJoinedByString:@" | "];
}

// 装配用的是运行期 class_addMethod，类型编码是**手写的字符串字面量**，写错不会
// 有编译错误，只会在 AppKit 回调时取到垃圾值。这里让编译器为同一组签名生成一份
// 编码当基准——它是 ABI 的事实来源，比任何人凭印象写的字面量都可靠。
@interface Z7ProbeDragTarget : NSObject <NSDraggingDestination>
@end

@implementation Z7ProbeDragTarget
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)s { (void)s; return NSDragOperationNone; }
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)s { (void)s; return NSDragOperationNone; }
- (void)draggingExited:(id<NSDraggingInfo>)s { (void)s; }
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)s { (void)s; return YES; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)s { (void)s; return YES; }
- (void)concludeDragOperation:(id<NSDraggingInfo>)s { (void)s; }
- (void)draggingEnded:(id<NSDraggingInfo>)s { (void)s; }
@end

// class_addMethod 收的编码只写返回类型与参数类型（不写偏移），编译器给的是带偏移
// 的完整形式（如 B24@0:8@16）。去掉数字再比，既校验类型字母正确，又不依赖具体 ABI 偏移。
static NSString *StripDigits(const char *enc) {
    NSMutableString *out = [NSMutableString string];
    for (const char *p = enc; p && *p; p++) {
        if (*p < '0' || *p > '9') [out appendFormat:@"%c", *p];
    }
    return out;
}

// 「方法装上了」不等于「拖放真的能跑通」。本机合成不了真实拖放事件（CGEventPost
// 被静默丢弃），所以这里造一个最小的 NSDraggingInfo 替身，直接驱动装上去的方法，
// 把「粘贴板里的文件 URL → 接收方」这条链路真正走一遍。这是本功能唯一可行的
// 端到端验证手段。
@interface Z7FakeDragInfo : NSObject <NSDraggingInfo>
@property (nonatomic, strong) NSPasteboard *pb;
@end

@implementation Z7FakeDragInfo
- (NSWindow *)draggingDestinationWindow { return nil; }
- (NSDragOperation)draggingSourceOperationMask { return NSDragOperationCopy; }
- (NSPoint)draggingLocation { return NSZeroPoint; }
- (NSPoint)draggedImageLocation { return NSZeroPoint; }
- (NSImage *)draggedImage { return nil; }
- (NSPasteboard *)draggingPasteboard { return _pb; }
- (id<NSDraggingSource>)draggingSource { return nil; }
- (NSInteger)draggingSequenceNumber { return 0; }
- (void)slideDraggedImageTo:(NSPoint)screenPoint { (void)screenPoint; }
- (NSArray<NSString *> *)namesOfPromisedFilesDroppedAtDestination:(NSURL *)dropDestination {
    (void)dropDestination; return @[];
}
- (void)enumerateDraggingItemsWithOptions:(NSDraggingItemEnumerationOptions)enumOpts
                                  forView:(NSView *)view
                                  classes:(NSArray<Class> *)classArray
                            searchOptions:(NSDictionary<NSPasteboardReadingOptionKey, id> *)searchOptions
                               usingBlock:(void (^)(NSDraggingItem *, NSInteger, BOOL *))block {
    (void)enumOpts; (void)view; (void)classArray; (void)searchOptions; (void)block;
}
@end

#pragma mark - helpers

static NSString *WriteFile(NSString *path, NSString *contents) {
    [contents writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    return path;
}

static BOOL FileExists(NSString *p) {
    return [[NSFileManager defaultManager] fileExistsAtPath:p];
}

#pragma mark - 悬浮预览 / Flow / 用途预设的替身

/// 可手动触发的定时器。悬浮预览的时序断言（1.0 / 0.08 / 0.15 秒）若靠真实
/// dispatch_after 去等，测试会又慢又不稳；注入调度器后可精确到「排期存在与否」。
@interface TestHoverClock : NSObject
@property (nonatomic, strong) NSMutableArray<dispatch_block_t> *blocks;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *delays;
- (void)fireAll;
@end

@implementation TestHoverClock
- (instancetype)init {
    self = [super init];
    if (self) {
        _blocks = [NSMutableArray array];
        _delays = [NSMutableArray array];
    }
    return self;
}
- (void)fireAll {
    NSArray<dispatch_block_t> *pending = [self.blocks copy];
    [self.blocks removeAllObjects];
    for (dispatch_block_t b in pending) b();
}
@end

@interface TestHoverPresenter : NSObject <Z7HoverPreviewPresenting>
@property (nonatomic) BOOL visible;
@property (nonatomic) NSInteger shows;
@property (nonatomic) NSInteger hides;
@property (nonatomic, strong) Z7HoverPayload *lastPayload;
@property (nonatomic) NSPoint lastPoint;
@end

@implementation TestHoverPresenter
- (void)z7_showHoverPreview:(Z7HoverPayload *)payload atPoint:(NSPoint)screenPoint {
    _shows++;
    _visible = YES;
    _lastPayload = payload;
    _lastPoint = screenPoint;
}
- (void)z7_hideHoverPreview {
    _hides++;
    _visible = NO;
}
- (BOOL)z7_hoverPreviewVisible { return _visible; }
@end

@interface TestHoverDelegate : NSObject <Z7OutlineHoverDelegate>
@property (nonatomic) NSInteger calls;
@property (nonatomic) NSInteger endCalls;
@property (nonatomic) NSInteger lastRow;
@property (nonatomic) NSPoint lastPoint;
@end

@implementation TestHoverDelegate
- (void)outline:(NSOutlineView *)outline hoverRow:(NSInteger)row atScreenPoint:(NSPoint)point {
    _calls++;
    _lastRow = row;
    _lastPoint = point;
}
- (void)outlineDidEndHover:(NSOutlineView *)outline { _endCalls++; }
@end

static BOOL RectEq(NSRect a, NSRect b) {
    return fabs(a.origin.x - b.origin.x) < 0.01 &&
           fabs(a.origin.y - b.origin.y) < 0.01 &&
           fabs(a.size.width - b.size.width) < 0.01 &&
           fabs(a.size.height - b.size.height) < 0.01;
}

/// 推动主 run loop 一小会儿，让后台取数完成后派回主队列的展示动作有机会执行。
static void PumpMainRunLoop(NSTimeInterval seconds) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([deadline timeIntervalSinceNow] > 0) {
        @autoreleasepool {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        usleep(1000);
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "用法: objc_test <workdir>\n");
            return 2;
        }
        NSString *work = [NSString stringWithUTF8String:argv[1]];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:work withIntermediateDirectories:YES attributes:nil error:NULL];

        printf("\n== A. 引擎能力查询 ==\n");
        NSString *ver = [Z7Engine engineVersion];
        ok(ver.length > 0, [NSString stringWithFormat:@"engineVersion = %@", ver]);

        NSArray<NSArray *> *formats = [Z7Engine supportedFormats];
        ok(formats.count > 5, [NSString stringWithFormat:@"supportedFormats 返回 %lu 项", (unsigned long)formats.count]);

        NSArray<NSString *> *writable = [Z7Engine writableFormats];
        ok([writable containsObject:@"7z"] && [writable containsObject:@"zip"],
           @"writableFormats 含 7z 与 zip");

        ok([[Z7Engine formatForExtension:@"7z"] isEqualToString:@"7z"],
           @"formatForExtension:7z -> 7z");
        ok([[Z7Engine formatForExtension:@"tar"] length] > 0,
           @"formatForExtension:tar 可解析");

        printf("\n== B. 创建归档（Z7Engine）==\n");
        NSString *srcDir = [work stringByAppendingPathComponent:@"src"];
        NSString *d1 = [srcDir stringByAppendingPathComponent:@"d1"];
        [fm createDirectoryAtPath:d1 withIntermediateDirectories:YES attributes:nil error:NULL];
        WriteFile([d1 stringByAppendingPathComponent:@"a.txt"], @"alpha\n");
        WriteFile([d1 stringByAppendingPathComponent:@"b.txt"], @"beta\n");

        NSString *arc = [work stringByAppendingPathComponent:@"a.7z"];
        [fm removeItemAtPath:arc error:NULL];

        Z7CompressionOptions *opt = [[Z7CompressionOptions alloc] init];
        opt.format = @"7z";
        opt.level = 1;

        TestCallback *cb = [[TestCallback alloc] init];
        NSError *err = nil;
        BOOL created = [Z7Engine createArchive:arc fromPaths:@[d1] options:opt callback:cb error:&err];
        ok(created && FileExists(arc), created ? @"创建归档成功" : [NSString stringWithFormat:@"创建失败: %@", err.localizedDescription]);

        printf("\n== C. 打开与枚举 ==\n");
        Z7Archive *a = [Z7Archive openPath:arc password:nil callback:cb error:&err];
        ok(a != nil, a ? @"打开归档成功" : [NSString stringWithFormat:@"打开失败: %@", err.localizedDescription]);
        if (!a) {
            printf("\n通过: %d   失败: %d\n", g_pass, g_fail);
            return g_fail == 0 ? 0 : 1;
        }
        ok([a.formatName isEqualToString:@"7z"], [NSString stringWithFormat:@"formatName = %@", a.formatName]);
        ok(a.itemCount >= 2, [NSString stringWithFormat:@"itemCount = %u", a.itemCount]);
        ok(a.headerEncrypted == NO, @"明文归档 headerEncrypted = NO");

        NSArray<Z7Item *> *items = [a allItems];
        ok(items.count == a.itemCount, @"allItems 数量与 itemCount 一致");

        Z7Item *file = nil, *dir = nil;
        for (Z7Item *it in items) {
            if (!it.isDirectory && [it.path hasSuffix:@"a.txt"]) file = it;
            if (it.isDirectory && [it.path isEqualToString:@"d1"]) dir = it;
        }
        ok(file != nil, @"枚举到文件条目 d1/a.txt");
        ok(file && [file.name isEqualToString:@"a.txt"], @"条目 name 为末段名称");
        ok(file && [file.parentPath isEqualToString:@"d1"], @"条目 parentPath 正确");
        ok(file && file.depth == 1, @"条目 depth = 1");
        ok(file && file.size == 6, [NSString stringWithFormat:@"条目 size = %llu", file ? file.size : 0]);
        ok(file && file.crcText.length == 8, @"条目 crcText 为 8 位十六进制");
        ok(file && file.attributeText.length == 10, [NSString stringWithFormat:@"attributeText = %@", file.attributeText]);
        ok(dir != nil, @"枚举到目录条目 d1");

        printf("\n== D. 解压 ==\n");
        NSString *outDir = [work stringByAppendingPathComponent:@"out"];
        [fm removeItemAtPath:outDir error:NULL];
        [fm createDirectoryAtPath:outDir withIntermediateDirectories:YES attributes:nil error:NULL];

        BOOL extracted = [a extractItems:nil to:outDir testMode:NO clash:Z7ClashPolicyOverwrite
                             atomicFiles:YES createLinks:YES callback:cb error:&err];
        ok(extracted, extracted ? @"全部解压成功" : [NSString stringWithFormat:@"解压失败: %@", err.localizedDescription]);
        ok(FileExists([outDir stringByAppendingPathComponent:@"d1/a.txt"]), @"解压产物 d1/a.txt 存在");

        Z7ExtractStats *st = a.lastStats;
        ok(st != nil && st.errors == 0, @"lastStats 报告 0 错误");
        ok(cb.progressCalls > 0, [NSString stringWithFormat:@"进度回调被调用 %ld 次", (long)cb.progressCalls]);

        printf("\n== E. 单条目提取 ==\n");
        NSString *one = [work stringByAppendingPathComponent:@"one.txt"];
        [fm removeItemAtPath:one error:NULL];
        BOOL oneOK = [a extractItemAtIndex:file.index toFile:one callback:cb error:&err];
        ok(oneOK && FileExists(one), oneOK ? @"extractItemAtIndex:toFile: 成功" : @"单条目提取失败");

        BOOL tooLarge = NO;
        NSData *blob = [a extractItemAtIndex:file.index maxBytes:1024 tooLarge:&tooLarge callback:cb error:&err];
        ok(blob.length == 6, [NSString stringWithFormat:@"内存提取得到 %lu 字节", (unsigned long)blob.length]);

        tooLarge = NO;
        NSData *small = [a extractItemAtIndex:file.index maxBytes:2 tooLarge:&tooLarge callback:cb error:&err];
        ok(small == nil && tooLarge, @"超出 maxBytes 时 tooLarge 置位且不返回数据");

        printf("\n== F. 更新（追加 / 跳过 / 替换）==\n");
        NSString *d2 = [srcDir stringByAppendingPathComponent:@"d2"];
        [fm createDirectoryAtPath:d2 withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *b2 = WriteFile([d2 stringByAppendingPathComponent:@"c.txt"], @"gamma\n");

        BOOL added = [a addPaths:@[b2] options:opt replaceExisting:NO callback:cb error:&err];
        ok(added, added ? @"追加条目成功" : [NSString stringWithFormat:@"追加失败: %@", err.localizedDescription]);
        ok(a.itemCount == 0, @"更新成功后 itemCount 被重置（对象已失效）");

        Z7Archive *a2 = [Z7Archive openPath:arc password:nil callback:cb error:&err];
        ok(a2 != nil, @"重新打开更新后的归档");
        BOOL hasNew = NO, keptOld = NO;
        for (Z7Item *it in [a2 allItems]) {
            if ([it.path isEqualToString:@"c.txt"]) hasNew = YES;
            if ([it.path isEqualToString:@"d1/a.txt"]) keptOld = YES;
        }
        ok(hasNew && keptOld, @"追加后既有条目保留且新条目存在");

        printf("\n== G. 删除 ==\n");
        BOOL removed = [a2 removePaths:@[@"d1/b.txt"] options:opt callback:cb error:&err];
        ok(removed, removed ? @"删除条目成功" : [NSString stringWithFormat:@"删除失败: %@", err.localizedDescription]);

        Z7Archive *a3 = [Z7Archive openPath:arc password:nil callback:cb error:&err];
        BOOL gone = YES, stillThere = NO;
        for (Z7Item *it in [a3 allItems]) {
            if ([it.path isEqualToString:@"d1/b.txt"]) gone = NO;
            if ([it.path isEqualToString:@"d1/a.txt"]) stillThere = YES;
        }
        ok(gone && stillThere, @"删除后目标条目消失、其余条目保留");

        printf("\n== H. 加密归档 ==\n");
        NSString *encArc = [work stringByAppendingPathComponent:@"enc.7z"];
        [fm removeItemAtPath:encArc error:NULL];
        opt.password = @"Pw-测试123";
        opt.encryptHeader = YES;
        opt.hasEncryptHeader = YES;
        BOOL encCreated = [Z7Engine createArchive:encArc fromPaths:@[d1] options:opt callback:cb error:&err];
        ok(encCreated, @"创建文件名加密归档成功");

        // 回调的 GetPassword 返回 nil，故无密码打开必须失败
        NSError *encErr = nil;
        Z7Archive *noPw = [Z7Archive openPath:encArc password:nil callback:cb error:&encErr];
        ok(noPw == nil && encErr != nil, @"无密码打开加密归档失败且带错误信息");

        Z7Archive *withPw = [Z7Archive openPath:encArc password:@"Pw-测试123" callback:cb error:&err];
        ok(withPw != nil, @"正确密码打开加密归档成功");
        ok(withPw.headerEncrypted == YES, @"加密归档 headerEncrypted = YES");

        // 删除后必须保持 -mhe（重建路径的安全性关键）
        if (withPw) {
            BOOL encRemoved = [withPw removePaths:@[@"d1/b.txt"] options:opt callback:cb error:&err];
            ok(encRemoved, @"加密归档删除成功");
            Z7Archive *after = [Z7Archive openPath:encArc password:@"Pw-测试123" callback:cb error:&err];
            ok(after != nil && after.headerEncrypted == YES, @"加密归档删除后仍保持文件名加密");
            NSError *e2 = nil;
            Z7Archive *shouldFail = [Z7Archive openPath:encArc password:nil callback:cb error:&e2];
            ok(shouldFail == nil, @"加密归档删除后无密码仍无法打开");
        }

        printf("\n== J. 压缩侧「排除 Mac 资源文件」开关 ==\n");
        {
            // 面板上的这个开关直通 CompressionOptions::excludeMacJunk。
            // 判定方式：建包后把归档解回磁盘，看 .DS_Store / ._* 有没有落盘——
            // 不能用 allItems 判定，因为列表侧始终过滤垃圾项（与压缩侧无关）。
            NSString *junkRoot = [work stringByAppendingPathComponent:@"junk"];
            NSString *srcDir = [junkRoot stringByAppendingPathComponent:@"src"];
            [fm createDirectoryAtPath:[srcDir stringByAppendingPathComponent:@"sub"]
          withIntermediateDirectories:YES attributes:nil error:NULL];
            [@"hi" writeToFile:[srcDir stringByAppendingPathComponent:@"normal.txt"]
                    atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            [@"junk" writeToFile:[srcDir stringByAppendingPathComponent:@".DS_Store"]
                      atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            [@"ad" writeToFile:[srcDir stringByAppendingPathComponent:@"sub/._normal.txt"]
                    atomically:YES encoding:NSUTF8StringEncoding error:NULL];

            TestCallback *jcb = [[TestCallback alloc] init];
            BOOL (^junkLandsOnDisk)(BOOL, NSString *) = ^BOOL(BOOL exclude, NSString *tag) {
                NSString *arc = [junkRoot stringByAppendingPathComponent:
                                 [NSString stringWithFormat:@"%@.7z", tag]];
                Z7CompressionOptions *o = [[Z7CompressionOptions alloc] init];
                o.format = @"7z";
                o.level = 1;
                o.excludeMacJunk = exclude;
                NSError *e = nil;
                if (![Z7Engine createArchive:arc fromPaths:@[srcDir] options:o
                                    callback:jcb error:&e]) {
                    ok(NO, [NSString stringWithFormat:@"建包失败（%@）：%@", tag,
                            e.localizedDescription]);
                    return YES;
                }
                NSString *out = [junkRoot stringByAppendingPathComponent:
                                 [NSString stringWithFormat:@"out-%@", tag]];
                [fm createDirectoryAtPath:out withIntermediateDirectories:YES
                               attributes:nil error:NULL];
                Z7Archive *a = [Z7Archive openPath:arc password:nil callback:jcb error:&e];
                if (!a) {
                    ok(NO, [NSString stringWithFormat:@"打开失败（%@）", tag]);
                    return YES;
                }
                [a extractItems:nil to:out testMode:NO clash:Z7ClashPolicyOverwrite atomicFiles:YES
                    createLinks:YES callback:jcb error:&e];
                return [fm fileExistsAtPath:
                        [out stringByAppendingPathComponent:@"src/.DS_Store"]]
                    || [fm fileExistsAtPath:
                        [out stringByAppendingPathComponent:@"src/sub/._normal.txt"]];
            };

            ok(junkLandsOnDisk(YES, @"excl") == NO,
               @"excludeMacJunk=YES 时 .DS_Store / ._* 不进归档");
            ok(junkLandsOnDisk(NO, @"keep") == YES,
               @"excludeMacJunk=NO 时 .DS_Store / ._* 按普通文件进归档（开关确实生效）");
            ok([fm fileExistsAtPath:
                [junkRoot stringByAppendingPathComponent:@"out-excl/src/normal.txt"]],
               @"两种设置下正常文件都被压缩");
        }

        printf("\n== K. 菜单栏状态图标 ==\n");
        {
            // 三态：从没设置过要显示（首次启动就该有常驻入口）；关掉要记住；清掉
            // 偏好要回到默认。这一节纯逻辑，不依赖窗口服务器。
            Z7ResetStatusItemPreference();
            ok(Z7StatusItemWanted() == YES, @"从未设置过时默认显示菜单栏图标");
            Z7SetStatusItemWanted(NO);
            ok(Z7StatusItemWanted() == NO, @"显式关闭后读回「不显示」");
            Z7SetStatusItemWanted(YES);
            ok(Z7StatusItemWanted() == YES, @"显式打开后读回「显示」");
            Z7ResetStatusItemPreference();
            ok(Z7StatusItemWanted() == YES, @"清除偏好后回到默认（显示）");

            // 装配。NSStatusBarButton 由系统创建、既不能子类化也不能替换，拖放方法
            // 只能在本进程内用 class_addMethod 补上。补错了没有运行时症状——界面上
            // 只表现为「拖上去没反应」，不报错、不留日志，所以必须在这里逐条核对
            // 方法的类型编码。
            NSStatusItem *si = [[NSStatusBar systemStatusBar]
                                   statusItemWithLength:NSSquareStatusItemLength];
            NSStatusBarButton *btn = si.button;
            if (btn == nil) {
                // 无窗口服务器（纯 ssh / 无 GUI 会话）时拿不到按钮。此时不能把断言
                // 写成恒真：那等于永远绿灯。显式 SKIP，并说明是环境原因。
                skip(@"拿不到状态栏按钮（无窗口服务器），跳过拖放装配断言");
            } else {
                Class cls = NSStatusBarButton.class;

                // 前提，同时也是哨兵。实测 NSView 自己就声明了 NSDraggingDestination
                // 的这几个方法，所以「沿继承链查得到」并不代表我们装过；而旧实现恰好
                // 拿 class_getInstanceMethod 当幂等守卫，导致 class_addMethod 永不执行
                // ——拖放整段成了死代码。这两条把那个前提钉在这里，将来系统改了
                // 继承关系会立刻报警，而不是让守卫又悄悄失效。
                ok(Z7StatusButtonDraggingInstalled() == NO,
                   @"装配前本模块的拖放处理尚未装上");
                ok(class_getInstanceMethod(cls, @selector(performDragOperation:)) != NULL,
                   @"但沿继承链确实查得到该方法（继承自 NSView，正是不能用它当守卫的原因）");

                TestDropReceiver *recv = [[TestDropReceiver alloc] init];
                Z7InstallStatusButtonDragging(si, recv);

                ok(Z7StatusButtonDraggingInstalled() == YES,
                   @"装配后本模块的拖放处理已装上");

                // 真正装上会覆盖掉继承来的那份实现，IMP 必然与 NSView 的不同。
                IMP ours = class_getMethodImplementation(cls, @selector(performDragOperation:));
                IMP base = class_getMethodImplementation(NSView.class,
                                                         @selector(performDragOperation:));
                ok(ours != base && ours != NULL,
                   @"装上去的是我们自己的实现（IMP 已覆盖 NSView 继承来的那份）");

                // 逐条核对类型编码，基准取编译器为同一签名生成的编码。
                SEL sels[] = { @selector(draggingEntered:), @selector(draggingUpdated:),
                               @selector(draggingExited:), @selector(prepareForDragOperation:),
                               @selector(performDragOperation:), @selector(concludeDragOperation:),
                               @selector(draggingEnded:) };
                for (size_t i = 0; i < sizeof(sels) / sizeof(sels[0]); i++) {
                    Method got = class_getInstanceMethod(cls, sels[i]);
                    Method want = class_getInstanceMethod(Z7ProbeDragTarget.class, sels[i]);
                    NSString *g = got ? StripDigits(method_getTypeEncoding(got)) : @"(缺失)";
                    NSString *w = StripDigits(method_getTypeEncoding(want));
                    ok([g isEqualToString:w],
                       [NSString stringWithFormat:@"%@ 编码与编译器一致（实际 %@，应为 %@）",
                        NSStringFromSelector(sels[i]), g, w]);
                }

                // 幂等：状态栏图标可以被用户关掉再打开，装配会被再次调用。第二次
                // 只更新内部弱引用，不能重新添加方法（重新添加会替换 IMP，是隐患）。
                Z7InstallStatusButtonDragging(si, nil);   // 换一个接收方，也不应崩
                Z7InstallStatusButtonDragging(si, recv);
                ok(Z7StatusButtonDraggingInstalled() == YES, @"重复装配后仍然处于已装上状态");
                ok(class_getMethodImplementation(cls, @selector(performDragOperation:)) == ours,
                   @"重复装配不替换已装好的 IMP（幂等）");

                ok([[btn registeredDraggedTypes] containsObject:NSPasteboardTypeFileURL],
                   @"状态栏按钮已注册文件 URL 拖放类型");

                // 接收方契约：协议方法确实被实现（编译期约束 + 运行期可响应）。
                ok([recv respondsToSelector:@selector(statusItemReceivedURLs:)],
                   @"接收方实现了 Z7StatusDropReceiver 的协议方法");

                // 端到端：把「拖进来的粘贴板内容 → 接收方」这条链路真正跑一遍。
                // 这一步才回答「拖上去有没有反应」，前面几条只说明装配对了。
                NSURL *dropped = [NSURL fileURLWithPath:
                                     [work stringByAppendingPathComponent:@"dropped.7z"]];
                NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
                [pb clearContents];
                ok([pb writeObjects:@[dropped]], @"构造拖放粘贴板（一个文件 URL）");

                Z7FakeDragInfo *info = [[Z7FakeDragInfo alloc] init];
                info.pb = pb;

                recv.calls = 0;
                recv.lastURLs = nil;
                BOOL handled = [(id)btn performDragOperation:(id<NSDraggingInfo>)info];
                ok(handled, @"文件拖到状态栏图标上返回「已处理」");
                ok(recv.calls == 1, @"拖进来的 URL 被转交给了接收方");
                ok(recv.lastURLs.count == 1 &&
                   [[[recv.lastURLs firstObject] path] isEqualToString:dropped.path],
                   @"转交的正是拖进来的那个文件");

                // 拖的不是文件（例如一段文本）时不该表态：图标不高亮、也不转交。
                // 拖放反馈必须与实际行为对得上，否则用户会以为放进去了。
                [pb clearContents];
                [pb setString:@"这不是文件" forType:NSPasteboardTypeString];
                recv.calls = 0;
                BOOL handledText = [(id)btn performDragOperation:(id<NSDraggingInfo>)info];
                ok(handledText == NO && recv.calls == 0,
                   @"非文件内容不触发接收方（图标不会假装接受）");
                [pb releaseGlobally];

                [[NSStatusBar systemStatusBar] removeStatusItem:si];
            }
            Z7ResetStatusItemPreference();   // 不留痕迹：测试进程用的是真实的偏好域
        }

        printf("\n== L. 压缩选项持久化 ==\n");
        {
            // 键与出厂值必须一一对应。少登记一个键 → 对应控件永远回默认值，
            // 而界面上看不出任何异常，是最难被发现的一类故障。
            NSArray<NSString *> *keys = @[
                kZ7OptFormatKey, kZ7OptLevelKey, kZ7OptMethodKey, kZ7OptDictKey,
                kZ7OptWordKey, kZ7OptFastBytesKey, kZ7OptMatchKey, kZ7OptSolidKey,
                kZ7OptSolidBlockKey, kZ7OptAutoThreadsKey, kZ7OptThreadsKey,
                kZ7OptVolumeKey, kZ7OptEncMethKey, kZ7OptEncHeaderKey,
                kZ7OptCompHeaderKey, kZ7OptFullPathsKey, kZ7OptExcludeJunkKey,
                kZ7OptVerifyKey, kZ7OptSeparateKey, kZ7OptUpdateModeKey,
                kZ7OptAdvancedKey, kZ7OptPurposeKey,
            ];
            NSDictionary *defs = Z7CompressionPrefsDefaults();
            ok(defs.count == keys.count,
               [NSString stringWithFormat:@"出厂值条数与键数一致（%lu / %lu）",
                (unsigned long)defs.count, (unsigned long)keys.count]);

            NSMutableArray<NSString *> *missing = [NSMutableArray array];
            for (NSString *k in keys) if (!defs[k]) [missing addObject:k];
            ok(missing.count == 0,
               [NSString stringWithFormat:@"每个键都有出厂值%@",
                missing.count ? [@"，缺：" stringByAppendingString:
                                 [missing componentsJoinedByString:@", "]] : @""]);

            // 键名统一前缀，免得与别的持久化项（Z7RecentArchives / Z7ShowStatusItem / AppleLanguages）撞名。
            NSMutableArray<NSString *> *badPrefix = [NSMutableArray array];
            for (NSString *k in keys) if (![k hasPrefix:@"Z7Opt"]) [badPrefix addObject:k];
            ok(badPrefix.count == 0, @"持久化键统一以 Z7Opt 开头");

            // 密码绝不能落盘。这是安全断言，不是风格问题：明文口令写进 plist 后
            // 任何能读到用户 Library 的进程都能拿到它。
            NSMutableArray<NSString *> *secretish = [NSMutableArray array];
            for (NSString *k in defs) {
                NSString *low = k.lowercaseString;
                if ([low containsString:@"password"] || [low containsString:@"passwd"] ||
                    [k containsString:@"密码"]) {
                    [secretish addObject:k];
                }
            }
            ok(secretish.count == 0,
               [NSString stringWithFormat:@"出厂值中不含任何密码相关键%@",
                secretish.count ? [@"，发现：" stringByAppendingString:
                                   [secretish componentsJoinedByString:@", "]] : @""]);

            // 出厂值必须与面板控件的硬编码初值一致，否则「首次启动」与「恢复后」表现不同。
            ok([defs[kZ7OptFormatKey] isEqualToString:@"7z"], @"出厂格式为 7z");
            ok([defs[kZ7OptLevelKey] integerValue] == TickForLevel(5),
               @"出厂档位 = TickForLevel(5)（与滑杆初值同源）");
            ok([defs[kZ7OptMethodKey] isEqualToString:@"自动"], @"出厂压缩方法为「自动」");
            ok([defs[kZ7OptSolidKey] boolValue] == YES, @"出厂为固实归档");
            ok([defs[kZ7OptAutoThreadsKey] boolValue] == YES, @"出厂为自动线程");
            ok([defs[kZ7OptAdvancedKey] boolValue] == NO, @"出厂为高级参数收起");

            // 档位映射：越界必须夹取，否则会越界读 kZ7LevelTickValues[]。
            ok(LevelForTick(-1) == 0 && LevelForTick(99) == 9, @"档位越界被夹到两端");
            BOOL roundTrip = YES;
            for (NSInteger t = 0; t < 6; t++) {
                if (TickForLevel(LevelForTick(t)) != t) roundTrip = NO;
            }
            ok(roundTrip, @"6 个档位往返一致（Tick→Level→Tick）");

            // 注册域：registerDefaults 之后应能直接读到出厂值。
            [[NSUserDefaults standardUserDefaults] registerDefaults:defs];
            ok([[NSUserDefaults standardUserDefaults] stringForKey:kZ7OptFormatKey] != nil,
               @"registerDefaults 后可直接读到出厂格式");

            // 写读往返。用独立 suite 域，**绝不碰**用户真实的 org.7-zip.macos.app。
            // 盯的是 saveCompressionOptions 真正依赖的那个机制：写入后
            // persistentDomainForName: 能不能立刻看到——它决定「重启后记不记得住」。
            NSString *dom = @"org.7-zip.macos.prefs-selftest";
            NSUserDefaults *scoped = [[NSUserDefaults alloc] initWithSuiteName:dom];
            [scoped setObject:@"tar.xz" forKey:kZ7OptFormatKey];
            [scoped setInteger:4 forKey:kZ7OptLevelKey];
            [scoped synchronize];
            NSDictionary *back = [scoped persistentDomainForName:dom];
            ok([back[kZ7OptFormatKey] isEqualToString:@"tar.xz"],
               [NSString stringWithFormat:@"写入后 persistentDomain 立即读回格式（读到 %@）",
                back[kZ7OptFormatKey] ?: @"(nil)"]);
            ok([back[kZ7OptLevelKey] integerValue] == 4, @"写入后读回档位 4");
            [scoped removePersistentDomainForName:dom];
            NSDictionary *gone = [scoped persistentDomainForName:dom];
            ok(gone[kZ7OptFormatKey] == nil, @"清理后自检域无残留");
        }

        printf("\n== M. 列表右键菜单 ==\n");
        {
            // 标题在测试进程里就是**中文原文**：应用用「中文原文当键」的本地化方案
            // （开发区域 zh-Hans），而本进程没有 Localizable.strings 表，查表落空
            // 正好回退成键本身。若哪天测试环境带上了翻译表，这两条会失败——那是
            // 提示，不是误报。
            NSObject *target = [[NSObject alloc] init];
            NSMenu *rowMenu   = Z7BuildListContextMenu(YES, target);
            NSMenu *blankMenu = Z7BuildListContextMenu(NO,  target);

            ok([MenuTitleSignature(rowMenu) isEqualToString:
                @"预览 | 编辑… | 解压所选… | 拷贝路径 | --- | 改名… | 删除所选 | --- | 全选"],
               [NSString stringWithFormat:@"行上右键：条目级动作，破坏性项单独一段放最后（实际：%@）",
                MenuTitleSignature(rowMenu)]);

            ok([MenuTitleSignature(blankMenu) isEqualToString:
                @"添加文件… | 测试归档 | 在访达中显示 | 重新载入 | --- | 全选"],
               [NSString stringWithFormat:@"空白处右键：整档动作，不出现条目级项（实际：%@）",
                MenuTitleSignature(blankMenu)]);

            // 动作名钉死。菜单动作是字符串写的（本文件不 #import main.m），
            // 拼错既不会编译失败也不会运行期报错，只表现为「点那一项没反应」。
            ok([MenuActionSignature(rowMenu) isEqualToString:
                [@[Z7ListSelPreview, Z7ListSelEditExternally, Z7ListSelExtractSelected,
                   Z7ListSelCopyPath, @"-", Z7ListSelRenameEntry, Z7ListSelDelete,
                   @"-", Z7ListSelSelectAll] componentsJoinedByString:@" | "]],
               [NSString stringWithFormat:@"行上右键的动作名与常量一致（实际：%@）",
                MenuActionSignature(rowMenu)]);

            ok([MenuActionSignature(blankMenu) isEqualToString:
                [@[Z7ListSelAddFiles, Z7ListSelTestArchive, Z7ListSelRevealInFinder,
                   Z7ListSelReload, @"-", Z7ListSelSelectAll] componentsJoinedByString:@" | "]],
               [NSString stringWithFormat:@"空白处右键的动作名与常量一致（实际：%@）",
                MenuActionSignature(blankMenu)]);

            // target 归属：非「全选」项指向调用方（由其 validateMenuItem: 决定可用性），
            // 「全选」必须留空走响应链——控制器上没有 selectAll:，指向自己会
            // unrecognized selector 崩掉。
            BOOL targetsOK = YES, selectAllNil = YES;
            for (NSMenuItem *it in rowMenu.itemArray) {
                if (it.isSeparatorItem) continue;
                if (it.action == NSSelectorFromString(Z7ListSelSelectAll)) {
                    if (it.target != nil) selectAllNil = NO;
                } else if (it.target != target) {
                    targetsOK = NO;
                }
            }
            ok(targetsOK, @"非「全选」项的 target 均指向传入对象");
            ok(selectAllNil, @"「全选」的 target 留空（交响应链给 NSOutlineView）");
        }

        printf("\n== N. 列表视图的事件重写 ==\n");
        {
            // 哨兵：这两处重写一旦被删掉，右键会**静默**退回 AppKit 的默认菜单、
            // 空格/Delete 也不再有效——不报错，只是功能没了。本机无法用鼠标复现，
            // 只能靠断言守住。
            Method mine = class_getInstanceMethod(Z7OutlineView.class, @selector(menuForEvent:));
            Method base = class_getInstanceMethod(NSOutlineView.class, @selector(menuForEvent:));
            ok(mine && base && method_getImplementation(mine) != method_getImplementation(base),
               @"Z7OutlineView 重写了 menuForEvent:");

            Method kMine = class_getInstanceMethod(Z7OutlineView.class, @selector(keyDown:));
            Method kBase = class_getInstanceMethod(NSOutlineView.class, @selector(keyDown:));
            ok(kMine && kBase && method_getImplementation(kMine) != method_getImplementation(kBase),
               @"Z7OutlineView 重写了 keyDown:");

            // 键盘分发可以真实驱动：keyDown: 只读 charactersIgnoringModifiers，
            // 不需要窗口，因此合成事件在本机是有效的（鼠标事件才无效）。
            TestOutlineDelegate *del = [[TestOutlineDelegate alloc] init];
            Z7OutlineView *v = [[Z7OutlineView alloc] initWithFrame:NSMakeRect(0, 0, 200, 200)];
            v.keyDelegate = del;

            NSEvent *space = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                              location:NSZeroPoint modifierFlags:0
                                             timestamp:0 windowNumber:0 context:nil
                                            characters:@" " charactersIgnoringModifiers:@" "
                                              isARepeat:NO keyCode:49];
            [v keyDown:space];
            ok(del.spaceCount == 1 && del.deleteCount == 0, @"空格键分发给 outlineDidPressSpace");

            NSString *delChar = [NSString stringWithFormat:@"%C", (unichar)NSDeleteCharacter];
            NSEvent *delEv = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                              location:NSZeroPoint modifierFlags:0
                                             timestamp:0 windowNumber:0 context:nil
                                            characters:delChar charactersIgnoringModifiers:delChar
                                              isARepeat:NO keyCode:51];
            [v keyDown:delEv];
            ok(del.deleteCount == 1 && del.spaceCount == 1,
               @"Delete 键分发给 outlineDidPressDelete（且不重复派发空格）");

            // 其它按键必须交给 super，不能吞掉：否则列表就再也收不到方向键、
            // 打字搜索这些正常输入。
            NSEvent *arrow = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                              location:NSZeroPoint modifierFlags:0
                                             timestamp:0 windowNumber:0 context:nil
                                            characters:@"a" charactersIgnoringModifiers:@"a"
                                              isARepeat:NO keyCode:0];
            [v keyDown:arrow];
            ok(del.spaceCount == 1 && del.deleteCount == 1,
               @"普通字符不触发任何 delegate 回调（继续走 super）");
        }

        printf("\n== O. 解压索引顺序无关（RAR 倒序回归）==\n");
        {
            // 背景见 dist/tests/mini_rar.h：IInArchive::Extract 要求索引数组升序，
            // RAR 处理器用 lastIndex 合并固实块，收到倒序索引会把条目静默跳过 ——
            // 返回成功、没有任何错误日志，磁盘上只剩目录。而 App 的
            // indicesForNodes 用显式栈做后进先出遍历条目树，给出的恰恰是倒序。
            // 这就是「解压 RAR 只有目录结构、没有文件」的成因。
            NSString *rarPath = [work stringByAppendingPathComponent:@"order.rar"];
            ok(Z7TestWriteMiniRar(rarPath.fileSystemRepresentation) == 0,
               @"合成最小 RAR4 夹具（store 方法）");

            Z7Archive *ra = [Z7Archive openPath:rarPath password:nil callback:cb error:&err];
            ok(ra != nil, ra ? @"打开夹具归档成功"
                             : [NSString stringWithFormat:@"打开夹具失败: %@", err.localizedDescription]);
            if (ra) {
                ok([ra.formatName isEqualToString:@"Rar"],
                   [NSString stringWithFormat:@"夹具 formatName = %@", ra.formatName]);
                ok(ra.itemCount == Z7TEST_RAR_ITEM_COUNT,
                   [NSString stringWithFormat:@"夹具条目数 = %u（期望 %d）",
                                              ra.itemCount, Z7TEST_RAR_ITEM_COUNT]);

                NSString *revDir = [work stringByAppendingPathComponent:@"out-rev"];
                [fm removeItemAtPath:revDir error:NULL];
                [fm createDirectoryAtPath:revDir withIntermediateDirectories:YES attributes:nil error:NULL];

                // 刻意倒序：真机上 indicesForNodes 的 LIFO 遍历给出的就是这个形态。
                NSMutableArray<NSNumber *> *reversed = [NSMutableArray array];
                for (NSUInteger i = ra.itemCount; i > 0; i--) [reversed addObject:@(i - 1)];

                BOOL okRev = [ra extractItems:reversed to:revDir testMode:NO
                                        clash:Z7ClashPolicyOverwrite atomicFiles:YES
                                  createLinks:YES callback:cb error:&err];
                // 注意：这一条在缺陷存在时**也会通过** —— 引擎返回成功却什么都没写，
                // 所以真正有判别力的是下面的落盘断言。
                ok(okRev, okRev ? @"倒序索引解压返回成功"
                                : [NSString stringWithFormat:@"倒序索引解压失败: %@",
                                                             err.localizedDescription]);

                NSUInteger landed = 0;
                for (int i = 0; i < Z7TEST_RAR_FILE_COUNT; i++) {
                    NSString *rel = [NSString stringWithUTF8String:Z7TestRarFilePaths[i]];
                    NSString *want = [NSString stringWithUTF8String:Z7TestRarFileData[i]];
                    NSString *got = [NSString stringWithContentsOfFile:
                                        [revDir stringByAppendingPathComponent:rel]
                                                            encoding:NSUTF8StringEncoding
                                                               error:NULL];
                    if ([got isEqualToString:want]) landed++;
                    else printf("        缺失或内容不符：%s\n", rel.UTF8String);
                }
                ok(landed == Z7TEST_RAR_FILE_COUNT,
                   [NSString stringWithFormat:@"倒序索引下 %d 个文件全部落盘且内容正确（实际 %lu）",
                                              Z7TEST_RAR_FILE_COUNT, (unsigned long)landed]);

                // 索引顺序对调用方不可见：升序必须给出同样的结果。
                NSString *ascDir = [work stringByAppendingPathComponent:@"out-asc"];
                [fm removeItemAtPath:ascDir error:NULL];
                [fm createDirectoryAtPath:ascDir withIntermediateDirectories:YES attributes:nil error:NULL];
                NSMutableArray<NSNumber *> *asc = [NSMutableArray array];
                for (NSUInteger i = 0; i < ra.itemCount; i++) [asc addObject:@(i)];
                BOOL okAsc = [ra extractItems:asc to:ascDir testMode:NO
                                        clash:Z7ClashPolicyOverwrite atomicFiles:YES
                                  createLinks:YES callback:cb error:&err];
                ok(okAsc && FileExists([ascDir stringByAppendingPathComponent:@"Audio/Alarms/one.bin"]),
                   @"升序索引解压结果与倒序等价");

                // 倒序不得留下半成品（.partial 是原子落盘的中间态）
                ok(!FileExists([revDir stringByAppendingPathComponent:@"Audio/root.bin.partial"]),
                   @"倒序解压后没有 .partial 残留");
            }
        }

        printf("\n== P. 文件类型判定与悬浮载荷 ==\n");
        {
            ok(Z7FileKindForName(@"photo.JPG") == Z7FileKindImage,
               @"大写扩展名按图片识别");
            ok(Z7FileKindForName(@"src/docs/readme.md") == Z7FileKindText,
               @"带路径的条目按末段扩展名识别");
            ok(Z7FileKindForName(@"Safari.app") == Z7FileKindApplication,
               @".app 识别为应用（必须先于「目录」判断）");
            ok(Z7FileKindForName(@"font.otf") == Z7FileKindFont, @"字体识别");
            ok(Z7FileKindForName(@"合同.docx") == Z7FileKindDocument, @"文档识别");
            ok(Z7FileKindForName(@"payload.bin") == Z7FileKindOther, @"未知扩展名归为其它");
            ok(Z7FileKindForName(@"") == Z7FileKindOther, @"空名归为其它");
            ok(Z7FileKindIsInlinePreviewable(Z7FileKindImage) &&
               Z7FileKindIsInlinePreviewable(Z7FileKindText) &&
               !Z7FileKindIsInlinePreviewable(Z7FileKindDocument),
               @"只有图片与文本可内联预览");

            // 音视频：扩展名识别 + 可播类型 + payload 媒体路。
            // 嵌套包判定：归档扩展名要拦下，普通文件要放行。
            ok(Z7FileKindIsArchiveName(@"inner.zip"), @"zip 识别为归档");
            ok(Z7FileKindIsArchiveName(@"a/b/inner.7z"), @"带路径的 7z 识别为归档");
            ok(Z7FileKindForName(@"docs.tar.gz") == Z7FileKindArchive, @"tar.gz 归档类型");
            ok(!Z7FileKindIsArchiveName(@"report.pdf") && !Z7FileKindIsArchiveName(@"photo.png"),
               @"非归档扩展名不误判");
            ok(!Z7FileKindIsArchiveName(@"noext") && !Z7FileKindIsArchiveName(@""),
               @"无扩展名不误判为归档");
            ok(Z7FileKindForName(@"song.FLAC") == Z7FileKindAudio, @"音频识别（大小写不敏感）");
            ok(Z7FileKindForName(@"clip.mkv") == Z7FileKindVideo, @"视频识别");
            ok(Z7FileKindForName(@"notes.m4a") == Z7FileKindAudio, @"m4a 归音频");
            ok(Z7FileKindIsMediaPreviewable(Z7FileKindAudio) &&
               Z7FileKindIsMediaPreviewable(Z7FileKindVideo) &&
               !Z7FileKindIsMediaPreviewable(Z7FileKindImage),
               @"只有音视频可媒体预览");
            Z7HoverPayload *mp = Z7HoverPayloadMakeMedia(@"clip.mp4", @"1.2 MB · 2026-01-01",
                                        [NSURL fileURLWithPath:@"/tmp/clip.mp4"]);
            ok(mp.kind == Z7HoverPreviewKindMedia && mp.mediaURL != nil && mp.mediaIsVideo,
               @"视频 payload：媒体类型 + URL + 视频形态");
            Z7HoverPayload *ap = Z7HoverPayloadMakeMedia(@"song.mp3", @"3.1 MB",
                                        [NSURL fileURLWithPath:@"/tmp/song.mp3"]);
            ok(!ap.mediaIsVideo, @"音频 payload 高度形态与视频区分");

            // 包内改写门禁：分卷识别 + 可改写格式白名单
            ok(Z7FileKindIsSplitVolumeName(@"bk.7z.001") &&
               Z7FileKindIsSplitVolumeName(@"BK.ZIP.012") &&
               Z7FileKindIsSplitVolumeName(@"film.part1.rar") &&
               Z7FileKindIsSplitVolumeName(@"set.z01") &&
               Z7FileKindIsSplitVolumeName(@"set.r00"),
               @"分卷各段形态全部识别（.001 / .part1.rar / .z01 / .r00）");
            ok(!Z7FileKindIsSplitVolumeName(@"photo.jpg") &&
               !Z7FileKindIsSplitVolumeName(@"v1.0.1.zip") &&
               !Z7FileKindIsSplitVolumeName(@"movie.mkv") &&
               !Z7FileKindIsSplitVolumeName(@"plain.rar") &&
               !Z7FileKindIsSplitVolumeName(@"notes.001.txt"),
               @"普通文件名里的数字与序号不误判为分卷");
            ok(Z7FileKindSupportsWriteback(@"a.7z") && Z7FileKindSupportsWriteback(@"B/空格 .ZIP") &&
               Z7FileKindSupportsWriteback(@"x/tar.pkg.tar") && Z7FileKindSupportsWriteback(@"w.wim"),
               @"可改写格式：7z / zip / tar / wim");
            ok(!Z7FileKindSupportsWriteback(@"docs.tar.gz") && !Z7FileKindSupportsWriteback(@"a.tgz") &&
               !Z7FileKindSupportsWriteback(@"iso.iso") && !Z7FileKindSupportsWriteback(@"install.dmg") &&
               !Z7FileKindSupportsWriteback(@"disk.rar") && !Z7FileKindSupportsWriteback(@"stream.xz") &&
               !Z7FileKindSupportsWriteback(@"bk.7z.001"),
               @"单流压缩 / 镜像 / rar / 分卷一律拒绝改写");

            // 判定只看名字：这里用位图表示冒充 .png，验的是「图片字节 -> 图片载荷」
            NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
                initWithBitmapDataPlanes:NULL pixelsWide:2 pixelsHigh:2
                             bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
                              isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace
                               bytesPerRow:0 bitsPerPixel:0];
            NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(2, 2)];
            if (rep) [img addRepresentation:rep];
            NSData *imgData = img.TIFFRepresentation;
            Z7HoverPayload *pi = Z7HoverPayloadMake(@"a.png", @"4 B", imgData, NO);
            ok(pi.kind == Z7HoverPreviewKindImage && pi.image != nil,
               @"图片字节给出图片载荷");

            NSData *txt = [@"hello" dataUsingEncoding:NSUTF8StringEncoding];
            Z7HoverPayload *pt = Z7HoverPayloadMake(@"a.txt", @"5 B", txt, NO);
            ok(pt.kind == Z7HoverPreviewKindText && [pt.text isEqualToString:@"hello"],
               @"文本字节给出文本载荷");

            // 扩展名说它是 txt，内容却是二进制：不能糊一屏乱码上去。
            uint8_t bin[8] = {0x7f, 0x45, 0x4c, 0x00, 0x01, 0x02, 0x03, 0x04};
            Z7HoverPayload *pb = Z7HoverPayloadMake(@"a.txt", @"8 B",
                                                    [NSData dataWithBytes:bin length:8], NO);
            ok(pb.kind == Z7HoverPreviewKindInfo, @"含 NUL 的内容不硬当文本渲染");

            Z7HoverPayload *pl = Z7HoverPayloadMake(@"huge.log", @"3 MB", nil, YES);
            ok(pl.kind == Z7HoverPreviewKindInfo, @"超限条目降级为信息卡");

            NSMutableString *longText = [NSMutableString string];
            for (int i = 0; i < 5000; i++) [longText appendString:@"x"];
            Z7HoverPayload *pLong = Z7HoverPayloadMake(@"big.log", @"5 KB",
                [longText dataUsingEncoding:NSUTF8StringEncoding], NO);
            ok(pLong.kind == Z7HoverPreviewKindText &&
               pLong.text.length >= 1400 && pLong.text.length <= 1502 &&
               [pLong.text hasSuffix:@"…"],
               @"超长文本截断并加省略号");
        }

        printf("\n== Q. Flow 决策 ==\n");
        {
            Z7FlowItem *(^item)(NSString *, BOOL) = ^Z7FlowItem *(NSString *name, BOOL isDir) {
                return [Z7FlowItem itemWithName:name path:name index:0 isDirectory:isDir];
            };

            ok(Z7FlowDecide(@[]) == Z7FlowActionNone, @"无选中：不给主动作");
            ok(Z7FlowDecide(@[item(@"notes.md", NO)]) == Z7FlowActionOpenWithDefaultApp,
               @"文本：用默认应用打开");
            ok(Z7FlowDecide(@[item(@"photo.png", NO)]) == Z7FlowActionOpenWithDefaultApp,
               @"图片：用默认应用打开");
            ok(Z7FlowDecide(@[item(@"data.bin", NO)]) == Z7FlowActionExtract,
               @"未知类型：解压");
            ok(Z7FlowDecide(@[item(@"folder", YES)]) == Z7FlowActionExtract,
               @"普通目录：解压");
            ok(Z7FlowDecide(@[item(@"Foo.app", YES)]) == Z7FlowActionInstallApp,
               @".app：安装应用");
            ok(Z7FlowDecide(@[item(@"Foo.ttf", NO)]) == Z7FlowActionInstallFont,
               @"字体：安装字体");
            ok(Z7FlowDecide(@[item(@"a.txt", NO), item(@"b.txt", NO)]) == Z7FlowActionExtractAll,
               @"多选：全部解压");

            BOOL allTitled = YES;
            for (NSInteger k = Z7FlowActionInstallApp; k <= Z7FlowActionExtractAll; k++) {
                if (Z7FlowActionTitle((Z7FlowActionKind)k).length == 0 ||
                    Z7FlowActionSymbol((Z7FlowActionKind)k).length == 0) allTitled = NO;
            }
            ok(allTitled, @"每个 Flow 动作都有标题与 SF Symbol");
        }

        printf("\n== R. 用途预设与 Windows 命名体检 ==\n");
        {
            Z7CompressionOptions *o = [[Z7CompressionOptions alloc] init];
            o.format = @"tar"; o.level = 1; o.excludeMacJunk = NO; o.solid = NO;

            Z7PurposePresetApply(Z7PurposePresetWindows, o);
            ok([o.format isEqualToString:@"zip"] &&
               [o.method isEqualToString:@"Deflate"] &&
               o.excludeMacJunk && o.level == 5 && !o.solid,
               @"Windows 预设：zip + Deflate + 清理资源文件");

            Z7PurposePresetApply(Z7PurposePresetLinuxServer, o);
            ok([o.format isEqualToString:@"tar.gz"] && o.excludeMacJunk,
               @"Linux 预设：tar.gz + 清理资源文件");

            Z7PurposePresetApply(Z7PurposePresetArchiveBackup, o);
            ok([o.format isEqualToString:@"7z"] && o.level == 9 && o.solid && !o.excludeMacJunk,
               @"存档预设：7z 最高压缩 + 固实 + 保留元信息");

            o.format = @"zip";
            Z7PurposePresetApply(Z7PurposePresetCustom, o);
            ok([o.format isEqualToString:@"zip"], @"「自定义」不改动任何参数");
            ok(Z7PurposePresetTitle(Z7PurposePresetWindows).length > 0 &&
               Z7PurposePresetDetail(Z7PurposePresetArchiveBackup).length > 0,
               @"预设标题与说明可读");

            ok(Z7WindowsNameProblems(@"报告-2026.pdf") == Z7WindowsNameProblemNone,
               @"合法中文名无问题");
            ok((Z7WindowsNameProblems(@"a<b>.txt") & Z7WindowsNameProblemIllegalCharacter) != 0,
               @"检出非法字符 < >");
            ok((Z7WindowsNameProblems(@"CON.txt") & Z7WindowsNameProblemReservedName) != 0,
               @"CON.txt 是 Windows 保留名");
            ok((Z7WindowsNameProblems(@"com3") & Z7WindowsNameProblemReservedName) != 0,
               @"com3 是保留名（大小写不敏感）");
            ok((Z7WindowsNameProblems(@"name.") & Z7WindowsNameProblemTrailingDotOrSpace) != 0,
               @"结尾的点会被 Windows 静默去掉");
            ok((Z7WindowsNameProblems(@"name ") & Z7WindowsNameProblemTrailingDotOrSpace) != 0,
               @"结尾的空格会被 Windows 静默去掉");
            ok((Z7WindowsNameProblems(@"a\nb") & Z7WindowsNameProblemControlCharacter) != 0,
               @"控制字符单独归类");
            ok((Z7WindowsNameProblems(@"") & Z7WindowsNameProblemEmpty) != 0, @"空文件名");

            ok([Z7WindowsNameSuggestion(@"a<b>.txt") isEqualToString:@"a_b_.txt"],
               @"非法字符换成下划线");
            ok([Z7WindowsNameSuggestion(@"CON.txt") isEqualToString:@"_CON.txt"],
               @"保留名前加下划线");
            ok([Z7WindowsNameSuggestion(@"name. ") isEqualToString:@"name"],
               @"去掉结尾的点与空格");
            ok([Z7WindowsNameSuggestion(@"") isEqualToString:@"untitled"],
               @"空名给出占位名");

            // 弹窗里写着「建议改为」，那个建议就必须真能通过体检——否则等于骗人。
            ok(Z7WindowsNameProblems(Z7WindowsNameSuggestion(@"a<b>.txt")) == Z7WindowsNameProblemNone &&
               Z7WindowsNameProblems(Z7WindowsNameSuggestion(@"CON.txt")) == Z7WindowsNameProblemNone &&
               Z7WindowsNameProblems(Z7WindowsNameSuggestion(@"name. ")) == Z7WindowsNameProblemNone,
               @"建议名本身能通过体检");
        }

        printf("\n== S. 贴边定位几何 ==\n");
        {
            NSRect screen = NSMakeRect(0, 0, 1000, 800);

            NSRect r1 = Z7HoverPanelFrame(NSMakeSize(320, 220), NSMakePoint(500, 400), screen);
            ok(RectEq(r1, NSMakeRect(516, 164, 320, 220)),
               @"常规位置：浮窗贴光标右下 16pt");

            NSRect r2 = Z7HoverPanelFrame(NSMakeSize(320, 220), NSMakePoint(950, 400), screen);
            ok(RectEq(r2, NSMakeRect(614, 164, 320, 220)),
               @"靠右边缘：翻到光标左侧");

            NSRect r3 = Z7HoverPanelFrame(NSMakeSize(320, 220), NSMakePoint(500, 60), screen);
            ok(RectEq(r3, NSMakeRect(516, 76, 320, 220)),
               @"靠下边缘：翻到光标上方");

            NSRect tiny = NSMakeRect(0, 0, 200, 120);
            NSRect r4 = Z7HoverPanelFrame(NSMakeSize(320, 220), NSMakePoint(100, 60), tiny);
            ok(RectEq(r4, NSMakeRect(0, 0, 320, 220)),
               @"屏幕比浮窗还小：贴左下，不出现负坐标");

            NSRect w = Z7WindowFrameNearPoint(NSMakeSize(560, 420), NSMakePoint(500, 400), screen);
            // 右侧放不下（500+12+560 > 1000）翻到左边得 -72，再夹进可视区 → 0；
            // 下方放不下翻到上方得 412，顶边 832 超出 800，再夹回 380。
            ok(RectEq(w, NSMakeRect(0, 380, 560, 420)),
               @"窗口就近弹出：放不下时先翻转、再夹进可视区");
        }

        printf("\n== T. 列表悬停通道 ==\n");
        {
            NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 400, 300)
                                                        styleMask:NSWindowStyleMaskBorderless
                                                          backing:NSBackingStoreBuffered
                                                            defer:NO];
            Z7OutlineView *ov = [[Z7OutlineView alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
            [win.contentView addSubview:ov];

            TestHoverDelegate *del = [[TestHoverDelegate alloc] init];
            ov.hoverDelegate = del;

            NSEvent *e = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                            location:NSMakePoint(30, 30)
                                       modifierFlags:0
                                           timestamp:0
                                        windowNumber:win.windowNumber
                                             context:nil
                                         eventNumber:0
                                          clickCount:0
                                            pressure:0];
            [ov mouseMoved:e];
            ok(del.calls == 1 && del.lastRow == -1,
               @"mouseMoved: 到达 hoverDelegate（空表返回 -1）");

            [ov mouseExited:e];
            ok(del.endCalls == 1, @"mouseExited: 通知收起浮窗");
        }

        printf("\n== U. 悬浮预览调度 ==\n");
        {
            TestHoverClock *clock = [[TestHoverClock alloc] init];
            TestHoverPresenter *presenter = [[TestHoverPresenter alloc] init];
            __block uint32_t requested = UINT32_MAX;

            Z7HoverPreviewController *c = [[Z7HoverPreviewController alloc]
                initWithPresenter:presenter
                         provider:^NSData *(uint32_t index, NSUInteger maxBytes, BOOL *tooLarge) {
                requested = index;
                return [@"hi" dataUsingEncoding:NSUTF8StringEncoding];
            }];
            c.scheduler = ^id(NSTimeInterval delay, dispatch_block_t work) {
                dispatch_block_t token = [work copy];
                [clock.blocks addObject:token];
                [clock.delays addObject:@(delay)];
                return token;
            };
            c.canceller = ^(id token) {
                NSUInteger i = [clock.blocks indexOfObjectIdenticalTo:token];
                if (i != NSNotFound) [clock.blocks removeObjectAtIndex:i];
            };

            Z7HoverTarget t = {7, NO, YES};
            [c hoverTarget:t name:@"a.txt" detail:@"2 B" row:2 atPoint:NSMakePoint(100, 100)];
            ok(clock.blocks.count == 1 && fabs(clock.delays.firstObject.doubleValue - 1.0) < 0.001,
               @"首次悬停排期 1.0s");
            ok(presenter.shows == 0, @"排期期间不弹窗");

            [clock fireAll];
            PumpMainRunLoop(0.3);
            ok(presenter.shows == 1 && requested == 7, @"到时取数并展示");
            ok([presenter.lastPayload.title isEqualToString:@"a.txt"], @"载荷标题为文件名");

            [clock.blocks removeAllObjects];
            [clock.delays removeAllObjects];
            Z7HoverTarget t2 = {8, NO, YES};
            [c hoverTarget:t2 name:@"b.txt" detail:@"2 B" row:3 atPoint:NSMakePoint(120, 100)];
            ok(clock.blocks.count == 1 && fabs(clock.delays.firstObject.doubleValue - 0.08) < 0.001,
               @"已有浮窗时切换文件用 0.08s 防抖");

            [clock fireAll];
            PumpMainRunLoop(0.3);
            ok(presenter.shows == 2 && requested == 8, @"切换后展示的是新文件");

            [clock.blocks removeAllObjects];
            [clock.delays removeAllObjects];
            [c endHover];
            ok(clock.blocks.count == 1 && fabs(clock.delays.firstObject.doubleValue - 0.15) < 0.001,
               @"离开 0.15s 后收起");
            [clock fireAll];
            ok(presenter.hides == 1 && !presenter.visible, @"到时真正收起");

            [clock.blocks removeAllObjects];
            [clock.delays removeAllObjects];
            Z7HoverTarget dir = {9, YES, YES};
            [c hoverTarget:dir name:@"folder" detail:@"" row:4 atPoint:NSMakePoint(50, 50)];
            ok(clock.blocks.count == 0, @"目录不参与悬停预览");

            // 快速划过多行：只有最后停留的那一行允许弹出来。
            [clock.blocks removeAllObjects];
            [clock.delays removeAllObjects];
            Z7HoverTarget a = {10, NO, YES};
            [c hoverTarget:a name:@"c.txt" detail:@"" row:5 atPoint:NSMakePoint(60, 60)];
            Z7HoverTarget b = {11, NO, YES};
            [c hoverTarget:b name:@"d.txt" detail:@"" row:6 atPoint:NSMakePoint(70, 60)];
            // 同一行内继续移动：不得重新计时，否则浮窗永远弹不出来。
            [c hoverTarget:b name:@"d.txt" detail:@"" row:6 atPoint:NSMakePoint(75, 60)];
            ok(clock.blocks.count == 1, @"同一时刻只有一个待触发的悬停请求");

            [clock fireAll];
            PumpMainRunLoop(0.3);
            ok(presenter.shows == 3 && requested == 11, @"只展示最后停留的那一行");
        }


        printf("\n== V. 面包屑与尺寸文本 ==\n");
        {
            NSArray<NSArray<NSString *> *> *root = Z7CrumbsForPath(@"照片集.zip", @"");
            ok(root.count == 1, @"根目录只有一项面包屑");
            ok([root[0][0] isEqualToString:@"照片集.zip"] && [root[0][1] isEqualToString:@""],
               @"根面包屑的显示名是归档名、路径为空");

            NSArray<NSArray<NSString *> *> *deep = Z7CrumbsForPath(@"照片集.zip", @"照片集/自然");
            ok(deep.count == 3, @"两级目录给出三段面包屑");
            ok([deep[1][0] isEqualToString:@"照片集"] && [deep[1][1] isEqualToString:@"照片集"],
               @"第一段路径就是目录名");
            ok([deep[2][0] isEqualToString:@"自然"] && [deep[2][1] isEqualToString:@"照片集/自然"],
               @"最后一段携带完整路径（点击它要能直接跳过去）");

            // 末尾斜杠：有些归档的目录条目带 '/', 不能因此多出一段空面包屑。
            NSArray<NSArray<NSString *> *> *slash = Z7CrumbsForPath(@"a.zip", @"x/y/");
            ok(slash.count == 3, @"末尾斜杠不产生空段");

            ok([Z7FormatBytes(881) isEqualToString:@"881 B"], @"小于 1 KB 用字节");
            ok([Z7FormatBytes(1024) isEqualToString:@"1.0 KB"], @"1 KB 保留一位小数");
            ok([Z7FormatBytes(1024 * 200) isEqualToString:@"200 KB"], @"两位以上整数 KB 不带小数");
            ok([Z7FormatBytes(523ull * 1024 * 1024) isEqualToString:@"523 MB"], @"MB 量级");
            ok([Z7FormatBytes((unsigned long long)(5.8 * 1024 * 1024)) isEqualToString:@"5.8 MB"],
               @"个位数 MB 保留一位小数（与列表右侧一致）");

            // 服务名一旦改动，旧密码条目就再也读不到——这也是断言它的理由。
            ok([Z7KeychainServiceName() isEqualToString:@"org.7-zip.macos"],
               @"钥匙串服务名与 App 标识一致");
        }

        printf("\n== W. 首页（欢迎窗口）==\n");
        {
            Z7WelcomeController *wc = [[Z7WelcomeController alloc] init];
            NSWindow *w = wc.window;
            ok(w != nil, @"欢迎窗口能创建");
            ok(fabs(NSWidth(w.frame) - 561.0) < 0.5 && fabs(NSHeight(w.frame) - 391.0) < 0.5,
               @"窗口尺寸 561×391（截图实测）");
            ok((w.styleMask & NSWindowStyleMaskFullSizeContentView) &&
               !(w.styleMask & NSWindowStyleMaskResizable),
               @"内容延伸进标题栏（无标题栏观感）且固定尺寸");
            ok(w.titleVisibility == NSWindowTitleHidden && w.titlebarAppearsTransparent,
               @"标题条透明、标题文字隐藏——红绿灯浮在渐变上");

            Z7WelcomeView *v = wc.welcomeView;
            ok(v != nil, @"内容视图已挂上");
            ok([v.headlineText isEqualToString:@"拖入文件以创建压缩包"],
               @"大标题文案与正版一致");
            ok([v respondsToSelector:@selector(onOpen)] &&
               [v respondsToSelector:@selector(onCreate)] &&
               [v respondsToSelector:@selector(onDropURLs)] &&
               [v respondsToSelector:@selector(onSettings)],
               @"四个回调（打开 / 创建 / 拖放 / 齿轮）都在位");

            // 拖放注册：首页整窗接受文件拖入，漏注册的表现是「拖上去没反应」。
            NSArray<NSPasteboardType> *types = v.registeredDraggedTypes;
            ok([types containsObject:NSPasteboardTypeFileURL], @"已注册文件 URL 拖放");

            // 两枚胶囊的文字与配色角色：白「打开压缩包」+ 紫「创建压缩包」。
            // 它们装在 NSStackView 里，要沿子树找，不能只看直接子视图。
            NSMutableArray<Z7PillButton *> *found = [NSMutableArray array];
            NSMutableArray<NSView *> *todo2 = [NSMutableArray arrayWithObject:v];
            while (todo2.count) {
                NSView *sv = todo2.firstObject;
                [todo2 removeObjectAtIndex:0];
                if ([sv isKindOfClass:Z7PillButton.class]) [found addObject:(Z7PillButton *)sv];
                for (NSView *k in sv.subviews) [todo2 addObject:k];
            }
            ok(found.count == 2, @"底部恰好两枚胶囊");
            if (found.count == 2) {
                Z7PillButton *white = found[0].tinted ? found[1] : found[0];
                Z7PillButton *purple = found[0].tinted ? found[0] : found[1];
                ok(!white.tinted && [white.title isEqualToString:@"打开压缩包"],
                   @"白色胶囊是「打开压缩包」");
                ok(purple.tinted && [purple.title isEqualToString:@"创建压缩包"],
                   @"紫色胶囊是「创建压缩包」");
            }

            // 数「高 44」的约束：约束挂在按钮自身，要沿子树走一遍，不依赖窗口布局。
            NSUInteger h44 = 0;
            NSMutableArray<NSView *> *todo = [NSMutableArray arrayWithObject:v];
            while (todo.count) {
                NSView *sv = todo.firstObject;
                [todo removeObjectAtIndex:0];
                for (NSLayoutConstraint *c in sv.constraints) {
                    if (c.firstAttribute == NSLayoutAttributeHeight &&
                        fabs(c.constant - 44.0) < 0.5) h44++;
                }
                for (NSView *k in sv.subviews) [todo addObject:k];
            }
            ok(h44 == 2, @"两枚胶囊各有一条 44pt 高度约束");

            // 窗口控制器能接住齿轮菜单与关闭回调。
            __block BOOL menuCalled = NO;
            wc.settingsMenu = ^{ menuCalled = YES; return [NSMenu new]; };
            ok(wc.settingsMenu != nil, @"齿轮菜单块可设置");
            [wc.window close];   // 没显示过，close 不触发 onWindowClose（windowWillClose 未发生）
            ok(wc.onWindowClose == nil, @"未设置关闭回调时不误触");
        }

        printf("\n== S. 设置窗口与浮层设置 ==\n");
        {
            // 文件盒：入盒拷贝、重名避让、移除清空、拖出数据。
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *src = [work stringByAppendingPathComponent:@"boxsrc.txt"];
            [@"file box payload" writeToFile:src atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            Z7FileBoxController *box = Z7FileBoxController.shared;
            [box clear];   // 从干净状态开始（共享单例）
            NSUInteger n0 = box.items.count;
            ok([box addURLs:@[[NSURL fileURLWithPath:src]]] == 1, @"入盒 1 个文件");
            ok(box.items.count == n0 + 1, @"入盒后条目 +1");
            ok([box.items.lastObject.fileURL.path hasPrefix:[Z7FileBoxController storeDirectory]],
               @"盒内文件在受管存储目录");
            ok(![box.items.lastObject.fileURL.path isEqualToString:src],
               @"盒内是拷贝，不是引用原路径");
            // 重名避让：同名文件再入盒应生成「xxx 2.txt」而不是报错或覆盖。
            ok([box addURLs:@[[NSURL fileURLWithPath:src]]] == 1, @"同名文件可再次入盒");
            ok(box.items.count == n0 + 2, @"重名入盒后 +2");
            ok(![box.items[box.items.count - 2].displayName isEqualToString:
                 box.items.lastObject.displayName], @"重名条目显示名不同");
            // 拖出数据：能写成文件 URL pasteboard 数据。
            NSData *pb = box.items.lastObject.dragPasteboardData;
            ok(pb.length > 0, @"拖出条目有 pasteboard 数据");
            ok([box.items.lastObject conformsToProtocol:@protocol(NSPasteboardWriting)] &&
               [[box.items.lastObject writableTypesForPasteboard:nil]
                   containsObject:NSPasteboardTypeFileURL],
               @"条目实现 NSPasteboardWriting（拖出去是拷贝文件）");
            // 目录不入盒。
            ok([box addURLs:@[[NSURL fileURLWithPath:work]]] == 0, @"目录被拒绝入盒");
            [box clear];
            ok(box.items.count == 0, @"清空后条目归零");

            // 详情面板：图标模式与预览模式共用一组宽高约束，两种模式间只改常量。
            // 预览图占 92pt（104 卡片留 6pt 边距），图标回 76pt——写死成两套
            // 约束来回加减是「约束冲突风暴」的常见来源，这里断言只有一套。
            Z7DetailPane *pane = [[Z7DetailPane alloc] initWithFrame:NSMakeRect(0, 0, 200, 400)];
            [pane showIcon:[NSImage imageNamed:NSImageNameFolder]
                     title:@"a.png" kind:@"图片" rows:@[ @[@"大小", @"1.2 MB"] ]];
            ok(pane.previewImage == nil, @"showIcon 后处于图标模式（previewImage 为 nil）");
            NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(64, 64)];
            [pane setPreviewImage:img];
            ok(pane.previewImage == img, @"预览图模式生效");
            [pane setPreviewImage:nil];
            ok(pane.previewImage == nil, @"回图标模式");
            [pane clear];
            ok(pane.previewImage == nil, @"clear 后仍是图标模式");

            // 归一化：未知标识丢弃、动作重复保留首次、缺口按 canonical 顺序补齐、
            // 再补「隐藏」。设置界面与 Mini 必须走同一条规则，这里断言它。
            BOOL (^eq)(NSArray *, NSArray *) = ^BOOL(NSArray *a, NSArray *b) { return [a isEqualToArray:b]; };
            ok(eq(Z7MiniFooterNormalizeLayout(@[@"close", @"pin", @"expand"]),
                  (@[ @"close", @"pin", @"expand" ])), @"合法布局原样通过");
            ok(eq(Z7MiniFooterNormalizeLayout(@[@"bogus"]), (@[ @"close", @"pin", @"expand" ])),
               @"未知标识丢弃后补出厂数");
            ok(eq(Z7MiniFooterNormalizeLayout(@[@"pin", @"pin", @"close"]),
                  (@[ @"pin", @"close", @"expand" ])), @"重复动作保留首次，缺口补齐");
            ok(eq(Z7MiniFooterNormalizeLayout(@[@"none", @"none"]),
                  (@[ @"none", @"close", @"pin" ])), @"隐藏槽占位，动作补在后面");
            ok(eq(Z7MiniFooterNormalizeLayout(@[@"expand", @"close", @"pin", @"close"]),
                  (@[ @"expand", @"close", @"pin" ])), @"超出三槽的尾部截断");

            // 持久化往返 + 通知广播。
            __block BOOL notified = NO;
            id obs = [NSNotificationCenter.defaultCenter
                      addObserverForName:Z7MiniFooterDidChangeNotification object:nil
                                  queue:nil usingBlock:^(NSNotification *n) { notified = YES; }];
            Z7MiniFooterSetLayout(@[@"expand", @"pin", @"close"]);
            ok(notified, @"布局变更广播 Z7MiniFooterDidChangeNotification");
            ok(eq(Z7MiniFooterLayout(), (@[ @"expand", @"pin", @"close" ])),
               @"布局写盘后读回一致");
            // 恢复出厂：清键后应回到 ✕ / 图钉 / 放大。
            NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
            [d removeObjectForKey:@"Z7MiniFooterLeft"];
            [d removeObjectForKey:@"Z7MiniFooterMiddle"];
            [d removeObjectForKey:@"Z7MiniFooterRight"];
            ok(eq(Z7MiniFooterLayout(), (@[ @"close", @"pin", @"expand" ])),
               @"清空 defaults 回出厂顺序");
            [NSNotificationCenter.defaultCenter removeObserver:obs];

            // 悬停预览开关：默认开，关掉后读回 NO，恢复原状。
            BOOL origHover = Z7HoverPrefEnabled();
            Z7HoverPrefSetEnabled(NO);
            ok(!Z7HoverPrefEnabled(), @"关闭悬停预览后读回 NO");
            Z7HoverPrefSetEnabled(origHover);
            ok(Z7HoverPrefEnabled() == origHover, @"恢复原设置");

            // 设置窗口本体：固定尺寸、标题、三个四项弹出按钮、悬浮预览复选框。
            Z7SettingsController *sc = [Z7SettingsController sharedController];
            ok(sc.window != nil, @"设置窗口能创建（单例）");
            ok([sc.window.title isEqualToString:@"设置"], @"窗口标题「设置」");
            ok(!(sc.window.styleMask & NSWindowStyleMaskResizable),
               @"设置窗口固定尺寸（无可缩放内容）");
            NSMutableArray<NSPopUpButton *> *pops = [NSMutableArray array];
            NSMutableArray<NSButton *> *checks = [NSMutableArray array];
            NSMutableArray<NSView *> *todo3 = [NSMutableArray arrayWithObject:sc.window.contentView];
            while (todo3.count) {
                NSView *sv = todo3.firstObject;
                [todo3 removeObjectAtIndex:0];
                if ([sv isKindOfClass:NSPopUpButton.class]) [pops addObject:(NSPopUpButton *)sv];
                if ([sv isKindOfClass:NSButton.class]) [checks addObject:(NSButton *)sv];
                for (NSView *k in sv.subviews) [todo3 addObject:k];
            }
            ok(pops.count == 3, @"三个槽位弹出按钮");
            BOOL allFour = pops.count == 3;
            for (NSPopUpButton *p in pops) if (p.itemArray.count != 4) allFour = NO;
            ok(allFour, @"每个槽位都有 关闭/图钉/放大/隐藏 四项");
            // 悬浮预览复选框：窗口里有两个 NSButton（复选框 + 恢复默认），
            // 按标题找复选框，不按数量。
            NSButton *hoverCheck = nil;
            for (NSButton *b in checks)
                if ([b.title isEqualToString:@"悬停条目时显示预览"]) hoverCheck = b;
            ok(hoverCheck != nil, @"悬浮预览复选框在位");
        }

        printf("\n== P2. 密码本与钥匙串清单 ==\n");
        {
            // 钥匙串清单：存一条 → 列表里要有；删掉 → 列表里消失。
            // 用仓库临时目录当账户名，不污染真实归档的记忆。
            NSString *acct = [work stringByAppendingPathComponent:@"vault-sample.7z"];
            Z7KeychainForgetPassword(acct);
            ok(Z7KeychainStorePassword(acct, @"p@ss-w0rd"), @"写入示例密码");
            NSArray *all = Z7KeychainAllAccounts();
            BOOL listed = [all containsObject:acct];
            ok(listed, @"存过的账户出现在清单里");
            if (listed) {
                ok([Z7KeychainLoadPassword(acct) isEqualToString:@"p@ss-w0rd"],
                   @"清单条目能读回密码");
            }
            Z7KeychainForgetPassword(acct);
            ok(![Z7KeychainAllAccounts() containsObject:acct], @"忘记后从清单消失");

            // 密码本窗口：结构 + 可注入鉴权下的拷贝逻辑。
            Z7PasswordVaultController *vault = [Z7PasswordVaultController sharedController];
            ok(vault.window != nil, @"密码本窗口能创建（单例）");
            ok([vault.window.title isEqualToString:@"密码本"], @"窗口标题「密码本」");
            __block BOOL authAsked = NO;
            vault.authGate = ^(NSString *reason, void (^done)(BOOL)) {
                authAsked = YES;
                done(YES);
            };
            [vault copyPasswordForRow:-1];   // 无选中：不应触发鉴权也不应崩
            ok(!authAsked, @"无选中时拷贝不触发鉴权");
            // 注入鉴权闸：选中有效行拷贝必须先过闸（密码本的核心承诺）。
            Z7KeychainStorePassword(acct, @"p@ss-w0rd");
            NSArray *rows = Z7KeychainAllAccounts();
            vault.authGate = ^(NSString *reason, void (^done)(BOOL)) { authAsked = YES; done(YES); };
            [vault showVaultAndActivate];   // 公开入口，内部会刷新账户表
            NSInteger r = -1;
            for (NSInteger i = 0; i < (NSInteger)Z7KeychainAllAccounts().count; i++)
                if ([Z7KeychainAllAccounts()[(NSUInteger)i] isEqualToString:acct]) r = i;
            if (r >= 0) {
                [NSPasteboard.generalPasteboard clearContents];
                [vault copyPasswordForRow:r];
                ok(authAsked, @"有效行拷贝先过鉴权闸");
                NSString *pb = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
                if (pb) ok([pb isEqualToString:@"p@ss-w0rd"], @"鉴权通过后密码进剪贴板");
            }
            Z7KeychainForgetPassword(acct);
            vault.authGate = nil;      // 恢复默认闸（Touch ID）

        }

        printf("\n== I. 错误路径 ==\n");
        NSError *badErr = nil;
        Z7Archive *missing = [Z7Archive openPath:[work stringByAppendingPathComponent:@"nope.7z"]
                                        password:nil callback:cb error:&badErr];
        ok(missing == nil && badErr != nil, @"打开不存在的文件返回 nil 并填充 NSError");
        ok([badErr.domain isEqualToString:Z7ErrorDomain], [NSString stringWithFormat:@"错误域为 %@", badErr.domain]);

        printf("\n================ 汇总 ================\n");
        printf("通过: %d   失败: %d   跳过: %d\n", g_pass, g_fail, g_skip);
        return g_fail == 0 ? 0 : 1;
    }
}
