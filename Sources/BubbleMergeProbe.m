// BubbleMergeProbe.m
// 消息合并分组圆角气泡插件 — v1.4（分组只看相邻行，不依赖头像信号）
// 目标：微信 8.0.81 / LCSign 注入 / arm64 dylib
//
// 探针实测结构（2026-12-30，微信 8.0.81）：
//   TextMessageCellView 内有一个普通 UIView 气泡容器
//   （接收 frame.x≈62 / 发送靠右），内含 YYAsyncImageView（气泡背景图，
//   带小尾巴、宽比容器多 5pt）、RichTextView（文字）、UILabel（时间小字）。
//   头像 MMHeadImageView：接收 x=12 / 发送 x=364。注意头像只在主题盒子
//   开消息合并时才连发隐藏，关合并时每条都有，不能拿它判分组。
//   时间分隔是独立的 ChatTimeCellView。
//
// 本版做法：
//   - 只处理 TextMessageCellView（图片/语音/分享卡片不动，避免误伤内容图）。
//   - 隐藏 YYAsyncImageView 背景图，自加 CAShapeLayer 背景层填色+分组圆角
//     （大 20.5pt / 小 4.5pt，2026-12-30 按 Tian 的 Muse 截图逐像素拟合；
//     不再纵向扩展，扩展 5pt 会让连发气泡互相重叠；文字/时间原位不动），
//     不依赖容器 backgroundColor（可能被微信/主题盒子清掉）。
//   - 分组判断（v1.4）：只看 tableView 相邻行——相邻行是同侧
//     TextMessageCellView 且中间无 ChatTimeCellView 即同组；
//     头像信号不作必要条件（关主题盒子合并时每条都有头像，旧判法全失效）。
//   - 改色设置：「我/设置」页顶部「气泡颜色」按钮行（不要三指手势），
//     自绘调色页：发送/接收 + 亮/深四项一页切换，Hex/色板/色相条/RGBA
//     滑杆/预设色/底部3条连发气泡预览，确认才保存、取消不保存，
//     四项独立存 NSUserDefaults，保存后立即刷新。
//
// 轻量化（硬要求：不发热）：
//   - 无轮询、无定时器；只在 cell layoutSubviews 时处理。
//   - 每次 layout 轻量确保背景图 hidden/背景层/mask 在位（值没变不重设），
//     防微信复用或主题盒子在 layout 后覆盖；缓存只省路径计算。
//   - mask 路径按 尺寸+位置+方向 缓存复用。
//   - 邻居修正用 dispatch_async 合并成一轮可见 cell 检查，不逐个重复跑。
//   - 诊断日志只写启动/hook 结果几行到 Documents/BubbleMerge.log，不写滚动日志。
//
// 不崩原则：所有微信类 NSClassFromString 动态查找，找不到就跳过；
//           识别不了的气泡容器原样不动。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - 常量

static const CGFloat kBMBigRadius   = 20.5; // 截图拟合 61.5px@3x
static const CGFloat kBMSmallRadius = 4.5;  // 截图拟合 13.5px@3x
static const CGFloat kBMExpandY     = 0.0; // 不扩展：连发组内间距约 4pt，扩展必重叠

static Class BMTextCellClass = Nil;

#pragma mark - 诊断日志（极轻量，只写启动几行）

static void BMLog(NSString *line) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs) return;
    NSString *path = [docs stringByAppendingPathComponent:@"BubbleMerge.log"];
    NSString *text = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], line];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [fh seekToEndOfFile];
    [fh writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

typedef NS_ENUM(NSInteger, BMGroupPosition) {
    BMGroupSingle = 0,  // 单条：四角全大（胶囊）
    BMGroupFirst  = 1,  // 连发第一条：靠头像下边角小，其余大
    BMGroupMiddle = 2,  // 连发中间条：靠头像上下边角都小
    BMGroupLast   = 3   // 连发最后一条：靠头像上边角小，其余大
};

#pragma mark - 颜色设置（NSUserDefaults）

static NSInteger BMColorVersion = 0; // 改色后 +1，令状态缓存失效

static UIColor *BMCustomColor(NSString *key) {
    NSData *data = [[NSUserDefaults standardUserDefaults] dataForKey:key];
    if (!data) return nil;
    return [NSKeyedUnarchiver unarchivedObjectOfClass:[UIColor class]
                                               fromData:data error:nil];
}

static void BMSetCustomColor(NSString *key, UIColor *color) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (color) {
        NSData *data = [NSKeyedArchiver archivedDataWithRootObject:color
                                              requiringSecureCoding:NO error:nil];
        [ud setObject:data forKey:key];
    } else {
        [ud removeObjectForKey:key]; // 恢复默认
    }
}

// 四项独立颜色：白天发送/白天接收/夜晚发送/夜晚接收。
// 默认：白天发送黑、接收白；夜晚发送黑、接收深灰（避免刺眼）。
static NSString *BMColorKey(BOOL isSend, BOOL isDark) {
    if (isDark) return isSend ? @"BM_nightSendColor" : @"BM_nightRecvColor";
    return isSend ? @"BM_daySendColor" : @"BM_dayRecvColor";
}
static UIColor *BMDefaultColor(BOOL isSend, BOOL isDark) {
    if (isSend) return [UIColor colorWithWhite:0.07 alpha:1];
    return [UIColor colorWithWhite:(isDark ? 0.16 : 0.96) alpha:1];
}
static UIColor *BMColorFor(BOOL isSend, UITraitCollection *trait) {
    BOOL isDark = trait.userInterfaceStyle == UIUserInterfaceStyleDark;
    return BMCustomColor(BMColorKey(isSend, isDark)) ?: BMDefaultColor(isSend, isDark);
}

// 按背景亮度选文字色：亮底黑字，暗底白字
static UIColor *BMTextColorForBackground(UIColor *bg, UITraitCollection *trait) {
    UIColor *resolved = [bg resolvedColorWithTraitCollection:trait];
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![resolved getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat w = 0;
        [resolved getWhite:&w alpha:&a];
        r = g = b = w;
    }
    CGFloat luminance = 0.299 * r + 0.587 * g + 0.114 * b;
    return luminance > 0.6 ? [UIColor blackColor] : [UIColor whiteColor];
}

#pragma mark - 视图识别（全部动态，不依赖私有头文件）

static BOOL BMClassNameIs(UIView *view, NSString *name) {
    return [NSStringFromClass([view class]) isEqualToString:name];
}

// 气泡容器：cellView 直接子视图、类名恰为 UIView、内含 YYAsyncImageView、
// 尺寸像气泡、靠顶部（y 小，排除引用回复等下方区域）
static UIView *BMBubbleContainer(UIView *cellView) {
    for (UIView *sub in cellView.subviews) {
        if (!BMClassNameIs(sub, @"UIView")) continue;
        CGRect f = sub.frame;
        if (f.size.width < 40 || f.size.height < 30 || f.origin.y > 20) continue;
        for (UIView *inner in sub.subviews) {
            if (BMClassNameIs(inner, @"YYAsyncImageView")) return sub;
        }
    }
    return nil;
}

static UIView *BMFindSubview(UIView *view, NSString *className) {
    for (UIView *sub in view.subviews) {
        if (BMClassNameIs(sub, className)) return sub;
    }
    return nil;
}

// 群聊里一组第一条带昵称标签
static BOOL BMHasNameLabel(UIView *cellView) {
    return BMFindSubview(cellView, @"MMCPLabel") != nil;
}

// 发送/接收：容器中心在 cell 中线哪边
static BOOL BMIsSendContainer(UIView *container, UIView *cellView) {
    return ((container.frame).origin.x + (container.frame).size.width * 0.5) > cellView.bounds.size.width / 2.0;
}

#pragma mark - 分组判断

// 邻居 cell 的信息：是否时间分隔、是否文本消息、同侧方向、是否带群聊昵称标签。
// 返回 NO 表示邻居不存在/屏外不可见/识别不了（该侧视为断开，按单条侧处理）。
// 只认 TextMessageCellView：图片/语音/分享等其他 cell 一律断开同组。
static BOOL BMNeighborInfo(UITableView *table, NSIndexPath *indexPath,
                           BOOL *outIsTime, BOOL *outIsText,
                           BOOL *outIsSend, BOOL *outHasName) {
    *outIsTime = NO; *outIsText = NO; *outIsSend = NO; *outHasName = NO;
    if (!table || !indexPath) return NO;
    UITableViewCell *cell = [table cellForRowAtIndexPath:indexPath]; // 只读可见 cell，不创建
    if (!cell) return NO; // 屏外拿不到，视为断开
    for (UIView *sub in cell.contentView.subviews) {
        NSString *name = NSStringFromClass([sub class]);
        if (![name hasSuffix:@"CellView"]) continue;
        if ([name isEqualToString:@"ChatTimeCellView"]) {
            *outIsTime = YES;
            return YES;
        }
        if (![name isEqualToString:@"TextMessageCellView"]) return YES; // 非文本，断开
        UIView *container = BMBubbleContainer(sub);
        if (!container) return NO; // 容器识别不了，视为断开
        *outIsText = YES;
        *outIsSend = BMIsSendContainer(container, sub); // 容器中心定发送/接收
        *outHasName = BMHasNameLabel(sub);
        return YES;
    }
    return NO;
}

static BMGroupPosition BMGroupPositionForCellView(UIView *cellView, BOOL isSend) {
    // 向上找 UITableViewCell 和 UITableView
    UITableViewCell *cell = nil;
    UITableView *table = nil;
    for (UIView *v = cellView.superview; v; v = v.superview) {
        if (!cell && [v isKindOfClass:[UITableViewCell class]]) cell = (UITableViewCell *)v;
        if ([v isKindOfClass:[UITableView class]]) { table = (UITableView *)v; break; }
    }
    if (!cell || !table) return BMGroupSingle;
    NSIndexPath *indexPath = [table indexPathForCell:cell];
    if (!indexPath) return BMGroupSingle;

    // 上一条同组？只看相邻行：同侧文本消息即同组，不看头像。
    // 本条带群聊昵称标签 = 新组开头（换人了），与上一条断开。
    BOOL prevSame = NO;
    if (indexPath.row > 0 && !BMHasNameLabel(cellView)) {
        BOOL isTime, isText, nSend, nName;
        NSIndexPath *prev = [NSIndexPath indexPathForRow:indexPath.row - 1
                                               inSection:indexPath.section];
        if (BMNeighborInfo(table, prev, &isTime, &isText, &nSend, &nName)) {
            prevSame = !isTime && isText && (nSend == isSend);
        }
    }

    // 下一条同组？同理只看相邻行；下一条带昵称标签 = 它是新组开头，断开。
    // 下一条屏外拿不到时视为断开（本条按组尾/单条处理），滚动进来后
    // 邻居修正会重跑可见 cell 自动纠正。
    BOOL nextSame = NO;
    {
        BOOL isTime, isText, nSend, nName;
        NSIndexPath *next = [NSIndexPath indexPathForRow:indexPath.row + 1
                                               inSection:indexPath.section];
        if (BMNeighborInfo(table, next, &isTime, &isText, &nSend, &nName)) {
            nextSame = !isTime && isText && (nSend == isSend) && !nName;
        }
    }

    if (prevSame && nextSame)  return BMGroupMiddle;
    if (prevSame)              return BMGroupLast;
    if (nextSame)              return BMGroupFirst;
    return BMGroupSingle;
}

#pragma mark - 圆角 mask（路径缓存）

static NSMutableDictionary<NSString *, UIBezierPath *> *BMPathCache(void) {
    static NSMutableDictionary *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    return cache;
}

static UIBezierPath *BMGroupedPath(CGSize size, BMGroupPosition pos, BOOL isSend) {
    NSString *key = [NSString stringWithFormat:@"%.0fx%.0f-%ld-%d",
                     size.width, size.height, (long)pos, isSend];
    NSMutableDictionary *cache = BMPathCache();
    UIBezierPath *cached = cache[key];
    if (cached) return cached;

    CGFloat big = MIN(kBMBigRadius, MIN(size.width, size.height) / 2.0);
    CGFloat small = MIN(kBMSmallRadius, big);
    CGFloat tl = big, tr = big, br = big, bl = big;
    // Muse 截图逐像素拟合（2026-12-30，Tian 的 1-4 条对照图）：
    // 靠头像一侧、与同组邻居相接的角是小角，其余全是大角。
    // 单条四角全大；第一条靠头像下边角小；中间条靠头像上下都小；
    // 最后一条靠头像上边角小。非头像侧永远大。
    BOOL avatarTopSmall    = (pos == BMGroupMiddle || pos == BMGroupLast);
    BOOL avatarBottomSmall = (pos == BMGroupFirst  || pos == BMGroupMiddle);
    if (isSend) { // 头像在右
        if (avatarTopSmall)    tr = small;
        if (avatarBottomSmall) br = small;
    } else {      // 头像在左
        if (avatarTopSmall)    tl = small;
        if (avatarBottomSmall) bl = small;
    }
    CGFloat w = size.width, h = size.height;
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(tl, 0)];
    [path addLineToPoint:CGPointMake(w - tr, 0)];
    [path addArcWithCenter:CGPointMake(w - tr, tr) radius:tr
                startAngle:-M_PI_2 endAngle:0 clockwise:YES];
    [path addLineToPoint:CGPointMake(w, h - br)];
    [path addArcWithCenter:CGPointMake(w - br, h - br) radius:br
                startAngle:0 endAngle:M_PI_2 clockwise:YES];
    [path addLineToPoint:CGPointMake(bl, h)];
    [path addArcWithCenter:CGPointMake(bl, h - bl) radius:bl
                startAngle:M_PI_2 endAngle:M_PI clockwise:YES];
    [path addLineToPoint:CGPointMake(0, tl)];
    [path addArcWithCenter:CGPointMake(tl, tl) radius:tl
                startAngle:M_PI endAngle:M_PI * 1.5 clockwise:YES];
    [path closePath];

    if (cache.count > 200) [cache removeAllObjects]; // 防无限增长
    cache[key] = path;
    return path;
}

#pragma mark - 应用气泡样式（状态缓存，滑动不重复算）

static char kBMStateKey;
static char kBMScheduledKey;

static char kBMBgLayerKey;

static void BMApplyToCellView(UIView *cellView) {
    UIView *container = BMBubbleContainer(cellView);
    if (!container) return;
    BOOL isSend = BMIsSendContainer(container, cellView);
    BMGroupPosition pos = BMGroupPositionForCellView(cellView, isSend);
    CGSize size = container.bounds.size;
    if (size.width < 1 || size.height < 1) return;
    // Muse 气泡更高：背景层与 mask 纵向扩展，文字/时间保持原位形成内边距
    CGRect bgFrame = CGRectMake(container.bounds.origin.x,
                                container.bounds.origin.y - kBMExpandY,
                                size.width, size.height + kBMExpandY * 2);
    CGSize bgSize = bgFrame.size;
    container.clipsToBounds = NO;
    cellView.clipsToBounds = NO;
    // 间距不改（微信原生间距与 Muse 一致）；只清掉可能残留的 transform
    if (container.transform.tx != 0 || container.transform.ty != 0) {
        { CGAffineTransform t = {1,0,0,1,0,0}; container.transform = t; }
    }
    UIColor *bg = BMColorFor(isSend, container.traitCollection);
    UIColor *resolvedBg = [bg resolvedColorWithTraitCollection:container.traitCollection];

    // 每次 layout 都确保（轻量判断，值没变不重设）：
    // 微信复用 cell 会重显背景图，主题盒子/锤子可能在 layout 后覆盖，
    // 不能靠状态缓存整段跳过。
    for (UIView *inner in container.subviews) {
        if (BMClassNameIs(inner, @"YYAsyncImageView") && !inner.hidden) {
            inner.hidden = YES;
        }
    }
    if (container.backgroundColor != nil &&
        ![container.backgroundColor isEqual:[UIColor clearColor]]) {
        container.backgroundColor = [UIColor clearColor];
    }

    UIBezierPath *path = BMGroupedPath(bgSize, pos, isSend); // 路径走缓存（扩展后尺寸）

    // 自加背景层填色（不依赖容器底色），插到最底层
    CAShapeLayer *bgLayer = objc_getAssociatedObject(container, &kBMBgLayerKey);
    if (!bgLayer || bgLayer.superlayer != container.layer) {
        bgLayer = [CAShapeLayer layer];
        bgLayer.name = @"BMGroupedBg";
        [container.layer insertSublayer:bgLayer atIndex:0];
        objc_setAssociatedObject(container, &kBMBgLayerKey, bgLayer,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!(bgLayer.frame.origin.x==bgFrame.origin.x && bgLayer.frame.origin.y==bgFrame.origin.y && bgLayer.frame.size.width==bgFrame.size.width && bgLayer.frame.size.height==bgFrame.size.height)) {
        bgLayer.frame = bgFrame;
    }
    if (bgLayer.path != path.CGPath) bgLayer.path = path.CGPath;
    if (!bgLayer.fillColor ||
        bgLayer.fillColor != resolvedBg.CGColor) {
        bgLayer.fillColor = resolvedBg.CGColor;
    }

    // mask 圆角裁剪（复用已有 mask layer，被覆盖掉就重加）
    CAShapeLayer *mask = nil;
    if ([container.layer.mask isKindOfClass:[CAShapeLayer class]] &&
        [container.layer.mask.name isEqualToString:@"BMGroupedMask"]) {
        mask = (CAShapeLayer *)container.layer.mask;
    } else {
        mask = [CAShapeLayer layer];
        mask.name = @"BMGroupedMask";
        container.layer.mask = mask;
    }
    if (!(mask.frame.origin.x==bgFrame.origin.x && mask.frame.origin.y==bgFrame.origin.y && mask.frame.size.width==bgFrame.size.width && mask.frame.size.height==bgFrame.size.height)) {
        mask.frame = bgFrame;
    }
    if (mask.path != path.CGPath) mask.path = path.CGPath;

    // 文字颜色：状态没变跳过（尺寸+位置+方向+颜色版本+深浅模式）
    NSString *state = [NSString stringWithFormat:@"%.0fx%.0f-%ld-%d-%ld-%ld",
                       size.width, size.height, (long)pos, isSend,
                       (long)BMColorVersion,
                       (long)container.traitCollection.userInterfaceStyle];
    BOOL stateChanged =
        ![objc_getAssociatedObject(container, &kBMStateKey) isEqualToString:state];
    if (stateChanged) {
        objc_setAssociatedObject(container, &kBMStateKey, state,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIColor *textColor = BMTextColorForBackground(bg, container.traitCollection);
        for (UIView *inner in container.subviews) {
            if ([inner isKindOfClass:[UILabel class]]) {
                ((UILabel *)inner).textColor = [textColor colorWithAlphaComponent:0.65];
            } else if (BMClassNameIs(inner, @"RichTextView") &&
                       [inner respondsToSelector:@selector(setTextColor:)]) {
                // 【未验证】RichTextView 是否吃 textColor，不吃也无害
                ((void (*)(id, SEL, UIColor *))objc_msgSend)(inner, @selector(setTextColor:), textColor);
            }
        }
    }

    static dispatch_once_t onceApply;
    dispatch_once(&onceApply, ^{
        BOOL bgHidden = YES;
        for (UIView *inner in container.subviews) {
            if (BMClassNameIs(inner, @"YYAsyncImageView") && !inner.hidden) bgHidden = NO;
        }
        BMLog([NSString stringWithFormat:
               @"first apply: container frame=%@ isSend=%d pos=%ld color=%@ bgImageHidden=%d bgLayer=%@",
               NSStringFromCGRect(container.frame), isSend, (long)pos,
               resolvedBg, bgHidden,
               bgLayer.superlayer == container.layer ? @"inPlace" : @"MISSING"]);
    });
}

// 邻居可能后于本 cell layout，合并一轮可见 cell 修正（每 runloop 至多一轮）
static void BMScheduleVisiblePass(UIView *cellView) {
    UITableView *table = nil;
    for (UIView *v = cellView.superview; v; v = v.superview) {
        if ([v isKindOfClass:[UITableView class]]) { table = (UITableView *)v; break; }
    }
    if (!table) return;
    if (objc_getAssociatedObject(table, &kBMScheduledKey)) return;
    objc_setAssociatedObject(table, &kBMScheduledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UITableView *weakTable = table;
    dispatch_async(dispatch_get_main_queue(), ^{
        UITableView *t = weakTable;
        if (!t) return;
        objc_setAssociatedObject(t, &kBMScheduledKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        Class textCls = BMTextCellClass;
        if (!textCls) return;
        for (UITableViewCell *cell in t.visibleCells) {
            for (UIView *sub in cell.contentView.subviews) {
                if ([sub isKindOfClass:textCls]) BMApplyToCellView(sub);
            }
        }
    });
}

#pragma mark - 改色设置（自绘调色页）

@class BMColorPickerVC;

@interface BMSettingsHelper : NSObject
+ (instancetype)shared;
- (void)showSettingsMenu;
- (void)settingsButtonTapped:(id)sender;
- (void)refreshVisibleBubbles;
- (UIViewController *)topViewController;
@end

// 饱和度/明度色板：底色=当前色相，横向白->透明，纵向透明->黑；拖动/点按选色
@interface BMSVBoardView : UIView
@property (nonatomic) CGFloat hue, saturation, brightness;
@property (nonatomic, copy) void (^onChange)(void);
- (void)refresh;
@end

@implementation BMSVBoardView {
    CAGradientLayer *_hueLayer, *_whiteLayer, *_blackLayer;
    UIView *_thumb;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.layer.cornerRadius = 6;
        self.layer.masksToBounds = YES;
        _hueLayer = [CAGradientLayer layer];
        _whiteLayer = [CAGradientLayer layer];
        _whiteLayer.startPoint = CGPointMake(0, 0.5);
        _whiteLayer.endPoint = CGPointMake(1, 0.5);
        _whiteLayer.colors = @[(id)[UIColor whiteColor].CGColor,
                               (id)[UIColor colorWithWhite:1 alpha:0].CGColor];
        _blackLayer = [CAGradientLayer layer];
        _blackLayer.startPoint = CGPointMake(0.5, 0);
        _blackLayer.endPoint = CGPointMake(0.5, 1);
        _blackLayer.colors = @[(id)[UIColor colorWithWhite:0 alpha:0].CGColor,
                               (id)[UIColor blackColor].CGColor];
        [self.layer addSublayer:_hueLayer];
        [self.layer addSublayer:_whiteLayer];
        [self.layer addSublayer:_blackLayer];
        _thumb = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 26, 26)];
        _thumb.layer.cornerRadius = 13;
        _thumb.layer.borderWidth = 2.5;
        _thumb.layer.borderColor = [UIColor whiteColor].CGColor;
        _thumb.layer.shadowColor = [UIColor blackColor].CGColor;
        _thumb.layer.shadowOpacity = 0.35;
        _thumb.layer.shadowRadius = 3;
        _thumb.userInteractionEnabled = NO;
        [self addSubview:_thumb];
        [self addGestureRecognizer:[[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(handleTouch:)]];
        [self addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(handleTouch:)]];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _hueLayer.frame = _whiteLayer.frame = _blackLayer.frame = self.bounds;
    [self refresh];
}
- (void)refresh {
    UIColor *pure = [UIColor colorWithHue:self.hue saturation:1 brightness:1 alpha:1];
    _hueLayer.colors = @[(id)pure.CGColor, (id)pure.CGColor];
    _thumb.center = CGPointMake(self.saturation * self.bounds.size.width,
                                (1 - self.brightness) * self.bounds.size.height);
    _thumb.backgroundColor = [UIColor colorWithHue:self.hue
                                        saturation:self.saturation
                                        brightness:self.brightness alpha:1];
}
- (void)handleTouch:(UIGestureRecognizer *)gr {
    CGPoint p = [gr locationInView:self];
    CGFloat w = MAX(self.bounds.size.width, 1), h = MAX(self.bounds.size.height, 1);
    self.saturation = MIN(MAX(p.x / w, 0), 1);
    self.brightness = MIN(MAX(1 - p.y / h, 0), 1);
    [self refresh];
    if (self.onChange) self.onChange();
}
@end

// 色相条：竖向彩虹渐变，拖动/点按选色相
@interface BMHueStripView : UIView
@property (nonatomic) CGFloat hue;
@property (nonatomic, copy) void (^onChange)(void);
- (void)refresh;
@end

@implementation BMHueStripView {
    CAGradientLayer *_rainbow;
    UIView *_thumb;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.layer.cornerRadius = 6;
        self.layer.masksToBounds = YES;
        _rainbow = [CAGradientLayer layer];
        _rainbow.startPoint = CGPointMake(0.5, 0);
        _rainbow.endPoint = CGPointMake(0.5, 1);
        NSMutableArray *colors = [NSMutableArray array];
        for (NSInteger i = 0; i <= 6; i++) {
            [colors addObject:(id)[UIColor colorWithHue:i / 6.0
                                             saturation:1 brightness:1 alpha:1].CGColor];
        }
        _rainbow.colors = colors;
        [self.layer addSublayer:_rainbow];
        _thumb = [[UIView alloc] init];
        _thumb.layer.borderWidth = 2.5;
        _thumb.layer.borderColor = [UIColor whiteColor].CGColor;
        _thumb.layer.cornerRadius = 5;
        _thumb.layer.shadowColor = [UIColor blackColor].CGColor;
        _thumb.layer.shadowOpacity = 0.35;
        _thumb.layer.shadowRadius = 3;
        _thumb.userInteractionEnabled = NO;
        [self addSubview:_thumb];
        [self addGestureRecognizer:[[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(handleTouch:)]];
        [self addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(handleTouch:)]];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _rainbow.frame = self.bounds;
    [self refresh];
}
- (void)refresh {
    CGFloat h = self.bounds.size.height;
    _thumb.frame = CGRectMake(-2, self.hue * h - 7, self.bounds.size.width + 4, 14);
}
- (void)handleTouch:(UIGestureRecognizer *)gr {
    CGFloat h = MAX(self.bounds.size.height, 1);
    self.hue = MIN(MAX([gr locationInView:self].y / h, 0), 0.999);
    [self refresh];
    if (self.onChange) self.onChange();
}
@end

// 调色页：发送/接收 + 亮/深四项一页切换，草稿确认才保存、取消不保存
@interface BMColorPickerVC : UIViewController <UITextFieldDelegate>
@end

@implementation BMColorPickerVC {
    BOOL _isSend, _isDark;
    NSMutableDictionary<NSString *, UIColor *> *_draft; // 四项草稿
    CGFloat _hue, _sat, _bri, _alpha;
    UILabel *_titleLabel;
    UISegmentedControl *_sideSeg, *_modeSeg;
    UITextField *_hexField;
    UIView *_dot;
    BMSVBoardView *_board;
    BMHueStripView *_strip;
    UISlider *_sliders[4];
    UITextField *_valueFields[4];
    UIView *_previewBox;
    NSMutableArray<UIView *> *_previewBubbles;
    NSMutableArray<UILabel *> *_previewLabels;
    NSMutableArray<CAShapeLayer *> *_previewLayers;
}

- (UIColor *)draftColor {
    NSString *key = BMColorKey(_isSend, _isDark);
    return _draft[key] ?: BMCustomColor(key) ?: BMDefaultColor(_isSend, _isDark);
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _draft = [NSMutableDictionary dictionary];
    _previewBubbles = [NSMutableArray array];
    _previewLabels = [NSMutableArray array];
    _previewLayers = [NSMutableArray array];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    UIView *content = [[UIView alloc] init];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:content];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [content.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    // 顶部：取消 / 标题 / 确认
    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancel setTitle:@"取消" forState:UIControlStateNormal];
    cancel.titleLabel.font = [UIFont systemFontOfSize:16];
    [cancel addTarget:self action:@selector(cancelTapped)
     forControlEvents:UIControlEventTouchUpInside];
    UIButton *confirm = [UIButton buttonWithType:UIButtonTypeSystem];
    [confirm setTitle:@"确认" forState:UIControlStateNormal];
    confirm.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [confirm setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    confirm.backgroundColor = [UIColor systemBlueColor];
    confirm.layer.cornerRadius = 18;
    [confirm addTarget:self action:@selector(confirmTapped)
      forControlEvents:UIControlEventTouchUpInside];
    _titleLabel = [[UILabel alloc] init];
    _titleLabel.font = [UIFont boldSystemFontOfSize:17];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    for (UIView *v in @[cancel, confirm, _titleLabel]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:v];
    }
    [NSLayoutConstraint activateConstraints:@[
        [cancel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [cancel.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
        [cancel.widthAnchor constraintEqualToConstant:64],
        [cancel.heightAnchor constraintEqualToConstant:36],
        [confirm.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [confirm.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
        [confirm.widthAnchor constraintEqualToConstant:72],
        [confirm.heightAnchor constraintEqualToConstant:36],
        [_titleLabel.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:confirm.centerYAnchor],
    ]];

    // 发送/接收 + 亮色/深色 分段
    _sideSeg = [[UISegmentedControl alloc] initWithItems:@[@"我发送", @"对方发送"]];
    _modeSeg = [[UISegmentedControl alloc] initWithItems:@[@"亮色模式", @"深色模式"]];
    _sideSeg.selectedSegmentIndex = 0;
    _modeSeg.selectedSegmentIndex =
        self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark ? 1 : 0;
    _isSend = YES;
    _isDark = _modeSeg.selectedSegmentIndex == 1;
    for (UISegmentedControl *seg in @[_sideSeg, _modeSeg]) {
        seg.translatesAutoresizingMaskIntoConstraints = NO;
        [seg addTarget:self action:@selector(segmentChanged)
      forControlEvents:UIControlEventValueChanged];
        [content addSubview:seg];
    }
    [NSLayoutConstraint activateConstraints:@[
        [_sideSeg.topAnchor constraintEqualToAnchor:confirm.bottomAnchor constant:14],
        [_sideSeg.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [_sideSeg.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [_sideSeg.heightAnchor constraintEqualToConstant:36],
        [_modeSeg.topAnchor constraintEqualToAnchor:_sideSeg.bottomAnchor constant:10],
        [_modeSeg.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [_modeSeg.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [_modeSeg.heightAnchor constraintEqualToConstant:36],
    ]];

    // Hex + 当前色圆点
    UILabel *hexLabel = [[UILabel alloc] init];
    hexLabel.text = @"Hex";
    hexLabel.font = [UIFont systemFontOfSize:16];
    _hexField = [[UITextField alloc] init];
    _hexField.borderStyle = UITextBorderStyleRoundedRect;
    _hexField.font = [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightRegular];
    _hexField.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
    _hexField.returnKeyType = UIReturnKeyDone;
    _hexField.delegate = self;
    _dot = [[UIView alloc] init];
    _dot.layer.cornerRadius = 22;
    _dot.layer.borderWidth = 1;
    _dot.layer.borderColor = [UIColor separatorColor].CGColor;
    for (UIView *v in @[hexLabel, _hexField, _dot]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:v];
    }
    [NSLayoutConstraint activateConstraints:@[
        [hexLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [hexLabel.centerYAnchor constraintEqualToAnchor:_hexField.centerYAnchor],
        [_hexField.topAnchor constraintEqualToAnchor:_modeSeg.bottomAnchor constant:14],
        [_hexField.leadingAnchor constraintEqualToAnchor:hexLabel.trailingAnchor constant:12],
        [_hexField.heightAnchor constraintEqualToConstant:44],
        [_dot.leadingAnchor constraintEqualToAnchor:_hexField.trailingAnchor constant:14],
        [_dot.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [_dot.centerYAnchor constraintEqualToAnchor:_hexField.centerYAnchor],
        [_dot.widthAnchor constraintEqualToConstant:44],
        [_dot.heightAnchor constraintEqualToConstant:44],
    ]];

    // 色板 + 色相条
    _board = [[BMSVBoardView alloc] init];
    _strip = [[BMHueStripView alloc] init];
    __weak typeof(self) weakSelf = self;
    _board.onChange = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s->_sat = s->_board.saturation;
        s->_bri = s->_board.brightness;
        [s applyCurrentColor];
    };
    _strip.onChange = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s->_hue = s->_strip.hue;
        s->_board.hue = s->_hue;
        [s->_board refresh];
        [s applyCurrentColor];
    };
    for (UIView *v in @[_board, _strip]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:v];
    }
    [NSLayoutConstraint activateConstraints:@[
        [_board.topAnchor constraintEqualToAnchor:_hexField.bottomAnchor constant:14],
        [_board.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [_board.heightAnchor constraintEqualToConstant:230],
        [_strip.topAnchor constraintEqualToAnchor:_board.topAnchor],
        [_strip.bottomAnchor constraintEqualToAnchor:_board.bottomAnchor],
        [_strip.leadingAnchor constraintEqualToAnchor:_board.trailingAnchor constant:12],
        [_strip.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [_strip.widthAnchor constraintEqualToConstant:34],
    ]];

    // R G B A 滑杆 + 数值框
    NSArray *names = @[@"R", @"G", @"B", @"A"];
    NSArray *tints = @[[UIColor systemRedColor], [UIColor systemGreenColor],
                       [UIColor systemBlueColor], [UIColor systemGrayColor]];
    UIView *anchor = _board;
    for (NSInteger i = 0; i < 4; i++) {
        UILabel *name = [[UILabel alloc] init];
        name.text = names[i];
        name.font = [UIFont systemFontOfSize:16];
        UISlider *slider = [[UISlider alloc] init];
        slider.minimumValue = 0;
        slider.maximumValue = (i == 3) ? 100 : 255;
        slider.tintColor = tints[i];
        slider.tag = i;
        [slider addTarget:self action:@selector(sliderChanged:)
         forControlEvents:UIControlEventValueChanged];
        UITextField *value = [[UITextField alloc] init];
        value.borderStyle = UITextBorderStyleRoundedRect;
        value.keyboardType = UIKeyboardTypeNumberPad;
        value.textAlignment = NSTextAlignmentCenter;
        value.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightRegular];
        value.tag = i;
        value.delegate = self;
        _sliders[i] = slider;
        _valueFields[i] = value;
        for (UIView *v in @[name, slider, value]) {
            v.translatesAutoresizingMaskIntoConstraints = NO;
            [content addSubview:v];
        }
        [NSLayoutConstraint activateConstraints:@[
            [name.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
            [name.centerYAnchor constraintEqualToAnchor:slider.centerYAnchor],
            [name.widthAnchor constraintEqualToConstant:20],
            [slider.topAnchor constraintEqualToAnchor:anchor.bottomAnchor constant:(i == 0 ? 16 : 6)],
            [slider.leadingAnchor constraintEqualToAnchor:name.trailingAnchor constant:10],
            [slider.heightAnchor constraintEqualToConstant:36],
            [value.leadingAnchor constraintEqualToAnchor:slider.trailingAnchor constant:12],
            [value.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
            [value.centerYAnchor constraintEqualToAnchor:slider.centerYAnchor],
            [value.widthAnchor constraintEqualToConstant:62],
            [value.heightAnchor constraintEqualToConstant:36],
        ]];
        anchor = slider;
    }

    // 预设色圆点 + 恢复默认
    NSArray *presets = @[
        [UIColor colorWithWhite:0.07 alpha:1],
        [UIColor colorWithWhite:0.96 alpha:1],
        [UIColor colorWithRed:0.58 green:0.93 blue:0.41 alpha:1],
        [UIColor colorWithRed:0.17 green:0.50 blue:1.00 alpha:1],
        [UIColor colorWithRed:1.00 green:0.56 blue:0.67 alpha:1],
        [UIColor colorWithWhite:0.50 alpha:1],
        [UIColor colorWithRed:1.00 green:0.62 blue:0.04 alpha:1],
        [UIColor colorWithRed:0.69 green:0.32 blue:0.87 alpha:1],
    ];
    UIStackView *presetRow = [[UIStackView alloc] init];
    presetRow.axis = UILayoutConstraintAxisHorizontal;
    presetRow.distribution = UIStackViewDistributionEqualSpacing;
    presetRow.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:presetRow];
    for (UIColor *color in presets) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.backgroundColor = color;
        b.layer.cornerRadius = 19;
        b.layer.borderWidth = 1;
        b.layer.borderColor = [UIColor separatorColor].CGColor;
        objc_setAssociatedObject(b, "bmPresetColor", color,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [b addTarget:self action:@selector(presetTapped:)
    forControlEvents:UIControlEventTouchUpInside];
        [b.widthAnchor constraintEqualToConstant:38].active = YES;
        [b.heightAnchor constraintEqualToConstant:38].active = YES;
        [presetRow addArrangedSubview:b];
    }
    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    [reset setTitle:@"恢复默认" forState:UIControlStateNormal];
    reset.titleLabel.font = [UIFont systemFontOfSize:14];
    [reset addTarget:self action:@selector(resetTapped)
    forControlEvents:UIControlEventTouchUpInside];
    reset.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:reset];
    [NSLayoutConstraint activateConstraints:@[
        [presetRow.topAnchor constraintEqualToAnchor:anchor.bottomAnchor constant:14],
        [presetRow.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [presetRow.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [presetRow.heightAnchor constraintEqualToConstant:38],
        [reset.topAnchor constraintEqualToAnchor:presetRow.bottomAnchor constant:6],
        [reset.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
    ]];

    // 底部气泡预览：3 条连发（第一条四角全大、后两条靠头像上角小）
    _previewBox = [[UIView alloc] init];
    _previewBox.layer.cornerRadius = 14;
    _previewBox.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_previewBox];
    NSArray *texts = @[@"气泡预览第一条", @"连发第二条", @"连发第三条"];
    for (NSInteger i = 0; i < 3; i++) {
        UIView *bubble = [[UIView alloc] init];
        CAShapeLayer *layer = [CAShapeLayer layer];
        [bubble.layer addSublayer:layer];
        UILabel *label = [[UILabel alloc] init];
        label.text = texts[i];
        label.font = [UIFont systemFontOfSize:16];
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [bubble addSubview:label];
        // 预览气泡手动 frame 布局（layoutPreview），不用自动布局约束
        [_previewBox addSubview:bubble];
        [_previewBubbles addObject:bubble];
        [_previewLabels addObject:label];
        [_previewLayers addObject:layer];
        [NSLayoutConstraint activateConstraints:@[
            [label.leadingAnchor constraintEqualToAnchor:bubble.leadingAnchor constant:14],
            [label.trailingAnchor constraintEqualToAnchor:bubble.trailingAnchor constant:-14],
            [label.topAnchor constraintEqualToAnchor:bubble.topAnchor constant:14],
            [label.bottomAnchor constraintEqualToAnchor:bubble.bottomAnchor constant:-14],
        ]];
    }
    [NSLayoutConstraint activateConstraints:@[
        [_previewBox.topAnchor constraintEqualToAnchor:reset.bottomAnchor constant:8],
        [_previewBox.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [_previewBox.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [_previewBox.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-24],
        [_previewBox.heightAnchor constraintEqualToConstant:200],
    ]];
    [self loadCurrentItem];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutPreview];
}

- (void)layoutPreview {
    if (!_previewBox) return;
    CGFloat boxW = _previewBox.bounds.size.width;
    CGFloat y = 14;
    BMGroupPosition positions[3] = {BMGroupFirst, BMGroupMiddle, BMGroupLast};
    UIColor *color = [self currentColor];
    for (NSInteger i = 0; i < 3; i++) {
        UIView *bubble = _previewBubbles[i];
        UILabel *label = _previewLabels[i];
        CGSize textSize = [label sizeThatFits:CGSizeMake(boxW - 80, 100)];
        CGFloat w = textSize.width + 28, h = textSize.height + 28;
        CGFloat x = _isSend ? (boxW - 14 - w) : 14;
        bubble.frame = CGRectMake(x, y, w, h);
        CAShapeLayer *layer = _previewLayers[i];
        layer.frame = bubble.bounds;
        layer.path = BMGroupedPath(CGSizeMake(w, h), positions[i], _isSend).CGPath;
        layer.fillColor = color.CGColor;
        label.textColor = BMTextColorForBackground(color, self.traitCollection);
        y += h + 6;
    }
    _previewBox.backgroundColor = _isDark
        ? [UIColor colorWithWhite:0.10 alpha:1]
        : [UIColor colorWithWhite:0.93 alpha:1];
}

- (UIColor *)currentColor {
    return [UIColor colorWithHue:_hue saturation:_sat brightness:_bri alpha:_alpha];
}

// 把当前 HSB/alpha 写回草稿并刷新全部控件（滑杆/数值/Hex/圆点/预览）
- (void)applyCurrentColor {
    UIColor *color = [self currentColor];
    _draft[BMColorKey(_isSend, _isDark)] = color;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    [color getRed:&r green:&g blue:&b alpha:&a];
    NSInteger values[4] = {lround(r * 255), lround(g * 255), lround(b * 255), lround(a * 100)};
    for (NSInteger i = 0; i < 4; i++) {
        _sliders[i].value = values[i];
        if (!_valueFields[i].isFirstResponder) {
            _valueFields[i].text = [NSString stringWithFormat:@"%ld", (long)values[i]];
        }
    }
    if (!_hexField.isFirstResponder) {
        _hexField.text = [NSString stringWithFormat:@"#%02lX%02lX%02lX",
                          (long)values[0], (long)values[1], (long)values[2]];
    }
    _dot.backgroundColor = color;
    [self layoutPreview];
}

// 切换发送/接收或亮/深：载入该项草稿（或已存/默认）到控件
- (void)loadCurrentItem {
    _titleLabel.text = [NSString stringWithFormat:@"%@%@气泡颜色",
                        _isDark ? @"夜晚" : @"白天", _isSend ? @"发送" : @"接收"];
    UIColor *color = [self draftColor];
    CGFloat h = 0, s = 0, v = 0, a = 1;
    if (![color getHue:&h saturation:&s brightness:&v alpha:&a]) {
        CGFloat w = 0;
        [color getWhite:&w alpha:&a];
        h = 0; s = 0; v = w;
    }
    _hue = h; _sat = s; _bri = v; _alpha = a;
    _board.hue = h; _board.saturation = s; _board.brightness = v;
    [_board refresh];
    _strip.hue = h;
    [_strip refresh];
    [self applyCurrentColor];
}

- (void)segmentChanged {
    _isSend = _sideSeg.selectedSegmentIndex == 0;
    _isDark = _modeSeg.selectedSegmentIndex == 1;
    [self loadCurrentItem];
}

- (void)sliderChanged:(UISlider *)slider {
    CGFloat r = _sliders[0].value / 255.0;
    CGFloat g = _sliders[1].value / 255.0;
    CGFloat b = _sliders[2].value / 255.0;
    _alpha = _sliders[3].value / 100.0;
    UIColor *color = [UIColor colorWithRed:r green:g blue:b alpha:_alpha];
    CGFloat h = 0, s = 0, v = 0, a = 1;
    if ([color getHue:&h saturation:&s brightness:&v alpha:&a]) {
        // 灰阶时色相无意义，保留原色相避免色板跳变
        if (s > 0.001) _hue = h;
        _sat = s; _bri = v;
    }
    _board.hue = _hue; _board.saturation = _sat; _board.brightness = _bri;
    [_board refresh];
    _strip.hue = _hue;
    [_strip refresh];
    [self applyCurrentColor];
}

- (void)presetTapped:(UIButton *)sender {
    UIColor *color = objc_getAssociatedObject(sender, "bmPresetColor");
    if (!color) return;
    CGFloat h = 0, s = 0, v = 0, a = 1;
    if (![color getHue:&h saturation:&s brightness:&v alpha:&a]) {
        CGFloat w = 0;
        [color getWhite:&w alpha:&a];
        h = _hue; s = 0; v = w;
    }
    _hue = h; _sat = s; _bri = v; _alpha = 1;
    _board.hue = h; _board.saturation = s; _board.brightness = v;
    [_board refresh];
    _strip.hue = h;
    [_strip refresh];
    [self applyCurrentColor];
}

- (void)resetTapped {
    NSString *key = BMColorKey(_isSend, _isDark);
    [_draft removeObjectForKey:key];
    // 用默认色载入，并标记确认时清掉已存自定义（草稿放默认色等效）
    _draft[key] = BMDefaultColor(_isSend, _isDark);
    [self loadCurrentItem];
}

- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil]; // 不保存
}

- (void)confirmTapped {
    for (NSString *key in _draft) {
        BMSetCustomColor(key, _draft[key]);
    }
    BMLog([NSString stringWithFormat:@"color set: %@ items via picker page",
           @(_draft.count)]);
    [[BMSettingsHelper shared] refreshVisibleBubbles];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    if (textField == _hexField) {
        NSString *hex = [[textField.text stringByReplacingOccurrencesOfString:@"#"
                                                                    withString:@""]
                         stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceCharacterSet]];
        unsigned int rgb = 0;
        if (hex.length == 6 &&
            [[NSScanner scannerWithString:hex] scanHexInt:&rgb]) {
            UIColor *color = [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                                             green:((rgb >> 8) & 0xFF) / 255.0
                                              blue:(rgb & 0xFF) / 255.0
                                             alpha:_alpha];
            CGFloat h = 0, s = 0, v = 0, a = 1;
            if ([color getHue:&h saturation:&s brightness:&v alpha:&a]) {
                if (s > 0.001) _hue = h;
                _sat = s; _bri = v;
            }
            _board.hue = _hue; _board.saturation = _sat; _board.brightness = _bri;
            [_board refresh];
            _strip.hue = _hue;
            [_strip refresh];
        }
        [self applyCurrentColor]; // 无效输入回填当前色
        return;
    }
    // RGBA 数值框
    NSInteger max = (textField.tag == 3) ? 100 : 255;
    NSInteger value = MIN(MAX(textField.text.integerValue, 0), max);
    _sliders[textField.tag].value = value;
    [self sliderChanged:_sliders[textField.tag]];
}
@end

@implementation BMSettingsHelper

+ (instancetype)shared {
    static BMSettingsHelper *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[BMSettingsHelper alloc] init]; });
    return instance;
}

// 当前最顶层 VC：key window 根 VC 起，跟随 presented / 导航栈 / tab 选中页
- (UIViewController *)topViewController {
    UIWindow *window = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.isKeyWindow) { window = w; break; }
        }
        if (window) break;
    }
    if (!window) window = [UIApplication sharedApplication].windows.firstObject;
    UIViewController *vc = window.rootViewController;
    while (vc) {
        if (vc.presentedViewController) {
            vc = vc.presentedViewController;
        } else if ([vc isKindOfClass:[UINavigationController class]] &&
                   ((UINavigationController *)vc).visibleViewController) {
            vc = ((UINavigationController *)vc).visibleViewController;
        } else if ([vc isKindOfClass:[UITabBarController class]] &&
                   ((UITabBarController *)vc).selectedViewController) {
            vc = ((UITabBarController *)vc).selectedViewController;
        } else {
            break;
        }
    }
    return vc;
}

// 递归找可见文本气泡重新 apply（只在改色时跑一次，不轮询）
- (void)refreshInView:(UIView *)view {
    if (BMTextCellClass && [view isKindOfClass:BMTextCellClass]) {
        BMApplyToCellView(view);
    }
    for (UIView *sub in view.subviews) {
        [self refreshInView:sub];
    }
}

- (void)refreshVisibleBubbles {
    BMColorVersion++; // 令文字色状态缓存失效
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            [self refreshInView:window];
        }
    }
}

- (void)showSettingsMenu {
    BMColorPickerVC *picker = [[BMColorPickerVC alloc] init];
    picker.modalPresentationStyle = UIModalPresentationPageSheet;
    [[self topViewController] presentViewController:picker animated:YES completion:nil];
}

- (void)settingsButtonTapped:(id)sender {
    [self showSettingsMenu];
}
@end

#pragma mark - Hook


static IMP orig_layoutSubviews = NULL;
static void BM_layoutSubviews(UIView *self, SEL _cmd) {
    if (orig_layoutSubviews) {
        ((void (*)(id, SEL))orig_layoutSubviews)(self, _cmd);
    }
    // 只处理文本气泡；hook 点若落在父类实现上，其他 cell 类型直接放行
    if (BMTextCellClass && [self isKindOfClass:BMTextCellClass]) {
        BMApplyToCellView(self);
        BMScheduleVisiblePass(self);
    }
}

static IMP orig_viewDidAppear = NULL;
static char kBMSettingsButtonKey;

// 设置入口：只对类名含 Setting/More/Profile 的页面（微信「我/设置」页），
// 顶部加一行「气泡颜色」按钮，点击弹改色菜单。只加一次。
// 类名不确定：命中的类名写日志；另外每个新出现的非系统 VC 类名记一行
// （上限 80 个），若没命中可从日志定位真实类名，下一轮补匹配。
static BOOL BMIsSettingsPage(NSString *className) {
    return [className rangeOfString:@"Setting"].location != NSNotFound ||
           [className rangeOfString:@"More"].location != NSNotFound ||
           [className rangeOfString:@"Profile"].location != NSNotFound;
}

static UITableView *BMFindTableView(UIView *view, NSInteger depth) {
    if ([view isKindOfClass:[UITableView class]]) return (UITableView *)view;
    if (depth <= 0) return nil;
    for (UIView *sub in view.subviews) {
        UITableView *t = BMFindTableView(sub, depth - 1);
        if (t) return t;
    }
    return nil;
}

static void BMAddSettingsButton(UIViewController *vc) {
    if (objc_getAssociatedObject(vc, &kBMSettingsButtonKey)) return;
    objc_setAssociatedObject(vc, &kBMSettingsButtonKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIView *bar = [[UIView alloc] init];
    bar.backgroundColor = [UIColor secondarySystemBackgroundColor];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:@"气泡颜色  ›" forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:16];
    button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button addTarget:[BMSettingsHelper shared]
               action:@selector(settingsButtonTapped:)
     forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:button];
    [vc.view addSubview:bar];
    UILayoutGuide *safe = vc.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [bar.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [bar.leadingAnchor constraintEqualToAnchor:vc.view.leadingAnchor],
        [bar.trailingAnchor constraintEqualToAnchor:vc.view.trailingAnchor],
        [bar.heightAnchor constraintEqualToConstant:52],
        [button.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:16],
        [button.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-16],
        [button.topAnchor constraintEqualToAnchor:bar.topAnchor],
        [button.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor],
    ]];
    // 表格内容下移一行，避免被按钮行盖住（只加一次，靠上面的关联标记保证）
    UITableView *table = BMFindTableView(vc.view, 3);
    if (table) {
        UIEdgeInsets inset = table.contentInset;
        inset.top += 52;
        table.contentInset = inset;
        table.scrollIndicatorInsets = inset;
    }
    BMLog([NSString stringWithFormat:@"settings button added on %@ (table=%@)",
           NSStringFromClass([vc class]), table ? @"found" : @"none"]);
}

static void BM_viewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) {
        ((void (*)(id, SEL, BOOL))orig_viewDidAppear)(self, _cmd, animated);
    }
    NSString *className = NSStringFromClass([self class]);
    if (BMIsSettingsPage(className)) {
        BMAddSettingsButton(self);
        return;
    }
    // 诊断：记录新出现的非系统 VC 类名（每个只记一次，上限 80）
    static NSMutableSet<NSString *> *seen;
    static dispatch_once_t onceSeen;
    dispatch_once(&onceSeen, ^{ seen = [NSMutableSet set]; });
    if (seen.count < 80 && ![seen containsObject:className] &&
        ![className hasPrefix:@"UI"] && ![className hasPrefix:@"_"]) {
        [seen addObject:className];
        BMLog([NSString stringWithFormat:@"vc seen: %@", className]);
    }
}

// 安全 swizzle：先用 class_addMethod 把原实现复制到目标类自己身上
// （方法若继承自父类，这一步在目标类上新增同名方法；若目标类已有，add 失败无妨），
// 再只改目标类自己的方法实现，绝不波及父类/所有 UIView/UIViewController。
static BOOL BMSwizzleOnClass(Class cls, SEL sel, IMP newIMP, IMP *origOut) {
    if (!cls) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    IMP orig = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);
    class_addMethod(cls, sel, orig, types); // 已有自有方法时返回 NO，正常
    Method target = class_getInstanceMethod(cls, sel);
    if (!target) return NO;
    if (origOut) *origOut = orig;
    method_setImplementation(target, newIMP);
    return YES;
}


// 文本行加高 10pt，给扩展后的气泡留间距防重叠。
// 只认已可见 cell 里有 TextMessageCellView 的行；识别不了不加高（只扩展背景）。
// 防重入：heightForRow 里取 cellForRow 只读已可见 cell，不创建新 cell。
static IMP orig_heightForRow = NULL;
static BOOL BMInHeightHook = NO;
static CGFloat BM_heightForRow(UIViewController *self, SEL _cmd,
                               UITableView *table, NSIndexPath *indexPath) {
    CGFloat h = orig_heightForRow
        ? ((CGFloat (*)(id, SEL, UITableView *, NSIndexPath *))orig_heightForRow)(self, _cmd, table, indexPath)
        : 0;
    if (h <= 26 || BMInHeightHook || !BMTextCellClass) return h;
    BMInHeightHook = YES;
    UITableViewCell *cell = [table cellForRowAtIndexPath:indexPath];
    BOOL isText = NO;
    if (cell) {
        for (UIView *sub in cell.contentView.subviews) {
            if ([sub isKindOfClass:BMTextCellClass]) { isText = YES; break; }
        }
    }
    BMInHeightHook = NO;
    return isText ? h + kBMExpandY * 2 : h;
}

__attribute__((constructor))
static void BMInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        BMLog(@"=== BubbleMerge v1.4 loaded ===");
        BMTextCellClass = NSClassFromString(@"TextMessageCellView");
        BMLog([NSString stringWithFormat:@"TextMessageCellView: %@",
               BMTextCellClass ? @"found" : @"NOT FOUND"]);
        BOOL layoutOK = BMSwizzleOnClass(BMTextCellClass, @selector(layoutSubviews),
                                         (IMP)BM_layoutSubviews, &orig_layoutSubviews);
        BMLog([NSString stringWithFormat:@"layoutSubviews hook: %@",
               layoutOK ? @"OK" : @"FAILED"]);

        // 设置入口 hook：优先微信基类 MMUIViewController（覆盖其子类页面），
        // 不存在才退回 UIViewController。只做类名匹配，轻量。
        Class vcCls = NSClassFromString(@"MMUIViewController") ?: [UIViewController class];
        BMLog([NSString stringWithFormat:@"viewDidAppear hook class: %@",
               NSStringFromClass(vcCls)]);
        BOOL loadOK = BMSwizzleOnClass(vcCls, @selector(viewDidAppear:),
                                       (IMP)BM_viewDidAppear, &orig_viewDidAppear);
        BMLog([NSString stringWithFormat:@"viewDidAppear hook: %@",
               loadOK ? @"OK" : @"FAILED"]);

        // 文本行加高 hook：聊天基类 BaseMsgContentViewController，
        // 失败只扩展背景不加行高，记日志
        Class chatCls = NSClassFromString(@"BaseMsgContentViewController");
        BOOL heightOK = chatCls && BMSwizzleOnClass(chatCls,
            @selector(tableView:heightForRowAtIndexPath:),
            (IMP)BM_heightForRow, &orig_heightForRow);
        BMLog([NSString stringWithFormat:@"heightForRow hook: %@ (class=%@)",
               heightOK ? @"OK" : @"FAILED/SKIPPED",
               chatCls ? NSStringFromClass(chatCls) : @"NOT FOUND"]);
        // 类不存在就什么都不做，绝不崩
    });
}
