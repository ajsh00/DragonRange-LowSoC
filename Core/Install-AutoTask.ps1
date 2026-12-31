# Install the protected runtime only after a manual Low test and fresh verification.
param([switch]$Silent, [switch]$RunNow, [switch]$ConfirmManualTest)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SoC.Common.ps1')
$elevate = -not (Test-DrAdmin)
if ($elevate -or (Test-DrHostRelaunch)) {
    $opts = @()
    if ($Silent) { $opts += '-Silent' }
    if ($RunNow) { $opts += '-RunNow' }
    if ($ConfirmManualTest) { $opts += '-ConfirmManualTest' }
    exit (Start-DrHost -File $PSCommandPath -Options $opts -Elevate:$elevate -Hidden:$Silent)
}
. (Join-Path $PSScriptRoot 'TaskManager.ps1')
$code = 0
try {
    if (-not $Silent -and -not $ConfirmManualTest) {
        $ConfirmManualTest = (Read-Host '已手动测试省电模式并确认稳定？Manual Low test stable? [y/N]') -eq 'y'
    }
    Install-DrTask -RunNow:$RunNow -ConfirmManualTest:$ConfirmManualTest
    if (-not $Silent) {
        Write-Host "[OK] Registered \$script:DrTaskName in $script:DrInstallDir" -ForegroundColor Green
        if ($RunNow) { Write-Host '[OK] New task run finished and Low verified.' -ForegroundColor Green }
    }
} catch {
    $code=1
    Write-Warning $_.Exception.Message
}
if (-not $Silent) { try { Read-Host '按回车键关闭 / Press Enter to close' | Out-Null } catch {} }
exit $code
