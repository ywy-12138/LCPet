// LCPetEngine.h — 纯 C 养成引擎（无 UI、无 IO，可在 Linux/macOS/iOS 编译测试）
// 规则见 ../LCPet-经典养成版-第一版设计.md
#ifndef LCPET_ENGINE_H
#define LCPET_ENGINE_H

#ifdef __cplusplus
extern "C" {
#endif

typedef long long LCPetTime; // Unix 秒

typedef enum {
    LCPetStageEgg = 0, LCPetStageBaby, LCPetStageChild,
    LCPetStageTeen, LCPetStageAdult
} LCPetStage;

typedef enum {
    LCPetPersonalityLively = 0, // 活泼
    LCPetPersonalityFoodie,     // 贪吃
    LCPetPersonalityClingy,     // 黏人
    LCPetPersonalityClean,      // 爱干净
    LCPetPersonalitySleepy,     // 贪睡
    LCPetPersonalityCount
} LCPetPersonality;

typedef enum {
    LCPetFormNone = 0, LCPetFormEnergetic, LCPetFormGentle,
    LCPetFormRound, LCPetFormIndependent, LCPetFormTough
} LCPetAdultForm;

typedef enum {
    LCPetActionOK = 0,
    LCPetActionRefusedFull,     // 吃饱了拒绝
    LCPetActionRefusedSleeping, // 睡着不能做
    LCPetActionRefusedTired,    // 精力不足不能玩
    LCPetActionRefusedSick,     // 重病不能玩
    LCPetActionRefusedNotSick,  // 没生病不用吃药
    LCPetActionCooldown,        // 冷却中（摸摸/吃药）
    LCPetActionNothingToClean,  // 没有便便
    LCPetActionEgg              // 还没孵化
} LCPetActionResult;

typedef enum {
    LCPetNeedNone = 0, LCPetNeedHungry, LCPetNeedDirty,
    LCPetNeedTired, LCPetNeedSad, LCPetNeedSick, LCPetNeedCritical
} LCPetNeed;

typedef struct {
    double fullness, mood, cleanliness, energy, health, affection;
    double growth, weight;
    int stage;        // LCPetStage
    int personality;  // LCPetPersonality
    int adultForm;    // LCPetAdultForm
    int sleeping, sick, critical; // critical: health<15 重病虚弱；永不死亡
    int eggTaps;
    int messCount;
    int careMistakes;
    LCPetTime bornAt, hatchedAt, lastSettledAt, sleepStartedAt;
    LCPetTime nextMessAt;      // 0 = 无待产生便便
    LCPetTime messSinceAt;     // messCount>=2 的起始时间，0 = 无
    LCPetTime lastPetAt, lastMedicineAt, lastSnackAt;
    int snackStreak;
    // 成长防刷
    long long growthDay;       // now/86400
    int dailyGrowth;
    int dailyComfortGrowth;
    double comfortSeconds;
    LCPetTime lastGrowthAt[6]; // feed/play/bath/clean/medicine/comfort 类别冷却
    double affectionGrowthMark; // 已结算亲密度成长的等级
    // 照顾失误每日去重
    long long mistakeDay;
    int mistakeMaskToday;
    // 习惯统计（成年形态判定）
    int habitPlay, habitPet, habitSnack, habitMeal, habitBath;
    int sickCount;
} LCPetState;

// 初始化一只蛋。seed 用于性格与便便时间的确定性随机。
void LCPetInit(LCPetState *s, LCPetTime now, unsigned seed);
// 点蛋；返回 1 表示本次孵化成功。
int LCPetTapEgg(LCPetState *s, LCPetTime now);
// 时间结算。offline!=0 时衰减×0.35 且单次最多结算 12 小时；
// 时间倒退不结算。返回实际结算的秒数（未乘倍率前，封顶后）。
LCPetTime LCPetSettle(LCPetState *s, LCPetTime now, int offline);

LCPetActionResult LCPetFeedMeal(LCPetState *s, LCPetTime now);
LCPetActionResult LCPetFeedSnack(LCPetState *s, LCPetTime now);
LCPetActionResult LCPetPlay(LCPetState *s, LCPetTime now);
// 摸摸：动画每次都播；数值收益 10 分钟内只生效一次，
// 冷却中返回 LCPetActionCooldown（UI 仍应播动画，只是不加数值）。
LCPetActionResult LCPetPet(LCPetState *s, LCPetTime now);
LCPetActionResult LCPetBath(LCPetState *s, LCPetTime now);
LCPetActionResult LCPetCleanMess(LCPetState *s, LCPetTime now);
LCPetActionResult LCPetSleep(LCPetState *s, LCPetTime now);
LCPetActionResult LCPetWake(LCPetState *s, LCPetTime now);
LCPetActionResult LCPetMedicine(LCPetState *s, LCPetTime now);

// 当前最迫切需求（气泡/通知文案用）。
LCPetNeed LCPetCurrentNeed(const LCPetState *s);
// 预测离线状态下某需求跌破阈值还需多少秒；-1 表示不会/已跌破则返回 0。
// need 取 LCPetNeedHungry/Dirty/Tired/Sad。
LCPetTime LCPetPredictNeedSeconds(const LCPetState *s, LCPetNeed need);

const char *LCPetStageName(int stage);
const char *LCPetPersonalityName(int personality);
const char *LCPetFormName(int form);

#ifdef __cplusplus
}
#endif
#endif
