// 引擎测试：cc -std=c99 -Wall -Wextra -I.. test_engine.c ../LCPetEngine.c -o test_engine && ./test_engine
#include "LCPetEngine.h"
#include <stdio.h>
#include <math.h>

static int failures = 0, checks = 0;
#define CHECK(cond, msg) do { checks++; if (!(cond)) { \
    failures++; printf("FAIL %s:%d %s\n", __FILE__, __LINE__, msg); } } while (0)
#define NEAR(a, b) (fabs((a) - (b)) < 0.6)

static LCPetState hatched(LCPetTime now) {
    LCPetState s; LCPetInit(&s, now, 42);
    LCPetTapEgg(&s, now); LCPetTapEgg(&s, now); LCPetTapEgg(&s, now);
    return s;
}

int main(void) {
    LCPetTime t0 = 1700035200; // UTC 当天 08:00，避免跨日影响去重测试

    // 孵化：点 3 次
    LCPetState s; LCPetInit(&s, t0, 42);
    CHECK(s.stage == LCPetStageEgg, "init egg");
    CHECK(LCPetTapEgg(&s, t0) == 0, "tap1 no hatch");
    CHECK(LCPetTapEgg(&s, t0) == 0, "tap2 no hatch");
    CHECK(LCPetTapEgg(&s, t0) == 1, "tap3 hatch");
    CHECK(s.stage == LCPetStageBaby, "baby after hatch");

    // 蛋放 10 分钟自动孵化
    LCPetInit(&s, t0, 7);
    LCPetSettle(&s, t0 + 601, 0);
    CHECK(s.stage == LCPetStageBaby, "auto hatch after 10min");

    // 前台结算 1 小时：饱食 -6（贪吃性格 -6.6，容差内单独判断范围）
    s = hatched(t0); s.personality = LCPetPersonalityLively;
    double f0 = s.fullness, e0 = s.energy;
    LCPetSettle(&s, t0 + 3600, 0);
    CHECK(NEAR(s.fullness, f0 - 6), "1h fullness -6");
    CHECK(NEAR(s.energy, e0 - 5.5), "1h energy lively -5.5");

    // 离线结算：0.35 倍、12 小时封顶；离开 3 天也只算 12h×0.35
    s = hatched(t0); s.personality = LCPetPersonalitySleepy;
    LCPetTime settled = LCPetSettle(&s, t0 + 3 * 86400, 1);
    CHECK(settled == 12 * 3600, "offline cap 12h");
    CHECK(NEAR(s.fullness, 80 - 6 * 12 * 0.35), "offline fullness decay");
    CHECK(s.fullness > 40, "weekend away not starving");

    // 时间倒退不结算
    s = hatched(t0);
    CHECK(LCPetSettle(&s, t0 - 3600, 0) == 0, "backwards time no settle");

    // 喂食与吃撑拒绝
    s = hatched(t0); s.fullness = 50;
    CHECK(LCPetFeedMeal(&s, t0) == LCPetActionOK && NEAR(s.fullness, 78), "meal +28");
    s.fullness = 92;
    CHECK(LCPetFeedMeal(&s, t0) == LCPetActionRefusedFull, "meal refused when full");
    s.fullness = 80;
    LCPetFeedMeal(&s, t0);
    CHECK(NEAR(s.fullness, 94), "meal halved when nearly full");

    // 零食连吃收益递减、掉健康
    s = hatched(t0); s.fullness = 50; double h0 = s.health;
    LCPetFeedSnack(&s, t0); double after1 = s.fullness;
    LCPetFeedSnack(&s, t0 + 60);
    CHECK(NEAR(after1, 60), "snack +10");
    CHECK(s.fullness - after1 < 10, "snack streak diminishing");
    CHECK(s.health < h0, "snack hurts health a bit");

    // 陪玩：耗精力；精力不足/重病拒绝
    s = hatched(t0); s.mood = 50; s.energy = 80;
    CHECK(LCPetPlay(&s, t0) == LCPetActionOK && s.mood > 50 && s.energy < 80, "play works");
    s.energy = 10;
    CHECK(LCPetPlay(&s, t0) == LCPetActionRefusedTired, "play refused tired");
    s.energy = 80; s.critical = 1;
    CHECK(LCPetPlay(&s, t0) == LCPetActionRefusedSick, "play refused critical");

    // 摸摸：10 分钟收益冷却
    s = hatched(t0); s.mood = 50;
    CHECK(LCPetPet(&s, t0) == LCPetActionOK && NEAR(s.mood, 53), "pet +3 mood");
    CHECK(LCPetPet(&s, t0 + 60) == LCPetActionCooldown, "pet cooldown");
    CHECK(LCPetPet(&s, t0 + 601) == LCPetActionOK, "pet after cooldown");

    // 睡觉恢复、睡满自动醒、提前叫醒掉心情
    s = hatched(t0); s.energy = 20;
    LCPetSleep(&s, t0);
    CHECK(LCPetFeedMeal(&s, t0) == LCPetActionRefusedSleeping, "no feed while sleeping");
    LCPetSettle(&s, t0 + 3600, 0);
    CHECK(s.energy > 35 && s.sleeping, "sleep recovers energy");
    LCPetSettle(&s, t0 + 6 * 3600, 0);
    CHECK(!s.sleeping && s.energy >= 99, "auto wake when full");
    s = hatched(t0); s.mood = 80;
    LCPetSleep(&s, t0); LCPetWake(&s, t0 + 600);
    CHECK(NEAR(s.mood, 75), "wake early grumpy");

    // 便便：喂食后产生、清理恢复清洁
    s = hatched(t0); s.fullness = 40;
    LCPetFeedMeal(&s, t0);
    CHECK(s.nextMessAt > t0, "mess scheduled");
    LCPetSettle(&s, s.nextMessAt + 1, 0);
    CHECK(s.messCount == 1, "mess appears");
    double c0 = s.cleanliness;
    CHECK(LCPetCleanMess(&s, t0 + 5 * 3600) == LCPetActionOK, "clean mess");
    CHECK(s.messCount == 0 && s.cleanliness > c0, "clean restores");
    CHECK(LCPetCleanMess(&s, t0) == LCPetActionNothingToClean, "nothing to clean");

    // 洗澡
    s = hatched(t0); s.cleanliness = 40;
    LCPetBath(&s, t0);
    CHECK(NEAR(s.cleanliness, 75), "bath +35");

    // 生病、吃药、重病不死亡且能救回
    s = hatched(t0);
    s.fullness = 0; s.mood = 0; s.cleanliness = 0; s.energy = 0; s.health = 40;
    for (int i = 1; i <= 24; i++) LCPetSettle(&s, t0 + i * 3600, 0);
    CHECK(s.sick, "neglect -> sick");
    CHECK(s.health >= 0, "health never below 0");
    CHECK(s.stage != LCPetStageEgg, "pet still alive (no death)");
    LCPetTime t1 = t0 + 24 * 3600;
    CHECK(LCPetMedicine(&s, t1) == LCPetActionOK, "medicine when sick");
    CHECK(LCPetMedicine(&s, t1 + 60) == LCPetActionCooldown, "medicine cooldown");
    // 救治：喂食+洗澡+睡觉+吃药循环，健康回升病愈
    for (int d = 0; d < 6 && s.sick; d++) {
        LCPetTime tt = t1 + d * 5 * 3600;
        s.sleeping = 0; s.fullness = 40; s.cleanliness = 40; s.mood = 60;
        LCPetFeedMeal(&s, tt); LCPetBath(&s, tt);
        LCPetSleep(&s, tt); LCPetSettle(&s, tt + 4 * 3600, 0); s.sleeping = 0;
        LCPetMedicine(&s, tt + 4 * 3600 + 1);
    }
    CHECK(!s.sick && s.health >= 55, "recovered from sickness");

    // 没生病吃药被拒绝
    s = hatched(t0);
    CHECK(LCPetMedicine(&s, t0) == LCPetActionRefusedNotSick, "medicine refused healthy");

    // 照顾失误每日去重
    s = hatched(t0); s.fullness = 3;
    LCPetSettle(&s, t0 + 3600, 0); // 饱食归零
    int m1 = s.careMistakes;
    s.fullness = 3; s.mood = 90; s.cleanliness = 90; s.energy = 90; s.health = 100;
    LCPetSettle(&s, t0 + 2 * 3600, 0); // 同日再归零
    CHECK(m1 >= 1, "starve mistake recorded");
    CHECK(s.careMistakes == m1, "mistake dedup same day");

    // 成长防刷：同类动作 2 小时内只给 1 点
    s = hatched(t0); s.fullness = 30;
    LCPetFeedMeal(&s, t0); double g1 = s.growth;
    s.fullness = 30; LCPetFeedMeal(&s, t0 + 600);
    CHECK(g1 == 1 && s.growth == 1, "growth category cooldown");

    // 成长阶段：年龄+成长值双条件
    s = hatched(t0); s.growth = 80;
    LCPetSettle(&s, t0 + 8 * 86400, 1);
    // 离线只结算 12h，但年龄按真实时间算 → 成年
    CHECK(s.stage == LCPetStageAdult, "adult stage");
    CHECK(s.adultForm != LCPetFormNone, "adult form decided");
    s = hatched(t0); s.growth = 80;
    LCPetSettle(&s, t0 + 3600, 0);
    CHECK(s.stage == LCPetStageBaby, "growth alone not enough, need age");

    // 需求判定与通知预测
    s = hatched(t0); s.fullness = 15;
    CHECK(LCPetCurrentNeed(&s) == LCPetNeedHungry, "need hungry");
    CHECK(LCPetPredictNeedSeconds(&s, LCPetNeedHungry) == 0, "already below threshold");
    s.fullness = 80;
    LCPetTime pred = LCPetPredictNeedSeconds(&s, LCPetNeedHungry);
    CHECK(pred > 20 * 3600 && pred < 40 * 3600, "predict hungry in ~28h offline");
    s.sleeping = 1;
    CHECK(LCPetPredictNeedSeconds(&s, LCPetNeedTired) == -1, "no tired prediction while sleeping");

    printf("%d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}
