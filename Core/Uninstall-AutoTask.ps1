<#
.SYNOPSIS
    Removes the scheduled task \DragonRange_AutoLowSoC, cleans C:\Program Files\DragonRangeLowSoC\,
    and optionally restores Full AC power mode (MP1 0x68).
#>
param(
    [switch]$RestoreFullAC,
    [switch]$Silent
)

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    $psExe = Join-Path $PSHOME 'powershell.exe'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($RestoreFullAC) { $argList += '-RestoreFullAC' }
    if ($Silent)        { $argList += '-Silent' }
    try { Start-Process -FilePath $psExe -Verb RunAs -Wait -ArgumentList $argList } catch { exit 1 }
    exit 0
}

$ErrorActionPreference = 'Stop'
$taskName   = 'DragonRange_AutoLowSoC'
$installDir = Join-Path $env:ProgramFiles 'DragonRangeLowSoC'

$t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($t) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    if (-not $Silent) { Write-Host "[OK] Removed scheduled task \$taskName." -ForegroundColor Green }
} else {
    if (-not $Silent) { Write-Host "[INFO] Scheduled task \$taskName was not installed." -ForegroundColor Yellow }
}

if ($RestoreFullAC) {
    $localSet = Join-Path $PSScriptRoot 'Set-SoCMode.ps1'
    if (Test-Path $localSet) {
        try {
            & $localSet -Mode Full -Silent
            if (-not $Silent) { Write-Host '[OK] Restored Full AC state (MP1 0x68).' -ForegroundColor Green }
        } catch {}
    }
}

if (Test-Path $installDir) {
    Remove-Item -Path $installDir -Recurse -Force -ErrorAction SilentlyContinue
    if (-not $Silent) { Write-Host "[OK] Cleaned $installDir." -ForegroundColor Green }
}

if (-not $Silent) {
    Write-Host ''
    Write-Host 'Note: To also uninstall PawnIO, remove "PawnIO" from Windows Settings -> Apps.' -ForegroundColor DarkGray
    Read-Host '按回车键关闭窗口 / Press Enter to close' | Out-Null
}
exit 0
