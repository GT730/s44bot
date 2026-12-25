#Requires -Version 5.1
<#
  S44Bot installer  (ASCII only -- do NOT put Chinese in .ps1: PS 5.1 reads it as GBK)
  ------------------------------------------------------------------------------------
  What it does:
    1) backup mods.txt  ->  mods.txt.bak_<timestamp>
    2) robocopy package\S44Bot -> <Game>\PostScriptum\Binaries\Win64\ue4ss\Mods\S44Bot
    3) create work dir        <Game>\PostScriptum\Binaries\Win64\Plugins\s44-bot
       and seed bot_config.txt if absent (never overwrite an existing one)
    4) register "S44Bot : 1" in mods.txt (idempotent)
    5) print next steps; it does NOT restart the game server

  Usage:
    powershell -ExecutionPolicy Bypass -File install.ps1
    powershell -ExecutionPolicy Bypass -File install.ps1 -GameDir "D:\SteamLibrary\steamapps\common\squad44"
    powershell -ExecutionPolicy Bypass -File install.ps1 -DryRun
    powershell -ExecutionPolicy Bypass -File install.ps1 -NoRegister      # files only
#>
param(
    [string]$GameDir = $env:S44BOT_GAME_DIR,
    [switch]$DryRun,
    [switch]$NoRegister
)

$ErrorActionPreference = "Stop"
if ([string]::IsNullOrWhiteSpace($GameDir)) {
    Write-Host "ERROR: specify -GameDir <Squad 44 install directory> (or set S44BOT_GAME_DIR)." -ForegroundColor Red
    exit 1
}
$here    = Split-Path -Parent $MyInvocation.MyCommand.Path
$pkg     = Join-Path $here "package\S44Bot"
$bin     = Join-Path $GameDir "PostScriptum\Binaries\Win64"
$modsDir = Join-Path $bin "ue4ss\Mods"
$workDir = Join-Path $bin "Plugins\s44-bot"
$modsTxt = Join-Path $modsDir "mods.txt"

function Say($m) { Write-Host $m }
function Die($m) { Write-Host "ERROR: $m" -ForegroundColor Red; exit 1 }

Say "=== S44Bot installer ==="
Say "package : $pkg"
Say "game    : $GameDir"
if ($DryRun) { Say "mode    : DRY RUN (nothing will be written)" }

if (-not (Test-Path $pkg))                 { Die "package not found: $pkg" }
if (-not (Test-Path $bin))                 { Die "game bin dir not found: $bin" }
if (-not (Test-Path $modsDir))             { Die "ue4ss Mods dir not found: $modsDir  (is UE4SS installed?)" }
if (-not (Test-Path $modsTxt))             { Die "mods.txt not found: $modsTxt" }

# --- 1. backup mods.txt -------------------------------------------------------
$stamp = Get-Date -Format "yyyyMMdd_HHmmss"
$bak   = "$modsTxt.bak_$stamp"
if ($DryRun) { Say "[dry] would backup mods.txt -> $bak" }
else {
    Copy-Item $modsTxt $bak -Force
    Say "backup  : $bak"
}

# --- 2. copy package ---------------------------------------------------------
if ($DryRun) {
    Say "[dry] would robocopy $pkg -> $modsDir\S44Bot"
} else {
    $rc = robocopy $pkg (Join-Path $modsDir "S44Bot") /E /XJD /XJF /NFL /NDL /NJH /NJS /R:2 /W:2
    if ($LASTEXITCODE -ge 8) { Die "robocopy failed, exit=$LASTEXITCODE" }
    Say "copied  : $modsDir\S44Bot"
}

# --- 3. work dir -------------------------------------------------------------
if ($DryRun) {
    Say "[dry] would create work dir $workDir and seed bot_config.txt"
} else {
    if (-not (Test-Path $workDir)) { New-Item -ItemType Directory -Path $workDir -Force | Out-Null }
    $cfgPath = Join-Path $workDir "bot_config.txt"
    if (Test-Path $cfgPath) {
        Say "config  : kept existing $cfgPath"
    } else {
        Copy-Item (Join-Path $pkg "default_config.txt") $cfgPath
        Say "config  : created $cfgPath  (enabled=0 -> probe only)"
    }
}

# --- 4. register in mods.txt -------------------------------------------------
if ($NoRegister) {
    Say "register: skipped (-NoRegister)"
} else {
    $lines = [System.IO.File]::ReadAllLines($modsTxt)
    $hit = $lines | Where-Object { $_ -match '^\s*S44Bot\s*:' }
    if ($hit) {
        Say "register: already present -> $hit"
    } elseif ($DryRun) {
        Say "[dry] would append 'S44Bot : 1' to mods.txt"
    } else {
        # append WITHOUT BOM: a BOM inside mods.txt can break the parser
        $enc = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::AppendAllText($modsTxt, "`r`nS44Bot : 1`r`n", $enc)
        Say "register: appended 'S44Bot : 1'"
    }
}

Say ""
Say "--- next steps ---------------------------------------------------"
Say "  1) restart the game server instance via your usual server manager."
Say "     do NOT start it manually while another instance is running."
Say "  2) after restart, check:"
Say "       ue4ss\UE4SS.log                -> [S44Bot] v1.0.0 loaded"
Say "       Plugins\s44-bot\probe.txt      -> capability probe report"
Say "       Plugins\s44-bot\bot.log        -> plugin log"
Say "  3) probe is read-only. enabled=0 in bot_config.txt means NO bot spawns."
Say "     flip enabled=1 to start spawning (takes effect within 1 second)."
Say "  4) kill switch: create Plugins\s44-bot\off.txt"
Say "  5) rollback   : powershell -File uninstall.ps1"
Say "------------------------------------------------------------------"
