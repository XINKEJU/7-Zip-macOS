// Z7FileKind.h
//
// 归档内条目的「粗类型」判定。
//
// 为什么单独成文件：悬浮预览要决定「能不能就地渲染」，Flow 要决定「主动作是
// 安装 / 打开 / 解压」。两处若各写一份扩展名表，必然会出现「预览按图片处理、
// Flow 却按普通文件解压」这类自相矛盾，而且改动时只会改一处。类型判定只有
// 一份定义，调用方各自解释用途。
//
// 判定只看**文件名**，不读内容、不碰磁盘：归档内条目在解压前没有可探测的
// 内容，扩展名是唯一零成本的信息。

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, Z7FileKind) {
    Z7FileKindOther = 0,
    Z7FileKindImage,
    Z7FileKindText,
    Z7FileKindDocument,
    Z7FileKindFont,
    Z7FileKindApplication,   // .app 包（归档内表现为目录）
    Z7FileKindAudio,
    Z7FileKindVideo,
    Z7FileKindArchive,       // zip/7z/tar.* 等：双击应进入下一层而不是外打
};

/// 按扩展名判定类型。name 为末段名称（可含路径，取最后一段）。
/// 大小写不敏感；无扩展名一律 Z7FileKindOther。
FOUNDATION_EXPORT Z7FileKind Z7FileKindForName(NSString *_Nullable name);

/// 名字是否为引擎可读的归档扩展名（嵌套包进入的判定用）。
FOUNDATION_EXPORT BOOL Z7FileKindIsArchiveName(NSString *_Nullable name);

/// 名字是否为分卷压缩包的一段（.7z.001 / .zip.001 / .part1.rar / .z01 / .r00 …）。
/// 分卷的任何一段都不能在包内改写——写回必须整卷重组，半套实现比不做更危险。
FOUNDATION_EXPORT BOOL Z7FileKindIsSplitVolumeName(NSString *_Nullable name);

/// 该归档扩展名是否支持「包内改写」（改名 / 删除 / 替换内容）。
/// 改写要求容器同时具备「条目语义」与「就地更新能力」：
///   * 7z / zip / tar / wim —— 支持引擎走 update 协议，允许；
///   * gzip / xz / zstd / lz4 / brotli / lzip / snappy 等单流压缩 —— 只有
///     一股数据流，没有可寻址的条目，拒绝；
///   * iso / dmg —— 引擎能「创建」镜像（自研写入器），但没有 IOutArchive，
///     无法就地更新，拒绝；
///   * rar —— 只读处理器，拒绝。
FOUNDATION_EXPORT BOOL Z7FileKindSupportsWriteback(NSString *_Nullable name);

/// 按扩展名判定类型。name 为末段名称（可含路径，取最后一段）。
/// 大小写不敏感；无扩展名一律 Z7FileKindOther。
FOUNDATION_EXPORT Z7FileKind Z7FileKindForName(NSString *_Nullable name);

/// 能否在浮窗里就地渲染（图片、文本）。文档类只能给信息卡。
FOUNDATION_EXPORT BOOL Z7FileKindIsInlinePreviewable(Z7FileKind kind);

/// 能否在浮窗里直接播放（音频、视频）。
FOUNDATION_EXPORT BOOL Z7FileKindIsMediaPreviewable(Z7FileKind kind);

NS_ASSUME_NONNULL_END
