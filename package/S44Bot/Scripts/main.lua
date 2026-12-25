--[[ ============================================================================
  S44Bot · 服务器插件 v1.0        Squad 44 专用服务器 · UE4SS Lua Mod
  ----------------------------------------------------------------------------
  作用：在**任意游戏模式**下生成会 移动 / 避障 / 奔跑 / 跳跃 / 开枪 / 复活 的 AI 士兵。

  安装后默认 `enabled=0`：**只跑能力探针，不生成任何东西**。
  探针把「这台服务器到底能不能做 L2」的答案写进 Plugins\s44-bot\probe.txt，
  全是只读查询，零副作用。确认可用后再把 enabled 改 1。

  ── 设计约束（全部来自本机静态取证，非推测） ──────────────────────────────
  1. 本作地图**没有导航网格**（RecastNavMesh 0 命中）⇒ 移动一律用
     MoveToLocation 的 direct 模式（第 4 参数 bUsePathfinding=false），不寻路。
  2. 避障 = 卡住检测 + 重抽航点 + 遇阻起跳；不用 LineTrace（out 参数坑多）。
  3. 生成必须走游戏线程（异步线程 spawn 会与主线程互等 → 服务器卡死）。
  4. 一切 UObject 访问只在 ExecuteInGameThread 回调内；异步线程只碰文件。
  5. 🔴 绝不读 bIsWounded（位域，11-04 实测崩服）—— 存活只读 float Health。
  6. 不碰 S44Bridge 的 cmd.txt（单槽通道，多写者必冲突），完全独立。

  版本：1.0.0 · 2026-11-11
============================================================================ ]]

local VERSION = "3.21.0"

-- ── 路径 ──────────────────────────────────────────────────────────────────
-- 进程 CWD = Binaries\Win64，所有相对路径都要带 ue4ss/ 或 Plugins/ 前缀
local MOD_DIR  = "ue4ss/Mods/S44Bot/"
local WORK_DIR = "Plugins/s44-bot/"            -- 工作目录（配置/日志/探针/状态）
local CFG_DEF  = MOD_DIR .. "default_config.txt"
local LOG_FILE = WORK_DIR .. "bot.log"
local PROBE_F  = WORK_DIR .. "probe.txt"
local STATE_F  = WORK_DIR .. "bot_state.txt"
local OFF_F    = WORK_DIR .. "off.txt"

local TAG = "[S44Bot] "
local BOTS = {}   -- 前向声明：nearest 需要扫描其他 bot
local pendingRelocate = nil   -- 面板换了点位：先清旧 bot 再在新点位生成
local singleDone, singleAllow = true, 0   -- 单次生成：只允许生成一轮，死亡后不补
local DUMMIES = {}
local crewRequest = nil
local TICK_MS        = 50
local STATE_EVERY    = 10
local TARGET_REFRESH = 25
local CFG_REFRESH    = 25
local LOG_MAX_BYTES  = 200 * 1024

-- ═══════════════════════════════════════════════════════ 文件与日志

local function readFile(p)
    local f = io.open(p, "r")
    if not f then return nil end
    local ok, c = pcall(function() return f:read("*a") end)
    if not ok or type(c) ~= "string" then
        pcall(function() f:close() end)
        return nil
    end
    f:close()
    return c
end

local function writeFile(p, s)
    local f = io.open(p, "w")
    if not f then return false end
    f:write(s)
    f:close()
    return true
end

local function appendFile(p, s)
    local f = io.open(p, "a")
    if not f then return false end
    f:write(s)
    f:close()
    return true
end

local function logFileSize(p)
    local f = io.open(p, "r")
    if not f then return 0 end
    local n = f:seek("end") or 0
    f:close()
    return n
end

local function log(fmt, ...)
    local ok, s = pcall(string.format, fmt, ...)
    s = ok and s or tostring(fmt)
    print(TAG .. s .. "\n")                       -- 进 UE4SS.log
    -- 🔴 io 在 UE4SS 里偶发 FILE* 类型异常，日志写盘失败不能拖垮 tick
    pcall(function()
        if logFileSize(LOG_FILE) > LOG_MAX_BYTES then
            writeFile(LOG_FILE, "")
        end
        local line = string.format("%s %s\r\n", os.date("%Y-%m-%d %H:%M:%S"), s)
        if not appendFile(LOG_FILE, line) then
            -- 文件句柄异常时重置文件再写一次
            writeFile(LOG_FILE, "")
            appendFile(LOG_FILE, line)
        end
    end)
end

local function offSwitch()
    local f = io.open(OFF_F, "r")
    if f then f:close() return true end
    return false
end

-- ═══════════════════════════════════════════════════════ 配置

local DEFAULTS = {
    enabled     = 0,      -- 🔴 默认只跑探针
    probe       = 1,
    selftest    = 0,      -- 1 = 生成 1 个兵验证 E1/E2 后立刻销毁（默认关）
    count       = 6,
    radius      = 2500,
    sprint      = 500,
    walk        = 350,
    fire_range  = 4000,
    engage_range= 12000,
    burst       = 0.8,
    fire_gap    = 1.4,
    respawn     = 3.0,
    respawn_mode = "persistent", -- single=只生成一轮（死亡不补）；persistent=击杀后持续生成
    jump_chance = 0.02,
    cls         = "/Game/PostScriptum/Soldiers/GER/Fallschirmjager/BP_PS_GER_Fallschirmjager_K98.BP_PS_GER_Fallschirmjager_K98_C",
    ctrl_cls    = "/Script/Squad.SQAIController",
    stop_range  = 1500,     -- 交战时保持的距离（cm）
    focus_aim   = 1,        -- 1 = 交战中使用 SetFocus 让身体/枪口对准目标（已验证可恢复朝向）
    los_check   = 0,        -- 0 = 不做 LineOfSightTo/SetFocus（避免触碰将死目标）；1 = 开启
    crew_enabled = 0,
    avoid       = 1,        -- 1 = 前方有障碍时左右绕行（无导航网格的轻量避障）
    stop_fire_delay = 0.3,  -- 停下后多少秒才允许开火
    hit_chance  = 80,       -- 静止目标命中率
    hit_chance_moving = 70,
    hit_chance_stack = 10,   -- 同一目标每多打一发，命中率叠加 10 个百分点
    hit_chance_max = 95,    -- 命中率上限
    aim_time_moving = 0.5,  -- 移动目标需要持续瞄准多久
    exposure_crouch = 0.65, -- 蹲姿可见比例系数
    exposure_prone  = 0.40, -- 卧姿可见比例系数
    attack_delay = 4.0,     -- 出生后多少秒内禁止攻击
    damage_delay = 1,       -- 1 = 按子弹飞行时间延迟伤害（对齐曳光/枪声）
    damage      = 34,       -- 每次命中伤害（ApplyDamage 近似）
    faction     = "auto",   -- 兼容旧配置：enemy/auto=敌对；friendly/same=友军
    factions    = "enemy",  -- 按槽位轮换：enemy / friendly，例如 "enemy,friendly"
    set_team    = 0,        -- 1 = 同时写 PlayerState.TeamID（可能影响装备，默认关）   -- auto = 生成在玩家敌对阵营；same = 复制玩家（同队）
    enemy_cls_axis   = "/Game/PostScriptum/Soldiers/GER/Fallschirmjager/BP_PS_GER_Fallschirmjager_K98.BP_PS_GER_Fallschirmjager_K98_C",
    enemy_role_axis  = "/Game/PostScriptum/Gameplay/Teams/Roles/01-GER/04-Fallschirmjaeger/11_A-GER_Fall_Rifleman",
    enemy_cls_allies = "/Game/PostScriptum/Soldiers/UK/1st_Airborne/New/BP_PS_UK_1st_Airborne.BP_PS_UK_1st_Airborne_C",
    enemy_role_allies= "/Game/PostScriptum/Gameplay/Teams/Roles/02-UK/01-1st_Airborne/11_A-UK_1stAirborne_Rifleman",
    require_player = 1,     -- 1 = 没有真人在线就不生成（空服生成无 role 的 bot 可能触发原生崩）
    effects     = 0,        -- 0=关；1=ClientPlaySound(2D)；2=ClientPlaySoundAtLocation(3D)        -- 1 = 服务端广播枪声（ClientPlaySoundAtLocation）
    effects_multicast = 0,  -- 1 = 额外尝试 SQWeapon:MulticastFireProjectile（参数待验证，默认关）
    role_mode = "player",   -- player = 复制真人玩家的兵种/装备；none = 不装备
    spawn_in_front = 0,      -- 1 = 在玩家正前方扇形区域生成（配合 spawn_near_player）
    spawn_dist_min = 1200,    -- 前方生成最近距离 cm
    spawn_dist_max = 2500,    -- 前方生成最远距离 cm
    spawn_near_player = 1,   -- 1 = 优先在第一名玩家附近 15m 生成（便于 E4/E5 验证）
    spawn_shape = "random",  -- random=随机；line=直线；fan=扇形（朝玩家方向张开）
    spawn_line_angle = 90,   -- 直线角度：0=东(+X)，90=北(+Y)
    spawn_line_length = 3000,-- 直线总长 cm
    spawn_fan_angle = 120,   -- 扇形张角（度）
    spawn_fan_radius = 2500, -- 扇形半径 cm
    spawn_spread = 1000,     -- 所有分布叠加的随机散布半径 cm（默认 10m）
    move_mode   = "teleport", -- teleport = 扫掠步进（当前方案）；direct = AddMovementInput；path = MoveToLocation
}

local cfgCache, cfgAt = nil, 0

local function parseCfg(txt, out)
    if type(txt) ~= "string" then return out end
    for line in txt:gmatch("[^\r\n]+") do
        line = line:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" and line:sub(1, 1) ~= "#" and line:sub(1, 1) ~= ";" then
            local k, v = line:match("^([%w_]+)%s*=%s*(.*)$")
            if k and out[k] ~= nil then
                out[k] = tonumber(v) or v
            end
        end
    end
    return out
end

local function loadCfg(force)
    local nowT = tonumber(os.time()) or 0
    if cfgCache and not force and (nowT - (tonumber(cfgAt) or 0)) < 1 then return cfgCache end
    local c = {}
    for k, v in pairs(DEFAULTS) do c[k] = v end
    -- 默认配置模板（首次运行若无工作目录配置，用它，并尽量写出一份）
    local def = readFile(CFG_DEF)
    if def then parseCfg(def, c) end
    local user = readFile(WORK_DIR .. "bot_config.txt")
    if user then
        parseCfg(user, c)
    elseif def then
        writeFile(WORK_DIR .. "bot_config.txt", def)
    end
    -- 面板“地图点选生成”：一次性请求文件
    local req = readFile(WORK_DIR .. "spawn_request.txt")
    if req then
        local r = {}
        for line in req:gmatch("[^\r\n]+") do
            local k, v = line:match("^%s*([%w_]+)%s*=%s*(.*)%s*$")
            if k then r[k] = v end
        end
        local x, y, z = tonumber(r.x), tonumber(r.y), tonumber(r.z)
        if x and y then
            c.spawn_fixed = 1
            c.spawn_x, c.spawn_y, c.spawn_z = x, y, (z or 0)
            local mode = tostring(r.mode or "persistent")
            if mode == "single" then
                c.respawn_mode = "single"
                singleDone, singleAllow = false, (tonumber(c.count) or 1)
            else
                c.respawn_mode = "persistent"
                singleDone, singleAllow = false, 0
            end

            if tonumber(r.effects_multicast) then c.effects_multicast = tonumber(r.effects_multicast) end
            log("面板点位生成：x=%.0f y=%.0f z=%.0f count=%s factions=%s", x, y, z or 0, tostring(c.count), tostring(c.factions))
            -- 持久化点位：cfg 每秒从文件重建，必须落盘才能持续生效
            writeFile(WORK_DIR .. "spawn_point.txt", string.format("x=%.1f\ny=%.1f\nz=%.1f\n", x, y, z or 0))
            pendingRelocate = { x = x, y = y, z = z or 0 }
        end
        pcall(function() os.remove(WORK_DIR .. "spawn_request.txt") end)
    end
    -- 载具假人请求（一次性）
    local crew = readFile(WORK_DIR .. "crew_request.txt")
    if crew then
        local r = {}
        for line in crew:gmatch("[^\r\n]+") do
            local k, v = line:match("^%s*([%w_]+)%s*=%s*(.*)%s*$")
            if k then r[k] = v end
        end
        if r.vehicle and r.vehicle ~= "" then
            crewRequest = { vehicle = r.vehicle, count = tonumber(r.count) or 4, factions = r.factions or "enemy",
                            x = tonumber(r.x), y = tonumber(r.y), z = tonumber(r.z) }
            log("乘员请求：载具=%s 数量=%s 阵营=%s", crewRequest.vehicle, tostring(crewRequest.count), tostring(crewRequest.factions))
        end
        pcall(function() os.remove(WORK_DIR .. "crew_request.txt") end)
    end

    -- 已持久化的面板点位
    local sp = readFile(WORK_DIR .. "spawn_point.txt")
    if sp then
        local r = {}
        for line in sp:gmatch("[^\r\n]+") do
            local k, v = line:match("^%s*([%w_]+)%s*=%s*(.*)%s*$")
            if k then r[k] = v end
        end
        if tonumber(r.x) and tonumber(r.y) and (math.abs(tonumber(r.x)) > 1 or math.abs(tonumber(r.y)) > 1) then
            c.spawn_fixed = 1
            c.spawn_x, c.spawn_y, c.spawn_z = tonumber(r.x), tonumber(r.y), tonumber(r.z) or 0

        end
    end
    cfgCache, cfgAt = c, nowT
    return c
end

-- ═══════════════════════════════════════════════════════ 反射小工具

local function isUClass(o)
    if o == nil then return false end
    local s = tostring(o)
    -- 蓝图类在 UE4SS 里是 "BlueprintGeneratedClass"，原生类是 "UClass"
    return s:sub(1, 6) == "UClass" or s:find("Class", 1, true) ~= nil
end

local function safe(fn, ...)
    local ok, ret = pcall(fn, ...)
    if ok then return ret end
    return nil, tostring(ret)
end

-- UE4SS v4：有效性判断只有方法形式 o:IsValid()，没有全局 IsValid(o)
local function isValid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return (ok and v) and true or false
end

local function resolveClass(path)
    if not path or path == "" then return nil end
    local c = safe(StaticFindObject, path)
    if isUClass(c) then return c end
    if path:sub(1, 6) == "/Game/" then
        c = safe(LoadAsset, path)              -- 仅游戏线程可调
        if isUClass(c) then return c end
    end
    return nil
end

local function alivePawn(p)
    if not (p and isValid(p)) then return false end
    local hp = safe(function() return p.Health end)
    if type(hp) == "number" and hp <= 0.5 then return false end
    return true
end

local function resolveObject(path)
    if not path or path == "" then return nil end
    -- 只给包路径会返回 Package，必须补成 ObjectPath：/Path/AssetName.AssetName
    local full = path
    if not path:find("%.") then
        local name = path:match("([^/]+)$")
        if name then full = path .. "." .. name end
    end
    local o = safe(StaticFindObject, full) or safe(StaticFindObject, path)
    if o and tostring(o):sub(1, 7) ~= "Package" then return o end
    if path:sub(1, 6) == "/Game/" then
        local a = safe(LoadAsset, full) or safe(LoadAsset, path)
        if a and tostring(a):sub(1, 7) ~= "Package" then return a end
    end
    return nil
end

local function resolveFunc(path)
    local f = safe(StaticFindObject, path)
    if f == nil then return nil end
    local s = tostring(f)
    if s:sub(1, 9) == "UFunction" then return f end
    return nil
end

-- ═══════════════════════════════════════════════════════ 能力探针
-- 只读：查类、查 UFunction、数实例。不生成、不修改、不 Possess。

local PROBE_CLASSES = {
    { "士兵_德军伞兵_K98",  "/Game/PostScriptum/Soldiers/GER/Fallschirmjager/BP_PS_GER_Fallschirmjager_K98.BP_PS_GER_Fallschirmjager_K98_C" },
    { "士兵_通用可变基类",  "/Game/Blueprints/Soldiers/BP_MutableSoldier.BP_MutableSoldier_C" },
    { "AI控制器_Squad",     "/Script/Squad.SQAIController" },
    { "AI控制器_SquadBP",   "/Game/PostScriptum/AI/BP_SQAIController.BP_SQAIController_C" },
    { "AI控制器_引擎基类",  "/Script/AIModule.AIController" },
    { "僵尸AI控制器(参照)", "/Game/Blueprints/ZombieAI/UndeadMode/UndeadBehaviour/AI_UndeadController.AI_UndeadController_C" },
    { "僵尸AI生成器(参照)", "/Game/PostScriptum/Gameplay/GameModes/Zombie/AI/BP_AI_Spawner.BP_AI_Spawner_C" },
}

local PROBE_FUNCS = {
    { "移动_MoveToLocation",   "/Script/AIModule.AIController:MoveToLocation" },
    { "停走_StopMovement",     "/Script/AIModule.AIController:StopMovement" },
    { "朝向_K2_SetFocus",      "/Script/AIModule.AIController:K2_SetFocus" },
    { "附身_Possess",          "/Script/Engine.Controller:Possess" },
    { "跳_Jump",               "/Script/Engine.Character:Jump" },
    { "取位置_K2_GetActorLocation", "/Script/Engine.Actor:K2_GetActorLocation" },
    { "销毁_K2_DestroyActor",  "/Script/Engine.Actor:K2_DestroyActor" },
    { "开火_ServerStartFire",  "/Script/Squad.SQWeapon:ServerStartFire" },
    { "停火_ServerStopFire",   "/Script/Squad.SQWeapon:ServerStopFire" },
    { "换弹_ServerStartReload","/Script/Squad.SQWeapon:ServerStartReload" },
    { "生成_BeginSpawning",    "/Script/Engine.GameplayStatics:BeginSpawningActorFromClass" },
    { "生成_FinishSpawning",   "/Script/Engine.GameplayStatics:FinishSpawningActor" },
    -- 兵种/装备属主候选（只解析，不调用）
    { "PS_SetCurrentRole",     "/Script/Squad.SQPlayerState:SetCurrentRole" },
    { "PS_SpawnInventory",     "/Script/Squad.SQPlayerState:SpawnInventory" },
    { "Soldier_SetCurrentRole","/Script/Squad.SQSoldier:SetCurrentRole" },
    { "Soldier_SpawnInventory","/Script/Squad.SQSoldier:SpawnInventory" },
    { "GM_SetCurrentRole",     "/Script/Squad.SQGameMode:SetCurrentRole" },
    { "PC_SetCurrentRole",     "/Script/Squad.SQPlayerController:SetCurrentRole" },
    -- 表现层候选（只解析，不调用）
    { "W_MulticastFireWeapon",  "/Script/Squad.SQWeapon:MulticastFireWeapon" },
    { "S_MulticastFireWeapon",  "/Script/Squad.SQSoldier:MulticastFireWeapon" },
    { "W_MulticastFireProj",    "/Script/Squad.SQWeapon:MulticastFireProjectile" },
    { "W_MulticastImpact",      "/Script/Squad.SQWeapon:MulticastImpactEffect" },
    { "W_MulticastPlaySound",   "/Script/Squad.SQWeapon:MulticastPlaySound" },
    { "PC_ClientPlaySoundLoc",  "/Script/Engine.PlayerController:ClientPlaySoundAtLocation" },
    { "PC_ClientPlaySound",     "/Script/Engine.PlayerController:ClientPlaySound" },
    { "SQPC_ClientPlaySoundLoc","/Script/Squad.SQPlayerController:ClientPlaySoundAtLocation" },
    { "W_MulticastFireMulti",   "/Script/Squad.SQWeapon:MulticastFireMultipleProjectileEffects" },
    { "W_MulticastFireMultiSQ", "/Script/Squad.SQWeapon:MulticastFireMultipleProjectileEffectsSQ" },
    { "W_MulticastFireProjMulti","/Script/Squad.SQWeapon:MulticastFireProjectileMulti" },
    { "W_K2_EffectsNewClients", "/Script/Squad.SQWeapon:K2_SpawnEffectsForNewClients" },
}

local PROBE_COUNTS = {
    { "导航网格_RecastNavMesh", "RecastNavMesh" },     -- 预期 0：验证「本作无 navmesh」
    { "出生点_PlayerStart",     "PlayerStart" },
    { "出生点_SQGameSpawn",     "SQGameSpawn" },
    { "玩家控制器在线",         "SQPlayerController" },
    { "载具实例_参照物",        "SQVehicle" },
}

local function countOf(short)
    local arr = safe(FindAllOf, short)
    if type(arr) ~= "table" then return -1 end
    local n = 0
    for _, o in ipairs(arr) do if isValid(o) then n = n + 1 end end
    return n
end

local probeDone = false

local function runProbe(cfg)
    local L = {}
    local pass, fail = 0, 0
    local function add(okFlag, name, detail)
        if okFlag then pass = pass + 1 else fail = fail + 1 end
        L[#L + 1] = string.format("%s | %-26s | %s", okFlag and "PASS" or "FAIL", name, detail or "")
    end

    L[#L + 1] = "S44Bot 能力探针 v" .. VERSION
    L[#L + 1] = "时间: " .. os.date("%Y-%m-%d %H:%M:%S")
    local gs = safe(FindFirstOf, "SQGameState")
    if gs then L[#L + 1] = "地图: " .. tostring(safe(function() return gs:GetFullName() end)) end
    L[#L + 1] = string.rep("-", 78)

    L[#L + 1] = "[一] 类可解析性"
    for _, it in ipairs(PROBE_CLASSES) do
        local c = resolveClass(it[2])
        add(c ~= nil, it[1], c and tostring(c) or "解析失败")
    end

    L[#L + 1] = "[二] UFunction 可解析性（Lua 能否直接调）"
    for _, it in ipairs(PROBE_FUNCS) do
        local f = resolveFunc(it[2])
        add(f ~= nil, it[1], f and "可解析" or "不可解析")
    end

    L[#L + 1] = "[三] 场景实例计数"
    for _, it in ipairs(PROBE_COUNTS) do
        local n = countOf(it[2])
        local okFlag = (it[2] ~= "RecastNavMesh")
        if it[2] == "RecastNavMesh" then
            add(true, it[1], string.format("%d（0 = 无路网，符合设计前提）", n))
        else
            add(okFlag and n >= 0, it[1], string.format("%d", n))
        end
    end

    L[#L + 1] = "[四] 关键属性可读性"
    local anyPawn = nil
    local pcs = safe(FindAllOf, "SQPlayerController")
    if type(pcs) == "table" then
        for _, pc in ipairs(pcs) do
            if isValid(pc) then
                local p = safe(function() return pc.Pawn end)
                if alivePawn(p) then anyPawn = p break end
            end
        end
    end
    if anyPawn then
        local hp = safe(function() return anyPawn.Health end)
        add(type(hp) == "number", "Haystack.Health", tostring(hp))
        local cm = safe(function() return anyPawn.CharacterMovement end)
        add(cm ~= nil, "CharacterMovement", cm and tostring(cm) or "nil")
        local w = safe(function() return anyPawn:GetCurrentWeapon() end)
        add(w ~= nil, "GetCurrentWeapon", w and tostring(w) or "nil（空手/未持枪）")
    else
        L[#L + 1] = "SKIP | 当前无玩家在线，属性可读性需有人进服后复跑"
    end

    L[#L + 1] = string.rep("-", 78)
    L[#L + 1] = string.format("汇总: PASS %d / FAIL %d", pass, fail)
    if fail == 0 then
        L[#L + 1] = "结论: 基础能力齐全，可以把 bot_config.txt 的 enabled 改成 1 进入 E1。"
    else
        L[#L + 1] = "结论: 有 FAIL 项，先按名字定位。类不可解析=被 cook 掉；函数不可解析=该路径拼写不符。"
    end
    L[#L + 1] = "提示: enabled=0 时插件只跑本探针；enabled=1 才开始生成。删除 off.txt 不影响开关。"

    writeFile(PROBE_F, table.concat(L, "\n") .. "\n")
    log("探针完成：PASS %d / FAIL %d → %s", pass, fail, PROBE_F)
end

-- ═══════════════════════════════════════════════════════ 生成器

local GS_CDO, GS_BEGIN, GS_FINISH

local function ensureSpawnApi()
    if GS_CDO then return true end
    GS_CDO    = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    GS_BEGIN  = resolveFunc("/Script/Engine.GameplayStatics:BeginSpawningActorFromClass")
    GS_FINISH = resolveFunc("/Script/Engine.GameplayStatics:FinishSpawningActor")
    GS_DAMAGE = resolveFunc("/Script/Engine.GameplayStatics:ApplyDamage")
    return (GS_CDO and GS_BEGIN and GS_FINISH) ~= nil
end

-- 命中判定/伤害：S44BOTS 也是绕开原生开火，用 hitscan + ApplyPointDamage；
-- 这里先用 GameplayStatics:ApplyDamage 做等价的最小验证（无枪口特效）。
local function applyDamage(rec, cfg, target)
    if not (GS_CDO and GS_DAMAGE and target and alivePawn(target.pawn)) then return false, "no target" end
    local ok, err = pcall(function()
        GS_CDO:ApplyDamage(target.pawn, cfg.damage, rec.ctrl, rec.pawn, nil)
    end)
    return ok, err
end

local function findSpawnPoints()
    local pts = {}
    for _, name in ipairs({ "SQGameSpawn", "PlayerStart" }) do
        local arr = safe(FindAllOf, name)
        if type(arr) == "table" then
            for _, a in ipairs(arr) do
                if isValid(a) then
                    local loc = safe(function() return a:K2_GetActorLocation() end)
                    if loc and (math.abs(loc.X) + math.abs(loc.Y)) > 1 then
                        pts[#pts + 1] = { actor = a, x = loc.X, y = loc.Y, z = loc.Z }
                    end
                end
            end
        end
    end
    return pts
end

local function spawnActor(cls, x, y, z, yaw)
    local ctx = nil
    local pts = findSpawnPoints()
    if #pts > 0 then
        ctx = pts[1].actor
    else
        local any = safe(FindAllOf, "Actor")
        if type(any) == "table" then
            for _, a in ipairs(any) do if isValid(a) then ctx = a break end end
        end
    end
    if not ctx then return nil, "找不到 WorldContextObject" end

    local t = safe(function() return ctx:GetTransform() end)
    if not (type(t) == "table" and t.Translation and t.Rotation) then
        return nil, "GetTransform 异常"
    end
    t.Translation.X, t.Translation.Y, t.Translation.Z = x, y, z
    local half = math.rad(yaw or 0) / 2
    t.Rotation.X, t.Rotation.Y = 0, 0
    t.Rotation.Z, t.Rotation.W = math.sin(half), math.cos(half)

    local a = safe(GS_BEGIN, GS_CDO, ctx, cls, t, true, nil)
    if not a then return nil, "BeginSpawningActorFromClass 返回空" end
    local r = safe(GS_FINISH, GS_CDO, a, t)
    if not r then return nil, "FinishSpawningActor 失败" end
    return r
end

-- ═══════════════════════════════════════════════════════ 生成自检（E1/E2）
-- 只在 selftest=1 时跑一次：生成 1 个士兵 + 1 个控制器 + 尝试 Possess，然后全部销毁。
-- 结果写 selftest.txt。默认关闭——因为它真的会 spawn，是唯一有崩服风险的操作。

local selftestDone = false

local function runSelfTest(cfg)
    local L = { "S44Bot 生成自检 v" .. VERSION, "时间: " .. os.date("%Y-%m-%d %H:%M:%S") }
    local ok1 = ensureSpawnApi()
    L[#L + 1] = string.format("%s | GameplayStatics 可用", ok1 and "PASS" or "FAIL")
    if not ok1 then writeFile(WORK_DIR .. "selftest.txt", table.concat(L, "\n") .. "\n") return end

    local cls = resolveClass(cfg.cls)
    L[#L + 1] = string.format("%s | 士兵类解析 | %s", cls and "PASS" or "FAIL", cfg.cls)
    if not cls then writeFile(WORK_DIR .. "selftest.txt", table.concat(L, "\n") .. "\n") return end

    local pts = findSpawnPoints()
    L[#L + 1] = string.format("%s | 出生点 | %d 个", #pts > 0 and "PASS" or "FAIL", #pts)
    if #pts == 0 then writeFile(WORK_DIR .. "selftest.txt", table.concat(L, "\n") .. "\n") return end

    local p = pts[1]
    local pawn, err = spawnActor(cls, p.x, p.y + 300, p.z + 100, 0)
    L[#L + 1] = string.format("%s | 生成 Pawn | %s", pawn and "PASS" or "FAIL", pawn and tostring(pawn) or tostring(err))
    if not pawn then writeFile(WORK_DIR .. "selftest.txt", table.concat(L, "\n") .. "\n") return end

    local loc = safe(function() return pawn:K2_GetActorLocation() end)
    if loc then
        L[#L + 1] = string.format("INFO | 生成坐标 | %.0f %.0f %.0f", loc.X, loc.Y, loc.Z)
    end
    local hp = safe(function() return pawn.Health end)
    L[#L + 1] = string.format("%s | Health 可读 | %s", type(hp) == "number" and "PASS" or "FAIL", tostring(hp))
    local w = safe(function() return pawn:GetCurrentWeapon() end)
    L[#L + 1] = string.format("INFO | 初始武器 | %s", w and tostring(w) or "nil（可能未配装备）")

    -- 控制器 + Possess
    local ctrl, cerr
    for _, cp in ipairs({ cfg.ctrl_cls, "/Script/Squad.SQAIController", "/Script/AIModule.AIController" }) do
        local ccls = resolveClass(cp)
        if ccls then
            ctrl = spawnActor(ccls, p.x, p.y + 300, p.z + 100, 0)
            if ctrl then L[#L + 1] = string.format("PASS | 生成控制器 | %s", tostring(ctrl)) break
            else cerr = "spawn 返回空: " .. cp end
        else
            cerr = "类不可解析: " .. cp
        end
    end
    if not ctrl then
        L[#L + 1] = "FAIL | 生成控制器 | " .. tostring(cerr)
    else
        local okP, pErr = pcall(function() ctrl:Possess(pawn) end)
        local owned = safe(function() return pawn.Controller ~= nil end)
        L[#L + 1] = string.format("%s | Possess | pcall=%s owner=%s %s",
            (okP and owned) and "PASS" or "FAIL", tostring(okP), tostring(owned), okP and "" or tostring(pErr))
    end

    -- 立刻销毁，避免留垃圾
    if ctrl and isValid(ctrl) then safe(function() ctrl:K2_DestroyActor() end) end
    if isValid(pawn) then safe(function() pawn:K2_DestroyActor() end) end
    L[#L + 1] = "INFO | 已销毁自检对象"

    L[#L + 1] = "提示：PASS 说明 E1/E2 成立。要验 E3（会不会走）需把 enabled 改 1 并有人观察坐标。"
    writeFile(WORK_DIR .. "selftest.txt", table.concat(L, "\n") .. "\n")
    log("生成自检完成 → %sselftest.txt", WORK_DIR)
end

-- ═══════════════════════════════════════════════════════ 行为

local retryAt, players = {}, {}
local tickNo, nowS = 0, 0.0

local function now() return nowS end

local function d2(ax, ay, bx, by)
    local dx, dy = ax - bx, ay - by
    return math.sqrt(dx * dx + dy * dy)
end

local function relocate(rec, cfg)
    local a, r = math.random() * math.pi * 2, math.random() * cfg.radius
    rec.wp = { x = rec.origin.x + math.cos(a) * r, y = rec.origin.y + math.sin(a) * r }
end

local function setSpeed(rec, cfg, sprint)
    safe(function()
        local cm = rec.pawn.CharacterMovement
        if cm then
            cm.MaxWalkSpeed = sprint and cfg.sprint or cfg.walk
            cm.MaxAcceleration = 4096
            -- 关键：关掉走路制动，20Hz 输入之间速度不衰减
            cm.BrakingDecelerationWalking = 0
        end
    end)
end

local function isAlive(rec)
    if not rec.pawn or not isValid(rec.pawn) then return false end
    local hp = safe(function() return rec.pawn.Health end)   -- 🔴 不用 bIsWounded
    if type(hp) ~= "number" then return false end           -- unreachable/读不到：按死亡处理，避免后续 Pawn 调用
    return hp > 0.5
end

-- 位置缓存：完全避免对 Pawn 调用 K2_GetActorLocation（unreachable 时是致命 assert）
local function getPos(rec)
    local ox = rec.origin and rec.origin.x or 0
    local oy = rec.origin and rec.origin.y or 0
    local oz = rec.origin and rec.origin.z or 0
    return { X = rec.px or ox, Y = rec.py or oy, Z = rec.pz or oz }
end

-- 精确同步位置：读 RootComponent.RelativeLocation（属性读取，不触发 K2_GetActorLocation 的 unreachable 断言）
local function syncPos(rec)
    if not (rec.pawn and isValid(rec.pawn)) then return end
    local root = safe(function() return rec.pawn.RootComponent end)
    if not root then return end
    local loc = safe(function() return root.RelativeLocation end)
    if loc and type(loc.X) == "number" and type(loc.Y) == "number" then
        if (rec.posLogAt or 0) <= now() then
            rec.posLogAt = now() + 10.0
            local dx = math.abs(loc.X - (rec.px or loc.X)) + math.abs(loc.Y - (rec.py or loc.Y))
            if dx > 500 then
                log("槽位%d 位置同步修正：%.0f cm", rec.idx, dx)
            end
        end
        rec.px, rec.py, rec.pz = loc.X, loc.Y, (type(loc.Z) == "number" and loc.Z or rec.pz)
        local rot = safe(function() return root.RelativeRotation end)
        if rot and type(rot.Yaw) == "number" then rec.yaw = rot.Yaw end
    end
end

-- 生成位置：统一锚点 + 分布（random / line / fan）
local function computeSpawnPos(cfg, idx, ax, ay, src, pl)
    local shape = tostring(cfg.spawn_shape or "random")
    local n = math.max(1, tonumber(cfg.count) or 1)
    local spread = tonumber(cfg.spawn_spread) or 0
    local x, y = ax, ay
    if shape == "random" then
        if src == "玩家位置" then
            local dmin = tonumber(cfg.spawn_dist_min) or 1200
            local dmax = tonumber(cfg.spawn_dist_max) or 2500
            if dmax < dmin then dmin, dmax = dmax, dmin end
            local r = dmin + math.random() * (dmax - dmin)
            local ang
            if cfg.spawn_in_front == 1 and pl then
                ang = math.rad((tonumber(pl.yaw) or 0) + (math.random() - 0.5) * 120)
            else
                ang = math.random() * math.pi * 2
            end
            x = ax + math.cos(ang) * r
            y = ay + math.sin(ang) * r
        else
            local R = tonumber(cfg.spawn_spread) or 0
            local ang = math.random() * math.pi * 2
            local r = math.sqrt(math.random()) * R
            x = ax + math.cos(ang) * r
            y = ay + math.sin(ang) * r
        end
    elseif shape == "line" then
        local ang = math.rad(tonumber(cfg.spawn_line_angle) or 90)
        local len = tonumber(cfg.spawn_line_length) or 3000
        local t = 0
        if n > 1 then t = (idx - 1) / (n - 1) - 0.5 end
        x = ax + math.cos(ang) * len * t
        y = ay + math.sin(ang) * len * t
    elseif shape == "fan" then
        local base = 0
        if pl then base = math.atan(pl.y - ay, pl.x - ax) end
        local span = math.rad(tonumber(cfg.spawn_fan_angle) or 120)
        local t = 0
        if n > 1 then t = (idx - 1) / (n - 1) - 0.5 end
        local ang = base + span * t
        local r = tonumber(cfg.spawn_fan_radius) or 2500
        x = ax + math.cos(ang) * r
        y = ay + math.sin(ang) * r
    end
    -- random 已在分支内用圆盘半径；line/fan 再叠加散布
    if spread > 0 and (shape == "line" or shape == "fan") then
        x = x + (math.random() - 0.5) * 2 * spread
        y = y + (math.random() - 0.5) * 2 * spread
    end
    return x, y, shape
end
local groundZ
local function spawnBot(idx, cfg)
    if not ensureSpawnApi() then log("槽位%d：GameplayStatics 不可用", idx) return nil end
    local cls = nil
    local botTeam, botRole, friendly = nil, nil, false
    local modes = {}
    for m in tostring(cfg.factions or cfg.faction or "enemy"):gmatch("[^,]+") do
        m = m:gsub("^%s+", ""):gsub("%s+$", "")
        if m ~= "" then modes[#modes + 1] = m end
    end
    if #modes == 0 then modes = { "enemy" } end
    local mode = modes[((idx - 1) % #modes) + 1]
    friendly = (mode == "friendly" or mode == "same")
    local pc0 = safe(FindFirstOf, "SQPlayerController")
    local pp0 = pc0 and safe(function() return pc0.Pawn end)
    if friendly and pc0 then
        local hps = safe(function() return pc0.PlayerState end)
        local hTeam = hps and safe(function() return hps.TeamID end)
        local hRole = hps and safe(function() return hps.CurrentRole end)
        log("槽位%d 友军模式：玩家TeamID=%s", idx, tostring(hTeam))
        botTeam = hTeam
        botRole = hRole
        cls = pp0 and safe(function() return pp0:GetClass() end)
        local cfn = cls and (safe(function() return cls:GetFullName() end) or "") or ""
        if not (cls and isUClass(cls) and type(cfn) == "string" and cfn:find("BP_PS_", 1, true)) then
            -- 玩家在自由视角/观战时不复制，避免生成 CameraMan 类导致崩服
            log("槽位%d 友军：玩家不是士兵（%s），等待", idx, tostring(cfn))
            return nil
        end
    elseif pc0 then
        local hps = safe(function() return pc0.PlayerState end)
        local hTeam = hps and safe(function() return hps.TeamID end)
        local pcn = pp0 and (safe(function() local c = pp0:GetClass(); return c and c:GetFullName() end) or "") or ""
        local playerIsAxis = type(pcn) == "string" and pcn:find("/GER/", 1, true) ~= nil
        log("槽位%d 玩家队伍：TeamID=%s class=%s", idx, tostring(hTeam), tostring(pcn))
        if playerIsAxis then
            cls = resolveClass(cfg.enemy_cls_allies)
            botRole = resolveObject(cfg.enemy_role_allies)
            botTeam = hTeam and (3 - hTeam) or 1
        else
            cls = resolveClass(cfg.enemy_cls_axis)
            botRole = resolveObject(cfg.enemy_role_axis)
            botTeam = hTeam and (3 - hTeam) or 2
        end
    end
    if not cls and pp0 then
        local c0 = safe(function() return pp0:GetClass() end)
        -- tostring(类) 只有类型+指针，必须用 GetFullName 才能看到 BP_PS_ 前缀
        local cn = c0 and (safe(function() return c0:GetFullName() end) or "")
        if c0 and isUClass(c0) and type(cn) == "string" and cn:find("BP_PS_", 1, true) then cls = c0 end
    end
    if not cls then cls = resolveClass(cfg.cls) end
    if not cls then log("槽位%d：类不可用 %s", idx, cfg.cls) return nil end
    log("槽位%d 阵营选择：faction=%s botTeam=%s role=%s", idx, tostring(cfg.faction), tostring(botTeam), tostring(botRole))
    log("槽位%d 类：bot=%s | player=%s | playerPawn=%s", idx,
        tostring(safe(function() return cls:GetFullName() end)),
        tostring(pp0 and safe(function() local c=pp0:GetClass(); return c and c:GetFullName() end)),
        tostring(pp0))
    -- 统一取玩家快照（refreshPlayers 维护；拿不到再刷新一次）
    local pl = players[1]
    if not pl then
        local ps = refreshPlayers()
        pl = ps[1]
    end

    -- 锚点：面板点位 > 玩家位置 > 地图出生点
    local ax, ay, az, src
    local fx, fy = tonumber(cfg.spawn_x), tonumber(cfg.spawn_y)
    local fixedValid = (cfg.spawn_fixed == 1 and fx and fy and (math.abs(fx) > 1 or math.abs(fy) > 1))
    if fixedValid then
        ax, ay, az = fx, fy, cfg.spawn_z or 0
        src = "面板点位"
    elseif cfg.spawn_near_player == 1 and pl then
        ax, ay, az = pl.x, pl.y, pl.z
        src = "玩家位置"
    else
        local pts = findSpawnPoints()
        if #pts == 0 then log("槽位%d：地图无出生点", idx) return nil end
        local sp = pts[math.random(#pts)]
        ax, ay, az = sp.x, sp.y, sp.z
        src = "地图出生点"
    end

    local x, y, shape = computeSpawnPos(cfg, idx, ax, ay, src, pl)
    local gz, zsrc = groundZ(x, y), "地面"
    if not gz and pl then gz, zsrc = pl.z, "玩家Z" end
    if not gz then gz, zsrc = az, "锚点Z" end
    local z = (gz or 0) + 40
    log("槽位%d 生成：源=%s 分布=%s 锚=%.0f,%.0f 玩家=%s → %.0f,%.0f,%.0f z源=%s",
        idx, src, shape, ax, ay, pl and string.format("%.0f,%.0f", pl.x, pl.y) or "无", x, y, z, zsrc)
    local pawn, err = spawnActor(cls, x, y, z, math.random() * 360)
    if not pawn then log("槽位%d：Pawn 生成失败（%s）", idx, tostring(err)) return nil end

    -- 落地/进入 Walking：避免在 Falling 状态写移动输入
    safe(function()
        local cm = pawn.CharacterMovement
        if cm then
            pcall(function() cm:SetMovementMode(1, 0) end)
            cm.MaxAcceleration = 4096
        end
    end)

    local ctrl
    for _, cp in ipairs({ cfg.ctrl_cls, "/Script/Squad.SQAIController", "/Script/AIModule.AIController" }) do
        local ccls = resolveClass(cp)
        if ccls then
            local c = spawnActor(ccls, x, y, z, 0)
            if c then ctrl = c break end
        end
    end
    if ctrl then
        safe(function() ctrl.bWantsPlayerState = true end)
        local ok, perr = pcall(function() ctrl:Possess(pawn) end)
        if not ok then log("槽位%d：Possess 失败（%s）", idx, tostring(perr)) end
    else
        log("槽位%d：控制器生成失败，降级为站位", idx)
    end

    local rec = {
        idx = idx, pawn = pawn, ctrl = ctrl,
        origin = { x = x, y = y, z = z },
        state = "spawning", spawnAt = now() + 1.0, spawnZ = z, equipped = false,
        attackAt = now() + 1.0,
        botTeam = botTeam, botRole = botRole, friendly = friendly,
        lastX = x, lastY = y, px = x, py = y, pz = z,
        stuck = 0, jumpCd = 0, fireUntil = 0, fireCd = 0, deadAt = 0, moveCd = 0,
    }
    relocate(rec, cfg)
    return rec
end

local function despawnBot(rec)
    -- 已死亡的 Pawn 可能处于 pending kill：再 Destroy 会触发原生崩溃，跳过让它随引擎回收
    local p = rec.pawn
    if p and isValid(p) then
        local hp = safe(function() return p.Health end)
        if not (type(hp) == "number" and hp <= 0.5) then
            safe(function() p:K2_DestroyActor() end)
        end
    end
    local c = rec.ctrl
    if c and isValid(c) then
        local cp = safe(function() return c.Pawn end)
        if (not cp) or (cp and isValid(cp) and p == cp) then
            safe(function() c:K2_DestroyActor() end)
        end
    end
end

local function refreshPlayers()
    local out = {}
    local pcs = safe(FindAllOf, "SQPlayerController")
    if type(pcs) == "table" then
        for _, pc in ipairs(pcs) do
            if isValid(pc) then
                local p = safe(function() return pc.Pawn end)
                if alivePawn(p) then
                    local loc = safe(function() return p:K2_GetActorLocation() end)
                    if loc then
                        local psp = safe(function() return pc.PlayerState end)
                        local tm = psp and safe(function() return psp.TeamID end)
                        local rot = safe(function() return p:K2_GetActorRotation() end)
                        out[#out + 1] = { pawn = p, x = loc.X, y = loc.Y, z = loc.Z, team = tm, yaw = rot and rot.Yaw or 0 }
                    end
                end
            end
        end
    end
    return out
end

local function nearest(rec, maxRange)
    local me = getPos(rec)
    if not me then return nil end
    local best, bd = nil, maxRange
    for _, t in ipairs(players) do
        if not (rec.botTeam and t.team == rec.botTeam) then
            local d = d2(me.X, me.Y, t.x, t.y)
            if d < bd then best, bd = t, d end
        end
    end
    -- 其他 bot 也可以成为目标（友军打敌军 bot，反之亦然）
    for _, r in pairs(BOTS) do
        if r ~= rec and r.state ~= "dead" and r.lastX and r.botTeam and rec.botTeam and r.botTeam ~= rec.botTeam then
            local d = d2(me.X, me.Y, r.lastX, r.lastY)
            if d < bd then best, bd = { pawn = r.pawn, x = r.lastX, y = r.lastY, z = r.origin and r.origin.z or 0, team = r.botTeam }, d end
        end
    end
    return best, bd
end

local function doMove(rec, tx, ty, tz)
    if not (rec.ctrl and isValid(rec.ctrl)) then return end
    local t = now()
    local far = (not rec.dest) or (math.abs(rec.dest.x - tx) + math.abs(rec.dest.y - ty) > 400)
    if (not far) and t < rec.moveCd then return end      -- 节流：否则路径请求互相 abort
    rec.moveCd, rec.dest = t + 0.6, { x = tx, y = ty, z = tz }
    safe(function()
        rec.ctrl:MoveToLocation({ X = tx, Y = ty, Z = tz },
            120.0, true, false, false, false, nil, true)   -- 🔴 第4参 false = direct
    end)
end

local getWeapon

-- 装备：PlayerState:SetCurrentRole（探针确认属主）→ Pawn:SpawnInventory
local function equipBot(rec, cfg)
    if rec.equipped then return end
    rec.equipped = true
    if cfg.role_mode ~= "player" then
        log("槽位%d 装备：role_mode=%s，跳过", rec.idx, tostring(cfg.role_mode))
        return
    end
    local p, c = rec.pawn, rec.ctrl
    local ps = safe(function() return p.PlayerState end) or safe(function() return c and c.PlayerState end)
    if not ps then
        log("槽位%d 装备：bot 无 PlayerState", rec.idx)
        return
    end
    local pc = safe(FindFirstOf, "SQPlayerController")
    local humanPs = pc and safe(function() return pc.PlayerState end)
    local role = rec.botRole or (humanPs and safe(function() return humanPs.CurrentRole end))
    if not role then
        log("槽位%d 装备：拿不到玩家 CurrentRole", rec.idx)
        return
    end

    log("槽位%d 装备：role=%s", rec.idx, tostring(safe(function() return role:GetFullName() end)))
    local ok1, e1 = pcall(function() ps:SetCurrentRole(role) end)
    log("槽位%d 装备：SetCurrentRole=%s (%s)", rec.idx, tostring(ok1), tostring(e1))
    -- 头文件：void SpawnInventory(ESQSpawnInventoryReason Reason)，SpawningIn = 0
    local ok2, e2 = pcall(function() p:SpawnInventory(0) end)
    log("槽位%d 装备：SpawnInventory=%s (%s)", rec.idx, tostring(ok2), tostring(e2))
    if rec.botTeam and (cfg.set_team or 0) == 1 then
        local okT, eT = pcall(function() ps.TeamID = rec.botTeam end)
        log("槽位%d 阵营：TeamID=%s set=%s (%s)", rec.idx, tostring(rec.botTeam), tostring(okT), tostring(eT))
    end
    -- 外观：复制玩家 PlayerStateData（头盔/制服等自定义）
    if rec.friendly or not rec.botTeam then
    local okA, eA = pcall(function() ps.PlayerStateData = humanPs.PlayerStateData end)
    log("槽位%d 外观：PlayerStateData=%s (%s)", rec.idx, tostring(okA), tostring(eA))
    local okR, eR = pcall(function() ps.DeployRole = humanPs.DeployRole end)
    log("槽位%d 外观：DeployRole=%s (%s)", rec.idx, tostring(okR), tostring(eR))
    -- 关键：SoldierSkinIndex 是 ASQSoldier 上的皮肤索引（OnRep 会刷新网格）
    local pp = safe(function() return pc.Pawn end)
    if pp then
        local okS, eS = pcall(function() p.SoldierSkinIndex = pp.SoldierSkinIndex end)
        local okU, eU = pcall(function() p:BlueprintUpdateSkin() end)
        log("槽位%d 外观：SoldierSkinIndex=%s (%s) UpdateSkin=%s (%s)", rec.idx,
            tostring(okS), tostring(eS), tostring(okU), tostring(eU))
    end
    end
    if not getWeapon(rec) then
        local ok3, e3 = pcall(function() p:SpawnInventory(1) end)
        log("槽位%d 装备：SpawnInventory(1) 兜底=%s (%s)", rec.idx, tostring(ok3), tostring(e3))
    end
    log("槽位%d 装备后武器：%s", rec.idx, tostring(getWeapon(rec)))
end
-- 直驱移动：无导航网格时 MoveToLocation 不会产生位移，改为每 tick 写移动输入
-- 从高空向下打射线找地面 Z（面板点选只有 x/y）
function groundZ(x, y)
    if not KSL then KSL = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary") end
    if not KSL then return nil end
    local hit = {}
    local ok = pcall(function()
        KSL:LineTraceSingle(nil, { X = x, Y = y, Z = 20000 }, { X = x, Y = y, Z = -20000 }, 0, false, {}, 0, hit, true,
            { R = 0, G = 0, B = 0, A = 0 }, { R = 0, G = 0, B = 0, A = 0 }, 0.0)
    end)
    if not ok or not hit or hit.bBlockingHit ~= true then return nil end
    local loc = hit.Location
    if loc and type(loc.Z) == "number" then return loc.Z end
    return nil
end


-- 障碍检测：从 bot 朝方向探 260cm，有阻挡返回 true
local KSL = nil
local function traceBlocked(rec, dx, dy)
    if not KSL then KSL = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary") end
    if not KSL then return false end
    local me = getPos(rec)
    local startp = { X = me.X, Y = me.Y, Z = me.Z + 60 }
    local endp   = { X = me.X + dx * 260, Y = me.Y + dy * 260, Z = me.Z + 60 }
    local hit = {}
    local ok = pcall(function()
        KSL:LineTraceSingle(rec.pawn, startp, endp, 0, false, { rec.pawn }, 0, hit, true,
            { R = 0, G = 0, B = 0, A = 0 }, { R = 0, G = 0, B = 0, A = 0 }, 0.0)
    end)
    if not ok then return false end
    return hit.bBlockingHit == true
end

local function driveTo(rec, tx, ty, cfg)
    if not (rec.pawn and isValid(rec.pawn)) then return end

    local me = getPos(rec)
    local dx, dy = tx - me.X, ty - me.Y
    local d = math.sqrt(dx * dx + dy * dy)
    if d < 1.0 then return end
    local dir = { X = dx / d, Y = dy / d, Z = 0 }
    if rec.slideDir and rec.slideAt and now() < rec.slideAt then
        local bx, by = dir.X * 0.25 + rec.slideDir.X * 0.75, dir.Y * 0.25 + rec.slideDir.Y * 0.75
        local bl = math.sqrt(bx * bx + by * by)
        if bl > 0.01 then dir.X, dir.Y = bx / bl, by / bl end
    end
    -- 卡住检测：位移明显小于预期时，侧向绕行 1 秒（不依赖射线，更可靠）
    if rec.prevX then
        local moved = math.abs(me.X - rec.prevX) + math.abs(me.Y - rec.prevY)
        local dtM = os.clock() - (rec.prevClock or os.clock())
        if dtM > 0.001 and moved < (cfg.sprint or 500) * dtM * 0.25 then
            rec.stuckScore = (rec.stuckScore or 0) + 1
        else
            rec.stuckScore = 0
        end
        if (rec.stuckScore or 0) >= 5 then
            rec.stuckScore = -4
            rec.detourUntil = now() + 1.0
            rec.detourSign = (math.random(2) == 1) and 1 or -1
            if (rec.detourLogAt or 0) <= now() then
                rec.detourLogAt = now() + 5.0
                log("槽位%d 绕行：卡住，向%s侧 1 秒", rec.idx, rec.detourSign > 0 and "右" or "左")
            end
        end
    end
    rec.prevX, rec.prevY, rec.prevClock = me.X, me.Y, os.clock()
    if rec.detourUntil and now() < rec.detourUntil then
        local s = rec.detourSign or 1
        dir.X, dir.Y = -dir.Y * s, dir.X * s
    end
    if cfg and cfg.avoid == 1 then
        local angles = { 0, 25, -25, 50, -50, 75, -75, 100, -100 }
        for _, a in ipairs(angles) do
            local rad = math.rad(a)
            local ca, sa = math.cos(rad), math.sin(rad)
            local ndx, ndy = dir.X * ca - dir.Y * sa, dir.X * sa + dir.Y * ca
            if not traceBlocked(rec, ndx, ndy) then
                if a ~= 0 and (rec.avoidLogAt or 0) <= now() then
                    rec.avoidLogAt = now() + 5.0
                    log("槽位%d 绕行：偏转 %d 度", rec.idx, a)
                end
                dir.X, dir.Y = ndx, ndy
                break
            end
        end
    end
    if cfg and cfg.move_mode == "input" then
        -- 走 MovementComponent 的原生输入：客户端平滑、动画自然
        local sp = cfg.sprint or 500
        local okI, errI = pcall(function()
            local cm = rec.pawn.CharacterMovement
            if not cm then return end
            cm.MaxWalkSpeed = sp
            cm.BrakingDecelerationWalking = 0
            cm:AddInputVector({ X = dir.X * sp, Y = dir.Y * sp, Z = 0 }, true)
        end)
        if (rec.inLogAt or 0) <= now() then
            rec.inLogAt = now() + 10.0
            log("槽位%d 输入驱动：ok=%s err=%s", rec.idx, tostring(okI), tostring(errI))
        end
    elseif cfg and cfg.move_mode == "velocity" then
        -- 逐轴写速度：让 MovementComponent 驱动位移，动画系统能看到真实 Velocity
        local okV, errV = pcall(function()
            local cm = rec.pawn.CharacterMovement
            local sp = cfg.sprint or 600
            cm.Velocity.X = dir.X * sp
            cm.Velocity.Y = dir.Y * sp
        end)
        if (rec.velLogAt or 0) <= now() then
            rec.velLogAt = now() + 10.0
            log("槽位%d 速度写入：ok=%s err=%s", rec.idx, tostring(okV), tostring(errV))
        end
    elseif cfg and cfg.move_mode == "teleport" then
        -- 兜底：按 tick 步进做扫掠位移（20Hz × 30cm = 600cm/s），不依赖 MovementComponent
        -- 用真实时钟算 dt：tick 实际频率受引擎/队列影响，不能假设 20Hz
        local tc = os.clock()
        local dt = tc - (rec.moveClock or tc)
        if dt < 0.005 or dt > 0.5 then dt = 0.05 end
        rec.moveClock = tc
        local step = (cfg.sprint or 600) * dt
        local nx, ny = me.X + dir.X * step, me.Y + dir.Y * step
        local hit = {}
        local moved = true
        local okM, errM = pcall(function()
            moved = rec.pawn:K2_AddActorWorldOffset({ X = dir.X * step, Y = dir.Y * step, Z = 0 }, true, hit, true)
            -- teleport 不会自动转身，手动把身体朝向移动方向
            local yaw = math.deg(math.atan(dir.Y, dir.X))
            pcall(function()
                rec.pawn:K2_SetActorRotation({ Pitch = 0, Yaw = yaw, Roll = 0 }, true)
            end)
            if rec.ctrl and isValid(rec.ctrl) then
                pcall(function() rec.ctrl:SetControlRotation({ Pitch = 0, Yaw = yaw, Roll = 0 }) end)
            end
            -- 给动画系统一个真实速度，避免“腿不动”
            local cm2 = rec.pawn.CharacterMovement
            if cm2 then
                cm2.Velocity.X = dir.X * (cfg.sprint or 600)
                cm2.Velocity.Y = dir.Y * (cfg.sprint or 600)
            end
        end)
        -- 被挡时沿碰撞法线滑动，避免顶死在墙角/道具上
        if moved == false and hit and hit.Normal then
            local nx, ny = hit.Normal.X, hit.Normal.Y
            local nl = math.sqrt(nx * nx + ny * ny)
            if nl > 0.01 then
                nx, ny = nx / nl, ny / nl
                local dot = dir.X * nx + dir.Y * ny
                local sx, sy = dir.X - nx * dot, dir.Y - ny * dot
                local sl = math.sqrt(sx * sx + sy * sy)
                if sl > 0.01 then
                    rec.slideDir = { X = sx / sl, Y = sy / sl }
                    rec.slideAt = now() + 0.6
                    if (rec.slideLogAt or 0) <= now() then
                        rec.slideLogAt = now() + 5.0
                        log("槽位%d 贴墙滑动：n=(%.2f,%.2f)", rec.idx, nx, ny)
                    end
                end
            end
        elseif moved == true then
            rec.slideDir = nil
            rec.px = me.X + dir.X * step
            rec.py = me.Y + dir.Y * step
            rec.yaw = math.deg(math.atan(dir.Y, dir.X))
            rec.vel = cfg.sprint or 500
            rec.vz = 0
        else
            if rec.slideDir then
                rec.px = me.X + rec.slideDir.X * step * 0.4
                rec.py = me.Y + rec.slideDir.Y * step * 0.4
            end
        end
        if (rec.tpLogAt or 0) <= now() then
            rec.tpLogAt = now() + 10.0
            log("槽位%d 位移：ok=%s err=%s step=%.0f", rec.idx, tostring(okM), tostring(errM), step)
        end
    else
        safe(function() rec.pawn:AddMovementInput(dir, 1.0, false) end)
    end
end

function getWeapon(rec)
    -- 🔴 2026-11-23：两次崩服都是 SQSoldier:GetCurrentWeapon 对 unreachable Pawn 触发 assert。
    -- 这里先确认「已过 settle、仍存活、有控制器、坐标有效」，再碰武器。
    if not (rec.pawn and isValid(rec.pawn)) then return nil end
    if rec.spawnAt and now() < rec.spawnAt then return nil end
    local hp = safe(function() return rec.pawn.Health end)
    if type(hp) == "number" and hp <= 0.5 then return nil end
    local ctrl = safe(function() return rec.pawn.Controller end)
    if not ctrl then return nil end
    local w = safe(function() return rec.pawn:GetCurrentWeapon() end)
    if w and isValid(w) then return w end
    return nil
end

local setFiringState

local function stopFire(rec)
    if setFiringState then setFiringState(rec, false) end
    if rec.pawn and isValid(rec.pawn) then
        local okP = pcall(function() rec.pawn:EndFireWeapon() end)
        if okP then return end
    end
    local w = getWeapon(rec)
    if w then safe(function() w:ServerStopFire() end) end
end

-- 开火入口：优先士兵侧 BeginFireWeapon，退回武器 ServerStartFire；结果只记录一次
-- 服务端-only 枪声：通过真人 PlayerController 的 Client RPC 让客户端本地播放
-- 注意：Client RPC 传资产指针有崩服风险，先分步打日志定位
local function broadcastFireSound(rec, mode)
    local w = getWeapon(rec)
    if not w then return 0, 0, "no weapon" end
    local snd = safe(function() return w.FireSound3P end)
    if not snd then return 0, 0, "no FireSound3P" end
    local loc = getPos(rec)
    log("槽位%d 播音A：准备 mode=%s snd=%s", rec.idx, tostring(mode), tostring(snd))
    local okN, failN, lastErr = 0, 0, nil
    local pcs = safe(FindAllOf, "SQPlayerController")
    if type(pcs) ~= "table" then return 0, 0, "no PC list" end
    for _, pc in ipairs(pcs) do
        if isValid(pc) then
            local pp = safe(function() return pc.Pawn end)
            if pp and isValid(pp) then
                log("槽位%d 播音B：发送到 %s", rec.idx, tostring(pc))
                local ok, err
                if mode == 1 then
                    ok, err = pcall(function() pc:ClientPlaySound(snd, 1.0, 1.0) end)
                else
                    ok, err = pcall(function() pc:ClientPlaySoundAtLocation(snd, loc, 1.0, 1.0) end)
                end
                log("槽位%d 播音C：ok=%s err=%s", rec.idx, tostring(ok), tostring(err))
                if ok then okN = okN + 1 else failN = failN + 1; lastErr = err end
            end
        end
    end
    return okN, failN, lastErr
end
-- 头文件：void MulticastFireProjectile(const FVector& OriginZeroBased, const FVector_NetQuantizeNormal& ShootDir)
function setFiringState(rec, on)
    local w = getWeapon(rec)
    if not w then return "no weapon" end
    local ok, err = pcall(function() w.bFiring = on end)
    return ok and "ok" or tostring(err)
end

local function multicastFire(rec, target, miss)
    local w = getWeapon(rec)
    if not w then return "no weapon" end
    local me = getPos(rec)
    if not target then return "no loc" end
    local tx, ty, tz = target.x, target.y, target.z or 0
    local dx, dy, dz = tx - me.X, ty - me.Y, (tz + 100) - (me.Z + 60)
    local d = math.sqrt(dx * dx + dy * dy + dz * dz)
    if d < 1 then return "too close" end
    local origin = { X = me.X, Y = me.Y, Z = me.Z + 60 }
    local dir = { X = dx / d, Y = dy / d, Z = dz / d }
    if miss then
        -- 打偏：水平随机偏 1~3 度、垂直 ±0.5 度，让曳光从身边飞过
        local ang = (math.random() - 0.5) * 0.10
        local ca, sa = math.cos(ang), math.sin(ang)
        dir.X, dir.Y = dir.X * ca - dir.Y * sa, dir.X * sa + dir.Y * ca
        dir.Z = dir.Z + (math.random() - 0.5) * 0.02
    end
    local ok, err = pcall(function() w:MulticastFireProjectile(origin, dir) end)
    return ok and "ok" or tostring(err)
end

local function tryFire(rec)
    if not (rec.pawn and isValid(rec.pawn)) then return 'no pawn' end
    local p = rec.pawn
    local w = getWeapon(rec)
    local out = {}
    if w then
        local ok, e = pcall(function() w:ServerStartFire() end)
        out[#out + 1] = "weapon:" .. tostring(w) .. " ServerStartFire=" .. (ok and "ok" or tostring(e))
    else
        out[#out + 1] = "no weapon"
    end
    local ok2, e2 = pcall(function() p:BeginFireWeapon() end)
    out[#out + 1] = "BeginFireWeapon=" .. (ok2 and "ok" or tostring(e2))
    if w then
        local ok3, e3 = pcall(function() w:StartFire() end)
        out[#out + 1] = "StartFire=" .. (ok3 and "ok" or tostring(e3))
    end
    return table.concat(out, "; ")
end
local function tickOne(rec, cfg, t)
    local dying = rec.pawn and safe(function() return rec.pawn.bIsDying end) == true
    if dying or not isAlive(rec) then
        if rec.state ~= "dead" then
            rec.state, rec.deadAt = "dead", t
            stopFire(rec)
            log("槽位%d 阵亡：丢弃记录，等待新生成", rec.idx)
            -- 不再对已死亡对象做 UnPossess/Destroy（会触发原生崩溃），全部交给引擎回收
            BOTS[rec.idx] = nil
            if cfg.respawn_mode ~= "single" then
                retryAt[rec.idx] = t + (cfg.respawn or 3.0)
            end
        end
        return
    end

    syncPos(rec)

    if rec.spawnAt and t < rec.spawnAt then
        rec.state = "spawning"
        return
    end
    if rec.state == "spawning" then
        rec.state = "patrol"
        local mp = getPos(rec)
        if mp then rec.lastX, rec.lastY = mp.X, mp.Y end
        local okE, errE = pcall(equipBot, rec, cfg)
        if not okE then log("槽位%d 装备异常：%s", rec.idx, tostring(errE)) end
    end


    if rec.fireUntil > 0 and t > rec.fireUntil then stopFire(rec) rec.fireUntil = 0 end

    local target, dist = nearest(rec, cfg.engage_range)
    if not target then
        rec.lockTarget, rec.shotCount = nil, 0
    elseif rec.lockTarget ~= target.pawn then
        rec.lockTarget, rec.shotCount = target.pawn, 0
    end

    -- 只要索敌到目标（含远距离追击），就持续对准，别等进射程
    if target and target.pawn and cfg.focus_aim == 1 and rec.ctrl and isValid(rec.ctrl) then
        local tdying = safe(function() return target.pawn.bIsDying end) == true
        if alivePawn(target.pawn) and not tdying then
            local okF, errF = pcall(function() rec.ctrl:K2_SetFocus(target.pawn) end)
            if not okF and (rec.focusLogAt or 0) <= t then
                rec.focusLogAt = t + 5.0
                log("槽位%d SetFocus 失败：%s", rec.idx, tostring(errF))
            end
        end
    end
    if target and dist and dist <= cfg.fire_range then
        local me3 = getPos(rec)
        if not alivePawn(target.pawn) then return end
        local los, losErr = true, nil
        if cfg.los_check == 1 then
            los, losErr = safe(function()
                return rec.ctrl:LineOfSightTo(target.pawn, { X = me3.X, Y = me3.Y, Z = me3.Z + 60 }, false)
            end)
        end
        if (rec.losLogAt or 0) <= t then
            rec.losLogAt = t + 5.0
            log("槽位%d 交战判定：dist=%.0f los=%s err=%s", rec.idx, dist, tostring(los), tostring(losErr))
        end
        -- LineOfSightTo 在本作返回 nil（不可用）时，退回距离判定：
        --   近于 stop_range 视为可交战，远于 stop_range 继续接近
        if los == false or (los == nil and dist > (cfg.stop_range or 1500)) then
            rec.state = "chase"
            setSpeed(rec, cfg, true)
            if cfg.move_mode ~= "path" then driveTo(rec, target.x, target.y, cfg) else doMove(rec, target.x, target.y, target.z) end
            return
        end
        rec.state = "engage"
        syncPos(rec)

    if rec.spawnAt and t < rec.spawnAt then return end

        if dist > (cfg.stop_range or 1500) then
            setSpeed(rec, cfg, true)
            if cfg.move_mode ~= "path" then driveTo(rec, target.x, target.y, cfg) else doMove(rec, target.x, target.y, target.z) end
        else
            -- 完全静止：停路径 + 清零速度（否则 teleport 写入的速度会让它继续滑/腿还在跑）
            if rec.ctrl and isValid(rec.ctrl) then safe(function() rec.ctrl:StopMovement() end) end
            safe(function()
                local cm = rec.pawn.CharacterMovement
                if cm then
                    cm.Velocity.X = 0
                    cm.Velocity.Y = 0
                end
            end)
            rec.dest = nil
            setSpeed(rec, cfg, false)
        end
        if rec.attackAt and t < rec.attackAt then return end
        local stopped = dist <= (cfg.stop_range or 1500)
        if stopped then
            if not rec.stoppedAt then rec.stoppedAt = t end
        else
            rec.stoppedAt = nil
        end
        -- 目标是否在移动 + 移动目标瞄准时间
        local tgt = target.pawn
        local tpos = target and { X = target.x, Y = target.y, Z = target.z } or nil
        local moving = false
        if tpos then
            if rec.lastTgtX and (math.abs(tpos.X - rec.lastTgtX) + math.abs(tpos.Y - rec.lastTgtY) > 8) then
                moving = true
            end
            rec.lastTgtX, rec.lastTgtY = tpos.X, tpos.Y
        end
        if rec.aimTarget ~= tgt then
            rec.aimTarget, rec.aimStart = tgt, t
        end
        -- 交战时始终把身体转向目标（无论停走）；focus_aim=1 时交给 SetFocus，避免快照坐标把手动朝向带偏
        if tpos and cfg.focus_aim ~= 1 then
            local meA = getPos(rec)
            if meA then
                local yawA = math.deg(math.atan(tpos.Y - meA.Y, tpos.X - meA.X))
                rec.yaw = yawA
                safe(function() rec.pawn:K2_SetActorRotation({ Pitch = 0, Yaw = yawA, Roll = 0 }, true) end)
                if rec.ctrl and isValid(rec.ctrl) then
                    local hd = math.sqrt((tpos.X - meA.X) ^ 2 + (tpos.Y - meA.Y) ^ 2)
                    local dz = (tpos.Z or meA.Z) - meA.Z
                    local pitchA = math.deg(math.atan(dz, hd > 1 and hd or 1))
                    local okC, errC = pcall(function() rec.ctrl:SetControlRotation({ Pitch = pitchA, Yaw = yawA, Roll = 0 }) end)
                    if not okC and (rec.ctrlLogAt or 0) <= t then
                        rec.ctrlLogAt = t + 5.0
                        log("槽位%d 控制旋转失败：%s", rec.idx, tostring(errC))
                    end
                end
            end
        end
        -- 可见比例：用姿态近似（站=1.0 / 蹲=0.65 / 卧=0.40）
        local prone = safe(function() return tgt.bIsProne end) == true
        local crouch = safe(function() return tgt.bIsCrouched end) == true
        local expo = prone and (cfg.exposure_prone or 0.4) or (crouch and (cfg.exposure_crouch or 0.65) or 1.0)
        local aimNeed = (moving and (cfg.aim_time_moving or 0.5) or 0) + (expo < 1.0 and 0.15 or 0)
        local aimReady = (not moving) or (rec.aimStart and (t - rec.aimStart) >= aimNeed)
        local readyToFire = rec.stoppedAt and (t - rec.stoppedAt) >= (cfg.stop_fire_delay or 0.3) and aimReady
        if readyToFire and t >= rec.fireCd then
            if (rec.fireLogAt or 0) <= t then
                rec.fireLogAt = t + 5.0
                log("槽位%d 开火尝试：%s", rec.idx, tryFire(rec))
            else
                tryFire(rec)
            end
            if (cfg.effects or 0) > 0 then
                local okN, failN, errS = broadcastFireSound(rec, cfg.effects)
                if (rec.sndLogAt or 0) <= t then
                    rec.sndLogAt = t + 5.0
                    log("槽位%d 播音：ok=%d fail=%d err=%s", rec.idx, okN, failN, tostring(errS))
                end
            end
            local baseHc = moving and (cfg.hit_chance_moving or 70) or (cfg.hit_chance or 80)
            local stack = (rec.shotCount or 0) * (cfg.hit_chance_stack or 10)
            local hc = baseHc * (0.55 + 0.45 * expo) + stack
            if hc > (cfg.hit_chance_max or 95) then hc = cfg.hit_chance_max or 95 end
            local hit = math.random(100) <= hc
            rec.shotCount = (rec.shotCount or 0) + 1
            if cfg.effects_multicast == 1 then
                local mcRes = multicastFire(rec, target, not hit)
                local stRes = setFiringState(rec, true)
                if (rec.mcLogAt or 0) <= t then
                    rec.mcLogAt = t + 5.0
                    log("槽位%d 广播开火：%s | bFiring：%s", rec.idx, mcRes, stRes)
                end
            end
            local okD, errD
            if not hit then
                okD, errD = true, "miss"
            elseif cfg.damage_delay == 1 then
                local mv = safe(function() return w.MuzzleVelocity end) or 70000
                if type(mv) ~= "number" or mv < 1000 then mv = 70000 end
                local fly = dist / mv
                if fly < 0.01 then fly = 0.01 end
                rec.pendingHit = { at = t + fly, pawn = target.pawn, ctrl = rec.ctrl, causer = rec.pawn }
                okD, errD = true, string.format("scheduled %.3fs", fly)
            else
                okD, errD = applyDamage(rec, cfg, target)
            end
            if (rec.dmgLogAt or 0) <= t then
                rec.dmgLogAt = t + 5.0
                log("槽位%d 伤害尝试：ok=%s (%s)", rec.idx, tostring(okD), tostring(errD))
            end
            rec.fireUntil = t + cfg.burst
            rec.fireCd = t + cfg.burst + cfg.fire_gap
        end
        return
    end
    if target and dist then
        rec.state = "chase"
        setSpeed(rec, cfg, true)
        if (rec.chaseLogAt or 0) <= t then
            rec.chaseLogAt = t + 5.0
            log("槽位%d 追踪：dist=%.0f", rec.idx, dist)
        end
        if cfg.move_mode ~= "path" then driveTo(rec, target.x, target.y, cfg) else doMove(rec, target.x, target.y, target.z) end
    else
        rec.state = "patrol"
        setSpeed(rec, cfg, true)
        if cfg.move_mode ~= "path" then driveTo(rec, rec.wp.x, rec.wp.y, cfg) else doMove(rec, rec.wp.x, rec.wp.y, rec.origin.z) end
        local me = getPos(rec)
        if d2(me.X, me.Y, rec.wp.x, rec.wp.y) < 200 then
            relocate(rec, cfg)
            if math.random() < 0.15 then safe(function() rec.pawn:Jump() end) end
        end
    end

    local me = getPos(rec)
    if me then
        local moved = d2(me.X, me.Y, rec.lastX, rec.lastY)
        rec.lastX, rec.lastY = me.X, me.Y
        if rec.state ~= "engage" and moved < 20 then rec.stuck = rec.stuck + 1 else rec.stuck = 0 end


        if rec.stuck >= 4 then
            local base = math.rad(rec.yaw or 0)
            local a = base + (math.random() * math.pi - math.pi / 2)
            rec.wp = { x = rec.origin.x + math.cos(a) * cfg.radius * 0.5,
                       y = rec.origin.y + math.sin(a) * cfg.radius * 0.5 }
            rec.stuck, rec.lastX, rec.lastY = 0, me.X, me.Y
        end
    end

    -- 弹跳问题：不再主动 Jump，卡住靠重选路点解决
end

-- ═══════════════════════════════════════════════════════ 状态落盘

local function writeState(cfg)
    local alive = 0
    for _, r in pairs(BOTS) do if r.state ~= "dead" then alive = alive + 1 end end
    local L = {
        "# S44Bot v" .. VERSION .. " · " .. os.date("%Y-%m-%d %H:%M:%S"),
        "enabled=" .. cfg.enabled .. " tick=" .. tickNo,
        "count_cfg=" .. cfg.count .. " count_alive=" .. alive,
        "players=" .. #players,
    }
    for i = 1, cfg.count do
        local r = BOTS[i]
        if r then
            local pos = getPos(r)
            local vel, hasPawn = r.vel or 0, false
            hasPawn = safe(function() return r.ctrl ~= nil and r.ctrl.Pawn ~= nil end) and true or false
            L[#L + 1] = string.format("bot%d state=%s hp=%s x=%.0f y=%.0f z=%.0f ctrl=%s vel=%.0f yaw=%s hasPawn=%s mm=%s mws=%s vz=%.0f spawnZ=%.0f",
                i, tostring(r.state),
                tostring(safe(function() return r.pawn.Health end) or "?"),
                pos and pos.X or 0, pos and pos.Y or 0, pos and pos.Z or 0,
                tostring(r.ctrl ~= nil), vel, tostring(math.floor(r.yaw or 0)), tostring(hasPawn),
                tostring(safe(function() return r.pawn.CharacterMovement.MovementMode end) or "?"),
                tostring(safe(function() return r.pawn.CharacterMovement.MaxWalkSpeed end) or "?"),
                (r.vz or 0),
                r.spawnZ or 0)
        else
            L[#L + 1] = "bot" .. i .. " state=absent"
        end
    end
    writeFile(STATE_F, table.concat(L, "\n") .. "\n")
end

-- ═══════════════════════════════════════════════════════ 主循环

local function clearAll(reason)
    singleDone, singleAllow = true, 0
    if next(BOTS) then
        for _, r in pairs(BOTS) do despawnBot(r) end
        BOTS = {}
        log("清场（%s）", reason or "?")
    end
end

-- ═══════════════════════════════════════════════════════ 载具假人（静态乘员）

local function findVehicleByName(name)
    local needle = tostring(name or "")
    for _, base in ipairs({ "PSVFWheeledVehicleBase", "SQVehicle" }) do
        local arr = safe(FindAllOf, base)
        if type(arr) == "table" then
            for _, v in ipairs(arr) do
                if isValid(v) then
                    local fn = safe(function() return v:GetFullName() end)
                    if type(fn) == "string" and (fn == needle or fn:find(needle, 1, true)) then
                        return v
                    end
                end
            end
        end
    end
    return nil
end

local function seatComponentsFor(veh)
    local out = {}
    if p then
        for _, pn in ipairs({ "SeatComponents", "Seats", "MySeatPawn" }) do
            local arr2 = safe(function() return p[pn] end)
            L[#L + 1] = "array " .. pn .. " type=" .. type(arr2) .. " tostring=" .. tostring(arr2)
            if arr2 then
                pcall(function()
                    local n2 = #arr2
                    L[#L + 1] = "  len=" .. tostring(n2)
                    for i = 1, math.min(n2, 8) do
                        local c = arr2[i]
                        local cn2 = c and safe(function() return c:GetFullName() end)
                        L[#L + 1] = "  [" .. i .. "] " .. tostring(cn2)
                    end
                end)
            end
        end
    end    for _, cn in ipairs({ "SQVehicleSeatComponent", "PSVehicleSeatComponent" }) do
        local arr = safe(FindAllOf, cn)
        if type(arr) == "table" then
            for _, c in ipairs(arr) do
                if isValid(c) then
                    local owner = safe(function() return c.Owner end) or safe(function() return c:GetOwner() end)
                    if owner == veh then out[#out + 1] = c end
                end
            end
        end
    end
    return out
end

local function compLoc(c)
    local l = safe(function() return c:K2_GetComponentLocation() end)
    if l then return l end
    return safe(function() return c:GetComponentLocation() end)
end

local function compRot(c)
    local r = safe(function() return c:K2_GetComponentRotation() end)
    if r then return r end
    return safe(function() return c:GetComponentRotation() end)
end

-- 极简乘员：生成士兵 → 冻结 → 附着座位；不跑 AI、不做动画、死亡不清理
local function findSeatComponents(veh)
    local out = {}
    local vn = veh and safe(function() return veh:GetFullName() end) or ""
    local arr = safe(FindAllOf, "SQVehicleSeatComponent")
    if type(arr) ~= "table" then return out end
    for _, c in ipairs(arr) do
        if isValid(c) then
            local owner = safe(function() return c.Owner end) or safe(function() return c:GetOwner() end)
            local on = owner and safe(function() return owner:GetFullName() end) or ""
            if type(vn) == "string" and vn ~= "" and on == vn then
                local loc = safe(function() return c:K2_GetComponentLocation() end)
                if loc then out[#out + 1] = { comp = c, x = loc.X, y = loc.Y, z = loc.Z } end
            end
        end
    end
    return out
end

local function processCrew(cfg)
    if not crewRequest then return end
    local req = crewRequest
    crewRequest = nil
    if not ensureSpawnApi() then log("乘员：GameplayStatics 不可用") return end
    local veh = findVehicleByName(req.vehicle)
    local seats = veh and findSeatComponents(veh) or {}
    local base = veh and safe(function() return veh:K2_GetActorLocation() end) or nil
    if not veh and not (req.x and req.y) then log("乘员：找不到载具 %s", tostring(req.vehicle)) return end
    local cls = (req.factions == "friendly") and nil or resolveClass(cfg.enemy_cls_axis)
    if not cls then
        local pc = safe(FindFirstOf, "SQPlayerController")
        local pp = pc and safe(function() return pc.Pawn end)
        cls = pp and safe(function() return pp:GetClass() end)
    end
    if not cls then log("乘员：无可用士兵类") return end
    local n = math.min(req.count or 2, 8)
    if #seats > 0 then n = math.min(n, #seats) end
    local okN = 0
    for i = 1, n do
        local sx, sy, sz, seat
        if seats[i] then
            sx, sy, sz, seat = seats[i].x, seats[i].y, seats[i].z + 40, seats[i].comp
        elseif base then
            sx, sy, sz = base.X + (i - 1) * 70, base.Y, base.Z + 60
        else
            sx, sy, sz = req.x, req.y, (req.z or 0) + 60
        end
        local p, perr = spawnActor(cls, sx, sy, sz, 0)
        if p then
            local ctrl = nil
            for _, cp in ipairs({ cfg.ctrl_cls, "/Script/Squad.SQAIController", "/Script/AIModule.AIController" }) do
                local ccls = resolveClass(cp)
                if ccls then
                    local c = spawnActor(ccls, sx, sy, sz, 0)
                    if c then ctrl = c break end
                end
            end
            if ctrl then
                safe(function() ctrl.bWantsPlayerState = true end)
                pcall(function() ctrl:Possess(p) end)
            end
            safe(function() p.CharacterMovement:DisableMovement() end)
            safe(function() p:SetActorEnableCollision(true) end)
            if seat then
                local okA, eA = pcall(function() p:K2_AttachToComponent(seat, "", 0, 0, 0, true) end)
                if not okA then log("乘员：附着失败 %s", tostring(eA)) end
            elseif veh then
                pcall(function() p:K2_AttachToActor(veh, "", 0, 0, 0, true) end)
            end
            DUMMIES[#DUMMIES + 1] = { pawn = p }
            okN = okN + 1
            log("乘员：假人%d 位置 %.0f,%.0f,%.0f seat=%s", okN, sx, sy, sz, tostring(seat ~= nil))
        else
            if okN == 0 then log("乘员：生成失败 %s", tostring(perr)) end
        end
    end
    log("乘员：载具=%s 座位=%d 假人=%d/%d", tostring(req.vehicle), #seats, okN, n)
end

local function updateDummies()
    for i = #DUMMIES, 1, -1 do
        local d = DUMMIES[i]
        if not (d.pawn and isValid(d.pawn)) then table.remove(DUMMIES, i) end
    end
end
-- 座位探针：seat_probe.txt 触发，输出到 seat_probe_out.txt
local function seatProbe()
    if not readFile(WORK_DIR .. "seat_probe.txt") then return end
    pcall(function() os.remove(WORK_DIR .. "seat_probe.txt") end)
    local L = { "seat probe " .. os.date("%Y-%m-%d %H:%M:%S") }
    local pc = safe(FindFirstOf, "SQPlayerController")
    local p = pc and safe(function() return pc.Pawn end)
    L[#L + 1] = "playerPawn=" .. tostring(p and safe(function() return p:GetFullName() end))
    if p then
        L[#L + 1] = "playerClass=" .. tostring(safe(function() return p:GetClass():GetFullName() end))
        for _, pn in ipairs({ "MySeatPawn", "SeatComponents", "Seats", "VehicleSeats", "CurrentSeat", "SeatManager" }) do
            local okv, val = pcall(function() return p[pn] end)
            L[#L + 1] = "prop " .. pn .. " ok=" .. tostring(okv) .. " type=" .. type(val) .. " val=" .. tostring(val)
        end
        pcall(function()
            local sc = p.SeatComponents
            if sc then
                L[#L + 1] = "SeatComponents #=" .. tostring(#sc)
                local n = tonumber(#sc) or 0
                for i = 1, math.min(n, 5) do
                    local c = sc[i]
                    L[#L + 1] = "  sc[" .. i .. "]=" .. tostring(c and safe(function() return c:GetFullName() end))
                end
            end
        end)
    end
    local arr = safe(FindAllOf, "SQVehicleSeatComponent")
    L[#L + 1] = "seatCompCount=" .. tostring(type(arr) == "table" and #arr or arr)
    if type(arr) == "table" then
        for i = 1, math.min(#arr, 5) do
            local c = arr[i]
            if isValid(c) then
                local owner = safe(function() return c.Owner end)
                local owner2 = safe(function() return c:GetOwner() end)
                local cfg = safe(function() return c.SeatConfig end)
                local sock = cfg and safe(function() return cfg.SeatAttachSocket end)
                local spcls = cfg and safe(function() return cfg.SeatPawn end)
                local sp = safe(function() return c.SeatPawn end)
                local ss = safe(function() return c.SeatedSoldier end)
                L[#L + 1] = string.format("comp[%d] %s", i, tostring(safe(function() return c:GetFullName() end)))
                L[#L + 1] = "  owner=" .. tostring(owner and safe(function() return owner:GetFullName() end)) ..
                    " getOwner=" .. tostring(owner2 and safe(function() return owner2:GetFullName() end))
                L[#L + 1] = "  socket=" .. tostring(sock) .. " seatPawnCls=" .. tostring(spcls)
                L[#L + 1] = "  seatPawn=" .. tostring(sp and safe(function() return sp:GetFullName() end)) ..
                    " seatedSoldier=" .. tostring(ss and safe(function() return ss:GetFullName() end))
            end
        end
    end
    writeFile(WORK_DIR .. "seat_probe_out.txt", table.concat(L, "\n") .. "\n")
end
local function tick()
    local cfg = loadCfg()
    if cfg.seat_probe == 1 then seatProbe() end
    if cfg.crew_enabled == 1 then processCrew(cfg) end
    updateDummies()
    tickNo = tickNo + 1
    nowS = nowS + TICK_MS / 1000.0

    -- 探针：每次换图后跑一次
    if cfg.probe == 1 and not probeDone then
        probeDone = true
        local ok, err = pcall(runProbe, cfg)
        if not ok then log("探针异常：%s", tostring(err)) end
    end

    if cfg.selftest == 1 and not selftestDone then
        selftestDone = true
        local ok, err = pcall(runSelfTest, cfg)
        if not ok then log("自检异常：%s", tostring(err)) end
    end

    if offSwitch() or cfg.enabled == 0 then
        clearAll(offSwitch() and "off.txt" or "enabled=0")
        if tickNo % STATE_EVERY == 0 then writeState(cfg) end
        return
    end

    if tickNo % TARGET_REFRESH == 0 then players = refreshPlayers() end

    if pendingRelocate then
        pendingRelocate = nil
        for i, r in pairs(BOTS) do
            if r and isAlive(r) then despawnBot(r) end
        end
        BOTS, retryAt = {}, {}
        log("面板点位变更：已清理旧 bot，将在新点位重新生成")
    end

    local t = now()
    if tickNo % 200 == 0 then
        log("生成检查：players=%d require=%s retry=%.1f t=%.1f count=%s", #players, tostring(cfg.require_player), retryAt[1] or -1, t, tostring(cfg.count))
    end
    for i = 1, cfg.count do
        local rec = BOTS[i]
        if not rec then
            local allowed = true
            if cfg.respawn_mode == "single" and (singleDone or singleAllow <= 0) then allowed = false end
            if cfg.require_player == 1 and #players == 0 then
                retryAt[i] = t + 5
            elseif allowed and t >= (retryAt[i] or 0) then
                rec = spawnBot(i, cfg)
                BOTS[i] = rec
                if rec then
                    log("槽位%d 已生成（%s）", i, tostring(cfg.respawn_mode or "persistent"))
                    retryAt[i] = 0
                    if cfg.respawn_mode == "single" then
                        singleAllow = singleAllow - 1
                        if singleAllow <= 0 then singleDone = true end
                    end
                else
                    retryAt[i] = t + 5
                end
            end
        else
            local ok, err = pcall(tickOne, rec, cfg, t)
            if not ok then log("槽位%d tick 异常：%s", i, tostring(err)) end
        end
    end

    for i, r in pairs(BOTS) do
        if i > cfg.count then despawnBot(r) BOTS[i] = nil end
    end

    -- 延迟伤害放到所有 bot 的 tick 之后：避免同 tick 内“先击杀、再对被击杀者调移动函数”
    local nowT = now()
    for _, r in pairs(BOTS) do
        if r.pendingHit and nowT >= r.pendingHit.at then
            local ph = r.pendingHit
            r.pendingHit = nil
            if ph.pawn and GS_CDO and GS_DAMAGE and alivePawn(ph.pawn) then
                pcall(function() GS_CDO:ApplyDamage(ph.pawn, cfg.damage, ph.ctrl, ph.causer, nil) end)
            end
        end
    end

    if tickNo % STATE_EVERY == 0 then writeState(cfg) end
end

RegisterLoadMapPostHook(function()
    log("换图：清空全部 bot 引用")
    BOTS, players, retryAt = {}, {}, {}
    DUMMIES = {}
    tickNo, nowS, probeDone, selftestDone = 0, 0.0, false, false
    GS_CDO = nil                                -- 换图后旧反射对象可能失效，重取
end)

LoopAsync(TICK_MS, function()
    if offSwitch() then return false end
    local ok, err = pcall(function()
        ExecuteInGameThread(function()
            local ok2, err2 = pcall(tick)
            if not ok2 then log("tick 失败：%s", tostring(err2)) end
        end)
    end)
    if not ok then log("调度失败：%s", tostring(err)) end
    return false
end)

log("v%s 已加载 · 工作目录 %s · 当前 enabled=%d", VERSION, WORK_DIR, loadCfg(true).enabled)
