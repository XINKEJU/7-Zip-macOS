// Z7Temp.m — 进程级临时产物登记表（说明见 Z7Temp.h）

#import "Z7Temp.h"
#import "SevenZipEngineObjC.h"

static Z7TempRegistry *gTempRegistry = nil;

@implementation Z7TempRegistry

+ (instancetype)shared
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gTempRegistry = [[Z7TempRegistry alloc] init];
        gTempRegistry.paths = [NSMutableArray array];
        gTempRegistry.lock = [[NSLock alloc] init];
    });
    return gTempRegistry;
}

- (NSString *)newDirectoryWithPrefix:(NSString *)prefix error:(NSError **)error
{
    NSString *base = NSTemporaryDirectory();
    NSString *tpl = [base stringByAppendingPathComponent:
                     [NSString stringWithFormat:@"%@.XXXXXX", prefix]];
    NSMutableData *buf = [[tpl dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [buf appendBytes:"\0" length:1];
    char *out = mkdtemp((char *)buf.bytes);
    if (!out) {
        if (error) {
            *error = [NSError errorWithDomain:Z7ErrorDomain code:-1 userInfo:
                      @{NSLocalizedDescriptionKey: @"无法创建临时目录"}];
        }
        return nil;
    }
    NSString *dir = [NSString stringWithUTF8String:out];
    [self.lock lock];
    [self.paths addObject:dir];
    [self.lock unlock];
    return dir;
}

- (NSString *)newFileURLForName:(NSString *)name
{
    NSString *dir = [self newDirectoryWithPrefix:@"z7preview" error:NULL];
    if (!dir) return nil;
    return [dir stringByAppendingPathComponent:name];
}

- (void)discardPath:(NSString *)p
{
    if (!p.length) return;
    [self.lock lock];
    [self.paths removeObject:p];
    [self.lock unlock];
    [[NSFileManager defaultManager] removeItemAtPath:p error:NULL];
}

- (void)cleanupAll
{
    [self.lock lock];
    NSArray *copy = [self.paths copy];
    [self.paths removeAllObjects];
    [self.lock unlock];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in copy) {
        [fm removeItemAtPath:p error:NULL];
    }
}

@end
