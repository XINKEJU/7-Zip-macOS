// Z7FileBox.m — 文件盒实现（说明见 Z7FileBox.h）

#import "Z7FileBox.h"

#pragma mark - 条目

@interface Z7FileBoxItem ()
@property (nonatomic, copy) NSURL *fileURL;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, assign) unsigned long long size;
@end

@implementation Z7FileBoxItem

- (NSData *)dragPasteboardData
{
    // NSPasteboardTypeFileURL 的 payload 是 URL 的 UTF-8 字节（1.0 与 2.0 版都认）。
    return [self.fileURL.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
}

#pragma mark NSPasteboardWriting（拖出盒子）

- (NSArray<NSPasteboardType> *)writableTypesForPasteboard:(NSPasteboard *)pb
{
    return @[ NSPasteboardTypeFileURL ];
}

- (NSPasteboardWritingOptions)writingOptionsForType:(NSPasteboardType)type
                                         pasteboard:(NSPasteboard *)pb
{
    // 0 = 立即给数据。文件就在受管存储里，不需要 promise。
    return 0;
}

- (nullable id)pasteboardPropertyListForType:(NSPasteboardType)type
{
    if ([type isEqualToString:NSPasteboardTypeFileURL]) return self.dragPasteboardData;
    return nil;
}

@end

#pragma mark - 控制器

@interface Z7FileBoxController () <NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation>
@property (nonatomic, strong) NSWindow *panel;
@property (nonatomic, strong) NSTableView *table;
@property (nonatomic, strong) NSTextField *countLabel;
@property (nonatomic, strong) NSMutableArray<Z7FileBoxItem *> *list;
@end

#pragma mark 删除键移出

/// 提示文案承诺了「选中后按删除键移出」——table 必须真接这个键，否则
/// 面板自己打脸。子类只做一件事：把删除键转成回调。
@interface Z7FileBoxTable : NSTableView
@property (nonatomic, copy, nullable) void (^onDelete)(NSIndexSet *rows);
@end

@implementation Z7FileBoxTable
- (void)keyDown:(NSEvent *)e
{
    unichar c = e.charactersIgnoringModifiers.length
        ? [e.charactersIgnoringModifiers characterAtIndex:0] : 0;
    if ((c == NSBackspaceCharacter || c == NSDeleteCharacter) && self.onDelete && self.selectedRowIndexes.count) {
        self.onDelete(self.selectedRowIndexes);
        return;
    }
    [super keyDown:e];
}
@end

@implementation Z7FileBoxController

+ (NSString *)storeDirectory
{
    NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                         NSUserDomainMask, YES).firstObject;
    NSString *dir = [base stringByAppendingPathComponent:@"7-Zip/FileBox"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    return dir;
}

+ (instancetype)shared
{
    static Z7FileBoxController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [[Z7FileBoxController alloc] init]; });
    return c;
}

- (instancetype)init
{
    if ((self = [super init])) {
        _list = [NSMutableArray array];
        [self restoreFromDisk];
    }
    return self;
}

/// 从受管存储恢复：目录里有什么就暂存什么（defaults 名单与目录漂移时以
/// 目录为准——文件本体在磁盘上，名单只是缓存）。
- (void)restoreFromDisk
{
    NSString *dir = [Z7FileBoxController storeDirectory];
    NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL];
    for (NSString *n in names) {
        if ([n hasPrefix:@"."]) continue;
        Z7FileBoxItem *it = [self itemForPath:[dir stringByAppendingPathComponent:n]];
        if (it) [_list addObject:it];
    }
}

- (Z7FileBoxItem *)itemForPath:(NSString *)path
{
    NSDictionary *attrs = [[NSFileManager defaultManager]
                           attributesOfItemAtPath:path error:NULL];
    if (!attrs) return nil;
    Z7FileBoxItem *it = [[Z7FileBoxItem alloc] init];
    it.fileURL = [NSURL fileURLWithPath:path];
    it.displayName = path.lastPathComponent;
    it.size = [attrs[NSFileSize] unsignedLongLongValue];
    return it;
}

- (NSArray<Z7FileBoxItem *> *)items { return [_list copy]; }

#pragma mark 入盒 / 移除

- (NSUInteger)addURLs:(NSArray<NSURL *> *)urls
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [Z7FileBoxController storeDirectory];
    NSUInteger added = 0;
    for (NSURL *u in urls) {
        if (![u isFileURL]) continue;
        NSString *src = u.path;
        // 已在受管存储里的（拖进来的就是盒内文件）不重复拷贝。
        if ([src isEqualToString:dir] || [src hasPrefix:[dir stringByAppendingString:@"/"]]) continue;
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:src isDirectory:&isDir]) continue;
        if (isDir) continue;   // 盒子只暂存文件（ArcZip 同款；目录请打包后再放）

        // 重名处理：name.zip → name 2.zip → name 3.zip …
        NSString *base = src.lastPathComponent;
        NSString *ext = base.pathExtension.length
            ? [@"." stringByAppendingString:base.pathExtension] : @"";
        NSString *stem = base.stringByDeletingPathExtension;
        NSString *dest = [dir stringByAppendingPathComponent:base];
        for (NSUInteger i = 2; [fm fileExistsAtPath:dest]; i++) {
            dest = [dir stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"%@ %lu%@", stem, (unsigned long)i, ext]];
        }
        if (![fm copyItemAtPath:src toPath:dest error:NULL]) continue;
        Z7FileBoxItem *it = [self itemForPath:dest];
        if (!it) continue;
        [_list addObject:it];
        added++;
    }
    if (added) {
        [self persist];
        [self refresh];
    }
    return added;
}

- (void)removeItemAtIndex:(NSUInteger)index
{
    if (index >= _list.count) return;
    NSString *p = _list[index].fileURL.path;
    [[NSFileManager defaultManager] removeItemAtPath:p error:NULL];
    [_list removeObjectAtIndex:index];
    [self persist];
    [self refresh];
}

- (void)clear
{
    NSFileManager *fm = [NSFileManager defaultManager];
    for (Z7FileBoxItem *it in _list) [fm removeItemAtPath:it.fileURL.path error:NULL];
    [_list removeAllObjects];
    [self persist];
    [self refresh];
}

- (void)removeRows:(NSIndexSet *)rows
{
    // 倒序删：索引会随删除位移，正序会删错行。
    [rows enumerateIndexesWithOptions:NSEnumerationReverse
                           usingBlock:^(NSUInteger idx, BOOL *stop) {
        [self removeItemAtIndex:idx];
    }];
}

#pragma mark 持久化

/// 名单存 defaults（跨重启恢复用）。目录漂移（用户删了 store）时 restoreFromDisk
/// 以目录为准，defaults 只加速首帧。
static NSString * const kNamesKey = @"Z7FileBoxNames";

- (void)persist
{
    NSMutableArray *names = [NSMutableArray array];
    for (Z7FileBoxItem *it in _list) [names addObject:it.displayName];
    [NSUserDefaults.standardUserDefaults setObject:names forKey:kNamesKey];
}


#pragma mark 面板

- (void)togglePanel
{
    if (!_panel) [self buildPanel];
    if (_panel.isVisible) {
        [_panel orderOut:nil];
    } else {
        [_panel makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
    }
}

- (NSTextField *)label:(NSString *)s size:(CGFloat)size weight:(NSFontWeight)w
                  color:(NSColor *)c
{
    NSTextField *t = [NSTextField labelWithString:s];
    t.font = [NSFont systemFontOfSize:size weight:w];
    t.textColor = c;
    return t;
}

- (void)buildPanel
{
    NSRect frame = NSMakeRect(0, 0, 340, 420);
    NSWindow *w = [[NSWindow alloc] initWithContentRect:frame
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                   NSWindowStyleMaskMiniaturizable)
          backing:NSBackingStoreBuffered defer:NO];
    w.title = @"文件盒";
    w.releasedWhenClosed = NO;
    [w setFrameAutosaveName:@"Z7FileBoxFrame"];
    _panel = w;

    NSView *c = [[NSView alloc] initWithFrame:frame];

    NSTextField *hint = [self label:@"拖入文件暂存；选中后按删除键移出" size:11
                              weight:NSFontWeightRegular color:[NSColor secondaryLabelColor]];
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:hint];

    _table = [[Z7FileBoxTable alloc] initWithFrame:NSZeroRect];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"main"];
    col.width = 300;
    [_table addTableColumn:col];
    _table.headerView = nil;
    _table.rowHeight = 40.0;
    _table.dataSource = self;
    _table.delegate = self;
    _table.allowsMultipleSelection = YES;
    [_table registerForDraggedTypes:@[ NSPasteboardTypeFileURL ]];
    _table.target = self;
    _table.doubleAction = @selector(tableDoubleClicked:);
    _table.dataSource = self;   // 拖出与拖入同一张表
    __weak Z7FileBoxController *weakBox = self;
    ((Z7FileBoxTable *)_table).onDelete = ^(NSIndexSet *rows) {
        [weakBox removeRows:rows];
    };

    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    sv.documentView = _table;
    sv.hasVerticalScroller = YES;
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:sv];

    NSButton *compress = [NSButton buttonWithTitle:@"打包…" target:self action:@selector(doCompress:)];
    compress.bezelStyle = NSBezelStyleRounded;
    compress.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:compress];

    NSButton *clear = [NSButton buttonWithTitle:@"清空" target:self action:@selector(doClear:)];
    clear.bezelStyle = NSBezelStyleRounded;
    clear.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:clear];

    _countLabel = [self label:@"" size:11 weight:NSFontWeightRegular
                        color:[NSColor secondaryLabelColor]];
    _countLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:_countLabel];

    [NSLayoutConstraint activateConstraints:@[
        [hint.topAnchor constraintEqualToAnchor:c.topAnchor constant:12],
        [hint.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:14],
        [sv.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:8],
        [sv.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:14],
        [sv.trailingAnchor constraintEqualToAnchor:c.trailingAnchor constant:-14],
        [sv.bottomAnchor constraintEqualToAnchor:compress.topAnchor constant:-12],
        [compress.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:14],
        [compress.bottomAnchor constraintEqualToAnchor:c.bottomAnchor constant:-14],
        [clear.leadingAnchor constraintEqualToAnchor:compress.trailingAnchor constant:8],
        [clear.centerYAnchor constraintEqualToAnchor:compress.centerYAnchor],
        [_countLabel.trailingAnchor constraintEqualToAnchor:c.trailingAnchor constant:-14],
        [_countLabel.centerYAnchor constraintEqualToAnchor:compress.centerYAnchor],
    ]];

    w.contentView = c;
    [self refresh];
}

- (void)refresh
{
    if (!_table) return;
    [_table reloadData];
    _countLabel.stringValue = [NSString stringWithFormat:@"%lu 项", (unsigned long)_list.count];
}

#pragma mark 表格数据源

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv { return (NSInteger)_list.count; }

- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)col row:(NSInteger)row
{
    if (row < 0 || row >= (NSInteger)_list.count) return nil;
    Z7FileBoxItem *it = _list[(NSUInteger)row];

    NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    NSImageView *img = [[NSImageView alloc] initWithFrame:NSZeroRect];
    img.image = [NSWorkspace.sharedWorkspace iconForFile:it.fileURL.path];
    img.imageScaling = NSImageScaleProportionallyUpOrDown;
    img.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:img];

    NSTextField *name = [NSTextField labelWithString:it.displayName];
    name.font = [NSFont systemFontOfSize:13];
    name.lineBreakMode = NSLineBreakByTruncatingMiddle;
    name.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:name];

    // 字节计数与工作区列表共用一份口径（Z7FormatBytes 在 Z7Theme），这里
    // 不重复实现：直接用 MB/KB 简式，文件盒不参与列对齐。
    NSString *sizeText = it.size >= 1024 * 1024
        ? [NSString stringWithFormat:@"%.1f MB", (double)it.size / (1024.0 * 1024.0)]
        : (it.size >= 1024 ? [NSString stringWithFormat:@"%.0f KB", (double)it.size / 1024.0]
                           : [NSString stringWithFormat:@"%llu B", it.size]);
    NSTextField *sz = [NSTextField labelWithString:sizeText];
    sz.font = [NSFont systemFontOfSize:11];
    sz.textColor = [NSColor secondaryLabelColor];
    sz.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:sz];

    [NSLayoutConstraint activateConstraints:@[
        [img.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4],
        [img.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        [img.widthAnchor constraintEqualToConstant:26],
        [img.heightAnchor constraintEqualToConstant:26],
        [name.leadingAnchor constraintEqualToAnchor:img.trailingAnchor constant:8],
        [name.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        [sz.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-6],
        [sz.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        [name.trailingAnchor constraintLessThanOrEqualToAnchor:sz.leadingAnchor constant:-8],
    ]];
    cell.textField = name;
    return cell;
}

- (void)tableDoubleClicked:(id)sender
{
    NSInteger row = _table.clickedRow;
    if (row < 0 || row >= (NSInteger)_list.count) return;
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[ _list[(NSUInteger)row].fileURL ]];
}

#pragma mark 拖入（暂存）与拖出（取回）

- (NSDragOperation)tableView:(NSTableView *)tv validateDrop:(id<NSDraggingInfo>)info
                        row:(NSInteger)row dropOperation:(NSTableViewDropOperation)op
{
    return [info.draggingPasteboard canReadObjectForClasses:@[[NSURL class]]
                                    options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }]
        ? NSDragOperationCopy : NSDragOperationNone;
}

- (BOOL)tableView:(NSTableView *)tv acceptDrop:(id<NSDraggingInfo>)info
              row:(NSInteger)row dropOperation:(NSTableViewDropOperation)op
{
    NSArray *urls = [info.draggingPasteboard
        readObjectsForClasses:@[[NSURL class]]
                      options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }];
    return [self addURLs:urls] > 0;
}

// 拖出：条目把受管文件的 URL 写上 pasteboard，访达接到的是「拷贝文件」。
- (NSArray<id<NSPasteboardWriting>> *)tableView:(NSTableView *)tv
                             pasteboardWriterForRow:(NSInteger)row
{
    if (row < 0 || row >= (NSInteger)_list.count) return nil;
    return @[(id<NSPasteboardWriting>)_list[(NSUInteger)row]];
}

#pragma mark 动作

- (void)doCompress:(id)sender
{
    if (!_list.count) { NSBeep(); return; }
    if (self.onCompress) self.onCompress([_list valueForKey:@"fileURL"]);
}

- (void)doClear:(id)sender
{
    if (!_list.count) return;
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"清空文件盒？";
    a.informativeText = [NSString stringWithFormat:@"盒内的 %lu 个文件会从暂存中删除。",
                         (unsigned long)_list.count];
    [a addButtonWithTitle:@"清空"];
    [a addButtonWithTitle:@"取消"];
    if ([a runModal] == NSAlertFirstButtonReturn) [self clear];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    return YES;
}

@end
