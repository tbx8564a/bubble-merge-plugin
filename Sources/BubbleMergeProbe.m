// BubbleMergeProbe.m
// 消息合并分组圆角气泡插件 — 正式版 v0.9
// 目标：微信 8.0.81 / LCSign 注入 / arm64 dylib
//
// 探针实测结构（2026-12-30，微信 8.0.81）：
//   TextMessageCellView 内有一个普通 UIView 气泡容器
//   （接收 frame.x≈62 / 发送靠右），内含 YYAsyncImageView（气泡背景图，
//   带小尾巴、宽比容器多 5pt）、RichTextView（文字）、UILabel（时间小字）。
//   头像 MMHeadImageView：接收 x=12 / 发送 x=364；连发时只有最后一 条有头像。
//   时间分隔是独立的 ChatTimeCellView。
//
// 本版做法：
//   - 只处理 TextMessageCellView（图片/语音/分享卡片不动，避免误伤内容图）。
//   - 隐藏 YYAsyncImageView 背景图，自加 CAShapeLayer 背景层填色+分组圆角
//     （大 18pt / 小 6pt），不依赖容器 backgroundColor（可能被微信/主题盒子清掉）。
//   - 分组判断：同侧邻居 + 头像信号（有头像=一组最后一 条）+ 时间 cell 断开。
//   - 改色设置：「我/设置」页顶部「气泡颜色」按钮行（不要三指手势），
//     一级选白天发送/白天接收/夜晚发送/夜晚接收，二级选预设色或色盘自定义
//     （UIColorPickerViewController，选色实时保存刷新），
//     四项独立存 NSUserDefaults，当前模式立即刷新。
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

static const CGFloat kBMBigRadius   = 18.0;
static const CGFloat kBMSmallRadius = 6.0;
static const CGFloat kBMGroupGapReduce = 6.0; // v0.9 连发组内间距缩小量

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
    BMGroupSingle = 0,  // 单条：靠头像下角小
    BMGroupFirst  = 1,  // 连发第一条：靠头像下角小
    BMGroupMiddle = 2,  // 连发中间条：靠头像上下都小
    BMGroupLast   = 3   // 连发最后一 条：靠头像上角小、下角大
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

static BOOL BMHasAvatar(UIView *cellView) {
    return BMFindSubview(cellView, @"MMHeadImageView") != nil;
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

// 邻居 cell 的信息：是否时间分隔、是否同侧、是否有头像
// 返回 NO 表示邻居不存在/识别不了（视为断开）
static BOOL BMNeighborInfo(UITableView *table, NSIndexPath *indexPath,
                           BOOL *outIsTime, BOOL *outIsSend, BOOL *outHasAvatar) {
    *outIsTime = NO; *outIsSend = NO; *outHasAvatar = NO;
    if (!table || !indexPath) return NO;
    UITableViewCell *cell = [table cellForRowAtIndexPath:indexPath];
    if (!cell) return NO; // 不可见（屏外），识别不了
    for (UIView *sub in cell.contentView.subviews) {
        NSString *name = NSStringFromClass([sub class]);
        if (![name hasSuffix:@"CellView"]) continue;
        if ([name isEqualToString:@"ChatTimeCellView"]) {
            *outIsTime = YES;
            return YES;
        }
        *outHasAvatar = BMHasAvatar(sub);
        UIView *avatar = BMFindSubview(sub, @"MMHeadImageView");
        if (avatar) {
            *outIsSend = avatar.frame.origin.x > 100;
            return YES;
        }
        UIView *container = BMBubbleContainer(sub);
        if (container) {
            *outIsSend = BMIsSendContainer(container, sub);
            return YES;
        }
        return NO; // 识别不了的 cell 类型，视为断开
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

    BOOL hasAvatar = BMHasAvatar(cellView);

    // 上一条同组？
    BOOL prevSame = NO;
    if (indexPath.row > 0 && !BMHasNameLabel(cellView)) {
        BOOL isTime, nSend, nAvatar;
        NSIndexPath *prev = [NSIndexPath indexPathForRow:indexPath.row - 1
                                               inSection:indexPath.section];
        if (BMNeighborInfo(table, prev, &isTime, &nSend, &nAvatar)) {
            // 上一条有头像 = 它是上一组最后一 条，本条是新组开头
            prevSame = !isTime && (nSend == isSend) && !nAvatar;
        }
    }

    // 下一条同组？本条有头像 = 本组最后一 条（微信连发合并规则，探针实测）
    BOOL nextSame = NO;
    if (!hasAvatar) {
        BOOL isTime, nSend, nAvatar;
        NSIndexPath *next = [NSIndexPath indexPathForRow:indexPath.row + 1
                                               inSection:indexPath.section];
        if (BMNeighborInfo(table, next, &isTime, &nSend, &nAvatar)) {
            nextSame = !isTime && (nSend == isSend);
        } else {
            // 下一条屏外看不见：无头像本身说明后面还有同组消息，先信任头像信号
            nextSame = YES;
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
    if (isSend) { // 头像在右
        if (pos == BMGroupFirst || pos == BMGroupMiddle) br = small;
        if (pos == BMGroupMiddle || pos == BMGroupLast) tr = small;
    } else {      // 头像在左
        if (pos == BMGroupFirst || pos == BMGroupMiddle) bl = small;
        if (pos == BMGroupMiddle || pos == BMGroupLast) tl = small;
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
    // v0.9 连发合并感：组内非第一条气泡上移，缩小与上一条间距（Muse 约 3pt）。
    // 用 transform 而非改 frame：幂等，重复 layout 不会累积漂移。
    CGAffineTransform want = (pos == BMGroupMiddle || pos == BMGroupLast)
        ? CGAffineTransformMakeTranslation(0, -kBMGroupGapReduce)
        : CGAffineTransformIdentity;
    if (container.transform.tx != want.tx || container.transform.ty != want.ty) { // 手动比较，避开 CoreGraphics 链接问题（v0.4 教训）
        container.transform = want;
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

    UIBezierPath *path = BMGroupedPath(size, pos, isSend); // 路径走缓存

    // 自加背景层填色（不依赖容器底色），插到最底层
    CAShapeLayer *bgLayer = objc_getAssociatedObject(container, &kBMBgLayerKey);
    if (!bgLayer || bgLayer.superlayer != container.layer) {
        bgLayer = [CAShapeLayer layer];
        bgLayer.name = @"BMGroupedBg";
        [container.layer insertSublayer:bgLayer atIndex:0];
        objc_setAssociatedObject(container, &kBMBgLayerKey, bgLayer,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!(bgLayer.frame.origin.x==container.bounds.origin.x && bgLayer.frame.origin.y==container.bounds.origin.y && bgLayer.frame.size.width==container.bounds.size.width && bgLayer.frame.size.height==container.bounds.size.height)) {
        bgLayer.frame = container.bounds;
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
    if (!(mask.frame.origin.x==container.bounds.origin.x && mask.frame.origin.y==container.bounds.origin.y && mask.frame.size.width==container.bounds.size.width && mask.frame.size.height==container.bounds.size.height)) {
        mask.frame = container.bounds;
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

#pragma mark - 改色设置（「我/设置」页顶部按钮行）

@interface BMSettingsHelper : NSObject <UIColorPickerViewControllerDelegate>
@property (nonatomic, copy) NSString *pickerKey;      // 色盘正在改的 key
@property (nonatomic, copy) void (^pickerThen)(void); // 色盘改色后刷新回调
@property (nonatomic) NSTimeInterval lastPickerRefresh;
@property (nonatomic) BOOL pickerRefreshPending;
+ (instancetype)shared;
- (void)showSettingsMenu;
- (void)settingsButtonTapped:(id)sender;
- (void)pickColorForKey:(NSString *)key
                  title:(NSString *)title
                   then:(void (^)(void))then;
- (void)refreshVisibleBubbles;
- (UIViewController *)topViewController;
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

// key 对应默认色（色盘初始色：有自定义用自定义，没有用默认）
- (UIColor *)defaultColorForKey:(NSString *)key {
    BOOL isSend = [key containsString:@"Send"];
    BOOL isDark = [key containsString:@"night"];
    return BMDefaultColor(isSend, isDark);
}

// 色盘改色：实时保存；刷新节流（拖动时回调很密，至多约 5 次/秒遍历刷新，防发热）
- (void)pickerSaveColor:(UIColor *)color {
    if (!self.pickerKey || !color) return;
    BMSetCustomColor(self.pickerKey, color);
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastPickerRefresh >= 0.2) {
        self.lastPickerRefresh = now;
        if (self.pickerThen) self.pickerThen();
    } else if (!self.pickerRefreshPending) {
        self.pickerRefreshPending = YES;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            weakSelf.pickerRefreshPending = NO;
            weakSelf.lastPickerRefresh = [NSDate timeIntervalSinceReferenceDate];
            if (weakSelf.pickerThen) weakSelf.pickerThen();
        });
    }
}

- (void)colorPickerViewControllerDidSelectColor:(UIColorPickerViewController *)viewController {
    [self pickerSaveColor:viewController.selectedColor];
}

// 关闭色盘也保存最终色并刷新一次
- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)viewController {
    [self pickerSaveColor:viewController.selectedColor];
    BMLog([NSString stringWithFormat:@"color set: %@ = picker %@", self.pickerKey, viewController.selectedColor]);
    if (self.pickerThen) self.pickerThen();
    self.pickerKey = nil;
    self.pickerThen = nil;
}

- (void)showColorPickerForKey:(NSString *)key then:(void (^)(void))then {
    if (@available(iOS 14.0, *)) {
        self.pickerKey = key;
        self.pickerThen = then;
        UIColorPickerViewController *picker = [[UIColorPickerViewController alloc] init];
        picker.delegate = self;
        picker.supportsAlpha = NO; // 气泡不透明
        picker.selectedColor = BMCustomColor(key) ?: [self defaultColorForKey:key];
        dispatch_async(dispatch_get_main_queue(), ^{
            [[self topViewController] presentViewController:picker animated:YES completion:nil];
        });
    }
}

// 二级菜单：预设色 + 色盘自定义，选完存对应 key 并回调；恢复默认清 key
- (void)pickColorForKey:(NSString *)key
                  title:(NSString *)title
                   then:(void (^)(void))then {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:title
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray *presets = @[
        @{@"title": @"黑",     @"color": [UIColor colorWithWhite:0.07 alpha:1]},
        @{@"title": @"白",     @"color": [UIColor colorWithWhite:0.96 alpha:1]},
        @{@"title": @"微信绿", @"color": [UIColor colorWithRed:0.58 green:0.93 blue:0.41 alpha:1]},
        @{@"title": @"蓝",     @"color": [UIColor colorWithRed:0.17 green:0.50 blue:1.00 alpha:1]},
        @{@"title": @"粉",     @"color": [UIColor colorWithRed:1.00 green:0.56 blue:0.67 alpha:1]},
        @{@"title": @"灰",     @"color": [UIColor colorWithWhite:0.50 alpha:1]},
    ];
    for (NSDictionary *preset in presets) {
        [alert addAction:[UIAlertAction actionWithTitle:preset[@"title"]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            BMSetCustomColor(key, preset[@"color"]);
            BMLog([NSString stringWithFormat:@"color set: %@ = %@", key, preset[@"title"]]);
            if (then) then();
        }]];
    }
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"色盘自定义"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf showColorPickerForKey:key then:then];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        BMSetCustomColor(key, nil);
        BMLog([NSString stringWithFormat:@"color set: %@ = default", key]);
        if (then) then();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    UIViewController *top = [self topViewController];
    alert.popoverPresentationController.sourceView = top.view;
    // 一级菜单 dismiss 动画未完时 present 会失败，延一小步到下一 runloop
    dispatch_async(dispatch_get_main_queue(), ^{
        [[self topViewController] presentViewController:alert animated:YES completion:nil];
    });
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
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"气泡颜色"
                                            message:@"选要改的一项"
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray *items = @[
        @{@"title": @"白天发送", @"key": @"BM_daySendColor"},
        @{@"title": @"白天接收", @"key": @"BM_dayRecvColor"},
        @{@"title": @"夜晚发送", @"key": @"BM_nightSendColor"},
        @{@"title": @"夜晚接收", @"key": @"BM_nightRecvColor"},
    ];
    __weak typeof(self) weakSelf = self;
    for (NSDictionary *item in items) {
        [alert addAction:[UIAlertAction actionWithTitle:item[@"title"]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [weakSelf pickColorForKey:item[@"key"]
                                title:[item[@"title"] stringByAppendingString:@"颜色"]
                                 then:^{ [weakSelf refreshVisibleBubbles]; }];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"全部恢复默认"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        for (NSDictionary *item in items) BMSetCustomColor(item[@"key"], nil);
        [weakSelf refreshVisibleBubbles];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    alert.popoverPresentationController.sourceView = [self topViewController].view;
    [[self topViewController] presentViewController:alert animated:YES completion:nil];
}

- (void)settingsButtonTapped:(id)sender {
    [self showSettingsMenu];
}
@end

#pragma mark - Hook


#pragma mark - v0.9 行高缩小（连发组内非组首减 6pt）

// 判断某行是否为文本消息且非组首（与上一条同组）：复用邻居/头像逻辑。
// cell 不可见/识别不了/拿不准一律返回 NO（不减行高，宁可不合并也不错位）。
// 只用 cellForRowAtIndexPath 取已可见 cell，不创建 cell，避免在 heightForRow 里递归。
static BOOL BMRowIsNonGroupHead(UITableView *table, NSIndexPath *indexPath) {
    if (!table || !indexPath || indexPath.row <= 0) return NO;
    if (!BMTextCellClass) return NO;
    UITableViewCell *cell = [table cellForRowAtIndexPath:indexPath];
    if (!cell) return NO;
    UIView *cellView = nil;
    for (UIView *sub in cell.contentView.subviews) {
        if ([sub isKindOfClass:BMTextCellClass]) { cellView = sub; break; }
    }
    if (!cellView) return NO;                 // 非文本消息不动
    if (BMHasNameLabel(cellView)) return NO;  // 群聊昵称行 = 组首
    UIView *container = BMBubbleContainer(cellView);
    if (!container) return NO;
    BOOL isSend = BMIsSendContainer(container, cellView);
    BOOL isTime, nSend, nAvatar;
    NSIndexPath *prev = [NSIndexPath indexPathForRow:indexPath.row - 1
                                           inSection:indexPath.section];
    if (!BMNeighborInfo(table, prev, &isTime, &nSend, &nAvatar)) return NO;
    // 上一条同侧、非时间分隔、且无头像（有头像=上一组最后一条）=> 本条非组首
    return !isTime && (nSend == isSend) && !nAvatar;
}

static CGFloat (*orig_heightForRow)(id, SEL, UITableView *, NSIndexPath *) = NULL;
static BOOL BMInHeightForRow = NO;
static CGFloat BM_heightForRow(id self, SEL _cmd, UITableView *table, NSIndexPath *indexPath) {
    CGFloat h = orig_heightForRow(self, _cmd, table, indexPath);
    if (BMInHeightForRow) return h; // 防重入
    BMInHeightForRow = YES;
    BOOL reduce = BMRowIsNonGroupHead(table, indexPath);
    BMInHeightForRow = NO;
    if (reduce && h > kBMGroupGapReduce + 20) h -= kBMGroupGapReduce;
    return h;
}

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

__attribute__((constructor))
static void BMInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        BMLog(@"=== BubbleMerge v0.9 loaded ===");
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
        // v0.9 行高 hook：BaseMsgContentViewController 的 heightForRow。
        // 拿不到类/原实现就不 hook 并记日志（只剩气泡上移，仍有效果）。
        Class msgCls = NSClassFromString(@"BaseMsgContentViewController");
        SEL heightSel = @selector(tableView:heightForRowAtIndexPath:);
        IMP origHeight = NULL;
        BOOL heightOK = NO;
        if (msgCls && class_getInstanceMethod(msgCls, heightSel)) {
            heightOK = BMSwizzleOnClass(msgCls, heightSel,
                                        (IMP)BM_heightForRow, &origHeight);
            if (heightOK && origHeight) {
                orig_heightForRow = (CGFloat (*)(id, SEL, UITableView *, NSIndexPath *))origHeight;
            } else {
                heightOK = NO;
            }
        }
        BMLog([NSString stringWithFormat:@"heightForRow hook: %@ (class=%@)",
               heightOK ? @"OK" : @"FAILED/SKIPPED",
               msgCls ? NSStringFromClass(msgCls) : @"NOT FOUND"]);
        // 类不存在就什么都不做，绝不崩
    });
}
