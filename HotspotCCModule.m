// HotspotCCModule.m
// iOS 16.2 Roothide 控制中心独立「个人热点」磁贴模块 (依赖 CCSupport)
// 功能：
//   1. 下拉控制中心直接单击开关个人热点（复刻原生绿色高亮与实时状态同步）
//   2. 长按磁贴触发触觉反馈并直达「设置 → 个人热点」页面，且防止松手误开关

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - Private Framework Declarations

@interface CCUIContentModuleContext : NSObject
- (void)openURL:(NSURL *)url completionHandler:(void (^)(BOOL success))completion;
- (void)dismissControlCenter;
@end

@interface CCUIToggleModule : NSObject
@property (nonatomic, strong) CCUIContentModuleContext *contentModuleContext;
@property (nonatomic, assign, getter=isSelected) BOOL selected;
@property (nonatomic, readonly, copy) UIImage *iconGlyph;
@property (nonatomic, readonly, copy) UIImage *selectedIconGlyph;
@property (nonatomic, readonly, copy) UIColor *selectedColor;
- (UIViewController *)contentViewController;
- (UIViewController *)contentViewControllerForContext:(CCUIContentModuleContext *)context;
- (void)refreshState;
@end

@interface LSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (BOOL)openSensitiveURL:(NSURL *)url withOptions:(NSDictionary *)options;
@end

@interface SBControlCenterController : NSObject
+ (instancetype)sharedInstanceIfExists;
- (void)dismissAnimated:(BOOL)animated;
@end

@interface HotspotCCModule : CCUIToggleModule
@property (nonatomic, strong) CCUIContentModuleContext *savedContext;
@property (nonatomic, assign) CFTimeInterval lastLongPressTime;
- (void)handleLongPressOpenSettings;
- (void)handleControlCenterWillAppear;
- (void)scheduleRefreshState;
@end

#pragma mark - 弱引用容器（避免 OBJC_ASSOCIATION_ASSIGN 悬空指针）

@interface HotspotCCWeakBox : NSObject
@property (nonatomic, weak) HotspotCCModule *module;
@end

@implementation HotspotCCWeakBox
@end

static const void *kHotspotModuleBoxKey = &kHotspotModuleBoxKey;
static const void *kHotspotGestureHelperKey = &kHotspotGestureHelperKey;

#pragma mark - 原生个人热点驱动层 (直接桥接苹果自带 ConnectivityModule)

@interface HotspotCCBackend : NSObject
@property (nonatomic, weak) id systemHotspotVC;
@property (nonatomic, strong) id fallbackHotspotVC;
@property (nonatomic, strong) NSHashTable<HotspotCCModule *> *modules;
+ (instancetype)shared;
- (void)registerModule:(HotspotCCModule *)module;
- (BOOL)isHotspotEnabled;
- (void)setHotspotEnabled:(BOOL)enabled;
- (void)refreshFromSystem;
- (void)notifyModules;
@end

static Class gHotspotVCClass = Nil;
static void (*orig_hotspot_setDiscoverable)(id, SEL, BOOL) = NULL;
static void (*orig_hotspot_updateState)(id, SEL) = NULL;
static void (*orig_hotspot_setEnabled)(id, SEL, BOOL) = NULL;

static void recordAndNotifyIfHotspot(id obj) {
    if (!gHotspotVCClass || ![obj isKindOfClass:gHotspotVCClass]) {
        return;
    }
    HotspotCCBackend *backend = [HotspotCCBackend shared];
    if (obj != backend.fallbackHotspotVC) {
        backend.systemHotspotVC = obj;
    }
    [backend notifyModules];
}

static void hook_hotspot_setDiscoverable(id self, SEL _cmd, BOOL discoverable) {
    if (orig_hotspot_setDiscoverable) {
        orig_hotspot_setDiscoverable(self, _cmd, discoverable);
    }
    recordAndNotifyIfHotspot(self);
}

static void hook_hotspot_updateState(id self, SEL _cmd) {
    if (orig_hotspot_updateState) {
        orig_hotspot_updateState(self, _cmd);
    }
    recordAndNotifyIfHotspot(self);
}

static void hook_hotspot_setEnabled(id self, SEL _cmd, BOOL enabled) {
    if (orig_hotspot_setEnabled) {
        orig_hotspot_setEnabled(self, _cmd, enabled);
    }
    // 严格判断类类型，避免父类方法被其他通讯按钮触发时误记录
    recordAndNotifyIfHotspot(self);
}

// 仅当目标类自身实现了方法时才直接替换，避免污染父类；若继承自父类则通过 class_addMethod 隔离覆写
static BOOL swizzleMethodOnExactClass(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    IMP oldImp = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);
    if (outOrig) *outOrig = oldImp;

    if (class_addMethod(cls, sel, newImp, types)) {
        // 方法原本定义在父类中，现在已在子类安全添加独立覆写，原父类方法完全不受影响
        return YES;
    } else {
        method_setImplementation(m, newImp);
        return YES;
    }
}

@implementation HotspotCCBackend

+ (instancetype)shared {
    static HotspotCCBackend *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[HotspotCCBackend alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _modules = [NSHashTable weakObjectsHashTable];
        [self ensureConnectivityBundleAndHooks];
    }
    return self;
}

- (void)registerModule:(HotspotCCModule *)module {
    if (!module) return;
    @synchronized (self.modules) {
        [self.modules addObject:module];
    }
    [self ensureConnectivityBundleAndHooks];
    [self ensureActiveHotspotController];
}

- (Class)hotspotControllerClass {
    Class cls = NSClassFromString(@"CCUIConnectivityHotspotViewController");
    if (!cls) {
        NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/ControlCenter/Bundles/ConnectivityModule.bundle"];
        if (bundle && ![bundle isLoaded]) {
            [bundle load];
        }
        cls = NSClassFromString(@"CCUIConnectivityHotspotViewController");
    }
    if (cls) {
        gHotspotVCClass = cls;
    }
    return cls;
}

- (void)ensureConnectivityBundleAndHooks {
    static dispatch_once_t onceToken;
    Class cls = [self hotspotControllerClass];
    if (!cls) return;

    dispatch_once(&onceToken, ^{
        swizzleMethodOnExactClass(cls,
                                  NSSelectorFromString(@"setDiscoverable:"),
                                  (IMP)hook_hotspot_setDiscoverable,
                                  (IMP *)&orig_hotspot_setDiscoverable);
        swizzleMethodOnExactClass(cls,
                                  NSSelectorFromString(@"_updateState"),
                                  (IMP)hook_hotspot_updateState,
                                  (IMP *)&orig_hotspot_updateState);
        swizzleMethodOnExactClass(cls,
                                  NSSelectorFromString(@"setEnabled:"),
                                  (IMP)hook_hotspot_setEnabled,
                                  (IMP *)&orig_hotspot_setEnabled);
    });
}

- (id)ensureActiveHotspotController {
    Class cls = [self hotspotControllerClass];
    if (!cls) return nil;

    id vc = self.systemHotspotVC;
    if (vc && [vc isKindOfClass:cls]) {
        return vc;
    }
    if (!self.fallbackHotspotVC) {
        @try {
            id created = [[cls alloc] init];
            if (created && [created isKindOfClass:cls]) {
                self.fallbackHotspotVC = created;
                [self activateObservationOnController:created];
            }
        } @catch (NSException *e) {
            NSLog(@"[HotspotCC] 创建原生热点控制器异常: %@", e);
        }
    }
    return self.fallbackHotspotVC;
}

- (void)activateObservationOnController:(id)vc {
    if (!vc) return;
    @try {
        if ([vc isKindOfClass:[UIViewController class]]) {
            [(UIViewController *)vc loadViewIfNeeded];
        }
        SEL selStart = NSSelectorFromString(@"startObservingStateChangesIfNecessary");
        if ([vc respondsToSelector:selStart]) {
            ((void (*)(id, SEL))objc_msgSend)(vc, selStart);
        }
        SEL selUpdDisc = NSSelectorFromString(@"_updateDiscoverability");
        if ([vc respondsToSelector:selUpdDisc]) {
            ((void (*)(id, SEL))objc_msgSend)(vc, selUpdDisc);
        }
        SEL selUpdState = NSSelectorFromString(@"_updateState");
        if ([vc respondsToSelector:selUpdState]) {
            ((void (*)(id, SEL))objc_msgSend)(vc, selUpdState);
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 激活热点状态监听异常: %@", e);
    }
}

- (BOOL)isHotspotEnabled {
    id vc = [self ensureActiveHotspotController];
    if (!vc) return NO;

    @try {
        SEL selDisc = NSSelectorFromString(@"isDiscoverable");
        if ([vc respondsToSelector:selDisc]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(vc, selDisc);
        }
        SEL selEn = NSSelectorFromString(@"isEnabled");
        if ([vc respondsToSelector:selEn]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(vc, selEn);
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 读取热点状态异常: %@", e);
    }
    return NO;
}

- (void)setHotspotEnabled:(BOOL)enabled {
    id vc = [self ensureActiveHotspotController];
    if (!vc) return;

    BOOL current = [self isHotspotEnabled];
    if (current == enabled) {
        [self notifyModules];
        return;
    }

    @try {
        // 优先走系统原生按钮点击事件，与通讯模块里的个人热点按钮行为 100% 一致
        SEL selTap = NSSelectorFromString(@"buttonTapped:");
        SEL selToggle = NSSelectorFromString(@"_toggleState");
        if ([vc respondsToSelector:selTap]) {
            ((void (*)(id, SEL, id))objc_msgSend)(vc, selTap, nil);
        } else if ([vc respondsToSelector:selToggle]) {
            ((void (*)(id, SEL))objc_msgSend)(vc, selToggle);
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 切换热点状态异常: %@", e);
    }

    // 个人热点状态切换为异步流程，分段同步系统最终状态（如无蜂窝网络时自动回弹）
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshFromSystem];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshFromSystem];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshFromSystem];
    });
}

- (void)refreshFromSystem {
    id vc = [self ensureActiveHotspotController];
    if (vc) {
        [self activateObservationOnController:vc];
    }
    [self notifyModules];
}

- (void)notifyModules {
    dispatch_block_t block = ^{
        NSArray<HotspotCCModule *> *snapshot = nil;
        @synchronized (self.modules) {
            snapshot = [self.modules allObjects];
        }
        for (HotspotCCModule *mod in snapshot) {
            [mod scheduleRefreshState];
        }
    };
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

@end

#pragma mark - 磁贴长按手势代理（允许与控制中心原生手势共存）

@interface HotspotCCGestureHelper : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) HotspotCCModule *module;
- (void)onLongPress:(UILongPressGestureRecognizer *)gesture;
@end

@implementation HotspotCCGestureHelper

- (void)onLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        [self.module handleLongPressOpenSettings];
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    // 允许与控制中心外层 Haptic Touch / 滚动容器协同识别，确保长按稳定触发
    return YES;
}

@end

#pragma mark - CCUIToggleViewController 定向 Hook（仅作用于本模块实例）

static void (*orig_toggleVC_viewDidLoad)(id, SEL) = NULL;
static void (*orig_toggleVC_viewWillAppear)(id, SEL, BOOL) = NULL;
static BOOL (*orig_toggleVC_shouldExpand)(id, SEL) = NULL;

static HotspotCCModule *associatedModuleForVC(id vc) {
    if (!vc) return nil;
    HotspotCCWeakBox *box = objc_getAssociatedObject(vc, kHotspotModuleBoxKey);
    return box.module;
}

static void installLongPressIfNeeded(UIViewController *vc, HotspotCCModule *module) {
    if (!vc || !module || !vc.isViewLoaded || !vc.view) return;
    if (objc_getAssociatedObject(vc, kHotspotGestureHelperKey) != nil) return;

    HotspotCCGestureHelper *helper = [[HotspotCCGestureHelper alloc] init];
    helper.module = module;

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:helper action:@selector(onLongPress:)];
    lp.minimumPressDuration = 0.42;
    lp.cancelsTouchesInView = YES;
    lp.delaysTouchesEnded = YES;
    lp.delegate = helper;

    [vc.view addGestureRecognizer:lp];
    objc_setAssociatedObject(vc, kHotspotGestureHelperKey, helper, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void hook_toggleVC_viewDidLoad(id self, SEL _cmd) {
    if (orig_toggleVC_viewDidLoad) {
        orig_toggleVC_viewDidLoad(self, _cmd);
    }
    HotspotCCModule *module = associatedModuleForVC(self);
    if (module) {
        installLongPressIfNeeded((UIViewController *)self, module);
    }
}

static void hook_toggleVC_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_toggleVC_viewWillAppear) {
        orig_toggleVC_viewWillAppear(self, _cmd, animated);
    }
    HotspotCCModule *module = associatedModuleForVC(self);
    if (module) {
        installLongPressIfNeeded((UIViewController *)self, module);
        [module handleControlCenterWillAppear];
    }
}

static BOOL hook_toggleVC_shouldExpand(id self, SEL _cmd) {
    HotspotCCModule *module = associatedModuleForVC(self);
    if (module) {
        // 控制中心原生重按/长按尝试展开时，直接跳转「设置 → 个人热点」并阻止空白卡片展开
        [module handleLongPressOpenSettings];
        return NO;
    }
    if (orig_toggleVC_shouldExpand) {
        return orig_toggleVC_shouldExpand(self, _cmd);
    }
    return NO;
}

static void ensureToggleViewControllerHooks(Class vcClass) {
    if (!vcClass) return;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        swizzleMethodOnExactClass(vcClass,
                                  @selector(viewDidLoad),
                                  (IMP)hook_toggleVC_viewDidLoad,
                                  (IMP *)&orig_toggleVC_viewDidLoad);
        swizzleMethodOnExactClass(vcClass,
                                  @selector(viewWillAppear:),
                                  (IMP)hook_toggleVC_viewWillAppear,
                                  (IMP *)&orig_toggleVC_viewWillAppear);

        SEL selExpand = NSSelectorFromString(@"shouldBeginTransitionToExpandedContentModule");
        if (!swizzleMethodOnExactClass(vcClass, selExpand, (IMP)hook_toggleVC_shouldExpand, (IMP *)&orig_toggleVC_shouldExpand)) {
            class_addMethod(vcClass, selExpand, (IMP)hook_toggleVC_shouldExpand, "B@:");
        }
    });
}

#pragma mark - 主控制中心模块 (HotspotCCModule)

@implementation HotspotCCModule

- (instancetype)init {
    self = [super init];
    if (self) {
        [[HotspotCCBackend shared] registerModule:self];
    }
    return self;
}

- (void)setContentModuleContext:(CCUIContentModuleContext *)contentModuleContext {
    self.savedContext = contentModuleContext;
    if ([[self superclass] instancesRespondToSelector:@selector(setContentModuleContext:)]) {
        [super setContentModuleContext:contentModuleContext];
    }
}

- (UIImage *)hotspotSymbolGlyph {
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:27.0
                                                                                         weight:UIImageSymbolWeightMedium];
    UIImage *img = [UIImage systemImageNamed:@"personalhotspot" withConfiguration:config];
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

- (UIImage *)iconGlyph {
    return [self hotspotSymbolGlyph];
}

- (UIImage *)selectedIconGlyph {
    return [self hotspotSymbolGlyph];
}

- (UIColor *)selectedColor {
    // 与原生控制中心通讯模块个人热点高亮色保持一致（系统绿）
    return [UIColor systemGreenColor];
}

- (BOOL)isSelected {
    return [[HotspotCCBackend shared] isHotspotEnabled];
}

- (void)setSelected:(BOOL)selected {
    // 若刚刚触发了长按跳转设置页，0.85 秒内屏蔽松手导致的误触单击
    if (CACurrentMediaTime() - self.lastLongPressTime < 0.85) {
        [self scheduleRefreshState];
        return;
    }
    [super setSelected:selected];
    [[HotspotCCBackend shared] setHotspotEnabled:selected];
}

- (void)attachHooksToContentViewController:(UIViewController *)vc {
    if (!vc) return;
    HotspotCCWeakBox *box = [[HotspotCCWeakBox alloc] init];
    box.module = self;
    objc_setAssociatedObject(vc, kHotspotModuleBoxKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ensureToggleViewControllerHooks([vc class]);
    if (vc.isViewLoaded) {
        installLongPressIfNeeded(vc, self);
    }
}

- (UIViewController *)contentViewControllerForContext:(CCUIContentModuleContext *)context {
    if (context) {
        self.savedContext = context;
    }
    UIViewController *vc = nil;
    if ([[self superclass] instancesRespondToSelector:@selector(contentViewControllerForContext:)]) {
        vc = [super contentViewControllerForContext:context];
    } else {
        vc = [super contentViewController];
    }
    [self attachHooksToContentViewController:vc];
    return vc;
}

- (UIViewController *)contentViewController {
    UIViewController *vc = [super contentViewController];
    [self attachHooksToContentViewController:vc];
    return vc;
}

- (void)scheduleRefreshState {
    if ([NSThread isMainThread]) {
        [self refreshState];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshState];
        });
    }
}

- (void)handleControlCenterWillAppear {
    [[HotspotCCBackend shared] refreshFromSystem];
}

- (void)dismissControlCenterNow {
    CCUIContentModuleContext *ctx = self.savedContext ?: self.contentModuleContext;
    if (ctx && [ctx respondsToSelector:@selector(dismissControlCenter)]) {
        [ctx dismissControlCenter];
        return;
    }
    Class sbCC = NSClassFromString(@"SBControlCenterController");
    if (sbCC && [sbCC respondsToSelector:@selector(sharedInstanceIfExists)]) {
        id ctrl = ((id (*)(id, SEL))objc_msgSend)(sbCC, @selector(sharedInstanceIfExists));
        if (ctrl && [ctrl respondsToSelector:@selector(dismissAnimated:)]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(ctrl, @selector(dismissAnimated:), YES);
        }
    }
}

- (void)openURLViaWorkspaceFallback:(NSURL *)url {
    @try {
        Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
        if (wsCls && [wsCls respondsToSelector:@selector(defaultWorkspace)]) {
            id ws = ((id (*)(id, SEL))objc_msgSend)(wsCls, @selector(defaultWorkspace));
            SEL selSensitive = NSSelectorFromString(@"openSensitiveURL:withOptions:");
            if (ws && [ws respondsToSelector:selSensitive]) {
                ((BOOL (*)(id, SEL, id, id))objc_msgSend)(ws, selSensitive, url, nil);
            }
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 打开个人热点设置异常: %@", e);
    }
    [self dismissControlCenterNow];
}

- (void)handleLongPressOpenSettings {
    CFTimeInterval now = CACurrentMediaTime();
    if (now - self.lastLongPressTime < 0.85) {
        return;
    }
    self.lastLongPressTime = now;

    // 触发清晰但不生硬的原生触觉反馈
    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback prepare];
    [feedback impactOccurred];

    NSURL *hotspotURL = [NSURL URLWithString:@"prefs:root=INTERNET_TETHERING"];
    CCUIContentModuleContext *ctx = self.savedContext ?: self.contentModuleContext;

    if (ctx && [ctx respondsToSelector:@selector(openURL:completionHandler:)]) {
        __weak typeof(self) weakSelf = self;
        [ctx openURL:hotspotURL completionHandler:^(BOOL success) {
            if (!success) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf openURLViaWorkspaceFallback:hotspotURL];
                });
            }
        }];
    } else {
        [self openURLViaWorkspaceFallback:hotspotURL];
    }
}

@end
