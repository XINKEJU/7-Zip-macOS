// Z7Temp.h — 进程级临时产物登记表
//
// 为什么从 main.m 里搬出来：Mini 浮层与完整工作区都会把条目解到临时目录
// （预览、拖出、安装、用默认应用打开）。两处各自建临时目录时，退出清理只认得
// 其中一份，另一份会一直留在 /var/folders 里——预览过多少张图就留多少份明文。
//
// 约定：凡是「解到哪里只用一次」的东西，一律经 shared 登记；进程退出（含
// atexit 与 SIGTERM/SIGINT）统一清空。

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface Z7TempRegistry : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *paths;
@property (nonatomic, strong) NSLock *lock;
+ (instancetype)shared;
- (nullable NSString *)newDirectoryWithPrefix:(NSString *)prefix error:(NSError **)error;
- (nullable NSString *)newFileURLForName:(NSString *)name;
- (void)discardPath:(NSString *)p;
- (void)cleanupAll;
@end

NS_ASSUME_NONNULL_END
