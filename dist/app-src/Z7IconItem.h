// Z7IconItem.h — 图标视图的单元格
//
// 单独成文件的理由：NSCollectionViewItem 的「选中/未选中」两套配色必须自己画，
// 而这段绘制如果写在巨型控制器里，就无法在测试里单独验证「选中时文字是否转为
// 白色」——偏偏这是最容易在浅色/深色切换时出错的一处。

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface Z7IconItem : NSCollectionViewItem

/// 图标视图的单元格：大图标 + 居中文件名（最多两行）。
/// selected 由控制器在选中变化时统一刷新，而不是依赖 NSCollectionView 的
/// 默认高亮——后者的方角底色与浮层/圆角面板的视觉语言不一致。
- (void)configureWithTitle:(NSString *)title
                     image:(nullable NSImage *)image
                      tint:(nullable NSColor *)tint
                  selected:(BOOL)selected;

/// 是否允许拖出（目录不可拖）。
@property (nonatomic, assign) BOOL draggable;

@end

NS_ASSUME_NONNULL_END
