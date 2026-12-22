// LCPetEngine.c — 纯 C 养成规则实现。无 UI、无 IO、无全局状态。
#include "LCPetEngine.h"
#include <string.h>

static double clamp100(double v) { return v < 0 ? 0 : (v > 100 ? 100 : v); }

// 确定性伪随机：由时间与计数派生，避免切进程重复生成便便。
static unsigned hash32(unsigned x) {
    x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; x ^= x >> 16;
    return x;
}

enum { GROWTH_FEED, GROWTH_PLAY, GROWTH_BATH, GROWTH_CLEAN, GROWTH_MEDICINE, GROWTH_COMFORT };

static void resetDailyIfNeeded(LCPetState *s, LCPetTime now) {
    long long day = now / 86400;
    if (s->growthDay != day) {
        s->growthDay = day; s->dailyGrowth = 0; s->dailyComfortGrowth = 0;
    }
    if (s->mistakeDay != day) { s->mistakeDay = day; s->mistakeMaskToday = 0; }
}

// 有效照顾成长：同类 2 小时冷却、每日上限 12。
static void grantGrowth(LCPetState *s, LCPetTime now, int category) {
    resetDailyIfNeeded(s, now);
    if (s->dailyGrowth >= 12) return;
    if (category != GROWTH_COMFORT &&
        s->lastGrowthAt[category] && now - s->lastGrowthAt[category] < 2 * 3600) return;
    s->lastGrowthAt[category] = now;
    s->dailyGrowth++; s->growth += 1;
}

enum { MISTAKE_STARVE = 1, MISTAKE_EXHAUST = 2, MISTAKE_FILTHY = 4,
       MISTAKE_SICK = 8, MISTAKE_MESS = 16, MISTAKE_CRITICAL = 32 };

static void recordMistake(LCPetState *s, LCPetTime now, int bit) {
    resetDailyIfNeeded(s, now);
    if (s->mistakeMaskToday & bit) return;
    s->mistakeMaskToday |= bit;
    s->careMistakes++;
}

static void updateStage(LCPetState *s, LCPetTime now) {
    if (s->stage == LCPetStageEgg) return;
    double ageDays = (double)(now - s->hatchedAt) / 86400.0;
    int stage = LCPetStageBaby;
    if (ageDays >= 1 && s->growth >= 12) stage = LCPetStageChild;
    if (ageDays >= 3 && s->growth >= 36) stage = LCPetStageTeen;
    if (ageDays >= 7 && s->growth >= 72) stage = LCPetStageAdult;
    if (stage > s->stage) s->stage = stage; // 只进不退
    if (s->stage == LCPetStageAdult && s->adultForm == LCPetFormNone) {
        if (s->careMistakes >= 8 || s->sickCount >= 3) s->adultForm = LCPetFormTough;
        else if (s->weight > 70 || s->habitSnack > s->habitMeal * 2 + 10) s->adultForm = LCPetFormRound;
        else if (s->affection >= 70 && s->habitPet >= 30) s->adultForm = LCPetFormGentle;
        else if (s->habitPlay >= 30 && s->careMistakes <= 3) s->adultForm = LCPetFormEnergetic;
        else s->adultForm = LCPetFormIndependent;
    }
}

static void updateSick(LCPetState *s, LCPetTime now, int record) {
    if (!s->sick && s->health < 35) {
        s->sick = 1; s->sickCount++;
        if (record) recordMistake(s, now, MISTAKE_SICK);
    } else if (s->sick && s->health >= 55) {
        s->sick = 0;
    }
    int wasCritical = s->critical;
    s->critical = s->health < 15;
    if (s->critical && !wasCritical && record) recordMistake(s, now, MISTAKE_CRITICAL);
    // 永不死亡：health 归零只是昏睡休养，靠吃药/喂食/清理/睡觉救回。
}

static void clampAll(LCPetState *s) {
    s->fullness = clamp100(s->fullness); s->mood = clamp100(s->mood);
    s->cleanliness = clamp100(s->cleanliness); s->energy = clamp100(s->energy);
    s->health = clamp100(s->health); s->affection = clamp100(s->affection);
    s->weight = s->weight < 10 ? 10 : (s->weight > 120 ? 120 : s->weight);
    if (s->messCount < 0) s->messCount = 0;
    if (s->messCount > 3) s->messCount = 3;
}

void LCPetInit(LCPetState *s, LCPetTime now, unsigned seed) {
    memset(s, 0, sizeof(*s));
    s->fullness = 80; s->mood = 80; s->cleanliness = 90;
    s->energy = 90; s->health = 100; s->affection = 10;
    s->growth = 0; s->weight = 50;
    s->stage = LCPetStageEgg;
    s->personality = (int)(hash32(seed ^ (unsigned)now) % LCPetPersonalityCount);
    s->bornAt = now; s->lastSettledAt = now;
    s->growthDay = now / 86400; s->mistakeDay = now / 86400;
}

int LCPetTapEgg(LCPetState *s, LCPetTime now) {
    if (s->stage != LCPetStageEgg) return 0;
    s->eggTaps++;
    if (s->eggTaps >= 3 || now - s->bornAt >= 600) {
        s->stage = LCPetStageBaby; s->hatchedAt = now; s->lastSettledAt = now;
        return 1;
    }
    return 0;
}

LCPetTime LCPetSettle(LCPetState *s, LCPetTime now, int offline) {
    if (now <= s->lastSettledAt) return 0; // 倒退/同一时刻不结算
    LCPetTime elapsed = now - s->lastSettledAt;
    if (offline && elapsed > 12 * 3600) elapsed = 12 * 3600;
    s->lastSettledAt = now;
    if (s->stage == LCPetStageEgg) {
        if (now - s->bornAt >= 600) { // 放着 10 分钟自动孵化
            s->stage = LCPetStageBaby; s->hatchedAt = s->bornAt + 600;
        } else return elapsed;
    }
    double hours = (double)elapsed / 3600.0 * (offline ? 0.35 : 1.0);

    // 便便产生（按真实时间判定，不受离线倍率影响）
    if (s->nextMessAt && now >= s->nextMessAt) {
        if (s->messCount < 3) s->messCount++;
        s->nextMessAt = 0;
    }
    if (s->messCount >= 2) {
        if (!s->messSinceAt) s->messSinceAt = now;
        else if (now - s->messSinceAt >= 6 * 3600) recordMistake(s, now, MISTAKE_MESS);
    } else s->messSinceAt = 0;

    double fullRate = s->sleeping ? 2.0 : 6.0;
    double moodRate = s->sleeping ? 1.0 : 4.0;
    double cleanRate = (s->sleeping ? 1.5 : 3.5) + 1.5 * s->messCount;
    if (s->personality == LCPetPersonalityFoodie) fullRate *= 1.1;
    if (s->personality == LCPetPersonalityClingy) moodRate *= 1.1;
    if (s->personality == LCPetPersonalityClean) cleanRate *= 1.1;
    // 状态差连带心情
    if (s->fullness < 25 || s->cleanliness < 25 || s->energy < 25 || s->sick)
        moodRate += 2.0;
    if (s->personality == LCPetPersonalityClean && s->cleanliness < 40)
        moodRate += 1.0;

    double prevFull = s->fullness, prevEnergy = s->energy, prevClean = s->cleanliness;
    s->fullness -= fullRate * hours;
    s->mood -= moodRate * hours;
    s->cleanliness -= cleanRate * hours;
    if (s->sleeping) {
        double rec = 18.0 * (s->personality == LCPetPersonalitySleepy ? 1.1 : 1.0);
        s->energy += rec * hours;
        if (s->energy >= 100) { s->energy = 100; s->sleeping = 0; } // 睡满自动醒
    } else {
        double eRate = 5.0 * (s->personality == LCPetPersonalityLively ? 1.1 :
                              s->personality == LCPetPersonalitySleepy ? 0.9 : 1.0);
        s->energy -= eRate * hours;
    }
    clampAll(s);

    if (prevFull > 0 && s->fullness <= 0) recordMistake(s, now, MISTAKE_STARVE);
    if (prevEnergy > 0 && s->energy <= 0) recordMistake(s, now, MISTAKE_EXHAUST);
    if (prevClean > 0 && s->cleanliness <= 0) recordMistake(s, now, MISTAKE_FILTHY);
    // 长期饥饿掉体重
    if (s->fullness <= 0) s->weight -= 0.5 * hours;

    // 健康向目标移动，至多 4/小时
    double target = s->fullness * 0.30 + s->mood * 0.15 +
                    s->cleanliness * 0.25 + s->energy * 0.30;
    if (s->fullness <= 0 || s->mood <= 0 || s->cleanliness <= 0 || s->energy <= 0) target -= 25;
    if (s->weight < 35 || s->weight > 70) target -= 10;
    if (s->messCount >= 2) target -= 10;
    target = clamp100(target);
    double delta = target - s->health;
    double maxMove = 4.0 * hours;
    s->health += delta > maxMove ? maxMove : (delta < -maxMove ? -maxMove : delta);
    clampAll(s);
    updateSick(s, now, 1);

    // 舒适成长：四项核心 ≥60 累计 4 小时 +1，每天最多 2 次
    resetDailyIfNeeded(s, now);
    if (s->fullness >= 60 && s->mood >= 60 && s->cleanliness >= 60 && s->energy >= 60) {
        s->comfortSeconds += hours * 3600;
        while (s->comfortSeconds >= 4 * 3600 && s->dailyComfortGrowth < 2) {
            s->comfortSeconds -= 4 * 3600;
            s->dailyComfortGrowth++;
            grantGrowth(s, now, GROWTH_COMFORT);
        }
        if (s->comfortSeconds > 4 * 3600) s->comfortSeconds = 4 * 3600;
    } else s->comfortSeconds = 0;

    // 亲密度等级成长：每 20 点 +2
    double mark = (double)((int)(s->affection / 20) * 20);
    if (mark > s->affectionGrowthMark) {
        s->growth += 2; s->affectionGrowthMark = mark;
    }
    updateStage(s, now);
    return elapsed;
}

static void scheduleMess(LCPetState *s, LCPetTime now, int snack) {
    unsigned h = hash32((unsigned)now ^ (unsigned)(s->habitMeal * 131 + s->habitSnack * 17));
    LCPetTime span = snack ? 3600 : 2 * 3600;         // 零食 1–2h，正餐 2–4h
    LCPetTime base = snack ? 3600 : 2 * 3600;
    s->nextMessAt = now + base + (LCPetTime)(h % (unsigned)span);
}

LCPetActionResult LCPetFeedMeal(LCPetState *s, LCPetTime now) {
    if (s->stage == LCPetStageEgg) return LCPetActionEgg;
    if (s->sleeping) return LCPetActionRefusedSleeping;
    if (s->fullness >= 90) return LCPetActionRefusedFull;
    double before = s->fullness;
    double gain = before >= 75 ? 14 : 28; // 吃撑效果减半
    s->fullness += gain;
    s->mood += (s->personality == LCPetPersonalityFoodie ? 4 : 2);
    s->weight += 1; s->habitMeal++; s->snackStreak = 0;
    scheduleMess(s, now, 0);
    if (before < 70) grantGrowth(s, now, GROWTH_FEED);
    clampAll(s); updateSick(s, now, 0); updateStage(s, now);
    return LCPetActionOK;
}

LCPetActionResult LCPetFeedSnack(LCPetState *s, LCPetTime now) {
    if (s->stage == LCPetStageEgg) return LCPetActionEgg;
    if (s->sleeping) return LCPetActionRefusedSleeping;
    if (s->fullness >= 95) return LCPetActionRefusedFull;
    if (now - s->lastSnackAt > 3600) s->snackStreak = 0;
    double factor = s->snackStreak == 0 ? 1.0 : (s->snackStreak == 1 ? 0.6 : 0.3);
    double before = s->fullness;
    s->fullness += 10 * factor; s->mood += 8 * factor;
    s->health -= 2; s->weight += 2;
    s->lastSnackAt = now; s->snackStreak++; s->habitSnack++;
    scheduleMess(s, now, 1);
    if (before < 70) grantGrowth(s, now, GROWTH_FEED);
    clampAll(s); updateSick(s, now, 0); updateStage(s, now);
    return LCPetActionOK;
}

LCPetActionResult LCPetPlay(LCPetState *s, LCPetTime now) {
    if (s->stage == LCPetStageEgg) return LCPetActionEgg;
    if (s->sleeping) return LCPetActionRefusedSleeping;
    if (s->critical) return LCPetActionRefusedSick;
    if (s->energy < 15) return LCPetActionRefusedTired;
    double before = s->mood;
    double moodGain = 18 * (s->personality == LCPetPersonalityLively ? 1.2 : 1.0);
    if (s->sick) moodGain *= 0.5;
    s->mood += moodGain; s->affection += 2;
    s->energy -= 8; s->fullness -= 4; s->cleanliness -= 3; s->weight -= 1;
    s->habitPlay++;
    if (before < 70) grantGrowth(s, now, GROWTH_PLAY);
    clampAll(s); updateSick(s, now, 0); updateStage(s, now);
    return LCPetActionOK;
}

LCPetActionResult LCPetPet(LCPetState *s, LCPetTime now) {
    if (s->stage == LCPetStageEgg) return LCPetTapEgg(s, now) ? LCPetActionOK : LCPetActionEgg;
    s->habitPet++;
    if (s->lastPetAt && now - s->lastPetAt < 600) return LCPetActionCooldown;
    s->lastPetAt = now;
    if (s->sleeping) { s->mood += 1; s->affection += 0.5; } // 轻轻摸，不吵醒
    else {
        s->mood += 3;
        s->affection += s->personality == LCPetPersonalityClingy ? 1.5 : 1.0;
    }
    clampAll(s); updateStage(s, now);
    return LCPetActionOK;
}

LCPetActionResult LCPetBath(LCPetState *s, LCPetTime now) {
    if (s->stage == LCPetStageEgg) return LCPetActionEgg;
    if (s->sleeping) return LCPetActionRefusedSleeping;
    double before = s->cleanliness;
    if (before >= 90) { s->mood += 2; s->affection += 0.5; }
    else {
        s->cleanliness += 35;
        s->mood += s->personality == LCPetPersonalityClean ? 5 : 3;
        s->energy -= 3;
    }
    s->habitBath++;
    if (before < 70) grantGrowth(s, now, GROWTH_BATH);
    clampAll(s); updateSick(s, now, 0); updateStage(s, now);
    return LCPetActionOK;
}

LCPetActionResult LCPetCleanMess(LCPetState *s, LCPetTime now) {
    if (s->stage == LCPetStageEgg) return LCPetActionEgg;
    if (s->messCount <= 0) return LCPetActionNothingToClean;
    double before = s->cleanliness;
    s->messCount--; s->cleanliness += 8; s->mood += 2;
    if (s->messCount < 2) s->messSinceAt = 0;
    if (before < 70) grantGrowth(s, now, GROWTH_CLEAN);
    clampAll(s); updateSick(s, now, 0); updateStage(s, now);
    return LCPetActionOK;
}

LCPetActionResult LCPetSleep(LCPetState *s, LCPetTime now) {
    if (s->stage == LCPetStageEgg) return LCPetActionEgg;
    if (!s->sleeping) { s->sleeping = 1; s->sleepStartedAt = now; }
    return LCPetActionOK;
}

LCPetActionResult LCPetWake(LCPetState *s, LCPetTime now) {
    if (!s->sleeping) return LCPetActionOK;
    s->sleeping = 0;
    if (now - s->sleepStartedAt < 1800) s->mood -= 5; // 没睡够被叫醒，不开心
    clampAll(s);
    return LCPetActionOK;
}

LCPetActionResult LCPetMedicine(LCPetState *s, LCPetTime now) {
    if (s->stage == LCPetStageEgg) return LCPetActionEgg;
    if (!s->sick && !s->critical) return LCPetActionRefusedNotSick;
    if (s->lastMedicineAt && now - s->lastMedicineAt < 4 * 3600) return LCPetActionCooldown;
    s->lastMedicineAt = now;
    s->health += 25; s->mood -= 5;
    grantGrowth(s, now, GROWTH_MEDICINE);
    clampAll(s); updateSick(s, now, 0); updateStage(s, now);
    return LCPetActionOK;
}

LCPetNeed LCPetCurrentNeed(const LCPetState *s) {
    if (s->stage == LCPetStageEgg) return LCPetNeedNone;
    if (s->critical) return LCPetNeedCritical;
    if (s->sick) return LCPetNeedSick;
    // 取低于 35 中最低的一项
    LCPetNeed need = LCPetNeedNone; double lowest = 35;
    if (s->fullness < lowest) { lowest = s->fullness; need = LCPetNeedHungry; }
    if (s->cleanliness < lowest) { lowest = s->cleanliness; need = LCPetNeedDirty; }
    if (s->energy < lowest) { lowest = s->energy; need = LCPetNeedTired; }
    if (s->mood < lowest) { need = LCPetNeedSad; }
    return need;
}

LCPetTime LCPetPredictNeedSeconds(const LCPetState *s, LCPetNeed need) {
    if (s->stage == LCPetStageEgg) return -1;
    double value, ratePerHour; // 离线速率 = 醒着速率 × 0.35
    switch (need) {
        case LCPetNeedHungry:
            value = s->fullness; ratePerHour = (s->sleeping ? 2.0 : 6.0) * 0.35; break;
        case LCPetNeedDirty:
            value = s->cleanliness;
            ratePerHour = ((s->sleeping ? 1.5 : 3.5) + 1.5 * s->messCount) * 0.35; break;
        case LCPetNeedTired:
            if (s->sleeping) return -1; // 睡觉在恢复
            value = s->energy; ratePerHour = 5.0 * 0.35; break;
        case LCPetNeedSad:
            value = s->mood; ratePerHour = (s->sleeping ? 1.0 : 4.0) * 0.35; break;
        default: return -1;
    }
    if (value <= 20) return 0;
    if (ratePerHour <= 0) return -1;
    double hours = (value - 20) / ratePerHour;
    if (hours > 72) return -1; // 太远不预排，照顾/打开时会重排
    return (LCPetTime)(hours * 3600);
}

const char *LCPetStageName(int stage) {
    static const char *names[] = {"蛋", "幼年", "成长期", "少年期", "成年期"};
    return (stage >= 0 && stage <= 4) ? names[stage] : "幼年";
}
const char *LCPetPersonalityName(int p) {
    static const char *names[] = {"活泼", "贪吃", "黏人", "爱干净", "贪睡"};
    return (p >= 0 && p < LCPetPersonalityCount) ? names[p] : "活泼";
}
const char *LCPetFormName(int form) {
    static const char *names[] = {"", "元气型", "温顺型", "贪吃圆润型", "独立型", "病弱倔强型"};
    return (form >= 0 && form <= 5) ? names[form] : "";
}
