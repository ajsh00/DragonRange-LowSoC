<#
.SYNOPSIS
    DragonRange-LowSoC CLI. Exit 0 = requested operation completed, 1 = error,
    2 = unverified, 3 = voltage mismatch, 4 = log error after success.
#>
param(
    [ValidateSet('Low','Full','Status','Probe','Platform')][string]$Mode='Status',
    [ValidateRange(0,2147483647)][int]$DelaySeconds=0,
    [switch]$Silent,
    [string]$LogFile='',
    [switch]$Automatic
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SoC.Common.ps1')
if ($LogFile) { $LogFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogFile) }
if ($Automatic -and $Mode -ne 'Low') {
    Write-Warning 'Automatic mode requires Low.'
    exit 1
}
$elevate = $Mode -ne 'Platform' -and -not (Test-DrAdmin)
if ($elevate -or (Test-DrHostRelaunch)) {
    $options = @('-Mode',$Mode,'-DelaySeconds',([string]$DelaySeconds))
    if ($Silent) { $options += '-Silent' }
    if ($Automatic) { $options += '-Automatic' }
    if ($LogFile) { $options += @('-LogFile',('"{0}"' -f $LogFile)) }
    exit (Start-DrHost -File $PSCommandPath -Options $options -Elevate:$elevate -Hidden:$Silent)
}

function Say([string]$s, [string]$color='White') {
    if (-not $Silent) { Write-Host $s -ForegroundColor $color }
}

function Print-PmSnapshot($pm) {
    $isLow = (Get-DrMode $pm) -eq 'Low'
    $modeLabel = if ($isLow) { 'LOW_SoC (省电低功耗态 / Low-Power SoC)' } else { 'FULL_AC (满血 AC 态 / Full AC)' }
    $modeColor = if ($isLow) { 'Green' } else { 'Yellow' }
    Say ("  电压推测 / Estimated : {0}" -f $modeLabel) $modeColor
    Say ("  CPU SoC (SVI3)       : {0:F2} W  ({1:F3} V / {2:F2} A)" -f $pm.SocW, $pm.SocV, $pm.SocI) $modeColor
    Say ("  CPU Core (SVI3)      : {0:F2} W  ({1:F3} V / {2:F2} A)" -f $pm.CoreW, $pm.CoreV, $pm.CoreI) 'White'
    Say ("  CPU MISC (SVI3)      : {0:F2} W  ({1:F3} V / {2:F2} A)" -f $pm.MiscW, $pm.MiscV, $pm.MiscI) 'White'
    Say ("  瞬时总功耗(C+S+M)    : {0:F2} W  (SMU PPT: {1:F2} / {2:F0} W)" -f $pm.RailSumW, $pm.PptValue, $pm.PptLimit) 'Cyan'
    Say ("  CPU 温度 (Tctl)      : {0:F1} °C  (Limit {1:F0} °C, PMVer=0x{2:X6})" -f $pm.Tctl, $pm.TctlLimit, $pm.PmVer) 'White'
}

if ($DelaySeconds) { Start-Sleep -Seconds $DelaySeconds }
Say "=== DragonRange LowSoC / $Mode ===" 'Cyan'
if ($Mode -eq 'Platform') {
    # Windows inventory only. Never elevate, start a service, or probe the SMU.
    $platform=Get-DrPlatform
    $bios=try { (Get-CimInstance -ClassName Win32_BIOS -Property SMBIOSBIOSVersion -ErrorAction Stop).SMBIOSBIOSVersion } catch { '?' }
    $summary=Format-DrForm $platform.Form
    $power=Get-DrPower
    $line="Model=$($platform.Model) | BIOS=$bios | CPU=$($platform.Cpu) | $summary | Power=$power"
    $code=0
    if ($LogFile) {
        try { Write-DrLog $LogFile "Mode=Platform | $line | Silicon=NotProbed" }
        catch { Write-Warning $_.Exception.Message; $code=4 }
    }
    if (-not $Silent) {
        Say "  $($platform.Model) | BIOS $bios"
        Say "  $($platform.Cpu)"
        Say "  $summary | Power=$power" 'Cyan'
        $label=switch ($platform.Form.Kind) {
            'Laptop'    { '已识别为笔记本 / Laptop detected' }
            'NonLaptop' { '设备信息显示为非笔记本 / Non-laptop platform' }
            'Conflict'  { '机型信息冲突 / Conflicting platform information' }
            default     { '机型信息不足 / Laptop status unknown' }
        }
        Say "  $label"
        Say '仅检查机型，未验证芯片或固件 / Platform only. CPU and SMU compatibility not tested.' 'Yellow'
        if ([Environment]::UserInteractive) { try { Read-Host '按回车键关闭窗口 / Press Enter to close' | Out-Null } catch {} }
    }
    exit $code
}
$result = Invoke-DrOperation -Mode $Mode -Automatic:$Automatic -LogFile $LogFile
if ($result.Warning) { Write-Warning $result.Warning }
if (-not $Silent) {
    $color = if ($result.ExitCode -eq 0) { 'Green' } else { 'Yellow' }
    Say ("[{0}] {1}" -f $result.Outcome,$result.Message) $color
    if ($result.Reading.Pm) { Print-PmSnapshot $result.Reading.Pm }
    if ($result.Issue) {
        Say (Format-DrIssue $result 'zh') 'Yellow'
        Say (Format-DrIssue $result 'en') 'Yellow'
    }
    if ($Mode -eq 'Status') {
        $task = Get-DrTask
        Say ("  AC Adapter: {0}   Power: {1}" -f (Get-DrAdapterState (Get-DrAcDevice)),(Get-DrPower)) 'White'
        if ($result.Check) { Say ("  " + (Format-DrForm $result.Check.Form)) }
        # Optional charge rates are displayed only after Status completes.
        try {
            $rates=Get-CimInstance -Namespace 'root\wmi' -ClassName BatteryStatus -ErrorAction Stop | Select-Object -First 1
            if ($rates) { Say ("  Charge={0} mW  Discharge={1} mW" -f $rates.ChargeRate,$rates.DischargeRate) }
        } catch {}
        Say ("  Auto-task: {0}  {1}" -f $task.Kind,$task.Details) 'Cyan'
    }
    if ([Environment]::UserInteractive) { try { Read-Host '按回车键关闭窗口 / Press Enter to close' | Out-Null } catch {} }
}
exit $result.ExitCode
