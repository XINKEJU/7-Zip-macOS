// Z7HoverPreview.h
//
// 悬浮预览：指针在条目上停留约 1 秒，就地弹出小浮窗显示内容，不打开新窗口、
// 不落盘、不打断当前操作。
//
// 分工：
//   * 判定与调度（本文件的主体，可在测试里逐条断言）—— 什么时候该弹、弹什么、
//     切到另一个文件时旧请求怎么作废；
//   * 呈现（Z7HoverPreviewPanel）—— 只负责把 payload 画出来并贴到光标旁。
// 拆开的理由很实际：调度错了只会表现为「偶尔闪一下旧文件的内容」，这种时序
// 缺陷没有窗口就抓不到，必须让状态机脱离 UI 可测。

#import <Cocoa/Cocoa.h>
#import "Z7FileKind.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, Z7HoverPreviewKind) {
    Z7HoverPreviewKindInfo = 0,   // 无法内联渲染：只给名称与元信息
    Z7HoverPreviewKindImage,
    Z7HoverPreviewKindText,
    Z7HoverPreviewKindMedia,      // 音频 / 视频：浮窗里直接播放
};

@interface Z7HoverPayload : NSObject
@property (nonatomic, readonly) Z7HoverPreviewKind kind;
@property (nonatomic, readonly, copy) NSString *title;
@property (nonatomic, readonly, copy) NSString *detail;
@property (nonatomic, readonly, copy, nullable) NSString *text;
@property (nonatomic, readonly, strong, nullable) NSImage *image;
/// 仅 Z7HoverPreviewKindMedia：已解到临时目录的媒体文件（生命周期归 Z7TempRegistry）。
@property (nonatomic, readonly, strong, nullable) NSURL *mediaURL;
/// 仅 Z7HoverPreviewKindMedia：按扩展名猜的呈现高度——视频 180pt、音频 72pt。
@property (nonatomic, readonly, assign) BOOL mediaIsVideo;
@end

/// 由已取到的字节构造 payload。data 为 nil 或 tooLarge 时一律降级为信息卡。
/// 文本超过 internal 上限会截断（保留开头，尾部加省略号）。
FOUNDATION_EXPORT Z7HoverPayload *Z7HoverPayloadMake(NSString *title,
                                                     NSString *detail,
                                                     NSData *_Nullable data,
                                                     BOOL tooLarge);

/// 音视频 payload：条目先经 mediaFileProvider 解到临时目录，再把 URL 交进来。
FOUNDATION_EXPORT Z7HoverPayload *Z7HoverPayloadMakeMedia(NSString *title,
                                                          NSString *detail,
                                                          NSURL *mediaURL);

/// 待预览目标。用纯 C 结构而不是直接传 Z7Node：本模块不该知道应用层的树模型。
typedef struct {
    uint32_t index;
    BOOL isDirectory;
    BOOL valid;
} Z7HoverTarget;

@protocol Z7HoverPreviewPresenting <NSObject>
- (void)z7_showHoverPreview:(Z7HoverPayload *)payload atPoint:(NSPoint)screenPoint;
- (void)z7_hideHoverPreview;
- (BOOL)z7_hoverPreviewVisible;
@end

/// 取字节。在后台线程调用；实现方需自行保证引擎调用的串行与线程安全。
/// tooLarge 置 YES 表示「条目本身超过上限」，与「读取失败」是两回事：
/// 前者仍应弹一张信息卡，后者应当安静地不弹。
typedef NSData *_Nullable (^Z7HoverDataProvider)(uint32_t index, NSUInteger maxBytes,
                                                 BOOL *tooLarge);

/// 音视频取文件：把条目解到临时目录并返回 URL（生命周期归 Z7TempRegistry）。
/// 在后台线程调用；返回 nil 时安静地降级为不弹。
typedef NSURL *_Nullable (^Z7HoverMediaFileProvider)(uint32_t index, NSString *fileName);

@interface Z7HoverPreviewController : NSObject

@property (nonatomic) NSTimeInterval initialDelay;   // 默认 1.0
@property (nonatomic) NSTimeInterval switchDelay;    // 默认 0.08
@property (nonatomic) NSTimeInterval hideDelay;      // 默认 0.15
@property (nonatomic) NSUInteger maxBytes;           // 默认 8 MB

/// 音视频条目走这一路（解到文件而不是读进内存）。nil 时音视频条目降级为信息卡。
@property (nonatomic, copy, nullable) Z7HoverMediaFileProvider mediaFileProvider;

@property (nonatomic, readonly) NSInteger hoveredRow;   // 当前正在展示的行，无则 NSNotFound
@property (nonatomic, readonly) NSInteger pendingRow;   // 已排期但尚未展示的行

/// 定时器注入。生产实现用 dispatch_after；测试注入可手动触发的实现，
/// 否则这些时序断言只能靠 sleep，既慢又不稳。
@property (nonatomic, copy, nullable) id _Nullable (^scheduler)(NSTimeInterval delay,
                                                                dispatch_block_t work);
@property (nonatomic, copy, nullable) void (^canceller)(id _Nullable token);

- (instancetype)initWithPresenter:(id<Z7HoverPreviewPresenting>)presenter
                         provider:(nullable Z7HoverDataProvider)provider;

/// 每收到一次 mouseMoved 调用一次。row < 0 或目标为目录时等价于 endHover。
- (void)hoverTarget:(Z7HoverTarget)target
               name:(NSString *)name
             detail:(NSString *)detail
                row:(NSInteger)row
            atPoint:(NSPoint)screenPoint;

/// 指针离开条目区域：延迟收起（期间又回到条目上会被取消）。
- (void)endHover;

/// 立即收起并作废所有在途请求（窗口关闭、滚动、切换归档时用）。
- (void)dismiss;

@end

/// 生产用浮窗：不抢焦点、不吃鼠标事件、贴光标右下。
@interface Z7HoverPreviewPanel : NSPanel <Z7HoverPreviewPresenting>
@end

#pragma mark - 用户开关（设置窗口）

/// 悬停预览的用户开关。关闭后调度入口直接短路，浮窗代码照常编译在位。
FOUNDATION_EXPORT BOOL Z7HoverPrefEnabled(void);
FOUNDATION_EXPORT void Z7HoverPrefSetEnabled(BOOL on);
/// defaults 键，BOOL 型，出厂 YES。
FOUNDATION_EXPORT NSString * const Z7HoverPrefKey;

NS_ASSUME_NONNULL_END
