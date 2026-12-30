// BubbleMergeProbe.m
// 气泡改色插件 — v2.1（只改颜色，不改形状、不合并）
// 目标：微信 8.0.81 / LCSign 注入 / arm64 dylib
//
// 做法：直接对气泡图染色。拿到 YYAsyncImageView 的 image 后，
// 生成纯色版（保留 alpha 通道形状含尾巴，RGB 全换目标色），
// 保留原图 capInsets/resizingMode，再设回 imageView。
// 这样原生气泡图和锤子助手等 PNG 替换气泡图（ChatRoom_Bubble_Text_…）
// 都能改色，不再盖纯色层/mask（v2.0 盖层在图片气泡下实测没用）。
// image 取不到时退而取 layer.contents 的图染色设回 contents；
// 两者都取不到就原样不动，下次 layout 再试。
// 文字色按底色亮度自动黑/白。
// 不做分组、不做圆角 mask、不改行高、不动间距。
//
// 改色设置：「我/设置」页顶部「气泡颜色」按钮（不要三指），
// 自绘调色页：发送/接收 + 亮/深四项一页切换，Hex/饱和度板/色相条/
// RGBA 滑杆/预设/底部气泡预览，确认才保存、取消不保存，
// 四项独立存 NSUserDefaults，保存后立即刷新。
//
// 轻量化：无轮询无定时器，只在 cell layout 时检查气泡图是否已染色
// （已是目标色不重设；染色结果按原图+颜色缓存，上限 32 张）；
// 诊断日志只写启动几行。
// 不崩：微信类动态查找，找不到跳过；识别不了的容器原样不动。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - 常量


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


// 发送/接收：容器中心在 cell 中线哪边
static BOOL BMIsSendContainer(UIView *container, UIView *cellView) {
    return ((container.frame).origin.x + (container.frame).size.width * 0.5) > cellView.bounds.size.width / 2.0;
}

#pragma mark - 应用气泡颜色（直接染色气泡图，只换色不改形）

static char kBMStateKey;
static char kBMOriginalImageKey; // bgView 上记录的原图（染色前）
static char kBMTintedImageKey;   // bgView 上记录的染色图（已设回的那张）
static char kBMTintColorKey;     // 上次染色用的颜色标识（RGBA 字符串）

// 取气泡背景图：YYAsyncImageView 是 UIImageView 子类时有 image 属性。
// 【未验证】8.0.81 该类是否暴露 image、异步加载完成时机；取不到时
// 再退到 layer.contents（YYAsync 也可能直接设 contents 显示），
// 两者都取不到就本轮不动，下次 layout 再试，绝不隐藏原图。
static UIImage *BMBubbleImage(UIView *bgView) {
    if ([bgView isKindOfClass:[UIImageView class]]) {
        return ((UIImageView *)bgView).image;
    }
    if ([bgView respondsToSelector:@selector(image)]) {
        id img = ((id (*)(id, SEL))objc_msgSend)(bgView, @selector(image));
        if ([img isKindOfClass:[UIImage class]]) return img;
    }
    return nil;
}

static BOOL BMSetBubbleImage(UIView *bgView, UIImage *image) {
    if ([bgView isKindOfClass:[UIImageView class]]) {
        ((UIImageView *)bgView).image = image;
        return YES;
    }
    if ([bgView respondsToSelector:@selector(setImage:)]) {
        ((void (*)(id, SEL, UIImage *))objc_msgSend)(bgView, @selector(setImage:), image);
        return YES;
    }
    return NO;
}

// 颜色标识：RGBA 四分量（取不到 RGB 时退白度），用作缓存键/状态比较
static NSString *BMColorID(UIColor *color, CGFloat *outR, CGFloat *outG,
                           CGFloat *outB, CGFloat *outA) {
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat w = 0;
        [color getWhite:&w alpha:&a];
        r = g = b = w;
    }
    if (outR) *outR = r;
    if (outG) *outG = g;
    if (outB) *outB = b;
    if (outA) *outA = a;
    return [NSString stringWithFormat:@"%.4f,%.4f,%.4f,%.4f", r, g, b, a];
}

// 染色缓存：原图指针+尺寸+scale+capInsets+颜色 -> 染色图，上限 32 张 FIFO 淘汰。
// 缓存条目同时保留原图引用，防止原图释放后指针被新图复用导致串图。
static NSMutableDictionary<NSString *, NSDictionary *> *BMTintCache;
static NSMutableArray<NSString *> *BMTintCacheOrder;
static const NSUInteger kBMTintCacheLimit = 32;

static UIImage *BMTintedImage(UIImage *original, UIColor *color) {
    if (!original || !original.CGImage) return nil;
    NSString *colorID = BMColorID(color, NULL, NULL, NULL, NULL);
    UIEdgeInsets cap = original.capInsets;
    NSString *key = [NSString stringWithFormat:@"%p|%.1fx%.1f|%.2f|%.1f,%.1f,%.1f,%.1f|%ld|%@",
                     original, original.size.width, original.size.height,
                     original.scale, cap.top, cap.left, cap.bottom, cap.right,
                     (long)original.resizingMode, colorID];
    if (!BMTintCache) {
        BMTintCache = [NSMutableDictionary dictionary];
        BMTintCacheOrder = [NSMutableArray array];
    }
    NSDictionary *hit = BMTintCache[key];
    if (hit) return hit[@"tinted"];

    // 生成纯色版：先画原图，再用 SourceIn 填充目标色——
    // alpha 通道（形状/尾巴/半透明边缘）原样保留，RGB 全换目标色，
    // 目标色 alpha 与原图 alpha 相乘（调色页透明度生效）。
    // 只用 UIKit 的 UIGraphics/UIRectFill，不碰 CoreGraphics 链接雷符号。
    CGSize size = original.size;
    if (size.width < 1 || size.height < 1) return nil;
    UIGraphicsBeginImageContextWithOptions(size, NO, original.scale);
    CGRect rect = CGRectMake(0, 0, size.width, size.height);
    [original drawInRect:rect];
    [color setFill];
    UIRectFillUsingBlendMode(rect, kCGBlendModeSourceIn);
    UIImage *tinted = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (!tinted) return nil;
    // 九宫格拉伸参数与原图一致，角/尾巴不被拉变形
    if (cap.top > 0 || cap.left > 0 || cap.bottom > 0 || cap.right > 0) {
        tinted = [tinted resizableImageWithCapInsets:cap
                                        resizingMode:original.resizingMode];
    }
    tinted = [tinted imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];

    BMTintCache[key] = @{@"tinted": tinted, @"original": original};
    [BMTintCacheOrder addObject:key];
    while (BMTintCacheOrder.count > kBMTintCacheLimit) {
        NSString *oldest = BMTintCacheOrder.firstObject;
        [BMTintCacheOrder removeObjectAtIndex:0];
        [BMTintCache removeObjectForKey:oldest];
    }
    return tinted;
}

static void BMApplyToCellViewInner(UIView *cellView) {
    UIView *container = BMBubbleContainer(cellView);
    if (!container) return;
    BOOL isSend = BMIsSendContainer(container, cellView);
    if (container.bounds.size.width < 1 || container.bounds.size.height < 1) return;

    UIView *bgView = nil;
    for (UIView *inner in container.subviews) {
        if (BMClassNameIs(inner, @"YYAsyncImageView")) { bgView = inner; break; }
    }
    if (!bgView) return;

    UIColor *bg = BMColorFor(isSend, container.traitCollection);
    UIColor *resolvedBg = [bg resolvedColorWithTraitCollection:container.traitCollection];
    NSString *colorID = BMColorID(resolvedBg, NULL, NULL, NULL, NULL);

    // 清掉旧版残留：v1.x 分组圆角 mask/背景层、v2.0 纯色盖层；
    // v2.0 曾隐藏原图，清掉盖层时一并恢复显示。
    if ([container.layer.mask.name isEqualToString:@"BMGroupedMask"]) {
        container.layer.mask = nil;
    }
    for (CALayer *sub in [container.layer.sublayers copy]) {
        if ([sub.name isEqualToString:@"BMGroupedBg"] ||
            [sub.name isEqualToString:@"BMColorLayer"]) {
            [sub removeFromSuperlayer];
            if (bgView.hidden) bgView.hidden = NO;
        }
    }

    // 当前显示的图：优先 image 属性；取不到退 layer.contents。
    UIImage *current = BMBubbleImage(bgView);
    BOOL viaContents = NO;
    if (!current && bgView.layer.contents) {
        // contents 可能是 CGImage；用 contentsScale 还原逻辑尺寸，
        // contentsCenter（九宫格）不改，染色图同像素尺寸设回即可。
        CGFloat scale = bgView.layer.contentsScale > 0 ? bgView.layer.contentsScale : 1;
        current = [UIImage imageWithCGImage:(CGImageRef)bgView.layer.contents
                                      scale:scale
                                orientation:UIImageOrientationUp];
        viaContents = current != nil;
    }
    if (!current || !current.CGImage) {
        // 图还没加载好（异步），原样不动等下次 layout；只记一行诊断
        static dispatch_once_t onceNoImage;
        dispatch_once(&onceNoImage, ^{
            BMLog([NSString stringWithFormat:
                   @"no bubble image yet: bgView=%@ layer.contents=%@",
                   NSStringFromClass([bgView class]),
                   bgView.layer.contents ? @"present" : @"nil"]);
        });
        return;
    }

    UIImage *knownTinted = objc_getAssociatedObject(bgView, &kBMTintedImageKey);
    NSString *knownColorID = objc_getAssociatedObject(bgView, &kBMTintColorKey);
    BOOL currentIsTinted = (current == knownTinted) ||
        (viaContents && knownTinted &&
         (id)current.CGImage == (id)knownTinted.CGImage);
    if (currentIsTinted && [knownColorID isEqualToString:colorID]) {
        // 已是目标色，不重设（文字色状态在下面单独判）
    } else {
        // 当前图不是我们染的那张 = 原图（新消息/复用/HL 高亮图/主题换图），
        // 以它为原图重新染色；当前图是我们染的但颜色变了，用记录的原图重染。
        UIImage *original = currentIsTinted
            ? objc_getAssociatedObject(bgView, &kBMOriginalImageKey)
            : current;
        if (!original) original = current;
        UIImage *tinted = BMTintedImage(original, resolvedBg);
        if (!tinted) return;
        BOOL didSet = viaContents ? NO : BMSetBubbleImage(bgView, tinted);
        if (!didSet) {
            // image 设不进去（非 UIImageView 且无 setImage:）或走 contents 路径：
            // 直接换 layer.contents，contentsScale/contentsCenter 保持原样。
            bgView.layer.contents = (id)tinted.CGImage;
            if (bgView.layer.contentsScale <= 0) {
                bgView.layer.contentsScale = tinted.scale;
            }
            viaContents = YES;
        }
        objc_setAssociatedObject(bgView, &kBMOriginalImageKey, original,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(bgView, &kBMTintedImageKey, tinted,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(bgView, &kBMTintColorKey, colorID,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        static dispatch_once_t onceApply;
        dispatch_once(&onceApply, ^{
            BMLog([NSString stringWithFormat:
                   @"first tint: container frame=%@ isSend=%d color=%@ image=%@ capInsets=%@ via=%@",
                   NSStringFromCGRect(container.frame), isSend, resolvedBg,
                   NSStringFromCGSize(original.size),
                   NSStringFromUIEdgeInsets(original.capInsets),
                   viaContents ? @"layer.contents" : @"image"]);
        });
    }

    // 文字颜色：状态没变跳过（方向+颜色版本+深浅模式）
    NSString *state = [NSString stringWithFormat:@"%d-%ld-%ld", isSend,
                       (long)BMColorVersion,
                       (long)container.traitCollection.userInterfaceStyle];
    if (![objc_getAssociatedObject(container, &kBMStateKey) isEqualToString:state]) {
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
}

// 防重入：设回染色图可能触发 layout，嵌套进来直接放行（主线程调用）
static void BMApplyToCellView(UIView *cellView) {
    static BOOL applying = NO;
    if (applying) return;
    applying = YES;
    BMApplyToCellViewInner(cellView);
    applying = NO;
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

// 预览用：当前亮/暗模式下某侧草稿色（没改过则已存/默认）；
// 正在编辑的那侧直接用当前 HSB，保证拖动时实时变
- (UIColor *)previewColorForSend:(BOOL)isSend {
    if (isSend == _isSend) return [self currentColor];
    NSString *key = BMColorKey(isSend, _isDark);
    return _draft[key] ?: BMCustomColor(key) ?: BMDefaultColor(isSend, _isDark);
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

    // 底部气泡预览：接收左侧 2 条 + 发送右侧 2 条（只预览颜色，不做合并形状）
    _previewBox = [[UIView alloc] init];
    _previewBox.layer.cornerRadius = 14;
    _previewBox.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_previewBox];
    NSArray *texts = @[@"对方气泡预览", @"对方第二条", @"我的气泡预览", @"我的第二条"];
    for (NSInteger i = 0; i < 4; i++) {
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
        [_previewBox.heightAnchor constraintEqualToConstant:248],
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
    for (NSInteger i = 0; i < 4; i++) {
        BOOL isSend = i >= 2; // 前 2 条接收左侧，后 2 条发送右侧
        UIColor *color = [self previewColorForSend:isSend];
        UIView *bubble = _previewBubbles[i];
        UILabel *label = _previewLabels[i];
        CGSize textSize = [label sizeThatFits:CGSizeMake(boxW - 80, 100)];
        CGFloat w = textSize.width + 28, h = textSize.height + 28;
        CGFloat x = isSend ? (boxW - 14 - w) : 14;
        bubble.frame = CGRectMake(x, y, w, h);
        CAShapeLayer *layer = _previewLayers[i];
        layer.frame = bubble.bounds;
        layer.path = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, w, h)
                                                cornerRadius:MIN(18, h / 2.0)].CGPath;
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
        BMLog(@"=== BubbleMerge v2.1 loaded ===");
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

        // 类不存在就什么都不做，绝不崩
    });
}
