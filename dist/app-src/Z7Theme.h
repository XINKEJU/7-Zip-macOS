// Z7Theme.h — 视觉基调与通用组件
//
// 为什么单独成文件：
//   界面里有一批「数值和颜色」被好几个视图同时引用（Mini 浮层、完整工作区、
//   详情面板、底部动作条）。散落在各处时，改一次圆角要翻五个文件，而且必然
//   出现「浮层是 14、面板是 12」这种肉眼能看出但说不清的不一致。
//
// 约定：
//   * 颜色一律走动态色（浅色/深色各一份），不要在调用点写死 RGB。
//   * 组件的尺寸是**设计常量**，不是布局约束的副产物——Mini 的行高必须与
//     工作区列表的行高一致，否则放大/缩小时内容会跳一下。
//   * 这里只放「纯外观」控件，不放任何业务逻辑：带归档语义的东西一律不进本文件，
//     否则 objc-test 就没法脱离界面链接它。

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - 尺寸常量

extern const CGFloat Z7MiniWidth;          // 浮层宽度
extern const CGFloat Z7MiniRowHeight;      // 列表行高（Mini 与工作区共用）
extern const CGFloat Z7MiniHeaderHeight;   // 头部（名称 + 类型/项目数）
extern const CGFloat Z7MiniCrumbHeight;    // 面包屑条
extern const CGFloat Z7MiniFooterHeight;   // 底部工具条
extern const CGFloat Z7DetailPaneWidth;    // 工作区右侧详情面板
extern const CGFloat Z7IconCellSize;       // 图标视图单元格（含文字区）

#pragma mark - 颜色

/// 品牌紫。Flow 主动作、视图切换选中态、图标视图选中环都用它。
NSColor *Z7Accent(void);
/// 详情面板底色（浅紫），对应 ArcZip 右侧那块淡紫面板。
NSColor *Z7PaneTint(void);
/// 面包屑条、工具条这类「比窗口底色略深一层」的底。
NSColor *Z7ChromeTint(void);
/// 行悬停底色。
NSColor *Z7RowHover(void);
/// 行选中底色。列表与图标视图共用，保证两种视图里「选中」是同一个颜色。
NSColor *Z7RowSelection(void);
/// 1px 分隔线（深色下不能直接用 labelColor 压透明度，会发灰）。
NSColor *Z7LineColor(void);
/// 「浮起来的白卡片」底色：Mini 底部三枚圆钮、胶囊条、工具条选中段都用它。
///
/// 不要用 `windowBackgroundColor` 代替：Mini 是毛玻璃面板，窗口底色在它上面
/// 解析出来就是面板自身的灰，画上去等于没画——按钮会变成三个悬空的符号，
/// 用户看不出能不能按（实测像素：面板 #E1E1E1，圆片也是 #E1E1E1）。
/// 也不能用 `whiteColor`：深色模式下整块刺眼。所以给一张明暗两套的卡片色。
NSColor *Z7CardFill(void);

#pragma mark - 符号

/// 取 SF Symbol 并按点数与字重配置。符号不存在时返回 nil——调用点必须能接受
/// nil（本项目要求「符号缺失时降级为文字」，不能出现空白按钮）。
NSImage *Z7Symbol(NSString *name, CGFloat pointSize, NSFontWeight weight);

#pragma mark - 胶囊按钮

/// 底部动作条上的胶囊按钮：图标 + 文字 + 右侧键位提示（⏎ / 空格）。
///
/// 为什么不用 NSButton 的既有 bezel：系统只提供圆角矩形，没有胶囊；而自绘
/// bezel 又要重写整条绘制链。这里的做法是「关掉 bezel，只借它的文字与图标排版，
/// 背景交给图层」——既能拿到胶囊，又保留了按钮的高亮、禁用、键盘焦点行为。
@interface Z7PillButton : NSButton

/// YES 时为紫底白字（Flow 主动作），NO 时为浅底深字（次要动作）。
@property (nonatomic, assign) BOOL tinted;
/// YES 时**不画自己的底**，只画内容（图标 + 文字 + 键帽）。
///
/// 为什么需要它：ArcZip 的底部是一个白色胶囊条，里面并排放「预览 空格」和
/// 「全部解压 ⏎」两段。两个各自带底的胶囊塞进同一个胶囊条会形成「胶囊套胶囊」，
/// 视觉上是两层轮廓。这个开关让按钮退化成内容层，背景交给外层容器。
@property (nonatomic, assign) BOOL flat;
/// 右侧键位提示，如 @"⏎" / @"空格"；nil 表示不显示。画成独立的小灰键帽。
@property (nonatomic, copy, nullable) NSString *keyHint;

+ (instancetype)pill:(NSString *)title
              symbol:(nullable NSString *)symbol
                 key:(nullable NSString *)key;

/// 动态改标题与图标（Flow 按钮随选中内容变化，不能重建按钮——重建会丢焦点）。
- (void)setTitle:(NSString *)title symbol:(nullable NSString *)symbol;
@end

#pragma mark - 圆形图标按钮

/// Mini 底部那三个小圆钮（✕ / 图钉 / 放大）。`on` 用于图钉的按下态。
@interface Z7CircleButton : NSButton
@property (nonatomic, assign) BOOL on;
/// YES 时画白色圆片底 + 细边（Mini 底部那三个动作钮）。
/// 面包屑里的后退/上一级保持 NO——它们嵌在工具条里，再加一个白圆会变成
/// 「条里一排按钮」，与 ArcZip 那种「路径旁边两个淡图标」完全不同。
@property (nonatomic, assign) BOOL showsDisc;
+ (instancetype)circle:(NSString *)symbol;
@end

#pragma mark - 悬浮动作条

/// 底部悬浮胶囊：白底、细描边、轻阴影，内部横排若干胶囊按钮。
@interface Z7FloatingBar : NSView
@property (nonatomic, readonly) NSStackView *stack;
/// 内容宽度变化后调用，让自身贴合内容（浮层里是左对齐、工作区里是居中偏左）。
- (void)sizeToFitContent;
@end

#pragma mark - 面包屑

/// 面包屑条：`‹ › ↑` + 一串可点的路径片段。
///
/// crumbs 里每一项是 @[显示名, 归档内路径]；路径 @"" 表示归档根。
/// 路径片段过多时**从左侧丢弃**而不是截断文字：用户当前所在的位置必须完整可见，
/// 被挤掉的应该是更上游的祖先。
@interface Z7BreadcrumbBar : NSView

/// YES 时整条画成一层圆角底（Mini 的工具条就是这种：一条浅色条里嵌着
/// 后退 / 上一级 / 路径 / 视图切换），而不是只给路径文字加底色。
@property (nonatomic, assign) BOOL showsToolbarBackground;
/// YES 时隐藏前进按钮。Mini 里没有前进——它的导航只有「回上一层」和「后退」，
/// 留一个永远灰着的前进箭头只会让人以为坏了。
@property (nonatomic, assign) BOOL hidesForward;

@property (nonatomic, copy, nullable) void (^onBack)(void);
@property (nonatomic, copy, nullable) void (^onForward)(void);
@property (nonatomic, copy, nullable) void (^onUp)(void);
@property (nonatomic, copy, nullable) void (^onPick)(NSString *path);

/// 右端附加控件（Mini 用它挂视图切换）。不参与面包屑的宽度竞争：
/// 面包屑先按「附加控件以外」的宽度排版，剩余的才给路径片段。
@property (nonatomic, strong, nullable) NSView *accessoryView;

- (void)updateWithCrumbs:(NSArray<NSArray<NSString *> *> *)crumbs
                 canBack:(BOOL)canBack
              canForward:(BOOL)canForward;
@end

#pragma mark - 视图切换

/// 图标视图切换（网格 / 列表）。选中段紫底白图标，未选中透明。
///
/// 为什么不用 NSSegmentedControl：它的 `NSSegmentStyleSeparated` 只能给出
/// 系统蓝的选中态，而 ArcZip 这一处是紫色、且未选中段完全没有轮廓。
/// 自绘三个矩形换来的是一处看起来「就该这样」的细节。
@interface Z7IconSegmented : NSView

@property (nonatomic, copy, nullable) NSArray<NSString *> *symbolNames;
@property (nonatomic, assign) NSInteger selectedIndex;
@property (nonatomic, assign) CGFloat segmentWidth;
@property (nonatomic, copy, nullable) void (^onChange)(NSInteger index);

@end

#pragma mark - 详情面板

/// 工作区右侧的详情面板：大图标/预览图 + 标题 + 类型 + 字段表。
@interface Z7DetailPane : NSView

/// 面板顶部的小标题（「压缩包详情」/「项目详情」）。
- (void)setHeaderText:(NSString *)text;

/// rows 里每一项是 @[字段名, 值]。
- (void)showIcon:(nullable NSImage *)icon
           title:(NSString *)title
            kind:(NSString *)kind
            rows:(NSArray<NSArray<NSString *> *> *)rows;

/// 选中条目是图片时给真预览图（占满图标卡）；传 nil 恢复图标模式。
/// 解码与读取由调用方异步做，面板只管呈现。
- (void)setPreviewImage:(nullable NSImage *)image;

/// 当前预览图（nil = 图标模式）。测试与自查用。
@property (nonatomic, readonly, nullable) NSImage *previewImage;

- (void)clear;
@end

#pragma mark - 坐标

/// 翻转型容器。AppKit 默认原点在左下，而界面排版习惯是「从上往下」——
/// 混用两种坐标时最典型的症状是「标题和副标题上下颠倒」，而且看上去像
/// 约束写错了，实际只是容器没翻转。
@interface Z7FlippedView : NSView
@end

#pragma mark - 小工具

/// 把归档内的路径拆成面包屑。返回 @[ @[显示名, 路径], ... ]，第一项恒为归档根。
/// 纯函数，不依赖任何视图——面包屑错位是最难靠肉眼发现的一类 bug。
NSArray<NSArray<NSString *> *> *Z7CrumbsForPath(NSString *archiveName, NSString *path);

/// 人类可读的字节数（1.2 MB / 881 KB）。与列表里的写法共用一份，避免
/// 「列表写 881 KB、详情写 881.0 KB」这种自相矛盾。
NSString *Z7FormatBytes(unsigned long long bytes);

NS_ASSUME_NONNULL_END
