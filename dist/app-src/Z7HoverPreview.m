#import "Z7HoverPreview.h"
#import "Z7Geometry.h"
#import <AVKit/AVKit.h>

#pragma mark - 用户开关

NSString * const Z7HoverPrefKey = @"Z7HoverPreviewEnabled";

BOOL Z7HoverPrefEnabled(void)
{
    // objectForKey 缺省返回 nil → 出厂开启。显式关掉过才返回 NO。
    return [NSUserDefaults.standardUserDefaults boolForKey:Z7HoverPrefKey]
        || [NSUserDefaults.standardUserDefaults objectForKey:Z7HoverPrefKey] == nil;
}

void Z7HoverPrefSetEnabled(BOOL on)
{
    [NSUserDefaults.standardUserDefaults setBool:on forKey:Z7HoverPrefKey];
}

#pragma mark - payload

@interface Z7HoverPayload ()
@property (nonatomic) Z7HoverPreviewKind kind;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, copy, nullable) NSString *text;
@property (nonatomic, strong, nullable) NSImage *image;
@property (nonatomic, strong, nullable) NSURL *mediaURL;
@property (nonatomic, assign) BOOL mediaIsVideo;
@end

@implementation Z7HoverPayload
@end

/// 文本最多展示这么多字符。悬浮窗只有三百来点宽，再多也读不完；
/// 真正的限制在字节侧（控制器按 256 KB 取），这里只管显示。
static const NSUInteger Z7HoverTextLimit = 1500;

/// 前 512 字节里出现 NUL 即按二进制处理。
/// 归档里的可执行文件、字体、压缩包本身都可能被误判成「文本」，一旦糊上去
/// 就是满屏乱码——比不预览更糟。
static BOOL Z7HoverDataLooksBinary(NSData *data)
{
    const uint8_t *b = (const uint8_t *)data.bytes;
    const NSUInteger n = MIN(data.length, (NSUInteger)512);
    for (NSUInteger i = 0; i < n; i++) {
        if (b[i] == 0x00) return YES;
    }
    return NO;
}

static NSString *_Nullable Z7HoverDecodeText(NSData *data)
{
    if (data.length == 0) return nil;

    const uint8_t *b = (const uint8_t *)data.bytes;
    // 带 BOM 的 UTF-16 会在前两字节出现 NUL 邻位，先认出来再判二进制。
    if (data.length >= 2 && ((b[0] == 0xFF && b[1] == 0xFE) ||
                             (b[0] == 0xFE && b[1] == 0xFF))) {
        NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF16StringEncoding];
        if (s) return s;
    }
    if (Z7HoverDataLooksBinary(data)) return nil;

    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s) s = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    return s;
}

static NSString *Z7HoverTruncate(NSString *s, NSUInteger limit)
{
    if (s.length <= limit) return s;
    // composedCharacterSequences 而不是 substringToIndex:：按 UTF-16 码元直接切
    // 可能把 emoji 或组合字符拦腰截断，渲染出来是个红点。
    NSRange r = [s rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, limit)];
    return [[s substringWithRange:r] stringByAppendingString:@"…"];
}

Z7HoverPayload *Z7HoverPayloadMakeMedia(NSString *title, NSString *detail, NSURL *mediaURL)
{
    Z7HoverPayload *p = [[Z7HoverPayload alloc] init];
    p.title = title ?: @"";
    p.detail = detail ?: @"";
    p.kind = Z7HoverPreviewKindMedia;
    p.mediaURL = mediaURL;
    // 视频还是音频按扩展名猜：AVURLAsset 的轨道数要异步 load，浮窗这里等不起。
    p.mediaIsVideo = Z7FileKindForName(title) == Z7FileKindVideo;
    return p;
}

Z7HoverPayload *Z7HoverPayloadMake(NSString *title, NSString *detail,
                                   NSData *_Nullable data, BOOL tooLarge)
{
    Z7HoverPayload *p = [[Z7HoverPayload alloc] init];
    p.title = title ?: @"";
    p.detail = detail ?: @"";

    const Z7FileKind kind = Z7FileKindForName(title);

    if (!tooLarge && data.length && kind == Z7FileKindImage) {
        NSImage *img = [[NSImage alloc] initWithData:data];
        if (img && img.size.width > 0 && img.size.height > 0) {
            p.kind = Z7HoverPreviewKindImage;
            p.image = img;
            return p;
        }
        // 解不出来就落到信息卡：扩展名说它是图片，内容却不认。
    }

    if (!tooLarge && data.length && kind == Z7FileKindText) {
        NSString *s = Z7HoverDecodeText(data);
        NSString *trimmed = [s stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length) {
            p.kind = Z7HoverPreviewKindText;
            p.text = Z7HoverTruncate(s, Z7HoverTextLimit);
            return p;
        }
    }

    p.kind = Z7HoverPreviewKindInfo;
    return p;
}

#pragma mark - controller

@implementation Z7HoverPreviewController {
    id<Z7HoverPreviewPresenting> _presenter;
    Z7HoverDataProvider _provider;
    dispatch_queue_t _queue;

    NSInteger _pendingRow;
    NSInteger _visibleRow;
    Z7HoverTarget _pendingTarget;
    NSString *_pendingName;
    NSString *_pendingDetail;
    NSPoint _anchor;

    id _pendingToken;
    id _hideToken;
    NSUInteger _generation;   // 在途结果的有效性标记
}

- (instancetype)initWithPresenter:(id<Z7HoverPreviewPresenting>)presenter
                         provider:(nullable Z7HoverDataProvider)provider
{
    self = [super init];
    if (!self) return nil;

    _presenter = presenter;
    _provider = [provider copy];
    _queue = dispatch_queue_create("org.7-zip.macos.hover-preview", DISPATCH_QUEUE_SERIAL);

    _initialDelay = 1.0;
    _switchDelay  = 0.08;
    _hideDelay    = 0.15;
    _maxBytes     = 8 * 1024 * 1024;
    _pendingRow   = NSNotFound;
    _visibleRow   = NSNotFound;
    _generation   = 0;

    // 默认实现：dispatch_after + dispatch_block_cancel。取消是必须的——
    // 用 NSTimer 的话「已排期但已作废」的任务仍会执行，表现就是快速划过
    // 五个文件后连弹五次。
    _scheduler = ^id _Nullable(NSTimeInterval delay, dispatch_block_t work) {
        dispatch_block_t b = dispatch_block_create(DISPATCH_BLOCK_INHERIT_QOS_CLASS, work);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), b);
        return (id)b;
    };
    _canceller = ^(id _Nullable token) {
        if (token) dispatch_block_cancel((dispatch_block_t)token);
    };
    return self;
}

- (NSInteger)hoveredRow { return _visibleRow; }
- (NSInteger)pendingRow { return _pendingRow; }

- (void)cancelPendingShow
{
    if (_pendingToken) {
        if (self.canceller) self.canceller(_pendingToken);
        _pendingToken = nil;
    }
    // 已经进入后台的取数也要作废：它回来时如果 generation 变了就直接丢弃。
    _generation++;
}

- (void)cancelPendingHide
{
    if (_hideToken) {
        if (self.canceller) self.canceller(_hideToken);
        _hideToken = nil;
    }
}

- (void)hoverTarget:(Z7HoverTarget)target
               name:(NSString *)name
             detail:(NSString *)detail
                row:(NSInteger)row
            atPoint:(NSPoint)screenPoint
{
    if (!target.valid || target.isDirectory || row < 0) {
        [self endHover];
        return;
    }

    // 同一行内移动：只更新锚点，不重排——否则光标每动一像素就重启一次 1 秒计时，
    // 浮窗永远弹不出来。
    if (row == _pendingRow) {
        _anchor = screenPoint;
        return;
    }

    [self cancelPendingShow];
    [self cancelPendingHide];

    if (row == _visibleRow) {
        // 从别的行回到「正显示着的那一行」：保持现状即可。
        _pendingRow = row;
        _anchor = screenPoint;
        return;
    }

    _pendingRow = row;
    _pendingTarget = target;
    _pendingName = [name copy];
    _pendingDetail = [detail copy];
    _anchor = screenPoint;

    // 已经有浮窗挂着时用短防抖（切文件是连续动作）；从无到有才等满 1 秒。
    const BOOL replacing = [_presenter z7_hoverPreviewVisible];
    const NSTimeInterval delay = replacing ? self.switchDelay : self.initialDelay;

    __weak Z7HoverPreviewController *weakSelf = self;
    _pendingToken = self.scheduler(delay, ^{
        [weakSelf fireForRow:row];
    });
}

- (void)fireForRow:(NSInteger)row
{
    if (row != _pendingRow) return;
    _pendingToken = nil;

    const NSUInteger gen = ++_generation;
    const Z7HoverTarget t = _pendingTarget;
    NSString *name = _pendingName ?: @"";
    NSString *detail = _pendingDetail ?: @"";

    // 音视频走「解到临时文件」的一路：AVPlayer 吃 URL，不吃内存字节。
    // mediaFileProvider 没配时降级为信息卡（走下面的常规路径）。
    const Z7FileKind fk = Z7FileKindForName(name);
    if (Z7FileKindIsMediaPreviewable(fk) && _mediaFileProvider) {
        const NSUInteger mgen = gen;
        __weak Z7HoverPreviewController *weakSelf = self;
        dispatch_async(_queue, ^{
            Z7HoverPreviewController *me = weakSelf;
            if (!me) return;
            NSURL *url = me->_mediaFileProvider(t.index, name);
            dispatch_async(dispatch_get_main_queue(), ^{
                Z7HoverPreviewController *inner = weakSelf;
                if (!inner) return;
                if (inner->_generation != mgen) return;
                if (inner->_pendingRow != row) return;
                if (!url) return;   // 解压失败：安静地不弹
                Z7HoverPayload *p = Z7HoverPayloadMakeMedia(name, detail, url);
                [inner->_presenter z7_showHoverPreview:p atPoint:inner->_anchor];
                inner->_visibleRow = row;
            });
        });
        return;
    }

    // 文本不需要 8 MB：超过 256 KB 的日志/数据文件读进来只为显示 1500 字，
    // 纯属浪费内存带宽。超过这个量的直接给信息卡。
    NSUInteger cap = self.maxBytes;
    if (Z7FileKindForName(name) == Z7FileKindText) {
        cap = MIN(cap, (NSUInteger)256 * 1024);
    }

    __weak Z7HoverPreviewController *weakSelf = self;
    dispatch_async(_queue, ^{
        Z7HoverPreviewController *me = weakSelf;
        if (!me) return;

        BOOL tooLarge = NO;
        NSData *data = me->_provider ? me->_provider(t.index, cap, &tooLarge) : nil;

        dispatch_async(dispatch_get_main_queue(), ^{
            Z7HoverPreviewController *inner = weakSelf;
            if (!inner) return;
            // 回来晚了：期间换过行、或已被 dismiss。
            if (inner->_generation != gen) return;
            if (inner->_pendingRow != row) return;
            // 读取失败（不是「太大」）就安静地不弹——预览失败不该弹窗报错。
            if (!data && !tooLarge) return;

            Z7HoverPayload *p = Z7HoverPayloadMake(name, detail, data, tooLarge);
            [inner->_presenter z7_showHoverPreview:p atPoint:inner->_anchor];
            inner->_visibleRow = row;
        });
    });
}

- (void)endHover
{
    [self cancelPendingShow];
    _pendingRow = NSNotFound;
    _pendingName = nil;
    _pendingDetail = nil;

    if (![_presenter z7_hoverPreviewVisible]) {
        [self cancelPendingHide];
        return;
    }

    [self cancelPendingHide];
    __weak Z7HoverPreviewController *weakSelf = self;
    _hideToken = self.scheduler(self.hideDelay, ^{
        Z7HoverPreviewController *me = weakSelf;
        if (!me) return;
        me->_hideToken = nil;
        [me->_presenter z7_hideHoverPreview];
        me->_visibleRow = NSNotFound;
    });
}

- (void)dismiss
{
    [self cancelPendingShow];
    [self cancelPendingHide];
    _pendingRow = NSNotFound;
    _pendingName = nil;
    _pendingDetail = nil;
    [self->_presenter z7_hideHoverPreview];
    _visibleRow = NSNotFound;
}

@end

#pragma mark - panel

static NSRect Z7VisibleFrameAtPoint(NSPoint p)
{
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(p, s.frame)) return s.visibleFrame;
    }
    return [NSScreen mainScreen].visibleFrame;
}

@interface Z7HoverPreviewPanel ()
- (NSTextField *)_labelWithSize:(CGFloat)size
                         weight:(NSFontWeight)weight
                          color:(NSColor *)color;
@end

@implementation Z7HoverPreviewPanel {
    NSVisualEffectView *_bg;
    NSImageView *_imageView;
    NSTextField *_textLabel;
    NSTextField *_titleLabel;
    NSTextField *_detailLabel;
    AVPlayerView *_playerView;   // 音视频预览；收起时必须整体拆除（见下）
    AVPlayer *_player;
}

- (instancetype)init
{
    NSRect frame = NSMakeRect(0, 0, 320, 220);
    self = [super initWithContentRect:frame
                            styleMask:(NSWindowStyleMaskBorderless |
                                       NSWindowStyleMaskNonactivatingPanel)
                              backing:NSBackingStoreBuffered
                                defer:NO];
    if (!self) return nil;

    self.opaque = NO;
    self.backgroundColor = [NSColor clearColor];
    self.hasShadow = YES;
    self.level = NSFloatingWindowLevel;
    // 浮窗只负责看：吃鼠标事件会让光标下的行失去 hover，浮窗自己把自己顶掉。
    self.ignoresMouseEvents = YES;
    self.hidesOnDeactivate = YES;
    self.animationBehavior = NSWindowAnimationBehaviorNone;
    self.collectionBehavior = NSWindowCollectionBehaviorTransient |
                              NSWindowCollectionBehaviorIgnoresCycle |
                              NSWindowCollectionBehaviorFullScreenAuxiliary;

    _bg = [[NSVisualEffectView alloc] initWithFrame:frame];
    _bg.material = NSVisualEffectMaterialPopover;
    _bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    _bg.state = NSVisualEffectStateActive;
    _bg.wantsLayer = YES;
    _bg.layer.cornerRadius = 10.0;
    _bg.layer.masksToBounds = YES;
    self.contentView = _bg;

    _titleLabel = [self _labelWithSize:12 weight:NSFontWeightSemibold color:[NSColor labelColor]];
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    _detailLabel = [self _labelWithSize:11 weight:NSFontWeightRegular
                                  color:[NSColor secondaryLabelColor]];
    _detailLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    _imageView = [[NSImageView alloc] initWithFrame:NSZeroRect];
    _imageView.imageScaling = NSImageScaleProportionallyUpOrDown;
    _imageView.imageAlignment = NSImageAlignCenter;
    _imageView.hidden = YES;

    _textLabel = [self _labelWithSize:11 weight:NSFontWeightRegular color:[NSColor labelColor]];
    _textLabel.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    _textLabel.maximumNumberOfLines = 9;
    _textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _textLabel.hidden = YES;

    _playerView = [[AVPlayerView alloc] initWithFrame:NSZeroRect];
    _playerView.hidden = YES;
    // 浮窗不吃鼠标事件（ignoresMouseEvents = YES），播放器里的控制条点不到，
    // 干脆隐藏控制条——预览就是「悬停看一眼」，不是遥控器。
    _playerView.showsFullScreenToggleButton = NO;
    _playerView.wantsLayer = YES;
    _playerView.layer.cornerRadius = 6.0;
    _playerView.layer.masksToBounds = YES;

    for (NSView *v in @[_titleLabel, _detailLabel, _imageView, _textLabel, _playerView]) {
        [_bg addSubview:v];
    }
    return self;
}

- (NSTextField *)_labelWithSize:(CGFloat)size weight:(NSFontWeight)weight color:(NSColor *)color
{
    NSTextField *t = [[NSTextField alloc] initWithFrame:NSZeroRect];
    t.editable = NO;
    t.selectable = NO;
    t.bordered = NO;
    t.drawsBackground = NO;
    t.bezeled = NO;
    t.font = [NSFont systemFontOfSize:size weight:weight];
    t.textColor = color;
    return t;
}

- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }

- (BOOL)z7_hoverPreviewVisible
{
    return self.isVisible && self.alphaValue > 0.01;
}

- (void)z7_showHoverPreview:(Z7HoverPayload *)payload atPoint:(NSPoint)screenPoint
{
    const CGFloat pad = 12.0;
    const CGFloat width = 320.0;
    const CGFloat titleH = 17.0;
    const CGFloat detailH = 14.0;
    const CGFloat gap = 6.0;

    CGFloat mediaH = 0.0;
    if (payload.kind == Z7HoverPreviewKindImage)      mediaH = 200.0;
    else if (payload.kind == Z7HoverPreviewKindText)  mediaH = 150.0;
    else if (payload.kind == Z7HoverPreviewKindMedia) mediaH = payload.mediaIsVideo ? 180.0 : 72.0;

    const CGFloat height = pad + titleH + (mediaH > 0 ? gap + mediaH : 0) + gap + detailH + pad;

    _titleLabel.stringValue = payload.title;
    _detailLabel.stringValue = payload.detail;

    _imageView.hidden = (payload.kind != Z7HoverPreviewKindImage);
    _textLabel.hidden = (payload.kind != Z7HoverPreviewKindText);
    _imageView.image = payload.image;
    _textLabel.stringValue = payload.text ?: @"";

    // 换内容前先拆掉上一个播放器：AVPlayer 持有解码管线，不拆的话预览几段
    // 视频内存就下不来；orderOut 不会自动停播，收起回调里也要拆一次。
    [_player pause];
    _playerView.player = nil;
    _player = nil;
    _playerView.hidden = (payload.kind != Z7HoverPreviewKindMedia);
    if (payload.kind == Z7HoverPreviewKindMedia && payload.mediaURL) {
        _player = [AVPlayer playerWithURL:payload.mediaURL];
        _playerView.player = _player;
        [_player play];
    }

    _bg.frame = NSMakeRect(0, 0, width, height);
    _detailLabel.frame = NSMakeRect(pad, pad, width - pad * 2, detailH);

    if (mediaH > 0) {
        const NSRect media = NSMakeRect(pad, pad + detailH + gap, width - pad * 2, mediaH);
        _imageView.frame = media;
        _textLabel.frame = media;
        _playerView.frame = media;
        _titleLabel.frame = NSMakeRect(pad, NSMaxY(media) + gap, width - pad * 2, titleH);
    } else {
        _titleLabel.frame = NSMakeRect(pad, pad + detailH + gap, width - pad * 2, titleH);
    }

    const NSRect screen = Z7VisibleFrameAtPoint(screenPoint);
    [self setFrame:Z7HoverPanelFrame(NSMakeSize(width, height), screenPoint, screen)
           display:YES];
    // orderFrontRegardless：不激活本应用也能显示。用 makeKeyAndOrderFront:
    // 会把正在用的访达/终端抢走焦点，悬停一次就跳一次应用，完全不可接受。
    [self orderFrontRegardless];
}

- (void)z7_hideHoverPreview
{
    [self orderOut:nil];
    // 浮窗收起即停播并释放解码管线。mediaURL 指向的临时文件不用这里删——
    // Z7TempRegistry 在进程退出统一清；同一条目再次悬停会重新解一份。
    [_player pause];
    _playerView.player = nil;
    _player = nil;
    _playerView.hidden = YES;
}

@end
