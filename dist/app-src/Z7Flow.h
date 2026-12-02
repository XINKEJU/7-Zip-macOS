// Z7Flow.h
//
// Flow：随选中内容变化的「下一步」主动作。
//
// 定位不是「再放一个按钮」，而是让界面替用户回答一个问题——选中这个文件之后，
// 最可能想做的是什么？在 DMG 里选中 .app 是安装，选中字体是装字体，选中一张
// 照片是打开看看，其余情况才是解压。
//
// 决策放在纯函数里（Z7FlowDecide），因为它会被「选中项变化」高频调用，且规则
// 一旦写错，表现是按钮点了做错事（例如把 App 当普通文件解压到桌面），
// 必须能逐条断言。

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, Z7FlowActionKind) {
    Z7FlowActionNone = 0,
    Z7FlowActionInstallApp,
    Z7FlowActionInstallFont,
    Z7FlowActionOpenWithDefaultApp,
    Z7FlowActionExtract,
    Z7FlowActionExtractAll,
};

/// 判定所需的字段刻意压到最小：决策不依赖大小、时间、压缩率。
@interface Z7FlowItem : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;      // 归档内路径，用于解压
@property (nonatomic) uint32_t index;
@property (nonatomic) BOOL isDirectory;
+ (instancetype)itemWithName:(NSString *)name
                        path:(NSString *)path
                       index:(uint32_t)index
                 isDirectory:(BOOL)isDirectory;
@end

FOUNDATION_EXPORT Z7FlowActionKind Z7FlowDecide(NSArray<Z7FlowItem *> *items);

FOUNDATION_EXPORT NSString *Z7FlowActionTitle(Z7FlowActionKind kind);
FOUNDATION_EXPORT NSString *Z7FlowActionSymbol(Z7FlowActionKind kind);

NS_ASSUME_NONNULL_END
