# S44Bot · Squad 44 Server AI Soldiers

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

在**任意游戏模式**下生成会 **移动 / 避障 / 奔跑 / 跳跃 / 开枪 / 复活** 的 AI 士兵。
UE4SS Lua 插件，独立于 `S44Bridge`（不碰它的单槽通道），装/卸都是一条命令。

> **v1.0.0 · 2026-11-11**
> 默认 `enabled=0`：安装后先运行只读能力探针，不会生成任何 AI 士兵。
> 确认探针结果后，再手动打开自检或生成。

---

## 一、它是什么 / 不是什么

| | |
| :--- | :--- |
| ✅ 是 | 服务端生成的 AI 士兵：看得见、打得到、会动、会还手、死了会重新出来 |
| ✅ 是 | 模式无关：不切图层、不改地图、不改 `CustomOptions.cfg` |
| ❌ 不是 | **玩家**：没有 `PlayerState`，不进计分板、不上小地图、不占人数、不参与占点 |
| ❌ 不是 | 寻路 AI：**本作地图没有导航网格**，只能直线移动，撞墙会卡（有自救逻辑，但不是寻路） |
| ❌ 不是 | 刷人数的工具（见 `docs/design.md` §四 红线） |

---

## 二、目录

```
s44bot\
├─ package\S44Bot\          ← 插件本体（安装源）
│  ├─ Scripts\main.lua      ← 全部逻辑（自包含）
│  ├─ default_config.txt    ← 默认配置（只在首次安装时拷进工作目录）
│  ├─ enabled.txt           ← UE4SS 识别用
│  └─ VERSION
├─ install.ps1              ← 安装（备份 + 拷贝 + 建工作目录 + 登记 mods.txt）
├─ uninstall.ps1            ← 卸载（可 -PurgeData 连日志一起清）
├─ tools\analyze.py         ← 重启后体检：读探针/日志/状态，直接给结论
└─ docs\design.md           ← 状态机 / 接口依据 / 阵营问题 / 红线
```

**运行期两个目录（安装后，`<GameDir>` 为 Squad 44 安装目录）**

| 路径 | 内容 |
| :--- | :--- |
| `<GameDir>\PostScriptum\Binaries\Win64\ue4ss\Mods\S44Bot\` | 插件代码（升级时整体覆盖） |
| `<GameDir>\PostScriptum\Binaries\Win64\Plugins\s44-bot\` | 工作目录：`bot_config.txt` / `bot.log` / `probe.txt` / `selftest.txt` / `bot_state.txt` / `off.txt` |

---

## 三、安装 / 卸载

要求：Squad 44 专用服务端已经安装 UE4SS；`<GameDir>` 为游戏根目录，其下应有 `PostScriptum\Binaries\Win64\ue4ss\Mods\`。

```powershell
# 安装（默认登记进 mods.txt；-DryRun 只演不写；-NoRegister 只拷文件）
powershell -ExecutionPolicy Bypass -File .\install.ps1 -GameDir "D:\SteamLibrary\steamapps\common\squad44"

# 卸载（保留日志；加 -PurgeData 连工作目录一起删）
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -GameDir "D:\SteamLibrary\steamapps\common\squad44"
```

安装器做的事：备份 `mods.txt` → robocopy `/E /XJD /XJF` → 建 `Plugins\s44-bot` 并放默认配置（已存在则不覆盖）→ 幂等追加 `S44Bot : 1`（无 BOM、LF 换行）。

**它不会重启服务器。** 重启由你决定。

---

## 四、三段式上线（前两段都不用进游戏）

### 第 1 段：能力探针（默认，零风险）

重启后插件自动跑一次探针，把结果写进 `Plugins\s44-bot\probe.txt`：

- 6 个类能否解析（德军伞兵 / 通用士兵 / Squad 控制器 / 引擎控制器 / 僵尸 AI 参照）
- 12 个 UFunction 能否解析（`MoveToLocation` / `Possess` / `Jump` / `ServerStartFire` …）
- 5 项实例计数（**`RecastNavMesh` 预期为 0**，用来验证「本作无路网」）
- 有人在线时额外测 `Health` / `CharacterMovement` / `GetCurrentWeapon` 可读性

全是只读查询，**不 spawn、不修改、不 Possess**。

### 第 2 段：生成自检（要你手动开一下）

重启前把 `bot_config.txt` 的 `selftest` 改成 `1`，重启后插件会：

1. 解析士兵类 → 2. 找出生点 → 3. 生成 1 个士兵 → 4. 读 `Health` / 武器
→ 5. 生成控制器 → 6. **尝试 Possess** → 7. 立刻销毁

结果写 `selftest.txt`。这一步覆盖生成与控制器的自检，不需要人进服看。

### 第 3 段：真跑（`enabled=1`）

`enabled` 改成 `1`，1 秒内开始生成。此时进服验证：**会不会走 / 开不开火 / 打不打得死**。

---

## 五、重启后体检（一条命令）

```powershell
python .\tools\analyze.py "D:\SteamLibrary\steamapps\common\squad44"
```

依次检查：安装完整性 → `UE4SS.log` 是否加载 → 探针结果 → 运行日志尾部 → 状态文件 → **给结论与下一步**。

---

## 六、参数速查

| 键 | 默认 | 说明 |
| :--- | ---: | :--- |
| `enabled` | **0** | 0 = 只探针；1 = 开始生成 |
| `probe` | 1 | 每次换图跑一次能力探针 |
| `selftest` | **0** | 1 = 跑一次生成自检，跑完自动销毁对象 |
| `count` | 6 | 同屏数量（4 核建议 6~8，压测 ≤16） |
| `radius` | 2500 | 活动半径（cm），小图够用 |
| `sprint` / `walk` | 600 / 350 | 每 tick 写入 `CharacterMovement.MaxWalkSpeed` |
| `fire_range` | 4000 | 进入此距离开始点射 |
| `engage_range` | 12000 | 进入此距离开始追击 |
| `burst` / `fire_gap` | 0.8 / 1.4 | 连射时长 / 间隔 |
| `respawn` | 3.0 | 死亡到复活秒数 |
| `jump_chance` | 0.02 | 巡逻时每 tick 随机起跳概率 |
| `cls` | 德军伞兵 K98 | 🔴 必须与地图阵营匹配 |
| `ctrl_cls` | `SQAIController` | 失败自动退 `AIModule.AIController` |

改完保存即生效（插件每 25 tick 重读一次配置，最多 5 秒）。

---

## 七、熔断与回滚

```powershell
# ① 秒级停手（不用重启）：建空文件即可
$GameDir = "D:\SteamLibrary\steamapps\common\squad44"
New-Item "$GameDir\PostScriptum\Binaries\Win64\Plugins\s44-bot\off.txt" -ItemType File -Force

# ② 只停生成、保留探针：bot_config.txt 改 enabled=0

# ③ 彻底卸载
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -GameDir $GameDir
```

`off.txt` 存在时，插件在一个 tick（200ms）内销毁自己生成的全部 Pawn 与 Controller，不碰玩家、不碰地图原有 Actor。

---

## 八、已知未解（不承诺）

1. **阵营**：AI 没有 `PlayerState`，`GetTeam()` 大概率 `Team_Neutral`。若伤害被拦，现象是「有枪声、不掉血」。三条处置见 [设计说明](docs/design.md) §四，均未验证。
2. **卡墙**：无导航网格的必然结果。当前只有「卡住 → 起跳 → 换方向」自救，不保证脱困；开阔地好，室内差。
3. **不动**：若 `MoveToLocation` 在无路网时拒绝请求，bot 会原地待命 —— 这是「会不会走」要排除的第一种可能。
4. **不读 `bIsWounded`**：位域读取会崩服（11-04 实测），存活判定只用 `float Health`。

---

## 九、许可证

MIT © 2026 GT730。详见 [LICENSE](LICENSE)。

本仓库仅包含插件脚本与文档，不包含任何 Squad 44 游戏资源或第三方 DLL。
