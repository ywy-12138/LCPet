// LCPet.m — LiveContainer 桌面养成宠物插件（双模式：UIAddOns 宿主版 + global guest 版）
// 只做宠物：无更新检测、无联网、无服务器推送。通知为 UserNotifications 本地通知。
// 养成规则在 LCPetEngine.c（纯 C，可离线测试）；本文件只负责 UI/存档/通知。
// 双模式说明：新版 LC 宿主进程会同时加载 Tweaks/global 与 Tweaks/UIAddOns 两份，
// guest 版（-DLCPET_GUEST_BUILD）类名加 Guest 前缀避免重复注册，且在宿主进程直接退出。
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
#ifdef LCPET_GUEST_BUILD
#define LCPetManager LCPetGuestManager
#define LCPetNotificationDelegate LCPetGuestNotificationDelegate
#define LCPetOverlayView LCPetGuestOverlayView
#define LCPetPanelVC LCPetGuestPanelVC
#define LCPetView LCPetGuestView
#define LCPetWindow LCPetGuestWindow
#define LCPET_WINDOW_CLASS_NAME @"LCPetGuestWindow"
#else
#define LCPET_WINDOW_CLASS_NAME @"LCPetWindow"
#endif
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
// 新版 LC 加载 UIAddOns 宿主插件时，guestAppInfo = @{LCTweakFolder: UIAddOns}，
// 非空但这是宿主进程，绝不能当 guest 信号（LCAppUpdater 就翻过这个车）。
static NSString *LCPetTweakFolderName(void) {
    @try {
        SEL sel = NSSelectorFromString(@"guestAppInfo");
        if ([NSUserDefaults respondsToSelector:sel]) {
            id info = ((id (*)(id, SEL))[NSUserDefaults methodForSelector:sel])(
                NSUserDefaults.class, sel);
            if ([info isKindOfClass:NSDictionary.class]) {
                id folder = info[@"LCTweakFolder"];
                if ([folder isKindOfClass:NSString.class]) return folder;
            }
        }
    } @catch (NSException *e) {}
    return nil;
}
static BOOL LCPetIsUIAddOnHost(void) {
    return [LCPetTweakFolderName() isEqualToString:@"UIAddOns"] &&
           !LCPetBoolSignal(@"isLiveProcess");
}
static BOOL LCPetIsGuestProcess(void) {
    // 绝不缓存：constructor/早期调用时 LC 还没设 guest 信号，缓存会把
    // guest 锁死误判成本体（仅桌面不生效根因之一）。每秒 claim 重判。
    if (LCPetIsUIAddOnHost()) return NO; // UIAddOns 宿主插件：明确本体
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
    LCPetSkinRagdoll,   // 布偶猫（蓝双色，真实感素材包 cat_ 前缀）
    LCPetSkinPanda,     // 大熊猫宝宝（真实感素材包 panda_ 前缀）
    LCPetSkinBeauty,    // 海边妹子（真人漫剧风，素材包 girl_ 前缀）
    LCPetSkinTiger,     // 白老虎（幼年 tiger_cub_ / 成年 tiger_ 两套素材包，按成长阶段切换）
    LCPetSkinRealShiba, // 真实柴犬（赤柴，幼年 rshiba_cub_ / 成年 rshiba_；与卡通柴犬 LCPetSkinShiba 并存）
    LCPetSkinCount
};
static NSString *LCPetSkinName(NSInteger skin) {
    static NSArray *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ names = @[@"Q版猫咪", @"卡通柴犬", @"小熊",
                                      @"垂耳兔", @"青蛙", @"小机器人", @"布偶猫", @"大熊猫", @"海边妹子", @"白老虎", @"真实柴犬"]; });
    return (skin >= 0 && skin < LCPetSkinCount) ? names[skin] : names[0];
}
// 只开放卡通柴犬/布偶猫/大熊猫/海边妹子/白老虎/真实柴犬六档；旧存档无 skin 或未知值默认卡通柴犬
static NSInteger LCPetSkinNormalize(NSInteger skin) {
    return (skin == LCPetSkinRagdoll || skin == LCPetSkinPanda ||
            skin == LCPetSkinBeauty || skin == LCPetSkinTiger ||
            skin == LCPetSkinRealShiba) ? skin : LCPetSkinShiba;
}
// 成长阶段形象：幼年形态（蛋/幼年/儿童）用 <前缀>cub_ 素材，少年/成年用 <前缀> 素材；
// 没有幼年包的形象自动回退原前缀（见 LCPetView assetName: 的素材探测）。
static BOOL LCPetStageIsCub(NSInteger stage) { return stage <= LCPetStageChild; }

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
@property (nonatomic) BOOL allowEmptyAreas; // 允许去没有图标的地方，默认开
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
- (void)applyHostInterfaceState; // 宿主接口：启停/界面变化时撤下或恢复悬浮层（guest 版为空操作）
- (BOOL)desktopOnlyHidesPet; // desktopOnly 且（guest 或不在LC主页）
- (void)scheduleNotifications;
- (void)installNotificationDelegateIfNeeded; // 前台横幅：延迟安全安装+转发宿主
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
                ![NSStringFromClass(w.class) isEqualToString:LCPET_WINDOW_CLASS_NAME]) { win = w; break; }
        if (win) break;
    }
    if (!win) for (UIWindow *w in UIApplication.sharedApplication.windows)
        if (w.windowLevel == UIWindowLevelNormal && !w.hidden &&
            ![NSStringFromClass(w.class) isEqualToString:LCPET_WINDOW_CLASS_NAME]) { win = w; break; }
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
            if ([NSStringFromClass(w.class) isEqualToString:LCPET_WINDOW_CLASS_NAME]) continue;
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

// 多任务小窗：personal 的小窗不是独立 UIWindow。真机截图根因：
// DecoratedAppSceneViewController 的 view 是 UIStackView（类名不含
// DecoratedAppScene），旧版按视图类名匹配永远匹配不到小窗，实际匹配到
// 的是全屏容器 VirtualWindowsHostView（init frame=keyWindow.bounds，
// 被桌面缩放后尺寸过关），于是坐边目标=容器顶部=状态栏，宠物跑最上面。
// 正确识别（同 personal 自己 frontmostWindowVC 的做法）：视图的
// _viewDelegate 是 DecoratedAppSceneViewController，并读其 isMaximized；
// VirtualWindowsHostView 是容器绝不选；LCWindowView 仅作其他版本兜底。
// 多窗并存选最前（z 序最后），不选最大（最大常是后台最大化窗）。
static __weak UIView *LCPetCachedMultiView;
static NSTimeInterval LCPetMultiScanAt;
static id LCPetViewDelegateOf(UIView *v) {
    SEL sel = NSSelectorFromString(@"_viewDelegate");
    if (![v respondsToSelector:sel]) return nil;
    @try { return [v performSelector:sel]; } @catch (NSException *e) { return nil; }
}
static BOOL LCPetMultiIsMaximized(UIView *v) {
    id vc = LCPetViewDelegateOf(v);
    if (vc && [vc respondsToSelector:@selector(isMaximized)]) {
        @try { return [[vc valueForKey:@"isMaximized"] boolValue]; }
        @catch (NSException *e) {}
    }
    return NO;
}
// 窗口坐标系 frame（toView:nil）；坐边时再 convertRect:fromView:nil
// 到 overlay superview，跨窗口（宠物独立窗）坐标才不会错位。
static CGRect LCPetMultiFrameInWindow(UIView *v) {
    return [v convertRect:v.bounds toView:nil];
}
static BOOL LCPetMultiFrameIsWindowed(CGRect f) {
    CGSize sc = UIScreen.mainScreen.bounds.size;
    if (f.size.width < 150 || f.size.height < 150) return NO;
    if (!CGRectIntersectsRect(f, UIScreen.mainScreen.bounds)) return NO;
    // 最大化/接近全屏不坐边：宽高都接近屏幕，或面积占屏 >86%
    if (f.size.width >= sc.width * 0.97 && f.size.height >= sc.height * 0.78)
        return NO;
    if (f.size.width * f.size.height > sc.width * sc.height * 0.86) return NO;
    return YES;
}
static BOOL LCPetMultiViewValid(UIView *v) {
    if (!v || !v.window || v.hidden || v.alpha < 0.05) return NO;
    if (LCPetMultiIsMaximized(v)) return NO; // 最大化：回桌面/隐藏，不去顶部
    return LCPetMultiFrameIsWindowed(LCPetMultiFrameInWindow(v));
}
static void LCPetScanMulti(UIView *v, int depth, int *budget,
                           UIView **best, int *bestPrio) {
    if (!v || depth > 8 || *budget <= 0 || v.hidden || v.alpha < 0.05) return;
    (*budget)--;
    NSString *cn = NSStringFromClass(v.class);
    int prio = 0;
    if ([v isKindOfClass:UIStackView.class]) {
        id vc = LCPetViewDelegateOf(v);
        if (vc && [NSStringFromClass([vc class])
                       containsString:@"DecoratedAppSceneViewController"])
            prio = 2; // 真小窗
    }
    if (!prio && [cn containsString:@"LCWindowView"]) prio = 1; // 兜底
    if (prio && LCPetMultiViewValid(v)) {
        // 同优先级后到者胜=subviews 顺序即 z 序，最前窗口覆盖后台窗
        if (prio >= *bestPrio) { *best = v; *bestPrio = prio; }
        return; // 小窗内部是 guest 场景，不再深挖（省预算、防误选内层）
    }
    for (UIView *sub in v.subviews) {
        if (*budget <= 0) break;
        LCPetScanMulti(sub, depth + 1, budget, best, bestPrio);
    }
}
static UIView *LCPetMultitaskView(void) {
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    UIView *cached = LCPetCachedMultiView;
    BOOL invalidated = NO;
    if (cached) {
        // 缓存每调用都复验（最大化/关窗/尺寸变化立刻失效，不粘住旧窗）；
        // 仍有效且距上次扫描 <2s 直接用（拖动跟随只读 frame，近零开销），
        // 超过则重扫以跟上新开/置前的小窗。
        if (LCPetMultiViewValid(cached) && now - LCPetMultiScanAt < 2.0)
            return cached;
        if (!LCPetMultiViewValid(cached)) {
            LCPetCachedMultiView = nil; invalidated = YES;
        }
    }
    // 刚失效（最大化/关窗）立即重扫找其他小窗，不等节流误掉落
    if (!invalidated && now - LCPetMultiScanAt < 0.5 &&
        !LCPetCachedMultiView) return nil;
    LCPetMultiScanAt = now;
    UIView *best = nil; int bestPrio = 0;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.windowLevel != UIWindowLevelNormal || w.hidden) continue;
            if ([NSStringFromClass(w.class) isEqualToString:LCPET_WINDOW_CLASS_NAME]) continue;
            int budget = 800;
            LCPetScanMulti(w, 0, &budget, &best, &bestPrio);
        }
    }
    BOOL changed = best != LCPetCachedMultiView;
    LCPetCachedMultiView = best;
    if (changed) {
        if (best) {
            CGRect bf = LCPetMultiFrameInWindow(best);
            LCPetLog([NSString stringWithFormat:
                @"multitask found class=%@ frame=%.0f,%.0f %.0fx%.0f",
                NSStringFromClass(best.class),
                bf.origin.x, bf.origin.y, bf.size.width, bf.size.height]);
        } else LCPetLog(@"multitask lost");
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
                ![NSStringFromClass(w.class) isEqualToString:LCPET_WINDOW_CLASS_NAME])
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

#ifndef LCPET_GUEST_BUILD
#pragma mark - 宿主统一插件接口（运行时查找，不链接宿主；旧宿主自动回退）

// personal 宿主的统一接口（LCUITweakHelper，见宿主 docs/AddOnPages.md）：
// 设置页注册之外补了两件通用能力——插件自己的启停查询/通知、宿主当前
// 界面状态查询/通知。LCPet 的悬浮层仍是自建窗口（公开 UIKit，不靠宿主
// 私有符号），但「被关掉时撤下」「整页/设置页打开时不浮在上面」以前只能
// 靠扫宿主私有类名猜：整页插件的 VC 类名任意，猜不出来；开关关掉后代码
// 还在进程里，旧版宠物会继续显示。这两件改走接口；接口不存在（旧宿主）
// 时全部回退到原有类名启发式，行为与旧版一致。guest 跟随（global 版 +
// claim 心跳 + 多任务小窗扫描）不在接口覆盖内，维持原样。
static Class LCPetHostHelper(void) {
    if (!LCPetIsUIAddOnHost()) return nil; // 只在 UIAddOns 宿主模式问宿主
    static Class helper;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ helper = NSClassFromString(@"LCUITweakHelper"); });
    return helper;
}
// 宿主界面状态：0 unknown / 1 桌面 / 2 设置 / 3 应用源 / 4 插件整页 /
// 5 单个 app 设置。无接口或宿主还没说返回 -1，调用方回退类名启发式。
static NSInteger LCPetHostSurface(void) {
    Class helper = LCPetHostHelper();
    SEL sel = NSSelectorFromString(@"hostSurface");
    if (!helper || ![helper respondsToSelector:sel]) return -1;
    NSInteger surface = ((NSInteger (*)(id, SEL))[helper methodForSelector:sel])(helper, sel);
    return surface > 0 ? surface : -1;
}
// 本插件当前是否启用（总开关 + 自己开关）。无接口返回 YES：旧宿主没有
// 即时撤下这回事，不能因此把宠物关掉。必须从本 dylib 直接调用，宿主
// 按调用镜像认归属。
static BOOL LCPetHostAddOnEnabled(void) {
    Class helper = LCPetHostHelper();
    SEL sel = NSSelectorFromString(@"isCurrentAddOnEnabled");
    if (!helper || ![helper respondsToSelector:sel]) return YES;
    return ((BOOL (*)(id, SEL))[helper methodForSelector:sel])(helper, sel);
}
#endif

#pragma mark - 程序绘制的原创小宠物（无版权素材）

typedef NS_ENUM(NSInteger, LCPetExpression) {
    LCPetExprNormal, LCPetExprHappy, LCPetExprSad, LCPetExprHungry,
    LCPetExprDirty, LCPetExprTired, LCPetExprSleeping, LCPetExprSick, LCPetExprEgg
};

@interface LCPetView : UIView
@property (nonatomic) NSInteger skin; // LCPetSkin
@property (nonatomic) NSInteger stage; // LCPetStage，决定幼年/成年素材（跨阶段自动换形象）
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
- (void)resetFlipAndFade; // 朝向翻转/交叉淡化层强制复位（cleanup 统一调用）
- (BOOL)playIconSleep; // 图标上趴睡：sleep 尾段呼吸 loop
- (NSString *)playEntryPose; // 进入桌面随机姿势（与养成状态一致），返回姿势名
- (BOOL)playTailSitSeconds:(double)sec; // 坐边尾巴下垂摆动（anim_tail），缺失回退 idle
- (BOOL)playPeekSeconds:(double)sec; // 躲图标后探头：裁剪只露头（无渐隐 mask）
- (BOOL)playClimb; // 从图标后探头爬上图标顶（anim_climb，图标已抠除）
- (BOOL)playBackScratch; // 背对扒拉图标扭头看（anim_back，图标已抠除）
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
    NSString *_posture; // sit/stand/lie/roll/tail/peek/climb/back/walk/bath
    NSMutableArray *_transitionQueue; BOOL _playingSegment;
    NSUInteger _transitionToken;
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
// 形象素材前缀：柴犬保持原名（兼容已有素材包），布偶猫 cat_、大熊猫 panda_、
// 海边妹子 girl_、白老虎 tiger_，多套共存。幼年阶段（蛋/幼年/儿童）优先用
// <前缀>cub_ 幼年包（如白老虎 tiger_cub_），探测不到幼年素材时回退原前缀，
// 这样以后给任何形象补幼年包只需放素材、不用改代码。
- (NSString *)skinAssetPrefix {
    if (_skin == LCPetSkinRagdoll) return @"cat_";
    if (_skin == LCPetSkinPanda) return @"panda_";
    if (_skin == LCPetSkinBeauty) return @"girl_";
    if (_skin == LCPetSkinTiger) return @"tiger_";
    if (_skin == LCPetSkinRealShiba) return @"rshiba_";
    return @""; // 卡通柴犬保持原名
}
- (BOOL)usesCubAssets {
    if (_skin == LCPetSkinShiba) return NO; // 卡通柴犬各阶段保持原样，即使 assets 残留旧 cub_ 文件也不切
    if (!LCPetStageIsCub(_stage)) return NO;
    NSString *cub = [[self skinAssetPrefix] stringByAppendingString:@"cub_"];
    return [LCPetView assetPath:[cub stringByAppendingString:@"anim_idle_00"]] != nil ||
           [LCPetView assetPath:[cub stringByAppendingString:@"pose_sit"]] != nil;
}
- (NSString *)assetName:(NSString *)name {
    NSString *prefix = [self skinAssetPrefix];
    if ([self usesCubAssets]) prefix = [prefix stringByAppendingString:@"cub_"];
    return [prefix stringByAppendingString:name];
}
- (UIImage *)imageForAsset:(NSString *)name {
    return [LCPetView imageFromAsset:[self assetName:name]];
}
// 帧动画：assets/anim_<name>_00.webp 起连续编号，探测到断号为止
- (NSArray *)framesForAnim:(NSString *)name {
    if (!_animCache) _animCache = [NSMutableDictionary dictionary];
    id cached = _animCache[name];
    if (cached) return cached == NSNull.null ? nil : cached;
    NSMutableArray *frames = [NSMutableArray array];
    for (int i = 0; i < 256; i++) {
        NSString *path = [LCPetView assetPath:[self assetName:
            [NSString stringWithFormat:@"anim_%@_%02d", name, i]]];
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
    if (!_playingSegment) { // 直接播新动作作废旧过渡队列
        [_transitionQueue removeAllObjects]; _transitionToken++;
    }
    NSInteger n = (NSInteger)all.count;
    BOOL reverse = from > to; // from>to=倒放（如 stand 尾段倒放=坐下）
    double lo = MIN(from, to), hi = MAX(from, to);
    NSInteger a = MAX(0, MIN(n - 1, (NSInteger)(n * lo)));
    NSInteger b = MAX(a + 1, MIN(n, (NSInteger)ceil(n * hi)));
    NSMutableArray *frames = [[all subarrayWithRange:NSMakeRange(a, b - a)] mutableCopy];
    if (reverse) {
        NSMutableArray *rev = [NSMutableArray array];
        for (NSInteger i = (NSInteger)frames.count - 1; i >= 0; i--) [rev addObject:frames[i]];
        frames = rev;
    }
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
        NSUInteger fadeGen = gen;
        [UIView animateWithDuration:0.15 animations:^{ _fadeView.alpha = 0; }
            completion:^(BOOL done) {
                // 旧淡化完成回调不得藏掉新动画刚启用的淡化层
                if (fadeGen == _animGen) { _fadeView.hidden = YES; _fadeView.alpha = 0; }
            }];
    }
    (void)gen;
    _currentAnim = [name copy];
    // 姿势跟踪：动作切换靠它决定中间过渡段，不硬切
    if ([name isEqualToString:@"walk"]) _posture = @"walk";
    else if ([name isEqualToString:@"play"]) _posture = @"roll";
    else if ([name isEqualToString:@"sleep"]) _posture = from >= 0.8 ? @"lie" : @"yawn";
    else if ([name isEqualToString:@"sick"]) _posture = @"lie";
    else if ([name isEqualToString:@"stand"]) _posture = reverse ? @"sit" : @"stand";
    else if ([name isEqualToString:@"tail"]) _posture = @"tail";
    else if ([name isEqualToString:@"climb"]) _posture = @"climb";
    else if ([name isEqualToString:@"back"]) _posture = @"back";
    else if ([name isEqualToString:@"peek"]) _posture = @"peek";
    else if ([name isEqualToString:@"bath"]) _posture = @"bath";
    else _posture = @"sit"; // idle/wave/eat/frisbee/hungry/dirty 都是坐姿系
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
            // 一次性动作播完：经中间姿势回坐姿状态，不硬切
            __strong LCPetView *strongSelf = self;
            [self transitionToSitThen:^{
                strongSelf->_stateKey = nil; [strongSelf updateShibaLayers];
            }];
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
// 动作过渡队列：段=[name,from,to,fps,pingPong]，逐段播完再回调。
// 打滚后先爬起、趴睡醒先伸懒腰、站到坐倒放 stand 段，任何切换经中间姿势。
- (void)playSegments:(NSArray *)segs then:(void (^)(void))done {
    if (!_transitionQueue) _transitionQueue = [NSMutableArray array];
    [_transitionQueue removeAllObjects];
    for (NSArray *seg in segs) [_transitionQueue addObject:seg];
    NSUInteger token = ++_transitionToken;
    double total = 0;
    for (NSArray *seg in segs) {
        NSArray *all = [self framesForAnim:seg[0]];
        if (all) total += all.count * fabs([seg[2] doubleValue] - [seg[1] doubleValue])
                          / MAX(1.0, [seg[3] doubleValue]);
    }
    _poseUntil = NSDate.date.timeIntervalSince1970 + total + 0.15;
    __strong LCPetView *strongSelf = self;
    __block void (^step)(void);
    step = ^{
        if (strongSelf->_transitionToken != token) return; // 被新动作取代
        if (!strongSelf->_transitionQueue.count) {
            strongSelf->_poseUntil = 0;
            if (done) done();
            return;
        }
        NSArray *seg = strongSelf->_transitionQueue.firstObject;
        strongSelf->_transitionQueue =
            [[strongSelf->_transitionQueue subarrayWithRange:
                NSMakeRange(1, strongSelf->_transitionQueue.count - 1)] mutableCopy];
        strongSelf->_playingSegment = YES;
        BOOL ok = [strongSelf playAnim:seg[0] from:[seg[1] doubleValue]
            to:[seg[2] doubleValue] fps:[seg[3] doubleValue] loop:NO
            pingPong:[seg[4] boolValue] then:^{ step(); }];
        strongSelf->_playingSegment = NO;
        if (!ok) step(); // 帧缺失跳过该段，不卡队列
    };
    step();
}
// 回到坐姿 idle 前的中间姿势；已是坐姿直接回调
- (void)transitionToSitThen:(void (^)(void))done {
    NSArray *segs = nil;
    if ([_posture isEqualToString:@"roll"]) // 打滚后先爬起来再坐
        segs = @[@[@"stand", @0, @0.55, @10, @NO], @[@"idle", @0, @0.3, @8, @YES]];
    else if ([_posture isEqualToString:@"lie"]) // 趴睡/生病醒来先伸懒腰再站起坐好
        segs = @[@[@"sleep", @0, @0.22, @7, @YES], @[@"stand", @0, @0.55, @10, @NO]];
    else if ([_posture isEqualToString:@"stand"]) // 站到坐：stand 段倒放
        segs = @[@[@"stand", @0.85, @0.35, @12, @NO]]; // 0.85后食盆入镜，绝不播
    else if ([_posture isEqualToString:@"climb"] ||
             [_posture isEqualToString:@"back"] ||
             [_posture isEqualToString:@"peek"])
        segs = @[@[@"stand", @0, @0.5, @10, @NO]];
    else if ([_posture isEqualToString:@"bath"]) // 洗完抖抖水再坐
        segs = @[@[@"wave", @0.375, @0.625, @12, @NO]];
    else if ([_posture isEqualToString:@"tail"] ||
             [_posture isEqualToString:@"walk"] ||
             [_posture isEqualToString:@"yawn"])
        segs = @[@[@"idle", @0, @0.3, @8, @YES]];
    if (!segs) { if (done) done(); return; }
    LCPetLog([NSString stringWithFormat:@"transition posture=%@ segs=%lu",
              _posture, (unsigned long)segs.count]);
    [self playSegments:segs then:^{
        _posture = @"sit";
        if (done) done();
    }];
}
- (BOOL)playWalkFacingLeft:(BOOL)left {
    _fadeView.hidden = YES; _fadeView.alpha = 0; // 奔跑前清淡化层，吃食帧/食盆不残留跟跑
    // 朝左水平翻转帧图层（不碰 petView.transform，拖动/呼吸互不打架）
    CGAffineTransform flip = left ? CGAffineTransformMakeScale(-1, 1)
                                  : CGAffineTransformIdentity;
    _poseView.transform = flip; _fadeView.transform = flip;
    _poseUntil = NSDate.date.timeIntervalSince1970 + 30; // 漫步期间不被状态刷新打断
    if ([_currentAnim isEqualToString:@"walk"] && _animLooping && _link)
        return YES; // 已在跑：只翻向，绝不每段重启帧序列（旧版每 waypoint 重播=腿不动滑行）
    if ([_posture isEqualToString:@"sit"] || [_posture isEqualToString:@"tail"]) {
        // 坐到站先走 stand 帧再跑，不从坐姿硬切跑步
        __strong LCPetView *strongSelf = self;
        [self playSegments:@[@[@"stand", @0, @0.6, @16, @NO]] then:^{
            [strongSelf playAnim:@"walk" from:0 to:1 fps:12 loop:YES
                        pingPong:NO then:nil];
            strongSelf->_poseUntil = NSDate.date.timeIntervalSince1970 + 30;
        }];
        return YES;
    }
    if ([self playAnim:@"walk" from:0 to:1 fps:12 loop:YES pingPong:NO then:nil])
        return YES;
    // 素材未到：stand 帧往返 + overlay 位移，看起来像小步挪过去
    return [self playAnim:@"stand" from:0 to:0.85 fps:10 loop:YES pingPong:YES then:nil];
}
- (BOOL)playIconSleep {
    _poseUntil = NSDate.date.timeIntervalSince1970 + 120;
    return [self playAnim:@"sleep" from:0.82 to:1 fps:4 loop:YES pingPong:YES then:nil];
}
// 进入桌面时的姿势：像它一直在那生活，不是每次都坐着等你。
// 睡/病/饿/脏按状态；醒着随机打滚/挥爪/站立张望/挠痒/汪汪/小跳/坐，
// 持续数秒后由播放器回调或定时回状态动画。同一姿势不连续两次。
- (BOOL)entryLoop:(NSString *)name from:(double)from to:(double)to
              fps:(double)fps seconds:(double)sec {
    if (![self playAnim:name from:from to:to fps:fps loop:YES pingPong:YES then:nil])
        return NO;
    _poseUntil = NSDate.date.timeIntervalSince1970 + sec;
    NSUInteger gen = _animGen;
    __strong LCPetView *strongSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (strongSelf->_animGen != gen) return; // 已被触摸/新动作取代
        strongSelf->_poseUntil = 0;
        [strongSelf transitionToSitThen:^{
            strongSelf->_stateKey = nil;
            [strongSelf updateShibaLayers];
        }];
    });
    return YES;
}
- (NSString *)playEntryPose {
    [self resetFlipAndFade];
    _poseUntil = 0;
    switch (self.expression) {
        case LCPetExprEgg: return @"egg";
        case LCPetExprSleeping:
            return [self playIconSleep] ? @"sleep-lie" : @"sleep";
        case LCPetExprSick:
            return [self entryLoop:@"sick" from:0.55 to:1 fps:4 seconds:8]
                ? @"sick-lie" : @"sick";
        case LCPetExprHungry: { // 讨食帧动画持续一会儿，缺失才静态 pose
            if ([self entryLoop:@"hungry" from:0 to:1 fps:8 seconds:6])
                return @"hungry-beg";
            UIImage *img = [self imageForAsset:@"pose_hungry"];
            if (img) {
                [self stopAnim]; _poseView.image = img; _poseView.hidden = NO;
                _poseUntil = NSDate.date.timeIntervalSince1970 + 5;
                __strong LCPetView *strongSelf = self;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (NSDate.date.timeIntervalSince1970 < strongSelf->_poseUntil) return;
                    strongSelf->_poseUntil = 0; strongSelf->_stateKey = nil;
                    [strongSelf updateShibaLayers];
                });
                return @"hungry-beg";
            }
            break;
        }
        case LCPetExprDirty: case LCPetExprSad:
            if ([self entryLoop:@"dirty" from:0 to:1 fps:8 seconds:6])
                return @"dirty-sad";
            if ([self entryLoop:@"idle" from:0.35 to:0.6 fps:5 seconds:6])
                return @"sad-look";
            break;
        case LCPetExprTired: // 困但没睡：打哈欠趴一会儿
            if ([self entryLoop:@"sleep" from:0 to:0.22 fps:6 seconds:6])
                return @"yawn-lie";
            break;
        default: break;
    }
    static NSString *lastEntryPose;
    NSArray *poses = @[@"play", @"wave", @"stand", @"look", @"scratch",
                       @"peek", @"jump", @"tail", @"frisbeehold"];
    int weights[9] = {3, 2, 2, 2, 2, 1, 1, 3, 2}; // 坐边垂尾巴是招牌姿势
    int total = 0;
    for (int i = 0; i < 9; i++) if (![poses[i] isEqualToString:lastEntryPose]) total += weights[i];
    int roll = (int)arc4random_uniform((uint32_t)total), pick = 7;
    for (int i = 0; i < 9; i++) {
        if ([poses[i] isEqualToString:lastEntryPose]) continue;
        if (roll < weights[i]) { pick = i; break; }
        roll -= weights[i];
    }
    NSString *pose = poses[pick];
    BOOL ok = NO;
    if ([pose isEqualToString:@"play"]) // 打滚翻肚皮整段
        ok = [self playAnim:@"play" from:0 to:1 fps:12 loop:NO pingPong:NO then:nil];
    else if ([pose isEqualToString:@"scratch"]) // 挠痒喷嚏段往返
        ok = [self entryLoop:@"play" from:0 to:0.5 fps:10 seconds:5];
    else if ([pose isEqualToString:@"wave"])
        ok = [self entryLoop:@"wave" from:0 to:0.375 fps:10 seconds:4];
    else if ([pose isEqualToString:@"peek"]) // 躲图标后只露头
        ok = [self playPeekSeconds:5];
    else if ([pose isEqualToString:@"jump"])
        ok = [self playAnim:@"wave" from:0.625 to:1 fps:12 loop:NO pingPong:NO then:nil];
    else if ([pose isEqualToString:@"stand"]) // 站立张望持续
        ok = [self entryLoop:@"stand" from:0.4 to:0.85 fps:6 seconds:6];
    else if ([pose isEqualToString:@"look"])
        ok = [self entryLoop:@"idle" from:0.35 to:0.6 fps:6 seconds:6];
    else if ([pose isEqualToString:@"tail"]) // 坐图标边尾巴垂下摆
        ok = [self playTailSitSeconds:7];
    else if ([pose isEqualToString:@"frisbeehold"]) // 叼飞盘坐着摇尾巴
        ok = [self entryLoop:@"frisbeehold" from:0 to:1 fps:10 seconds:6];
    if (!ok) { [self endWalkAndSit]; return @"sit"; }
    lastEntryPose = pose;
    return pose;
}
- (BOOL)playTailSitSeconds:(double)sec {
    // 坐图标顶/窗口边：尾巴垂在边缘外左右摆。sec<=0=驻留循环（小窗坐边）
    if (sec > 0) return [self entryLoop:@"tail" from:0 to:1 fps:10 seconds:sec];
    if ([_currentAnim isEqualToString:@"tail"] && _animLooping) {
        _poseUntil = NSDate.date.timeIntervalSince1970 + 120; // 已在垂尾巴，不重启帧
        return YES;
    }
    if ([self playAnim:@"tail" from:0 to:1 fps:10 loop:YES pingPong:YES then:nil]) {
        _poseUntil = NSDate.date.timeIntervalSince1970 + 120;
        return YES;
    }
    return [self playAnim:@"idle" from:0 to:1 fps:6 loop:YES pingPong:YES then:nil];
}
- (BOOL)playClimb {
    return [self playAnim:@"climb" from:0 to:1 fps:10 loop:NO pingPong:NO then:nil];
}
- (BOOL)playBackScratch {
    return [self playAnim:@"back" from:0 to:1 fps:10 loop:NO pingPong:NO then:nil];
}
- (void)resetFlipAndFade {
    _poseView.transform = CGAffineTransformIdentity;
    _fadeView.transform = CGAffineTransformIdentity;
    _fadeView.alpha = 0; _fadeView.hidden = YES;
    // 探头裁剪强制恢复完整帧（下半身透明残留绝不重演）
    _poseView.frame = self.bounds; _fadeView.frame = self.bounds;
    _poseView.layer.contentsRect = CGRectMake(0, 0, 1, 1);
    _fadeView.layer.contentsRect = CGRectMake(0, 0, 1, 1);
}
- (BOOL)playPeekSeconds:(double)sec {
    // 躲任意图标后面只露头/耳朵：硬裁剪帧上半部，不用渐隐 mask，
    // 结束/打断经 resetFlipAndFade 完整恢复。
    BOOL ok = [self entryLoop:@"idle" from:0.35 to:0.6 fps:6 seconds:sec];
    if (!ok) ok = [self entryLoop:@"idle" from:0 to:1 fps:6 seconds:sec];
    if (!ok) return NO;
    CGFloat h = self.bounds.size.height;
    _poseView.frame = CGRectMake(0, 0, self.bounds.size.width, h * 0.58);
    _poseView.layer.contentsRect = CGRectMake(0, 0, 1, 0.58);
    _fadeView.hidden = YES; _fadeView.alpha = 0;
    // 探头上下 bobbing
    CAKeyframeAnimation *bob = [CAKeyframeAnimation
        animationWithKeyPath:@"transform.translation.y"];
    bob.values = @[@6, @-4, @6]; bob.keyTimes = @[@0, @0.5, @1];
    bob.duration = 1.1; bob.repeatCount = MAX(1, (float)(sec / 1.1));
    [self.layer addAnimation:bob forKey:@"peekBob"];
    NSUInteger gen = _animGen;
    __strong LCPetView *strongSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (strongSelf->_animGen != gen) return;
        [strongSelf.layer removeAnimationForKey:@"peekBob"];
        [strongSelf resetFlipAndFade];
    });
    return YES;
}
- (void)endWalkAndSit {
    [self resetFlipAndFade];
    _poseUntil = 0;
    NSString *desired = [self desiredStateKey];
    BOOL sleepOrSick = [desired isEqualToString:@"sleep"] ||
                       [desired isEqualToString:@"sick"];
    if (sleepOrSick && [desired isEqualToString:_stateKey]) {
        // 已在睡觉/生病尾段 loop：触摸/打断只复位朝向，绝不重播 intro
        [self resumeAnimIfNeeded];
        return;
    }
    if (sleepOrSick) { // 从跑动切回睡/病：直接尾段
        _skipNextIntro = YES; _stateKey = nil; [self updateShibaLayers]; return;
    }
    __strong LCPetView *strongSelf = self;
    [self transitionToSitThen:^{ // 打滚爬起/睡醒伸懒腰/站下坐下，再回 idle
        strongSelf->_stateKey = nil;
        [strongSelf updateShibaLayers];
    }];
}
- (void)pauseAnim { [_link invalidate]; _link = nil; }
- (void)stopAnim {
    _animGen++; // 作废待执行的完成回调
    [_transitionQueue removeAllObjects]; _transitionToken++;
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
    return [LCPetView assetPath:[self assetName:@"anim_idle_00"]] != nil ||
           [LCPetView assetPath:[self assetName:@"pose_sit"]] != nil;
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
    if ([[overlay valueForKey:@"hostInteracting"] boolValue]) return; // 拖图标中不解码新帧
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    BOOL happy = self.expression == LCPetExprHappy;
    // 加权随机：心情好多挥爪/跳，心情一般多张望/哈欠；同一动作不连着来两次
    BOOL night = LCPetIsNight();
    if (night && arc4random_uniform(2)) return; // 夜里少演，偶尔才动一下
    NSArray *acts = @[@"stand", @"wave", @"bark", @"jump", @"look", @"yawn", @"play", @"frisbeehold"];
    // play=挠痒/喷嚏/翻肚皮（anim_play_*，素材未到自动跳过）；夜里哈欠权重翻倍
    int weights[8] = {3, happy ? 4 : 2, happy ? 3 : 2, happy ? 4 : 1,
                      happy ? 2 : 4, (happy ? 1 : 3) * (night ? 3 : 1), 3, happy ? 4 : 2};
    int total = 0;
    for (int i = 0; i < 8; i++) if (![acts[i] isEqualToString:_lastIdleAct]) total += weights[i];
    int roll = (int)arc4random_uniform((uint32_t)total), pick = 0;
    for (int i = 0; i < 8; i++) {
        if ([acts[i] isEqualToString:_lastIdleAct]) continue;
        if (roll < weights[i]) { pick = i; break; }
        roll -= weights[i];
    }
    NSString *act = acts[pick];
    BOOL ok = NO;
    NSString *line = nil;
    int lineChance = 15; // 台词低频，别吵
    if ([act isEqualToString:@"stand"]) {
        ok = [self playAnim:@"stand" from:0 to:0.85 fps:12 loop:NO pingPong:NO then:nil];
        line = @"活动活动~";
    } else if ([act isEqualToString:@"wave"]) {
        // wave 段 64 帧：前段挥爪（与摸摸截短段一致）
        ok = [self playAnim:@"wave" from:0 to:0.375 fps:12 loop:NO pingPong:NO then:nil];
        line = @"嘿嘿~"; lineChance = 20;
    } else if ([act isEqualToString:@"bark"]) {
        // wave 中段张嘴汪汪两次
        ok = [self playAnim:@"wave" from:0.375 to:0.625 fps:12 loop:NO pingPong:NO then:nil];
        line = _skin == LCPetSkinRagdoll ? @"喵~" : (_skin == LCPetSkinPanda ? @"嘤~" : (_skin == LCPetSkinBeauty ? @"嗯~" : (_skin == LCPetSkinTiger ? (LCPetStageIsCub(_stage) ? @"嗷呜~" : @"吼~") : (_skin == LCPetSkinRealShiba && LCPetStageIsCub(_stage) ? @"汪呜~" : @"汪！")))); lineChance = 50;
    } else if ([act isEqualToString:@"jump"]) {
        // wave 后段跳起落地
        ok = [self playAnim:@"wave" from:0.625 to:1 fps:12 loop:NO pingPong:NO then:nil];
        line = @"蹦！"; lineChance = 20;
    } else if ([act isEqualToString:@"look"]) {
        // idle 中段慢速往返，像转头张望
        ok = [self playAnim:@"idle" from:0.35 to:0.6 fps:6 loop:NO pingPong:YES then:nil];
        line = @"嗯？那边有什么？";
    } else if ([act isEqualToString:@"frisbeehold"]) {
        // 想玩：叼着飞盘坐着摇尾巴期待（anim_frisbeehold_*，缺失跳过）
        ok = [self entryLoop:@"frisbeehold" from:0 to:1 fps:10 seconds:6];
        line = @"陪我玩飞盘嘛~"; lineChance = 45;
        if (!ok) { _lastIdleAct = act; return; }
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
    } else if ([name isEqualToString:@"hungry"] &&
               [self playAnim:@"hungry" from:0 to:1 fps:8 loop:NO pingPong:YES then:nil]) {
        return;
    } else if (([name isEqualToString:@"dirty"] || [name isEqualToString:@"sad"]) &&
               [self playAnim:@"dirty" from:0 to:1 fps:8 loop:NO pingPong:YES then:nil]) {
        return;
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
    UIImage *img = [self imageForAsset:[@"pose_" stringByAppendingString:name]];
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
// dirty/sad 走 anim_dirty 脏脏帧，hungry 走 anim_hungry 讨食帧；tired 走 idle。
- (NSString *)desiredStateKey {
    switch (self.expression) {
        case LCPetExprEgg: return @"egg";
        case LCPetExprSleeping: return @"sleep";
        case LCPetExprSick: return @"sick";
        case LCPetExprHungry: return @"hungry";
        case LCPetExprDirty: case LCPetExprSad: return @"dirty";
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
    NSString *prevKey = _stateKey;
    _stateKey = key;
    __strong LCPetView *strongSelf = self;
    BOOL ok = NO;
    if ([key isEqualToString:@"idle"] &&
        ([prevKey isEqualToString:@"sleep"] || [prevKey isEqualToString:@"sick"])) {
        // 睡醒/病好：先伸懒腰站起来，再坐好 idle，不从趴姿硬切坐姿
        _posture = @"lie";
        [self transitionToSitThen:^{
            strongSelf->_stateKey = nil; [strongSelf updateShibaLayers];
        }];
        return;
    }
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
    } else if ([key isEqualToString:@"hungry"]) {
        // 讨食：双爪拜拜往返循环，不再静态 pose_hungry
        ok = [self playAnim:@"hungry" from:0 to:1 fps:8 loop:YES pingPong:YES then:nil];
    } else if ([key isEqualToString:@"dirty"]) {
        // 脏脏：闻爪抖灰往返循环，不再静态 pose_sad、不借 sick
        ok = [self playAnim:@"dirty" from:0 to:1 fps:8 loop:YES pingPong:YES then:nil];
    } else if ([key isEqualToString:@"idle"]) {
        ok = [self playAnim:@"idle" from:0 to:1 fps:6 loop:YES pingPong:YES then:nil]; // idle 6fps 省电
    }
    if (!ok) { // 帧缺失：静态 pose 兜底（旧素材包兼容）
        [self stopAnim];
        _stateKey = key; // stopAnim 清了 key，恢复防每秒重载静态图
        NSString *p = [self poseForExpression];
        UIImage *img = [self imageForAsset:[@"pose_" stringByAppendingString:p]];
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
- (void)setStage:(NSInteger)stage {
    BOOL wasCub = LCPetStageIsCub(_stage), isCub = LCPetStageIsCub(stage);
    _stage = stage;
    if (wasCub == isCub) return; // 同形态内阶段变化不换素材
    // 长大了/回到幼年：旧形态帧缓存全清，状态动画按新形态素材重播
    [self stopAnim];
    [_animCache removeAllObjects];
    _stateKey = nil; _poseUntil = 0;
    [self updateShibaLayers]; [self setNeedsDisplay];
}
- (void)setSkin:(NSInteger)skin {
    skin = LCPetSkinNormalize(skin); // 只开放六档（卡通柴犬/真实柴犬/布偶猫/大熊猫/海边妹子/白老虎）
    if (_skin == skin && _stateKey) return; // refresh 反复 setSkin 不重启
    BOOL changed = _skin != skin;
    _skin = skin;
    if (changed) { // 换形象：旧帧缓存全清，状态动画按新素材重播
        [self stopAnim];
        [_animCache removeAllObjects];
        _stateKey = nil; _poseUntil = 0;
    }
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
                          [UIColor colorWithRed:0.55 green:0.75 blue:0.90 alpha:0.9],
                          [UIColor colorWithRed:0.65 green:0.70 blue:0.80 alpha:0.9],
                          [UIColor colorWithRed:0.30 green:0.30 blue:0.32 alpha:0.9],
                          [UIColor colorWithRed:0.98 green:0.80 blue:0.70 alpha:0.9],
                          [UIColor colorWithRed:0.75 green:0.75 blue:0.78 alpha:0.9],
                          [UIColor colorWithRed:0.95 green:0.62 blue:0.35 alpha:0.9]][self.skin % LCPetSkinCount];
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
        [UIColor colorWithRed:0.82 green:0.86 blue:0.90 alpha:1], // 小机器人 银灰
        [UIColor colorWithRed:0.78 green:0.80 blue:0.86 alpha:1], // 布偶猫 蓝灰（素材缺失兜底）
        [UIColor colorWithRed:0.98 green:0.97 blue:0.94 alpha:1], // 大熊猫 白（素材缺失兜底）
        [UIColor colorWithRed:0.99 green:0.88 blue:0.78 alpha:1], // 海边妹子 肤色（素材缺失兜底）
        [UIColor colorWithRed:0.97 green:0.96 blue:0.94 alpha:1], // 白老虎 雪白（素材缺失兜底）
        [UIColor colorWithRed:0.94 green:0.60 blue:0.32 alpha:1]];// 真实柴犬 赤柴橙（素材缺失兜底）
    NSArray *bellyColors = @[
        [UIColor colorWithRed:1 green:0.96 blue:0.90 alpha:1],
        [UIColor colorWithRed:1 green:0.97 blue:0.92 alpha:1],
        [UIColor colorWithRed:0.90 green:0.78 blue:0.62 alpha:1],
        [UIColor colorWithRed:1 green:0.98 blue:0.98 alpha:1],
        [UIColor colorWithRed:0.92 green:0.98 blue:0.85 alpha:1],
        [UIColor colorWithRed:0.65 green:0.78 blue:0.88 alpha:1],
        [UIColor colorWithRed:1 green:0.99 blue:0.98 alpha:1],
        [UIColor colorWithRed:0.95 green:0.93 blue:0.88 alpha:1],
        [UIColor colorWithRed:1 green:0.98 blue:0.95 alpha:1],
        [UIColor colorWithRed:0.92 green:0.91 blue:0.89 alpha:1],
        [UIColor colorWithRed:1 green:0.97 blue:0.92 alpha:1]];
    UIColor *body = self.expression == LCPetExprSick
        ? [UIColor colorWithRed:0.78 green:0.86 blue:0.72 alpha:1] : bodyColors[skin];
    UIColor *dark = [UIColor colorWithRed:0.25 green:0.18 blue:0.14 alpha:1];
    UIColor *eyeColor = skin == LCPetSkinRobot
        ? [UIColor colorWithRed:0.15 green:0.85 blue:0.90 alpha:1] : dark;
    UIColor *innerEar = [UIColor colorWithRed:0.98 green:0.62 blue:0.62 alpha:1];

    // 耳朵 / 头顶特征
    [body setFill];
    if (skin == LCPetSkinCat || skin == LCPetSkinShiba || skin == LCPetSkinRagdoll || skin == LCPetSkinRealShiba) { // 尖耳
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
    } else if (skin == LCPetSkinBear || skin == LCPetSkinPanda || skin == LCPetSkinTiger) { // 圆耳（熊猫黑耳）
        if (skin == LCPetSkinPanda) [dark setFill];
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
    } else if (skin == LCPetSkinShiba || skin == LCPetSkinRealShiba) { // 白口鼻 + 豆豆眉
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

// 本地 stub 未声明的 UIKit 既有 API（真机 SDK 本就有，分类重声明无副作用）
@class NSSet, UITouch;
@interface UIGestureRecognizer (LCPetCompat)
@property (nonatomic, assign) id delegate;
@property (nonatomic) BOOL enabled, cancelsTouchesInView;
@property (nonatomic) BOOL delaysTouchesBegan, delaysTouchesEnded;
- (void)requireGestureRecognizerToFail:(UIGestureRecognizer *)other;
@end
@interface UILongPressGestureRecognizer (LCPetCompat)
@property (nonatomic) CGFloat allowableMovement;
@end
@interface UIView (LCPetCompat)
- (void)removeGestureRecognizer:(UIGestureRecognizer *)g;
- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event;
- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event;
- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event;
@end
@interface CALayer (LCPetCompat)
@property (nonatomic, readonly) NSArray *animationKeys;
@end

@interface LCPetOverlayView : UIView
@property (nonatomic, strong) LCPetView *petView;
@property (nonatomic, strong) UILabel *bubble;
@property (nonatomic) BOOL docked;
@property (nonatomic, readonly) BOOL walking; // 跑动中：位置/alpha 单一来源，ensure 不抢写
@property (nonatomic, readonly) BOOL dragging;
@property (nonatomic, readonly) BOOL hostInteracting; // 拖图标中：全停让路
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
- (void)stopWalk;        // 统一打断：冻结位置+清 mask/alpha/transform+回状态动画
- (void)reconcileVisualState; // ensure 安全网：非动作期强制清残留（mask 永不合法）
@end

@interface LCPetOverlayView (LCPetPrivate)
- (void)cleanupVisualState;
- (void)finishCurrentAction;
- (NSUInteger)beginIconAction;
- (void)interruptCurrentActionPreservingSurface:(BOOL)preserve;
- (void)finishIconPlay:(NSUInteger)gen;
- (void)finishIconPlay:(NSUInteger)gen keepDockGuard:(BOOL)keepDock
             keepMulti:(BOOL)keepMulti keepFolder:(BOOL)keepFolder;
- (CGPoint)standingCenterCol:(NSInteger)c row:(NSInteger)r;
- (CGPoint)dockStandingCenterCol:(NSInteger)c;
- (CGPoint)pillStandingCenter;
- (CGPoint)nearestStandingCenterToPoint:(CGPoint)pt;
- (BOOL)iconPlayGuardOK;
- (BOOL)feetOnSurface;
- (CGPoint)tailSeatCenterForStanding:(CGPoint)standing; // 坐面贴边，尾巴悬空垂在边缘外
- (NSArray *)largeFolderTiles;
- (NSDictionary *)layoutSlotInfo; // occupied/empty 槽位 + 大文件夹 tile（布局存档）
- (BOOL)randomSlotFrom:(NSArray *)slots col:(NSInteger *)oc row:(NSInteger *)orr;
- (CGPoint)emptyStandingCenterCol:(NSInteger)c row:(NSInteger)r;
- (CGPoint)multiSeatTargetForFrame:(CGRect)mf; // 小窗上边缘坐位（superview 坐标）
- (void)startMultiFollow; // 拖小窗实时跟随（30Hz 只读 frame）
- (void)stopMultiFollow;
- (void)detectFolderEditIn:(UIWindow *)home; // 文件夹面板/编辑模式低频检测+互动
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
    NSInteger _surfPage; NSTimeInterval _surfFellAt; NSUInteger _surfToken; BOOL _surfObserving;
    BOOL _folderOpen; BOOL _editMode; NSTimeInterval _lastSceneDetectAt;
    CGRect _folderPanelRect; int _folderMiss, _editMiss; BOOL _folderSqueezed;
    NSTimeInterval _lastScrollSearch; NSTimeInterval _walkWatchSince;
    BOOL _walkFirstDone;
    UIWindow *_multiWin; BOOL _onMultiWin; CADisplayLink *_multiFollowLink; CGRect _lastMultiFrame;
    BOOL _dockGuard; BOOL _pillSleep; NSTimeInterval _lastWelcomeAt;
    BOOL _hostInteracting; __weak UIWindow *_monitoredWin;
    UIGestureRecognizer *_tapGR, *_dblGR, *_longPressGR, *_panGR, *_hostLPGR;
    BOOL _longPressActive; NSTimeInterval _lastLongPressAt;
    NSTimer *_lpTimer; CGPoint _lpStart; BOOL _lpFired; // 长按定时器兜底（不单靠recognizer）
    CGFloat _panMoved; BOOL _hostDodged;
    void (^_runStep)(void); // 长跑步进块强引用，finish/interrupt 时释放
}
- (BOOL)walking { return _walking; }
- (BOOL)dragging { return _dragging; }
- (BOOL)hostInteracting { return _hostInteracting; }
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

        // 手势分工（单一判定）：触摸落下先冻结跑动（touchesBegan）；
        // 静止按住 0.42s=长按菜单（容忍 24pt 漂移）；0.42s 内移动>=20pt=拖动；
        // 点按/双击等长按判定失败才触发，长按成功后 pan 被禁用防误拖。
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(onTap:)];
        tap.delegate = (id)self; tap.cancelsTouchesInView = NO;
        tap.delaysTouchesBegan = NO; tap.delaysTouchesEnded = NO;
        [self addGestureRecognizer:tap]; _tapGR = tap; // 不等双击，点按立即摸摸
        UITapGestureRecognizer *dbl = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(onDoubleTap:)];
        dbl.numberOfTapsRequired = 2;
        dbl.delegate = (id)self; dbl.cancelsTouchesInView = NO;
        dbl.delaysTouchesBegan = NO; dbl.delaysTouchesEnded = NO;
        [self addGestureRecognizer:dbl]; _dblGR = dbl;
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(onLongPress:)];
        lp.minimumPressDuration = 0.42;
        lp.allowableMovement = 24; // 手指轻微漂移/宠物刚冻结不误判失败
        lp.delegate = (id)self; lp.cancelsTouchesInView = NO;
        lp.delaysTouchesBegan = NO; lp.delaysTouchesEnded = NO;
        [self addGestureRecognizer:lp]; _longPressGR = lp;
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(onPan:)];
        pan.delegate = (id)self; pan.cancelsTouchesInView = NO;
        pan.delaysTouchesBegan = NO; pan.delaysTouchesEnded = NO;
        [self addGestureRecognizer:pan]; _panGR = pan;
        [tap requireGestureRecognizerToFail:lp];
        [dbl requireGestureRecognizerToFail:lp];
    }
    return self;
}
// 只拦截宠物与气泡区域，其余触摸穿透到宿主 App
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (_hostInteracting) return nil; // 拖图标经过宠物：触摸全穿透，不拦截
    CGRect pet = CGRectInset(self.petView.frame, -4, -4); // 最小触摸区，不挡图标拖动
    if (CGRectContainsPoint(pet, point)) return self;
    if (self.bubble.alpha > 0.1 && CGRectContainsPoint(self.bubble.frame, point)) return self;
    return nil;
}
- (void)applyScale:(double)scale {
    scale = MAX(0.6, MIN(1.8, scale));
    BOOL wasOnSurface = self.superview && !self.docked && !_dragging &&
                        [self feetOnSurface];
    self.scale = scale;
    CGPoint c = self.center;
    self.frame = CGRectMake(0, 0, 160 * scale, 150 * scale);
    if (c.x > 0 || c.y > 0) self.center = c;
    self.bubble.frame = CGRectMake(5 * scale, 2 * scale, 150 * scale, 46 * scale);
    self.bubble.font = [UIFont systemFontOfSize:13 * scale weight:UIFontWeightMedium];
    self.bubble.layer.cornerRadius = 14 * scale;
    CGFloat pet = 84 * scale;
    self.petView.frame = CGRectMake((160 * scale - pet) / 2, 56 * scale, pet, pet);
    // 尺寸变了旧 mask/transform 一律作废（mask frame 按旧 bounds 会切掉下半身）
    if (!_dragging) [self cleanupVisualState];
    else self.petView.layer.mask = nil;
    if (wasOnSurface) // 缩放后脚底偏移变了，重新贴回最近图标顶不进图标
        self.center = [self nearestStandingCenterToPoint:self.center];
    [self.petView setNeedsDisplay];
}
- (void)startIdle {
    if (LCPetManager.shared.desktopOnlyHidesPet) return;
    if (_idleStarted) return; // 重复调用不重启呼吸/定时器（每次进App不从头演）
    _idleStarted = YES;
    if (!_walking && !_dragging) [self cleanupVisualState];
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
                    [strongSelf stopWalk]; // 冻结当前位置全清，不跳动画终点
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
// 宠物脚底/头顶相对 overlay 中心的偏移（由 petView 实际 frame 算，单一来源）
- (CGFloat)petBottomOffset {
    return self.petView.frame.origin.y + self.petView.frame.size.height -
           self.bounds.size.height / 2;
}
- (CGFloat)petTopOffset {
    return self.petView.frame.origin.y - self.bounds.size.height / 2;
}
// 站图标顶：脚底=图标顶+6。行钳 1..5（首行顶太靠状态栏/灵动岛，不站首行，
// 旧版 MAX(120) 钳位把宠物压进首行图标内部）；绝不返回图标中心类落点。
- (CGPoint)standingCenterCol:(NSInteger)c row:(NSInteger)r {
    c = MAX(0, MIN(3, c)); r = MAX(1, MIN(5, r));
    LCPetIconLayout l = [self iconLayout];
    CGPoint out;
    do { // 大尺寸站首行头顶出屏时自动降一行，脚仍在图标顶
        CGPoint slot = [self iconSlotCenterCol:c row:r];
        out = CGPointMake(slot.x, slot.y - l.iconSize / 2 - [self petBottomOffset] + 6);
    } while (out.y + [self petTopOffset] < 2 && r++ < 5);
    return out;
}
- (CGPoint)overlayCenterStandingOnSlotCol:(NSInteger)c row:(NSInteger)r {
    return [self standingCenterCol:c row:r];
}
// Dock 顶站立：脚底=Dock 顶（底边上 95pt，与 entry 旧落点一致）+6
- (CGPoint)dockStandingCenterCol:(NSInteger)c {
    c = MAX(0, MIN(3, c));
    CGRect host = self.superview.bounds;
    CGPoint slot = [self iconSlotCenterCol:c row:5];
    return CGPointMake(slot.x, host.size.height - 95 - [self petBottomOffset] + 6);
}
// 搜索胶囊顶站立：脚底=胶囊顶（底边上 150pt，沿用旧估算）
- (CGPoint)pillStandingCenter {
    CGRect host = self.superview.bounds;
    return CGPointMake(host.size.width / 2,
                       host.size.height - 150 - [self petBottomOffset] + 6);
}
- (CGPoint)tailSeatCenterForStanding:(CGPoint)standing {
    // tail 帧坐面约在宠物图 72% 高处：中心下移，坐面与图标顶/窗口顶齐平，
    // 下半身与尾巴垂在图标/窗口正面外侧摆动（不是钻进图标，是挂在边上）
    return CGPointMake(standing.x, standing.y + 24 * MAX(0.6, self.scale));
}
// 桌面布局识别：读 App Group UserDefaults 的 ZCHomeScreenLayout（用户授权），
// 解析 pages/folders/widgets，复刻 HomePageGrid 槽位填充（1x1 顺序游标、
// 多格首个可放位置）。occupied=有图标/文件夹/小组件的槽位 origin，
// empty=没图标的槽位（blank 占位 + 未被占用的格子），tiles=大文件夹 rect
// （只认 shape!=icon）。解析失败三者皆空，调用方降级不误判。30s 缓存。
- (NSDictionary *)layoutSlotInfo {
    static NSDictionary *cached; static NSTimeInterval cachedAt; static NSInteger cachedPage = -1;
    NSInteger page = _pageScroll ? _surfPage : 0;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (cached && cachedPage == page && now - cachedAt < 30) return cached;
    cached = @{@"occupied": @[], @"empty": @[], @"tiles": @[]};
    cachedAt = now; cachedPage = page;
    @try {
        NSData *data = nil;
        Class utils = NSClassFromString(@"LCSharedUtils");
        NSString *groupID = nil;
        if (utils && [utils respondsToSelector:@selector(appGroupID)])
            groupID = [utils performSelector:@selector(appGroupID)];
        NSMutableArray *suites = [NSMutableArray array];
        if (groupID.length) [suites addObject:groupID];
        [suites addObject:@"Unknown"];
        for (NSString *suite in suites) {
            NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:suite];
            data = [d dataForKey:@"ZCHomeScreenLayout"];
            if (data) break;
        }
        if (!data) data = [NSUserDefaults.standardUserDefaults
                           dataForKey:@"ZCHomeScreenLayout"];
        if (!data) return cached;
        NSDictionary *layout = [NSJSONSerialization JSONObjectWithData:data
            options:0 error:NULL];
        NSArray *pages = layout[@"pages"];
        if (![pages isKindOfClass:NSArray.class] || page < 0 ||
            page >= (NSInteger)pages.count) return cached;
        NSArray *items = pages[page];
        NSDictionary *folders = [layout[@"folders"] isKindOfClass:NSDictionary.class]
            ? layout[@"folders"] : @{};
        NSDictionary *widgets = [layout[@"widgets"] isKindOfClass:NSDictionary.class]
            ? layout[@"widgets"] : @{};
        if (![items isKindOfClass:NSArray.class]) return cached;
        const NSInteger cols = 4, rows = 6;
        NSMutableArray *occ = [NSMutableArray array];
        for (NSInteger i = 0; i < cols * rows; i++) [occ addObject:@NO];
        NSMutableArray *tiles = [NSMutableArray array];
        NSMutableArray *occupied = [NSMutableArray array];
        NSMutableArray *empty = [NSMutableArray array];
        NSInteger cursor = 0;
        LCPetIconLayout l = [self iconLayout];
        CGFloat colPitch = (self.superview.bounds.size.width -
                            l.sideInset * 2 - l.iconSize) / 3.0;
        for (id raw in items) {
            if (![raw isKindOfClass:NSString.class]) continue;
            NSString *item = raw;
            NSInteger sc = 1, sr = 1; BOOL isFolder = NO, isLargeFolder = NO, isBlank = NO;
            if ([item hasPrefix:@"blank:"]) isBlank = YES;
            if ([item hasPrefix:@"folder:"]) {
                isFolder = YES;
                NSDictionary *f = folders[[item substringFromIndex:7]];
                NSString *shape = [f[@"shape"] isKindOfClass:NSString.class]
                    ? f[@"shape"] : nil;
                if ([shape isEqualToString:@"wide"]) { sc = 2; sr = 1; }
                else if ([shape isEqualToString:@"tall"]) { sc = 1; sr = 2; }
                else if ([shape isEqualToString:@"large"]) { sc = 2; sr = 2; }
                else if ([f[@"isLarge"] boolValue]) { sc = 2; sr = 2; }
                isLargeFolder = !(sc == 1 && sr == 1);
            } else if ([item hasPrefix:@"widget:"]) {
                NSDictionary *w = widgets[[item substringFromIndex:7]];
                NSString *size = w[@"size"];
                if ([size isEqualToString:@"medium"]) { sc = 4; sr = 2; }
                else if ([size isEqualToString:@"large"]) { sc = 4; sr = 4; }
                else { sc = 2; sr = 2; }
            }
            NSInteger start = (sc == 1 && sr == 1) ? cursor : 0;
            NSInteger origin = -1;
            for (NSInteger place = start; place < cols * rows; place++) {
                NSInteger c = place % cols, r = place / cols;
                if (c + sc > cols || r + sr > rows) continue;
                BOOL free_ = YES;
                for (NSInteger dy = 0; dy < sr && free_; dy++)
                    for (NSInteger dx = 0; dx < sc; dx++)
                        if ([occ[(r + dy) * cols + c + dx] boolValue]) free_ = NO;
                if (free_) { origin = place; break; }
            }
            if (origin < 0) continue;
            NSInteger oc = origin % cols, orow = origin / cols;
            for (NSInteger dy = 0; dy < sr; dy++)
                for (NSInteger dx = 0; dx < sc; dx++)
                    occ[(orow + dy) * cols + oc + dx] = @YES;
            if (sc == 1 && sr == 1) cursor = origin + 1;
            if (isBlank) [empty addObject:@(origin)];
            else [occupied addObject:@(origin)];
            if (isFolder && isLargeFolder) {
                CGPoint tl = [self iconSlotCenterCol:oc row:orow];
                CGRect rect = CGRectMake(tl.x - l.iconSize / 2,
                                         tl.y - l.iconSize / 2,
                                         (sc - 1) * colPitch + l.iconSize,
                                         (sr - 1) * l.rowPitch + l.iconSize);
                [tiles addObject:[NSValue valueWithCGRect:rect]];
            }
        }
        for (NSInteger i = 0; i < cols * rows; i++)
            if (![occ[i] boolValue]) [empty addObject:@(i)];
        cached = @{@"occupied": [occupied copy], @"empty": [empty copy],
                   @"tiles": [tiles copy]};
        LCPetLog([NSString stringWithFormat:
            @"layout-slots page=%ld occupied=%lu empty=%lu folderTiles=%lu",
            (long)page, (unsigned long)occupied.count,
            (unsigned long)empty.count, (unsigned long)tiles.count]);
    } @catch (NSException *e) {
        LCPetLog(@"folder-tiles-parse-fail");
        cached = @{@"occupied": @[], @"empty": @[], @"tiles": @[]};
    }
    return cached;
}
- (NSArray *)largeFolderTiles { return [self layoutSlotInfo][@"tiles"]; }
// 从槽位列表随机挑一个（优先 row>=1，首行顶太靠状态栏）；空列表返回 NO
- (BOOL)randomSlotFrom:(NSArray *)slots col:(NSInteger *)oc row:(NSInteger *)orr {
    NSMutableArray *ok = [NSMutableArray array];
    for (NSNumber *n in slots) if (n.integerValue / 4 >= 1) [ok addObject:n];
    if (!ok.count) ok = [slots mutableCopy];
    if (!ok.count) return NO;
    NSInteger idx = [ok[arc4random_uniform((uint32_t)ok.count)] integerValue];
    *oc = idx % 4; *orr = idx / 4;
    return YES;
}
// 站在没有图标的空槽位：脚底落在槽位下沿（像站在桌面空地上）
- (CGPoint)emptyStandingCenterCol:(NSInteger)c row:(NSInteger)r {
    c = MAX(0, MIN(3, c)); r = MAX(0, MIN(5, r));
    LCPetIconLayout l = [self iconLayout];
    CGPoint slot = [self iconSlotCenterCol:c row:r];
    return CGPointMake(slot.x, slot.y + l.iconSize / 2 - [self petBottomOffset] + 6);
}
- (void)nearestSlotCol:(NSInteger *)oc row:(NSInteger *)orr {
    CGFloat best = 1e9; *oc = 0; *orr = 1;
    // 关闭「允许去空地」：只认有图标的槽位（解析失败降级为全部槽位）
    NSArray *occ = LCPetManager.shared.allowEmptyAreas
        ? nil : [self layoutSlotInfo][@"occupied"];
    for (NSInteger r = 1; r < 6; r++) for (NSInteger c = 0; c < 4; c++) {
        if (occ.count && ![occ containsObject:@(r * 4 + c)]) continue;
        CGPoint t = [self standingCenterCol:c row:r];
        CGFloat d = hypot(t.x - self.center.x, t.y - self.center.y);
        if (d < best) { best = d; *oc = c; *orr = r; }
    }
}
- (CGPoint)nearestStandingCenterToPoint:(CGPoint)pt {
    CGFloat best = 1e9; CGPoint out = [self standingCenterCol:0 row:1];
    NSArray *occ = LCPetManager.shared.allowEmptyAreas
        ? nil : [self layoutSlotInfo][@"occupied"];
    for (NSInteger r = 1; r < 6; r++) for (NSInteger c = 0; c < 4; c++) {
        if (occ.count && ![occ containsObject:@(r * 4 + c)]) continue;
        CGPoint t = [self standingCenterCol:c row:r];
        CGFloat d = hypot(t.x - pt.x, t.y - pt.y);
        if (d < best) { best = d; out = t; }
    }
    return out;
}
// 脚底是否落在某条可站表面线（图标行顶/Dock 顶/胶囊顶）上：冲浪/长跑起步判定
- (BOOL)feetOnSurface {
    if (!self.superview) return NO;
    CGFloat feet = self.center.y + [self petBottomOffset];
    for (NSInteger r = 1; r < 6; r++) {
        CGPoint t = [self standingCenterCol:0 row:r];
        if (fabs(feet - (t.y + [self petBottomOffset])) < 10) return YES;
    }
    if (fabs(feet - ([self dockStandingCenterCol:0].y + [self petBottomOffset])) < 10)
        return YES;
    if (fabs(feet - ([self pillStandingCenter].y + [self petBottomOffset])) < 10)
        return YES;
    return NO;
}
- (BOOL)iconPlayGuardOK {
    return !self.hidden && self.superview && !self.docked && !_dragging &&
        !_hostInteracting && !_longPressActive && !_folderOpen && !_editMode &&
        !(self.radialView && !self.radialView.hidden) &&
        !LCPetManager.shared.panelOpen && !LCPetManager.shared.desktopOnlyHidesPet &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

#pragma mark 统一状态机（位置/alpha/mask/transform 单一来源）
// 所有动作结束/打断/触摸都走 cleanup/finish/interrupt，禁止各分支私自收尾。
// mask 永不合法（探头渐隐已取消：无法识别大文件夹槽位，宁可不做），见必清。
- (void)cleanupVisualState {
    self.petView.layer.mask = nil;
    [self.petView resetFlipAndFade]; // 探头裁剪/翻转/淡化残留全清
    self.alpha = self.docked ? 0.6 : 1; // 贴边半透明只由 docked 决定
    self.petView.transform = CGAffineTransformIdentity;
    for (NSString *k in @[@"squeezeWiggle", @"iconPeek", @"folderSqueeze",
                          @"hop", @"shake", @"breathe"])
        [self.petView.layer removeAnimationForKey:k];
    _folderSqueezed = NO;
    if (!_editMode) [self.petView.layer removeAnimationForKey:@"editJiggle"];
}
// ensure 安全网：动作期只修 mask/alpha（不抢 transform/动画）；
// 非动作期全清。残留最迟下一次 ensure（<=1s）自愈。
- (void)reconcileVisualState {
    self.petView.layer.mask = nil;
    if (!_dragging) self.alpha = self.docked ? 0.6 : 1;
    if (_walking || _dragging || _surfing || _longPressActive) return;
    if (self.radialView && !self.radialView.hidden) return;
    CGAffineTransform t = self.petView.transform;
    BOOL identity = fabs(t.a - 1) < 0.001 && fabs(t.b) < 0.001 &&
                    fabs(t.c) < 0.001 && fabs(t.d - 1) < 0.001 &&
                    fabs(t.tx) < 0.001 && fabs(t.ty) < 0.001;
    if (!identity && self.petView.layer.animationKeys.count == 0)
        [self cleanupVisualState];
    else if (identity && !_editMode &&
             [self.petView.layer.animationKeys containsObject:@"editJiggle"])
        [self.petView.layer removeAnimationForKey:@"editJiggle"];
    [self.petView resetFlipAndFade]; // 非跑动期朝向翻转/淡化层不许残留
}
- (void)finishCurrentAction {
    _runStep = nil;
    _walking = NO; _dockGuard = NO; _pillSleep = NO;
    _onMultiWin = NO; _folderOpen = NO; _surfing = NO;
    [self.layer removeAllAnimations];
    [self cleanupVisualState];
    [self.petView endWalkAndSit];
}
- (NSUInteger)beginIconAction {
    [self cleanupVisualState]; // 新动作不继承上一动作的任何视觉残留
    _dockGuard = NO; _pillSleep = NO; _onMultiWin = NO; _folderOpen = NO;
    _walking = YES;
    return ++_iconGen;
}
// 打断：冻结在当前呈现位置（不跳到动画终点），作废后续序列，强制全清。
// preserve=YES 仅供 touchesBegan 冻结（保留 Dock守卫/胶囊/小窗标记等点按判定）。
- (void)interruptCurrentActionPreservingSurface:(BOOL)preserve {
    _iconGen++; // 作废图标互动后续序列（旧 dispatch_after 靠 gen 自行失效）
    CALayer *pres = self.layer.presentationLayer;
    CGPoint frozen = pres ? pres.position : self.center;
    [self.layer removeAllAnimations];
    self.center = frozen;
    BOOL dock = _dockGuard, pill = _pillSleep, multi = _onMultiWin;
    BOOL folder = _folderOpen, edit = _editMode;
    [self finishCurrentAction];
    if (preserve) { _dockGuard = dock; _pillSleep = pill; _onMultiWin = multi;
                    _folderOpen = folder; _editMode = edit; }
}
- (void)stopWalk { [self interruptCurrentActionPreservingSurface:NO]; }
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
        if (!st || st->_iconGen != gen || !st->_walking) return; // 打断方已全清
        if (done) done(); // 先收尾/续跑，再落点 squash（旧版 squash 被 finish 清掉）
        if (st->_iconGen == gen && !st->_dragging)
            [st squash:1.14 scaleY:0.84 rotation:0];
    });
}
- (void)finishIconPlay:(NSUInteger)gen {
    [self finishIconPlay:gen keepDockGuard:NO keepMulti:NO keepFolder:NO];
}
// gen 不匹配=已被 interrupt 全清或新动作接管，不抢清新动作状态。
// keep* 标记在全清之后恢复（Dock守卫/坐小窗/文件夹打开的驻留状态）。
- (void)finishIconPlay:(NSUInteger)gen keepDockGuard:(BOOL)keepDock
             keepMulti:(BOOL)keepMulti keepFolder:(BOOL)keepFolder {
    if (_iconGen != gen) return;
    [self finishCurrentAction];
    _dockGuard = keepDock; _onMultiWin = keepMulti; _folderOpen = keepFolder;
}
- (BOOL)maybeWalk {
    NSString *why = nil;
    if (_folderOpen) why = @"folder-open";
    else if (_editMode) why = @"edit-mode";
    else if (_onMultiWin) why = @"on-multitask-window"; // 坐小窗边不漫步离开
    else if (_walking) why = @"walking";
    else if (_dragging) why = @"dragging";
    else if (self.docked) why = @"docked";
    else if (_hostInteracting) why = @"host-interacting";
    else if (_longPressActive) why = @"long-press";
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
    NSUInteger gen = [self beginIconAction]; // 起步先全清，不继承残留
    __block NSInteger c, r; [self nearestSlotCol:&c row:&r];
    __weak LCPetOverlayView *weakSelf = self;
    uint32_t roll = arc4random_uniform(100);
    LCPetLog([NSString stringWithFormat:@"iconplay-decision play roll=%u expr=%ld stateKey=%@",
              roll, (long)self.petView.expression, self.petView.debugStateKey]);
    if (roll < 45 && !LCPetManager.shared.allowEmptyAreas) {
        // 关闭空地：只在图标顶活动，从一个图标跳到另一个图标（抛物线连跳）
        NSArray *occ = [self layoutSlotInfo][@"occupied"];
        NSMutableArray *slots = [NSMutableArray array];
        for (NSNumber *n in occ) if (n.integerValue / 4 >= 1) [slots addObject:n];
        if (slots.count < 2) { // 解析不到占用：降级最近图标顶跳一下
            [self hopToPoint:[self nearestStandingCenterToPoint:self.center]
                         gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
            return YES;
        }
        // 随机起点后按槽位顺序连跳 4-7 个图标，绕回开头
        for (NSUInteger i = 0; i < slots.count; i++) // 简单冒泡，按槽位顺序连跳
            for (NSUInteger j = i + 1; j < slots.count; j++)
                if ([slots[j] integerValue] < [slots[i] integerValue]) {
                    id tmp = slots[i]; slots[i] = slots[j]; slots[j] = tmp;
                }
        NSUInteger start = arc4random_uniform((uint32_t)slots.count);
        NSInteger hops = 4 + arc4random_uniform(4);
        __block NSInteger hopIdx = 0;
        __block __weak void (^weakHop)(void) = nil;
        void (^hopStep)(void) = ^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            if (hopIdx >= hops || ![st iconPlayGuardOK]) {
                [st finishIconPlay:gen]; return;
            }
            NSInteger idx = [slots[(start + hopIdx) % slots.count] integerValue];
            hopIdx++;
            [st hopToPoint:[st standingCenterCol:idx % 4 row:idx / 4]
                       gen:gen done:^{ if (weakHop) weakHop(); }];
        };
        weakHop = hopStep;
        _runStep = hopStep;
        LCPetLog([NSString stringWithFormat:@"iconplay-icon-hops hops=%ld occupied=%lu",
                  (long)hops, (unsigned long)slots.count]);
        hopStep();
    } else if (roll < 45) { // 长跑：沿图标行顶/Dock 顶/空地水平跑，换行抛物线跳
        // 路线=一串水平段终点（行顶线两端列中心）；段间 y 不同先跳再跑
        NSMutableArray *segs = [NSMutableArray array];
        uint32_t route = arc4random_uniform(4);
        if (route == 0) { // 沿 2-3 行图标顶来回跑
            NSInteger r0 = 1 + arc4random_uniform(3); // 1..3
            NSInteger rows = 2 + arc4random_uniform(2);
            for (NSInteger i = 0; i < rows; i++) {
                NSInteger rr = MIN(5, r0 + i);
                [segs addObject:[NSValue valueWithCGPoint:
                    [self standingCenterCol:(i % 2 ? 0 : 3) row:rr]]];
                [segs addObject:[NSValue valueWithCGPoint:
                    [self standingCenterCol:(i % 2 ? 3 : 0) row:rr]]];
            }
        } else if (route == 1) { // 沿 Dock 顶来回跑 2 趟
            for (NSInteger i = 0; i < 4; i++)
                [segs addObject:[NSValue valueWithCGPoint:
                    [self dockStandingCenterCol:(i % 2 ? 0 : 3)]]];
        } else if (route == 3) { // 桌面空地：沿没图标的槽位来回跑（开关开才有）
            NSArray *empty = [self layoutSlotInfo][@"empty"];
            NSMutableArray *pts = [NSMutableArray array];
            for (NSNumber *n in empty) {
                NSInteger idx = n.integerValue;
                if (idx / 4 >= 1)
                    [pts addObject:[NSValue valueWithCGPoint:
                        [self emptyStandingCenterCol:idx % 4 row:idx / 4]]];
            }
            if (pts.count >= 2) {
                for (NSInteger i = 0; i < MIN(6, (NSInteger)pts.count); i++)
                    [segs addObject:pts[i % pts.count]];
            } else { // 当前页没空位：退回行顶跑
                [segs addObject:[NSValue valueWithCGPoint:[self standingCenterCol:3 row:3]]];
                [segs addObject:[NSValue valueWithCGPoint:[self standingCenterCol:0 row:3]]];
            }
        } else { // 行顶 -> 下一行顶 -> Dock 顶，全水平段+跳换行
            NSArray *lanes = @[@1, @3];
            for (NSNumber *rn in lanes) {
                NSInteger rr = rn.integerValue;
                [segs addObject:[NSValue valueWithCGPoint:
                    [self standingCenterCol:3 row:rr]]];
                [segs addObject:[NSValue valueWithCGPoint:
                    [self standingCenterCol:0 row:rr]]];
            }
            [segs addObject:[NSValue valueWithCGPoint:[self dockStandingCenterCol:3]]];
            [segs addObject:[NSValue valueWithCGPoint:[self dockStandingCenterCol:0]]];
        }
        LCPetLog([NSString stringWithFormat:@"iconplay-longrun route=%u segs=%lu",
                  route, (unsigned long)segs.count]);
        __block NSUInteger idx = 0;
        __block __weak void (^weakRunStep)(void) = nil; // 按引用捕获后赋值
        void (^runStep)(void) = ^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            if (idx >= segs.count || ![st iconPlayGuardOK]) {
                [st finishIconPlay:gen]; return;
            }
            CGPoint target = [segs[idx++] CGPointValue];
            // 换行：先抛物线跳到新行顶同侧（落点脚在行顶线），再水平跑
            if (fabs(target.y - st.center.y) > 30) {
                CGPoint jumpTo = CGPointMake(st.center.x, target.y);
                idx--; // 跳完再跑这一段
                [st hopToPoint:jumpTo gen:gen done:^{ if (weakRunStep) weakRunStep(); }];
                return;
            }
            CGFloat dist = fabs(target.x - st.center.x);
            if (dist < 30) { if (weakRunStep) weakRunStep(); return; }
            [st.petView playWalkFacingLeft:target.x < st.center.x];
            // 步态同步：walk 帧步频约1.8步/s、步幅约36pt => 约65pt/s
            double dur = dist / 65.0;
            [UIView animateWithDuration:dur delay:0
                options:UIViewAnimationOptionCurveLinear |
                        UIViewAnimationOptionBeginFromCurrentState
                animations:^{ st.center = CGPointMake(target.x, st.center.y); }
                completion:^(BOOL fin) {
                    // 被打断(fin=NO)也要收尾/续跑；gen 变化说明 interrupt 已全清
                    if (st->_iconGen == gen && weakRunStep) weakRunStep();
                }];
        };
        weakRunStep = runStep;
        _runStep = runStep; // ivar 强持有，finish/interrupt 释放，无自引用环
        if (![self feetOnSurface]) {
            // 起点被用户拖放在图标内部等位置：先跳上最近图标顶再开跑
            [self hopToPoint:[self nearestStandingCenterToPoint:self.center]
                         gen:gen done:^{ if (weakRunStep) weakRunStep(); }];
        } else runStep();
    } else if (roll < 54) { // 图标顶趴睡一会儿，醒来跳到相邻图标顶
        NSInteger sc2 = arc4random_uniform(4), sr2 = 1 + arc4random_uniform(5);
        if (!LCPetManager.shared.allowEmptyAreas)
            [self randomSlotFrom:[self layoutSlotInfo][@"occupied"] col:&sc2 row:&sr2];
        [self hopToPoint:[self standingCenterCol:sc2 row:sr2] gen:gen done:^{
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
                // 醒来跳到另一个图标顶（关空地时只认有图标的槽位）
                CGPoint wake = [st2 nearestStandingCenterToPoint:
                    CGPointMake(st2.center.x + (sc2 < 3 ? 90 : -90), st2.center.y)];
                [st2 hopToPoint:wake gen:gen
                           done:^{ [st2 finishIconPlay:gen]; }];
            });
        }];
    } else if (roll < 66 && [self largeFolderTiles].count) {
        // 钻大文件夹被挤压：只钻布局存档确认的大文件夹 tile，普通图标绝不钻
        NSArray *tiles = [self largeFolderTiles];
        CGRect tile = [tiles[arc4random_uniform((uint32_t)tiles.count)] CGRectValue];
        CGPoint inTile = CGPointMake(CGRectGetMidX(tile),
            CGRectGetMidY(tile) - [self petBottomOffset] + 30 * MAX(0.6, self.scale));
        [self hopToPoint:inTile gen:gen done:^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            st.petView.transform = CGAffineTransformMakeScale(0.58, 0.42);
            CAKeyframeAnimation *wig = [CAKeyframeAnimation
                animationWithKeyPath:@"transform.rotation.z"];
            wig.values = @[@-0.12, @0.12, @-0.12, @0.12, @0];
            wig.duration = 0.5; wig.repeatCount = 5;
            [st.petView.layer addAnimation:wig forKey:@"folderSqueeze"];
            [st showBubble:@"挤死我啦！" seconds:2];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(2.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCPetOverlayView *st2 = weakSelf;
                if (!st2 || st2->_iconGen != gen) return;
                [st2 cleanupVisualState]; // 挤压 transform 强制恢复
                [st2 hopToPoint:[st2 nearestStandingCenterToPoint:st2.center]
                            gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
                [st2 showBubble:@"呼，挤出来啦！" seconds:1.8];
            });
        }];
    } else if (roll < 66) { // 坐图标边尾巴垂下摆看风景
        // 原“钻文件夹被挤”已取消：无法识别大文件夹槽位，钻任何槽位都像钻进
        // 普通 app 图标；宁可不做，改为站图标顶动作（mask/挤压 transform 不再产生）。
        CGPoint seat = [self tailSeatCenterForStanding:[self standingCenterCol:c row:r]];
        [self hopToPoint:seat gen:gen done:^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            [st.petView playTailSitSeconds:6];
            [st showBubble:@"坐这晃尾巴~" seconds:1.8];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(6.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCPetOverlayView *st2 = weakSelf;
                if (!st2 || st2->_iconGen != gen) return;
                [st2 hopToPoint:[st2 nearestStandingCenterToPoint:st2.center]
                            gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
            });
        }];
    } else if (roll < 78 && LCPetManager.shared.allowEmptyAreas) { // Dock守卫
        NSInteger dc = arc4random_uniform(4);
        CGPoint dockSeat = [self tailSeatCenterForStanding:[self dockStandingCenterCol:dc]];
        [self hopToPoint:dockSeat gen:gen done:^{
            LCPetOverlayView *st = weakSelf;
            if (!st || st->_iconGen != gen) return;
            [st finishIconPlay:gen keepDockGuard:YES keepMulti:NO keepFolder:NO];
            [st.petView playTailSitSeconds:20]; // 坐 Dock 边尾巴垂下摆
            [st showBubble:@"我在这守着！" seconds:1.8];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCPetOverlayView *st3 = weakSelf;
                if (st3 && st3->_iconGen == gen) st3->_dockGuard = NO;
            });
        }];
    } else if (roll < 89 && LCPetManager.shared.allowEmptyAreas) { // 搜索胶囊
        [self hopToPoint:[self pillStandingCenter] gen:gen done:^{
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
                if (![st2 iconPlayGuardOK]) { [st2 finishIconPlay:gen]; return; }
                NSInteger cc, rr; [st2 nearestSlotCol:&cc row:&rr];
                [st2 hopToPoint:[st2 standingCenterCol:cc row:5] gen:gen
                           done:^{ [st2 finishIconPlay:gen]; }];
            });
        }];
    } else { // 图标互动三选一：探头 / 爬上图标 / 背对扒拉扭头
        uint32_t pick = arc4random_uniform(3);
        CGPoint slot = [self iconSlotCenterCol:c row:r];
        if (pick == 0) { // 躲任意图标后面探头：只露头（硬裁剪，无渐隐 mask）
            CGPoint peekAt = [self standingCenterCol:c row:r];
            peekAt.y += 34 * MAX(0.6, self.scale);
            [self hopToPoint:peekAt gen:gen done:^{
                LCPetOverlayView *st = weakSelf;
                if (!st || st->_iconGen != gen) return;
                [st.petView playPeekSeconds:3.5];
                [st showBubble:@"探头看看~" seconds:1.8];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(3.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    LCPetOverlayView *st2 = weakSelf;
                    if (!st2 || st2->_iconGen != gen) return;
                    [st2 cleanupVisualState];
                    [st2 hopToPoint:[st2 nearestStandingCenterToPoint:st2.center]
                                gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
                });
            }];
        } else if (pick == 1) { // 从图标后面爬到图标上面
            CGPoint at = CGPointMake(slot.x, slot.y + 16 * MAX(0.6, self.scale));
            [self hopToPoint:at gen:gen done:^{
                LCPetOverlayView *st = weakSelf;
                if (!st || st->_iconGen != gen) return;
                if (![st.petView playClimb]) { [st finishIconPlay:gen]; return; }
                [st showBubble:@"爬上来啦！" seconds:2];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(5.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    LCPetOverlayView *st2 = weakSelf;
                    if (!st2 || st2->_iconGen != gen) return;
                    [st2 hopToPoint:[st2 nearestStandingCenterToPoint:st2.center]
                                gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
                });
            }];
        } else { // 图标正面背对扒拉，扭头看用户
            CGPoint at = CGPointMake(slot.x, slot.y + 26 * MAX(0.6, self.scale));
            [self hopToPoint:at gen:gen done:^{
                LCPetOverlayView *st = weakSelf;
                if (!st || st->_iconGen != gen) return;
                if (![st.petView playBackScratch]) { [st finishIconPlay:gen]; return; }
                [st showBubble:@"扒拉扒拉…看我干嘛~" seconds:2.2];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(5.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    LCPetOverlayView *st2 = weakSelf;
                    if (!st2 || st2->_iconGen != gen) return;
                    [st2 hopToPoint:[st2 nearestStandingCenterToPoint:st2.center]
                                gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
                });
            }];
        }
    }
    return YES;
}

#pragma mark 桌面场景互动（送行迎接/进入摆放/场景监听）
- (void)playFarewell {
    LCPetState fs = LCPetManager.shared.state;
    if (self.docked || _dragging || fs.sleeping || fs.sick || fs.stage == LCPetStageEgg) return;
    [self stopWalk];
    [self.petView showPose:@"wave" seconds:1.2];
    self.bubble.text = @"去吧，我在这等你~";
    [UIView animateWithDuration:0.15 animations:^{ self.bubble.alpha = 1; }];
}
- (void)playWelcome {
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    LCPetState ws = LCPetManager.shared.state;
    if (now - _lastWelcomeAt < 20 || self.docked || _dragging || _walking ||
        ws.sleeping || ws.sick || ws.stage == LCPetStageEgg) return;
    if (![self iconPlayGuardOK]) return;
    _lastWelcomeAt = now;
    NSUInteger gen = [self beginIconAction];
    NSInteger c, r; [self nearestSlotCol:&c row:&r];
    __weak LCPetOverlayView *weakSelf = self;
    [self hopToPoint:[self standingCenterCol:c row:r] gen:gen done:^{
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
    // 像它一直在桌面生活：进来时已在某处随机姿势，不播移动过程。
    // 落点只许图标顶/Dock 顶/胶囊顶；姿势与养成状态一致。
    if (LCPetMultitaskView()) { // 小窗在：pollScene 坐边，不随机摆放抢位置
        LCPetLog(@"entry-place skip multitask-window");
        return NO;
    }
    if (!self.superview || _dragging || _longPressActive ||
        LCPetManager.shared.panelOpen) {
        LCPetLog([NSString stringWithFormat:@"entry-place skip superview=%d dragging=%d docked=%d",
                  self.superview != nil, _dragging, self.docked]);
        return NO;
    }
    [self hideRadialMenu];
    self.docked = NO;
    [self interruptCurrentActionPreservingSurface:NO];
    LCPetState st = LCPetManager.shared.state;
    uint32_t roll = arc4random_uniform(100);
    BOOL allowEmpty = LCPetManager.shared.allowEmptyAreas;
    NSInteger ec = 0, er = 1;
    if (!allowEmpty) {
        // 关闭空地：entry 只落有图标的槽位顶（解析失败降级随机槽位顶）
        if (![self randomSlotFrom:[self layoutSlotInfo][@"occupied"] col:&ec row:&er]) {
            ec = arc4random_uniform(4); er = 1 + arc4random_uniform(5);
        }
        self.center = [self standingCenterCol:ec row:er];
    } else if (roll < 42) {
        NSInteger c = arc4random_uniform(4), r = 1 + arc4random_uniform(5);
        self.center = [self standingCenterCol:c row:r];
    } else if (roll < 68 &&
               [self randomSlotFrom:[self layoutSlotInfo][@"empty"] col:&ec row:&er]) {
        self.center = [self emptyStandingCenterCol:ec row:er]; // 桌面空地
    } else if (roll < 84) {
        self.center = [self dockStandingCenterCol:arc4random_uniform(4)];
        _dockGuard = YES;
    } else if (roll < 94) {
        self.center = [self pillStandingCenter];
    } else {
        self.center = [self standingCenterCol:arc4random_uniform(4) row:5];
    }
    [self cleanupVisualState];
    NSString *pose = [self.petView playEntryPose];
    if ([pose isEqualToString:@"peek"]) {
        self.center = CGPointMake(self.center.x,
                                  self.center.y + 34 * MAX(0.6, self.scale));
        NSUInteger gen = _iconGen;
        __weak LCPetOverlayView *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            LCPetOverlayView *st2 = weakSelf;
            if (!st2 || st2->_iconGen != gen || st2->_walking || st2->_hostInteracting) return;
            [st2 cleanupVisualState];
            [UIView animateWithDuration:0.3 animations:^{
                st2.center = [st2 nearestStandingCenterToPoint:st2.center];
            }];
        });
    }
    if ([pose isEqualToString:@"tail"]) {
        self.center = [self tailSeatCenterForStanding:self.center];
        NSUInteger gen = _iconGen;
        __weak LCPetOverlayView *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(7.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            LCPetOverlayView *st2 = weakSelf;
            if (!st2 || st2->_iconGen != gen || st2->_walking || st2->_hostInteracting) return;
            [UIView animateWithDuration:0.3 animations:^{
                st2.center = [st2 nearestStandingCenterToPoint:st2.center];
            }];
        });
    }
    LCPetLog([NSString stringWithFormat:@"entry-place roll=%u pose=%@ center=%.0f,%.0f sleeping=%d",
              roll, pose, self.center.x, self.center.y, st.sleeping]);
    return YES;
}
- (void)startSceneWatch {
    if (_sceneTimer) return;
    _sceneTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self
        selector:@selector(pollScene) userInfo:nil repeats:YES];
}
- (void)stopSceneWatch {
    [_sceneTimer invalidate]; _sceneTimer = nil;
    [self stopMultiFollow];
    if (_surfObserving && _pageScroll) {
        @try { [_pageScroll removeObserver:self forKeyPath:@"contentOffset"]; }
        @catch (NSException *e) {}
    }
    _surfObserving = NO; _surfToken++;
    _surfing = NO; _pageScroll = nil; _lastScrollSearch = 0; _lastOffsetX = 0;
    _hostInteracting = NO; _hostDodged = NO;
    if (!_walking) [self cleanupVisualState];
    else [self reconcileVisualState];
}
- (UIScrollView *)findPageScrollIn:(UIView *)v depth:(int)depth budget:(int *)budget {
    if (!v || depth > 6 || *budget <= 0) return nil;
    (*budget)--;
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
// 文件夹打开/编辑模式检测（低开销）：
// personal 文件夹打开=全屏模糊变暗 backdrop + 中央毛玻璃面板（内含横向
// 分页）+「关闭文件夹」无障碍标签；编辑模式=顶部 Edit/完成 胶囊 + 图标
// 删除徽标。旧版 0.6s 无障碍全扫纯烧主线程被关；新版 pollScene(1s) 里
// 节流：平时 2s 一检、已在文件夹/编辑中 1s 一检（关得及时），视图几何
// 扫描预算 500 节点、无障碍标签扫描预算 240 节点、深度受限、早退。
// 只认通用特征（几何/标签），不依赖宿主私有类名；误判靠双信号+迟滞。
- (void)scanSceneLabels:(id)el depth:(int)depth budget:(int *)budget
           folder:(BOOL *)folder editTop:(int *)editTop badges:(int *)badges {
    if (!el || depth > 8 || *budget <= 0) return;
    (*budget)--;
    NSString *label = nil;
    @try { label = [el accessibilityLabel]; } @catch (NSException *e) {}
    if (label.length) {
        if ([label containsString:@"关闭文件夹"] ||
            [label containsString:@"關閉文件夾"] ||
            [label containsString:@"Close folder"] ||
            [label containsString:@"Close Folder"]) *folder = YES;
        else if ([label isEqualToString:@"完成"] ||
                 [label isEqualToString:@"Done"] ||
                 [label isEqualToString:@"编辑"] ||
                 [label isEqualToString:@"Edit"]) (*editTop)++;
        else if ([label hasPrefix:@"删除"] || [label containsString:@"移除应用"] ||
                 [label containsString:@"移除App"] ||
                 [label hasPrefix:@"Delete "] || [label containsString:@"Remove app"])
            (*badges)++;
    }
    if (*folder && *editTop >= 2) return; // 双信号齐了早退
    NSArray *kids = nil;
    @try { kids = [el accessibilityElements]; } @catch (NSException *e) {}
    for (id k in kids) {
        if (*budget <= 0 || (*folder && *editTop >= 2)) break;
        [self scanSceneLabels:k depth:depth + 1 budget:budget
                       folder:folder editTop:editTop badges:badges];
    }
}
- (BOOL)viewHasPagingScroll:(UIView *)v depth:(int)depth budget:(int *)budget {
    if (!v || depth > 6 || *budget <= 0) return NO;
    (*budget)--;
    if ([v isKindOfClass:UIScrollView.class]) {
        UIScrollView *sv = (UIScrollView *)v;
        if (sv.pagingEnabled && sv.bounds.size.height > 140 &&
            sv.contentSize.width >= sv.bounds.size.width * 0.95)
            return YES;
    }
    for (UIView *sub in v.subviews)
        if ([self viewHasPagingScroll:sub depth:depth + 1 budget:budget]) return YES;
    return NO;
}
- (void)scanSceneGeometry:(UIView *)v home:(UIWindow *)home depth:(int)depth
                   budget:(int *)budget backdrop:(BOOL *)backdrop
                    panel:(CGRect *)panel score:(CGFloat *)score {
    if (!v || depth > 9 || *budget <= 0 || v.hidden || v.alpha < 0.03) return;
    (*budget)--;
    CGSize sc = home.bounds.size;
    CGRect f = [v convertRect:v.bounds toView:home];
    NSString *cn = NSStringFromClass(v.class);
    BOOL visual = [cn containsString:@"VisualEffect"] ||
                  [cn containsString:@"Material"] || [cn containsString:@"Glass"];
    CGFloat bgA = 0;
    @try { bgA = CGColorGetAlpha(v.backgroundColor.CGColor); } @catch (NSException *e) {}
    // backdrop：近全屏的模糊/半透明变暗层（壁纸是实图 alpha=1，不算）
    if (f.size.width > sc.width * 0.92 && f.size.height > sc.height * 0.85 &&
        (visual || (bgA > 0.03 && bgA < 0.9)))
        *backdrop = YES;
    // 面板候选：居中、宽 60–95% 屏、高 28–78% 屏、圆角明显；
    // Dock(矮)/搜索胶囊(小)/小组件(无 backdrop+分页)靠后续双信号排除
    if (depth > 0 && f.size.width > sc.width * 0.60 &&
        f.size.width < sc.width * 0.95 &&
        f.size.height > sc.height * 0.28 &&
        f.size.height < sc.height * 0.78 &&
        fabs(CGRectGetMidX(f) - sc.width / 2) < sc.width * 0.10 &&
        CGRectGetMidY(f) > sc.height * 0.30 &&
        CGRectGetMidY(f) < sc.height * 0.75 &&
        v.layer.cornerRadius >= 14) {
        int pb = 140;
        if ([self viewHasPagingScroll:v depth:0 budget:&pb]) {
            CGFloat sc2 = f.size.width * f.size.height;
            if (sc2 > *score) { *score = sc2; *panel = f; }
        }
    }
    for (UIView *sub in v.subviews) {
        if (*budget <= 0) break;
        if (sub == (UIView *)self) continue;
        [self scanSceneGeometry:sub home:home depth:depth + 1 budget:budget
                       backdrop:backdrop panel:panel score:score];
    }
}
- (void)applyFolderSqueeze {
    // 挤在面板边与屏幕边之间：压扁+挣扎扭动，驻留到文件夹关闭
    if (_folderSqueezed || _walking || _dragging || self.docked) return;
    _folderSqueezed = YES;
    [self cleanupVisualState]; _folderSqueezed = YES; // cleanup 会清标记，恢复
    self.petView.transform = CGAffineTransformMakeScale(0.66, 1.06);
    CAKeyframeAnimation *wig = [CAKeyframeAnimation
        animationWithKeyPath:@"transform.rotation.z"];
    wig.values = @[@-0.09, @0.09, @-0.07, @0.07, @0];
    wig.duration = 0.55; wig.repeatCount = HUGE_VALF;
    [self.petView.layer addAnimation:wig forKey:@"folderSqueeze"];
}
- (void)detectFolderEditIn:(UIWindow *)home {
    if (!home || self.hidden || !self.superview || self.docked || _dragging ||
        _hostInteracting || _onMultiWin || LCPetManager.shared.panelOpen ||
        (self.radialView && !self.radialView.hidden)) return;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    double gap = (_folderOpen || _editMode) ? 1.0 : 2.0;
    if (now - _lastSceneDetectAt < gap) return;
    _lastSceneDetectAt = now;
    BOOL folderLabel = NO, backdrop = NO;
    int editTop = 0, badges = 0, lb = 240;
    [self scanSceneLabels:home.rootViewController.view depth:0 budget:&lb
                   folder:&folderLabel editTop:&editTop badges:&badges];
    CGRect panel = CGRectNull; CGFloat score = 0; int gb = 500;
    [self scanSceneGeometry:home home:home depth:0 budget:&gb
                   backdrop:&backdrop panel:&panel score:&score];
    BOOL folder = folderLabel || (backdrop && !CGRectIsNull(panel));
    // 编辑：顶部 Edit+完成 双胶囊，或完成+删除徽标（单标签易误判不算）
    BOOL edit = editTop >= 2 || (editTop >= 1 && badges >= 2);
    if (folder != _folderOpen || edit != _editMode)
        LCPetLog([NSString stringWithFormat:
            @"scene-detect folder=%d(label=%d backdrop=%d panel=%.0f,%.0f %.0fx%.0f) edit=%d(top=%d badges=%d)",
            folder, folderLabel, backdrop, panel.origin.x, panel.origin.y,
            panel.size.width, panel.size.height, edit, editTop, badges]);
    // ---- 文件夹打开：跳到面板边被挤；关闭：挤出来回图标顶 ----
    if (folder) {
        _folderMiss = 0;
        if (!CGRectIsNull(panel)) _folderPanelRect = panel;
        if (!_folderOpen && !_walking) {
            _folderOpen = YES;
            CGRect pr = CGRectIsNull(_folderPanelRect)
                ? CGRectMake(home.bounds.size.width * 0.08,
                             home.bounds.size.height * 0.28,
                             home.bounds.size.width * 0.84,
                             home.bounds.size.height * 0.44)
                : _folderPanelRect;
            // 挤在空间大的一侧边缝里
            CGFloat rightSpace = home.bounds.size.width - CGRectGetMaxX(pr);
            CGFloat edgeX = rightSpace > CGRectGetMinX(pr)
                ? MIN(home.bounds.size.width - 34, CGRectGetMaxX(pr) + 20)
                : MAX(34, CGRectGetMinX(pr) - 20);
            CGPoint target = CGPointMake(edgeX, CGRectGetMidY(pr));
            NSUInteger gen = [self beginIconAction];
            __weak LCPetOverlayView *weakSelf = self;
            [self hopToPoint:target gen:gen done:^{
                LCPetOverlayView *st = weakSelf; if (!st) return;
                [st finishIconPlay:gen keepDockGuard:NO keepMulti:NO keepFolder:YES];
                [st applyFolderSqueeze];
                [st showBubble:@"挤死我啦！" seconds:2];
            }];
            LCPetLog(@"folder-open squeeze");
        } else if (_folderOpen) {
            [self applyFolderSqueeze]; // 触摸打断后补回挤压姿势
        }
    } else if (_folderOpen && ++_folderMiss >= 2 && !_walking) {
        _folderOpen = NO; _folderMiss = 0; _folderPanelRect = CGRectNull;
        [self cleanupVisualState];
        NSUInteger gen = [self beginIconAction];
        __weak LCPetOverlayView *weakSelf = self;
        [self hopToPoint:[self nearestStandingCenterToPoint:self.center]
                     gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
        [self showBubble:@"呼，挤出来啦！" seconds:1.8];
        LCPetLog(@"folder-closed");
    }
    // ---- 编辑模式：图标抖它也抖，躲到边列/Dock 不挡整理 ----
    if (edit) {
        _editMiss = 0;
        if (!_editMode) {
            _editMode = YES;
            LCPetLog(@"edit-mode dodge");
            if (!_folderOpen && !_walking) {
                if (_walking) [self stopWalk];
                NSInteger c, r; [self nearestSlotCol:&c row:&r];
                NSUInteger gen = [self beginIconAction];
                __weak LCPetOverlayView *weakSelf = self;
                // 躲到对侧边列图标顶（allowEmptyAreas 关时 nearest 已限占用槽）
                [self hopToPoint:[self standingCenterCol:(c < 2 ? 3 : 0) row:MAX(1, r)]
                             gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
                [self showBubble:@"图标在抖，我躲边上！" seconds:1.8];
            }
        }
        if (!_folderOpen &&
            ![self.petView.layer.animationKeys containsObject:@"editJiggle"]) {
            CAKeyframeAnimation *jig = [CAKeyframeAnimation
                animationWithKeyPath:@"transform.rotation.z"];
            jig.values = @[@-0.05, @0.05, @-0.05];
            jig.duration = 0.28; jig.repeatCount = HUGE_VALF;
            [self.petView.layer addAnimation:jig forKey:@"editJiggle"];
        }
    } else if (_editMode && ++_editMiss >= 2) {
        _editMode = NO; _editMiss = 0;
        [self cleanupVisualState]; // editJiggle 随 _editMode 关闭清除
        LCPetLog(@"edit-mode end");
    }
}

// 被动监听宿主长按拖动（拖图标/编辑模式）：不取消宿主触摸，只让宠物躲开+停轮询
- (void)installHostTouchMonitor {
    UIWindow *home = LCPetHomeWindowCached();
    if (!home || home == _monitoredWin) return;
    if (_monitoredWin && _hostLPGR)
        [_monitoredWin removeGestureRecognizer:_hostLPGR]; // 旧窗口不留重复监听
    _monitoredWin = home;
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(onHostLongPress:)];
    lp.minimumPressDuration = 0.35;
    lp.allowableMovement = 30;
    lp.cancelsTouchesInView = NO;
    lp.delaysTouchesBegan = NO;
    lp.delaysTouchesEnded = NO;
    [home addGestureRecognizer:lp];
    _hostLPGR = lp;
}
- (void)onHostLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan ||
        g.state == UIGestureRecognizerStateChanged) {
        if (!self.superview || LCPetManager.shared.panelOpen) return;
        CGPoint p = [g locationInView:self.superview];
        // 触摸落在宠物/菜单上是宠物自己的长按，宿主监听绝不抢（旧版 0.35s
        // 先于宠物 0.45s 长按触发 stopWalk+躲开=长按宠物它就跑、菜单不出）
        CGRect petRect = CGRectMake(self.frame.origin.x + self.petView.frame.origin.x - 12,
                                    self.frame.origin.y + self.petView.frame.origin.y - 12,
                                    self.petView.frame.size.width + 24,
                                    self.petView.frame.size.height + 24);
        if (CGRectContainsPoint(petRect, p) || _longPressActive || _dragging ||
            (self.radialView && !self.radialView.hidden)) return;
        if (!_hostInteracting) {
            _hostInteracting = YES; _hostDodged = NO;
            [self stopWalk]; // 停跑动/互动，让出主线程与触摸
            [self.petView pauseAnim]; // 帧播放停：拖图标期间零解码零 displaylink
            [_blinkTimer invalidate]; _blinkTimer = nil;
            [_sceneTimer invalidate]; _sceneTimer = nil; // 场景轮询全停
            _surfing = NO; _surfToken++;
            [self cleanupVisualState];
            LCPetLog(@"host-interact-begin pause-all");
        }
        // 触摸点靠近宠物就瞬间让到对侧图标顶（只躲一次、无动画不抢帧、
        // 不挡图标落点、不进图标）；Changed 高频回调只做这一次判断
        if (!_hostDodged && !self.docked &&
            hypot(p.x - self.center.x, p.y - self.center.y) < 170) {
            _hostDodged = YES;
            NSInteger c, r; [self nearestSlotCol:&c row:&r];
            self.center = [self standingCenterCol:(c < 2 ? 3 : 0) row:r];
        }
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled ||
               g.state == UIGestureRecognizerStateFailed) {
        if (!_hostInteracting) return;
        _hostInteracting = NO; _hostDodged = NO;
        [self cleanupVisualState];
        [self.petView resumeAnimIfNeeded];
        [self startSceneWatch];
        if (!_blinkTimer && !self.hidden)
            _blinkTimer = [NSTimer scheduledTimerWithTimeInterval:4.5 target:self
                selector:@selector(blink) userInfo:nil repeats:YES];
        LCPetLog(@"host-interact-end resume-all");
    }
}
// 左右滑动桌面互动：站在图标顶跟随页面倾斜站不稳，滑太快摔屁墩，
// 翻页完成跳到新页最近图标顶。只沿表面线移动，脚不进图标内部。
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (object != _pageScroll || ![keyPath isEqualToString:@"contentOffset"]) return;
    CGFloat off = _pageScroll.contentOffset.x;
    CGFloat delta = off - _lastOffsetX;
    _lastOffsetX = off;
    if (_hostInteracting || _longPressActive || _dragging || self.docked ||
        _onMultiWin || _folderOpen || _editMode || self.hidden ||
        LCPetManager.shared.panelOpen) return; // 拖图标/小窗/文件夹/编辑不冲浪
    if (!_pageScroll.isDragging && !_pageScroll.isDecelerating) return;
    if (fabs(delta) < 0.5 || fabs(delta) > 200) return;
    _surfing = YES;
    NSUInteger token = ++_surfToken;
    if (!_walking && [self feetOnSurface]) {
        CGPoint c = self.center;
        c.x -= delta * 0.92;
        CGFloat minX = [self standingCenterCol:0 row:1].x;
        CGFloat maxX = [self standingCenterCol:3 row:1].x;
        c.x = MAX(minX, MIN(c.x, maxX));
        self.center = c;
        _dockGuard = NO; _pillSleep = NO;
    }
    if (!_walking) {
        CGFloat tilt = MAX(-0.35, MIN(0.35, -delta / 55.0)); // 站不稳倾斜
        NSTimeInterval now = NSDate.date.timeIntervalSince1970;
        if (fabs(delta) > 34 && now - _surfFellAt > 3) { // 滑太快摔个屁墩
            _surfFellAt = now;
            self.petView.transform = CGAffineTransformMakeScale(1.16, 0.8);
            [self showBubble:@"哎哟，站不稳！" seconds:1.5];
        } else {
            self.petView.transform = CGAffineTransformMakeRotation(tilt);
        }
    }
    CGFloat w = _pageScroll.bounds.size.width;
    if (w > 0) {
        NSInteger page = (NSInteger)llround(off / w);
        if (page != _surfPage) { // 翻到新页：小跳一下
            _surfPage = page;
            if (!_walking) [self hop];
        }
    }
    // 滑动结束判定：offset 静止且不在拖动/减速 -> 回正并跳到最近图标顶
    __weak LCPetOverlayView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.28 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        LCPetOverlayView *st = weakSelf;
        if (!st || st->_surfToken != token || !st->_surfing) return;
        if (st->_pageScroll.isDragging || st->_pageScroll.isDecelerating) return;
        st->_surfing = NO;
        [st cleanupVisualState]; // 倾斜/摔屁墩强制回正，不留 transform
        if (!st->_walking && !st->_hostInteracting && [st feetOnSurface]) {
            CGPoint target = [st nearestStandingCenterToPoint:st.center];
            if (hypot(target.x - st.center.x, target.y - st.center.y) > 6) {
                NSUInteger gen = [st beginIconAction];
                [st hopToPoint:target gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
            }
        }
        LCPetLog(@"surf-end snap");
    });
}
// 小窗上边缘坐位：x=窗宽 75% 处，坐面贴上边框，尾巴垂在窗正面外摆。
// 不做顶部 clamp 把宠物压到状态栏：贴顶/最大化由 multiSitAble 判定回桌面。
- (CGPoint)multiSeatTargetForFrame:(CGRect)mf {
    CGPoint standing = CGPointMake(mf.origin.x + mf.size.width * 0.75,
                                   mf.origin.y - [self petBottomOffset] + 8);
    CGPoint target = [self tailSeatCenterForStanding:standing];
    CGRect hostB = self.superview.bounds;
    target.x = MAX(50, MIN(target.x, hostB.size.width - 50));
    return target;
}
// 拖小窗实时跟随：30Hz 只读缓存视图 frame 直接贴边（轻量），
// 旧版 1s 轮询+0.9s 动画跟随必然滞后脱边。状态失效交给 pollScene 掉落。
- (void)startMultiFollow {
    if (_multiFollowLink) return;
    // CADisplayLink 与屏幕刷新同步（ProMotion 自动跟随），比 30Hz NSTimer 贴边更跟手
    _multiFollowLink = [CADisplayLink displayLinkWithTarget:self
        selector:@selector(multiFollowTick)];
    [_multiFollowLink addToRunLoop:NSRunLoop.mainRunLoop
                           forMode:NSRunLoopCommonModes];
}
- (void)stopMultiFollow {
    [_multiFollowLink invalidate]; _multiFollowLink = nil;
    _lastMultiFrame = CGRectNull;
}
- (void)multiFollowTick {
    if (!_onMultiWin) { [self stopMultiFollow]; return; }
    if (_walking || _dragging || self.docked || _hostInteracting ||
        self.hidden || !self.superview || LCPetManager.shared.panelOpen) return;
    UIView *multiView = LCPetMultitaskView(); // 缓存复验：最大化立刻失效
    if (!multiView) { [self pollScene]; return; } // 关窗/最大化走掉落
    CGRect mf = [self.superview convertRect:LCPetMultiFrameInWindow(multiView)
                                   fromView:nil];
    if (CGRectEqualToRect(mf, _lastMultiFrame)) return; // 窗没动：零布局
    _lastMultiFrame = mf;
    if (mf.origin.y < 92) { [self pollScene]; return; } // 拖到贴顶回桌面
    CGPoint target = [self multiSeatTargetForFrame:mf];
    if (hypot(target.x - self.center.x, target.y - self.center.y) > 0.5)
        self.center = target;
}
- (void)pollScene {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive)
        return; // 后台零扫描（回前台由 becomeActive/claim 恢复）
    [self installHostTouchMonitor];
    if (_hostInteracting) return; // 用户拖图标/编辑中：暂停一切扫描轮询，绝不抢主线程
    if (_longPressActive || (self.radialView && !self.radialView.hidden)) return;
    UIView *multiView = LCPetMultitaskView();
    if (!self.superview || self.docked || _dragging ||
        LCPetManager.shared.panelOpen) { [self stopMultiFollow]; return; }
    // 小窗 frame：先转窗口坐标再转 overlay superview（宠物在独立高层窗，
    // 直接 convertRect:toView: 跨窗口不可靠，是坐边错位的隐患之一）
    CGRect multiFrame = CGRectNull;
    BOOL multiSitAble = NO;
    if (multiView) {
        multiFrame = [self.superview convertRect:LCPetMultiFrameInWindow(multiView)
                                        fromView:nil];
        // 上边缘太靠状态栏（最大化/贴顶）不坐：坐上去头进状态栏=截图的丑样
        multiSitAble = multiFrame.origin.y >= 92;
    }
    if (_onMultiWin && (!multiView || !multiSitAble) && !_walking) {
        // 关窗/最大化/贴顶：掉回最近图标顶（隐藏时也清状态，回桌面不粘顶部）
        [self stopMultiFollow];
        _multiWin = nil;
        LCPetLog([NSString stringWithFormat:
            @"multitask drop reason=%@ frame=%.0f,%.0f %.0fx%.0f",
            multiView ? @"top" : @"closed-or-maximized",
            multiFrame.origin.x, multiFrame.origin.y,
            multiFrame.size.width, multiFrame.size.height]);
        CGPoint down = [self nearestStandingCenterToPoint:self.center];
        NSUInteger gen = [self beginIconAction];
        __weak LCPetOverlayView *weakSelf = self;
        [self hopToPoint:down gen:gen done:^{ [weakSelf finishIconPlay:gen]; }];
        if (!self.hidden) [self showBubble:@"哎哟！" seconds:1.5];
        return;
    }
    if ((self.hidden || LCPetManager.shared.desktopOnlyHidesPet) && !multiView) return;
    if (multiView && multiSitAble && self.hidden) self.hidden = NO; // 小窗出现即露面坐边
    UIWindow *home = LCPetHomeWindowCached();
    if (!home && !multiView) return;
    // 翻页冲浪：分页 offset 变化时宠物跟随位移+倾斜。找不到分页 scroll 时
    // 负缓存 10s（旧版每 0.12s 全树递归找=主线程饱和、设置页滑不动）。
    if (home && (!_pageScroll || !_pageScroll.window)) {
        NSTimeInterval nowS = NSDate.date.timeIntervalSince1970;
        if (nowS - _lastScrollSearch >= 10) {
            _lastScrollSearch = nowS;
            int budget = 250;
            _pageScroll = [self findPageScrollIn:home depth:0 budget:&budget];
        }
    }
    if (_pageScroll && !_surfObserving) {
        // KVO 跟翻页：1s 轮询根本跟不上滑动（旧版冲浪等于没加）。
        // offset 变化才回调，静止零开销；拖图标时回调内直接让路。
        _lastOffsetX = _pageScroll.contentOffset.x;
        _surfPage = _pageScroll.bounds.size.width > 0
            ? (NSInteger)llround(_lastOffsetX / _pageScroll.bounds.size.width) : 0;
        @try {
            [_pageScroll addObserver:self forKeyPath:@"contentOffset"
                             options:NSKeyValueObservingOptionNew context:NULL];
            _surfObserving = YES;
        } @catch (NSException *e) {}
    }
    // 多任务小窗：坐上边缘尾巴垂下，拖动实时跟随，关窗/最大化掉落（上方）
    if (multiView && multiSitAble && !_onMultiWin && _walking)
        [self stopWalk]; // 小窗出现优先坐边，不等长跑演完
    if (multiView && multiSitAble && !_walking) {
        CGPoint target = [self multiSeatTargetForFrame:multiFrame];
        if (!_onMultiWin) { _multiWin = multiView.window;
            NSUInteger gen = [self beginIconAction];
            __weak LCPetOverlayView *weakSelf = self;
            LCPetLog([NSString stringWithFormat:
                @"multitask sit frame=%.0f,%.0f %.0fx%.0f target=%.0f,%.0f",
                multiFrame.origin.x, multiFrame.origin.y,
                multiFrame.size.width, multiFrame.size.height,
                target.x, target.y]);
            [self hopToPoint:target gen:gen done:^{
                LCPetOverlayView *st = weakSelf; if (!st) return;
                [st finishIconPlay:gen keepDockGuard:NO keepMulti:YES keepFolder:NO];
                [st.petView playTailSitSeconds:0]; // 坐窗口边尾巴垂下摆（驻留）
                [st startMultiFollow];
            }];
            [self showBubble:@"坐这看风景~" seconds:1.8];
        } else {
            [self.petView playTailSitSeconds:0]; // 驻留垂尾巴（不重启帧）
            if (hypot(target.x - self.center.x, target.y - self.center.y) > 4)
                self.center = target; // 跟随定时器同理直接贴边，不做滞后动画
            [self startMultiFollow];
        }
    } else if (!multiView) {
        [self stopMultiFollow];
    }
    // 文件夹打开被挤 / 编辑模式躲闪：低频双信号检测（见 detectFolderEditIn）
    if (home && !multiView) [self detectFolderEditIn:home];
}
// stopWalk 已统一为 interruptCurrentActionPreservingSurface:NO（见状态机段）；
// 旧版 !_walking 早退在清 mask 之前，是 entry 探头下半身透明永不恢复的根因。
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
    self.petView.stage = s->stage; // 幼年/成年素材切换（跨形态自动清缓存重播）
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
// pan 与长按可同时识别：pan 先 Began 不许判长按失败；谁先达成条件谁赢，
// 输家被禁用到本次触摸结束。点按/双击已 require 长按失败。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return (g == _panGR && other == _longPressGR) ||
           (g == _longPressGR && other == _panGR);
}
// 触摸落下先冻结跑动（保留驻留标记供点按判定），宠物不再从手指下跑掉，
// 长按位置才稳定；菜单/拖动/点按的最终判定仍由各 recognizer 决定。
- (void)fireLongPressMenu {
    if (_lpFired || _dragging) return;
    _lpFired = YES; _longPressActive = YES;
    _lastLongPressAt = NSDate.date.timeIntervalSince1970;
    _panGR.enabled = NO;
    [self stopWalk];
    if (LCPetManager.shared.desktopOnlyHidesPet) return;
    if (self.docked) [self undock];
    LCPetLog(@"longpress-menu-fire");
    [self showRadialMenu];
}
- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    _panGR.enabled = YES; _longPressGR.enabled = YES; // 防上一轮禁用残留卡死长按
    _lpFired = NO;
    id t0 = [(id)touches performSelector:@selector(anyObject)];
    _lpStart = t0 ? [t0 locationInView:self.superview] : self.center;
    [_lpTimer invalidate];
    __weak LCPetOverlayView *weakLP = self;
    _lpTimer = [NSTimer scheduledTimerWithTimeInterval:0.45 repeats:NO
        block:^(NSTimer *tm) { [weakLP fireLongPressMenu]; }];
    if (_walking || _surfing || _folderOpen)
        [self interruptCurrentActionPreservingSurface:YES];
    else if (self.layer.animationKeys.count > 0) {
        // 宿主躲避/贴边/小窗跟随动画中被触摸：冻结呈现位置，菜单/拖动不追赶
        CALayer *pres = self.layer.presentationLayer;
        CGPoint frozen = pres ? pres.position : self.center;
        [self.layer removeAllAnimations];
        self.center = frozen;
        [self cleanupVisualState];
    } else [self reconcileVisualState];
}
- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    id t0 = [(id)touches performSelector:@selector(anyObject)];
    if (t0 && !_lpFired) {
        CGPoint q = [t0 locationInView:self.superview];
        if (hypot(q.x - _lpStart.x, q.y - _lpStart.y) > 24) {
            [_lpTimer invalidate]; _lpTimer = nil; // 移动超限=拖动/抚摸，长按取消
        }
    }
}
- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    [_lpTimer invalidate]; _lpTimer = nil;
    _longPressActive = NO;
    _panGR.enabled = YES; _longPressGR.enabled = YES; // 兜底恢复被禁用的一方
}
- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    [_lpTimer invalidate]; _lpTimer = nil;
    _panGR.enabled = YES; _longPressGR.enabled = YES;
    _longPressActive = NO;
    if (!_dragging) [self cleanupVisualState];
}
- (BOOL)longPressJustFired {
    return _longPressActive ||
           NSDate.date.timeIntervalSince1970 - _lastLongPressAt < 0.8;
}
- (void)onTap:(UITapGestureRecognizer *)g {
    if ([self longPressJustFired]) return; // 长按已弹菜单，松手不算点按
    if (_dockGuard) { // Dock守卫点它开面板
        [self stopWalk]; [self hideRadialMenu];
        [LCPetManager.shared showPanel]; return;
    }
    if (_pillSleep) { // 搜索胶囊上被吵醒，跳上底行图标顶
        [self stopWalk];
        NSInteger c, r; [self nearestSlotCol:&c row:&r];
        NSUInteger gen = [self beginIconAction];
        __weak LCPetOverlayView *weakSelf = self;
        [self hopToPoint:[self standingCenterCol:c row:5] gen:gen
                   done:^{ [weakSelf finishIconPlay:gen]; }];
        [self showBubble:@"唔…被吵醒了" seconds:1.6];
        return;
    }
    [self stopWalk];
    [self hideRadialMenu];
    if (self.docked) [self undock];
    [LCPetManager.shared petTouched];
}
- (void)onDoubleTap:(UITapGestureRecognizer *)g {
    if ([self longPressJustFired]) return;
    [self stopWalk];
    [self hideRadialMenu];
    [LCPetManager.shared showPanel]; // 双击仍开完整面板
}
- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        [_lpTimer invalidate]; _lpTimer = nil;
        _dragging = NO;
        [self fireLongPressMenu]; // 与定时器兜底共用，去重
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled ||
               g.state == UIGestureRecognizerStateFailed) {
        _longPressActive = NO;
        _panGR.enabled = YES;
    }
}
// 扇形照顾菜单：无背景、无文字，纯 SF Symbols 图标；
// 宠物在右半屏朝左展开、左半屏朝右，上下贴边时扇面竖直夹取。
- (void)showRadialMenu {
    UIView *host = self.superview;
    if (!host) return;
    [self hideRadialMenu];
    [self cleanupVisualState]; // 菜单展开时宠物本体必须完整不透明
    UIView *backdrop = [[UIView alloc] initWithFrame:host.bounds];
    backdrop.backgroundColor = UIColor.clearColor; // 无背景，仅收点击
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(onRadialBackdropTap:)];
    [backdrop addGestureRecognizer:tap];
    [host addSubview:backdrop];
    [host bringSubviewToFront:backdrop]; // 菜单图标不被ensure的overlay置顶盖住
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
    [self reconcileVisualState];
}
- (void)onRadialBackdropTap:(UITapGestureRecognizer *)g {
    [self hideRadialMenu];
    [self cleanupVisualState];
}
- (void)onRadialButton:(UIButton *)b {
    NSInteger act = b.tag;
    [self hideRadialMenu];
    [self stopWalk]; // 照顾动作/设置面板前全清，不带跑动残留
    if (act < 0) [LCPetManager.shared showPanel]; // 设置=完整面板
    else [LCPetManager.shared performAction:act];
}
- (void)onPan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.superview];
    if (g.state == UIGestureRecognizerStateBegan) {
        // 不 stopWalk：touchesBegan 已冻结；此处抢停会让长按判定被拖动误触发
        _dragging = NO; _panMoved = 0;
        _panStartCenter = self.center; _panStartTranslation = t;
        return;
    }
    if (g.state == UIGestureRecognizerStateChanged) {
        if ([self longPressJustFired]) return; // 长按已赢，pan 本次出局
        CGFloat dist = hypot(t.x - _panStartTranslation.x,
                             t.y - _panStartTranslation.y);
        _panMoved = MAX(_panMoved, dist);
        if (!_dragging && dist < 20) {
            // 未达拖动阈值：可能是长按漂移/抚摸，只冒爱心，不写 transform
            NSTimeInterval now = NSDate.date.timeIntervalSince1970;
            if (dist >= 6 && now - _lastHeartAt > 0.28) {
                _lastHeartAt = now;
                [self spawnSymbols:@"♥" color:[UIColor systemPinkColor] count:1];
            }
            return;
        }
        if (!_dragging) {
            // 0.42s 内移动>=20pt 判定拖动：长按本次出局，菜单不误弹
            _longPressGR.enabled = NO;
            [_lpTimer invalidate]; _lpTimer = nil;
            [self hideRadialMenu];
            [self stopWalk];
            _dragging = YES;
            [self undock];
            if (self.superview) [self.superview bringSubviewToFront:self];
            _panStartCenter = self.center; // 以判定瞬间位置为拖动原点，无跳变
            _panStartTranslation = t;
        }
        // 跟随手指位移（无延迟），同时倾斜+四脚挣扎感
        self.center = CGPointMake(_panStartCenter.x + t.x - _panStartTranslation.x,
                                  _panStartCenter.y + t.y - _panStartTranslation.y);
        CGFloat vx = [g velocityInView:self.superview].x;
        CGFloat tilt = MAX(-0.28, MIN(0.28, vx / 1600.0)) +
            sin(NSDate.date.timeIntervalSince1970 * 18) * 0.06;
        CGFloat wiggle = 1.0 + sin(NSDate.date.timeIntervalSince1970 * 22) * 0.03;
        self.petView.transform = CGAffineTransformConcat(
            CGAffineTransformMakeScale(1.05 * wiggle, 0.95 / wiggle),
            CGAffineTransformMakeRotation(tilt));
        return;
    }
    if (g.state == UIGestureRecognizerStateEnded ||
        g.state == UIGestureRecognizerStateCancelled ||
        g.state == UIGestureRecognizerStateFailed) {
        _longPressGR.enabled = YES;
        if ([self longPressJustFired]) { // 长按松手：不结算抚摸、不贴边
            _dragging = NO;
            [self cleanupVisualState];
            return;
        }
        BOOL wasDragging = _dragging;
        _dragging = NO;
        [self cleanupVisualState]; // 拖动倾斜/抚摸残留强制回正
        if (wasDragging) {
            [self squash:1.16 scaleY:0.82 rotation:0]; // 落地弹一下（完成回正）
            [self dockIfNearEdge];
        } else if (g.state == UIGestureRecognizerStateEnded && _panMoved >= 6) {
            [LCPetManager.shared petTouched]; // 抚摸滑动结算一次（静止点按走 tap）
        }
    }
}
- (void)dockIfNearEdge {
    if (!self.superview) { [self cleanupVisualState]; return; }
    CGFloat w = self.superview.bounds.size.width;
    CGFloat petCenterX = self.center.x;
    [_peekTimer invalidate]; _peekTimer = nil;
    if (petCenterX < 66 || petCenterX > w - 66) {
        self.docked = YES; self.dockedLeft = petCenterX < w / 2;
        CGFloat targetPetX = self.dockedLeft ? 20 : w - 20;
        // 贴边后稳定半隐藏：alpha 只由 docked 决定，不自动探头
        [UIView animateWithDuration:0.35 animations:^{
            CGRect f = self.frame;
            f.origin.x = targetPetX - self.frame.size.width / 2;
            f.origin.y = MAX(40, MIN(f.origin.y,
                                     self.superview.bounds.size.height - 170));
            self.frame = f; self.alpha = 0.6;
        }];
    } else {
        self.docked = NO;
        [self cleanupVisualState]; // alpha=1/mask 清/transform 回正
        [UIView animateWithDuration:0.25 animations:^{
            CGRect f = self.frame;
            f.origin.x = MAX(-30, MIN(f.origin.x, w - 130));
            f.origin.y = MAX(10, MIN(f.origin.y,
                                     self.superview.bounds.size.height - 160));
            self.frame = f;
        }];
    }
}
- (void)undock {
    if (!self.docked) { [self reconcileVisualState]; return; }
    self.docked = NO;
    [_peekTimer invalidate]; _peekTimer = nil;
    CALayer *pres = self.layer.presentationLayer;
    CGPoint frozen = pres ? pres.position : self.center;
    [self.layer removeAllAnimations]; // 清贴边动画，展开不抖、不跳终点
    self.center = frozen;
    [self cleanupVisualState]; // alpha 立即回 1（旧版无 superview 时 alpha 卡 0.6）
    if (!self.superview) return;
    CGFloat w = self.superview.bounds.size.width;
    [UIView animateWithDuration:0.3 animations:^{
        CGRect f = self.frame;
        f.origin.x = self.dockedLeft ? 6 : w - self.frame.size.width - 6;
        self.frame = f;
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
    UISwitch *_emptySwitch;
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

    UILabel *skinTitle = [self labelAt:CGRectMake(x, y, cw, 24) size:16 bold:YES in:scroll];
    skinTitle.text = @"宠物形象";
    y += 30;
    NSMutableArray *skinBtns = [NSMutableArray array];
    NSArray *skinDefs = @[@[@"🐶 卡通柴犬", @(LCPetSkinShiba)], @[@"🐕 真实柴犬", @(LCPetSkinRealShiba)],
                          @[@"🐱 布偶猫", @(LCPetSkinRagdoll)], @[@"🐼 大熊猫", @(LCPetSkinPanda)],
                          @[@"👧 海边妹子", @(LCPetSkinBeauty)], @[@"🐯 白老虎", @(LCPetSkinTiger)]];
    for (NSUInteger i = 0; i < skinDefs.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:skinDefs[i][0] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        b.titleLabel.adjustsFontSizeToFitWidth = YES;
        b.titleLabel.minimumScaleFactor = 0.7;
        [b setTitleColor:[UIColor colorWithRed:0.2 green:0.16 blue:0.12 alpha:1]
                forState:UIControlStateNormal];
        b.backgroundColor = UIColor.whiteColor;
        b.layer.cornerRadius = 14;
        b.tag = [skinDefs[i][1] integerValue];
        CGFloat bw = (cw - 24) / 3; // 六档两行三列，按钮够宽不截断
        b.frame = CGRectMake(x + (i % 3) * (bw + 12), y + (i / 3) * 54, bw, 42);
        [b addTarget:self action:@selector(onSkin:) forControlEvents:UIControlEventTouchUpInside];
        [scroll addSubview:b]; [skinBtns addObject:b];
    }
    _skinButtons = skinBtns;
    y += 108; // 两行按钮
    UILabel *skinHint = [self labelAt:CGRectMake(x, y, cw, 52) size:13 bold:NO in:scroll];
    skinHint.numberOfLines = 3;
    skinHint.textColor = [UIColor colorWithRed:0.45 green:0.38 blue:0.3 alpha:1];
    skinHint.text = @"真实柴犬/布偶猫/大熊猫/海边妹子/白老虎需要把对应素材包解压到 Documents/LCPet/assets/（rshiba_/cat_/panda_/girl_/tiger_ 前缀，多套共存）；真实柴犬/布偶猫/大熊猫/白老虎都有幼年包（rshiba_cub_/cat_cub_/panda_cub_/tiger_cub_），幼年阶段自动显示幼崽、长大自动换成年形象；卡通柴犬保持原样不切幼年。没装素材包时切过去会回退程序绘制。";
    y += 60;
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
    UILabel *emptyTitle = [self labelAt:CGRectMake(x, y, cw - 60, 28) size:16 bold:YES in:scroll];
    emptyTitle.text = @"允许去没有图标的地方";
    _emptySwitch = [[UISwitch alloc] initWithFrame:CGRectMake(x + cw - 52, y, 52, 32)];
    [_emptySwitch addTarget:self action:@selector(onEmptySwitch:)
           forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:_emptySwitch];
    y += 34;
    UILabel *emptyHint = [self labelAt:CGRectMake(x, y, cw, 40) size:13 bold:NO in:scroll];
    emptyHint.numberOfLines = 2;
    emptyHint.textColor = [UIColor colorWithRed:0.45 green:0.38 blue:0.3 alpha:1];
    emptyHint.text = @"开启后宠物可以在桌面空地活动；关闭后只在图标上面活动，从一个图标跳到另一个图标。";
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
    if (m.skin == LCPetSkinTiger || m.skin == LCPetSkinRealShiba) // 面板标明当前是幼年还是成年形象
        form = [form stringByAppendingString:
            [NSString stringWithFormat:@"%@%@",
                m.skin == LCPetSkinTiger ? @"白老虎" : @"真实柴犬",
                s.stage == LCPetStageEgg ? @"·蛋" :
                (LCPetStageIsCub(s.stage) ? @"·幼年" : @"·成年")]];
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
    _emptySwitch.on = m.allowEmptyAreas;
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
- (void)onEmptySwitch:(UISwitch *)sw {
    LCPetManager *m = LCPetManager.shared;
    m.allowEmptyAreas = sw.on;
    [m updateOffline:NO block:^(LCPetState *s, NSMutableDictionary *extra) {
        extra[@"allowEmptyAreas"] = @(sw.on);
    }];
    [self toast:sw.on ? @"已开启：可以在桌面空地活动" : @"已关闭：只在图标上面活动"];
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
    // 双击宠物打开是 modal present；插件管理设置页打开是 push，分别关闭
    if (self.navigationController && !self.presentingViewController)
        [self.navigationController popViewControllerAnimated:YES];
    else
        [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || self.isMovingFromParentViewController) {
        LCPetManager.shared.panelOpen = NO;
        [LCPetManager.shared.overlay startSceneWatch];
        [LCPetManager.shared ensureOverlay];
    }
}
@end

#pragma mark - 通知 delegate（只处理 LCPet.*，其余转发给宿主原 delegate）

@interface LCPetNotificationDelegate : NSObject <UNUserNotificationCenterDelegate>
@property (nonatomic, strong) id<UNUserNotificationCenterDelegate> original; // 强持有：替换后宿主 delegate 不被释放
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
    LCPetNotificationDelegate *_notifDelegate; BOOL _notifDelegateInstalled;
    LCPetNeed _lastNeed;
    BOOL _started;
    BOOL _saveLoaded; // 读档完成前 overlay 一律隐藏，防闪现/蛋闪现
    BOOL _wasHomeVisible; BOOL _farewellPending; NSTimeInterval _awaySince; BOOL _entryPlaced;
    BOOL _hostAddOnDisabled; // 宿主接口说本插件被关：悬浮层撤下，claim/ensure 不再显示
}
+ (instancetype)shared {
    static LCPetManager *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [[LCPetManager alloc] init]; });
    return m;
}
- (BOOL)isGuest { return LCPetIsGuestProcess(); } // 动态重判，信号晚到也能纠正
- (BOOL)desktopOnlyHidesPet {
    if (_hostAddOnDisabled) return YES; // 宿主里被关：哪种模式都不显示
    if (!_desktopOnly) return NO;
    if (LCPetMultitaskView()) return NO; // 多任务小窗在：宠物坐窗口边，不隐藏
#ifndef LCPET_GUEST_BUILD
    // 宿主明说当前不是桌面（设置/应用源/插件整页/app 设置盖在桌面上）：
    // 直接隐藏。整页插件 VC 类名任意，旧类名否决认不出来，宠物会浮在
    // 整页上；接口说桌面时仍走下面的窗口判定，guest 最大化盖住桌面
    // 不在接口报告范围内（见 LCPetHostSurface 注释）。
    NSInteger surface = LCPetHostSurface();
    if (surface > 1) return YES;
#endif
    return !LCPetIsLCHomeVisible(); // 主页窗口在才显示；guest进程无主页窗口
}
- (instancetype)init {
    if ((self = [super init])) {
        _petName = @"小团子";
        _notificationsEnabled = YES;
        _desktopOnly = YES; // 默认仅桌面显示，App 内不重复出现
        _allowEmptyAreas = YES; // 默认允许去没有图标的地方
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
    if (dict[@"allowEmptyAreas"]) _allowEmptyAreas = [dict[@"allowEmptyAreas"] boolValue];
    if (dict[@"petScale"]) _petScale = MAX(0.6, MIN(1.8, [dict[@"petScale"] doubleValue]));
    if (dict[@"skin"]) _skin = LCPetSkinNormalize([dict[@"skin"] integerValue]);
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
    if (!dict[@"allowEmptyAreas"]) dict[@"allowEmptyAreas"] = @(_allowEmptyAreas);
    if (!dict[@"skin"]) dict[@"skin"] = @(_skin); // 形象键不能被写没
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
    if (dict[@"allowEmptyAreas"])
        self.allowEmptyAreas = [dict[@"allowEmptyAreas"] boolValue];
    _skin = LCPetSkinNormalize([dict[@"skin"] integerValue]); // 用 ivar 避免触发 setSkin 递归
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
#ifndef LCPET_GUEST_BUILD
    // 宿主统一接口通知：启停变化、界面切换都即时落地，不等 claim 轮询。
    // 旧宿主不发这两个通知，观察者无害；名字与宿主头文件常量一致。
    __weak LCPetManager *weakMgrHost = self;
    for (NSString *name in @[@"LCUIAddOnEnabledStateDidChangeNotification",
                             @"LCUIHostSurfaceDidChangeNotification"]) {
        [NSNotificationCenter.defaultCenter
            addObserverForName:name object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *n) {
                        [weakMgrHost applyHostInterfaceState];
                    }];
    }
    _hostAddOnDisabled = !LCPetHostAddOnEnabled();
#endif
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
        // 前台横幅：不在启动同步路径替换 delegate（早期真机崩在该步附近），
        // 延迟 3s 到主队列、宿主完全起来后再装；只处理 LCPet.*，
        // 其余原样转发宿主原 delegate（强持有防释放），异常全捕获不崩宿主。
        __weak LCPetManager *weakMgr = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakMgr installNotificationDelegateIfNeeded];
        });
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
            [m.overlay hideRadialMenu];
            [m.overlay stopWalk];
            [m.overlay stopSceneWatch];
        }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIKeyboardWillHideNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            LCPetManager *m = LCPetManager.shared;
            if (!m.panelOpen) [m ensureOverlay];
        }];
    LCPetLog(@"start-complete");
}
- (void)installNotificationDelegateIfNeeded {
    if (self.isGuest) return; // 只在宿主进程装，guest 不抢通知
    @try {
        UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
        id<UNUserNotificationCenterDelegate> cur = center.delegate;
        if (cur == (id)_notifDelegate) return; // 已是我们，不重复包
        if (!_notifDelegate) _notifDelegate = [[LCPetNotificationDelegate alloc] init];
        // 宿主后来又设了自己的 delegate：更新转发目标再包一层，
        // 宿主通知行为不变，LCPet 前台横幅仍能呈现。
        _notifDelegate.original = cur;
        center.delegate = _notifDelegate;
        _notifDelegateInstalled = YES;
        LCPetLog([NSString stringWithFormat:@"notif-delegate-installed original=%@",
                  cur ? NSStringFromClass([(id)cur class]) : @"(none)"]);
    } @catch (NSException *e) {
        LCPetLog(@"notif-delegate-install-exception"); // 装不上不崩，通知仍可送达
    }
}
// 宿主接口状态落地：被关（自己开关/总开关/被删）立刻撤下悬浮层并停
// 轮询，重新打开由通知/claim 复查恢复；界面切到非桌面页时仅桌面模式
// 立刻隐藏（不等 claim 的送行，免得浮在整页/设置页上挥爪）。旧宿主无
// 接口时 LCPetHostAddOnEnabled 恒 YES、界面恒未知，这里恒为空操作。
- (void)applyHostInterfaceState {
#ifndef LCPET_GUEST_BUILD
    BOOL disabled = !LCPetHostAddOnEnabled();
    if (disabled != _hostAddOnDisabled) {
        _hostAddOnDisabled = disabled;
        LCPetLog(disabled ? @"host-addon-disabled" : @"host-addon-enabled");
    }
    if (_hostAddOnDisabled || self.desktopOnlyHidesPet) {
        [self.overlay hideRadialMenu];
        [self.overlay stopSceneWatch];
        if (self.overlay.walking) [self.overlay stopWalk];
        self.overlay.hidden = YES;
        if (self.petWindow) self.petWindow.hidden = YES;
        return;
    }
    if (_started && !self.panelOpen) [self ensureOverlay];
#endif
}
- (void)ensureOverlay {
    if (!self.overlay) return;
    if (_hostAddOnDisabled) { // 宿主里被关：不 attach 不显示，恢复靠接口通知/claim 复查
        [self.overlay hideRadialMenu];
        if (self.overlay.walking) [self.overlay stopWalk];
        self.overlay.hidden = YES;
        if (self.petWindow) self.petWindow.hidden = YES;
        return;
    }
    if (self.panelOpen) { // 面板期间零扫描零轮询，宠物窗藏起不压面板
        if (self.overlay.walking) [self.overlay stopWalk];
        self.overlay.hidden = YES;
        if (self.petWindow) self.petWindow.hidden = YES;
        return;
    }
    if (!_saveLoaded) [self peekSave];
    if (self.desktopOnlyHidesPet) {
        // 仅桌面显示：guest 从不 attach/显示（全路径守卫，杜绝闪现）
        [self.overlay hideRadialMenu];
        if (self.overlay.walking) [self.overlay stopWalk];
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
    if (self.overlay.radialView && !self.overlay.radialView.hidden)
        [host bringSubviewToFront:self.overlay.radialView];
    // 位置只在互动/摆放/拖动时变：ensure 不周期写 frame（旧 clamp 与顶部槽位打架上下跳）
    CGRect f = self.overlay.frame;
    if (!self.overlay.walking && !self.overlay.dragging &&
        b.size.width > 0 && b.size.height > 0) {
        CGRect nf = f;
        nf.origin.x = MAX(-110, MIN(f.origin.x, b.size.width - 50));
        nf.origin.y = MAX(-80, MIN(f.origin.y, b.size.height - 80));
        if (nf.origin.x != f.origin.x || nf.origin.y != f.origin.y) self.overlay.frame = nf;
    }
    if (self.overlay.scale != self.petScale) [self.overlay applyScale:self.petScale];
    [self.overlay reconcileVisualState]; // mask/alpha/transform 残留安全网（<=1s 自愈）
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
    if (self.overlay.hostInteracting) return; // 拖图标中不结算不读存档
    [self updateOffline:NO block:nil];
    LCPetNeed need = LCPetCurrentNeed(&_state);
    if (need != LCPetNeedNone && need != _lastNeed && !self.panelOpen &&
        !(_state.sleeping && !_state.critical)) // 睡着不弹需求气泡（重病除外）
        [self.overlay showBubble:[self needText] seconds:3];
    _lastNeed = need;
}
- (void)onClaimTick {
    if (self.overlay.hostInteracting) return; // 拖图标中 claim 全停，松手下一秒恢复
#ifndef LCPET_GUEST_BUILD
    // 宿主启停复查（通知之外的兜底：文件管理器改名、错过通知）：被关
    // 就撤下并停在这里，重新打开下一拍自动恢复。旧宿主恒启用，无影响。
    BOOL hostDisabled = !LCPetHostAddOnEnabled();
    if (hostDisabled != _hostAddOnDisabled) [self applyHostInterfaceState];
    if (_hostAddOnDisabled) return;
#endif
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
                    [st.overlay stopWalk];
                    st.overlay.hidden = YES;
                    if (st.petWindow) st.petWindow.hidden = YES;
                }
            });
            return;
        }
        if (!_awaySince) _awaySince = NSDate.date.timeIntervalSince1970;
        [self.overlay hideRadialMenu];
        if (self.overlay.walking) [self.overlay stopWalk];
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
        // guest 认领心跳：2.5s 写一次（原 1s 原子写 plist 太费 IO），
        // 本体新鲜窗口放宽到 7s 配套，显隐延迟用户无感、不会闪烁。
        static NSTimeInterval lastClaimWriteAt;
        NSTimeInterval nowC = NSDate.date.timeIntervalSince1970;
        if (nowC - lastClaimWriteAt >= 2.5) {
            lastClaimWriteAt = nowC;
            NSDictionary *claim = @{@"ts": @(nowC),
                                    @"pid": @(NSProcessInfo.processInfo.processIdentifier)};
            NSData *data = [NSPropertyListSerialization dataWithPropertyList:claim
                format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
            [data writeToFile:LCPetClaimPath() atomically:YES];
        }
        if (!self.panelOpen) self.overlay.hidden = NO;
    } else {
        // 本体读心跳：先 stat mtime，没变就不读文件（原每秒全读 plist）
        static NSDate *lastClaimMtime; static NSTimeInterval lastClaimTs;
        NSDictionary *attrs = [NSFileManager.defaultManager
            attributesOfItemAtPath:LCPetClaimPath() error:NULL];
        NSDate *mtime = attrs[NSFileModificationDate];
        if (mtime && ![mtime isEqualToDate:lastClaimMtime]) {
            lastClaimMtime = mtime;
            NSDictionary *claim = [NSDictionary dictionaryWithContentsOfFile:LCPetClaimPath()];
            lastClaimTs = [claim[@"ts"] doubleValue];
        } else if (!mtime) {
            lastClaimMtime = nil; lastClaimTs = 0;
        }
        BOOL guestActive = lastClaimTs > 0 &&
            NSDate.date.timeIntervalSince1970 - lastClaimTs < 7.0;
        self.overlay.hidden = (!self.desktopOnly && guestActive) || self.panelOpen;
    }
}
- (void)onResignActive {
    // 后台全停省电：场景轮询停、动作打断全清、帧动画停（回前台续播不重播 intro）
    [self.overlay hideRadialMenu];
    [self.overlay stopSceneWatch];
    [self.overlay stopWalk];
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
    [self installNotificationDelegateIfNeeded]; // 宿主若重置 delegate，重新包一层转发
    [self updateOffline:YES block:nil]; // 先读档（含 desktopOnly）再决定显示
    if (self.desktopOnlyHidesPet) {
        [self.overlay hideRadialMenu];
        if (self.overlay.walking) [self.overlay stopWalk];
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
    skin = LCPetSkinNormalize(skin);
    [self updateOffline:NO block:^(LCPetState *s, NSMutableDictionary *extra) {
        extra[@"skin"] = @(skin);
    }];
    _skin = skin;
    LCPetState s = self.state;
    [self.overlay refreshFromState:&s];
    [self.overlay playPettingAnimation];
    NSString *skinLabel = LCPetSkinName(skin);
    if (skin == LCPetSkinTiger || skin == LCPetSkinRealShiba)
        skinLabel = [skinLabel stringByAppendingString:
            LCPetStageIsCub(s.stage) ? @"·幼年" : @"·成年"];
    [self.overlay showBubble:[NSString stringWithFormat:@"换成%@啦！", skinLabel]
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
    [self.overlay hideRadialMenu];
    [self.overlay stopWalk]; // 设置打开先停动作全清，不与面板抢主线程/触摸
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

#ifndef LCPET_GUEST_BUILD
// 新版 LC 插件管理设置页：运行时查找 LCUITweakHelper 注册，不链接宿主、
// 旧版 LC 没有这个类就静默跳过。builder 在用户打开设置页时才被调用。
// 统一接口下设置页注册原样保留兼容（LCPet 不注册整页、桌面无图标），
// 悬浮层改走接口的启停/界面状态（见 LCPetHostSurface 一节）。
static void LCPetRegisterSettingsPage(void) {
    if (!LCPetIsUIAddOnHost()) return; // 只在 UIAddOns 宿主模式注册
    Class helper = NSClassFromString(@"LCUITweakHelper");
    SEL sel = NSSelectorFromString(@"registerSettingsPage:");
    if (!helper || ![helper respondsToSelector:sel]) return;
    UIViewController * (^builder)(void) = ^UIViewController * {
        LCPetManager *mgr = LCPetManager.shared;
        mgr.panelOpen = YES;
        [mgr.overlay hideRadialMenu];
        [mgr.overlay stopWalk];
        [mgr.overlay stopSceneWatch];
        mgr.overlay.hidden = YES;
        if (mgr.petWindow) mgr.petWindow.hidden = YES;
        [mgr updateOffline:NO block:nil];
        LCPetPanelVC *panel = [[LCPetPanelVC alloc] init];
        panel.title = @"LCPet 宠物";
        return panel;
    };
    ((void (*)(id, SEL, id))[helper methodForSelector:sel])(helper, sel, builder);
}
#endif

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
#ifdef LCPET_GUEST_BUILD
    // guest 版放在 Tweaks/global，宿主进程也会加载到它：宿主里直接退出，
    // 主页宠物由 UIAddOns 的宿主版负责，避免双份宠物/双定时器。
    if (!LCPetIsGuestProcess()) return;
#else
    LCPetRegisterSettingsPage();
#endif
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
