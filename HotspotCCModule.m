// HotspotCCModule.m (v1.0.5)
// iOS 15/16 Roothide 控制中心独立「个人热点」完全开关模块 (依赖 CCSupport)
//
// 核心能力：
//   1. 控制中心开关直接控制「允许其他人加入」总开关 (MISManager 1023/1022) + 可发现广播：
//      - 打开：允许其他人加入 = 开 + 开启可发现广播（其他设备可直接搜到）+ 开启广播保活
//      - 关闭：关闭可发现广播 + 允许其他人加入 = 关（其他设备彻底搜不到，进出设置页保持关闭）
//   2. 无连接 5 分钟自动关闭总开关：
//      - 仅在热点开启时每 15 秒轻量检测连接数（Hosts.Current，涵盖 Wi-Fi/USB/蓝牙）；
//      - 有设备连接时清零计时，断开后无连接持续满 5 分钟（含锁屏休眠时间）自动彻底关闭总开关；
//      - 热点关闭后自动销毁定时器，平时零后台耗电。
//   3. 长按进「设置 → 个人热点」：
//      - 持久强引用预热 UIImpactFeedbackGenerator (Heavy)，零延迟必震；
//      - 从 UIControl 源头取消追踪，绝不改动当前开关状态，仅查看设置。
//   4. 专为 A16 (arm64e PAC) 加固：ObjC Hook 零裸函数指针强转，100% 免疫 PAC 崩溃。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <time.h>

#pragma mark - 常量定义

static const int kHotspotMISStateOff            = 1022;
static const int kHotspotMISStateOn             = 1023;
static const double kHotspotIdleAutoOffSeconds  = 300.0; // 无连接 5 分钟自动关闭总开关
static const double kHotspotIdlePollInterval    = 15.0;  // 巡检周期 15 秒

// 返回包含设备休眠时间的单调秒数（Darwin/iOS 下 CLOCK_MONOTONIC 含锁屏睡眠时间，不受改时间影响）
static double hcc_bootTimeSeconds(void) {
#ifdef CLOCK_MONOTONIC
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
    }
#endif
    return [NSDate timeIntervalSinceReferenceDate];
}

#pragma mark - SCDynamicStore 实时热点遥测读取 (State & Hosts.Current)

typedef CFTypeRef HCCDynamicStoreRef;
typedef HCCDynamicStoreRef (*HCCSCDynamicStoreCreateFn)(CFAllocatorRef allocator,
                                                        CFStringRef name,
                                                        void *callout,
                                                        void *context);
typedef CFPropertyListRef (*HCCSCDynamicStoreCopyValueFn)(HCCDynamicStoreRef store,
                                                          CFStringRef key);

static NSDictionary *hcc_copyMISDynamicInfo(void) {
    static HCCSCDynamicStoreCreateFn fnCreate = NULL;
    static HCCSCDynamicStoreCopyValueFn fnCopyValue = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/Frameworks/SystemConfiguration.framework/SystemConfiguration", RTLD_LAZY);
        if (handle) {
            fnCreate = (HCCSCDynamicStoreCreateFn)dlsym(handle, "SCDynamicStoreCreate");
            fnCopyValue = (HCCSCDynamicStoreCopyValueFn)dlsym(handle, "SCDynamicStoreCopyValue");
        }
    });
    if (!fnCreate || !fnCopyValue) return nil;

    HCCDynamicStoreRef store = fnCreate(NULL, (__bridge CFStringRef)@"com.custom.hotspotcc.monitor", NULL, NULL);
    if (!store) return nil;

    CFPropertyListRef val = fnCopyValue(store, (__bridge CFStringRef)@"com.apple.MobileInternetSharing");
    // 通过 ARC 桥接转移释放 CF 对象，避免显式链接 CoreFoundation
    {
        id ownedStore = (__bridge_transfer id)store;
        (void)ownedStore;
    }
    if (!val) return nil;

    NSDictionary *dict = (__bridge_transfer id)val;
    return [dict isKindOfClass:[NSDictionary class]] ? dict : nil;
}

#pragma mark - Private Interfaces (纯标准 ObjC 消息发送，零静态链接私有类)

@interface CCUIContentModuleContext : NSObject
- (void)openURL:(NSURL *)url completionHandler:(void (^)(BOOL success))completion;
- (void)dismissControlCenter;
@end

@interface CCUIToggleModule : NSObject
@property (nonatomic, readonly, copy) UIImage *iconGlyph;
@property (nonatomic, readonly, copy) UIImage *selectedIconGlyph;
@property (nonatomic, readonly, copy) UIColor *selectedColor;
@property (nonatomic, assign, getter=isSelected) BOOL selected;
- (UIViewController *)contentViewController;
- (UIViewController *)contentViewControllerForContext:(CCUIContentModuleContext *)context;
- (void)refreshState;
@end

@interface NSObject (HotspotCCPrivateAPI)
// MISManager (WirelessModemSettings.bundle) —— 控制「允许其他人加入」总开关
+ (instancetype)sharedManager;
- (void)getState:(int *)state andReason:(int *)reason;
- (void)readMISState:(int *)state andReason:(int *)reason;
- (void)setState:(int)state;

// CCUIConnectivityHotspotViewController —— 控制可发现广播 (Discoverability)
- (BOOL)isDiscoverable;
- (void)setDiscoverable:(BOOL)discoverable;
- (BOOL)isEnabled;
- (unsigned long long)connections;
- (void)buttonTapped:(id)sender;
- (void)_toggleState;
- (void)_updateState;
- (void)_updateDiscoverability;
- (void)startObservingStateChangesIfNecessary;

// SpringBoard / LSApplicationWorkspace
+ (instancetype)defaultWorkspace;
- (BOOL)openSensitiveURL:(NSURL *)url withOptions:(NSDictionary *)options;
+ (instancetype)sharedInstanceIfExists;
- (void)dismissAnimated:(BOOL)animated;
- (UIViewController *)_controlCenterViewController;
- (UIViewController *)viewController;

// CCUIToggleViewController
- (BOOL)shouldBeginTransitionToExpandedContentModule;

// Swizzle 交换后的原方法占位名
- (void)hcc_orig_setDiscoverable:(BOOL)discoverable;
- (void)hcc_orig_updateState;
- (void)hcc_orig_viewWillAppear:(BOOL)animated;
- (BOOL)hcc_orig_shouldExpand;
@end

@interface HotspotCCModule : CCUIToggleModule
@property (nonatomic, strong) CCUIContentModuleContext *savedContext;
@property (nonatomic, weak) UIViewController *savedContentVC;
@property (nonatomic, strong) UIImpactFeedbackGenerator *impactGenerator;
@property (nonatomic, assign) CFTimeInterval lastLongPressTime;
@property (nonatomic, assign) BOOL isHandlingLongPress;
- (void)handleLongPressOpenSettings;
- (void)handleLongPressEnded;
- (void)handleControlCenterWillAppear;
- (void)scheduleRefreshState;
@end

#pragma mark - 弱引用盒子

@interface HotspotCCWeakBox : NSObject
@property (nonatomic, weak) HotspotCCModule *module;
@end

@implementation HotspotCCWeakBox
@end

static const void *kHotspotModuleBoxKey = &kHotspotModuleBoxKey;
static const void *kHotspotGestureHelperKey = &kHotspotGestureHelperKey;

#pragma mark - 100% PAC 安全的 Method Swizzling

static BOOL hcc_safeExchangeMethod(Class targetClass, SEL origSel, Class templateClass, SEL swizSel) {
    if (!targetClass || !origSel || !templateClass || !swizSel) return NO;

    Method origMethod = class_getInstanceMethod(targetClass, origSel);
    Method tplMethod = class_getInstanceMethod(templateClass, swizSel);
    if (!origMethod || !tplMethod) return NO;

    if (class_getInstanceMethod(targetClass, swizSel) != NULL) {
        return YES;
    }

    BOOL addedSwiz = class_addMethod(targetClass,
                                     swizSel,
                                     method_getImplementation(tplMethod),
                                     method_getTypeEncoding(tplMethod));
    if (!addedSwiz) return NO;

    class_addMethod(targetClass,
                    origSel,
                    method_getImplementation(origMethod),
                    method_getTypeEncoding(origMethod));

    Method localOrig = class_getInstanceMethod(targetClass, origSel);
    Method localSwiz = class_getInstanceMethod(targetClass, swizSel);
    if (!localOrig || !localSwiz) return NO;

    method_exchangeImplementations(localOrig, localSwiz);
    return YES;
}

#pragma mark - 个人热点完全开关、保活与 5 分钟无连接自动关闭驱动层

@interface HotspotCCBackend : NSObject
@property (nonatomic, weak) id systemHotspotVC;
@property (nonatomic, strong) NSHashTable<HotspotCCModule *> *modules;
@property (nonatomic, assign) BOOL misBundleAttempted;
@property (nonatomic, assign) BOOL keepAliveDiscoverable;
@property (nonatomic, assign) CFTimeInterval lastKeepAliveKickTime;
@property (nonatomic, assign) CFTimeInterval lastUserActionTime;
@property (nonatomic, strong) dispatch_source_t idleCheckTimer;
@property (nonatomic, assign) double idleStartBootTime; // 0 表示有连接或未开启计时
+ (instancetype)shared;
- (void)registerModule:(HotspotCCModule *)module;
- (BOOL)isHotspotEnabled;
- (void)setHotspotEnabled:(BOOL)enabled;
- (void)refreshFromSystem;
- (void)notifyModules;
- (void)handleDiscoverabilityChangedOnController:(id)vc discoverable:(BOOL)discoverable;
@end

@interface HotspotCCHookTemplates : NSObject
@end

static HotspotCCModule *associatedModuleForVC(id vc) {
    if (!vc) return nil;
    HotspotCCWeakBox *box = objc_getAssociatedObject(vc, kHotspotModuleBoxKey);
    return box.module;
}

#pragma mark - 长按手势代理

@interface HotspotCCGestureHelper : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) HotspotCCModule *module;
- (void)onLongPress:(UILongPressGestureRecognizer *)gesture;
@end

@implementation HotspotCCGestureHelper

- (void)onLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        [self.module handleLongPressOpenSettings];
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        [self.module handleLongPressEnded];
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

@end

static void installLongPressIfNeeded(UIViewController *vc, HotspotCCModule *module) {
    if (!vc || !module || !vc.isViewLoaded || !vc.view) return;
    if (objc_getAssociatedObject(vc, kHotspotGestureHelperKey) != nil) return;

    HotspotCCGestureHelper *helper = [[HotspotCCGestureHelper alloc] init];
    helper.module = module;

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:helper action:@selector(onLongPress:)];
    lp.minimumPressDuration = 0.35;
    lp.cancelsTouchesInView = YES;
    lp.delaysTouchesEnded = YES;
    lp.delegate = helper;

    [vc.view addGestureRecognizer:lp];
    objc_setAssociatedObject(vc, kHotspotGestureHelperKey, helper, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Hook 模板类（纯 ObjC 消息转发）

@implementation HotspotCCHookTemplates

- (void)hcc_orig_setDiscoverable:(BOOL)discoverable {
    [self hcc_orig_setDiscoverable:discoverable];
    Class cls = NSClassFromString(@"CCUIConnectivityHotspotViewController");
    if (cls && [self isKindOfClass:cls]) {
        HotspotCCBackend *backend = [HotspotCCBackend shared];
        backend.systemHotspotVC = self;
        [backend handleDiscoverabilityChangedOnController:self discoverable:discoverable];
        [backend notifyModules];
    }
}

- (void)hcc_orig_updateState {
    [self hcc_orig_updateState];
    Class cls = NSClassFromString(@"CCUIConnectivityHotspotViewController");
    if (cls && [self isKindOfClass:cls]) {
        HotspotCCBackend *backend = [HotspotCCBackend shared];
        backend.systemHotspotVC = self;
        [backend notifyModules];
    }
}

- (void)hcc_orig_viewWillAppear:(BOOL)animated {
    [self hcc_orig_viewWillAppear:animated];
    HotspotCCModule *module = associatedModuleForVC(self);
    if (module && [self isKindOfClass:[UIViewController class]]) {
        installLongPressIfNeeded((UIViewController *)self, module);
        [module handleControlCenterWillAppear];
    }
}

- (BOOL)hcc_orig_shouldExpand {
    HotspotCCModule *module = associatedModuleForVC(self);
    if (module) {
        [module handleLongPressOpenSettings];
        return NO;
    }
    return [self hcc_orig_shouldExpand];
}

@end

#pragma mark - HotspotCCBackend 实现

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
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onMISStateChangedNotification:)
                                                     name:@"MISManagerStateChangedNotification"
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onSpringBoardBecameActive:)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
    }
    return self;
}

- (void)onMISStateChangedNotification:(NSNotification *)note {
    BOOL misOn = NO;
    if ([self queryMISState:&misOn]) {
        if (misOn) {
            [self startIdleMonitorIfNeeded];
        } else {
            self.keepAliveDiscoverable = NO;
            [self stopIdleMonitor];
        }
    }
    [self notifyModules];
}

- (void)onSpringBoardBecameActive:(NSNotification *)note {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.40 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        HotspotCCBackend *s = weakSelf;
        if (!s) return;
        [s checkIdleAutoShutoffNow];
        if (s.keepAliveDiscoverable) {
            [s refreshFromSystem];
        }
    });
}

- (void)registerModule:(HotspotCCModule *)module {
    if (!module) return;
    @synchronized (self.modules) {
        [self.modules addObject:module];
    }
}

#pragma mark 无连接 5 分钟自动关闭总开关

// 返回当前连接设备数；-1 表示读取失败（读取失败时绝不误关热点）
- (NSInteger)currentConnectedClientCount {
    NSInteger count = -1;

    // 1. 最权威来源：SCDynamicStore("com.apple.MobileInternetSharing") -> Hosts.Current
    @try {
        NSDictionary *info = hcc_copyMISDynamicInfo();
        if (info) {
            NSDictionary *hosts = info[@"Hosts"];
            if ([hosts isKindOfClass:[NSDictionary class]]) {
                NSNumber *cur = hosts[@"Current"];
                if ([cur isKindOfClass:[NSNumber class]]) {
                    count = [cur integerValue];
                }
            }
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 读取热点连接数异常: %@", e);
    }

    // 2. 交叉校验：若原生控制器明确报告有连接，取较大值防止误关
    id vc = self.systemHotspotVC;
    if (vc) {
        @try {
            if ([vc respondsToSelector:@selector(connections)]) {
                NSInteger vcCount = (NSInteger)[vc connections];
                if (vcCount > count) {
                    count = vcCount;
                }
            }
        } @catch (NSException *e) {
        }
    }

    return count;
}

- (void)startIdleMonitorIfNeeded {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self startIdleMonitorIfNeeded];
        });
        return;
    }

    if (self.idleCheckTimer) return;

    // 若当前无连接，立即记录空闲起始时刻（CLOCK_BOOTTIME 包含锁屏时间）
    NSInteger curClients = [self currentConnectedClientCount];
    if (curClients == 0) {
        if (self.idleStartBootTime <= 0.0) {
            self.idleStartBootTime = hcc_bootTimeSeconds();
        }
    } else {
        self.idleStartBootTime = 0.0;
    }

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kHotspotIdlePollInterval * NSEC_PER_SEC)),
                              (uint64_t)(kHotspotIdlePollInterval * NSEC_PER_SEC),
                              (uint64_t)(2.0 * NSEC_PER_SEC));
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        [weakSelf checkIdleAutoShutoffNow];
    });
    self.idleCheckTimer = timer;
    dispatch_resume(timer);
}

- (void)stopIdleMonitor {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self stopIdleMonitor];
        });
        return;
    }
    if (self.idleCheckTimer) {
        dispatch_source_cancel(self.idleCheckTimer);
        self.idleCheckTimer = nil;
    }
    self.idleStartBootTime = 0.0;
}

- (void)checkIdleAutoShutoffNow {
    BOOL misOn = NO;
    if (![self queryMISState:&misOn] || !misOn) {
        // 总开关已关闭，彻底停止定时器实现零耗电
        self.keepAliveDiscoverable = NO;
        [self stopIdleMonitor];
        return;
    }

    NSInteger clients = [self currentConnectedClientCount];
    if (clients < 0) {
        // 读取连接数失败时保守处理，绝不误关热点
        return;
    }

    if (clients > 0) {
        // 有设备连接：清零空闲计时
        self.idleStartBootTime = 0.0;
        return;
    }

    // 当前明确为 0 个连接
    double now = hcc_bootTimeSeconds();
    if (self.idleStartBootTime <= 0.0) {
        self.idleStartBootTime = now;
        return;
    }

    double elapsed = now - self.idleStartBootTime;
    if (elapsed >= kHotspotIdleAutoOffSeconds) {
        // 关闭前二次确认确实为 0 连接，避免误杀刚接入的设备
        if ([self currentConnectedClientCount] == 0) {
            NSLog(@"[HotspotCC] 个人热点已无连接 %.0f 秒，自动关闭总开关", elapsed);
            [self setHotspotEnabled:NO];
        } else {
            self.idleStartBootTime = 0.0;
        }
    }
}

#pragma mark MISManager 总开关读写（「允许其他人加入」）

- (id)misManagerIfAvailable {
    @try {
        Class cls = NSClassFromString(@"MISManager");
        if (!cls && !self.misBundleAttempted) {
            self.misBundleAttempted = YES;
            NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/PreferenceBundles/WirelessModemSettings.bundle"];
            if (bundle && ![bundle isLoaded]) {
                [bundle load];
            }
            cls = NSClassFromString(@"MISManager");
        }
        if (cls && [cls respondsToSelector:@selector(sharedManager)]) {
            return [cls sharedManager];
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 加载 MISManager 异常: %@", e);
    }
    return nil;
}

- (BOOL)queryMISState:(BOOL *)outIsOn {
    // 1. 优先通过 SCDynamicStore 无延迟读取系统当前真实 State (1023/1022)
    @try {
        NSDictionary *info = hcc_copyMISDynamicInfo();
        if (info) {
            NSNumber *stateNum = info[@"State"];
            if ([stateNum isKindOfClass:[NSNumber class]]) {
                int s = [stateNum intValue];
                if (s == kHotspotMISStateOn || s == kHotspotMISStateOff) {
                    if (outIsOn) *outIsOn = (s == kHotspotMISStateOn);
                    return YES;
                }
            }
        }
    } @catch (NSException *e) {
    }

    // 2. 备用：通过 MISManager 查询
    id mgr = [self misManagerIfAvailable];
    if (!mgr) return NO;

    @try {
        int state = 0;
        int reason = 0;
        if ([mgr respondsToSelector:@selector(readMISState:andReason:)]) {
            NSMethodSignature *sig = [mgr methodSignatureForSelector:@selector(readMISState:andReason:)];
            if (sig && sig.numberOfArguments == 4) {
                [mgr readMISState:&state andReason:&reason];
                if (state == kHotspotMISStateOn || state == kHotspotMISStateOff) {
                    if (outIsOn) *outIsOn = (state == kHotspotMISStateOn);
                    return YES;
                }
            }
        }
        if ([mgr respondsToSelector:@selector(getState:andReason:)]) {
            NSMethodSignature *sig = [mgr methodSignatureForSelector:@selector(getState:andReason:)];
            if (sig && sig.numberOfArguments == 4) {
                [mgr getState:&state andReason:&reason];
                if (state == kHotspotMISStateOn || state == kHotspotMISStateOff) {
                    if (outIsOn) *outIsOn = (state == kHotspotMISStateOn);
                    return YES;
                }
            }
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 读取 MISState 异常: %@", e);
    }
    return NO;
}

- (BOOL)applyMISState:(BOOL)enabled {
    id mgr = [self misManagerIfAvailable];
    if (!mgr) return NO;

    @try {
        if ([mgr respondsToSelector:@selector(setState:)]) {
            NSMethodSignature *sig = [mgr methodSignatureForSelector:@selector(setState:)];
            if (sig && sig.numberOfArguments == 3) {
                [mgr setState:(enabled ? kHotspotMISStateOn : kHotspotMISStateOff)];
                return YES;
            }
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 设置 MISState 异常: %@", e);
    }
    return NO;
}

#pragma mark 原生通讯模块热点控制器定位与广播保活

- (Class)hotspotControllerClassIfLoaded {
    return NSClassFromString(@"CCUIConnectivityHotspotViewController");
}

- (void)installHotspotHooksIfPossible {
    Class cls = [self hotspotControllerClassIfLoaded];
    if (!cls) return;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        hcc_safeExchangeMethod(cls,
                               @selector(setDiscoverable:),
                               [HotspotCCHookTemplates class],
                               @selector(hcc_orig_setDiscoverable:));
        hcc_safeExchangeMethod(cls,
                               @selector(_updateState),
                               [HotspotCCHookTemplates class],
                               @selector(hcc_orig_updateState));
    });
}

- (id)findViewControllerOfClass:(Class)targetClass inRoot:(UIViewController *)root depth:(int)depth {
    if (!root || !targetClass || depth > 12) return nil;
    if ([root isKindOfClass:targetClass]) {
        return root;
    }
    NSArray<UIViewController *> *children = [root.childViewControllers copy];
    for (UIViewController *child in children) {
        id found = [self findViewControllerOfClass:targetClass inRoot:child depth:depth + 1];
        if (found) return found;
    }
    if (root.presentedViewController && root.presentedViewController != root) {
        id found = [self findViewControllerOfClass:targetClass inRoot:root.presentedViewController depth:depth + 1];
        if (found) return found;
    }
    return nil;
}

- (id)locateSystemHotspotVC {
    Class cls = [self hotspotControllerClassIfLoaded];
    if (!cls) return nil;

    [self installHotspotHooksIfPossible];

    id vc = self.systemHotspotVC;
    if (vc && [vc isKindOfClass:cls]) {
        return vc;
    }

    @try {
        Class sbCC = NSClassFromString(@"SBControlCenterController");
        if (sbCC && [sbCC respondsToSelector:@selector(sharedInstanceIfExists)]) {
            id ctrl = [sbCC sharedInstanceIfExists];
            UIViewController *rootVC = nil;
            if (ctrl) {
                if ([ctrl respondsToSelector:@selector(_controlCenterViewController)]) {
                    rootVC = [ctrl _controlCenterViewController];
                } else if ([ctrl respondsToSelector:@selector(viewController)]) {
                    rootVC = [ctrl viewController];
                }
            }
            if ([rootVC isKindOfClass:[UIViewController class]]) {
                id found = [self findViewControllerOfClass:cls inRoot:rootVC depth:0];
                if (found) {
                    self.systemHotspotVC = found;
                    return found;
                }
            }
        }

        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                if (!win.rootViewController) continue;
                id found = [self findViewControllerOfClass:cls inRoot:win.rootViewController depth:0];
                if (found) {
                    self.systemHotspotVC = found;
                    return found;
                }
            }
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 查找原生热点控制器异常: %@", e);
    }

    return nil;
}

- (void)wakeObservationOnController:(id)vc {
    if (!vc) return;
    @try {
        if ([vc respondsToSelector:@selector(startObservingStateChangesIfNecessary)]) {
            [vc startObservingStateChangesIfNecessary];
        }
        if ([vc respondsToSelector:@selector(_updateDiscoverability)]) {
            [vc _updateDiscoverability];
        }
        if ([vc respondsToSelector:@selector(_updateState)]) {
            [vc _updateState];
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 刷新热点监听异常: %@", e);
    }
}

- (BOOL)isControllerDiscoverable:(id)vc {
    if (!vc) return NO;
    @try {
        if ([vc respondsToSelector:@selector(isDiscoverable)]) {
            return [vc isDiscoverable];
        }
        if ([vc respondsToSelector:@selector(isEnabled)]) {
            return [vc isEnabled];
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 读取广播状态异常: %@", e);
    }
    return NO;
}

- (void)ensureDiscoverableState:(BOOL)wantDiscoverable onController:(id)vc {
    if (!vc) return;
    BOOL curDisc = [self isControllerDiscoverable:vc];
    if (curDisc == wantDiscoverable) return;

    @try {
        if ([vc respondsToSelector:@selector(buttonTapped:)]) {
            [vc buttonTapped:nil];
        } else if ([vc respondsToSelector:@selector(_toggleState)]) {
            [vc _toggleState];
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 切换可发现广播异常: %@", e);
    }
}

// 广播保活：当总开关开着且处于保活期（未超 5 分钟无连接），系统停止广播时自动拉回
- (void)handleDiscoverabilityChangedOnController:(id)vc discoverable:(BOOL)discoverable {
    if (discoverable || !self.keepAliveDiscoverable) return;

    CFTimeInterval now = CACurrentMediaTime();
    if (now - self.lastUserActionTime < 1.2) return;
    if (now - self.lastKeepAliveKickTime < 2.0) return;

    BOOL misOn = NO;
    if (![self queryMISState:&misOn] || !misOn) {
        self.keepAliveDiscoverable = NO;
        [self stopIdleMonitor];
        return;
    }

    self.lastKeepAliveKickTime = now;
    __weak typeof(self) weakSelf = self;
    __weak id weakVC = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        HotspotCCBackend *strongSelf = weakSelf;
        id strongVC = weakVC;
        if (!strongSelf || !strongVC || !strongSelf.keepAliveDiscoverable) return;

        BOOL stillOn = NO;
        if ([strongSelf queryMISState:&stillOn] && stillOn) {
            [strongSelf ensureDiscoverableState:YES onController:strongVC];
            [strongSelf notifyModules];
        } else {
            strongSelf.keepAliveDiscoverable = NO;
            [strongSelf stopIdleMonitor];
        }
    });
}

#pragma mark 统一对外开关接口

- (BOOL)isHotspotEnabled {
    BOOL misOn = NO;
    if ([self queryMISState:&misOn]) {
        return misOn;
    }
    id vc = [self locateSystemHotspotVC];
    return [self isControllerDiscoverable:vc];
}

- (void)setHotspotEnabled:(BOOL)enabled {
    self.lastUserActionTime = CACurrentMediaTime();
    id vc = [self locateSystemHotspotVC];
    if (vc) {
        [self wakeObservationOnController:vc];
    }

    if (enabled) {
        // === 完全开启：允许其他人加入 = 开 + 可发现广播 = 开 + 启用保活 + 启动 5 分钟无连接监控 ===
        self.keepAliveDiscoverable = YES;
        self.idleStartBootTime = hcc_bootTimeSeconds(); // 从此刻起算无连接超时
        [self applyMISState:YES];
        if (vc) {
            [self ensureDiscoverableState:YES onController:vc];
        }
        [self startIdleMonitorIfNeeded];

        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            HotspotCCBackend *s = weakSelf;
            if (!s || !s.keepAliveDiscoverable) return;
            BOOL misOn = NO;
            if ([s queryMISState:&misOn] && !misOn) {
                [s applyMISState:YES];
            }
            id curVC = [s locateSystemHotspotVC];
            if (curVC) {
                [s wakeObservationOnController:curVC];
                [s ensureDiscoverableState:YES onController:curVC];
            }
            [s notifyModules];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.00 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf refreshFromSystem];
        });
    } else {
        // === 完全关闭：停用保活 + 停定时器 + 停广播 + 允许其他人加入 = 关 ===
        self.keepAliveDiscoverable = NO;
        [self stopIdleMonitor];
        if (vc) {
            [self ensureDiscoverableState:NO onController:vc];
        }
        [self applyMISState:NO];

        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            HotspotCCBackend *s = weakSelf;
            if (!s || s.keepAliveDiscoverable) return;
            BOOL misOn = NO;
            if ([s queryMISState:&misOn] && misOn) {
                [s applyMISState:NO];
            }
            [s notifyModules];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.90 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf refreshFromSystem];
        });
    }

    [self notifyModules];
}

- (void)refreshFromSystem {
    id vc = [self locateSystemHotspotVC];
    if (vc) {
        [self wakeObservationOnController:vc];
    }

    BOOL misOn = NO;
    if ([self queryMISState:&misOn]) {
        if (!misOn) {
            self.keepAliveDiscoverable = NO;
            [self stopIdleMonitor];
        } else {
            [self startIdleMonitorIfNeeded];
            [self checkIdleAutoShutoffNow];
            // 二次确认未被刚刚的超时检查关闭
            if (self.keepAliveDiscoverable && vc && ![self isControllerDiscoverable:vc]) {
                [self handleDiscoverabilityChangedOnController:vc discoverable:NO];
            }
        }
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

#pragma mark - ToggleVC 定向 Hook 安装器

static void ensureToggleViewControllerHooks(Class vcClass) {
    if (!vcClass) return;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        hcc_safeExchangeMethod(vcClass,
                               @selector(viewWillAppear:),
                               [HotspotCCHookTemplates class],
                               @selector(hcc_orig_viewWillAppear:));

        if ([vcClass instancesRespondToSelector:@selector(shouldBeginTransitionToExpandedContentModule)]) {
            hcc_safeExchangeMethod(vcClass,
                                   @selector(shouldBeginTransitionToExpandedContentModule),
                                   [HotspotCCHookTemplates class],
                                   @selector(hcc_orig_shouldExpand));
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

- (UIImpactFeedbackGenerator *)ensureImpactGenerator {
    if (!self.impactGenerator) {
        self.impactGenerator = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
    }
    return self.impactGenerator;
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
    return [UIColor systemGreenColor];
}

- (BOOL)isSelected {
    return [[HotspotCCBackend shared] isHotspotEnabled];
}

- (void)setSelected:(BOOL)selected {
    if (self.isHandlingLongPress || (CACurrentMediaTime() - self.lastLongPressTime < 1.2)) {
        [self scheduleRefreshState];
        return;
    }
    if ([[self superclass] instancesRespondToSelector:@selector(setSelected:)]) {
        [super setSelected:selected];
    }
    [[HotspotCCBackend shared] setHotspotEnabled:selected];
}

- (UIViewController *)contentViewControllerForContext:(CCUIContentModuleContext *)context {
    if (context) {
        self.savedContext = context;
    }
    UIViewController *vc = nil;
    if ([[self superclass] instancesRespondToSelector:@selector(contentViewControllerForContext:)]) {
        vc = [super contentViewControllerForContext:context];
    } else if ([[self superclass] instancesRespondToSelector:@selector(contentViewController)]) {
        vc = [super contentViewController];
    }
    if (vc) {
        self.savedContentVC = vc;
        HotspotCCWeakBox *box = [[HotspotCCWeakBox alloc] init];
        box.module = self;
        objc_setAssociatedObject(vc, kHotspotModuleBoxKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        ensureToggleViewControllerHooks([vc class]);

        __weak typeof(vc) weakVC = vc;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *strongVC = weakVC;
            HotspotCCModule *strongSelf = weakSelf;
            if (strongVC && strongSelf) {
                installLongPressIfNeeded(strongVC, strongSelf);
            }
        });
    }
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
    self.isHandlingLongPress = NO;
    [[self ensureImpactGenerator] prepare];
    [[HotspotCCBackend shared] refreshFromSystem];
}

- (void)cancelControlTrackingInView:(UIView *)view {
    if (!view) return;
    if ([view isKindOfClass:[UIControl class]]) {
        UIControl *ctrl = (UIControl *)view;
        [ctrl cancelTrackingWithEvent:nil];
        ctrl.highlighted = NO;
    }
    for (UIView *sub in view.subviews) {
        [self cancelControlTrackingInView:sub];
    }
}

- (void)handleLongPressEnded {
    if (!self.isHandlingLongPress) return;
    self.lastLongPressTime = CACurrentMediaTime();
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        weakSelf.isHandlingLongPress = NO;
    });
}

- (void)dismissControlCenterNow {
    CCUIContentModuleContext *ctx = self.savedContext;
    if (ctx && [ctx respondsToSelector:@selector(dismissControlCenter)]) {
        [ctx dismissControlCenter];
        return;
    }
    Class sbCC = NSClassFromString(@"SBControlCenterController");
    if (sbCC && [sbCC respondsToSelector:@selector(sharedInstanceIfExists)]) {
        id ctrl = [sbCC sharedInstanceIfExists];
        if (ctrl && [ctrl respondsToSelector:@selector(dismissAnimated:)]) {
            [ctrl dismissAnimated:YES];
        }
    }
}

- (void)openHotspotSettingsAsync {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
            if (!wsCls || ![wsCls respondsToSelector:@selector(defaultWorkspace)]) return;
            id ws = [wsCls defaultWorkspace];
            if (!ws || ![ws respondsToSelector:@selector(openSensitiveURL:withOptions:)]) return;

            NSURL *primaryURL = [NSURL URLWithString:@"prefs:root=INTERNET_TETHERING"];
            BOOL ok = [ws openSensitiveURL:primaryURL withOptions:nil];
            if (!ok) {
                NSURL *fallbackURL = [NSURL URLWithString:@"App-prefs:root=INTERNET_TETHERING"];
                [ws openSensitiveURL:fallbackURL withOptions:nil];
            }
        } @catch (NSException *e) {
            NSLog(@"[HotspotCC] 打开个人热点设置异常: %@", e);
        }
    });
}

- (void)handleLongPressOpenSettings {
    CFTimeInterval now = CACurrentMediaTime();
    if (self.isHandlingLongPress || (now - self.lastLongPressTime < 0.85)) {
        return;
    }
    self.isHandlingLongPress = YES;
    self.lastLongPressTime = now;

    // 1. 从事件源头取消按钮触摸追踪，绝不改动任何热点开关状态
    UIViewController *vc = self.savedContentVC;
    if (vc && vc.isViewLoaded) {
        [self cancelControlTrackingInView:vc.view];
    }

    // 2. 持久强引用预热的原生 Heavy Taptic 震动（满强度，零延迟，不受静音影响）
    UIImpactFeedbackGenerator *gen = [self ensureImpactGenerator];
    [gen impactOccurredWithIntensity:1.0];
    [gen prepare];

    // 3. 先在主线程启动收起控制中心
    [self dismissControlCenterNow];

    // 4. 80ms 后在后台高优线程拉起「设置 → 个人热点」纯查看当前状态
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf openHotspotSettingsAsync];
    });
}

@end
