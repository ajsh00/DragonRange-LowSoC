# Removal works without PawnIO. Hardware restoration is a separate, optional result.
param([switch]$RestoreFullAC, [switch]$Silent)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SoC.Common.ps1')
$elevate = -not (Test-DrAdmin)
if ($elevate -or (Test-DrHostRelaunch)) {
    $opts = @()
    if ($RestoreFullAC) { $opts += '-RestoreFullAC' }
    if ($Silent) { $opts += '-Silent' }
    exit (Start-DrHost -File $PSCommandPath -Options $opts -Elevate:$elevate -Hidden:$Silent)
}
. (Join-Path $PSScriptRoot 'TaskManager.ps1')
$code=1
try {
    $r = Uninstall-DrTask -RestoreFullAC:$RestoreFullAC
    $msg = "Task=$($r.Task) | Restore=$($r.Restore) | Cleanup=$($r.Cleanup)"
    if ($r.Success) {
        $code=0
        if (-not $Silent) { Write-Host "[OK] $msg" -ForegroundColor Green }
    } else { Write-Warning $msg }
} catch { Write-Warning $_.Exception.Message }
if (-not $Silent) { try { Read-Host '按回车键关闭 / Press Enter to close' | Out-Null } catch {} }
exit $code
