# 设计说明

> 2026-11-10 · 初版设计记录
> 范围：**只做 L2**（会动、会跳、会跑、会开枪、会复活）。不追求 L3「像玩家」。

---

## 一、L2 的边界

| 做 | 不做 |
| :--- | :--- |
| 任意模式生成 AI 士兵 | 不给它 `PlayerState`、不伪造 SteamID |
| 直线移动 + 卡住自救 + 随机起跳 | 寻路、绕掩体、上下楼、过门 |
| 朝最近玩家逼近并点射 | 战术配合、躲掩体、找角度 |
| 死亡后 3 秒重新生成 | 进计分板 / 上小地图 / 占点 / 计入人数 |

一句话：**它是一个「会动的靶」，不是一个「机器人玩家」。**

---

## 二、状态机（5 Hz，游戏线程内）

```
                 ┌──────────── 每 200ms 一次 ────────────┐
                 │                                       │
   ┌─────────┐   │   ┌─────────┐   有目标 0<d≤12km   ┌────┴────┐
   │  spawn  ├───┼──►│ patrol  ├────────────────────►│  chase  │
   └────┬────┘   │   └────┬────┘                     └────┬────┘
        │        │        │ 到达航点 / 卡住≥4             │ d≤4km
        │        │        ▼ 换航点                       ▼
        │        │   （同 patrol）                   ┌─────────┐
        │        │                                    │ engage  │
        │        │                                    │ 驻停+转向│
        │        │                                    │ +点射   │
        │        │                                    └────┬────┘
        │        │                                         │ 目标丢失
        │        │                                         ▼
        │        │                                    回 patrol/chase
        │        │
        │   ┌────▼────┐  hp≤0
        └───┤  dead   │◄──────────── 任意状态
            └────┬────┘
                 │ 3 秒
                 └──► 重新 spawn（新的 Pawn + Controller）
```

**卡住自救**（patrol / chase 共用）：

| 条件 | 动作 |
| :--- | :--- |
| 连续 2 tick（0.4 s）位移 < 20 cm | 起跳（冷却 1.2 s） |
| 连续 4 tick（0.8 s）仍卡 | 以当前朝向 ±90°~180° 重抽航点，清零计数 |
| 任意时刻随机 2% | 起跳（防止观感呆板） |

---

## 三、六个动作的实现依据

全部接口均来自本机 `CXXHeaderDump`（UE4SS 反射导出），不是推测：

| 动作 | 调用 | 依据 | 备注 |
| :--- | :--- | :--- | :--- |
| 移动 | `AIController:MoveToLocation(dest, 120, true, **false**, false, false, nil, true)` | `AIModule.hpp` L356 | 第 4 参数 `bUsePathfinding=false` 是 direct 模式的关键 |
| 奔跑 | `pawn.CharacterMovement.MaxWalkSpeed = 600` | `ACharacter` 默认属性 | 每 tick 重写一次，防被移动组件自己改回 |
| 跳跃 | `pawn:Jump()` | `Engine.hpp` L7042 | 继承自 `ACharacter`，被 `ASQSoldier` 可用 |
| 转向 | `ctrl:K2_SetFocus(targetPawn)` | `AIModule.hpp` | 交战/追击时让 AI 面向目标 |
| 开枪 | `w = pawn:GetCurrentWeapon()`；`w:ServerStartFire()` / `w:ServerStopFire()` / `w:ServerStartReload()` | `Squad.hpp`（`ASQWeapon`） | 用**武器**的 Server 入口，而不是士兵的 `BeginFireWeapon`（后者是输入态处理） |
| 复活 | 重新 `BeginSpawningActorFromClass` → `FinishSpawningActor` → `Possess` | `Engine.hpp` L7091 | 不做「同 Pawn 复活」，S44 的重生走 GameMode + PlayerState，AI 没有 |

**为什么不用 Raycast 做避障**：`KismetSystemLibrary:LineTraceSingle` 的 `FHitResult&` 是**输出参数**，
UE4SS Lua 处理 out 参数需要构造结构体再回读，坑多且容易在游戏线程里出错。
MVP 阶段用「位移检测」代替射线，代价是撞墙后要多花 0.4 秒才发现。

**为什么不用 `BT_Undead`**：它是僵尸行为树（近战扑咬），形态与需求不符；
但它是**唯一一份能在本服跑起来的 AI 行为树范本**，后续要写 BT 时按它的结构来。

---

## 四、阵营问题（E5，本项目唯一的「效果风险」）

`ASQSoldier` 有 `GetTeam()` / `GetTeamState()`，但**没有 setter**；阵营来自
`PlayerState → TeamState` 链，而 AI 没有 `PlayerState`。所以出生后大概率是 `Team_Neutral`。

后果分三种，必须在 E5 实测确定是哪一种：

| 现象 | 含义 | 处置 |
| :--- | :--- | :--- |
| 有枪声、玩家掉血 | 伤害路径不查阵营 | ✅ 最理想，L2 直接达成 |
| 有枪声、玩家不掉血 | 伤害被「友军/中立」拦掉 | 见下方三条 |
| 连枪声都没有 | `ServerStartFire` 需要 PC 上下文 | 改用 `pawn:BeginFireWeapon()`，或给 AI 造最小 Controller 上下文 |

三条可能的处置（按代价排序，均未验证）：

1. **换生成阵营**：生成与目标敌对的阵营 BP（如目标图是美军，就生成德军 bp），
   部分 BP 自带默认 team info。成本最低，先试这个。
2. **设置出生点阵营**：`ASQGameSpawn::SetTeam(ESQTeam)` 是反射函数，用对应队伍的出生点生成。
3. **造最小 PlayerState**：给 AI 的 Controller 打开 `bWantsPlayerState`（`AAIController` 有该位），
   让 GameMode 走一次创建流程 —— 最接近「真玩家」，但也最接近红线，**非必要不做**。

> 🔴 **红线**：无论走哪条，都**不要**给 AI 伪造 SteamID、不要让它进玩家统计与排行榜、
> 不要把「AI 在跑」包装成「服务器有人」。做的事可以很大，说法必须准。

---

## 五、性能预算

| 项 | 估算 | 依据 |
| :--- | :--- | :--- |
| 每 bot 每 tick 的反射调用 | ≈ 8~12 次（位置 2、移动 1、速度 1、开火 1~2、目标 1、跳跃 0~1） | 代码路径 |
| 全局每 5 秒 | `FindAllOf("SQPlayerController")` 1 次 | 采集目标 |
| 全局换图 | `FindAllOf("SQGameSpawn"/"PlayerStart")` 1 次 | 仅换图时 |
| 大致开销 | 8 只 ≈ 每分钟 5 万次轻量反射调用 | 与 `status` op 同量级 |

**结论**：5 Hz 是保守选择。若 tick 掉到 45 以下，优先降 `count`，其次把 tick 降到 300 ms，
**不要**去动 `S44Bridge`（它才是承重件）。

---

## 六、与既有系统的关系

| 系统 | 关系 |
| :--- | :--- |
| `S44Bridge` v2.8 | **不依赖、不修改**。它管玩家/载具/事件，本 mod 只管自己的 bot |
| `s44-panel` 8020 | 暂不接入。后续可直接读 `bot_state.txt` 做看板（格式已按行设计，易解析） |
| `spawn_catalog.json` | 取 `cls` 用。里面的 153 个 character 都可作为候选外观 |
| `chatspawn.py` | 可复用其「白名单 + 幂等 + 熔断」思路；但本 mod 的熔断用 `off.txt` |
| MCSM 实例 | 同一个游戏服实例内运行，不需要新实例（AI 不占端口） |

---

## 七、未验证清单（按风险排序）

| # | 未验证项 | 影响 | 验证成本 |
| :-: | :--- | :--- | :--- |
| 1 | `MoveToLocation(bUsePathfinding=false)` 在**无 navmesh** 时是否真的移动 | 决定 L2 成立与否 | 一条日志即可 |
| 2 | `ServerStartFire` 在没有 PC 的 AI 上是否生效 | 决定「会不会开枪」 | 听声音/看火光 |
| 3 | 阵营 / 伤害判定（§四） | 决定「打不打得死」 | 让 bot 打自己 |
| 4 | `SQAIController` 能否被 `SpawnActor` 直接生成 | 影响 E2 | 看 `ctrl=true` |
| 5 | 生成的士兵是否带完整装备与 AnimBP（会不会 T-pose） | 观感 | 进服看一眼 |
| 6 | 每 tick 重写 `MaxWalkSpeed` 会不会被移动组件覆盖回原值 | 影响「跑不跑得起来」 | 看实际速度 |
| 7 | 换图后旧引用是否全部释放（`LoadMapPostHook` 是否够） | 影响稳定性 | 连续换 3 次图 |

前 3 项是**项目成败线**，其余是打磨项。
