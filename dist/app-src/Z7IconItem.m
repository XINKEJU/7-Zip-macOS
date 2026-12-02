// Z7IconItem.m — 图标视图的单元格（说明见 Z7IconItem.h）

#import "Z7IconItem.h"
#import "Z7Theme.h"

@interface Z7IconItem ()
@property (nonatomic, strong) NSImageView *icon;
@property (nonatomic, strong) NSTextField *caption;
@property (nonatomic, strong) NSView *selectionBox;
@end

@implementation Z7IconItem

- (void)loadView
{
    NSView *v = [[Z7FlippedView alloc] initWithFrame:NSMakeRect(0, 0, 100, 104)];
    v.wantsLayer = YES;
    self.view = v;

    _selectionBox = [[NSView alloc] initWithFrame:v.bounds];
    _selectionBox.wantsLayer = YES;
    _selectionBox.layer.cornerRadius = 8;
    _selectionBox.layer.backgroundColor = [NSColor clearColor].CGColor;
    _selectionBox.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [v addSubview:_selectionBox];

    _icon = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 8, 100, 60)];
    _icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    _icon.autoresizingMask = NSViewWidthSizable;
    [v addSubview:_icon];

    _caption = [NSTextField wrappingLabelWithString:@""];
    _caption.font = [NSFont systemFontOfSize:11];
    _caption.alignment = NSTextAlignmentCenter;
    _caption.lineBreakMode = NSLineBreakByTruncatingMiddle;
    _caption.maximumNumberOfLines = 2;
    _caption.frame = NSMakeRect(2, 70, 96, 30);
    _caption.autoresizingMask = NSViewWidthSizable;
    _caption.textColor = [NSColor labelColor];
    [v addSubview:_caption];

    // 悬停轨道挂在**单元格的视图**上、owner 是 item 自己。NSCollectionViewItem
    // 是 NSResponder，可以直接收 mouseEntered/Exited；用 InVisibleRect 免去
    // 每次布局重建轨道（单元格会被复用，重建容易叠层）。
    NSTrackingArea *area = [[NSTrackingArea alloc]
        initWithRect:NSZeroRect
             options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow |
                      NSTrackingInVisibleRect)
               owner:self userInfo:nil];
    [v addTrackingArea:area];
}

- (BOOL)isFlipped { return YES; }

- (void)configureWithTitle:(NSString *)title
                     image:(NSImage *)image
                      tint:(NSColor *)tint
                  selected:(BOOL)selected
{
    self.caption.stringValue = title ?: @"";
    self.icon.image = image;
    self.icon.contentTintColor = selected ? [NSColor whiteColor] : (tint ?: [NSColor secondaryLabelColor]);
    self.caption.textColor = selected ? [NSColor whiteColor] : [NSColor labelColor];
    self.selectionBox.layer.backgroundColor = selected ? Z7RowSelection().CGColor
                                                       : [NSColor clearColor].CGColor;
    self.draggable = YES;
}

/// 悬停时给一层很浅的底：图标视图的单元格面积大，没有悬停反馈时很难判断
/// 指针当前落在哪个格子上（列表视图有条目行本身作参照）。
- (void)mouseEntered:(NSEvent *)e
{
    if (self.selectionBox.layer.backgroundColor == [NSColor clearColor].CGColor) {
        self.selectionBox.layer.backgroundColor = Z7RowHover().CGColor;
    }
}

- (void)mouseExited:(NSEvent *)e
{
    if (!self.selected) {
        self.selectionBox.layer.backgroundColor = [NSColor clearColor].CGColor;
    } else {
        self.selectionBox.layer.backgroundColor = Z7RowSelection().CGColor;
    }
}



@end
