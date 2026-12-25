<#
.SYNOPSIS
    Installs DragonRange-LowSoC runtime files to admin-protected C:\Program Files\DragonRangeLowSoC\
    and registers the SYSTEM scheduled task \DragonRange_AutoLowSoC with 4 triggers:
      1. Boot (+15s)
      2. Logon (+10s)
      3. Wake from Hibernate/Sleep/Fast Startup (Power-Troubleshooter Event ID 1, +5s)
      4. AC/DC Power Source Change (Kernel-Power Event ID 105, +3s)
#>
param(
    [switch]$Silent,
    [switch]$RunNow
)

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    $psExe = Join-Path $PSHOME 'powershell.exe'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($Silent) { $argList += '-Silent' }
    if ($RunNow) { $argList += '-RunNow' }
    try { Start-Process -FilePath $psExe -Verb RunAs -Wait -ArgumentList $argList } catch { exit 1 }
    exit 0
}

$ErrorActionPreference = 'Stop'
$taskName   = 'DragonRange_AutoLowSoC'
$installDir = Join-Path $env:ProgramFiles 'DragonRangeLowSoC'
$srcScript  = Join-Path $PSScriptRoot 'Set-SoCMode.ps1'
$srcBin     = Join-Path $PSScriptRoot 'RyzenSMU.bin'

if (-not (Test-Path $srcScript)) { throw "Missing Set-SoCMode.ps1: $srcScript" }
if (-not (Test-Path $srcBin))    { throw "Missing RyzenSMU.bin: $srcBin" }
if (-not (Get-Service -Name 'PawnIO' -ErrorAction SilentlyContinue)) {
    throw 'PawnIO driver is not installed. Install official PawnIO first.'
}

# Pre-install hardware safety gate (protects direct CLI invocations without GUI)
if (-not (Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue)) {
    throw 'Safety Gate Blocked: No laptop battery detected. Refusing to install auto-task on a desktop PC.'
}
$probeLog = Join-Path $env:TEMP ('dr_probe_' + [guid]::NewGuid().ToString('N') + '.log')
try {
    & $srcScript -Mode Probe -Silent -LogFile $probeLog
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $probeLog)) {
        throw 'Hardware probe failed before auto-task install.'
    }
    $probeLine = (Get-Content $probeLog -Raw)
    if ($probeLine -notmatch 'CodeName=28\b' -or $probeLine -notmatch 'SmuVer=0x0054[0-9A-Fa-f]{4}') {
        throw "Safety Gate Blocked: Unsupported CPU/SMU detected ($($probeLine.Trim())). Only Dragon Range (CodeName=28, SMU 0x0054xxxx) is allowed."
    }
} finally {
    if (Test-Path $probeLog) { Remove-Item $probeLog -Force -ErrorAction SilentlyContinue }
}

# Deploy to admin-only-writable Program Files directory (prevents local privilege escalation with SYSTEM task)
if (-not (Test-Path $installDir)) {
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null
}
$dstScript = Join-Path $installDir 'Set-SoCMode.ps1'
$dstBin    = Join-Path $installDir 'RyzenSMU.bin'
$logPath   = Join-Path $installDir 'auto_run.log'

Copy-Item -Path $srcScript -Destination $dstScript -Force
Copy-Item -Path $srcBin    -Destination $dstBin    -Force

$psArgs = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$dstScript`" -Mode Low -Silent -LogFile `"$logPath`""
$escapedArgs = [System.Security.SecurityElement]::Escape($psArgs)

$xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Author>DragonRangeLowSoC</Author>
    <Description>AMD Ryzen 7000HX (Dragon Range) automatic plugless Low-SoC power mode (MP1 0x69 on Boot / Logon / Wake / AC plug-in).</Description>
  </RegistrationInfo>
  <Triggers>
    <BootTrigger>
      <Enabled>true</Enabled>
      <Delay>PT15S</Delay>
    </BootTrigger>
    <LogonTrigger>
      <Enabled>true</Enabled>
      <Delay>PT10S</Delay>
    </LogonTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Delay>PT5S</Delay>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Delay>PT3S</Delay>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=105]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>Queue</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT1M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe</Command>
      <Arguments>$escapedArgs</Arguments>
    </Exec>
  </Actions>
</Task>
"@

Register-ScheduledTask -TaskName $taskName -Xml $xml -Force | Out-Null

if (-not $Silent) {
    Write-Host "[OK] Installed to: $installDir" -ForegroundColor Green
    Write-Host "[OK] Registered task: \$taskName (NT AUTHORITY\SYSTEM)" -ForegroundColor Green
}

if ($RunNow) {
    Start-ScheduledTask -TaskName $taskName
    Start-Sleep -Seconds 5
    $tInfo = Get-ScheduledTaskInfo -TaskName $taskName
    if (-not $Silent) {
        Write-Host ("[OK] Live test finished: LastTaskResult={0}" -f $tInfo.LastTaskResult) -ForegroundColor Green
    }
}

if (-not $Silent) {
    Write-Host ''
    Read-Host '按回车键关闭窗口 / Press Enter to close' | Out-Null
}
exit 0
