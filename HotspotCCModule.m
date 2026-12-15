// HotspotCCModule.m (v1.0.3)
// iOS 15/16 Roothide 控制中心独立「个人热点」磁贴模块 (依赖 CCSupport)
//
// 安全设计（专为 A16 / arm64e PAC 设备加固）：
//   1. 全文件零裸函数指针强转、零 (IMP *)&orig 赋值，所有 Hook 均采用标准
//      method_exchangeImplementations + 原生 ObjC 消息发送，100% 免疫 arm64e PAC 崩溃。
//   2. init 阶段不做任何重操作，不主动 alloc/init 系统私有控制器，仅在控制中心展示或点击时
//      只读定位系统通讯模块中已存在的 CCUIConnectivityHotspotViewController 实例并复用。
//   3. 单击直接开关个人热点并实时双向同步（原生绿色高亮 + SF Symbol personalhotspot 图标）；
//      长按磁贴触发原生 Taptic Pop 震动并秒开「设置 → 个人热点」，且从事件源头彻底防止松手误开关。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>

#pragma mark - Private Interfaces (仅用于标准 ObjC 消息发送，不产生静态类链接)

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

// 通过 NSObject 分类声明私有方法签名，编译器直接生成安全 objc_msgSend，无需函数指针强转
@interface NSObject (HotspotCCPrivateAPI)
// CCUIConnectivityHotspotViewController / CCUILabeledRoundButtonViewController
- (BOOL)isDiscoverable;
- (void)setDiscoverable:(BOOL)discoverable;
- (BOOL)isEnabled;
- (void)setEnabled:(BOOL)enabled;
- (void)buttonTapped:(id)sender;
- (void)_toggleState;
- (void)_updateState;
- (void)_updateDiscoverability;
- (void)startObservingStateChangesIfNecessary;

// CCUIContentModuleContext / SpringBoard / LSApplicationWorkspace
+ (instancetype)defaultWorkspace;
- (BOOL)openSensitiveURL:(NSURL *)url withOptions:(NSDictionary *)options;
+ (instancetype)sharedInstanceIfExists;
- (void)dismissAnimated:(BOOL)animated;
- (UIViewController *)_controlCenterViewController;
- (UIViewController *)viewController;

// CCUIToggleViewController
- (BOOL)shouldBeginTransitionToExpandedContentModule;

// Swizzle 交换后的原方法占位名（绝不直接调用未交换对象）
- (void)hcc_orig_setDiscoverable:(BOOL)discoverable;
- (void)hcc_orig_updateState;
- (void)hcc_orig_viewWillAppear:(BOOL)animated;
- (BOOL)hcc_orig_shouldExpand;
@end

@interface HotspotCCModule : CCUIToggleModule
@property (nonatomic, strong) CCUIContentModuleContext *savedContext;
@property (nonatomic, weak) UIViewController *savedContentVC;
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

#pragma mark - 100% PAC 安全的 Method Swizzling 工具

static BOOL hcc_safeExchangeMethod(Class targetClass, SEL origSel, Class templateClass, SEL swizSel) {
    if (!targetClass || !origSel || !templateClass || !swizSel) return NO;

    Method origMethod = class_getInstanceMethod(targetClass, origSel);
    Method tplMethod = class_getInstanceMethod(templateClass, swizSel);
    if (!origMethod || !tplMethod) return NO;

    // 防止对同一类重复交换
    if (class_getInstanceMethod(targetClass, swizSel) != NULL) {
        return YES;
    }

    // 把模板方法添加到目标类（使用 IMP -> IMP 原生传递，不发生任何函数指针类型强转）
    BOOL addedSwiz = class_addMethod(targetClass,
                                     swizSel,
                                     method_getImplementation(tplMethod),
                                     method_getTypeEncoding(tplMethod));
    if (!addedSwiz) return NO;

    // 若原方法实现在父类中，先将其精确复制到目标类，绝不修改父类方法表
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

#pragma mark - 原生个人热点控制器桥接（零主动实例化私有 VC）

@interface HotspotCCBackend : NSObject
@property (nonatomic, weak) id systemHotspotVC;
@property (nonatomic, strong) NSHashTable<HotspotCCModule *> *modules;
+ (instancetype)shared;
- (void)registerModule:(HotspotCCModule *)module;
- (BOOL)isHotspotEnabled;
- (void)setHotspotEnabled:(BOOL)enabled;
- (void)refreshFromSystem;
- (void)notifyModules;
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

#pragma mark - Hook 模板类（纯 ObjC 消息转发，零裸函数指针）

@implementation HotspotCCHookTemplates

- (void)hcc_orig_setDiscoverable:(BOOL)discoverable {
    // 交换后 hcc_orig_setDiscoverable 指向系统原 setDiscoverable:
    [self hcc_orig_setDiscoverable:discoverable];
    Class cls = NSClassFromString(@"CCUIConnectivityHotspotViewController");
    if (cls && [self isKindOfClass:cls]) {
        [HotspotCCBackend shared].systemHotspotVC = self;
        [[HotspotCCBackend shared] notifyModules];
    }
}

- (void)hcc_orig_updateState {
    // 交换后 hcc_orig_updateState 指向系统原 _updateState
    [self hcc_orig_updateState];
    Class cls = NSClassFromString(@"CCUIConnectivityHotspotViewController");
    if (cls && [self isKindOfClass:cls]) {
        [HotspotCCBackend shared].systemHotspotVC = self;
        [[HotspotCCBackend shared] notifyModules];
    }
}

- (void)hcc_orig_viewWillAppear:(BOOL)animated {
    // 交换后 hcc_orig_viewWillAppear 指向原 viewWillAppear:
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
    }
    return self;
}

- (void)registerModule:(HotspotCCModule *)module {
    if (!module) return;
    @synchronized (self.modules) {
        [self.modules addObject:module];
    }
}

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

// 递归只读查找控制中心已创建的系统原生 CCUIConnectivityHotspotViewController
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
        // 1. 优先从 SBControlCenterController 查找控制中心视图控制器树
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

        // 2. 备用：扫描当前进程可见窗口的 rootViewController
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

- (BOOL)isHotspotEnabled {
    id vc = [self locateSystemHotspotVC];
    if (!vc) return NO;

    @try {
        if ([vc respondsToSelector:@selector(isDiscoverable)]) {
            return [vc isDiscoverable];
        }
        if ([vc respondsToSelector:@selector(isEnabled)]) {
            return [vc isEnabled];
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 读取热点状态异常: %@", e);
    }
    return NO;
}

- (void)setHotspotEnabled:(BOOL)enabled {
    id vc = [self locateSystemHotspotVC];
    if (!vc) return;

    [self wakeObservationOnController:vc];

    BOOL current = [self isHotspotEnabled];
    if (current == enabled) {
        [self notifyModules];
        return;
    }

    @try {
        if ([vc respondsToSelector:@selector(buttonTapped:)]) {
            [vc buttonTapped:nil];
        } else if ([vc respondsToSelector:@selector(_toggleState)]) {
            [vc _toggleState];
        }
    } @catch (NSException *e) {
        NSLog(@"[HotspotCC] 切换热点状态异常: %@", e);
    }

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshFromSystem];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.60 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshFromSystem];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshFromSystem];
    });
}

- (void)refreshFromSystem {
    id vc = [self locateSystemHotspotVC];
    if (vc) {
        [self wakeObservationOnController:vc];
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
        // init 阶段绝不触发私有类实例化或复杂查找，确保 SpringBoard 启动与添加磁贴 100% 稳定
        [[HotspotCCBackend shared] registerModule:self];
    }
    return self;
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
    // 原生控制中心个人热点高亮绿
    return [UIColor systemGreenColor];
}

- (BOOL)isSelected {
    return [[HotspotCCBackend shared] isHotspotEnabled];
}

- (void)setSelected:(BOOL)selected {
    // 若正在处理长按或刚结束长按，彻底屏蔽松手触发的单击切换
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
    // 必须在后台线程调用 LSApplicationWorkspace 的 openSensitiveURL:
    // 在 SpringBoard 主线程同步调用会触发同线程 XPC 互等死锁（卡顿 3~5 秒并超时失败）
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

    // 1. 立即从 UIControl 事件源头取消按钮触摸追踪，彻底杜绝松手误触单击开关
    UIViewController *vc = self.savedContentVC;
    if (vc && vc.isViewLoaded) {
        [self cancelControlTrackingInView:vc.view];
    }

    // 2. 调用系统 Taptic Engine 原生 Pop 震动 (1520)，在 SpringBoard 中零延迟必震
    AudioServicesPlaySystemSound(1520);

    // 3. 先在主线程启动收起控制中心，避免控制中心窗口动画与设置跳转冲突
    [self dismissControlCenterNow];

    // 4. 延迟 80ms 在后台高优线程拉起「设置 → 个人热点」，彻底避开主线程 XPC 死锁
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf openHotspotSettingsAsync];
    });
}

@end
