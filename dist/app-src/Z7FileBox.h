// Z7FileBox.h — 文件盒：菜单栏常驻暂存架（ArcZip「ArcZip 文件盒」同款）
//
// 拖文件进盒子 → 文件**拷贝**进受管存储（原文件之后删了也不影响盒内这份）→
// 攒着，回头一次性打包或拖出去。跨重启恢复（存储目录 + defaults 记录名单）。
//
// 与 ArcZip 的差别（对齐说明如实标注）：打包走本应用的压缩流程（弹保存面板），
// 没有它在盒子面板里内嵌的格式选择条。

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface Z7FileBoxItem : NSObject <NSPasteboardWriting>
@property (nonatomic, readonly, copy) NSURL *fileURL;      // 受管存储里的实际文件
@property (nonatomic, readonly, copy) NSString *displayName;
@property (nonatomic, readonly, assign) unsigned long long size;
/// 拖出盒子用：把受管文件写成 pasteboard 文件 URL。
@property (nonatomic, readonly, copy) NSData *dragPasteboardData;
@end

@interface Z7FileBoxController : NSObject

+ (instancetype)shared;

/// 显示/隐藏盒子面板（首次调用时创建）。
- (void)togglePanel;

/// 拖放/菜单入口：把文件拷入受管存储并暂存。返回实际入盒数量（重复的会跳过）。
- (NSUInteger)addURLs:(NSArray<NSURL *> *)urls;

/// 当前盒内条目（恢复过的 + 新加的）。
@property (nonatomic, readonly, copy) NSArray<Z7FileBoxItem *> *items;

/// 移除与清空（同时删受管文件）。
- (void)removeItemAtIndex:(NSUInteger)index;
- (void)clear;

/// 「打包…」由持有者接线（走主程序的压缩任务与进度窗）。
@property (nonatomic, copy, nullable) void (^onCompress)(NSArray<NSURL *> *items);

/// 受管存储目录（~/Library/Application Support/7-Zip/FileBox）。测试与自查用。
+ (NSString *)storeDirectory;

@end

NS_ASSUME_NONNULL_END
