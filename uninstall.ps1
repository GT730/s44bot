#Requires -Version 5.1
<#
  S44Bot uninstaller  (ASCII only)
  ---------------------------------------------------------------------------
  What it does:
    1) backup mods.txt -> mods.txt.bak_<timestamp>
    2) remove the "S44Bot : <n>" line from mods.txt
    3) delete ue4ss\Mods\S44Bot
    4) keep Plugins\s44-bot (log / probe / config) unless -PurgeData is given

  Usage:
    powershell -ExecutionPolicy Bypass -File uninstall.ps1
    powershell -ExecutionPolicy Bypass -File uninstall.ps1 -PurgeData
    powershell -ExecutionPolicy Bypass -File uninstall.ps1 -DryRun
#>
param(
    [string]$GameDir = $env:S44BOT_GAME_DIR,
    [switch]$PurgeData,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
if ([string]::IsNullOrWhiteSpace($GameDir)) {
    Write-Host "ERROR: specify -GameDir <Squad 44 install directory> (or set S44BOT_GAME_DIR)." -ForegroundColor Red
    exit 1
}
$bin     = Join-Path $GameDir "PostScriptum\Binaries\Win64"
$modsTxt = Join-Path $bin "ue4ss\Mods\mods.txt"
$modPath = Join-Path $bin "ue4ss\Mods\S44Bot"
$workDir = Join-Path $bin "Plugins\s44-bot"

function Say($m) { Write-Host $m }

Say "=== S44Bot uninstaller ==="
if ($DryRun) { Say "mode    : DRY RUN" }

if (Test-Path $modsTxt) {
    $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $bak   = "$modsTxt.bak_$stamp"
    if ($DryRun) { Say "[dry] would backup mods.txt -> $bak" }
    else { Copy-Item $modsTxt $bak -Force; Say "backup  : $bak" }

    $lines = [System.IO.File]::ReadAllLines($modsTxt)
    $kept  = $lines | Where-Object { $_ -notmatch '^\s*S44Bot\s*:' }
    if ($kept.Count -ne $lines.Count) {
        if ($DryRun) { Say "[dry] would remove 'S44Bot : n' line from mods.txt" }
        else {
            $enc = New-Object System.Text.UTF8Encoding($false)   # no BOM
            [System.IO.File]::WriteAllLines($modsTxt, [string[]]$kept, $enc)
            Say "register: removed 'S44Bot : n'"
        }
    } else {
        Say "register: no S44Bot line found (nothing to remove)"
    }
}

if (Test-Path $modPath) {
    if ($DryRun) { Say "[dry] would delete $modPath" }
    else { Remove-Item $modPath -Recurse -Force; Say "removed : $modPath" }
} else {
    Say "removed : (mod dir already absent)"
}

if ($PurgeData -and (Test-Path $workDir)) {
    if ($DryRun) { Say "[dry] would delete $workDir" }
    else { Remove-Item $workDir -Recurse -Force; Say "purged  : $workDir" }
} elseif (Test-Path $workDir) {
    Say "kept    : $workDir  (use -PurgeData to delete logs/probe/config)"
}

Say ""
Say "Restart the game server via MCSM to unload the plugin."
