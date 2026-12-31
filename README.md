# LCPet — LiveContainer 桌面养成宠物

一个只做宠物的 LiveContainer 插件（未签名 `dylib`，双模式：宿主版 `LCPet.dylib`
走新版 `Tweaks/UIAddOns` 插件管理，guest 版 `LCPetGuest.dylib` 走 `Tweaks/global`）：
一只住在 LiveContainer 里的电子宠物，
会饿、会脏、会困、会生病、会长大，摸它有动画，**永不死亡，重病也能救回来**。

没有更新检测、没有联网、没有账号、没有服务器。所有数据只存在本机。

## 功能

- **经典养成**：饱食 / 心情 / 清洁 / 精力 / 健康 / 亲密度 + 成长值 + 体重。
- **照顾动作**：正餐、零食、陪玩、摸摸、洗澡、清理便便、睡觉/唤醒、吃药。
- **成长**：蛋（点 3 次孵化）→ 幼年 → 成长期 → 少年期 → 成年期，约 7 天成年；
  成年形态（元气/温顺/贪吃圆润/独立/病弱倔强）由你的养法决定。
- **性格**：活泼 / 贪吃 / 黏人 / 爱干净 / 贪睡，孵化时随机，影响数值与台词。
- **不死亡**：健康太低只会重病、虚弱、昏睡休养；吃药、喂食、清理、睡觉就能救回来。
- **6 个内置形象**：奶团猫、柴犬团子、小熊、垂耳兔、青蛙、小机器人。
  在照顾面板里可预览并点选切换，立即生效并持久化到存档；
  每个形象共用同一套程序绘制与动画系统，待机呼吸/眨眼、摸摸、睡觉、
  生病、饿/脏/困表情与气泡、照顾特效全部可用。蛋的斑点颜色也随形象变化。
- **摸摸动画**：点按立即倾斜回弹、眯眼、冒爱心；滑动抚摸跟随摇摆；
  睡觉时摸只轻轻动一下，生病时虚弱蹭手，戳太快会摇头说“轻一点啦”。
- **跨 App 跟随**：在 LiveContainer 主页和打开的 App 里都显示，始终只有一只
  （guest 进程写认领心跳，本体自动隐藏自己的那只）。
- **离线结算**：离开时状态按 0.35 倍缓慢衰减，单次最多结算 12 小时，
  周末没开 LiveContainer 也不会养崩。

### 操作

| 操作 | 效果 |
|---|---|
| 点按宠物 | 摸摸（动画 + 心情/亲密度） |
| 滑动抚摸 | 跟随摇摆 + 爱心 |
| 双击宠物 | 打开照顾面板 |
| 长按宠物 | 快捷菜单（喂食/陪玩/洗澡/睡觉） |
| 拖动 | 移动位置；靠边半隐藏，定时探头，点按展开 |

## 通知是怎么实现的

LiveContainer 本身不发宠物通知；这个插件用的是 iOS 系统的
**本地通知（UserNotifications）**，不是 APNs 服务器推送，不需要服务器、不需要联网。

原理：

1. 插件以 dylib 形式注入 LiveContainer 进程运行，所以它能以 **LiveContainer 的名义**
   申请通知权限、发送通知。iOS 设置里看到的也是 LiveContainer 的通知开关。
2. 每次照顾宠物、回到前台或离开前台时，插件按当前状态**预测**饱食/清洁/精力/心情
   跌破提醒阈值的时间，预先向系统排好几条定时本地通知（固定 identifier 去重，
   照顾后取消旧的并重排）。
3. 到时间后由 **iOS 系统**弹出横幅，即使 LiveContainer 已被杀掉也会送达；
   点通知会打开照顾面板。
4. 免打扰 23:00–08:00（自动推迟到早上 8 点），每天最多 3 条，可在照顾面板关闭，
   面板里也有“发送测试通知”。

限制（重要）：

- 通知权限只在 **LiveContainer 本体进程**申请和调度；在 guest App 里照顾宠物后，
  已排好的提醒要等回到本体时才会按新状态重排，期间可能收到一条过时提醒。
- 预测基于离线衰减速率；如果你中途打开 LiveContainer 照顾了宠物，提醒会取消重排。
- iOS 对本地通知的送达时间有系统调度，横幅可能有分钟级延迟；专注模式/勿扰会按系统规则拦截。

## 安装

### 新版 LiveContainer（3.8.17+，有「插件管理」）

1. 把 `LCPet.dylib` 放入 LiveContainer 的 **`Tweaks/UIAddOns`** 文件夹
   （或在「模块」→ `UIAddOns` 文件夹点 `+` 导入，导入后自动签名；
   手动放入的点右上角「签名」）。
2. 把 `LCPetGuest.dylib` 放入 **`Tweaks/global`** 文件夹并同样签名
   （这份负责宠物在 guest App 里跟随；只装宿主版则宠物只在 LC 主页出现）。
3. 在「设置 → 插件管理」确认「启用插件」和 LCPet 开关已开；
   照顾面板也可以从这里点进 LCPet 的设置页打开。
4. 完全退出并重新启动 LiveContainer，宠物蛋会出现，点它 3 次孵化。
5. 首次启动会申请通知权限（挂在 LiveContainer 名下）；拒绝后可在
   iOS 设置 → LiveContainer → 通知中重新开启。

### 旧版 LiveContainer（无插件管理）

1. 在 LiveContainer 设置页连续点击版本号 5 次，开启开发者设置，
   打开「Load Tweaks to LiveContainer Itself」（向 LiveContainer 加载模块）。
2. 把 `LCPet.dylib` 放入 LiveContainer 的 **Tweaks** 文件夹，或在 Tweaks 页导入，
   点击进行签名（未签名不生效）。旧版只需这一份，不要放 guest 版。
3. 完全退出并重新启动 LiveContainer。

### 布偶猫形象素材包（可选）

宠物可在照顾面板「宠物形象」里切换柴犬 / 布偶猫（蓝双色，真实感）/ 大熊猫。
布偶猫素材包 `LCPet-ragdoll-cat-assets.zip` 解压后把里面的 `assets` 文件夹
合并到 LiveContainer 的 `Documents/LCPet/assets/`（与狗狗素材共存：
狗狗是 `anim_*` / `pose_*`，猫是 `cat_anim_*` / `cat_pose_*`，互不覆盖）。
装好后在面板切到「🐱 布偶猫」即生效，动作与狗狗同构（待机、挥爪、喵叫、
跳、睡觉、生病、讨食、吃饭、洗澡、飞盘、翻肚皮、行走、尾巴坐边、爬、探头等）。
没装猫素材包时切过去会回退程序绘制形象。

### 大熊猫形象素材包（可选）

照顾面板「宠物形象」还可切换到大熊猫宝宝（真实感）。素材包
`LCPet-panda-assets.zip` 解压后把里面的 `assets` 文件夹合并到
`Documents/LCPet/assets/`（熊猫是 `panda_anim_*` / `panda_pose_*`，
与狗狗、布偶猫三套共存互不覆盖）。装好后在面板切到「🐼 大熊猫」
即生效，动作同构（吃竹子、翻肚皮、爬、探头等），叫声台词为「嘤~」。
没装熊猫素材包时切过去会回退程序绘制形象。

### 海边妹子形象素材包（可选）

照顾面板「宠物形象」还可切换到海边妹子（真人漫剧风黑长发）。素材包
`LCPet-beauty-assets.zip` 解压后把里面的 `assets` 文件夹合并到
`Documents/LCPet/assets/`（妹子是 `girl_anim_*` / `girl_pose_*`，
与狗狗、布偶猫、大熊猫四套共存互不覆盖）。装好后在面板切到
「👧 海边妹子」即生效，动作同构（挥手、捧脸、跳、比心、行走回眸等；
吃饭/洗澡/飞盘/翻肚皮/背对/爬为现有姿势替代映射），叫声台词为「嗯~」。
没装妹子素材包时切过去会回退程序绘制形象。

### 白老虎形象素材包（可选，幼年 + 成年两套）

照顾面板「宠物形象」还可切换到白老虎（雪白浅灰条纹、冰蓝眼睛），
带幼年和成年两套完整动作。素材包 `LCPet-tiger-assets.zip` 解压后把
里面的 `assets` 文件夹合并到 `Documents/LCPet/assets/`（幼崽是
`tiger_cub_anim_*` / `tiger_cub_pose_*`，成年是 `tiger_anim_*` /
`tiger_pose_*`，与其它形象多套共存互不覆盖）。装好后在面板切到
「🐯 白老虎」即生效，形象随成长阶段自动切换：蛋/幼年/儿童阶段显示
幼崽（叫声「嗷呜~」），长到少年/成年自动换成年白老虎（叫声「吼~」），
面板状态行会标明「白老虎·幼年/成年」。这套阶段切换是通用机制：
给任何形象补 `<前缀>cub_` 幼年包放进 assets，幼年阶段就会自动用
幼年包，没有幼年包的形象保持原样。
没装老虎素材包时切过去会回退程序绘制形象。

### 真实柴犬形象素材包（可选，幼年 + 成年两套）

两种柴犬并存可选：原版「🐶 卡通柴犬」保持原样（素材仍是
`anim_*` / `pose_*`，各成长阶段不切换）；新增「🐕 真实柴犬」
（赤柴，真实感），带幼年和成年两套完整动作。素材包
`LCPet-rshiba-assets.zip` 解压后把里面的 `assets` 文件夹合并到
`Documents/LCPet/assets/`（幼崽是 `rshiba_cub_anim_*` /
`rshiba_cub_pose_*`，成年是 `rshiba_anim_*` / `rshiba_pose_*`，
与其它形象多套共存互不覆盖）。装好后在面板切到「🐕 真实柴犬」
即生效：蛋/幼年/儿童阶段显示幼崽（叫声「汪呜~」），长到少年/成年
自动换成年赤柴（叫声「汪！」），面板状态行会标明「真实柴犬·幼年/成年」。
没装素材包时切过去会回退程序绘制形象。

> 注意：早期幼年合并包里的柴犬幼崽曾用 `cub_` 前缀，现已作废并改名
> `rshiba_cub_`。若已把旧 `cub_*` 文件装进 `assets/`，可删除
> `cub_` 开头的文件；不删也不影响——卡通柴犬已禁用幼年探测，
> 各阶段都保持卡通原样。

### 布偶猫 / 大熊猫幼年期素材包（可选）

布偶猫和大熊猫都补了幼年期完整动作包，合并在素材包
`LCPet-cubs-assets.zip` 里（该包内的柴犬幼崽 `cub_*` 已作废，
见上一节），解压后把里面的 `assets` 文件夹合并到
`Documents/LCPet/assets/`（布偶猫幼崽是 `cat_cub_anim_*` /
`cat_cub_pose_*`，大熊猫宝宝是 `panda_cub_anim_*` /
`panda_cub_pose_*`，与各成年包及其它形象共存互不覆盖）。
装好后不用额外操作：蛋/幼年/儿童阶段自动显示幼崽形象，
长到少年/成年自动换回成年形象，动作与成年包同构。
没装幼年包时幼年阶段保持成年形象，不影响使用。

存档位置：`Documents/LCPet/save.plist`（本体与 guest 共用，文件锁 + 原子写）。
更新：两份 dylib 一起换新版再分别签名，不要只换一份。
卸载：删除 `Tweaks/UIAddOns/LCPet.dylib` 和 `Tweaks/global/LCPetGuest.dylib`
后重启 LiveContainer；存档文件夹可一并删除。

## 构建

需要 macOS + Xcode（iPhoneOS SDK），产物为 arm64、iOS 15+ 未签名 dylib 两份
（宿主版 + guest 版，同一套源码，guest 版 `-DLCPET_GUEST_BUILD` 类名加前缀）：

```bash
bash build.sh
```

没有 Mac 时可用 GitHub Actions：推送到仓库后 `.github/workflows/build.yml`
会在 macOS runner 上构建并上传两份 dylib artifact。

养成引擎是纯 C（`LCPetEngine.c/.h`），与 UI 分离，可在 Linux/macOS 上直接测试：

```bash
bash tests/run_tests.sh
```

## 结构

```text
LCPetEngine.h/.c   纯 C 养成规则：结算、动作、成长、生病、需求预测（可离线测试）
LCPet.m            UIKit 悬浮宠物、摸摸动画、照顾面板、共享存档、本地通知
tests/             引擎测试
build.sh           clang + iPhoneOS SDK 构建双 dylib（UIAddOns 宿主版 + global guest 版）
.github/workflows/ GitHub Actions 构建（引擎测试 + dylib）
```

## 灵感与许可证

- 灵感来自 [githubdulong/LCUpdateChecker](https://github.com/githubdulong/LCUpdateChecker)
  的桌面宠物形态（MIT），本项目为独立重写的干净原型，只保留“悬浮宠物 + 跨 App 跟随”
  的机制思路，不包含其更新检测功能与代码。
- 养成规则参考了经典电子宠物与开源项目（如 Termagotchi、PixelPet）的玩法设计。
- 6 个内置形象均为程序绘制的原创形象（奶团猫、柴犬团子、小熊、垂耳兔、青蛙、小机器人），
  不打包任何版权角色素材。
- 本项目代码以 MIT 许可证发布（见 LICENSE）。
