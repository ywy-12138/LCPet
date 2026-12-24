// LCPet.m — LiveContainer 桌面养成宠物插件（单 dylib，原型）
// 只做宠物：无更新检测、无联网、无服务器推送。通知为 UserNotifications 本地通知。
// 养成规则在 LCPetEngine.c（纯 C，可离线测试）；本文件只负责 UI/存档/通知。
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <QuartzCore/QuartzCore.h>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdio.h>
#include "LCPetEngine.h"
static NSInteger LCPetHourNow(void) {
    return [NSCalendar.currentCalendar component:NSCalendarUnitHour fromDate:NSDate.date];
}
static BOOL LCPetIsNight(void) { NSInteger h = LCPetHourNow(); return h >= 23 || h < 6; }
// 柴犬三层图外置在 Documents/LCPet/assets/（学 LCUpdateChecker：图片不内嵌 dylib，
 // 缺失/解码失败自动回退程序绘制形象，绝不因图片闪退）
static double LCPetShibaBaseFrame[4] = {0.01920, 0.00000, 0.96000, 1.00000};
static double LCPetShibaHeadFrame[4] = {0.12160, 0.05440, 0.67360, 0.67680};
static double LCPetShibaTailFrame[4] = {0.63840, 0.53440, 0.34080, 0.40640};

#pragma mark - 进程判定（参考 LCUpdateChecker 的机制，独立实现）

static BOOL LCPetPathInGuestApps(NSString *path) {
    return path.length && [path containsString:@"/Documents/Applications/"];
}
static BOOL LCPetBoolSignal(NSString *name) {
    @try {
        SEL sel = NSSelectorFromString(name);
        if ([NSUserDefaults respondsToSelector:sel])
            return ((BOOL (*)(id, SEL))[NSUserDefaults methodForSelector:sel])(
                NSUserDefaults.class, sel);
    } @catch (NSException *e) {}
    return NO;
}
static BOOL LCPetIsGuestProcess(void) {
    // 绝不缓存：constructor/早期调用时 LC 还没设 guest 信号，缓存会把
    // guest 锁死误判成本体（仅桌面不生效根因之一）。每秒 claim 重判。
    BOOL guest = NO;
    if (LCPetBoolSignal(@"isLiveProcess")) guest = YES; // LCUC 关键信号：LiveProcess 承载 guest
    @try {
        for (NSString *name in @[@"guestAppInfo", @"lcGuestAppId"]) {
            SEL sel = NSSelectorFromString(name);
            if ([NSUserDefaults respondsToSelector:sel] &&
                ((id (*)(id, SEL))[NSUserDefaults methodForSelector:sel])(
                    NSUserDefaults.class, sel))
                guest = YES;
        }
        SEL lmb = NSSelectorFromString(@"lcMainBundle");
        if ([NSUserDefaults respondsToSelector:lmb]) {
            NSBundle *orig = ((id (*)(id, SEL))[NSUserDefaults methodForSelector:lmb])(
                NSUserDefaults.class, lmb);
            if (orig && ![orig.bundlePath isEqualToString:NSBundle.mainBundle.bundlePath])
                guest = YES;
        }
        const char *home = getenv("HOME"), *lcHome = getenv("LC_HOME_PATH");
        if (home && lcHome && strcmp(home, lcHome) != 0) guest = YES;
    } @catch (NSException *e) {}
    if (LCPetPathInGuestApps(NSHomeDirectory())) guest = YES;
    if (LCPetPathInGuestApps(NSBundle.mainBundle.bundlePath)) guest = YES;
    if (LCPetPathInGuestApps(NSBundle.mainBundle.executablePath)) guest = YES;
    // LiveProcess 承载 guest 时上面信号可能全失效（HOME/bundle 都像本体），
    // 改为正向认本体：三项全对上才算桌面宿主，任一不对一律 guest。
    // 本体：进程名 LiveContainer + bundle id 含 livecontainer（侧载改 id
    // 一般是追加后缀，仍含）+ 可执行路径不在 LiveProcess/Applications/.appex。
    NSString *proc = NSProcessInfo.processInfo.processName ?: @"";
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSString *exec = NSBundle.mainBundle.executablePath ?: @"";
    NSString *bpath = NSBundle.mainBundle.bundlePath ?: @"";
    if (![proc isEqualToString:@"LiveContainer"]) guest = YES;
    if ([bid rangeOfString:@"livecontainer" options:NSCaseInsensitiveSearch].location == NSNotFound) guest = YES;
    if ([exec containsString:@"LiveProcess"] ||
        [exec containsString:@"/Applications/"] ||
        [bpath containsString:@"LiveProcess"] ||
        [bpath containsString:@".appex"]) guest = YES;
    return guest;
}
static BOOL LCPetIsExtension(void) {
    NSString *p = NSBundle.mainBundle.bundlePath ?: @"";
    return [p containsString:@".appex/"] || [p hasSuffix:@".appex"];
}

// 从 guest 路径反推 LiveContainer 本体 Documents（guest 在
// 本体 Documents/Applications/<App>/… 之下），保证本体与 guest 共用存档。
static NSString *LCPetDeriveHostDocuments(NSString *path) {
    if (!path.length) return nil;
    NSArray<NSString *> *parts = path.pathComponents;
    for (NSUInteger i = 0; i + 1 < parts.count; i++) {
        if ([parts[i] isEqual:@"Documents"] && [parts[i + 1] isEqual:@"Applications"])
            return [NSString pathWithComponents:[parts subarrayWithRange:NSMakeRange(0, i + 1)]];
    }
    return nil;
}
static NSString *LCPetDocuments(void) {
    const char *lcHome = getenv("LC_HOME_PATH");
    NSString *lcHomeStr = lcHome ? [NSString stringWithUTF8String:lcHome] : nil;
    NSString *derived = LCPetDeriveHostDocuments(lcHomeStr)
        ?: LCPetDeriveHostDocuments(NSHomeDirectory())
        ?: LCPetDeriveHostDocuments(NSSearchPathForDirectoriesInDomains(
               NSDocumentDirectory, NSUserDomainMask, YES).firstObject);
    if (derived) return derived;
    if (lcHomeStr.isAbsolutePath && !LCPetPathInGuestApps(lcHomeStr))
        return [lcHomeStr stringByAppendingPathComponent:@"Documents"];
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}
static NSString *LCPetDir(void) {
    NSString *dir = [LCPetDocuments() stringByAppendingPathComponent:@"LCPet"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:NULL];
    return dir;
}
static NSString *LCPetSavePath(void) { return [LCPetDir() stringByAppendingPathComponent:@"save.plist"]; }
static NSString *LCPetClaimPath(void) { return [LCPetDir() stringByAppendingPathComponent:@"claim.plist"]; }
static void LCPetLog(NSString *stage) {
    // 省电/性能：相同日志 10s 内只写一次，文件超 256KB 截断，免频繁写盘
    static NSString *lastStage; static NSTimeInterval lastAt; static int writes;
    NSTimeInterval nowL = NSDate.date.timeIntervalSince1970;
    if ([stage isEqualToString:lastStage] && nowL - lastAt < 10) return;
    lastStage = [stage copy]; lastAt = nowL;
    @try {
        NSString *line = [NSString stringWithFormat:@"%@ stage=%@ process=%@ guest=%d\n",
            NSDate.date, stage, NSProcessInfo.processInfo.processName ?: @"?",
            LCPetIsGuestProcess()];
        static NSString *path; // 缓存：日志路径不变，免每次 createDirectory
        if (!path) path = [[LCPetDir() stringByAppendingPathComponent:@"diag.log"] copy];
        if (++writes % 200 == 0) { // 偶尔查大小，超限清空防无限增长
            NSDictionary *at = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
            if ([at[@"NSFileSize"] longLongValue] > 256 * 1024)
                [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        }
        FILE *f = fopen(path.fileSystemRepresentation, "a");
        if (f) { fputs(line.UTF8String, f); fclose(f); }
    } @catch (NSException *e) {}
}

// 真机定位仅桌面不生效：把判定输入全打出来
static UIViewController *LCPetTopVC(void);
static void LCPetLogIdentity(BOOL desktopOnly) {
    const char *home = getenv("HOME"), *lcHome = getenv("LC_HOME_PATH");
    LCPetLog([NSString stringWithFormat:
        @"start-identity process=%@ bundleId=%@ home=%s lcHome=%s exec=%@ isGuest=%d desktopOnly=%d isLiveProcess=%d rootVC=%@",
        NSProcessInfo.processInfo.processName ?: @"?",
        NSBundle.mainBundle.bundleIdentifier ?: @"?",
        home ?: "(null)", lcHome ?: "(null)",
        NSBundle.mainBundle.executablePath ?: @"?",
        LCPetIsGuestProcess(), desktopOnly, LCPetBoolSignal(@"isLiveProcess"),
        NSStringFromClass(LCPetTopVC().class) ?: @"?"]);
}

#pragma mark - 存档序列化

static void LCPetStateToDict(const LCPetState *s, NSMutableDictionary *d) {
    d[@"fullness"] = @(s->fullness); d[@"mood"] = @(s->mood);
    d[@"cleanliness"] = @(s->cleanliness); d[@"energy"] = @(s->energy);
    d[@"health"] = @(s->health); d[@"affection"] = @(s->affection);
    d[@"growth"] = @(s->growth); d[@"weight"] = @(s->weight);
    d[@"stage"] = @(s->stage); d[@"personality"] = @(s->personality);
    d[@"adultForm"] = @(s->adultForm); d[@"sleeping"] = @(s->sleeping);
    d[@"sick"] = @(s->sick); d[@"critical"] = @(s->critical);
    d[@"eggTaps"] = @(s->eggTaps); d[@"messCount"] = @(s->messCount);
    d[@"careMistakes"] = @(s->careMistakes); d[@"sickCount"] = @(s->sickCount);
    d[@"bornAt"] = @(s->bornAt); d[@"hatchedAt"] = @(s->hatchedAt);
    d[@"lastSettledAt"] = @(s->lastSettledAt); d[@"sleepStartedAt"] = @(s->sleepStartedAt);
    d[@"nextMessAt"] = @(s->nextMessAt); d[@"messSinceAt"] = @(s->messSinceAt);
    d[@"lastPetAt"] = @(s->lastPetAt); d[@"lastMedicineAt"] = @(s->lastMedicineAt);
    d[@"lastSnackAt"] = @(s->lastSnackAt); d[@"snackStreak"] = @(s->snackStreak);
    d[@"growthDay"] = @(s->growthDay); d[@"dailyGrowth"] = @(s->dailyGrowth);
    d[@"dailyComfortGrowth"] = @(s->dailyComfortGrowth);
    d[@"comfortSeconds"] = @(s->comfortSeconds);
    d[@"affectionGrowthMark"] = @(s->affectionGrowthMark);
    d[@"mistakeDay"] = @(s->mistakeDay); d[@"mistakeMaskToday"] = @(s->mistakeMaskToday);
    d[@"habitPlay"] = @(s->habitPlay); d[@"habitPet"] = @(s->habitPet);
    d[@"habitSnack"] = @(s->habitSnack); d[@"habitMeal"] = @(s->habitMeal);
    d[@"habitBath"] = @(s->habitBath);
    NSMutableArray *lg = [NSMutableArray array];
    for (int i = 0; i < 6; i++) [lg addObject:@(s->lastGrowthAt[i])];
    d[@"lastGrowthAt"] = lg;
    d[@"schemaVersion"] = @1;
}
static void LCPetStateFromDict(LCPetState *s, NSDictionary *d, LCPetTime now) {
    LCPetInit(s, now, (unsigned)now);
    if (![d isKindOfClass:NSDictionary.class] || !d[@"stage"]) return;
    #define LCPET_D(key, field) if (d[key]) s->field = [d[key] doubleValue]
    #define LCPET_I(key, field) if (d[key]) s->field = [d[key] intValue]
    #define LCPET_T(key, field) if (d[key]) s->field = [d[key] longLongValue]
    LCPET_D(@"fullness", fullness); LCPET_D(@"mood", mood);
    LCPET_D(@"cleanliness", cleanliness); LCPET_D(@"energy", energy);
    LCPET_D(@"health", health); LCPET_D(@"affection", affection);
    LCPET_D(@"growth", growth); LCPET_D(@"weight", weight);
    LCPET_I(@"stage", stage); LCPET_I(@"personality", personality);
    LCPET_I(@"adultForm", adultForm); LCPET_I(@"sleeping", sleeping);
    LCPET_I(@"sick", sick); LCPET_I(@"critical", critical);
    LCPET_I(@"eggTaps", eggTaps); LCPET_I(@"messCount", messCount);
    LCPET_I(@"careMistakes", careMistakes); LCPET_I(@"sickCount", sickCount);
    LCPET_T(@"bornAt", bornAt); LCPET_T(@"hatchedAt", hatchedAt);
    LCPET_T(@"lastSettledAt", lastSettledAt); LCPET_T(@"sleepStartedAt", sleepStartedAt);
    LCPET_T(@"nextMessAt", nextMessAt); LCPET_T(@"messSinceAt", messSinceAt);
    LCPET_T(@"lastPetAt", lastPetAt); LCPET_T(@"lastMedicineAt", lastMedicineAt);
    LCPET_T(@"lastSnackAt", lastSnackAt); LCPET_I(@"snackStreak", snackStreak);
    if (d[@"growthDay"]) s->growthDay = [d[@"growthDay"] longLongValue];
    LCPET_I(@"dailyGrowth", dailyGrowth);
    LCPET_I(@"dailyComfortGrowth", dailyComfortGrowth);
    LCPET_D(@"comfortSeconds", comfortSeconds);
    LCPET_D(@"affectionGrowthMark", affectionGrowthMark);
    if (d[@"mistakeDay"]) s->mistakeDay = [d[@"mistakeDay"] longLongValue];
    LCPET_I(@"mistakeMaskToday", mistakeMaskToday);
    LCPET_I(@"habitPlay", habitPlay); LCPET_I(@"habitPet", habitPet);
    LCPET_I(@"habitSnack", habitSnack); LCPET_I(@"habitMeal", habitMeal);
    LCPET_I(@"habitBath", habitBath);
    NSArray *lg = d[@"lastGrowthAt"];
    if ([lg isKindOfClass:NSArray.class])
        for (NSUInteger i = 0; i < lg.count && i < 6; i++)
            s->lastGrowthAt[i] = [lg[i] longLongValue];
    #undef LCPET_D
    #undef LCPET_I
    #undef LCPET_T
}

#pragma mark - 前向声明

// 内置形象（同一套程序绘制/动画系统参数化实现，无版权素材）
typedef NS_ENUM(NSInteger, LCPetSkin) {
    LCPetSkinCat = 0,   // 奶团猫
    LCPetSkinShiba,     // 柴犬团子
    LCPetSkinBear,      // 小熊
    LCPetSkinRabbit,    // 垂耳兔
    LCPetSkinFrog,      // 青蛙
    LCPetSkinRobot,     // 小机器人
    LCPetSkinCount
};
static NSString *LCPetSkinName(NSInteger skin) {
    static NSArray *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ names = @[@"Q版猫咪", @"Q版柴犬", @"小熊",
                                      @"垂耳兔", @"青蛙", @"小机器人"]; });
    return (skin >= 0 && skin < LCPetSkinCount) ? names[skin] : names[0];
}

@class LCPetOverlayView;
// 宠物专用透明窗口：不依赖宿主 key window 是否就绪/层级，默认直接显示在桌面上。
// hitTest 只拦截宠物/气泡区域，其余触摸穿透到 LiveContainer。
@interface LCPetWindow : UIWindow
@property (nonatomic, assign) UIView *overlay;
@end
@implementation LCPetWindow
// 永不成为 key/main window：抢 key 会让宿主设置页搜索框恢复第一响应者弹键盘
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // 环形菜单打开时全屏可点（点空白收起），优先于宠物区域判定
    UIView *radial = [self.overlay valueForKey:@"radialView"];
    if (radial && !radial.hidden && radial.superview) {
        CGPoint rp = CGPointMake(point.x - radial.frame.origin.x,
                                 point.y - radial.frame.origin.y);
        UIView *hit = [radial hitTest:rp withEvent:event];
        if (hit) return hit;
    }
    if (!self.overlay || self.overlay.hidden) return nil;
    CGRect f = self.overlay.frame;
    CGFloat sc = f.size.width / 160.0;
    // 触摸区最小化：只拦宠物本体；气泡不可见时绝不拦截（旧版气泡区常驻
    // 拦截 150x46，拖图标经过宠物上方被宠物窗吞触摸=卡/断拖）
    CGRect pet = CGRectMake(f.origin.x + 34 * sc, f.origin.y + 52 * sc, 92 * sc, 92 * sc);
    if (CGRectContainsPoint(pet, point)) return self.overlay;
    UIView *bubble = [self.overlay valueForKey:@"bubble"];
    if (bubble && bubble.alpha > 0.1) {
        CGRect br = CGRectMake(f.origin.x + 5 * sc, f.origin.y + 2 * sc, 150 * sc, 46 * sc);
        if (CGRectContainsPoint(br, point)) return self.overlay;
    }
    return nil;
}
@end
@interface LCPetManager : NSObject
@property (nonatomic) LCPetState state;
@property (nonatomic, copy) NSString *petName;
@property (nonatomic) BOOL notificationsEnabled;
@property (nonatomic) BOOL desktopOnly;
@property (nonatomic) BOOL isGuest;
@property (nonatomic, strong) LCPetOverlayView *overlay;
@property (nonatomic, strong) LCPetWindow *petWindow;
@property (nonatomic) BOOL panelOpen;
@property (nonatomic) NSInteger skin; // LCPetSkin，持久化在存档
@property (nonatomic) double petScale; // 0.6–1.8，持久化在存档
+ (instancetype)shared;
- (void)start;
- (void)updateOffline:(BOOL)offline block:(void (^)(LCPetState *s, NSMutableDictionary *extra))block;
- (LCPetActionResult)performAction:(NSInteger)action; // 见 LCPetAction 枚举
- (void)petTouched;       // 点按/抚摸结束：结算数值并播动画
- (void)showPanel;
- (void)ensureOverlay;
- (BOOL)desktopOnlyHidesPet; // desktopOnly 且（guest 或不在LC主页）
- (void)scheduleNotifications;
- (void)requestNotificationAuth:(void (^)(BOOL granted))done;
- (void)sendTestNotification;
- (NSString *)needText;
- (void)setSkin:(NSInteger)skin; // 切换形象：立即生效并持久化
- (void)applyPetScale:(double)scale persist:(BOOL)persist;
@end

typedef NS_ENUM(NSInteger, LCPetAction) {
    LCPetActionMeal, LCPetActionSnack, LCPetActionPlay, LCPetActionBath,
    LCPetActionClean, LCPetActionSleepWake, LCPetActionMedicine
};

static UIViewController *LCPetTopVC(void) {
    UIWindow *win = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows)
            if (w.isKeyWindow && w.windowLevel == UIWindowLevelNormal &&
                ![NSStringFromClass(w.class) isEqualToString:@"LCPetWindow"]) { win = w; break; }
        if (win) break;
    }
    if (!win) for (UIWindow *w in UIApplication.sharedApplication.windows)
        if (w.windowLevel == UIWindowLevelNormal && !w.hidden &&
            ![NSStringFromClass(w.class) isEqualToString:@"LCPetWindow"]) { win = w; break; }
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}
static UIWindow *LCPetKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows)
            if (w.isKeyWindow && w.windowLevel == UIWindowLevelNormal) return w;
    }
    for (UIWindow *w in UIApplication.sharedApplication.windows)
        if (w.windowLevel == UIWindowLevelNormal && !w.hidden) return w;
    return nil;
}


// 白名单认 LC 主页：本体主页是 SwiftUI WindowGroup("Main"){LCTabView()}
// （LiveContainerSwiftUIApp.swift），rootVC 为 UIHostingController<LCTabView>，
// 类名含 LCTabView/LiveContainerSwiftUI。经典模式 guest 在主进程跑、
// isLiveProcess=false、信号可能全像本体，所以 desktopOnly 时只有确认
// 当前 key window 是 LC 主页才显示，认不出就隐藏（宁可桌面晚1秒）。
static BOOL LCPetVCVisible(UIViewController *vc) {
    UIView *v = vc.viewIfLoaded;
    return v && !v.hidden && v.alpha > 0.01 && v.window != nil && !vc.isBeingDismissed;
}
static void LCPetCollectVCNames(UIViewController *vc, NSMutableArray *out, int depth) {
    if (!vc || depth > 6) return;
    [out addObject:NSStringFromClass(vc.class) ?: @"?"];
    for (UIViewController *c in vc.childViewControllers)
        if (LCPetVCVisible(c)) LCPetCollectVCNames(c, out, depth + 1);
    if ([vc isKindOfClass:UINavigationController.class])
        LCPetCollectVCNames(((UINavigationController *)vc).visibleViewController, out, depth + 1);
    if ([vc isKindOfClass:UITabBarController.class])
        LCPetCollectVCNames(((UITabBarController *)vc).selectedViewController, out, depth + 1);
    if (vc.presentedViewController && LCPetVCVisible(vc.presentedViewController))
        LCPetCollectVCNames(vc.presentedViewController, out, depth + 1);
}
static UIWindow *LCPetHomeWindow(void) {
    // 学 LCUpdateChecker：不靠 key window/激活信号（guest 不收 DidBecomeActive、
    // 回桌面后主页窗口未必是 key，只认 key 会永远认不出=宠物不回来）。
    // 认任意普通层级窗口里链含 LC 主页且不含 guest 场景的那个窗口，
    // 宠物直接挂它上面，guest 窗口盖住时天然遮挡。
    NSMutableArray *names = [NSMutableArray array];
    UIWindow *found = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.windowLevel != UIWindowLevelNormal) continue;
            if ([NSStringFromClass(w.class) isEqualToString:@"LCPetWindow"]) continue;
            NSMutableArray *chain = [NSMutableArray array];
            LCPetCollectVCNames(w.rootViewController, chain, 0);
            [names addObject:[NSString stringWithFormat:@"%@%@%@:%@",
                w.isKeyWindow ? @"*" : @"", w.hidden ? @"(hidden)" : @"",
                NSStringFromClass(w.class),
                [chain componentsJoinedByString:@">"]]];
            BOOL home = NO, guestScene = NO;
            for (NSString *n in chain) {
                if ([n containsString:@"AppScene"] || [n containsString:@"Multitask"]) guestScene = YES;
                if ([n containsString:@"LCTabView"] || [n containsString:@"LCAppList"] ||
                    [n containsString:@"LiveContainerSwiftUI"]) home = YES;
                // 设置/源/插件页不是桌面：可见即否决（宠物隐藏、不扫描、不抢焦点）
                if ([n containsString:@"LCSettingsView"] || [n containsString:@"LCTweaksView"] ||
                    [n containsString:@"LCSourcesView"] || [n containsString:@"SettingsView"])
                    guestScene = YES;
            }
            if (home && !guestScene && !found) found = w;
            if (home && !guestScene && w.isKeyWindow) found = w;
        }
    }
    static NSString *lastChain;
    NSString *joined = [names componentsJoinedByString:@" | "];
    if (![joined isEqualToString:lastChain]) {
        lastChain = [joined copy];
        LCPetLog([NSString stringWithFormat:@"home-check home=%d chain=%@", found != nil, joined]);
    }
    return found;
}
static __weak UIWindow *LCPetCachedHomeWin;
static NSTimeInterval LCPetCachedHomeAt;
static UIWindow *LCPetHomeWindowCached(void) {
    // 0.35s 缓存：claim(0.5s)/ensure/场景轮询共用，免每秒几十次全窗口 VC 链扫描
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - LCPetCachedHomeAt < 0.8) return LCPetCachedHomeWin;
    LCPetCachedHomeAt = now;
    LCPetCachedHomeWin = LCPetHomeWindow();
    return LCPetCachedHomeWin;
}

// 多任务小窗：personal 的小窗不是独立 UIWindow，而是宿主窗口内
// DecoratedAppSceneViewController / VirtualWindowsHostView / LCWindowView
// 承载的视图；旧版只扫 UIWindow 尺寸永远找不到。且主页链含 Multitask
// 时被否决、desktopOnly 把宠物隐藏，pollScene 根本不跑=坐窗口边从未触发。
static __weak UIView *LCPetCachedMultiView;
static NSTimeInterval LCPetMultiScanAt;
static void LCPetScanMulti(UIView *v, int depth, int *budget, UIView **best) {
    if (!v || depth > 8 || *budget <= 0 || v.hidden || v.alpha < 0.05) return;
    (*budget)--;
    NSString *cn = NSStringFromClass(v.class);
    if ([cn containsString:@"DecoratedAppScene"] ||
        [cn containsString:@"VirtualWindowsHost"] ||
        [cn containsString:@"LCWindowView"]) {
        CGRect f = [v convertRect:v.bounds toView:nil];
        CGSize sc = UIScreen.mainScreen.bounds.size;
        if (f.size.width > 150 && f.size.height > 150 &&
            (f.size.width < sc.width * 0.98 || f.size.height < sc.height * 0.92) &&
            (!*best || f.size.width * f.size.height >
             (*best).bounds.size.width * (*best).bounds.size.height))
            *best = v;
    }
    for (UIView *sub in v.subviews) {
        if (*budget <= 0) break;
        LCPetScanMulti(sub, depth + 1, budget, best);
    }
}
static UIView *LCPetMultitaskView(void) {
    // 缓存视图：命中时只读 frame（近零开销）；未命中 1s 才重扫（限 400 节点）
    UIView *cached = LCPetCachedMultiView;
    if (cached && cached.window && !cached.hidden && cached.alpha > 0.05) return cached;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - LCPetMultiScanAt < 1.0) return nil;
    LCPetMultiScanAt = now;
    UIView *best = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.windowLevel != UIWindowLevelNormal || w.hidden) continue;
            if ([NSStringFromClass(w.class) isEqualToString:@"LCPetWindow"]) continue;
            int budget = 400;
            LCPetScanMulti(w, 0, &budget, &best);
        }
    }
    LCPetCachedMultiView = best;
    static BOOL wasFound;
    if ((best != nil) != wasFound) {
        wasFound = best != nil;
        CGRect bf = [best convertRect:best.bounds toView:nil];
        LCPetLog(best ? [NSString stringWithFormat:@"multitask found class=%@ frame=%.0f,%.0f %.0fx%.0f",
                         NSStringFromClass(best.class),
                         bf.origin.x, bf.origin.y, bf.size.width, bf.size.height]
                      : @"multitask lost");
    }
    return best;
}
static BOOL LCPetIsLCHomeVisible(void) {
    // 回桌面不恢复根因：guest 的 AppScene VC 常驻主页链里（关掉App才消失），
    // 旧逻辑 home&&!guestScene 永远否决。改看最前可见窗口：guest 前台时
    // guest 窗口在最前；回桌面主页窗口在最前（或为 key），即算主页可见。
    UIWindow *home = LCPetHomeWindowCached();
    if (!home) return NO;
    if (home.isKeyWindow && !home.hidden) return YES;
    UIWindow *front = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows)
            if (w.windowLevel == UIWindowLevelNormal && !w.hidden && w.alpha > 0.01 &&
                ![NSStringFromClass(w.class) isEqualToString:@"LCPetWindow"])
                front = w; // windows 后到前排序，最后一个是最前
    }
    if (front == home) return YES;
    // 同窗口经典模式：guest 以 presented/child 盖在主页上，链里可见 AppScene 才算在App内
    if (front) {
        NSMutableArray *chain = [NSMutableArray array];
        LCPetCollectVCNames(front.rootViewController, chain, 0);
        BOOL hasHome = NO, hasGuest = NO;
        for (NSString *n in chain) {
            if ([n containsString:@"LCTabView"] || [n containsString:@"LiveContainerSwiftUI"]) hasHome = YES;
            if ([n containsString:@"AppScene"] || [n containsString:@"Multitask"] ||
                [n containsString:@"LCSettingsView"] || [n containsString:@"SettingsView"] ||
                [n containsString:@"LCTweaksView"] || [n containsString:@"LCSourcesView"])
                hasGuest = YES;
        }
        if (hasHome && !hasGuest) return YES;
    }
    return NO;
}

#pragma mark - 程序绘制的原创小宠物（无版权素材）

typedef NS_ENUM(NSInteger, LCPetExpression) {
    LCPetExprNormal, LCPetExprHappy, LCPetExprSad, LCPetExprHungry,
    LCPetExprDirty, LCPetExprTired, LCPetExprSleeping, LCPetExprSick, LCPetExprEgg
};

@interface LCPetView : UIView
@property (nonatomic) NSInteger skin; // LCPetSkin
@property (nonatomic) LCPetExpression expression;
@property (nonatomic) BOOL blinking;
@property (nonatomic) int eggTaps;
@property (nonatomic) double weightScale; // 体重轻微横向缩放
- (void)playHeadShake;
- (void)playExcitedWag;
- (void)showPose:(NSString *)name seconds:(double)sec;
- (void)startShibaIdle; // 待机自主小动作调度（20–45 秒随机一件小事）
- (void)pauseAnim; // 后台暂停帧播放（保留状态，回前台续播）
- (void)resumeAnimIfNeeded;
- (void)finishRestore; // 首次读档恢复状态：直接进尾段 loop，不播 intro
- (BOOL)playWalkFacingLeft:(BOOL)left; // 漫步：anim_walk 循环，缺失 stand+位移兜底
- (void)endWalkAndSit; // 漫步结束/被打断：恢复朝向，回 idle 坐好
- (BOOL)playIconSleep; // 图标上趴睡：sleep 尾段呼吸 loop
@property (nonatomic, readonly) BOOL isIdleState;
- (NSString *)iconPlayBlockReason; // nil=可演图标互动；否则返回阻塞原因（diag 用）
@property (nonatomic, readonly) NSString *debugStateKey;
@property (nonatomic, copy) void (^bubbleHandler)(NSString *text); // 自主动作偶尔配台词
@end

@implementation LCPetView {
    UIImageView *_poseView;
    NSString *_idlePose;
    NSTimeInterval _poseUntil;
    BOOL _idleStarted;
    NSMutableDictionary *_animCache; // name -> NSArray<UIImage*> 或 NSNull(缺失)
    NSString *_currentAnim;
    BOOL _animLooping;
    NSString *_stateKey;   // 当前状态动画标识（sleep/sick/idle/hungry…），防 intro 重播
    NSUInteger _animGen;   // 播放代次，作废过期的完成回调
    NSString *_lastIdleAct; // 上一件自主小事，防连续重复两次
    UIImageView *_fadeView; // 切换动画时旧帧交叉淡化层，防突然变姿势
    NSArray *_animFrames;   // 当前播放帧序列（算当前帧/恢复进度用）
    NSTimeInterval _animStartAt;
    double _animDuration;
    NSString *_lastPoseName; NSTimeInterval _lastPoseAt; // 防摸摸/开心重复触发同一动作
    BOOL _restorePending; // 新进程尚未首次读档：不播任何状态动画（防 init 先播 idle）
    BOOL _skipNextIntro;  // 恢复已持久化的 sleeping/sick：跳过 intro 直接尾段 loop
    CADisplayLink *_link; // 手动逐帧播放器（不用 animationImages，真机不播=PPT）
    double _animFPS; void (^_animThen)(void); NSInteger _animIdx;
}
+ (NSString *)assetPath:(NSString *)name {
    // 递归搜 assets 子目录（用户解压帧包常多一层文件夹，顶层找不到就走静态图=PPT）
    static NSMutableDictionary *index; static NSTimeInterval scannedAt;
    NSString *key = nil;
    for (NSString *ext in @[@"webp", @"png"]) {
        key = [NSString stringWithFormat:@"%@.%@", name, ext];
        if (index[key]) return index[key];
    }
    if (index && NSDate.date.timeIntervalSince1970 - scannedAt < 5) return nil;
    index = [NSMutableDictionary dictionary]; scannedAt = NSDate.date.timeIntervalSince1970;
    NSString *dir = [LCPetDir() stringByAppendingPathComponent:@"assets"];
    NSDirectoryEnumerator *en = [NSFileManager.defaultManager enumeratorAtPath:dir];
    for (NSString *rel in en) {
        NSString *base = rel.lastPathComponent;
        NSString *full = [dir stringByAppendingPathComponent:rel];
        NSString *old = index[base];
        if (!old) { index[base] = full; continue; }
        // 同名多份（旧帧在子文件夹、新帧在顶层）：顶层优先，其次修改时间新者。
        // 旧逻辑先到先得，枚举顺序不定=clean包覆盖了却仍播旧帧带白盘。
        NSUInteger depthNew = ((NSArray *)[rel componentsSeparatedByString:@"/"]).count;
        NSString *oldRel = [old substringFromIndex:dir.length + 1];
        NSUInteger depthOld = ((NSArray *)[oldRel componentsSeparatedByString:@"/"]).count;
        if (depthNew < depthOld) { index[base] = full; continue; }
        if (depthNew == depthOld) {
            NSDate *dn = [NSFileManager.defaultManager attributesOfItemAtPath:full error:NULL].fileModificationDate;
            NSDate *dold = [NSFileManager.defaultManager attributesOfItemAtPath:old error:NULL].fileModificationDate;
            if ([dn compare:dold] == NSOrderedDescending) index[base] = full;
        }
    }
    LCPetLog([NSString stringWithFormat:@"asset-index-%lu", (unsigned long)index.count]);
    for (NSString *ext in @[@"webp", @"png"]) {
        NSString *path = index[[NSString stringWithFormat:@"%@.%@", name, ext]];
        if (path) return path;
    }
    return nil;
}
+ (UIImage *)imageFromAsset:(NSString *)name {
    NSString *path = [self assetPath:name];
    UIImage *img = path ? [UIImage imageWithContentsOfFile:path] : nil;
    LCPetLog(img ? @"shiba-image-ok" : @"shiba-image-nil");
    return img;
}
// 帧动画：assets/anim_<name>_00.webp 起连续编号，探测到断号为止
- (NSArray *)framesForAnim:(NSString *)name {
    if (!_animCache) _animCache = [NSMutableDictionary dictionary];
    id cached = _animCache[name];
    if (cached) return cached == NSNull.null ? nil : cached;
    NSMutableArray *frames = [NSMutableArray array];
    for (int i = 0; i < 256; i++) {
        NSString *path = [LCPetView assetPath:
            [NSString stringWithFormat:@"anim_%@_%02d", name, i]];
        if (!path) break;
        UIImage *img = [UIImage imageWithContentsOfFile:path];
        if (!img) break;
        [frames addObject:img];
    }
    NSArray *result = frames.count >= 2 ? [frames copy] : nil;
    _animCache[name] = result ?: NSNull.null;
    LCPetLog(result ? [NSString stringWithFormat:@"anim-ok-%@-%lu", name,
                       (unsigned long)result.count]
                    : [NSString stringWithFormat:@"anim-missing-%@", name]);
    return result;
}
// 帧区间播放（intro/loop 分段，参考 OpenPets/Codex Pets 状态行）：
// from/to 为 0–1 比例（按实际帧数 clamp），fps 可调，pingPong 往返播减少接缝跳变，
// loop=NO 播完调 then（被新动画取代则作废）。帧缺失返回 NO。
- (BOOL)playAnim:(NSString *)name from:(double)from to:(double)to
             fps:(double)fps loop:(BOOL)loop pingPong:(BOOL)pingPong
            then:(void (^)(void))then {
    if (self.expression == LCPetExprEgg) return NO;
    NSArray *all = [self framesForAnim:name];
    if (!all) return NO;
    // 只保留 idle 和当前动画的帧缓存，防多组大帧占内存
    for (NSString *key in _animCache.allKeys)
        if (![key isEqualToString:@"idle"] && ![key isEqualToString:name])
            [_animCache removeObjectForKey:key];
    NSInteger n = (NSInteger)all.count;
    NSInteger a = MAX(0, MIN(n - 1, (NSInteger)(n * from)));
    NSInteger b = MAX(a + 1, MIN(n, (NSInteger)ceil(n * to)));
    NSMutableArray *frames = [[all subarrayWithRange:NSMakeRange(a, b - a)] mutableCopy];
    if (pingPong && frames.count > 2)
        for (NSInteger i = (NSInteger)frames.count - 2; i >= 1; i--)
            [frames addObject:frames[i]];
    double duration = frames.count / MAX(1.0, fps);
    NSUInteger gen = ++_animGen;
    // 交叉淡化：把当前帧放到淡化层，新动画在其下开始，0.15s 淡出旧帧，
    // 摸它/陪玩/开心不再硬切到举手帧。
    UIImage *curFrame = nil;
    if (_animFrames.count && _animDuration > 0 && !_poseView.hidden) {
        double el = NSDate.date.timeIntervalSince1970 - _animStartAt;
        double pos = _animLooping ? fmod(el, _animDuration) : MIN(el, _animDuration);
        NSInteger idx = MIN((NSInteger)_animFrames.count - 1,
                            (NSInteger)(pos / _animDuration * _animFrames.count));
        if (idx >= 0) curFrame = _animFrames[idx];
    }
    if (curFrame && _fadeView) {
        _fadeView.image = curFrame;
        _fadeView.frame = _poseView.frame;
        _fadeView.alpha = 1; _fadeView.hidden = NO;
        [self bringSubviewToFront:_fadeView];
        [UIView animateWithDuration:0.15 animations:^{ _fadeView.alpha = 0; }
            completion:^(BOOL done) { _fadeView.hidden = YES; }];
    }
    (void)gen;
    _currentAnim = [name copy];
    _animLooping = loop;
    _animFrames = [frames copy];
    _animFPS = MAX(1.0, fps);
    if (_link) _link.preferredFramesPerSecond = (NSInteger)MIN(30, MAX(8, _animFPS + 4));
    _animThen = [then copy];
    _animIdx = 0;
    _animStartAt = NSDate.date.timeIntervalSince1970;
    _animDuration = duration;
    _poseUntil = loop ? 0 : NSDate.date.timeIntervalSince1970 + duration;
    _poseView.hidden = NO;
    _poseView.image = frames.firstObject;
    [self startLink];
    return YES;
}
- (void)startLink {
    if (_link) return;
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(onFrameTick:)];
    // 省电：帧动画只有 4-12fps，displaylink 不必 60/120Hz 空转
    _link.preferredFramesPerSecond = (NSInteger)MIN(30, MAX(8, _animFPS + 4));
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)onFrameTick:(CADisplayLink *)link {
    if (!_animFrames.count || _animDuration <= 0) { [link invalidate]; _link = nil; return; }
    double el = NSDate.date.timeIntervalSince1970 - _animStartAt;
    if (!_animLooping && el >= _animDuration) {
        _poseView.image = _animFrames.lastObject;
        void (^then)(void) = _animThen; _animThen = nil;
        [link invalidate]; _link = nil;
        if (then) then();
        else if (NSDate.date.timeIntervalSince1970 >= _poseUntil) {
            _stateKey = nil; [self updateShibaLayers];
        }
        return;
    }
    double pos = _animLooping ? fmod(el, _animDuration) : el;
    NSInteger idx = MIN((NSInteger)_animFrames.count - 1,
                        (NSInteger)(pos * _animFPS));
    if (idx != _animIdx) { _animIdx = idx; _poseView.image = _animFrames[idx]; }
}
- (BOOL)playAnim:(NSString *)name loop:(BOOL)loop {
    return [self playAnim:name from:0 to:1 fps:8 loop:loop pingPong:loop then:nil];
}
- (BOOL)isIdleState { return [_stateKey isEqualToString:@"idle"]; }
- (NSString *)debugStateKey { return _stateKey ?: @"(nil)"; }
- (NSString *)iconPlayBlockReason {
    // 放宽：饿/脏/困/难过(stateKey=hungry/dirty/sick-for-sad/idle)也能演，
    // 只拦真正不该动的状态。旧版要求 expression Normal/Happy 且 stateKey==idle，
    // 任一数值偏低就永远不触发=用户看到的"一个都没出现"。
    if (_restorePending) return @"restore-pending";
    if (self.expression == LCPetExprEgg) return @"egg";
    if (self.expression == LCPetExprSleeping) return @"sleeping";
    if (self.expression == LCPetExprSick) return @"sick-or-sad-critical";
    if ([_stateKey isEqualToString:@"sleep"] || [_stateKey isEqualToString:@"egg"])
        return [@"stateKey-" stringByAppendingString:_stateKey];
    double remain = _poseUntil - NSDate.date.timeIntervalSince1970;
    if (remain > 0.5) return [NSString stringWithFormat:@"pose-playing-%.0fs", remain];
    return nil;
}
- (BOOL)playWalkFacingLeft:(BOOL)left {
    // 朝左水平翻转帧图层（不碰 petView.transform，拖动/呼吸互不打架）
    CGAffineTransform flip = left ? CGAffineTransformMakeScale(-1, 1)
                                  : CGAffineTransformIdentity;
    _poseView.transform = flip; _fadeView.transform = flip;
    _poseUntil = NSDate.date.timeIntervalSince1970 + 30; // 漫步期间不被状态刷新打断
    if ([_currentAnim isEqualToString:@"walk"] && _animLooping && _link)
        return YES; // 已在跑：只翻向，绝不每段重启帧序列（旧版每 waypoint 重播=腿不动滑行）
    if ([self playAnim:@"walk" from:0 to:1 fps:12 loop:YES pingPong:NO then:nil])
        return YES;
    // 素材未到：stand 帧往返 + overlay 位移，看起来像小步挪过去
    return [self playAnim:@"stand" from:0 to:1 fps:10 loop:YES pingPong:YES then:nil];
}
- (BOOL)playIconSleep {
    _poseUntil = NSDate.date.timeIntervalSince1970 + 120;
    return [self playAnim:@"sleep" from:0.82 to:1 fps:4 loop:YES pingPong:YES then:nil];
}
- (void)endWalkAndSit {
    _poseView.transform = CGAffineTransformIdentity;
    _fadeView.transform = CGAffineTransformIdentity;
    _poseUntil = 0;
    _stateKey = nil;
    [self updateShibaLayers]; // 回 idle 坐好
}
- (void)pauseAnim { [_link invalidate]; _link = nil; }
- (void)stopAnim {
    _animGen++; // 作废待执行的完成回调
    [_link invalidate]; _link = nil; _animThen = nil;
    _currentAnim = nil;
    _animLooping = NO;
    _animFrames = nil; _animDuration = 0;
    _stateKey = nil;
}
// overlay 被摘下/重新挂上、App 切回前台时 UIImageView 动画会被系统停掉或从头播；
// 按已播时长把帧序列旋转到当前进度续播，不重播 intro、不跳回第一帧。
- (void)resumeAnimIfNeeded {
    if (!_animFrames.count || _animDuration <= 0) return;
    _poseView.hidden = NO;
    if (!_link) [self startLink]; // 按 _animStartAt 算进度续播，不从头
}
- (UIImageView *)layerView:(NSString *)name {
    UIImageView *v = [[UIImageView alloc] initWithImage:[LCPetView imageFromAsset:name]];
    v.userInteractionEnabled = NO;
    v.contentMode = UIViewContentModeScaleToFill;
    v.hidden = YES;
    [self addSubview:v];
    return v;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        _weightScale = 1.0;
        // 整身多动作：pose_*.webp 外置在 Documents/LCPet/assets/
        _poseView = [[UIImageView alloc] initWithFrame:frame];
        _poseView.userInteractionEnabled = NO;
        _poseView.contentMode = UIViewContentModeScaleAspectFit;
        _poseView.hidden = YES;
        [self addSubview:_poseView];
        _fadeView = [[UIImageView alloc] initWithFrame:frame];
        _fadeView.userInteractionEnabled = NO;
        _fadeView.contentMode = UIViewContentModeScaleAspectFit;
        _fadeView.hidden = YES; _fadeView.alpha = 0;
        [self addSubview:_fadeView];
        _idlePose = @"sit";
        _restorePending = YES; // 等首次 refreshFromState 恢复存档状态后再播
        [self updateShibaLayers];
    }
    return self;
}
- (BOOL)isShibaImage {
    // 有帧动画或静态 pose 图就用图片形象，否则回退程序绘制
    if (self.expression == LCPetExprEgg) return NO;
    return [LCPetView assetPath:@"anim_idle_00"] != nil ||
           [LCPetView assetPath:@"pose_sit"] != nil;
}
- (void)place:(UIImageView *)v frame:(double *)f
       anchorX:(double)ax anchorY:(double)ay {
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    if (W <= 0 || H <= 0) return;
    v.layer.anchorPoint = CGPointMake((ax - f[0]) / f[2], (ay - f[1]) / f[3]);
    v.layer.bounds = CGRectMake(0, 0, W * f[2], H * f[3]);
    v.layer.position = CGPointMake(W * ax, H * ay);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    @try { [self layoutShibaLayers]; } @catch (NSException *e) {
        LCPetLog(@"shiba-layout-exception");
    }
}
- (void)layoutShibaLayers {
    _poseView.frame = self.bounds;
    _fadeView.frame = self.bounds;
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) [self resumeAnimIfNeeded]; // 重新挂上续播，不从头
}
- (void)startShibaIdle {
    if (_idleStarted) return;
    _idleStarted = YES;
    __strong LCPetView *strongSelf = self;
    __block void (^loop)(void) = nil;
    loop = ^{
        [strongSelf maybeIdleAct];
        // 白天 20–45 秒一件小事；夜里（23–6 点）45–90 秒，安静些
        double gap = LCPetIsNight() ? 45 + arc4random_uniform(46)
                                    : 20 + arc4random_uniform(26);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                       (int64_t)(gap * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), loop);
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                   (int64_t)((20 + arc4random_uniform(26)) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), loop);
}
// 待机自主小动作：现有帧区间组合，不加新素材。播完由播放器回调回 idle 循环。
// 仅 Normal/Happy、idle 状态、非一次性动作中、面板未开、未靠边隐藏时触发；
// 睡觉/生病/饿/脏/难过/困（expression 非 Normal/Happy）一律不触发。
- (void)maybeIdleAct {
    if (self.expression != LCPetExprNormal && self.expression != LCPetExprHappy) {
        LCPetLog([NSString stringWithFormat:@"idleact-skip expr=%ld stateKey=%@",
                  (long)self.expression, self.debugStateKey]); return;
    }
    if (![_stateKey isEqualToString:@"idle"]) {
        LCPetLog([NSString stringWithFormat:@"idleact-skip stateKey=%@", self.debugStateKey]);
        return;
    }
    if (NSDate.date.timeIntervalSince1970 < _poseUntil) return; // 一次性动作播放中
    if (LCPetManager.shared.panelOpen) return;
    UIView *overlay = self.superview;
    if (!overlay || overlay.hidden || !self.window) return;
    if ([[overlay valueForKey:@"docked"] boolValue]) return; // 靠边半隐藏时别演
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    BOOL happy = self.expression == LCPetExprHappy;
    // 加权随机：心情好多挥爪/跳，心情一般多张望/哈欠；同一动作不连着来两次
    BOOL night = LCPetIsNight();
    if (night && arc4random_uniform(2)) return; // 夜里少演，偶尔才动一下
    NSArray *acts = @[@"stand", @"wave", @"bark", @"jump", @"look", @"yawn", @"play"];
    // play=挠痒/喷嚏/翻肚皮（anim_play_*，素材未到自动跳过）；夜里哈欠权重翻倍
    int weights[7] = {3, happy ? 4 : 2, happy ? 3 : 2, happy ? 4 : 1,
                      happy ? 2 : 4, (happy ? 1 : 3) * (night ? 3 : 1), 3};
    int total = 0;
    for (int i = 0; i < 7; i++) if (![acts[i] isEqualToString:_lastIdleAct]) total += weights[i];
    int roll = (int)arc4random_uniform((uint32_t)total), pick = 0;
    for (int i = 0; i < 7; i++) {
        if ([acts[i] isEqualToString:_lastIdleAct]) continue;
        if (roll < weights[i]) { pick = i; break; }
        roll -= weights[i];
    }
    NSString *act = acts[pick];
    BOOL ok = NO;
    NSString *line = nil;
    int lineChance = 15; // 台词低频，别吵
    if ([act isEqualToString:@"stand"]) {
        ok = [self playAnim:@"stand" from:0 to:1 fps:12 loop:NO pingPong:NO then:nil];
        line = @"活动活动~";
    } else if ([act isEqualToString:@"wave"]) {
        // wave 段 64 帧：前段挥爪（与摸摸截短段一致）
        ok = [self playAnim:@"wave" from:0 to:0.375 fps:12 loop:NO pingPong:NO then:nil];
        line = @"嘿嘿~"; lineChance = 20;
    } else if ([act isEqualToString:@"bark"]) {
        // wave 中段张嘴汪汪两次
        ok = [self playAnim:@"wave" from:0.375 to:0.625 fps:12 loop:NO pingPong:NO then:nil];
        line = @"汪！"; lineChance = 50;
    } else if ([act isEqualToString:@"jump"]) {
        // wave 后段跳起落地
        ok = [self playAnim:@"wave" from:0.625 to:1 fps:12 loop:NO pingPong:NO then:nil];
        line = @"蹦！"; lineChance = 20;
    } else if ([act isEqualToString:@"look"]) {
        // idle 中段慢速往返，像转头张望
        ok = [self playAnim:@"idle" from:0.35 to:0.6 fps:6 loop:NO pingPong:YES then:nil];
        line = @"嗯？那边有什么？";
    } else if ([act isEqualToString:@"play"]) {
        ok = [self playAnim:@"play" from:0 to:1 fps:12 loop:NO pingPong:NO then:nil];
        line = @"嘿嘿，自己玩会儿~"; lineChance = 20;
        if (!ok) { _lastIdleAct = act; return; } // 素材未到跳过，不走静态图
    } else { // yawn：sleep 前段哈欠部分往返播，不趴下睡着
        ok = [self playAnim:@"sleep" from:0 to:0.22 fps:7 loop:NO pingPong:YES then:nil];
        line = @"伸个懒腰~"; lineChance = 40;
    }
    if (!ok) { // 帧缺失：退回旧的静态 pose 轮换，别傻坐着
        NSArray *poses = @[@"sit", @"stand", @"sit", @"bark", @"stand", @"wave"];
        _idlePose = poses[arc4random_uniform((uint32_t)poses.count)];
        _stateKey = nil;
        [self updateShibaLayers];
        return;
    }
    _lastIdleAct = act;
    if (line && self.bubbleHandler &&
        (int)arc4random_uniform(100) < lineChance)
        self.bubbleHandler(line);
}
- (void)showPose:(NSString *)name seconds:(double)sec {
    // 摸摸会经 refresh(变开心)+playPettingAnimation 两路触发同一 wave，
    // 0.6s 内同名动作只播一次，防重启到举手帧显得突然。
    NSTimeInterval nowTs = NSDate.date.timeIntervalSince1970;
    if ([name isEqualToString:_lastPoseName] && nowTs - _lastPoseAt < 0.6) return;
    _lastPoseName = [name copy]; _lastPoseAt = nowTs;
    // 一次性动作：intro 段一次 + 尾段有限循环，播完回状态动画；帧缺失回退静态 pose
    __strong LCPetView *strongSelf = self;
    if ([name isEqualToString:@"eat"] || [name isEqualToString:@"snack"]) {
        // 坐下+食盆段一次 → 咀嚼尾段往返约 3 秒 → 回 idle
        BOOL ok = [self playAnim:@"eat" from:0 to:0.5 fps:12 loop:NO pingPong:NO then:^{
            if ([strongSelf playAnim:@"eat" from:0.5 to:1 fps:8 loop:YES pingPong:YES then:nil]) {
                strongSelf->_poseUntil = NSDate.date.timeIntervalSince1970 + 3;
                NSUInteger gen = strongSelf->_animGen;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (strongSelf->_animGen != gen) return;
                    strongSelf->_poseUntil = 0;
                    strongSelf->_stateKey = nil;
                    [strongSelf updateShibaLayers];
                });
            }
        }];
        if (ok) return;
    } else if ([name isEqualToString:@"bath"]) {
        // 入浴段一次 → 扑水段播一遍 → 回 idle（不整段循环）
        BOOL ok = [self playAnim:@"bath" from:0 to:0.35 fps:12 loop:NO pingPong:NO then:^{
            [strongSelf playAnim:@"bath" from:0.35 to:1 fps:12 loop:NO pingPong:NO then:nil];
        }];
        if (ok) return;
    } else if ([name isEqualToString:@"sick"]) {
        // 已在生病状态循环就别重播趴下段；否则只播尾段弱动
        if ([_stateKey isEqualToString:@"sick"]) return;
        if ([self playAnim:@"sick" from:0.55 to:1 fps:4 loop:NO pingPong:YES then:nil]) return;
    } else if ([name isEqualToString:@"frisbee"] &&
               [self playAnim:@"frisbee" from:0 to:1 fps:12 loop:NO pingPong:NO then:nil]) {
        return; // 陪玩飞盘帧 anim_frisbee_*，缺失回退 wave 完整段
    } else {
        NSDictionary *animForPose = @{
            @"wave": @"wave", @"jump": @"wave", @"bark": @"wave", @"frisbee": @"wave",
        };
        NSString *anim = animForPose[name];
        if (anim) {
            // 从第 0 帧完整抬爪过程播起（交叉淡化在 playAnim 里），不截到举手帧。
            // wave/jump/bark 截前 24 帧约 3 秒；frisbee 陪玩播完整段（挥爪→汪汪→跳）。
            NSArray *frames = [self framesForAnim:anim];
            double to = [name isEqualToString:@"frisbee"] ? 1
                        : (frames ? MIN(1.0, 24.0 / frames.count) : 1);
            if ([self playAnim:anim from:0 to:to fps:12 loop:NO pingPong:NO then:nil]) return;
        }
    }
    // 帧缺失也别静态 pose=PPT：有 idle 帧就播 idle 动画兜底
    if ([self playAnim:@"idle" from:0 to:1 fps:8 loop:NO pingPong:YES then:nil]) return;
    UIImage *img = [LCPetView imageFromAsset:[@"pose_" stringByAppendingString:name]];
    if (!img) return;
    [self stopAnim];
    _poseView.image = img;
    _poseView.hidden = NO;
    _poseUntil = NSDate.date.timeIntervalSince1970 + sec;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((sec + 0.05) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (NSDate.date.timeIntervalSince1970 >= strongSelf->_poseUntil)
            [strongSelf updateShibaLayers];
    });
}
- (NSString *)poseForExpression {
    switch (self.expression) {
        case LCPetExprSleeping: case LCPetExprTired: return @"sleep";
        case LCPetExprSick: return @"sick";
        case LCPetExprHungry: return @"hungry";
        case LCPetExprDirty: case LCPetExprSad: return @"sad";
        case LCPetExprHappy: return @"wave";
        default: return _idlePose ?: @"sit";
    }
}
- (void)finishRestore {
    if (!_restorePending) return;
    _restorePending = NO;
    _skipNextIntro = YES; // 存档里已睡着/生病是恢复，不是新变化，不重播打哈欠/趴下
}
// 状态动画：intro 只播一次，之后只循环尾段（睡觉不再反复打哈欠趴下）。
// dirty 不借 sick 动画（脏≠病），走静态 sad；tired 未睡不躺下，走 idle。
- (NSString *)desiredStateKey {
    switch (self.expression) {
        case LCPetExprEgg: return @"egg";
        case LCPetExprSleeping: return @"sleep";
        case LCPetExprSick: case LCPetExprSad: return @"sick";
        case LCPetExprHungry: return @"hungry";
        case LCPetExprDirty: return @"dirty";
        default: return @"idle"; // Normal/Happy/Tired
    }
}
- (void)updateShibaLayers {
    if (_restorePending) return; // 首次读档前不播，避免先 idle 再切 sleeping 重播 intro
    NSString *key0 = [self desiredStateKey];
    BOOL skipIntro = _skipNextIntro &&
        ([key0 isEqualToString:@"sleep"] || [key0 isEqualToString:@"sick"]);
    if (skipIntro) _skipNextIntro = NO; // peek/idle 刷新不消耗恢复标记
    BOOL show = [self isShibaImage];
    _poseView.hidden = !show;
    if (!show) { [self stopAnim]; return; }
    // 一次性动作播放中不被状态刷新打断（睡着被喂食等播完再切新状态）
    if (NSDate.date.timeIntervalSince1970 < _poseUntil) return;
    NSString *key = [self desiredStateKey];
    if ([key isEqualToString:_stateKey]) { // 状态未变：续播当前进度，绝不重播 intro
        [self resumeAnimIfNeeded];
        return;
    }
    _stateKey = key;
    __strong LCPetView *strongSelf = self;
    BOOL ok = NO;
    if ([key isEqualToString:@"sleep"]) {
        if (skipIntro) { // 进程首次加载、存档已睡着：直接尾段呼吸 loop，不打哈欠
            ok = [self playAnim:@"sleep" from:0.82 to:1 fps:4 loop:YES pingPong:YES then:nil]; // 尾段呼吸，0.6 仍含趴下动作
        } else {
        // 本次会话新入睡：打哈欠趴下（前 60%）一次 → 尾段呼吸慢速往返循环
        ok = [self playAnim:@"sleep" from:0 to:0.82 fps:12 loop:NO pingPong:NO then:^{
            if (![[strongSelf desiredStateKey] isEqualToString:@"sleep"]) {
                strongSelf->_stateKey = nil; [strongSelf updateShibaLayers]; return;
            }
            [strongSelf playAnim:@"sleep" from:0.82 to:1 fps:4 loop:YES pingPong:YES then:nil];
        }];
        }
    } else if ([key isEqualToString:@"sick"]) {
        if (skipIntro) { // 恢复已生病状态：直接尾段弱动 loop，不重播趴下
            ok = [self playAnim:@"sick" from:0.55 to:1 fps:4 loop:YES pingPong:YES then:nil];
        } else {
        ok = [self playAnim:@"sick" from:0 to:0.55 fps:6 loop:NO pingPong:NO then:^{
            if (![[strongSelf desiredStateKey] isEqualToString:@"sick"]) {
                strongSelf->_stateKey = nil; [strongSelf updateShibaLayers]; return;
            }
            [strongSelf playAnim:@"sick" from:0.55 to:1 fps:4 loop:YES pingPong:YES then:nil];
        }];
        }
    } else if ([key isEqualToString:@"idle"]) {
        ok = [self playAnim:@"idle" from:0 to:1 fps:6 loop:YES pingPong:YES then:nil]; // idle 6fps 省电
    }
    if (!ok) { // 无帧动画（饿/脏或帧缺失）：静态 pose 兜底
        [self stopAnim];
        _stateKey = key; // stopAnim 清了 key，恢复防每秒重载静态图
        NSString *p = [self poseForExpression];
        UIImage *img = [LCPetView imageFromAsset:[@"pose_" stringByAppendingString:p]];
        if (img) { _poseView.image = img; _poseView.hidden = NO; }
        else if (![key isEqualToString:@"idle"]) // 静态图也缺：退回 idle 帧
            [self playAnim:@"idle" from:0 to:1 fps:8 loop:YES pingPong:YES then:nil];
    }
    [self setNeedsLayout];
}
- (void)playHeadShake { [self showPose:@"wave" seconds:1.6]; }
- (void)playExcitedWag { [self showPose:@"jump" seconds:1.2]; }
- (void)setExpression:(LCPetExpression)e {
    if (e == _expression) { [self updateShibaLayers]; return; } // refresh 同状态不重播
    BOOL restoring = _skipNextIntro; // 恢复状态不算新开心，不挥爪迎接
    BOOL becameHappy = !restoring && e == LCPetExprHappy && _expression != LCPetExprHappy;
    _expression = e; [self updateShibaLayers]; [self setNeedsDisplay];
    if (becameHappy) [self showPose:@"wave" seconds:1.6]; // 开心挥爪一遍回 idle
}
- (void)setSkin:(NSInteger)skin {
    (void)skin;
    if (_skin == LCPetSkinShiba && _stateKey) return; // refresh 反复 setSkin 不重启
    _skin = LCPetSkinShiba;
    [self updateShibaLayers]; [self setNeedsDisplay];
}
- (void)setBlinking:(BOOL)b {
    if (_blinking == b) return;
    _blinking = b; [self setNeedsDisplay]; // 眨眼只重绘程序绘制层，不碰帧动画
}
// Q版猫咪 / 柴犬：大头小身、腮红、大眼睛；表情与眨眼共用状态
- (void)qOval:(CGRect)r color:(UIColor *)c {
    [c setFill];
    [[UIBezierPath bezierPathWithOvalInRect:r] fill];
}
- (void)qTri:(CGPoint)a b:(CGPoint)b c:(CGPoint)c color:(UIColor *)color {
    [color setFill];
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:a]; [p addLineToPoint:b]; [p addLineToPoint:c]; [p closePath]; [p fill];
}
- (void)qLine:(CGPoint)a b:(CGPoint)b width:(CGFloat)width color:(UIColor *)c {
    [c setStroke];
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:a]; [p addLineToPoint:b];
    p.lineWidth = width; p.lineCapStyle = kCGLineCapRound; [p stroke];
}
- (void)qEyes:(CGFloat)w h:(CGFloat)h y:(CGFloat)y {
    UIColor *dark = [UIColor colorWithRed:0.16 green:0.10 blue:0.08 alpha:1];
    BOOL closed = self.blinking || self.expression == LCPetExprSleeping ||
                  self.expression == LCPetExprHappy;
    for (int side = 0; side < 2; side++) {
        CGFloat ex = side == 0 ? w * 0.35 : w * 0.65;
        if (self.expression == LCPetExprSick) {
            CGFloat r = w * 0.04;
            [self qLine:CGPointMake(ex-r,y-r) b:CGPointMake(ex+r,y+r) width:w*0.035 color:dark];
            [self qLine:CGPointMake(ex+r,y-r) b:CGPointMake(ex-r,y+r) width:w*0.035 color:dark];
        } else if (closed) {
            [dark setStroke];
            UIBezierPath *arc = [UIBezierPath bezierPath];
            CGFloat dir = self.expression == LCPetExprHappy ? -1 : 1;
            [arc moveToPoint:CGPointMake(ex - w*0.065, y)];
            [arc addQuadCurveToPoint:CGPointMake(ex + w*0.065, y)
                        controlPoint:CGPointMake(ex, y + dir * h * 0.055)];
            arc.lineWidth = w * 0.04; arc.lineCapStyle = kCGLineCapRound; [arc stroke];
        } else {
            [self qOval:CGRectMake(ex-w*0.055, y-h*0.075, w*0.11, h*0.15) color:dark];
            [self qOval:CGRectMake(ex-w*0.02, y-h*0.055, w*0.04, h*0.045) color:UIColor.whiteColor];
            [self qOval:CGRectMake(ex+w*0.015, y+h*0.025, w*0.022, h*0.025)
                  color:[UIColor colorWithWhite:1 alpha:0.85]];
        }
    }
}
- (void)qBlush:(CGFloat)w h:(CGFloat)h y:(CGFloat)y {
    UIColor *blush = [UIColor colorWithRed:1 green:0.62 blue:0.68 alpha:0.55];
    [self qOval:CGRectMake(w*0.14, y, w*0.16, h*0.07) color:blush];
    [self qOval:CGRectMake(w*0.70, y, w*0.16, h*0.07) color:blush];
}
- (void)drawQCat:(CGFloat)w h:(CGFloat)h {
    UIColor *cream = self.expression == LCPetExprSick
        ? [UIColor colorWithRed:0.86 green:0.90 blue:0.80 alpha:1]
        : [UIColor colorWithRed:1 green:0.90 blue:0.76 alpha:1];
    UIColor *orange = [UIColor colorWithRed:0.98 green:0.66 blue:0.36 alpha:1];
    UIColor *pink = [UIColor colorWithRed:1 green:0.62 blue:0.70 alpha:1];
    UIColor *dark = [UIColor colorWithRed:0.30 green:0.20 blue:0.14 alpha:1];
    // 尾巴（右侧弯起，橙色尖）
    [cream setStroke];
    UIBezierPath *tail = [UIBezierPath bezierPath];
    [tail moveToPoint:CGPointMake(w*0.72, h*0.86)];
    [tail addQuadCurveToPoint:CGPointMake(w*0.94, h*0.58)
                 controlPoint:CGPointMake(w*0.98, h*0.86)];
    tail.lineWidth = w * 0.13; tail.lineCapStyle = kCGLineCapRound; [tail stroke];
    [orange setStroke];
    UIBezierPath *tailTip = [UIBezierPath bezierPath];
    [tailTip moveToPoint:CGPointMake(w*0.93, h*0.66)];
    [tailTip addQuadCurveToPoint:CGPointMake(w*0.94, h*0.58)
                    controlPoint:CGPointMake(w*0.95, h*0.62)];
    tailTip.lineWidth = w * 0.13; tailTip.lineCapStyle = kCGLineCapRound; [tailTip stroke];
    // 小身体 + 肚皮 + 脚
    [self qOval:CGRectMake(w*0.28, h*0.70, w*0.44, h*0.26) color:cream];
    [self qOval:CGRectMake(w*0.39, h*0.76, w*0.22, h*0.17) color:UIColor.whiteColor];
    [self qOval:CGRectMake(w*0.24, h*0.90, w*0.20, h*0.08) color:cream];
    [self qOval:CGRectMake(w*0.56, h*0.90, w*0.20, h*0.08) color:cream];
    // 耳朵
    [self qTri:CGPointMake(w*0.14,h*0.34) b:CGPointMake(w*0.18,h*0.06) c:CGPointMake(w*0.42,h*0.22) color:cream];
    [self qTri:CGPointMake(w*0.86,h*0.34) b:CGPointMake(w*0.82,h*0.06) c:CGPointMake(w*0.58,h*0.22) color:cream];
    [self qTri:CGPointMake(w*0.20,h*0.29) b:CGPointMake(w*0.22,h*0.14) c:CGPointMake(w*0.36,h*0.22) color:pink];
    [self qTri:CGPointMake(w*0.80,h*0.29) b:CGPointMake(w*0.78,h*0.14) c:CGPointMake(w*0.64,h*0.22) color:pink];
    // 大头 + 脸颊毛
    [self qOval:CGRectMake(w*0.07, h*0.16, w*0.86, h*0.62) color:cream];
    [self qTri:CGPointMake(w*0.08,h*0.55) b:CGPointMake(w*0.01,h*0.66) c:CGPointMake(w*0.16,h*0.68) color:cream];
    [self qTri:CGPointMake(w*0.92,h*0.55) b:CGPointMake(w*0.99,h*0.66) c:CGPointMake(w*0.84,h*0.68) color:cream];
    // 额头条纹 + 头顶呆毛
    for (int i = -1; i <= 1; i++)
        [self qLine:CGPointMake(w*(0.50+i*0.09), h*0.20)
                  b:CGPointMake(w*(0.50+i*0.09), h*0.28) width:w*0.035 color:orange];
    [self qLine:CGPointMake(w*0.50,h*0.17) b:CGPointMake(w*0.46,h*0.08) width:w*0.03 color:cream];
    [self qLine:CGPointMake(w*0.53,h*0.17) b:CGPointMake(w*0.58,h*0.09) width:w*0.03 color:cream];
    [self qEyes:w h:h y:h*0.47];
    [self qBlush:w h:h y:h*0.56];
    // 鼻子 + ω 嘴 + 胡须
    [self qOval:CGRectMake(w*0.47, h*0.545, w*0.06, h*0.04) color:pink];
    [dark setStroke];
    for (int side = 0; side < 2; side++) {
        UIBezierPath *mouth = [UIBezierPath bezierPath];
        CGFloat x0 = side == 0 ? w*0.50 : w*0.50;
        CGFloat x1 = side == 0 ? w*0.42 : w*0.58;
        [mouth moveToPoint:CGPointMake(x0, h*0.585)];
        [mouth addQuadCurveToPoint:CGPointMake(x1, h*0.585)
                      controlPoint:CGPointMake((x0+x1)/2, h*0.635)];
        mouth.lineWidth = w * 0.028; mouth.lineCapStyle = kCGLineCapRound; [mouth stroke];
    }
    UIColor *whisker = [UIColor colorWithRed:0.55 green:0.42 blue:0.32 alpha:0.8];
    for (int i = 0; i < 3; i++) {
        CGFloat yy = h * (0.52 + i * 0.045);
        [self qLine:CGPointMake(w*0.20,yy) b:CGPointMake(w*0.04,yy-h*0.02) width:w*0.018 color:whisker];
        [self qLine:CGPointMake(w*0.80,yy) b:CGPointMake(w*0.96,yy-h*0.02) width:w*0.018 color:whisker];
    }
    // 红项圈 + 金铃铛
    [[UIColor colorWithRed:0.92 green:0.30 blue:0.32 alpha:1] setStroke];
    UIBezierPath *collar = [UIBezierPath bezierPath];
    [collar moveToPoint:CGPointMake(w*0.34, h*0.74)];
    [collar addQuadCurveToPoint:CGPointMake(w*0.66, h*0.74)
                   controlPoint:CGPointMake(w*0.50, h*0.82)];
    collar.lineWidth = w * 0.045; collar.lineCapStyle = kCGLineCapRound; [collar stroke];
    [self qOval:CGRectMake(w*0.465, h*0.765, w*0.07, h*0.07)
          color:[UIColor colorWithRed:1 green:0.80 blue:0.25 alpha:1]];
}
- (void)drawQShiba:(CGFloat)w h:(CGFloat)h {
    UIColor *orange = self.expression == LCPetExprSick
        ? [UIColor colorWithRed:0.82 green:0.78 blue:0.62 alpha:1]
        : [UIColor colorWithRed:0.97 green:0.62 blue:0.30 alpha:1];
    UIColor *cream = [UIColor colorWithRed:1 green:0.96 blue:0.89 alpha:1];
    UIColor *dark = [UIColor colorWithRed:0.22 green:0.14 blue:0.10 alpha:1];
    UIColor *pink = [UIColor colorWithRed:1 green:0.58 blue:0.64 alpha:1];
    // 卷尾巴（右侧圆圈）
    [orange setStroke];
    UIBezierPath *tail = [UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(w*0.76, h*0.62, w*0.22, h*0.22)];
    tail.lineWidth = w * 0.11; [tail stroke];
    [self qOval:CGRectMake(w*0.83, h*0.69, w*0.08, h*0.08) color:cream];
    // 小身体 + 肚皮 + 脚
    [self qOval:CGRectMake(w*0.27, h*0.70, w*0.46, h*0.26) color:orange];
    [self qOval:CGRectMake(w*0.38, h*0.75, w*0.24, h*0.18) color:cream];
    [self qOval:CGRectMake(w*0.23, h*0.90, w*0.20, h*0.08) color:cream];
    [self qOval:CGRectMake(w*0.57, h*0.90, w*0.20, h*0.08) color:cream];
    // 尖耳朵（深色耳尖 + 粉内耳）
    [self qTri:CGPointMake(w*0.13,h*0.36) b:CGPointMake(w*0.16,h*0.05) c:CGPointMake(w*0.43,h*0.21) color:orange];
    [self qTri:CGPointMake(w*0.87,h*0.36) b:CGPointMake(w*0.84,h*0.05) c:CGPointMake(w*0.57,h*0.21) color:orange];
    [self qTri:CGPointMake(w*0.20,h*0.30) b:CGPointMake(w*0.21,h*0.14) c:CGPointMake(w*0.36,h*0.21)
          color:[UIColor colorWithRed:0.45 green:0.24 blue:0.16 alpha:1]];
    [self qTri:CGPointMake(w*0.80,h*0.30) b:CGPointMake(w*0.79,h*0.14) c:CGPointMake(w*0.64,h*0.21)
          color:[UIColor colorWithRed:0.45 green:0.24 blue:0.16 alpha:1]];
    // 大头 + 白色脸颊/口鼻
    [self qOval:CGRectMake(w*0.06, h*0.15, w*0.88, h*0.63) color:orange];
    [self qOval:CGRectMake(w*0.16, h*0.42, w*0.68, h*0.36) color:cream];
    [self qOval:CGRectMake(w*0.30, h*0.50, w*0.40, h*0.26) color:UIColor.whiteColor];
    // 豆豆眉
    [self qOval:CGRectMake(w*0.27, h*0.34, w*0.13, h*0.055) color:cream];
    [self qOval:CGRectMake(w*0.60, h*0.34, w*0.13, h*0.055) color:cream];
    [self qEyes:w h:h y:h*0.47];
    [self qBlush:w h:h y:h*0.57];
    // 黑鼻子 + 笑嘴 + 舌头
    [self qOval:CGRectMake(w*0.455, h*0.545, w*0.09, h*0.06) color:dark];
    [self qOval:CGRectMake(w*0.475, h*0.552, w*0.03, h*0.02)
          color:[UIColor colorWithWhite:1 alpha:0.7]];
    [dark setStroke];
    UIBezierPath *mouth = [UIBezierPath bezierPath];
    [mouth moveToPoint:CGPointMake(w*0.50, h*0.605)];
    [mouth addQuadCurveToPoint:CGPointMake(w*0.40, h*0.62)
                  controlPoint:CGPointMake(w*0.45, h*0.66)];
    [mouth moveToPoint:CGPointMake(w*0.50, h*0.605)];
    [mouth addQuadCurveToPoint:CGPointMake(w*0.60, h*0.62)
                  controlPoint:CGPointMake(w*0.55, h*0.66)];
    mouth.lineWidth = w * 0.03; mouth.lineCapStyle = kCGLineCapRound; [mouth stroke];
    if (self.expression == LCPetExprHappy || self.expression == LCPetExprNormal ||
        self.expression == LCPetExprHungry)
        [self qOval:CGRectMake(w*0.465, h*0.635, w*0.07, h*0.09) color:pink];
    // 蓝围巾
    [[UIColor colorWithRed:0.25 green:0.55 blue:0.90 alpha:1] setStroke];
    UIBezierPath *scarf = [UIBezierPath bezierPath];
    [scarf moveToPoint:CGPointMake(w*0.32, h*0.74)];
    [scarf addQuadCurveToPoint:CGPointMake(w*0.68, h*0.74)
                  controlPoint:CGPointMake(w*0.50, h*0.83)];
    scarf.lineWidth = w * 0.055; scarf.lineCapStyle = kCGLineCapRound; [scarf stroke];
    [self qTri:CGPointMake(w*0.60,h*0.78) b:CGPointMake(w*0.70,h*0.78) c:CGPointMake(w*0.65,h*0.90)
          color:[UIColor colorWithRed:0.25 green:0.55 blue:0.90 alpha:1]];
}
- (void)drawRect:(CGRect)rect {
    static BOOL loggedDraw = NO;
    if (!loggedDraw) { loggedDraw = YES; LCPetLog(@"draw-begin"); }
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGFloat w = rect.size.width, h = rect.size.height;
    if ([self isShibaImage]) return; // 整身动作图已显示
    if (self.expression == LCPetExprEgg) {
        CGRect egg = CGRectMake(w * 0.24, h * 0.12, w * 0.52, h * 0.72);
        [[UIColor colorWithRed:0.98 green:0.94 blue:0.85 alpha:1] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:egg] fill];
        UIColor *spot = @[[UIColor colorWithRed:0.98 green:0.75 blue:0.55 alpha:0.9],
                          [UIColor colorWithRed:0.95 green:0.62 blue:0.35 alpha:0.9],
                          [UIColor colorWithRed:0.72 green:0.52 blue:0.38 alpha:0.9],
                          [UIColor colorWithRed:0.98 green:0.70 blue:0.78 alpha:0.9],
                          [UIColor colorWithRed:0.55 green:0.85 blue:0.55 alpha:0.9],
                          [UIColor colorWithRed:0.55 green:0.75 blue:0.90 alpha:0.9]][self.skin % LCPetSkinCount];
        [spot setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.34, h*0.30, w*0.16, h*0.13)] fill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.58, h*0.52, w*0.13, h*0.11)] fill];
        if (self.eggTaps > 0) { // 裂纹
            [[UIColor colorWithRed:0.45 green:0.38 blue:0.30 alpha:1] setStroke];
            UIBezierPath *crack = [UIBezierPath bezierPath];
            [crack moveToPoint:CGPointMake(w*0.38, h*0.30)];
            [crack addLineToPoint:CGPointMake(w*0.48, h*0.38)];
            [crack addLineToPoint:CGPointMake(w*0.44, h*0.46)];
            if (self.eggTaps > 1) {
                [crack addLineToPoint:CGPointMake(w*0.56, h*0.52)];
                [crack addLineToPoint:CGPointMake(w*0.52, h*0.60)];
            }
            crack.lineWidth = 2; [crack stroke];
        }
        return;
    }
    return; // 柴犬图片分层显示，不再程序绘制其他形象
    CGFloat sx = (CGFloat)self.weightScale;
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, w / 2, h / 2);
    CGContextScaleCTM(ctx, sx, 1.0);
    CGContextTranslateCTM(ctx, -w / 2, -h / 2);

    // 形象参数：配色 + 耳朵/特征形状，动画与表情系统共用
    NSInteger skin = self.skin % LCPetSkinCount;
    NSArray *bodyColors = @[
        [UIColor colorWithRed:0.99 green:0.85 blue:0.68 alpha:1], // 奶团猫 奶油
        [UIColor colorWithRed:0.96 green:0.66 blue:0.38 alpha:1], // 柴犬团子 橙
        [UIColor colorWithRed:0.72 green:0.52 blue:0.38 alpha:1], // 小熊 棕
        [UIColor colorWithRed:0.97 green:0.93 blue:0.94 alpha:1], // 垂耳兔 白
        [UIColor colorWithRed:0.55 green:0.85 blue:0.55 alpha:1], // 青蛙 绿
        [UIColor colorWithRed:0.82 green:0.86 blue:0.90 alpha:1]];// 小机器人 银灰
    NSArray *bellyColors = @[
        [UIColor colorWithRed:1 green:0.96 blue:0.90 alpha:1],
        [UIColor colorWithRed:1 green:0.97 blue:0.92 alpha:1],
        [UIColor colorWithRed:0.90 green:0.78 blue:0.62 alpha:1],
        [UIColor colorWithRed:1 green:0.98 blue:0.98 alpha:1],
        [UIColor colorWithRed:0.92 green:0.98 blue:0.85 alpha:1],
        [UIColor colorWithRed:0.65 green:0.78 blue:0.88 alpha:1]];
    UIColor *body = self.expression == LCPetExprSick
        ? [UIColor colorWithRed:0.78 green:0.86 blue:0.72 alpha:1] : bodyColors[skin];
    UIColor *dark = [UIColor colorWithRed:0.25 green:0.18 blue:0.14 alpha:1];
    UIColor *eyeColor = skin == LCPetSkinRobot
        ? [UIColor colorWithRed:0.15 green:0.85 blue:0.90 alpha:1] : dark;
    UIColor *innerEar = [UIColor colorWithRed:0.98 green:0.62 blue:0.62 alpha:1];

    // 耳朵 / 头顶特征
    [body setFill];
    if (skin == LCPetSkinCat || skin == LCPetSkinShiba) { // 尖耳
        for (int side = 0; side < 2; side++) {
            CGFloat ex = side == 0 ? w * 0.20 : w * 0.80;
            UIBezierPath *ear = [UIBezierPath bezierPath];
            [ear moveToPoint:CGPointMake(ex - w*0.10, h*0.30)];
            [ear addLineToPoint:CGPointMake(ex, h*0.06)];
            [ear addLineToPoint:CGPointMake(ex + w*0.10, h*0.30)];
            [ear closePath]; [ear fill];
            [innerEar setFill];
            UIBezierPath *inner = [UIBezierPath bezierPath];
            [inner moveToPoint:CGPointMake(ex - w*0.05, h*0.27)];
            [inner addLineToPoint:CGPointMake(ex, h*0.14)];
            [inner addLineToPoint:CGPointMake(ex + w*0.05, h*0.27)];
            [inner closePath]; [inner fill];
            [body setFill];
        }
    } else if (skin == LCPetSkinBear) { // 圆耳
        for (int side = 0; side < 2; side++) {
            CGFloat ex = side == 0 ? w * 0.18 : w * 0.82;
            [[UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(ex - w*0.11, h*0.10, w*0.22, h*0.22)] fill];
            [innerEar setFill];
            [[UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(ex - w*0.055, h*0.155, w*0.11, h*0.11)] fill];
            [body setFill];
        }
    } else if (skin == LCPetSkinRabbit) { // 垂耳（垂在身体两侧）
        for (int side = 0; side < 2; side++) {
            CGFloat ex = side == 0 ? w * 0.10 : w * 0.90;
            [[UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(ex - w*0.075, h*0.16, w*0.15, h*0.52)] fill];
            [innerEar setFill];
            [[UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(ex - w*0.035, h*0.24, w*0.07, h*0.36)] fill];
            [body setFill];
        }
    } else if (skin == LCPetSkinFrog) { // 眼睛鼓包
        for (int side = 0; side < 2; side++) {
            CGFloat ex = side == 0 ? w * 0.32 : w * 0.68;
            [[UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(ex - w*0.11, h*0.08, w*0.22, h*0.22)] fill];
            [[UIColor whiteColor] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(ex - w*0.085, h*0.105, w*0.17, h*0.17)] fill];
            [body setFill];
        }
    } else if (skin == LCPetSkinRobot) { // 天线 + 两侧耳罩
        [dark setStroke];
        UIBezierPath *antenna = [UIBezierPath bezierPath];
        [antenna moveToPoint:CGPointMake(w*0.50, h*0.20)];
        [antenna addLineToPoint:CGPointMake(w*0.50, h*0.08)];
        antenna.lineWidth = 3; antenna.lineCapStyle = kCGLineCapRound; [antenna stroke];
        [[UIColor systemRedColor] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(w*0.455, h*0.02, w*0.09, h*0.09)] fill];
        [body setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.06, h*0.38, w*0.10, h*0.20)] fill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.84, h*0.38, w*0.10, h*0.20)] fill];
    }
    // 身体与肚皮、脚
    [body setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.14, h*0.20, w*0.72, h*0.68)] fill];
    [(UIColor *)bellyColors[skin] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.32, h*0.55, w*0.36, h*0.30)] fill];
    [body setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.20, h*0.84, w*0.20, h*0.10)] fill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.60, h*0.84, w*0.20, h*0.10)] fill];
    // 各形象标志特征
    if (skin == LCPetSkinCat) { // 额头条纹
        [[UIColor colorWithRed:0.85 green:0.60 blue:0.38 alpha:0.9] setStroke];
        for (int i = -1; i <= 1; i++) {
            UIBezierPath *stripe = [UIBezierPath bezierPath];
            [stripe moveToPoint:CGPointMake(w*(0.50 + i*0.09), h*0.24)];
            [stripe addLineToPoint:CGPointMake(w*(0.50 + i*0.09), h*0.32)];
            stripe.lineWidth = 3; stripe.lineCapStyle = kCGLineCapRound; [stripe stroke];
        }
    } else if (skin == LCPetSkinShiba) { // 白口鼻 + 豆豆眉
        [[UIColor colorWithRed:1 green:0.97 blue:0.92 alpha:1] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.34, h*0.48, w*0.32, h*0.24)] fill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.29, h*0.32, w*0.09, h*0.05)] fill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.62, h*0.32, w*0.09, h*0.05)] fill];
        [dark setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.465, h*0.52, w*0.07, h*0.05)] fill];
    } else if (skin == LCPetSkinBear) { // 浅色口鼻 + 鼻子
        [[UIColor colorWithRed:0.90 green:0.78 blue:0.62 alpha:1] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.36, h*0.48, w*0.28, h*0.22)] fill];
        [dark setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.46, h*0.51, w*0.08, h*0.055)] fill];
    } else if (skin == LCPetSkinRabbit) { // 粉鼻子
        [innerEar setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.475, h*0.52, w*0.05, h*0.04)] fill];
    } else if (skin == LCPetSkinFrog) { // 鼻孔
        [dark setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.44, h*0.46, w*0.03, h*0.025)] fill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.53, h*0.46, w*0.03, h*0.025)] fill];
    } else if (skin == LCPetSkinRobot) { // 面部屏幕 + 胸口指示灯
        [[UIColor colorWithRed:0.13 green:0.20 blue:0.26 alpha:1] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.24, h*0.30, w*0.52, h*0.40)] fill];
        [[UIColor systemRedColor] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.40, h*0.76, w*0.06, h*0.06)] fill];
        [[UIColor systemYellowColor] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.47, h*0.76, w*0.06, h*0.06)] fill];
        [[UIColor systemGreenColor] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.54, h*0.76, w*0.06, h*0.06)] fill];
    }
    if (self.expression == LCPetExprDirty) {
        [[UIColor colorWithRed:0.45 green:0.35 blue:0.22 alpha:0.55] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.22, h*0.58, w*0.14, h*0.10)] fill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.66, h*0.36, w*0.12, h*0.09)] fill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.55, h*0.74, w*0.15, h*0.09)] fill];
    }
    // 腮红
    [[UIColor colorWithRed:0.98 green:0.55 blue:0.55 alpha:0.55] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.20, h*0.52, w*0.14, h*0.08)] fill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w*0.66, h*0.52, w*0.14, h*0.08)] fill];

    // 眼睛
    CGFloat eyeY = skin == LCPetSkinFrog ? h * 0.19 : h * 0.44;
    BOOL closed = self.blinking || self.expression == LCPetExprSleeping ||
                  self.expression == LCPetExprHappy;
    [eyeColor setStroke]; [eyeColor setFill];
    for (int side = 0; side < 2; side++) {
        CGFloat ex = skin == LCPetSkinFrog ? (side == 0 ? w * 0.32 : w * 0.68)
                                            : (side == 0 ? w * 0.36 : w * 0.64);
        if (self.expression == LCPetExprSick) { // × × 眼
            UIBezierPath *x = [UIBezierPath bezierPath];
            CGFloat r = w * 0.045;
            [x moveToPoint:CGPointMake(ex-r, eyeY-r)]; [x addLineToPoint:CGPointMake(ex+r, eyeY+r)];
            [x moveToPoint:CGPointMake(ex+r, eyeY-r)]; [x addLineToPoint:CGPointMake(ex-r, eyeY+r)];
            x.lineWidth = 2.5; x.lineCapStyle = kCGLineCapRound; [x stroke];
        } else if (closed) { // 眯眼弧线（开心向上弯，睡觉/眨眼向下弯）
            UIBezierPath *arc = [UIBezierPath bezierPath];
            CGFloat dir = self.expression == LCPetExprHappy ? -1 : 1;
            [arc moveToPoint:CGPointMake(ex - w*0.06, eyeY)];
            [arc addQuadCurveToPoint:CGPointMake(ex + w*0.06, eyeY)
                        controlPoint:CGPointMake(ex, eyeY + dir * h * 0.05)];
            arc.lineWidth = 3; arc.lineCapStyle = kCGLineCapRound; [arc stroke];
        } else {
            [[UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(ex - w*0.045, eyeY - h*0.055, w*0.09, h*0.11)] fill];
            [[UIColor whiteColor] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(ex - w*0.015, eyeY - h*0.04, w*0.03, h*0.035)] fill];
            [eyeColor setFill];
        }
    }
    // 嘴
    [eyeColor setStroke]; [eyeColor setFill];
    CGFloat mouthY = h * 0.58;
    UIBezierPath *mouth = [UIBezierPath bezierPath];
    mouth.lineWidth = 2.5; mouth.lineCapStyle = kCGLineCapRound;
    switch (self.expression) {
        case LCPetExprHungry: // 张嘴
            [[UIColor colorWithRed:0.55 green:0.25 blue:0.25 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(w*0.46, mouthY - h*0.02, w*0.08, h*0.07)] fill];
            break;
        case LCPetExprSad: case LCPetExprTired: // 下弯
            [mouth moveToPoint:CGPointMake(w*0.44, mouthY + h*0.03)];
            [mouth addQuadCurveToPoint:CGPointMake(w*0.56, mouthY + h*0.03)
                          controlPoint:CGPointMake(w*0.50, mouthY - h*0.03)];
            [mouth stroke]; break;
        case LCPetExprSick: { // 波浪嘴
            [mouth moveToPoint:CGPointMake(w*0.42, mouthY)];
            [mouth addQuadCurveToPoint:CGPointMake(w*0.50, mouthY)
                          controlPoint:CGPointMake(w*0.46, mouthY - h*0.03)];
            [mouth addQuadCurveToPoint:CGPointMake(w*0.58, mouthY)
                          controlPoint:CGPointMake(w*0.54, mouthY + h*0.03)];
            [mouth stroke]; break;
        }
        case LCPetExprSleeping: // 小圆嘴
            [[UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(w*0.475, mouthY - h*0.015, w*0.05, h*0.045)] stroke];
            break;
        default: // 微笑
            [mouth moveToPoint:CGPointMake(w*0.43, mouthY - h*0.01)];
            [mouth addQuadCurveToPoint:CGPointMake(w*0.57, mouthY - h*0.01)
                          controlPoint:CGPointMake(w*0.50, mouthY + h*0.05)];
            [mouth stroke]; break;
    }
    if (skin == LCPetSkinRabbit && self.expression != LCPetExprHungry) {
        [[UIColor whiteColor] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(w*0.47, mouthY + h*0.02, w*0.06, h*0.07)] fill];
    }
    CGContextRestoreGState(ctx);
}
@end

#pragma mark - 悬浮宠物（拖拽/靠边/摸摸动画/气泡/粒子）

@interface LCPetOverlayView : UIView
@property (nonatomic, strong) LCPetView *petView;
@property (nonatomic, strong) UILabel *bubble;
@property (nonatomic) BOOL docked;
@property (nonatomic, readonly) BOOL walking; // 跑动中：位置/alpha 单一来源，ensure 不抢写
@property (nonatomic) BOOL dockedLeft;
@property (nonatomic) double scale;
- (void)showBubble:(NSString *)text seconds:(NSTimeInterval)seconds;
- (void)spawnSymbols:(NSString *)symbol color:(UIColor *)color count:(int)count;
- (void)playPettingAnimation;
- (void)playActionAnimation:(LCPetAction)action;
- (void)refreshFromState:(const LCPetState *)s;
- (void)startIdle;
- (void)applyScale:(double)scale;
@property (nonatomic, strong) UIView *radialView; // 长按环形菜单（挂在 superview 上）
- (void)showRadialMenu;
- (void)hideRadialMenu;
- (void)playFarewell; // 送行：主页切 guest 前挥爪
- (void)playWelcome; // 迎接：回桌面在图标上挥爪+气泡
- (BOOL)placeForEntry; // 进入桌面：已随机摆在图标/Dock/文件夹位并处于对应姿势
- (void)startSceneWatch; // 面板关闭/回桌面恢复（幂等）
- (void)stopSceneWatch;  // 面板打开立刻停轮询，绝不与面板抢主线程
- (void)scheduleWalk;    // 幂等：ensure 自检兜底重启漫步调度
@end

@implementation LCPetOverlayView {
    NSTimer *_bubbleTimer, *_blinkTimer, *_hopTimer, *_peekTimer;
    CGPoint _panStartCenter; CGPoint _panStartTranslation;
    BOOL _dragging; NSTimeInterval _lastHeartAt; int _tapStreak;
    BOOL _walking; BOOL _walkScheduled; NSUInteger _iconGen;
    NSTimeInterval _lastTapAt;
    BOOL _idleStarted;
    NSTimer *_sceneTimer; // 桌面场景轮询：翻页/文件夹/编辑/多任务
    UIScrollView *_pageScroll; CGFloat _lastOffsetX; BOOL _surfing;
    BOOL _folderOpen; BOOL _editMode; NSTimeInterval _lastA11yScan;
    NSTimeInterval _lastScrollSearch; NSTimeInterval _walkWatchSince;
    BOOL _walkFirstDone;
    UIWindow *_multiWin; BOOL _onMultiWin;
    BOOL _dockGuard; BOOL _pillSleep; NSTimeInterval _lastWelcomeAt;
    BOOL _hostInteracting; __weak UIWindow *_monitoredWin;
}
- (BOOL)walking { return _walking; }
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        _bubble = [[UILabel alloc] initWithFrame:CGRectMake(5, 2, 150, 46)];
        _bubble.numberOfLines = 2;
        _bubble.textAlignment = NSTextAlignmentCenter;
        _bubble.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        _bubble.textColor = [UIColor colorWithRed:0.2 green:0.16 blue:0.12 alpha:1];
        _bubble.backgroundColor = [UIColor colorWithWhite:1 alpha:0.92];
        _bubble.layer.cornerRadius = 14; _bubble.clipsToBounds = YES;
        _bubble.alpha = 0;
        [self addSubview:_bubble];
        _petView = [[LCPetView alloc] initWithFrame:CGRectMake(38, 56, 84, 84)];
        _petView.backgroundColor = UIColor.clearColor;
        [self addSubview:_petView];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(onTap:)];
        [self addGestureRecognizer:tap]; // 不等双击判定，点按立即摸摸
        UITapGestureRecognizer *dbl = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(onDoubleTap:)];
        dbl.numberOfTapsRequired = 2;
        [self addGestureRecognizer:dbl];
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(onLongPress:)];
        lp.minimumPressDuration = 0.45;
        [self addGestureRecognizer:lp];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(onPan:)];
        [self addGestureRecognizer:pan];
    }
    return self;
}
// 只拦截宠物与气泡区域，其余触摸穿透到宿主 App
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    CGRect pet = CGRectInset(self.petView.frame, -4, -4); // 最小触摸区，不挡图标拖动
    if (CGRectContainsPoint(pet, point)) return self;
    if (self.bubble.alpha > 0.1 && CGRectContainsPoint(self.bubble.frame, point)) return self;
    return nil;
}
- (void)applyScale:(double)scale {
    scale = MAX(0.6, MIN(1.8, scale));
    self.scale = scale;
    CGPoint c = self.center;
    self.frame = CGRectMake(0, 0, 160 * scale, 150 * scale);
    if (c.x > 0 || c.y > 0) self.center = c;
    self.bubble.frame = CGRectMake(5 * scale, 2 * scale, 150 * scale, 46 * scale);
    self.bubble.font = [UIFont systemFontOfSize:13 * scale weight:UIFontWeightMedium];
    self.bubble.layer.cornerRadius = 14 * scale;
    CGFloat pet = 84 * scale;
    self.petView.frame = CGRectMake((160 * scale - pet) / 2, 56 * scale, pet, pet);
    [self.petView setNeedsDisplay];
}
- (void)startIdle {
    if (LCPetManager.shared.desktopOnlyHidesPet) return;
    if (_idleStarted) return; // 重复调用不重启呼吸/定时器（每次进App不从头演）
    _idleStarted = YES;
    // 不叠加呼吸缩放：帧动画本身有呼吸，再缩放=上下抖
    [self.petView.layer removeAnimationForKey:@"breathe"];
    [_blinkTimer invalidate];
    _blinkTimer = [NSTimer scheduledTimerWithTimeInterval:4.5 target:self
        selector:@selector(blink) userInfo:nil repeats:YES];
    [_hopTimer invalidate]; _hopTimer = nil; // 周期小跳=上下抖，取消
    // 待机自主小动作（站/挥爪/汪汪/跳/张望/哈欠），台词走气泡
    __weak LCPetOverlayView *weakSelf = self;
    self.petView.bubbleHandler = ^(NSString *text) {
        [weakSelf showBubble:text seconds:1.8];
    };
    [self.petView startShibaIdle];
    [self startSceneWatch];
    [self scheduleWalk];
    [self checkDaypartGreeting];
}
// 作息气泡：早上 7–9 点首次出现打招呼；23 点后困意提醒。各每天一次，不强制睡觉。
- (void)checkDaypartGreeting {
    if (LCPetManager.shared.desktopOnlyHidesPet || self.hidden) return;
    LCPetState s = LCPetManager.shared.state;
    if (s.sleeping || s.stage == LCPetStageEgg) return;
    NSInteger h = LCPetHourNow();
    NSString *kind = (h >= 7 && h < 9) ? @"morning" : (h >= 23 ? @"night" : nil);
    if (!kind) return;
    NSDateComponents *dc = [NSCalendar.currentCalendar
        components:NSCalendarUnitYear|NSCalendarUnitMonth|NSCalendarUnitDay
        fromDate:NSDate.date];
    NSString *key = [NSString stringWithFormat:@"%@-%ld-%ld-%ld", kind,
                     (long)dc.year, (long)dc.month, (long)dc.day];
    NSString *path = [LCPetDir() stringByAppendingPathComponent:@"daypart-greet.txt"];
    NSString *last = [NSString stringWithContentsOfFile:path
        encoding:NSUTF8StringEncoding error:NULL];
    if ([last isEqualToString:key]) return;
    [key writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [self showBubble:[kind isEqualToString:@"morning"]
        ? @"早上好呀！睡得好吗~" : @"有点困了…你也早点休息哦" seconds:2.8];
}
// 桌面漫步/图标互动调度：首次 30–60s（方便验证），之后 45–90s 一次尝试；
// 被 guard 拦下 15–30s 后重试（醒来/展开/关面板后很快补演），桌面 idle
// 且非睡/病/蛋/贴边时 1–3 分钟内必触发一次可见动作。每次决策写 diag。
- (void)scheduleWalk { [self scheduleWalkAfter:-1]; }
- (void)scheduleWalkAfter:(double)delay {
    if (_walkScheduled) return;
    _walkScheduled = YES;
    if (delay < 0)
        delay = _walkFirstDone ? 45 + arc4random_uniform(46)
                               : 30 + arc4random_uniform(31);
    LCPetLog([NSString stringWithFormat:@"iconplay-scheduled in=%.0fs first=%d",
              delay, !_walkFirstDone]);
    __weak LCPetOverlayView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(delay * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
            LCPetOverlayView *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_walkScheduled = NO;
            strongSelf->_walkFirstDone = YES;
            // 看门狗：_walking 卡死（如图标趴睡被 guard 打断没收尾）超 50s 强制收尾
            if (strongSelf->_walking) {
                NSTimeInterval now = NSDate.date.timeIntervalSince1970;
                if (!strongSelf->_walkWatchSince) strongSelf->_walkWatchSince = now;
                else if (now - strongSelf->_walkWatchSince > 35) {
                    LCPetLog(@"iconplay-watchdog-force-finish");
                    strongSelf->_walkWatchSince = 0;
                    [strongSelf finishIconPlay:strongSelf->_iconGen];
                }
            } else strongSelf->_walkWatchSince = 0;
            [strongSelf checkDaypartGreeting];
            BOOL played = [strongSelf maybeWalk];
            [strongSelf scheduleWalkAfter:played ? -1
                                         : 15 + arc4random_uniform(16)];
        });
}
// 桌面图标精确布局（用户授权写入）：iPhone 竖屏 4列x6行，各机型
// iconSize/sideInset/firstRowTop/rowPitch 实测值，按屏幕尺寸查表；
// 未知机型取宽度最近的机型按 across/down 缩放（同 personal 逻辑）。
typedef struct { double w, h, iconSize, sideInset, firstRowTop, rowPitch; } LCPetIconLayout;
static const LCPetIconLayout kLCPetIconLayouts[] = {
    {375, 667, 60, 28.00, 30,  86.00}, // SE 2/3
    {375, 812, 64, 24.67, 67,  95.00}, // 11 Pro, 12/13 mini
    {390, 844, 64, 28.00, 67,  98.00}, // 12/13/14/16e/17e, 12/13 Pro
    {393, 852, 64, 28.17, 80,  98.67}, // 14 Pro, 15, 15 Pro, 16
    {402, 874, 64, 30.17, 90, 100.33}, // 16 Pro, 17, 17 Pro
    {414, 896, 64, 33.00, 70, 102.50}, // 11, 11 Pro Max
    {420, 912, 68, 30.67, 96, 104.67}, // Air
    {428, 926, 68, 32.17, 72, 106.33}, // 12/13 Pro Max, 14 Plus
    {430, 932, 68, 33.00, 84, 106.67}, // 14 Pro Max, 15 Plus/Pro Max, 16 Plus
    {440, 956, 68, 35.00, 94, 108.67}, // 16/17 Pro Max
};
- (LCPetIconLayout)iconLayout {
    CGSize s = UIScreen.mainScreen.bounds.size;
    double w = MIN(s.width, s.height), h = MAX(s.width, s.height);
    const LCPetIconLayout *best = &kLCPetIconLayouts[0];
    for (NSUInteger i = 0; i < sizeof(kLCPetIconLayouts) / sizeof(kLCPetIconLayouts[0]); i++) {
        const LCPetIconLayout *l = &kLCPetIconLayouts[i];
        if (fabs(l->w - w) < 0.5 && fabs(l->h - h) < 0.5) return *l;
        if (fabs(l->w - w) < fabs(best->w - w)) best = l;
    }
    double across = w / best->w, down = h / best->h;
    LCPetIconLayout l = *best;
    l.iconSize *= MIN(across, down);
    l.sideInset *= across;
    l.firstRowTop *= down;
    l.rowPitch *= down;
    return l;
}
- (CGPoint)iconSlotCenterCol:(NSInteger)c row:(NSInteger)r {
    CGRect host = self.superview.bounds;
    LCPetIconLayout l = [self iconLayout];
    double colPitch = (host.size.width - l.sideInset * 2 - l.iconSize) / 3.0;
    return CGPointMake(l.sideInset + l.iconSize / 2 + colPitch * c,
                       l.firstRowTop + l.iconSize / 2 + l.rowPitch * r);
}
- (CGPoint)overlayCenterStandingOnSlotCol:(NSInteger)c row:(NSInteger)r {
    CGPoint slot = [self iconSlotCenterCol:c row:r];
    LCPetIconLayout l = [self iconLayout];
    CGFloat sc = MAX(0.6, self.scale);
    // petView 底边在 overlay 中心下方约65*scale，站图标顶轻压6pt
    // 首行站立 center≈21 头顶出屏被状态栏切（视频bug）：钳到>=120，首行改站图标下沿
    return CGPointMake(slot.x, MAX(120, slot.y - l.iconSize / 2 - 65 * sc + 6));
}
- (void)nearestSlotCol:(NSInteger *)oc row:(NSInteger *)orr {
    CGFloat best = 1e9; *oc = 0; *orr = 0;
    for (NSInteger r = 0; r < 6; r++) for (NSInteger c = 0; c < 4; c++) {
        CGPoint t = [self overlayCenterStandingOnSlotCol:c row:r];
        CGFloat d = hypot(t.x - self.center.x, t.y - self.center.y);
        if (d < best) { best = d; *oc = c; *orr = r; }
    }
}
- (BOOL)iconPlayGuardOK {
    return !self.hidden && self.superview && !self.docked && !_dragging &&
        !LCPetManager.shared.panelOpen && !LCPetManager.shared.desktopOnlyHidesPet &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}
// 抛物线跳到目标点，落点 squash；gen 作废被触摸打断的序列
- (void)hopToPoint:(CGPoint)target gen:(NSUInteger)gen done:(void (^)(void))done {
    CGPoint from = self.center;
    BOOL left = target.x < from.x;
    [self.petView playWalkFacingLeft:left];
    CAKeyframeAnimation *anim = [CAKeyframeAnimation animationWithKeyPath:@"position"];
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathMoveToPoint(path, NULL, from.x, from.y);
    CGFloat lift = MAX(36, hypot(target.x - from.x, target.y - from.y) * 0.45);
    CGPathAddQuadCurveToPoint(path, NULL, (from.x + target.x) / 2,
                              MIN(from.y, target.y) - lift, target.x, target.y);
    anim.path = path; CGPathRelease(path);
    anim.duration = 0.55;
    anim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.layer addAnimation:anim forKey:@"iconHop"];
    self.center = target;
    __weak LCPetOverlayView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.56 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        LCPetOverlayView *st = weakSelf;
        if (!st || st->_iconGen != gen || !st->_walking) return;
        [st squash:1.14 scaleY:0.84 rotation:0]; // 落点压一下
        if (done) done();
    });
}
- (void)finishIconPlay:(NSUInteger)gen {
    if (_iconGen != gen) return;
    _walking = NO; _dockGuard = NO; _pillSleep = NO;
    if (!self.docked) self.alpha = 1;
    self.petView.layer.mask = nil;
    self.petView.transform = CGAffineTransformIdentity;
    [self.petView endWalkAndSit];
}
- (BOOL)maybeWalk {
    NSString *why = nil;
    if (_walking) why = @"walking";
    else if (_dragging) why = @"dragging";
    else if (self.docked) why = @"docked";
    else if (self.hidden || !self.superview) why = @"hidden-or-no-superview";
    else if (LCPetManager.shared.panelOpen) why = @"panel-open";
    else if (LCPetManager.shared.desktopOnlyHidesPet) why = @"desktopOnly-hides";
    else if (self.radialView && !self.radialView.hidden) why = @"radial-open";
    else if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive)
        why = @"app-not-active";
    else why = [self.petView iconPlayBlockReason];
    if (why) {
        LCPetLog([NSString stringWithFormat:
            @"iconplay-decision skip reason=%@ expr=%ld stateKey=%@ docked=%d hidden=%d panel=%d",
            why, (long)self.petView.expression, self.petView.debugStateKey,
            self.docked, self.hidden, LCPetManager.shared.panelOpen]);
        return NO;
    }
    [self checkDaypartGreeting];
    _walking = YES;
    NSUInteger gen = ++_iconGen;
    __block NSInteger c, r; [self nearestSlotCol:&c row:&r];
    __weak LCPetOverlayView *weakSelf = self;
    uint32_t roll = arc4random_uniform(100);
    LCPetLog([NSString stringWithFormat:@"iconplay-decision play roll=%u expr=%ld stateKey=%@",
              roll, (long)self.petView.expression, self.petView.debugStateKey]);
    if (roll < 45) { // 长跑：只沿水平方向用腿跑（参考 shimeji/webmeji：walk 只做水平位移+朝向翻转，换行用跳跃，绝不竖直滑行）
        self.alpha = 1; // 跑动中不许半透明（贴边 alpha 残留）
        CGRect host = self.superview.bounds;
        CGFloat leftX = 60, rightX = host.size.width - 60;
        // 路线=一串水平段 (y, x终点)；段间 y 不同则先跳过去再跑
        NSMutableArray *segs = [NSMutableArray array];
        uint32_t route = arc4random_uniform(3);
        if (route == 0) { // 沿图标行来回跑 3-4 行（避开首行：站首行头顶出屏）
            NSInteger r0 = 1 + arc4random_uniform(3);
            NSInteger rows = 3 + arc4random_uniform(2);
            for (NSInteger i = 0; i < rows; i++) {
                NSInteger rr = MIN(5, r0 + i);
                CGFloat y = [self overlayCenterStandingOnSlotCol:0 row:rr].y;
                [segs addObject:[NSValue valueWithCGPoint:CGPointMake(i % 2 ? leftX : rightX, y)]];
                [segs addObject:[NSValue valueWithCGPoint:CGPointMake(i % 2 ? rightX : leftX, y)]];
            }
        } else if (route == 1) { // 沿屏幕下沿（Dock 上方）来回跑 2-3 趟
            CGFloat y = host.size.height - 215;
            NSInteger trips = 2 + arc4random_uniform(2);
            for (NSInteger i = 0; i < trips * 2; i++)
                [segs addObject:[NSValue valueWithCGPoint:CGPointMake(i % 2 ? leftX : rightX, y)]];
        } else { // 绕桌面跑：上沿(状态栏下安全区)->右列行->下沿->左列行，全水平段+跳换行
            CGFloat topY = MAX(175, [self overlayCenterStandingOnSlotCol:0 row:1].y);
            CGFloat botY = host.size.height - 215;
            CGFloat midY = [self overlayCenterStandingOnSlotCol:0 row:3].y;
            NSArray *pts = @[[NSValue valueWithCGPoint:CGPointMake(rightX, topY)],
                             [NSValue valueWithCGPoint:CGPointMake(leftX, topY)],
                             [NSValue valueWithCGPoint:CGPointMake(rightX, midY)],
                             [NSValue valueWithCGPoint:CGPointMake(leftX, midY)],
                             [NSValue valueWithCGPoint:CGPointMake(rightX, botY)],
                             [NSValue valueWithCGPoint:CGPointMake(leftX, botY)]];
            NSInteger start = arc4random_uniform(2);
            for (NSInteger i = 0; i < 6; i++) [segs addObject:pts[(start + i) % 6]];
        }
        LCPetLog([NSString stringWithFormat:@"iconplay-longrun route=%u segs=%lu",
                  route, (unsigned long)segs.count]);
        __block NSUInteger idx = 0;
        __block void (^runStep)(void) = nil;
        runStep = ^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            if (idx >= segs.count || ![st iconPlayGuardOK] || st->_hostInteracting) {
                [st finishIconPlay:gen]; return;
            }
            CGPoint target = [segs[idx++] CGPointValue];
            target.x = MAX(50, MIN(target.x, host.size.width - 50));
            target.y = MAX(120, MIN(target.y, host.size.height - 170)); // 头不许出屏/进状态栏
            // 换行：先抛物线跳到新行同侧，再水平跑；不竖直滑
            if (fabs(target.y - st.center.y) > 30) {
                CGPoint jumpTo = CGPointMake(st.center.x, target.y);
                idx--; // 跳完再跑这一段
                [st hopToPoint:jumpTo gen:gen done:^{ runStep(); }];
                return;
            }
            CGFloat dist = fabs(target.x - st.center.x);
            if (dist < 30) { runStep(); return; }
            [st.petView playWalkFacingLeft:target.x < st.center.x];
            // 步态同步：walk 帧步频约1.8步/s、步幅约36pt => 约65pt/s；旧105pt/s=滑行
            double dur = dist / 65.0;
            [UIView animateWithDuration:dur delay:0
                options:UIViewAnimationOptionCurveLinear |
                        UIViewAnimationOptionBeginFromCurrentState
                animations:^{ st.center = CGPointMake(target.x, st.center.y); }
                completion:^(BOOL fin) {
                    // 被打断(fin=NO)也要收尾/续跑，旧版只认 fin=YES 会卡死 _walking
                    if (st->_iconGen == gen) runStep();
                }];
        };
        runStep();
    } else if (roll < 54) { // 图标上趴睡一会儿，醒来跳下
        NSInteger sc2 = arc4random_uniform(4), sr2 = 1 + arc4random_uniform(5);
        [self hopToPoint:[self overlayCenterStandingOnSlotCol:sc2 row:sr2] gen:gen done:^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            if (![st.petView playIconSleep]) { [st finishIconPlay:gen]; return; }
            [st spawnSymbols:@"Z" color:[UIColor systemIndigoColor] count:3];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)((15 + arc4random_uniform(16)) * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                LCPetOverlayView *st2 = weakSelf;
                if (!st2 || st2->_iconGen != gen) return;
                if (![st2 iconPlayGuardOK]) { [st2 finishIconPlay:gen]; return; }
                CGPoint down = st2.center; down.y += 70; // 跳下图标
                CGRect host = st2.superview.bounds;
                down.y = MIN(down.y, host.size.height - 160); // 避开 Dock
                [st2 hopToPoint:down gen:gen done:^{ [st2 finishIconPlay:gen]; }];
            });
        }];
    } else if (roll < 66) { // 钻进“文件夹”被挤扁，挣扎几秒挤出来
        CGPoint slot = [self iconSlotCenterCol:c row:r];
        [self hopToPoint:slot gen:gen done:^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            [UIView animateWithDuration:0.35 animations:^{
                st.petView.transform = CGAffineTransformMakeScale(0.55, 0.38);
            }];
            CAKeyframeAnimation *wig = [CAKeyframeAnimation
                animationWithKeyPath:@"transform.rotation.z"];
            wig.values = @[@0, @0.18, @-0.18, @0.14, @-0.14, @0.1, @-0.1, @0];
            wig.duration = 2.4;
            [st.petView.layer addAnimation:wig forKey:@"squeezeWiggle"];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCPetOverlayView *st2 = weakSelf;
                if (!st2 || st2->_iconGen != gen) return;
                [UIView animateWithDuration:0.5 delay:0 usingSpringWithDamping:0.35
                    initialSpringVelocity:8 options:0 animations:^{
                        st2.petView.transform = CGAffineTransformIdentity;
                    } completion:nil];
                CGPoint out = [st2 overlayCenterStandingOnSlotCol:c row:r];
                [st2 hopToPoint:out gen:gen done:^{ [st2 finishIconPlay:gen]; }];
            });
        }];
    } else if (roll < 78) { // Dock守卫：坐进 Dock 像第五个图标，点它开面板
        CGRect host = self.superview.bounds;
        LCPetIconLayout l = [self iconLayout];
        NSInteger dc = arc4random_uniform(4);
        CGPoint slot = [self iconSlotCenterCol:dc row:5];
        // Dock 在屏幕底部：图标中心约底边上 52pt，宠物坐在 Dock 顶边
        CGPoint target = CGPointMake(slot.x, host.size.height - 96 - 65 * MAX(0.6, self.scale) + l.iconSize / 2);
        [self hopToPoint:target gen:gen done:^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            st->_dockGuard = YES;
            [st finishIconPlay:gen]; st->_dockGuard = YES; // finish 会清标记，恢复
            [st showBubble:@"我在这守着！" seconds:1.8];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCPetOverlayView *st3 = weakSelf; if (st3) st3->_dockGuard = NO;
            });
        }];
    } else if (roll < 89) { // 搜索胶囊：趴底部搜索条上睡觉，点它跳开
        CGRect host = self.superview.bounds;
        CGPoint target = CGPointMake(host.size.width / 2,
            host.size.height - 150 - 65 * MAX(0.6, self.scale));
        [self hopToPoint:target gen:gen done:^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            if (![st.petView playIconSleep]) { [st finishIconPlay:gen]; return; }
            st->_pillSleep = YES;
            [st spawnSymbols:@"Z" color:[UIColor systemIndigoColor] count:3];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)((20 + arc4random_uniform(21)) * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                LCPetOverlayView *st2 = weakSelf;
                if (!st2 || st2->_iconGen != gen || !st2->_pillSleep) return;
                st2->_pillSleep = NO;
                CGPoint up = st2.center; up.y -= 90;
                [st2 hopToPoint:up gen:gen done:^{ [st2 finishIconPlay:gen]; }];
            });
        }];
    } else { // 躲图标后探头：下半身渐隐，只露上半身上下探
        [self hopToPoint:[self overlayCenterStandingOnSlotCol:c row:r] gen:gen done:^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            CAGradientLayer *mask = [CAGradientLayer layer];
            mask.frame = st.petView.bounds;
            mask.colors = @[(id)UIColor.blackColor.CGColor,
                            (id)UIColor.blackColor.CGColor,
                            (id)UIColor.clearColor.CGColor];
            mask.locations = @[@0, @0.45, @0.62];
            st.petView.layer.mask = mask;
            CAKeyframeAnimation *peek = [CAKeyframeAnimation
                animationWithKeyPath:@"transform.translation.y"];
            CGFloat ph = st.petView.bounds.size.height;
            peek.values = @[@0, @(ph * 0.32), @(ph * 0.32), @0, @(ph * 0.32), @0];
            peek.keyTimes = @[@0, @0.25, @0.45, @0.65, @0.85, @1];
            peek.duration = 3.2;
            [st.petView.layer addAnimation:peek forKey:@"iconPeek"];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(3.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCPetOverlayView *st2 = weakSelf;
                if (!st2 || st2->_iconGen != gen) return;
                st2.petView.layer.mask = nil;
                [st2 finishIconPlay:gen];
            });
        }];
    }
    return YES;
}

#pragma mark 桌面场景互动（送行迎接/文件夹/多任务/编辑/翻页冲浪）
- (void)playFarewell {
    LCPetState fs = LCPetManager.shared.state;
    if (self.docked || _dragging || fs.sleeping || fs.sick || fs.stage == LCPetStageEgg) return;
    [self.petView showPose:@"wave" seconds:1.2];
    self.bubble.text = @"去吧，我在这等你~"; // showBubble 有仅桌面守卫，送行时直设
    [UIView animateWithDuration:0.15 animations:^{ self.bubble.alpha = 1; }];
}
- (void)playWelcome {
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    LCPetState ws = LCPetManager.shared.state;
    if (now - _lastWelcomeAt < 20 || self.docked || _dragging || _walking ||
        ws.sleeping || ws.sick || ws.stage == LCPetStageEgg) return;
    _lastWelcomeAt = now;
    if (![self iconPlayGuardOK]) return;
    _walking = YES; NSUInteger gen = ++_iconGen;
    NSInteger c, r; [self nearestSlotCol:&c row:&r];
    __weak LCPetOverlayView *weakSelf = self;
    [self hopToPoint:[self overlayCenterStandingOnSlotCol:c row:r] gen:gen done:^{
        LCPetOverlayView *st = weakSelf;
        if (!st || st->_iconGen != gen) return;
        [st.petView showPose:@"wave" seconds:1.6];
        [st showBubble:@"回来啦！" seconds:2];
        [st spawnSymbols:@"♥" color:[UIColor systemPinkColor] count:3];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(1.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf finishIconPlay:gen];
        });
    }];
}
- (BOOL)placeForEntry {
    // 像它一直在桌面生活：进来时已在某处，不播移动过程。睡着=趴图标睡姿。
    if (!self.superview || _dragging) {
        LCPetLog([NSString stringWithFormat:@"entry-place skip superview=%d dragging=%d docked=%d",
                  self.superview != nil, _dragging, self.docked]);
        return NO;
    }
    if (self.docked) { self.docked = NO; self.alpha = 1; } // 贴边也要换位，旧版直接 return=永远右边
    _iconGen++; _walking = NO; _dockGuard = NO; _pillSleep = NO;
    [self.layer removeAllAnimations];
    self.petView.layer.mask = nil;
    self.petView.transform = CGAffineTransformIdentity;
    LCPetState st = LCPetManager.shared.state;
    uint32_t roll = arc4random_uniform(100);
    CGRect host = self.superview.bounds;
    if (roll < 55) { // 随机图标槽位顶部（含首行）
        NSInteger c = arc4random_uniform(4), r = arc4random_uniform(6);
        self.center = [self overlayCenterStandingOnSlotCol:c row:r];
    } else if (roll < 68) { // Dock 区坐着
        CGFloat sc = MAX(0.6, self.scale);
        self.center = CGPointMake(host.size.width * (0.2 + 0.15 * arc4random_uniform(5)),
                                  host.size.height - 95 - 65 * sc + 6);
        _dockGuard = YES;
    } else if (roll < 85) { // 文件夹位：槽位中心探头（下半渐隐）
        NSInteger c = arc4random_uniform(4), r = arc4random_uniform(6);
        CGPoint slot = [self iconSlotCenterCol:c row:r];
        CGFloat sc = MAX(0.6, self.scale);
        self.center = CGPointMake(slot.x, slot.y - 20 * sc);
        CAGradientLayer *mask = [CAGradientLayer layer];
        mask.frame = self.petView.bounds;
        mask.colors = @[(id)UIColor.whiteColor.CGColor, (id)UIColor.whiteColor.CGColor,
                        (id)UIColor.clearColor.CGColor];
        mask.locations = @[@0.0, @0.55, @0.8];
        self.petView.layer.mask = mask;
    } else { // 屏幕各处空地坐着（左右中下随机）
        CGFloat sc = MAX(0.6, self.scale);
        self.center = CGPointMake(host.size.width * (0.15 + 0.07 * arc4random_uniform(11)),
            host.size.height * (0.25 + 0.05 * arc4random_uniform(11)) - 40 * sc);
    }
    if (st.sleeping || st.critical) [self.petView playIconSleep];
    else [self.petView endWalkAndSit];
    LCPetLog([NSString stringWithFormat:@"entry-place roll=%u center=%.0f,%.0f sleeping=%d",
              roll, self.center.x, self.center.y, st.sleeping]);
    return YES;
}
- (void)startSceneWatch {
    if (_sceneTimer) return;
    // 0.30s 足够跟翻页/小窗；旧 0.12s+全树遍历把主线程占满=设置页卡死
    _sceneTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self
        selector:@selector(pollScene) userInfo:nil repeats:YES];
}
- (void)stopSceneWatch {
    [_sceneTimer invalidate]; _sceneTimer = nil;
    _surfing = NO; _pageScroll = nil; _lastScrollSearch = 0; _lastOffsetX = 0;
    if (!_walking) self.petView.transform = CGAffineTransformIdentity;
}
- (UIScrollView *)findPageScrollIn:(UIView *)v depth:(int)depth budget:(int *)budget {
    if (!v || depth > 6 || *budget <= 0) return nil;
    (*budget)--; // 限量：SwiftUI 树可达数千节点，绝不全遍历
    if ([v isKindOfClass:UIScrollView.class]) {
        UIScrollView *sv = (UIScrollView *)v;
        if (sv.pagingEnabled && sv.contentSize.width > sv.bounds.size.width * 1.2 &&
            sv.bounds.size.width > 200)
            return sv;
    }
    for (UIView *sub in v.subviews) {
        if (*budget <= 0) break;
        UIScrollView *found = [self findPageScrollIn:sub depth:depth + 1 budget:budget];
        if (found) return found;
    }
    return nil;
}
// 无障碍扫描（尽力）：文件夹打开有「关闭文件夹」/modal，编辑模式有删除徽标/完成
- (void)scanA11y:(id)el depth:(int)depth count:(int *)count
      folder:(BOOL *)folder edit:(BOOL *)edit {
    if (!el || depth > 5 || *count >= 120) return;
    (*count)++;
    NSString *label = nil;
    @try { label = [el accessibilityLabel]; } @catch (NSException *e) {}
    if (label.length) {
        if ([label containsString:@"关闭文件夹"] ||
            [label containsString:@"Close folder"]) *folder = YES;
        if ([label hasPrefix:@"删除"] || [label containsString:@"移除应用"] ||
            [label isEqualToString:@"完成"]) *edit = YES;
    }
    @try {
        SEL modalSel = @selector(accessibilityViewIsModal);
        if ([el respondsToSelector:modalSel] &&
            ((BOOL (*)(id, SEL))[el methodForSelector:modalSel])(el, modalSel))
            *folder = YES;
    } @catch (NSException *e) {}
    NSArray *kids = nil;
    @try { kids = [el accessibilityElements]; } @catch (NSException *e) {}
    if (!kids.count && [el isKindOfClass:UIView.class])
        kids = ((UIView *)el).subviews;
    for (id k in kids) {
        if (*count >= 120 || (*folder && *edit)) break;
        [self scanA11y:k depth:depth + 1 count:count folder:folder edit:edit];
    }
}
// 被动监听宿主长按拖动（拖图标/编辑模式）：不取消宿主触摸，只让宠物躲开+停轮询
- (void)installHostTouchMonitor {
    UIWindow *home = LCPetHomeWindowCached();
    if (!home || home == _monitoredWin) return;
    _monitoredWin = home;
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(onHostLongPress:)];
    lp.minimumPressDuration = 0.35;
    lp.cancelsTouchesInView = NO;
    lp.delaysTouchesBegan = NO;
    lp.delaysTouchesEnded = NO;
    [home addGestureRecognizer:lp];
}
- (void)onHostLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan ||
        g.state == UIGestureRecognizerStateChanged) {
        if (!_hostInteracting) {
            _hostInteracting = YES;
            [self stopWalk]; // 停跑动/互动，让出主线程与触摸
            LCPetLog(@"host-interact-begin pause-scans");
        }
        // 触摸点靠近宠物就躲到对侧，不挡图标落点
        CGPoint p = [g locationInView:self.superview];
        if (hypot(p.x - self.center.x, p.y - self.center.y) < 150 && !self.docked) {
            CGRect host = self.superview.bounds;
            CGPoint away = CGPointMake(p.x < host.size.width / 2
                ? host.size.width - 60 : 60, self.center.y);
            [UIView animateWithDuration:0.3 animations:^{ self.center = away; }];
        }
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled ||
               g.state == UIGestureRecognizerStateFailed) {
        _hostInteracting = NO;
        LCPetLog(@"host-interact-end resume-scans");
    }
}
- (void)pollScene {
    [self installHostTouchMonitor];
    if (_hostInteracting) return; // 用户拖图标/编辑中：暂停一切扫描轮询，绝不抢主线程
    UIView *multiView = LCPetMultitaskView();
    if (!self.superview || self.docked || _dragging ||
        LCPetManager.shared.panelOpen) return;
    if ((self.hidden || LCPetManager.shared.desktopOnlyHidesPet) && !multiView) return;
    if (multiView && self.hidden) self.hidden = NO; // 小窗出现即露面坐边
    UIWindow *home = LCPetHomeWindowCached();
    if (!home) return;
    // 翻页冲浪：分页 offset 变化时宠物跟随位移+倾斜。找不到分页 scroll 时
    // 负缓存 10s（旧版每 0.12s 全树递归找=主线程饱和、设置页滑不动）。
    if (!_pageScroll || !_pageScroll.window) {
        NSTimeInterval nowS = NSDate.date.timeIntervalSince1970;
        if (nowS - _lastScrollSearch >= 10) {
            _lastScrollSearch = nowS;
            int budget = 250;
            _pageScroll = [self findPageScrollIn:home depth:0 budget:&budget];
        }
    }
    if (_pageScroll) {
        CGFloat off = _pageScroll.contentOffset.x;
        CGFloat delta = off - _lastOffsetX;
        if ((_pageScroll.isDragging || _pageScroll.isDecelerating) &&
            fabs(delta) > 0.5 && fabs(delta) < 200) { // 只在真滑动时算冲浪
            _surfing = YES;
            if (!_walking) { // 站在桌面/图标上被页面带着走
                CGPoint c = self.center;
                c.x -= delta * 0.92;
                CGRect host = self.superview.bounds;
                c.x = MAX(50, MIN(c.x, host.size.width - 50));
                self.center = c;
            }
            if (!_walking) { // 跑动中 transform 归跑动，冲浪不抢
                CGFloat tilt = MAX(-0.3, MIN(0.3, -delta / 60.0));
                self.petView.transform = CGAffineTransformMakeRotation(tilt);
            }
        } else if (_surfing && !_pageScroll.isDragging && !_pageScroll.isDecelerating) {
            _surfing = NO;
            [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.5
                initialSpringVelocity:4 options:0 animations:^{
                    self.petView.transform = CGAffineTransformIdentity;
                } completion:nil];
        }
        _lastOffsetX = off;
    }
    // 多任务小窗：坐上边框、跟随移动缩放、关窗掉落（视图检测见 LCPetMultitaskView）
    if (multiView && !_walking) {
        CGRect mf = [multiView convertRect:multiView.bounds toView:self.superview];
        CGPoint target = CGPointMake(mf.origin.x + mf.size.width * 0.75,
            mf.origin.y - 65 * MAX(0.6, self.scale) + 8);
        if (!_onMultiWin) { _onMultiWin = YES; _multiWin = multiView.window;
            _walking = YES; NSUInteger gen = ++_iconGen;
            __weak LCPetOverlayView *weakSelf = self;
            LCPetLog([NSString stringWithFormat:@"multitask sit target=%.0f,%.0f", target.x, target.y]);
            [self hopToPoint:target gen:gen done:^{
                LCPetOverlayView *st = weakSelf; if (!st) return;
                [st finishIconPlay:gen]; st->_onMultiWin = YES; }];
            [self showBubble:@"坐这看风景~" seconds:1.8];
        } else if (hypot(target.x - self.center.x, target.y - self.center.y) > 4) {
            // 1s 轮询+线性动画平滑跟随，不必高频扫描
            [UIView animateWithDuration:0.9 delay:0
                options:UIViewAnimationOptionCurveLinear |
                        UIViewAnimationOptionBeginFromCurrentState
                animations:^{ self.center = target; } completion:nil];
        }
    } else if (_onMultiWin && !multiView) {
        _onMultiWin = NO; _multiWin = nil;
        LCPetLog(@"multitask closed drop");
        CGPoint down = self.center; down.y += 110; // 窗口关了掉下来
        CGRect host = self.superview.bounds;
        down.y = MIN(down.y, host.size.height - 170);
        _walking = YES; NSUInteger gen = ++_iconGen;
        __weak LCPetOverlayView *weakSelf = self;
        [self hopToPoint:down gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
        [self showBubble:@"哎哟！" seconds:1.5];
    }
    // 文件夹/编辑模式无障碍扫描：默认关。LC 桌面不是 SpringBoard，
    // 「关闭文件夹/删除徽标」标签本就扫不到，旧版 0.6s 一扫纯烧主线程。
    // 如需实验改 YES：5s 一次、深度5、上限120节点。
    static const BOOL kLCPetA11yScanEnabled = NO;
    if (!kLCPetA11yScanEnabled) return;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - _lastA11yScan < 5) return;
    _lastA11yScan = now;
    BOOL folder = NO, edit = NO; int count = 0;
    [self scanA11y:home depth:0 count:&count folder:&folder edit:&edit];
    if (folder && !_folderOpen && !_walking) {
        _folderOpen = YES;
        CGRect host = self.superview.bounds;
        CGPoint center = CGPointMake(host.size.width / 2, host.size.height * 0.46);
        _walking = YES; NSUInteger gen = ++_iconGen;
        __weak LCPetOverlayView *weakSelf = self;
        [self hopToPoint:center gen:gen done:^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            [UIView animateWithDuration:0.3 animations:^{
                st.petView.transform = CGAffineTransformMakeScale(0.6, 0.42);
            }];
            CAKeyframeAnimation *wig = [CAKeyframeAnimation
                animationWithKeyPath:@"transform.rotation.z"];
            wig.values = @[@0, @0.16, @-0.16, @0.12, @-0.12, @0];
            wig.duration = 1.2; wig.repeatCount = HUGE_VALF;
            [st.petView.layer addAnimation:wig forKey:@"folderSqueeze"];
            [st showBubble:@"挤死我啦！" seconds:2];
            st->_walking = NO; // 保持挤压直到文件夹关闭/触摸
        }];
    } else if (!folder && _folderOpen) {
        _folderOpen = NO;
        [self.petView.layer removeAnimationForKey:@"folderSqueeze"];
        [UIView animateWithDuration:0.5 delay:0 usingSpringWithDamping:0.35
            initialSpringVelocity:8 options:0 animations:^{
                self.petView.transform = CGAffineTransformIdentity;
            } completion:nil];
        CGPoint out = self.center; out.y -= 120; // 关文件夹被弹出来
        _walking = YES; NSUInteger gen = ++_iconGen;
        __weak LCPetOverlayView *weakSelf = self;
        [self hopToPoint:out gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
        [self showBubble:@"呼，出来啦！" seconds:1.8];
    }
    if (edit && !_editMode) {
        _editMode = YES;
        CAKeyframeAnimation *jig = [CAKeyframeAnimation
            animationWithKeyPath:@"transform.rotation.z"];
        jig.values = @[@-0.05, @0.05, @-0.05];
        jig.duration = 0.28; jig.repeatCount = HUGE_VALF;
        [self.petView.layer addAnimation:jig forKey:@"editJiggle"];
        if (!_walking) { // 躲到边上看
            _walking = YES; NSUInteger gen = ++_iconGen;
            NSInteger c, r; [self nearestSlotCol:&c row:&r];
            __weak LCPetOverlayView *weakSelf = self;
            [self hopToPoint:[self overlayCenterStandingOnSlotCol:(c < 2 ? 3 : 0) row:r]
                gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
        }
        [self showBubble:@"图标在抖，我也抖！" seconds:1.8];
    } else if (!edit && _editMode) {
        _editMode = NO;
        [self.petView.layer removeAnimationForKey:@"editJiggle"];
    }
}
- (void)stopWalk { // 用户触摸立即停（含图标互动），停在当前位置坐好
    _dockGuard = NO; _pillSleep = NO; _onMultiWin = NO;
    [self.petView.layer removeAnimationForKey:@"folderSqueeze"];
    if (_folderOpen) { _folderOpen = NO;
        self.petView.transform = CGAffineTransformIdentity; }
    if (!_walking) return;
    _walking = NO;
    _iconGen++; // 作废图标互动后续序列
    CALayer *pres = self.layer.presentationLayer;
    if (pres) self.center = pres.position;
    [self.layer removeAllAnimations];
    [self.petView.layer removeAnimationForKey:@"squeezeWiggle"];
    [self.petView.layer removeAnimationForKey:@"iconPeek"];
    [self.petView.layer removeAnimationForKey:@"folderSqueeze"];
    _folderOpen = NO;
    self.petView.layer.mask = nil;
    self.petView.transform = CGAffineTransformIdentity;
    [self.petView endWalkAndSit];
}
- (void)blink {
    if (self.hidden || !self.window || self.docked) return; // 贴边/隐藏不眨眼省电
    if (self.petView.expression == LCPetExprSleeping) return;
    self.petView.blinking = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.13 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ self.petView.blinking = NO; });
}
- (void)maybeHop {
    LCPetState s = LCPetManager.shared.state;
    if (s.sleeping || s.sick || s.stage == LCPetStageEgg) return;
    if (s.mood < 60 || arc4random_uniform(2)) return;
    [self hop];
}
- (void)hop {
    CAKeyframeAnimation *hop = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.y"];
    hop.values = @[@0, @-14, @0]; hop.keyTimes = @[@0, @0.45, @1];
    hop.duration = 0.45;
    [self.petView.layer addAnimation:hop forKey:@"hop"];
}
- (void)showBubble:(NSString *)text seconds:(NSTimeInterval)seconds {
    if (LCPetManager.shared.desktopOnlyHidesPet) return;
    self.bubble.text = text;
    [UIView animateWithDuration:0.2 animations:^{ self.bubble.alpha = 1; }];
    [_bubbleTimer invalidate];
    _bubbleTimer = [NSTimer scheduledTimerWithTimeInterval:seconds target:self
        selector:@selector(hideBubble) userInfo:nil repeats:NO];
}
- (void)hideBubble {
    [UIView animateWithDuration:0.3 animations:^{ self.bubble.alpha = 0; }];
}
- (void)spawnSymbols:(NSString *)symbol color:(UIColor *)color count:(int)count {
    for (int i = 0; i < count; i++) {
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 26, 26)];
        l.text = symbol; l.textColor = color;
        l.font = [UIFont systemFontOfSize:16 + arc4random_uniform(10)];
        l.textAlignment = NSTextAlignmentCenter;
        CGFloat x = (55 + arc4random_uniform(50)) * MAX(0.6, self.scale);
        l.center = CGPointMake(x, (70 + arc4random_uniform(30)) * MAX(0.6, self.scale));
        l.alpha = 0;
        [self addSubview:l];
        NSTimeInterval delay = i * 0.09;
        [UIView animateWithDuration:0.25 delay:delay options:0
            animations:^{ l.alpha = 1; } completion:nil];
        [UIView animateWithDuration:1.1 delay:delay options:UIViewAnimationOptionCurveEaseOut
            animations:^{
                l.center = CGPointMake(l.center.x + (arc4random_uniform(41) - 20),
                                       l.center.y - 55 - arc4random_uniform(25));
                l.alpha = 0;
                l.transform = CGAffineTransformMakeRotation((arc4random_uniform(41) - 20) * M_PI / 180.0);
            } completion:^(BOOL done) { [l removeFromSuperview]; }];
    }
}
- (void)squash:(CGFloat)scaleX scaleY:(CGFloat)scaleY rotation:(CGFloat)rot {
    [UIView animateWithDuration:0.12 animations:^{
        self.petView.transform = CGAffineTransformConcat(
            CGAffineTransformMakeScale(scaleX, scaleY),
            CGAffineTransformMakeRotation(rot));
    } completion:^(BOOL done) {
        [UIView animateWithDuration:0.45 delay:0
            usingSpringWithDamping:0.35 initialSpringVelocity:6 options:0
            animations:^{ self.petView.transform = CGAffineTransformIdentity; }
            completion:nil];
    }];
}
- (void)playPettingAnimation {
    LCPetState s = LCPetManager.shared.state;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    _tapStreak = (now - _lastTapAt < 0.8) ? _tapStreak + 1 : 1;
    _lastTapAt = now;
    if (s.stage == LCPetStageEgg) {
        [self squash:1.08 scaleY:0.92 rotation:0.06];
        return;
    }
    if (_tapStreak >= 6) { // 戳太快：摇头躲一下，不扣数值
        _tapStreak = 0;
        CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"transform.rotation.z"];
        shake.values = @[@0, @0.14, @-0.14, @0.08, @0];
        shake.duration = 0.4;
        [self.petView.layer addAnimation:shake forKey:@"shake"];
        [self.petView playHeadShake];
        [self showBubble:@"轻一点啦～" seconds:1.6];
        return;
    }
    if (s.sleeping) { // 睡觉时轻轻动，不吵醒
        [self squash:1.03 scaleY:0.97 rotation:0.02];
        [self spawnSymbols:@"♥" color:[UIColor systemPinkColor] count:2];
        [self showBubble:@"Zzz…（蹭了蹭）" seconds:1.8];
        return;
    }
    if (s.critical || s.sick) {
        [self squash:1.04 scaleY:0.96 rotation:-0.03];
        [self spawnSymbols:@"♥" color:[UIColor systemPinkColor] count:2];
        [self showBubble:@"有点不舒服…陪陪我" seconds:2.2];
        return;
    }
    [self squash:1.12 scaleY:0.88 rotation:(arc4random_uniform(2) ? 0.07 : -0.07)];
    [self.petView playHeadShake];
    [self spawnSymbols:@"♥" color:[UIColor systemPinkColor] count:4];
    static NSArray *lines;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lines = @[@"嘿嘿，舒服～", @"再摸摸嘛", @"最喜欢你啦",
                                      @"呼噜呼噜…", @"心情变好了！"]; });
    [self showBubble:lines[arc4random_uniform((uint32_t)lines.count)] seconds:1.8];
}
- (void)playActionAnimation:(LCPetAction)action {
    switch (action) {
        case LCPetActionMeal: case LCPetActionSnack:
            [self.petView showPose:(action == LCPetActionMeal ? @"eat" : @"snack") seconds:3];
            [self squash:1.06 scaleY:0.94 rotation:0];
            [self spawnSymbols:@"●" color:[UIColor systemOrangeColor] count:5];
            [self showBubble:action == LCPetActionMeal ? @"啊呜啊呜，好吃！" : @"甜甜的！" seconds:2];
            break;
        case LCPetActionPlay:
            [self.petView showPose:@"frisbee" seconds:2.5]; // 完整段，不再叠jump硬切
            [self hop];
            [self spawnSymbols:@"★" color:[UIColor systemYellowColor] count:6];
            [self showBubble:@"再来一次！" seconds:2];
            break;
        case LCPetActionBath:
            [self.petView showPose:@"bath" seconds:3];
            [self squash:1.08 scaleY:0.92 rotation:0.05];
            [self spawnSymbols:@"○" color:[UIColor systemTealColor] count:8];
            [self showBubble:@"泡泡浴，香香的～" seconds:2];
            break;
        case LCPetActionClean:
            [self.petView showPose:@"wave" seconds:2];
            [self spawnSymbols:@"✦" color:[UIColor systemGreenColor] count:5];
            [self showBubble:@"干净啦，谢谢！" seconds:2];
            break;
        case LCPetActionSleepWake: {
            LCPetState s = LCPetManager.shared.state;
            [self showBubble:s.sleeping ? @"晚安…Zzz" : @"睡醒啦！" seconds:2];
            if (s.sleeping) [self spawnSymbols:@"Z" color:[UIColor systemIndigoColor] count:3];
            break;
        }
        case LCPetActionMedicine:
            [self.petView showPose:@"sick" seconds:2.5];
            [self squash:0.96 scaleY:1.04 rotation:0];
            [self spawnSymbols:@"✚" color:[UIColor systemGreenColor] count:4];
            [self showBubble:@"苦苦的…但好多了" seconds:2.2];
            break;
    }
}
- (void)refreshFromState:(const LCPetState *)s {
    self.petView.skin = LCPetManager.shared.skin;
    self.petView.eggTaps = s->eggTaps;
    self.petView.weightScale = 0.9 + (s->weight - 10) / 110.0 * 0.35; // 10→0.9, 120→1.25
    LCPetExpression e = LCPetExprNormal;
    if (s->stage == LCPetStageEgg) e = LCPetExprEgg;
    else if (s->critical) e = LCPetExprSick; // 重病优先于睡姿，要让用户看见需救治
    else if (s->sleeping) e = LCPetExprSleeping; // 睡着优先睡姿，普通生病不盖过睡眠
    else if (s->sick) e = LCPetExprSick;
    else if (s->fullness < 25) e = LCPetExprHungry;
    else if (s->cleanliness < 25) e = LCPetExprDirty;
    else if (s->energy < 25) e = LCPetExprTired;
    else if (s->mood < 30) e = LCPetExprSad;
    else if (s->mood >= 75) e = LCPetExprHappy;
    [self.petView finishRestore]; // 紧贴 expression 前：恢复的 sleeping/sick 跳 intro
    self.petView.expression = e;
    [self.petView setNeedsDisplay];
}
#pragma mark 手势
- (void)onTap:(UITapGestureRecognizer *)g {
    if (_dockGuard) { // Dock守卫点它开面板
        _dockGuard = NO; [self stopWalk]; [self hideRadialMenu];
        [LCPetManager.shared showPanel]; return;
    }
    if (_pillSleep) { // 搜索胶囊上被吵醒，跳开
        _pillSleep = NO; [self stopWalk];
        CGPoint up = self.center; up.y -= 90; up.x += arc4random_uniform(2) ? 60 : -60;
        _walking = YES; NSUInteger gen = ++_iconGen;
        __weak LCPetOverlayView *weakSelf = self;
        [self hopToPoint:up gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
        [self showBubble:@"唔…被吵醒了" seconds:1.6];
        return;
    }
    [self stopWalk];
    [self hideRadialMenu];
    if (self.docked) [self undock];
    [LCPetManager.shared petTouched];
}
- (void)onDoubleTap:(UITapGestureRecognizer *)g {
    [self stopWalk];
    [self hideRadialMenu];
    [LCPetManager.shared showPanel]; // 双击仍开完整面板
}
- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    [self stopWalk];
    if (LCPetManager.shared.desktopOnlyHidesPet) return;
    if (self.radialView && !self.radialView.hidden) { [self hideRadialMenu]; return; }
    if (self.docked) [self undock];
    [self showRadialMenu];
}
// 扇形照顾菜单：无背景、无文字，纯 SF Symbols 图标；
// 宠物在右半屏朝左展开、左半屏朝右，上下贴边时扇面竖直夹取。
- (void)showRadialMenu {
    UIView *host = self.superview;
    if (!host) return;
    [self hideRadialMenu];
    UIView *backdrop = [[UIView alloc] initWithFrame:host.bounds];
    backdrop.backgroundColor = UIColor.clearColor; // 无背景，仅收点击
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(onRadialBackdropTap:)];
    [backdrop addGestureRecognizer:tap];
    [host addSubview:backdrop];
    self.radialView = backdrop;
    CGPoint c = CGPointMake(self.frame.origin.x + self.petView.center.x,
                            self.frame.origin.y + self.petView.center.y);
    BOOL rightSide = c.x > host.bounds.size.width / 2;
    // 扇面中心角：右半屏朝左(pi)，左半屏朝右(0)；贴上下边时向内偏
    double center = rightSide ? M_PI : 0;
    if (c.y < 170) center += rightSide ? -0.5 : 0.5;
    if (c.y > host.bounds.size.height - 170) center += rightSide ? 0.5 : -0.5;
    double spread = M_PI * 0.95; // 约171度扇面，8个图标
    CGFloat btn = 40, radius = 72;
    NSArray *items = @[
        @[@"fork.knife", @"喂食", @(LCPetActionMeal)],
        @[@"birthday.cake", @"零食", @(LCPetActionSnack)],
        @[@"circle.dotted", @"陪玩", @(LCPetActionPlay)],
        @[@"bathtub", @"洗澡", @(LCPetActionBath)],
        @[@"trash", @"清理", @(LCPetActionClean)],
        @[@"moon.zzz", @"睡觉", @(LCPetActionSleepWake)],
        @[@"cross.case", @"吃药", @(LCPetActionMedicine)],
        @[@"gearshape", @"设置", @(-1)]];
    for (NSUInteger i = 0; i < items.count; i++) {
        double ang = center - spread / 2 + spread * i / (items.count - 1);
        CGPoint target = CGPointMake(c.x + radius * cos(ang), c.y + radius * sin(ang));
        target.x = MAX(btn/2+4, MIN(target.x, host.bounds.size.width - btn/2 - 4));
        target.y = MAX(btn/2+4, MIN(target.y, host.bounds.size.height - btn/2 - 4));
        // 纯图标：无毛玻璃背景、无文字标签，大图标+轻阴影
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.frame = CGRectMake(0, 0, btn, btn);
        b.center = c;
        UIImage *icon = [UIImage systemImageNamed:items[i][0]];
        if (icon) {
            if (@available(iOS 13.0, *)) {
                UIImageSymbolConfiguration *cfg =
                    [UIImageSymbolConfiguration configurationWithPointSize:22
                        weight:UIImageSymbolWeightSemibold];
                icon = [icon imageByApplyingSymbolConfiguration:cfg] ?: icon;
            }
            [b setImage:icon forState:UIControlStateNormal];
        } else [b setTitle:@"🐾" forState:UIControlStateNormal];
        b.tintColor = [UIColor labelColor];
        b.layer.shadowColor = UIColor.blackColor.CGColor;
        b.layer.shadowOpacity = 0.35; b.layer.shadowRadius = 4;
        b.layer.shadowOffset = CGSizeMake(0, 1);
        b.tag = [items[i][2] integerValue];
        [b addTarget:self action:@selector(onRadialButton:)
            forControlEvents:UIControlEventTouchUpInside];
        b.alpha = 0;
        b.transform = CGAffineTransformMakeScale(0.3, 0.3);
        [backdrop addSubview:b];
        [UIView animateWithDuration:0.35 delay:i * 0.03
            usingSpringWithDamping:0.65 initialSpringVelocity:6 options:0
            animations:^{ b.center = target; b.alpha = 1;
                          b.transform = CGAffineTransformIdentity; }
            completion:nil];
    }
}
- (void)hideRadialMenu {
    if (!self.radialView) return;
    UIView *v = self.radialView;
    self.radialView = nil;
    [UIView animateWithDuration:0.18 animations:^{ v.alpha = 0; }
        completion:^(BOOL done) { [v removeFromSuperview]; }];
}
- (void)onRadialBackdropTap:(UITapGestureRecognizer *)g { [self hideRadialMenu]; }
- (void)onRadialButton:(UIButton *)b {
    NSInteger act = b.tag;
    [self hideRadialMenu];
    if (act < 0) [LCPetManager.shared showPanel]; // 设置=完整面板
    else [LCPetManager.shared performAction:act];
}
- (void)onPan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.superview];
    if (g.state == UIGestureRecognizerStateBegan) {
        [self stopWalk];
        _dragging = NO; _panStartCenter = self.center; _panStartTranslation = t;
        return;
    }
    if (g.state == UIGestureRecognizerStateChanged) {
        CGFloat dist = hypot(t.x - _panStartTranslation.x, t.y - _panStartTranslation.y);
        if (!_dragging && dist < 10) {
            // 抚摸：跟随滑动方向摇摆，爱心沿轨迹冒
            CGFloat sway = MAX(-0.22, MIN(0.22, t.x / 160.0));
            self.petView.transform = CGAffineTransformConcat(
                CGAffineTransformMakeScale(1.05, 0.95),
                CGAffineTransformMakeRotation(sway));
            NSTimeInterval now = NSDate.date.timeIntervalSince1970;
            if (now - _lastHeartAt > 0.28) {
                _lastHeartAt = now;
                [self spawnSymbols:@"♥" color:[UIColor systemPinkColor] count:1];
            }
            return;
        }
        if (!_dragging) {
            [self hideRadialMenu];
            _dragging = YES;
            self.petView.transform = CGAffineTransformIdentity;
            [self undock];
            if (self.superview) [self.superview bringSubviewToFront:self];
        }
        // 跟随手指位移（无延迟），同时倾斜+四脚挣扎感：按速度倾、轻微摆动缩放
        self.center = CGPointMake(_panStartCenter.x + t.x,
                                  _panStartCenter.y + t.y);
        CGFloat vx = [g velocityInView:self.superview].x;
        CGFloat tilt = MAX(-0.28, MIN(0.28, vx / 1600.0)) +
            sin(NSDate.date.timeIntervalSince1970 * 18) * 0.06;
        CGFloat wiggle = 1.0 + sin(NSDate.date.timeIntervalSince1970 * 22) * 0.03;
        self.petView.transform = CGAffineTransformConcat(
            CGAffineTransformMakeScale(1.05 * wiggle, 0.95 / wiggle),
            CGAffineTransformMakeRotation(tilt));
        return;
    }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        BOOL wasDragging = _dragging;
        _dragging = NO;
        if (wasDragging) { // 松手落地 squash 弹一下再回正
            [UIView animateWithDuration:0.1 animations:^{
                self.petView.transform = CGAffineTransformMakeScale(1.16, 0.82);
            } completion:^(BOOL done) {
                [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.35
                    initialSpringVelocity:6 options:0
                    animations:^{ self.petView.transform = CGAffineTransformIdentity; }
                    completion:nil];
            }];
        } else {
            [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.5
                initialSpringVelocity:4 options:0
                animations:^{ self.petView.transform = CGAffineTransformIdentity; } completion:nil];
        }
        if (wasDragging) [self dockIfNearEdge];
        else [LCPetManager.shared petTouched]; // 抚摸结束结算一次
    }
}
- (void)dockIfNearEdge {
    if (!self.superview) return;
    CGFloat w = self.superview.bounds.size.width;
    CGFloat petCenterX = self.frame.origin.x + self.frame.size.width / 2;
    if (petCenterX < 66 || petCenterX > w - 66) {
        self.docked = YES; self.dockedLeft = petCenterX < w / 2;
        CGFloat targetPetX = self.dockedLeft ? 20 : w - 20;
        [UIView animateWithDuration:0.35 animations:^{
            CGRect f = self.frame;
            f.origin.x = targetPetX - self.frame.size.width / 2;
            f.origin.y = MAX(40, MIN(f.origin.y, self.superview.bounds.size.height - 170));
            self.frame = f; self.alpha = 0.6;
        }];
        // 贴边后稳定半隐藏：不自动探头，只有点按/长按/拖动才展开
        [_peekTimer invalidate]; _peekTimer = nil;
    } else {
        [UIView animateWithDuration:0.25 animations:^{
            CGRect f = self.frame;
            f.origin.x = MAX(-30, MIN(f.origin.x, w - 130));
            f.origin.y = MAX(10, MIN(f.origin.y, self.superview.bounds.size.height - 160));
            self.frame = f; self.alpha = 1;
        }];
    }
}
- (void)undock {
    if (!self.docked) return;
    self.docked = NO;
    [_peekTimer invalidate]; _peekTimer = nil;
    [self.layer removeAllAnimations]; // 清掉贴边动画残留，展开不抖
    if (!self.superview) return;
    CGFloat w = self.superview.bounds.size.width;
    [UIView animateWithDuration:0.3 animations:^{
        CGRect f = self.frame;
        f.origin.x = self.dockedLeft ? 6 : w - self.frame.size.width - 6;
        self.frame = f; self.alpha = 1;
    }];
}
@end

#pragma mark - 照顾面板

@interface LCPetPanelVC : UIViewController
- (void)refresh;
@end

@implementation LCPetPanelVC {
    UILabel *_titleLabel, *_subLabel, *_needLabel, *_effectLabel;
    NSArray<UILabel *> *_valueLabels;
    NSArray<UIProgressView *> *_bars;
    UIButton *_sleepButton;
    UISwitch *_notifSwitch;
    UISwitch *_desktopSwitch;
    NSArray<UIButton *> *_skinButtons;
    UISlider *_sizeSlider;
    UILabel *_sizeValueLabel;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.97 green:0.95 blue:0.92 alpha:1];
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:scroll];
    CGFloat W = MIN(self.view.bounds.size.width, 430);
    CGFloat x = (self.view.bounds.size.width - W) / 2 + 20;
    CGFloat cw = W - 40;
    CGFloat y = 24;

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.frame = CGRectMake(x + cw - 56, y, 56, 32);
    [close addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
    [scroll addSubview:close];

    _titleLabel = [self labelAt:CGRectMake(x, y, cw - 60, 36) size:26 bold:YES in:scroll];
    _titleLabel.userInteractionEnabled = YES;
    [_titleLabel addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(rename)]];
    y += 40;
    _subLabel = [self labelAt:CGRectMake(x, y, cw, 22) size:14 bold:NO in:scroll];
    _subLabel.textColor = [UIColor colorWithRed:0.45 green:0.38 blue:0.3 alpha:1];
    y += 30;
    _needLabel = [self labelAt:CGRectMake(x, y, cw, 26) size:16 bold:YES in:scroll];
    _needLabel.textColor = [UIColor colorWithRed:0.75 green:0.35 blue:0.15 alpha:1];
    y += 38;

    _skinButtons = [NSArray array];
    UILabel *sizeTitle = [self labelAt:CGRectMake(x, y, cw - 70, 24) size:16 bold:YES in:scroll];
    sizeTitle.text = @"宠物大小";
    _sizeValueLabel = [self labelAt:CGRectMake(x + cw - 70, y, 70, 24) size:15 bold:NO in:scroll];
    _sizeValueLabel.textAlignment = NSTextAlignmentRight;
    y += 30;
    _sizeSlider = [[UISlider alloc] initWithFrame:CGRectMake(x, y, cw, 32)];
    _sizeSlider.minimumValue = 0.6;
    _sizeSlider.maximumValue = 1.8;
    _sizeSlider.value = (float)LCPetManager.shared.petScale;
    [_sizeSlider addTarget:self action:@selector(onSizeSlider:)
        forControlEvents:UIControlEventValueChanged];
    [_sizeSlider addTarget:self action:@selector(onSizeSliderEnd:)
        forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
    [scroll addSubview:_sizeSlider];
    y += 44;

    NSArray *names = @[@"饱食", @"心情", @"清洁", @"精力", @"健康", @"亲密度"];
    NSMutableArray *bars = [NSMutableArray array], *vals = [NSMutableArray array];
    for (NSString *name in names) {
        UILabel *n = [self labelAt:CGRectMake(x, y, 52, 22) size:15 bold:NO in:scroll];
        n.text = name;
        UIProgressView *bar = [[UIProgressView alloc]
            initWithProgressViewStyle:UIProgressViewStyleDefault];
        bar.frame = CGRectMake(x + 56, y + 7, cw - 116, 8);
        bar.transform = CGAffineTransformMakeScale(1, 2.2);
        bar.trackTintColor = [UIColor colorWithWhite:0.88 alpha:1];
        [scroll addSubview:bar]; [bars addObject:bar];
        UILabel *v = [self labelAt:CGRectMake(x + cw - 52, y, 52, 22) size:14 bold:NO in:scroll];
        v.textAlignment = NSTextAlignmentRight;
        [vals addObject:v];
        y += 32;
    }
    _bars = bars; _valueLabels = vals;
    y += 10;

    NSArray *actions = @[@[@"🍚 正餐", @(LCPetActionMeal)], @[@"🍬 零食", @(LCPetActionSnack)],
                         @[@"🧶 陪玩", @(LCPetActionPlay)], @[@"🫧 洗澡", @(LCPetActionBath)],
                         @[@"🧹 清理便便", @(LCPetActionClean)], @[@"💊 吃药", @(LCPetActionMedicine)]];
    CGFloat bw = (cw - 12) / 2;
    for (NSUInteger i = 0; i < actions.count; i++) {
        UIButton *b = [self actionButton:actions[i][0]
            frame:CGRectMake(x + (i % 2) * (bw + 12), y + (i / 2) * 60, bw, 50) in:scroll];
        b.tag = [actions[i][1] integerValue];
        [b addTarget:self action:@selector(onAction:) forControlEvents:UIControlEventTouchUpInside];
    }
    y += 3 * 60 + 2;
    _sleepButton = [self actionButton:@"🌙 睡觉" frame:CGRectMake(x, y, cw, 50) in:scroll];
    _sleepButton.tag = LCPetActionSleepWake;
    [_sleepButton addTarget:self action:@selector(onAction:) forControlEvents:UIControlEventTouchUpInside];
    y += 66;

    UILabel *notifTitle = [self labelAt:CGRectMake(x, y, cw - 60, 28) size:16 bold:YES in:scroll];
    notifTitle.text = @"需求通知（本地通知）";
    _notifSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(x + cw - 52, y, 52, 32)];
    [_notifSwitch addTarget:self action:@selector(onNotifSwitch:)
           forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:_notifSwitch];
    y += 34;
    UILabel *notifHint = [self labelAt:CGRectMake(x, y, cw, 40) size:13 bold:NO in:scroll];
    notifHint.numberOfLines = 2;
    notifHint.textColor = [UIColor colorWithRed:0.45 green:0.38 blue:0.3 alpha:1]; // 面板恒浅底，不能用 secondaryLabel（深色模式近白看不见）
    notifHint.text = @"饿了、脏了、困了或生病时提醒你。通知挂在 LiveContainer 名下，"
                     @"免打扰 23:00–08:00，每天最多 3 条。";
    y += 48;
    UILabel *deskTitle = [self labelAt:CGRectMake(x, y, cw - 60, 28) size:16 bold:YES in:scroll];
    deskTitle.text = @"仅在桌面显示";
    _desktopSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(x + cw - 52, y, 52, 32)];
    [_desktopSwitch addTarget:self action:@selector(onDesktopSwitch:)
           forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:_desktopSwitch];
    y += 34;
    UILabel *deskHint = [self labelAt:CGRectMake(x, y, cw, 40) size:13 bold:NO in:scroll];
    deskHint.numberOfLines = 2;
    deskHint.textColor = [UIColor colorWithRed:0.45 green:0.38 blue:0.3 alpha:1];
    deskHint.text = @"开启后宠物只待在 LiveContainer 桌面，打开 App 时不再跟进去，桌面和 App 里只会有一只。";
    y += 48;
    UIButton *test = [self actionButton:@"发送测试通知（3 秒后）"
        frame:CGRectMake(x, y, cw, 44) in:scroll];
    [test addTarget:self action:@selector(onTestNotif) forControlEvents:UIControlEventTouchUpInside];
    y += 60;
    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    [reset setTitle:@"重新领养（清空存档）" forState:UIControlStateNormal];
    [reset setTitleColor:UIColor.systemRedColor forState:UIControlStateNormal];
    reset.frame = CGRectMake(x, y, cw, 36);
    [reset addTarget:self action:@selector(onReset) forControlEvents:UIControlEventTouchUpInside];
    [scroll addSubview:reset];
    y += 60;
    scroll.contentSize = CGSizeMake(self.view.bounds.size.width, y);

    _effectLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 80, 80)];
    _effectLabel.font = [UIFont systemFontOfSize:52];
    _effectLabel.textAlignment = NSTextAlignmentCenter;
    _effectLabel.alpha = 0;
    [self.view addSubview:_effectLabel];
    [self refresh];
}
- (UILabel *)labelAt:(CGRect)f size:(CGFloat)size bold:(BOOL)bold in:(UIView *)parent {
    UILabel *l = [[UILabel alloc] initWithFrame:f];
    l.font = bold ? [UIFont systemFontOfSize:size weight:UIFontWeightBold]
                  : [UIFont systemFontOfSize:size];
    l.textColor = [UIColor colorWithRed:0.2 green:0.16 blue:0.12 alpha:1];
    [parent addSubview:l];
    return l;
}
- (UIButton *)actionButton:(NSString *)title frame:(CGRect)f in:(UIView *)parent {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    [b setTitleColor:[UIColor colorWithRed:0.2 green:0.16 blue:0.12 alpha:1]
            forState:UIControlStateNormal];
    b.backgroundColor = UIColor.whiteColor;
    b.layer.cornerRadius = 16;
    b.layer.shadowColor = UIColor.blackColor.CGColor;
    b.layer.shadowOpacity = 0.06; b.layer.shadowOffset = CGSizeMake(0, 2);
    b.frame = f;
    [parent addSubview:b];
    return b;
}
- (void)refresh {
    LCPetManager *m = LCPetManager.shared;
    LCPetState s = m.state;
    _titleLabel.text = [NSString stringWithFormat:@"%@ ✎", m.petName];
    NSString *age;
    if (s.stage == LCPetStageEgg) age = @"还没孵化，点点蛋吧";
    else {
        NSTimeInterval secs = NSDate.date.timeIntervalSince1970 - s.hatchedAt;
        if (secs < 3600) age = [NSString stringWithFormat:@"%d 分钟大", MAX(1, (int)(secs / 60))];
        else if (secs < 86400) age = [NSString stringWithFormat:@"%.1f 小时大", secs / 3600];
        else age = [NSString stringWithFormat:@"%.1f 天大", secs / 86400];
    }
    NSString *form = s.adultForm ? [NSString stringWithUTF8String:LCPetFormName(s.adultForm)] : @"";
    _subLabel.text = [NSString stringWithFormat:@"%@%@ · %@ · 性格「%@」· 成长 %.0f · 体重 %.0f · 便便 %d 堆",
        [NSString stringWithUTF8String:LCPetStageName(s.stage)],
        form.length ? [NSString stringWithFormat:@"（%@）", form] : @"",
        age, [NSString stringWithUTF8String:LCPetPersonalityName(s.personality)],
        s.growth, s.weight, s.messCount];
    _needLabel.text = [m needText];
    double vals[6] = {s.fullness, s.mood, s.cleanliness, s.energy, s.health, s.affection};
    for (int i = 0; i < 6; i++) {
        ((UIProgressView *)_bars[i]).progress = (float)(vals[i] / 100.0);
        ((UIProgressView *)_bars[i]).progressTintColor = vals[i] < 25 ? UIColor.systemRedColor
            : vals[i] < 50 ? UIColor.systemOrangeColor : UIColor.systemGreenColor;
        ((UILabel *)_valueLabels[i]).text = [NSString stringWithFormat:@"%.0f", vals[i]];
    }
    [_sleepButton setTitle:s.sleeping ? @"☀️ 唤醒" : @"🌙 睡觉" forState:UIControlStateNormal];
    _notifSwitch.on = m.notificationsEnabled;
    _desktopSwitch.on = m.desktopOnly;
    _sizeSlider.value = (float)m.petScale;
    _sizeValueLabel.text = [NSString stringWithFormat:@"%.0f%%", m.petScale * 100];
    for (UIButton *cell in _skinButtons) {
        BOOL selected = cell.tag == m.skin;
        cell.layer.borderWidth = selected ? 2.5 : 0;
        cell.layer.borderColor = [UIColor colorWithRed:0.95 green:0.55 blue:0.35 alpha:1].CGColor;
        cell.backgroundColor = selected
            ? [UIColor colorWithRed:1 green:0.95 blue:0.90 alpha:1] : UIColor.whiteColor;
    }
}
- (void)showEffect:(NSString *)symbol {
    _effectLabel.text = symbol;
    _effectLabel.center = CGPointMake(self.view.bounds.size.width / 2, 150);
    _effectLabel.transform = CGAffineTransformMakeScale(0.5, 0.5);
    _effectLabel.alpha = 1;
    [UIView animateWithDuration:0.5 delay:0 usingSpringWithDamping:0.45
        initialSpringVelocity:6 options:0 animations:^{
            self->_effectLabel.transform = CGAffineTransformIdentity;
            self->_effectLabel.center = CGPointMake(self->_effectLabel.center.x,
                                                    self->_effectLabel.center.y - 36);
        } completion:^(BOOL done) {
            [UIView animateWithDuration:0.4 animations:^{ self->_effectLabel.alpha = 0; }];
        }];
}
- (void)onSkin:(UIButton *)sender {
    [LCPetManager.shared setSkin:sender.tag];
    [self showEffect:@"✨"];
    [self refresh];
}
- (void)onSizeSlider:(UISlider *)sender {
    [LCPetManager.shared applyPetScale:sender.value persist:NO];
    _sizeValueLabel.text = [NSString stringWithFormat:@"%.0f%%", sender.value * 100];
}
- (void)onSizeSliderEnd:(UISlider *)sender {
    [LCPetManager.shared applyPetScale:sender.value persist:YES];
    _sizeValueLabel.text = [NSString stringWithFormat:@"%.0f%%", sender.value * 100];
}
- (void)onAction:(UIButton *)sender {
    LCPetAction action = (LCPetAction)sender.tag;
    LCPetActionResult r = [LCPetManager.shared performAction:action];
    static NSDictionary *effects;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ effects = @{@(LCPetActionMeal): @"🍚", @(LCPetActionSnack): @"🍬",
        @(LCPetActionPlay): @"🧶", @(LCPetActionBath): @"🫧", @(LCPetActionClean): @"✨",
        @(LCPetActionSleepWake): @"🌙", @(LCPetActionMedicine): @"💊"}; });
    if (r == LCPetActionOK) [self showEffect:effects[@((NSInteger)action)]];
    [self refresh];
}
- (void)rename {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"给宠物取名"
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = LCPetManager.shared.petName;
        tf.placeholder = @"名字";
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSString *name = [((UITextField *)alert.textFields.firstObject).text
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (name.length) {
                [LCPetManager.shared updateOffline:NO
                    block:^(LCPetState *s, NSMutableDictionary *extra) {
                        extra[@"petName"] = name;
                    }];
                LCPetManager.shared.petName = name;
                [weakSelf refresh];
            }
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)onDesktopSwitch:(UISwitch *)sw {
    LCPetManager *m = LCPetManager.shared;
    m.desktopOnly = sw.on;
    [m updateOffline:NO block:^(LCPetState *s, NSMutableDictionary *extra) {
        extra[@"desktopOnly"] = @(sw.on);
    }];
    [self toast:sw.on ? @"已开启：宠物只在桌面显示" : @"已关闭：宠物会跟进 App"];
}
- (void)onNotifSwitch:(UISwitch *)sw {
    LCPetManager *m = LCPetManager.shared;
    if (m.isGuest) {
        sw.on = m.notificationsEnabled;
        [self toast:@"通知只能在 LiveContainer 本体里设置，回到主页再开哦"];
        return;
    }
    m.notificationsEnabled = sw.on;
    [m updateOffline:NO block:^(LCPetState *s, NSMutableDictionary *extra) {
        extra[@"notificationsEnabled"] = @(sw.on);
    }];
    if (sw.on) {
        typeof(self) weakSelf = self;
        [m requestNotificationAuth:^(BOOL granted) {
            if (granted) [m scheduleNotifications];
            else [weakSelf toast:@"通知权限未开启，可在 iOS 设置 → LiveContainer → 通知中打开"];
        }];
    } else {
        [UNUserNotificationCenter.currentNotificationCenter
            removePendingNotificationRequestsWithIdentifiers:
                @[@"LCPet.need.hungry", @"LCPet.need.dirty",
                  @"LCPet.need.tired", @"LCPet.need.sad", @"LCPet.need.sick"]];
    }
}
- (void)onTestNotif {
    if (LCPetManager.shared.isGuest) {
        [self toast:@"测试通知请回 LiveContainer 主页发送"];
        return;
    }
    [LCPetManager.shared sendTestNotification];
    [self toast:@"已安排，3 秒后送达（切到后台看横幅）"];
}
- (void)onReset {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"重新领养？"
        message:@"当前宠物的存档会被清空，重新从一颗蛋开始。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"重新开始"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            LCPetTime now = (LCPetTime)NSDate.date.timeIntervalSince1970;
            [LCPetManager.shared updateOffline:NO
                block:^(LCPetState *s, NSMutableDictionary *extra) {
                    LCPetInit(s, now, (unsigned)now);
                    extra[@"petName"] = @"小团子";
                }];
            LCPetManager.shared.petName = @"小团子";
            [weakSelf refresh];
            [LCPetManager.shared.overlay showBubble:@"一颗新蛋出现了，点点它！" seconds:2.5];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)toast:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil
        message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)closePanel {
    LCPetManager.shared.panelOpen = NO;
    [LCPetManager.shared.overlay startSceneWatch];
    [LCPetManager.shared ensureOverlay];
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed) {
        LCPetManager.shared.panelOpen = NO;
        [LCPetManager.shared.overlay startSceneWatch];
        [LCPetManager.shared ensureOverlay];
    }
}
@end

#pragma mark - 通知 delegate（只处理 LCPet.*，其余转发给宿主原 delegate）

@interface LCPetNotificationDelegate : NSObject <UNUserNotificationCenterDelegate>
@property (nonatomic, assign) id<UNUserNotificationCenterDelegate> original;
@end
@implementation LCPetNotificationDelegate
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    if ([notification.request.identifier hasPrefix:@"LCPet."]) {
        completionHandler(UNNotificationPresentationOptionBanner |
                          UNNotificationPresentationOptionList |
                          UNNotificationPresentationOptionSound);
        return;
    }
    id<UNUserNotificationCenterDelegate> orig = self.original;
    if ([orig respondsToSelector:@selector(userNotificationCenter:willPresentNotification:withCompletionHandler:)])
        [orig userNotificationCenter:center willPresentNotification:notification
               withCompletionHandler:completionHandler];
    else
        completionHandler(UNNotificationPresentationOptionBanner |
                          UNNotificationPresentationOptionList);
}
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    didReceiveNotificationResponse:(UNNotificationResponse *)response
             withCompletionHandler:(void (^)(void))completionHandler {
    if ([response.notification.request.identifier hasPrefix:@"LCPet."]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [LCPetManager.shared showPanel];
        });
        completionHandler();
        return;
    }
    id<UNUserNotificationCenterDelegate> orig = self.original;
    if ([orig respondsToSelector:@selector(userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:)])
        [orig userNotificationCenter:center didReceiveNotificationResponse:response
               withCompletionHandler:completionHandler];
    else completionHandler();
}
@end

#pragma mark - Manager（存档/结算/通知调度/生命周期）

@implementation LCPetManager {
    NSTimer *_tickTimer, *_claimTimer;
    LCPetNotificationDelegate *_notifDelegate;
    LCPetNeed _lastNeed;
    BOOL _started;
    BOOL _saveLoaded; // 读档完成前 overlay 一律隐藏，防闪现/蛋闪现
    BOOL _wasHomeVisible; BOOL _farewellPending; NSTimeInterval _awaySince; BOOL _entryPlaced;
}
+ (instancetype)shared {
    static LCPetManager *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [[LCPetManager alloc] init]; });
    return m;
}
- (BOOL)isGuest { return LCPetIsGuestProcess(); } // 动态重判，信号晚到也能纠正
- (BOOL)desktopOnlyHidesPet {
    if (!_desktopOnly) return NO;
    if (LCPetMultitaskView()) return NO; // 多任务小窗在：宠物坐窗口边，不隐藏
    return !LCPetIsLCHomeVisible(); // 主页窗口在才显示；guest进程无主页窗口
}
- (instancetype)init {
    if ((self = [super init])) {
        _petName = @"小团子";
        _notificationsEnabled = YES;
        _desktopOnly = YES; // 默认仅桌面显示，App 内不重复出现
        _petScale = 1.0;
        _skin = LCPetSkinShiba;
        _isGuest = LCPetIsGuestProcess();
    }
    return self;
}

// 同步只读存档（不结算不写回）：创建 overlay 前先拿到 desktopOnly/stage/petScale，
// 避免先显示后读档——guest 里闪现宠物、初始默认蛋阶段闪现一颗蛋。
- (void)peekSave {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:LCPetSavePath()];
    if (![dict isKindOfClass:NSDictionary.class]) return;
    if (dict[@"desktopOnly"]) _desktopOnly = [dict[@"desktopOnly"] boolValue];
    if (dict[@"petScale"]) _petScale = MAX(0.6, MIN(1.8, [dict[@"petScale"] doubleValue]));
    if (dict[@"stage"]) { // 存档确实有阶段才采用；新档保持默认蛋
        LCPetState st;
        LCPetStateFromDict(&st, dict, (LCPetTime)NSDate.date.timeIntervalSince1970);
        _state = st;
    }
}

// 锁内：读档 → 结算 → 执行 block → 原子写回。防本体/guest 双进程重复衰减。
- (void)updateOffline:(BOOL)offline
                block:(void (^)(LCPetState *s, NSMutableDictionary *extra))block {
    static BOOL updating = NO;
    if (updating) { LCPetLog(@"save-reentrant-skip"); return; }
    updating = YES;
    NSString *path = LCPetSavePath();
    if (!path.length) { updating = NO; return; }
    NSString *lockPath = [path stringByAppendingString:@".lock"];
    int fd = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR, 0644);
    BOOL locked = NO;
    if (fd >= 0) {
        // 绝不在主线程无限等锁：guest 进程若卡住持锁，宿主页面会冻住不能滑动。
        for (int i = 0; i < 3 && !locked; i++) { // 主线程最多等150ms
            locked = flock(fd, LOCK_EX | LOCK_NB) == 0;
            if (!locked) usleep(50000);
        }
        if (!locked) LCPetLog(@"save-lock-timeout");
    }
  @try {
    // dictionaryWithContentsOfFile 返回不可变 NSDictionary，必须 mutableCopy，
    // 否则第二次启动/定时结算时往 dict 写状态会抛异常导致宿主闪退。
    NSMutableDictionary *dict = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy]
        ?: [NSMutableDictionary dictionary];
    LCPetTime now = (LCPetTime)NSDate.date.timeIntervalSince1970;
    LCPetState s;
    LCPetStateFromDict(&s, dict, now);
    BOOL isNew = !dict[@"stage"];
    if (!isNew) {
        // 间隔超过 3 分钟视为离线结算（0.35 倍、12 小时封顶）
        BOOL off = offline || (now - s.lastSettledAt > 180);
        LCPetSettle(&s, now, off);
    }
    if (block) block(&s, dict);
    if (!dict[@"desktopOnly"]) dict[@"desktopOnly"] = @(_desktopOnly); // 键不能丢/被写没
    LCPetStateToDict(&s, dict);
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:dict
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (data && locked) [data writeToFile:path atomically:YES];
    self.state = s;
    if ([dict[@"petName"] isKindOfClass:NSString.class]) self.petName = dict[@"petName"];
    if (dict[@"notificationsEnabled"])
        self.notificationsEnabled = [dict[@"notificationsEnabled"] boolValue];
    if (dict[@"desktopOnly"])
        self.desktopOnly = [dict[@"desktopOnly"] boolValue];
    _skin = LCPetSkinShiba; // 只保留柴犬形象；用 ivar 避免触发 setSkin 递归
    if (dict[@"petScale"]) self.petScale = MAX(0.6, MIN(1.8, [dict[@"petScale"] doubleValue]));
    _saveLoaded = YES;
    [self.overlay refreshFromState:&s];
  } @catch (NSException *e) {
    NSLog(@"[LCPet] update failed: %@ %@", e.name, e.reason);
  } @finally {
    if (fd >= 0) { if (locked) flock(fd, LOCK_UN); close(fd); }
    updating = NO;
  }
}

- (void)start {
    if (_started) return;
    _started = YES;
    LCPetLog(@"start-begin");
    [self peekSave]; // 先读 desktopOnly/stage，再决定显不显示、显示什么
    LCPetLogIdentity(self.desktopOnly);
    self.overlay = [[LCPetOverlayView alloc] initWithFrame:CGRectMake(0, 0, 160, 150)];
    self.overlay.hidden = YES; // 读档刷新完成前绝不露面
    LCPetState peeked = self.state;
    [self.overlay refreshFromState:&peeked]; // 蛋只在存档确实是蛋阶段才画
    [self updateOffline:YES block:nil];
    LCPetLog(@"save-loaded");
    LCPetState initial = self.state;
    [self.overlay refreshFromState:&initial]; // 同步已保存的形象与表情
    [self ensureOverlay]; // guest+仅桌面时内部守卫，永不 attach/显示
    // 冷启动直接随机摆放（旧版只在 onBecomeActive 摆，但 start 本身由
    // DidBecomeActive 触发、观察者之后才注册，该回调永不来=永远右边默认位）
    if (!self.desktopOnlyHidesPet && !self.panelOpen &&
        [self.overlay placeForEntry]) _entryPlaced = YES;
    _wasHomeVisible = !self.desktopOnlyHidesPet;
    LCPetLog(@"overlay-ensured");
    LCPetLog(@"before-idle");
    if (!(self.desktopOnlyHidesPet))
        @try { [self.overlay startIdle]; } @catch (NSException *e) { LCPetLog(@"idle-exception"); }
    LCPetLog(@"idle-started");
    LCPetState s = self.state;
    if (self.desktopOnlyHidesPet) { /* App 内不出现 */ }
    else if (s.stage == LCPetStageEgg)
        [self.overlay showBubble:@"点点我，孵化吧！" seconds:3];
    else if (s.critical)
        [self.overlay showBubble:@"我有点撑不住…救救我" seconds:3.5];
    else if (s.sleeping) { /* 睡着不弹气泡、不吵醒，继续睡 */ }
    else if (s.sick)
        [self.overlay showBubble:@"有点不舒服…" seconds:3];
    else {
        // “在这里陪你”只在真正新启动时打招呼，6 小时内重复进 LC 不再弹，
        // 免得每次进去都像宠物重新出现。
        NSString *greetPath = [LCPetDir() stringByAppendingPathComponent:@"last-greet.txt"];
        double last = [NSString stringWithContentsOfFile:greetPath
            encoding:NSUTF8StringEncoding error:NULL].doubleValue;
        double now = NSDate.date.timeIntervalSince1970;
        if (now - last > 6 * 3600) {
            [[NSString stringWithFormat:@"%f", now] writeToFile:greetPath
                atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            [self.overlay showBubble:[NSString stringWithFormat:@"%@ 在这里陪你", self.petName]
                             seconds:2.5];
        }
    }

    LCPetLog(@"bubble-shown");
    // 不用 NSTimer/weak 捕获：用 dispatch_after 自循环（单例强捕获无循环引用问题）
    __block void (^claimLoop)(void) = nil;
    claimLoop = ^{
        [self onClaimTick];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), claimLoop);
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), claimLoop);
    LCPetLog(@"claim-loop-scheduled");
    __block void (^tickLoop)(void) = nil;
    tickLoop = ^{
        [self onTick];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), tickLoop);
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), tickLoop);
    LCPetLog(@"tick-loop-scheduled");
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            [self onResignActive];
        }];
    LCPetLog(@"resign-observer-added");
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            [self onBecomeActive];
        }];
    LCPetLog(@"become-observer-added");
    LCPetLog(@"timers-observers-started");
    LCPetLog(@"before-notif-delegate");
    if (!self.isGuest) { // 通知只在宿主进程：装 delegate、申请权限、预排提醒
        _notifDelegate = [[LCPetNotificationDelegate alloc] init];
        LCPetLog(@"notif-delegate-created");
        // 启动时不替换宿主通知 delegate（该步在真机崩溃）；本地通知仍可预排/送达，
        // 前台横幅呈现后续再用更稳妥的方式补。
        LCPetLog(@"notif-delegate-skipped");
        if (self.notificationsEnabled) {
            // 启动时不主动弹权限申请，避免干扰宿主启动；已授权才预排，
            // 未授权时用户在照顾面板打开通知开关/点测试通知再申请。
            typeof(self) weakSelf = self;
            [UNUserNotificationCenter.currentNotificationCenter
                getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
                    LCPetLog(@"notif-settings-done");
                    if (settings.authorizationStatus == UNAuthorizationStatusAuthorized ||
                        settings.authorizationStatus == UNAuthorizationStatusProvisional)
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [weakSelf scheduleNotifications];
                        });
                }];
        }
    }
    [NSNotificationCenter.defaultCenter addObserverForName:UIKeyboardWillShowNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            // 宿主任何输入场景（设置搜索等）：宠物让开，不压键盘不抢触摸
            LCPetManager *m = LCPetManager.shared;
            if (m.petWindow) m.petWindow.hidden = YES;
            [m.overlay stopSceneWatch];
        }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIKeyboardWillHideNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            LCPetManager *m = LCPetManager.shared;
            if (!m.panelOpen) [m ensureOverlay];
        }];
    LCPetLog(@"start-complete");
}
- (void)ensureOverlay {
    if (!self.overlay) return;
    if (self.panelOpen) { // 面板期间零扫描零轮询，宠物窗藏起不压面板
        self.overlay.hidden = YES;
        if (self.petWindow) self.petWindow.hidden = YES;
        return;
    }
    if (!_saveLoaded) [self peekSave];
    if (self.desktopOnlyHidesPet) {
        // 仅桌面显示：guest 从不 attach/显示（全路径守卫，杜绝闪现）
        [self.overlay hideRadialMenu];
        self.overlay.hidden = YES; // 只隐藏不摘除，回桌面 ensure 直接恢复
        if (self.petWindow) self.petWindow.hidden = YES;
        return;
    }
    UIWindow *hostWin = self.desktopOnly ? nil : LCPetKeyWindow(); // 仅桌面走独立高层窗口，显隐由主页可见判定控制，不被guest窗口遮挡埋掉
    UIView *host = hostWin;
    if (!host) {
        if (self.petWindow && !self.petWindow.windowScene) self.petWindow = nil; // scene已断开重建
        if (!self.petWindow) {
            UIWindowScene *scene = LCPetHomeWindow().windowScene;
            for (UIScene *sc in scene ? @[] : UIApplication.sharedApplication.connectedScenes)
                if ([sc isKindOfClass:UIWindowScene.class]) { scene = (UIWindowScene *)sc; break; }
            self.petWindow = scene ? [[LCPetWindow alloc] initWithWindowScene:scene]
                                   : [[LCPetWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
            self.petWindow.windowLevel = UIWindowLevelNormal + 2000;
            self.petWindow.backgroundColor = UIColor.clearColor;
            UIViewController *root = [[UIViewController alloc] init];
            root.view.backgroundColor = UIColor.clearColor;
            self.petWindow.rootViewController = root;
            self.petWindow.overlay = self.overlay;
            LCPetLog(scene ? @"window-created-scene" : @"window-created-frame");
        }
        host = self.petWindow.rootViewController.view;
        self.petWindow.hidden = NO;
    }
    CGRect b = host.bounds;
    if (self.overlay.superview != host) {
        if (self.overlay.frame.origin.x == 0 && self.overlay.frame.origin.y == 0) {
            [self.overlay applyScale:self.petScale];
            self.overlay.frame = CGRectMake(MAX(0, b.size.width - 176 * self.petScale),
                                            b.size.height * 0.55,
                                            160 * self.petScale, 150 * self.petScale);
        }
        [host addSubview:self.overlay];
        LCPetLog(hostWin ? @"overlay-attached-host" : @"overlay-attached-own-window");
    }
    [host bringSubviewToFront:self.overlay];
    // 位置只在互动/摆放/拖动时变：ensure 不周期写 frame（旧 clamp 与顶部槽位打架上下跳）
    CGRect f = self.overlay.frame;
    if (!self.overlay.walking && b.size.width > 0 && b.size.height > 0) {
        CGRect nf = f;
        nf.origin.x = MAX(-110, MIN(f.origin.x, b.size.width - 50));
        nf.origin.y = MAX(-80, MIN(f.origin.y, b.size.height - 80));
        if (nf.origin.x != f.origin.x || nf.origin.y != f.origin.y) self.overlay.frame = nf;
    }
    if (self.overlay.scale != self.petScale) [self.overlay applyScale:self.petScale];
    if (!self.overlay.docked && !self.overlay.walking)
        self.overlay.alpha = 1; // 非贴边必须不透明；旧 MAX(...,0.85) 留半透明残留
    // 读档完成前保持隐藏，刷新后再由 ensure/claim 决定显示
    self.overlay.hidden = !_saveLoaded || self.panelOpen;
    if (!self.overlay.hidden) {
        [self.overlay startIdle]; // 开关关掉后 guest 也能启动待机
        if (!self.panelOpen) {
            [self.overlay startSceneWatch]; // 面板关闭后恢复（幂等）
            [self.overlay scheduleWalk];    // 调度若曾断掉在此兜底重启（幂等）
        }
    }
}

- (void)onTick {
    [self updateOffline:NO block:nil];
    LCPetNeed need = LCPetCurrentNeed(&_state);
    if (need != LCPetNeedNone && need != _lastNeed && !self.panelOpen &&
        !(_state.sleeping && !_state.critical)) // 睡着不弹需求气泡（重病除外）
        [self.overlay showBubble:[self needText] seconds:3];
    _lastNeed = need;
}
- (void)onClaimTick {
    static BOOL loggedClaim = NO;
    if (!loggedClaim) { loggedClaim = YES; LCPetLog(@"claim-tick-first"); }
    { // 跟上 desktopOnly 开关（只读这一项）：1.5s 读一次存档，免 0.5s 文件 IO 抢主线程
        static NSTimeInterval lastDesktopRead;
        NSTimeInterval nowR = NSDate.date.timeIntervalSince1970;
        if (nowR - lastDesktopRead >= 3.0) {
            lastDesktopRead = nowR;
            NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:LCPetSavePath()];
            if (d[@"desktopOnly"]) _desktopOnly = [d[@"desktopOnly"] boolValue];
        }
    }
    if (self.desktopOnlyHidesPet) {
        if (_wasHomeVisible && !_farewellPending && !self.overlay.hidden) {
            // 送行：主页切 guest，先挥爪 0.7s 再隐藏（仅此一次短暂露出）
            _farewellPending = YES; _wasHomeVisible = NO;
            [self.overlay playFarewell];
            __weak LCPetManager *weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCPetManager *st = weakSelf; if (!st) return;
                st->_farewellPending = NO;
                if (st.desktopOnlyHidesPet) {
                    [st.overlay hideRadialMenu];
                    st.overlay.hidden = YES;
                    if (st.petWindow) st.petWindow.hidden = YES;
                }
            });
            return;
        }
        if (!_awaySince) _awaySince = NSDate.date.timeIntervalSince1970;
        [self.overlay hideRadialMenu];
        self.overlay.hidden = YES; // 仅桌面：App内隐藏不摘除
        if (self.petWindow) self.petWindow.hidden = YES;
        return;
    }
    BOOL returning = !_wasHomeVisible && _started; // 不要求 hidden：冷启动/迎接后 overlay 可能已可见
    _wasHomeVisible = YES;
    [self ensureOverlay];
    if (returning && !self.panelOpen) {
        NSTimeInterval away = _awaySince ? NSDate.date.timeIntervalSince1970 - _awaySince : 999;
        if (!_entryPlaced || away > 20) { if ([self.overlay placeForEntry]) _entryPlaced = YES; }
        else [self.overlay playWelcome];
        _awaySince = 0;
    }
    if (self.isGuest) {
        // guest 认领：写心跳，本体见新鲜心跳自动隐藏自己的宠物
        NSDictionary *claim = @{@"ts": @(NSDate.date.timeIntervalSince1970),
                                @"pid": @(NSProcessInfo.processInfo.processIdentifier)};
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:claim
            format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
        [data writeToFile:LCPetClaimPath() atomically:YES];
        if (!self.panelOpen) self.overlay.hidden = NO;
    } else {
        NSDictionary *claim = [NSDictionary dictionaryWithContentsOfFile:LCPetClaimPath()];
        NSTimeInterval ts = [claim[@"ts"] doubleValue];
        BOOL guestActive = ts > 0 && NSDate.date.timeIntervalSince1970 - ts < 4.0;
        self.overlay.hidden = (!self.desktopOnly && guestActive) || self.panelOpen;
    }
}
- (void)onResignActive {
    // 后台全停省电：场景轮询停、帧动画停（回前台续播不重播 intro）
    [self.overlay stopSceneWatch];
    [self.overlay.petView pauseAnim];
    if (!_awaySince) _awaySince = NSDate.date.timeIntervalSince1970;
    _wasHomeVisible = NO;
    [self updateOffline:NO block:nil];
    if (self.isGuest) {
        NSDictionary *claim = [NSDictionary dictionaryWithContentsOfFile:LCPetClaimPath()];
        if ([claim[@"pid"] intValue] == NSProcessInfo.processInfo.processIdentifier)
            [NSFileManager.defaultManager removeItemAtPath:LCPetClaimPath() error:NULL];
    } else {
        [self scheduleNotifications]; // 离开前按当前状态预排需求提醒
    }
}
- (void)onBecomeActive {
    [self updateOffline:YES block:nil]; // 先读档（含 desktopOnly）再决定显示
    if (self.desktopOnlyHidesPet) {
        [self.overlay hideRadialMenu];
        self.overlay.hidden = YES; // 只隐藏不摘除，回桌面 ensure 直接恢复
        if (self.petWindow) self.petWindow.hidden = YES;
        return;
    }
    [self ensureOverlay];
    [self.overlay startSceneWatch];
    [self.overlay.petView resumeAnimIfNeeded];
    NSTimeInterval awayB = _awaySince ? NSDate.date.timeIntervalSince1970 - _awaySince : 999;
    if (!self.panelOpen && (!_entryPlaced || awayB > 20)) {
        if ([self.overlay placeForEntry]) _entryPlaced = YES;
    }
    _awaySince = 0; _wasHomeVisible = YES;
    if (!self.isGuest) [self scheduleNotifications];
    LCPetNeed need = LCPetCurrentNeed(&_state);
    if (need != LCPetNeedNone && !self.panelOpen &&
        !(_state.sleeping && !_state.critical)) // 回前台睡着继续睡，不弹气泡
        [self.overlay showBubble:[self needText] seconds:3];
    _lastNeed = need;
}

- (NSString *)needText {
    LCPetState s = self.state;
    if (s.stage == LCPetStageEgg) return @"点点蛋，把它孵出来吧";
    switch (LCPetCurrentNeed(&s)) {
        case LCPetNeedCritical: return @"⚠️ 重病虚弱：吃药、喂食、清理、睡觉能救回来";
        case LCPetNeedSick: return @"🤒 生病了，需要吃药和休息";
        case LCPetNeedHungry: return @"🍚 肚子咕咕叫，想吃东西";
        case LCPetNeedDirty:
            return s.messCount > 0 ? @"🧹 有便便要清理，还想洗澡" : @"🫧 身上脏脏的，想洗澡";
        case LCPetNeedTired: return @"🌙 好困，想睡觉";
        case LCPetNeedSad: return @"🧶 有点无聊，陪我玩或者摸摸我";
        default:
            return s.sleeping ? @"💤 睡得正香" : @"✨ 状态不错，心情很好";
    }
}

- (void)setSkin:(NSInteger)skin {
    (void)skin; skin = LCPetSkinShiba;
    [self updateOffline:NO block:^(LCPetState *s, NSMutableDictionary *extra) {
        extra[@"skin"] = @(skin);
    }];
    _skin = skin;
    LCPetState s = self.state;
    [self.overlay refreshFromState:&s];
    [self.overlay playPettingAnimation];
    [self.overlay showBubble:[NSString stringWithFormat:@"换成%@啦！", LCPetSkinName(skin)]
                     seconds:2];
}
- (void)applyPetScale:(double)scale persist:(BOOL)persist {
    scale = MAX(0.6, MIN(1.8, scale));
    self.petScale = scale;
    [self.overlay applyScale:scale];
    if (!self.panelOpen) [self ensureOverlay]; // 面板滑杆连发时不做主页扫描
    if (persist) {
        [self updateOffline:NO block:^(LCPetState *s, NSMutableDictionary *extra) {
            extra[@"petScale"] = @(scale);
        }];
        self.petScale = scale;
        [self.overlay applyScale:scale];
    }
}
- (void)petTouched {
    __block BOOL hatched = NO;
    [self updateOffline:NO block:^(LCPetState *s, NSMutableDictionary *extra) {
        LCPetTime now = (LCPetTime)NSDate.date.timeIntervalSince1970;
        if (s->stage == LCPetStageEgg) hatched = LCPetTapEgg(s, now) == 1;
        else LCPetPet(s, now);
    }];
    [self.overlay playPettingAnimation];
    if (hatched)
        [self.overlay showBubble:[NSString stringWithFormat:@"孵出来啦！我是%@，双击我照顾我",
                                  self.petName] seconds:3.5];
}

- (LCPetActionResult)performAction:(NSInteger)action {
    __block LCPetActionResult result = LCPetActionOK;
    [self updateOffline:NO block:^(LCPetState *s, NSMutableDictionary *extra) {
        LCPetTime now = (LCPetTime)NSDate.date.timeIntervalSince1970;
        switch ((LCPetAction)action) {
            case LCPetActionMeal: result = LCPetFeedMeal(s, now); break;
            case LCPetActionSnack: result = LCPetFeedSnack(s, now); break;
            case LCPetActionPlay: result = LCPetPlay(s, now); break;
            case LCPetActionBath: result = LCPetBath(s, now); break;
            case LCPetActionClean: result = LCPetCleanMess(s, now); break;
            case LCPetActionSleepWake:
                result = s->sleeping ? LCPetWake(s, now) : LCPetSleep(s, now); break;
            case LCPetActionMedicine: result = LCPetMedicine(s, now); break;
        }
    }];
    if (result == LCPetActionOK) {
        [self.overlay playActionAnimation:(LCPetAction)action];
        if (!self.isGuest) [self scheduleNotifications]; // 照顾后取消旧提醒并重排
    } else {
        NSString *msg = nil;
        switch (result) {
            case LCPetActionRefusedFull: msg = @"吃饱啦，吃不下了"; break;
            case LCPetActionRefusedSleeping: msg = @"睡着呢，先唤醒它吧"; break;
            case LCPetActionRefusedTired: msg = @"太累了，先睡一觉"; break;
            case LCPetActionRefusedSick: msg = @"重病中，先吃药休息"; break;
            case LCPetActionRefusedNotSick: msg = @"没生病，不用吃药"; break;
            case LCPetActionCooldown: msg = @"刚吃过药，等药效发挥"; break;
            case LCPetActionNothingToClean: msg = @"没有便便，很干净"; break;
            case LCPetActionEgg: msg = @"还没孵化，先点点蛋"; break;
            default: break;
        }
        if (msg) [self.overlay showBubble:msg seconds:2.2];
    }
    return result;
}

- (void)showPanel {
    if (self.desktopOnlyHidesPet) return; // App内不出现也不弹面板
    if (self.panelOpen) return;
    UIViewController *top = LCPetTopVC();
    if (!top || top.presentedViewController) return;
    self.panelOpen = YES;
    [self.overlay stopSceneWatch]; // 面板期间零轮询/零扫描，绝不卡
    LCPetLog(@"panel-open scene-watch-stopped");
    self.overlay.hidden = YES;
    if (self.petWindow) self.petWindow.hidden = YES;
    [top.view.window endEditing:YES]; // 面板不聚焦输入框，不弹键盘
    [self updateOffline:NO block:nil];
    LCPetPanelVC *panel = [[LCPetPanelVC alloc] init];
    panel.modalPresentationStyle = UIModalPresentationPageSheet;
    [top presentViewController:panel animated:YES completion:nil];
}

#pragma mark 通知（本地通知，非 APNs 服务器推送）
- (void)requestNotificationAuth:(void (^)(BOOL granted))done {
    if (self.isGuest) { if (done) done(NO); return; }
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        if (settings.authorizationStatus == UNAuthorizationStatusAuthorized ||
            settings.authorizationStatus == UNAuthorizationStatusProvisional) {
            if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(YES); });
        } else if (settings.authorizationStatus == UNAuthorizationStatusNotDetermined) {
            [center requestAuthorizationWithOptions:
                UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge
                completionHandler:^(BOOL granted, NSError *error) {
                    if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(granted); });
                }];
        } else {
            if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(NO); });
        }
    }];
}
- (NSDate *)applyQuietHours:(NSDate *)date {
    NSCalendar *cal = NSCalendar.currentCalendar;
    NSInteger hour = [cal component:NSCalendarUnitHour fromDate:date];
    if (hour >= 23) { // 推到次日 08:00
        NSDate *next = [cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:date options:0];
        return [cal dateBySettingHour:8 minute:0 second:0 ofDate:next options:0];
    }
    if (hour < 8)
        return [cal dateBySettingHour:8 minute:0 second:0 ofDate:date options:0];
    return date;
}
- (void)scheduleNotifications {
    if (self.isGuest || !self.notificationsEnabled) return;
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    NSArray *ids = @[@"LCPet.need.hungry", @"LCPet.need.dirty", @"LCPet.need.tired",
                     @"LCPet.need.sad", @"LCPet.need.sick"];
    [center removePendingNotificationRequestsWithIdentifiers:ids];
    LCPetState s = self.state;
    if (s.stage == LCPetStageEgg) return;

    // 按预测跌破阈值的时间排序，每天最多排 3 条
    NSMutableArray *candidates = [NSMutableArray array];
    struct { LCPetNeed need; NSString *ident; NSString *body; } defs[4] = {
        {LCPetNeedHungry, @"LCPet.need.hungry", @"肚子咕咕叫了，来喂喂我吧 🍚"},
        {LCPetNeedDirty, @"LCPet.need.dirty", @"身上脏脏的，想洗澡 🫧"},
        {LCPetNeedTired, @"LCPet.need.tired", @"好困，想睡觉了 🌙"},
        {LCPetNeedSad, @"LCPet.need.sad", @"有点想你，来摸摸我吧 ♥"},
    };
    for (int i = 0; i < 4; i++) {
        LCPetTime secs = LCPetPredictNeedSeconds(&s, defs[i].need);
        if (secs < 0) continue;
        if (secs == 0) secs = 300; // 已跌破：5 分钟后提醒（照顾后会取消重排）
        [candidates addObject:@{@"secs": @(secs), @"id": defs[i].ident, @"body": defs[i].body}];
    }
    if (s.sick || s.critical)
        [candidates insertObject:@{@"secs": @300, @"id": @"LCPet.need.sick",
            @"body": s.critical ? @"我重病虚弱，快来救救我（吃药+休息就能好）"
                                : @"我生病了，需要吃药和休息 🤒"} atIndex:0];
    [candidates sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"secs"] compare:b[@"secs"]];
    }];
    NSMutableDictionary *perDay = [NSMutableDictionary dictionary];
    int scheduled = 0;
    for (NSDictionary *c in candidates) {
        if (scheduled >= 3) break;
        NSDate *fire = [NSDate dateWithTimeIntervalSinceNow:[c[@"secs"] doubleValue]];
        fire = [self applyQuietHours:fire];
        NSString *dayKey = [NSString stringWithFormat:@"%ld",
            (long)[NSCalendar.currentCalendar ordinalityOfUnit:NSCalendarUnitDay
                inUnit:NSCalendarUnitEra forDate:fire]];
        if ([perDay[dayKey] intValue] >= 3) continue;
        perDay[dayKey] = @([perDay[dayKey] intValue] + 1);
        UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
        content.title = self.petName;
        content.body = c[@"body"];
        content.sound = UNNotificationSound.defaultSound;
        NSTimeInterval interval = MAX(60, [fire timeIntervalSinceNow]);
        UNTimeIntervalNotificationTrigger *trigger =
            [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:interval repeats:NO];
        [center addNotificationRequest:
            [UNNotificationRequest requestWithIdentifier:c[@"id"] content:content trigger:trigger]
            withCompletionHandler:nil];
        scheduled++;
    }
}
- (void)sendTestNotification {
    if (self.isGuest) return;
    typeof(self) weakSelf = self;
    [self requestNotificationAuth:^(BOOL granted) {
        if (!granted) {
            [weakSelf.overlay showBubble:@"通知权限未开启，去 iOS 设置里打开" seconds:2.5];
            return;
        }
        UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
        content.title = weakSelf.petName;
        content.body = @"测试通知：以后饿了、脏了、困了，我就这样提醒你 ♥";
        content.sound = UNNotificationSound.defaultSound;
        UNTimeIntervalNotificationTrigger *trigger =
            [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:3 repeats:NO];
        [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:
            [UNNotificationRequest requestWithIdentifier:@"LCPet.test"
                                                 content:content trigger:trigger]
            withCompletionHandler:nil];
    }];
}
@end

#pragma mark - 入口（延迟到前台 Active 才初始化，后台零启动）

static void LCPetBootstrap(void) {
    LCPetLog(@"bootstrap");
    // LiveProcess 本身是 .appex，但承载真实 UI，必须允许；普通扩展才跳过。
    if (LCPetIsExtension() && !LCPetBoolSignal(@"isLiveProcess")) {
        LCPetLog(@"skip-extension");
        return;
    }
    NSString *proc = NSProcessInfo.processInfo.processName ?: @"";
    if (LCPetBoolSignal(@"isSideStore") || [proc containsString:@"SideStore"]) {
        LCPetLog(@"skip-sidestore");
        return; // 不干扰证书刷新进程
    }
    // 等宿主 UI 稳定后再装宠物；异常只记录，绝不拖垮 LiveContainer。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            [LCPetManager.shared start];
        } @catch (NSException *e) {
            NSLog(@"[LCPet] start failed: %@ %@", e.name, e.reason);
        }
    });
}
__attribute__((constructor)) static void LCPetConstructor(void) {
    LCPetLog(@"constructor");
    // dylib 被加载时只注册观察者：快捷指令/AppIntent 后台拉起时不装宠物、
    // 不起定时器、不申请通知权限，等宿主真正进入前台再初始化。
    __block id token = nil;
    token = [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *n) {
                    if (token) {
                        [NSNotificationCenter.defaultCenter removeObserver:token];
                        token = nil;
                    }
                    LCPetBootstrap();
                }];
    // 加载时已在前台，或 DidBecomeActive 已错过：2.5 秒后兜底启动（后台不启动）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token && UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) {
            [NSNotificationCenter.defaultCenter removeObserver:token];
            token = nil;
            LCPetBootstrap();
        }
    });
}
