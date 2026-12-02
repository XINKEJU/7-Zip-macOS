#import "Z7Geometry.h"

static CGFloat Z7ClampF(CGFloat v, CGFloat lo, CGFloat hi)
{
    // 可视区比内容还小时（分屏、极窄的浮层），把 lo 作为唯一合法值，
    // 宁可溢出也无处可退——此时 hi < lo，直接返回 lo 才有确定行为。
    if (hi < lo) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

NSRect Z7RectAnchoredNearPoint(NSSize size, NSPoint anchor, NSRect screen,
                               CGFloat dx, CGFloat dy)
{
    const CGFloat w = size.width;
    const CGFloat h = size.height;

    CGFloat x = anchor.x + dx;
    // 顶边落在 anchor.y - dy：即「右下」。原点在左下，故减去整个高度。
    CGFloat y = anchor.y - dy - h;

    if (x + w > NSMaxX(screen)) x = anchor.x - dx - w;   // 右侧放不下：翻到左侧
    if (y < NSMinY(screen))    y = anchor.y + dy;        // 下方放不下：翻到上方

    x = Z7ClampF(x, NSMinX(screen), NSMaxX(screen) - w);
    y = Z7ClampF(y, NSMinY(screen), NSMaxY(screen) - h);

    return NSMakeRect(floor(x), floor(y), w, h);
}

NSRect Z7HoverPanelFrame(NSSize size, NSPoint cursor, NSRect screen)
{
    return Z7RectAnchoredNearPoint(size, cursor, screen, 16.0, 16.0);
}

NSRect Z7WindowFrameNearPoint(NSSize size, NSPoint cursor, NSRect screen)
{
    return Z7RectAnchoredNearPoint(size, cursor, screen, 12.0, 12.0);
}
