// BubbleMergeProbe.m
// 消息合并分组圆角气泡插件 — 正式版 v0.4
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
//     （大 20pt / 小 6pt），不依赖容器 backgroundColor（可能被微信/主题盒子清掉）。
//   - 分组判断：同侧邻居 + 头像信号（有头像=一组最后一 条）+ 时间 cell 断开。
//   - 改色设置：聊天页三指长按弹出选色（发送/接收分别选），存 NSUserDefaults。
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

static const CGFloat kBMBigRadius   = 20.0;
static const CGFloat kBMSmallRadius = 6.0;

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

// 默认：发送黑 / 接收白（深色模式接收深灰，避免刺眼）
static UIColor *BMSendColor(void) {
    return BMCustomColor(@"BM_sendColor") ?: [UIColor colorWithWhite:0.07 alpha:1];
}
static UIColor *BMRecvColor(void) {
    UIColor *custom = BMCustomColor(@"BM_recvColor");
    if (custom) return custom;
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
        return trait.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:0.16 alpha:1]
            : [UIColor colorWithWhite:0.96 alpha:1];
    }];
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
        if (pos == BMGroupSingle || pos == BMGroupFirst || pos == BMGroupMiddle) br = small;
        if (pos == BMGroupMiddle || pos == BMGroupLast) tr = small;
    } else {      // 头像在左
        if (pos == BMGroupSingle || pos == BMGroupFirst || pos == BMGroupMiddle) bl = small;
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
    UIColor *bg = isSend ? BMSendColor() : BMRecvColor();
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

#pragma mark - 改色设置（三指长按聊天页）

@interface BMSettingsHelper : NSObject
+ (instancetype)shared;
- (void)handleGesture:(UIGestureRecognizer *)gesture;
@end

@implementation BMSettingsHelper
+ (instancetype)shared {
    static BMSettingsHelper *helper;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ helper = [BMSettingsHelper new]; });
    return helper;
}

- (UIViewController *)topViewController {
    UIWindow *window = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow) { window = w; break; }
    }
    UIViewController *vc = window.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

- (NSArray<NSDictionary *> *)presets {
    return @[
        @{@"name": @"黑色",   @"color": [UIColor colorWithWhite:0.07 alpha:1]},
        @{@"name": @"白色",   @"color": [UIColor colorWithWhite:0.96 alpha:1]},
        @{@"name": @"微信绿", @"color": [UIColor colorWithRed:0.58 green:0.93 blue:0.41 alpha:1]},
        @{@"name": @"蓝色",   @"color": [UIColor colorWithRed:0.20 green:0.55 blue:1.00 alpha:1]},
        @{@"name": @"粉色",   @"color": [UIColor colorWithRed:1.00 green:0.60 blue:0.75 alpha:1]},
        @{@"name": @"灰色",   @"color": [UIColor colorWithWhite:0.55 alpha:1]},
    ];
}

- (void)refreshVisibleBubbles {
    BMColorVersion++;
    BMLog([NSString stringWithFormat:@"color changed: send=%@ recv=%@",
           BMSendColor(), BMRecvColor()]);
    Class textCls = BMTextCellClass;
    if (!textCls) return;
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        [self refreshInView:window textClass:textCls depth:0];
    }
}

- (void)refreshInView:(UIView *)view textClass:(Class)textCls depth:(NSInteger)depth {
    if (depth > 8) return;
    if ([view isKindOfClass:textCls]) BMApplyToCellView(view);
    for (UIView *sub in view.subviews) {
        [self refreshInView:sub textClass:textCls depth:depth + 1];
    }
}

- (void)pickColorForKey:(NSString *)key title:(NSString *)title
                   then:(void (^)(void))then {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:title
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSDictionary *preset in [self presets]) {
        [alert addAction:[UIAlertAction actionWithTitle:preset[@"name"]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            BMSetCustomColor(key, preset[@"color"]);
            if (then) then();
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        BMSetCustomColor(key, nil);
        if (then) then();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    // iPad 适配，避免崩
    alert.popoverPresentationController.sourceView = [self topViewController].view;
    [[self topViewController] presentViewController:alert animated:YES completion:nil];
}

- (void)handleGesture:(UIGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    __weak typeof(self) weakSelf = self;
    [self pickColorForKey:@"BM_sendColor" title:@"发送气泡颜色" then:^{
        [weakSelf pickColorForKey:@"BM_recvColor" title:@"接收气泡颜色" then:^{
            [weakSelf refreshVisibleBubbles];
        }];
    }];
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
static char kBMGestureKey;
static void BM_viewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) {
        ((void (*)(id, SEL, BOOL))orig_viewDidAppear)(self, _cmd, animated);
    }
    // viewDidAppear 时 view 已就绪再加手势，只加一次
    if (objc_getAssociatedObject(self, &kBMGestureKey)) return;
    objc_setAssociatedObject(self, &kBMGestureKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UILongPressGestureRecognizer *gesture =
        [[UILongPressGestureRecognizer alloc] initWithTarget:[BMSettingsHelper shared]
                                                      action:@selector(handleGesture:)];
    gesture.numberOfTouchesRequired = 3;
    gesture.minimumPressDuration = 0.8;
    gesture.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:gesture];
    BMLog([NSString stringWithFormat:@"three-finger gesture added: %@",
           [self.view.gestureRecognizers containsObject:gesture] ? @"OK" : @"FAILED"]);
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
        BMLog(@"=== BubbleMerge v0.4 loaded ===");
        BMTextCellClass = NSClassFromString(@"TextMessageCellView");
        BMLog([NSString stringWithFormat:@"TextMessageCellView: %@",
               BMTextCellClass ? @"found" : @"NOT FOUND"]);
        BOOL layoutOK = BMSwizzleOnClass(BMTextCellClass, @selector(layoutSubviews),
                                         (IMP)BM_layoutSubviews, &orig_layoutSubviews);
        BMLog([NSString stringWithFormat:@"layoutSubviews hook: %@",
               layoutOK ? @"OK" : @"FAILED"]);

        Class chatCls = NSClassFromString(@"BaseMsgContentViewController");
        BMLog([NSString stringWithFormat:@"BaseMsgContentViewController: %@",
               chatCls ? @"found" : @"NOT FOUND"]);
        BOOL loadOK = BMSwizzleOnClass(chatCls, @selector(viewDidAppear:),
                                       (IMP)BM_viewDidAppear, &orig_viewDidAppear);
        BMLog([NSString stringWithFormat:@"viewDidAppear hook: %@",
               loadOK ? @"OK" : @"FAILED"]);
        // 类不存在就什么都不做，绝不崩
    });
}
