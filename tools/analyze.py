# -*- coding: utf-8 -*-
r"""S44Bot 重启后体检：读 probe.txt / bot.log / bot_state.txt，直接给结论与下一步。

用法：
    python analyze.py "<GameDir>"    # Squad 44 安装目录

也可以设置环境变量 S44BOT_GAME_DIR 后直接运行：
    python analyze.py
"""
import os
import re
import sys

try:
    sys.stdout.reconfigure(errors="replace")
except Exception:
    pass

GAME = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("S44BOT_GAME_DIR", "")
if not GAME:
    sys.exit("用法: python analyze.py <Squad44游戏目录>  (或设置 S44BOT_GAME_DIR)")
BIN = os.path.join(GAME, "PostScriptum", "Binaries", "Win64")
WORK = os.path.join(BIN, "Plugins", "s44-bot")
MOD = os.path.join(BIN, "ue4ss", "Mods", "S44Bot")
UE4SS_LOG = os.path.join(BIN, "ue4ss", "UE4SS.log")

PROBE = os.path.join(WORK, "probe.txt")
BLOG = os.path.join(WORK, "bot.log")
STATE = os.path.join(WORK, "bot_state.txt")


def read(p, limit=None):
    if not os.path.exists(p):
        return None
    with open(p, "r", encoding="utf-8", errors="replace") as f:
        return f.read(limit) if limit else f.read()


def hr(t):
    print("\n" + "=" * 62)
    print(t)
    print("=" * 62)


def main():
    print("S44Bot 体检  ·  %s" % GAME)

    hr("1. 安装完整性")
    for name, p in (("插件目录", MOD), ("主脚本", os.path.join(MOD, "Scripts", "main.lua")),
                    ("工作目录", WORK), ("配置", os.path.join(WORK, "bot_config.txt"))):
        print("  %-8s %s  %s" % (name, "OK " if os.path.exists(p) else "缺失", p))

    mods = read(os.path.join(BIN, "ue4ss", "Mods", "mods.txt")) or ""
    line = [l for l in mods.splitlines() if l.strip().startswith("S44Bot")]
    print("  mods.txt %s" % (line[0] if line else "未登记 S44Bot"))

    hr("2. 是否已加载（UE4SS.log）")
    u = read(UE4SS_LOG)
    if u is None:
        print("  找不到 UE4SS.log：%s" % UE4SS_LOG)
    else:
        hits = [l for l in u.splitlines() if "S44Bot" in l]
        if hits:
            for l in hits[-8:]:
                print("  " + l.strip()[:150])
        else:
            print("  UE4SS.log 里没有 S44Bot 记录 —— 服务端可能还没重启过。")
            print("  → 需要重启一次游戏服务器，插件才会被加载。")

    hr("3. 能力探针（probe.txt）")
    p = read(PROBE)
    if not p:
        print("  还没有 probe.txt。它在插件加载后的第一次 tick（约 0.2 秒）内生成。")
        print("  若 UE4SS.log 已出现 loaded 但这里是空的，说明探针抛异常，去看 bot.log。")
    else:
        print(p.rstrip())
        fails = re.findall(r"^FAIL \| (.+?) \|", p, re.M)
        if fails:
            print("\n  需要处理的 FAIL：")
            for f in fails:
                print("    - " + f.strip())
        skips = re.findall(r"^SKIP \| (.+)$", p, re.M)
        for s in skips:
            print("  SKIP: " + s.strip())

    hr("4. 运行时日志（bot.log 尾部）")
    b = read(BLOG)
    if not b:
        print("  还没有 bot.log。")
    else:
        for l in b.rstrip().splitlines()[-15:]:
            print("  " + l[:150])

    hr("5. 状态（bot_state.txt）")
    s = read(STATE)
    if not s:
        print("  还没有 bot_state.txt（enabled=0 时也会写，每 2 秒一次）。")
    else:
        for l in s.rstrip().splitlines():
            print("  " + l[:150])

    hr("6. 结论与下一步")
    if not p:
        print("  ⏳ 未就绪：先重启服务端，再跑一次本检查。")
        return
    fails = re.findall(r"^FAIL \| (.+?) \|", p, re.M)
    if fails:
        print("  ⚠ 探针有 %d 项 FAIL，先修这些再谈生成：" % len(fails))
        for f in fails:
            print("     - " + f.strip())
        print("  提示：类不可解析=被 cook 掉，换类；函数不可解析=路径拼写不符。")
        return
    print("  ✅ 探针全通过 ⇒ 基础设施齐全。")
    cfg = read(os.path.join(WORK, "bot_config.txt")) or ""
    en = re.search(r"^enabled\s*=\s*(\d)", cfg, re.M)
    if en and en.group(1) == "0":
        print("  当前 enabled=0（只探针不生成）。")
        print("  下一步：把 bot_config.txt 的 enabled 改成 1，1 秒内开始生成，然后验 E1。")
    else:
        print("  当前 enabled=1，应已在生成。看第 5 节有没有 state=patrol。")
        print("  E1 判据：出现 state=patrol 且坐标非 0；E3 判据：30 秒内位移 ≥ 500cm。")


if __name__ == "__main__":
    main()
