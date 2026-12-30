// BubbleMergeProbe.m
// 消息合并分组圆角气泡插件 — 第一版探针
// 目标：微信 8.0.81 / LCSign 注入 / arm64 dylib
// 原则：所有微信类用 NSClassFromString 动态查找，找不到就跳过，绝不崩；
//       不改任何 UI，只打日志到沙盒 Documents/BubbleMergeProbe.log
// 注意：下方候选类名来自旧版本公开资料，8.0.81 是否存在【未验证】，探针就是为验证。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#pragma mark - 日志

static NSString *BMLogPath(void) {
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return [dirs.firstObject stringByAppendingPathComponent:@"BubbleMergeProbe.log"];
}

static void BMLog(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:BMLogPath()];
    if (!fh) {
        [line writeToFile:BMLogPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [fh seekToEndOfFile];
    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

#pragma mark - 设置（预留：气泡颜色自定义）
// 默认发送黑、接收白；存 NSUserDefaults。设置入口第二版再接，本版仅预留读写。

static UIColor *BMColorForKey(NSString *key, UIColor *fallback) {
    NSData *data = [[NSUserDefaults standardUserDefaults] dataForKey:key];
    if (data) {
        UIColor *c = [NSKeyedUnarchiver unarchivedObjectOfClass:[UIColor class] fromData:data error:nil];
        if (c) return c;
    }
    return fallback;
}
static UIColor *BMSendColor(void)   { return BMColorForKey(@"BM_sendColor",   [UIColor colorWithWhite:0.07 alpha:1]); }
static UIColor *BMRecvColor(void)   { return BMColorForKey(@"BM_recvColor",   [UIColor colorWithWhite:0.96 alpha:1]); }
static void BMSetColor(NSString *key, UIColor *color) {
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:color requiringSecureCoding:NO error:nil];
    [[NSUserDefaults standardUserDefaults] setObject:data forKey:key];
}

#pragma mark - 分组圆角（预留骨架，第二版启用）
// position: 0=单条 1=第一条 2=中间 3=最后一条；isSend=发送方（头像在右）
// Muse 形状：三个角大圆角(20pt)，靠头像侧相邻角小圆角(6pt)
typedef NS_ENUM(NSInteger, BMGroupPosition) {
    BMGroupSingle = 0, BMGroupFirst = 1, BMGroupMiddle = 2, BMGroupLast = 3
};

static void BMApplyGroupedCorners(UIView *bubbleView, BMGroupPosition pos, BOOL isSend) {
    // 【未验证骨架】第二版在确认气泡视图后启用；本版不调用。
    CGFloat big = 20.0, small = 6.0;
    CGFloat tl = big, tr = big, br = big, bl = big;
    if (isSend) { // 头像在右：右上/右下按分组收小
        if (pos == BMGroupFirst || pos == BMGroupMiddle) br = small;
        if (pos == BMGroupMiddle || pos == BMGroupLast)  tr = small;
        if (pos == BMGroupSingle) br = small;
    } else {      // 头像在左：左上/左下按分组收小
        if (pos == BMGroupFirst || pos == BMGroupMiddle) bl = small;
        if (pos == BMGroupMiddle || pos == BMGroupLast)  tl = small;
        if (pos == BMGroupSingle) bl = small;
    }
    CGRect r = bubbleView.bounds;
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(r.origin.x + tl, r.origin.y)];
    [path addLineToPoint:CGPointMake(CGRectGetMaxX(r) - tr, r.origin.y)];
    [path addArcWithCenter:CGPointMake(CGRectGetMaxX(r) - tr, r.origin.y + tr) radius:tr startAngle:-M_PI_2 endAngle:0 clockwise:YES];
    [path addLineToPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r) - br)];
    [path addArcWithCenter:CGPointMake(CGRectGetMaxX(r) - br, CGRectGetMaxY(r) - br) radius:br startAngle:0 endAngle:M_PI_2 clockwise:YES];
    [path addLineToPoint:CGPointMake(r.origin.x + bl, CGRectGetMaxY(r))];
    [path addArcWithCenter:CGPointMake(r.origin.x + bl, CGRectGetMaxY(r) - bl) radius:bl startAngle:M_PI_2 endAngle:M_PI clockwise:YES];
    [path addLineToPoint:CGPointMake(r.origin.x, r.origin.y + tl)];
    [path addArcWithCenter:CGPointMake(r.origin.x + tl, r.origin.y + tl) radius:tl startAngle:M_PI endAngle:M_PI*1.5 clockwise:YES];
    [path closePath];
    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.path = path.CGPath;
    bubbleView.layer.mask = mask;
    // 改色预留：气泡为 UIImageView 时用 tint/overlay，第二版按探针结果定
    (void)BMSendColor; (void)BMRecvColor; (void)BMSetColor;
}

#pragma mark - 探针：类名存在性

static void BMProbeClasses(void) {
    // 候选类名：旧资料出处，8.0.81【未验证】
    NSArray *candidates = @[
        @"BaseMsgContentViewController", @"MMTableView", @"ChatTableViewCell",
        @"TextMessageCellView", @"TextMessageViewModel", @"CommonMessageViewModel",
        @"BaseMessageViewModel", @"CMessageWrap", @"CMessageMgr",
        @"CommonMessageCellView" // 公开资料查不到，一并探
    ];
    for (NSString *name in candidates) {
        Class cls = NSClassFromString(name);
        BMLog(@"[class] %@ -> %@", name, cls ? NSStringFromClass(cls) : @"NOT FOUND");
        if (cls) {
            // 记录父类链，帮助判断结构
            NSMutableArray *chain = [NSMutableArray array];
            for (Class c = cls; c; c = class_getSuperclass(c)) [chain addObject:NSStringFromClass(c)];
            BMLog(@"[class] %@ chain: %@", name, [chain componentsJoinedByString:@" < "]);
        }
    }
}

#pragma mark - 探针：视图层级（hook UIViewController viewDidAppear，过滤聊天页）

static void BMDescribeView(UIView *view, NSInteger depth, NSMutableString *out) {
    if (depth > 6) return;
    NSMutableString *indent = [NSMutableString string];
    for (NSInteger i = 0; i < depth; i++) [indent appendString:@"  "];
    [out appendFormat:@"%@%@ frame=%@\n", indent, NSStringFromClass([view class]),
        NSStringFromCGRect(view.frame)];
    for (UIView *sub in view.subviews) BMDescribeView(sub, depth + 1, out);
}

static IMP orig_viewDidAppear = NULL;
static void BM_viewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) ((void (*)(id, SEL, BOOL))orig_viewDidAppear)(self, _cmd, animated);
    NSString *clsName = NSStringFromClass([self class]);
    // 只记录名字像聊天页的 VC，避免日志爆炸
    if ([clsName containsString:@"Msg"] || [clsName containsString:@"Chat"]) {
        BMLog(@"[vc] viewDidAppear: %@", clsName);
        NSMutableString *tree = [NSMutableString stringWithString:@"[tree]\n"];
        BMDescribeView(self.view, 0, tree);
        BMLog(@"%@", tree);
    }
}

#pragma mark - 入口

__attribute__((constructor))
static void BMInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        BMLog(@"=== BubbleMergeProbe loaded ===");
        BMProbeClasses();
        // hook viewDidAppear（系统类，确定存在）
        Method m = class_getInstanceMethod([UIViewController class], @selector(viewDidAppear:));
        if (m) {
            orig_viewDidAppear = method_getImplementation(m);
            method_setImplementation(m, (IMP)BM_viewDidAppear);
            BMLog(@"[hook] UIViewController viewDidAppear: OK");
        } else {
            BMLog(@"[hook] viewDidAppear: method NOT FOUND");
        }
        BMLog(@"=== probe ready, open a chat ===");
    });
}
