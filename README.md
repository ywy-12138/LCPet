# LCPet — LiveContainer 桌面养成宠物

一个只做宠物的 LiveContainer 插件（未签名 `dylib`）：一只住在 LiveContainer 里的电子宠物，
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

1. 在 LiveContainer 设置页连续点击版本号 5 次，开启开发者设置，
   打开「Load Tweaks to LiveContainer Itself」（向 LiveContainer 加载模块）。
2. 把 `LCPet.dylib` 放入 LiveContainer 的 **Tweaks** 文件夹
   （可在「文件」App 的 LiveContainer 目录中找到），或在 Tweaks 页导入。
3. 在 Tweaks 列表中**点击 LCPet 进行签名**（未签名不生效）。
4. 完全退出并重新启动 LiveContainer，宠物蛋会出现，点它 3 次孵化。
5. 首次启动会申请通知权限（挂在 LiveContainer 名下）；拒绝后可在
   iOS 设置 → LiveContainer → 通知中重新开启。

存档位置：`Documents/LCPet/save.plist`（本体与 guest 共用，文件锁 + 原子写）。
卸载：删除 Tweaks 里的 `LCPet.dylib` 后重启 LiveContainer；存档文件夹可一并删除。

## 构建

需要 macOS + Xcode（iPhoneOS SDK），产物为 arm64、iOS 15+ 未签名 dylib：

```bash
bash build.sh
```

没有 Mac 时可用 GitHub Actions：推送到仓库后 `.github/workflows/build.yml`
会在 macOS runner 上构建并上传 `LCPet.dylib` artifact。

养成引擎是纯 C（`LCPetEngine.c/.h`），与 UI 分离，可在 Linux/macOS 上直接测试：

```bash
bash tests/run_tests.sh
```

## 结构

```text
LCPetEngine.h/.c   纯 C 养成规则：结算、动作、成长、生病、需求预测（可离线测试）
LCPet.m            UIKit 悬浮宠物、摸摸动画、照顾面板、共享存档、本地通知
tests/             引擎测试
build.sh           clang + iPhoneOS SDK 构建单 dylib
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
